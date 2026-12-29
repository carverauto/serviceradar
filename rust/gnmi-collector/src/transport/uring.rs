// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! One task owns the worker's ring. Each socket lends at most one buffer per
//! direction, so neither queue can fill beyond DEPTH, including during close.

use io_uring::{IoUring, Probe, opcode, types};
use std::{
    io,
    net::{Shutdown, TcpStream},
    ops::Range,
    os::fd::AsRawFd,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    task::{Context, Poll, ready},
};
use tokio::{
    io::{AsyncRead, AsyncWrite, Interest, ReadBuf, unix::AsyncFd},
    sync::{OwnedSemaphorePermit, Semaphore, mpsc},
};

const DEPTH: usize = 256;
const BUFFER: usize = 16 * 1024;

#[derive(Clone)]
pub(super) struct Worker {
    commands: mpsc::Sender<Transfer>,
    sockets: Arc<Semaphore>,
    copies: Arc<AtomicU64>,
}

impl Worker {
    pub(super) fn new() -> io::Result<Self> {
        let ring = IoUring::new(DEPTH as u32)?;
        let mut probe = Probe::new();
        ring.submitter().register_probe(&mut probe)?;
        if !probe.is_supported(opcode::Send::CODE) || !probe.is_supported(opcode::Recv::CODE) {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "ring lacks send/recv",
            ));
        }
        let (commands, rx) = mpsc::channel(DEPTH);
        let driver = Driver {
            // SAFETY: IoUring owns its fd, which stays open and unchanged
            // until the AsyncFd is dropped. The driver never replaces it.
            ring: unsafe { AsyncFd::register_with_interest(ring, Interest::READABLE) }?,
            slots: (0..DEPTH).map(|_| None).collect(),
            free: (0..DEPTH).collect(),
        };
        tokio::spawn(driver.run(rx));
        Ok(Self {
            commands,
            sockets: Arc::new(Semaphore::new(DEPTH / 2)),
            copies: Arc::default(),
        })
    }

    pub(super) fn copied_bytes(&self) -> u64 {
        self.copies.load(Ordering::Relaxed)
    }

    pub(super) fn attach(&self, tcp: TcpStream) -> io::Result<Stream> {
        let permit = self
            .sockets
            .clone()
            .try_acquire_owned()
            .map_err(|_| io::Error::other("worker socket limit reached"))?;
        tcp.set_nonblocking(false)?;
        let socket = Arc::new(Socket {
            tcp,
            _permit: permit,
        });
        Ok(Stream {
            read: Direction::new(socket.clone(), true),
            write: Direction::new(socket.clone(), false),
            socket,
            commands: self.commands.clone(),
            copies: self.copies.clone(),
        })
    }
}

// Keep both the descriptor and admission permit alive until the last CQE.
struct Socket {
    tcp: TcpStream,
    _permit: OwnedSemaphorePermit,
}

struct Transfer {
    socket: Arc<Socket>,
    bytes: Vec<u8>,
    range: Range<usize>,
    read: bool,
    result: Option<i32>,
    reply: mpsc::Sender<Transfer>,
}

struct Driver {
    ring: AsyncFd<IoUring>,
    slots: Vec<Option<Transfer>>,
    free: Vec<usize>,
}

impl Driver {
    async fn run(mut self, mut rx: mpsc::Receiver<Transfer>) -> io::Result<()> {
        let mut batch = Vec::with_capacity(DEPTH);
        loop {
            tokio::select! {
                count = rx.recv_many(&mut batch, DEPTH) => {
                    if count == 0 { return Ok(()); }
                    for op in batch.drain(..) {
                        self.queue(op)?;
                    }
                    while !self.ring.get_mut().submission().is_empty() {
                        match self.ring.get_ref().submit() {
                            Ok(0) => return Err(io::Error::other("no submission progress")),
                            Err(e) if e.kind() != io::ErrorKind::Interrupted => return Err(e),
                            _ => {}
                        }
                    }
                }
                event = self.ring.readable_mut() => {
                    let mut event = event?;
                    for cqe in event.get_inner_mut().completion() {
                        let slot = cqe.user_data() as usize;
                        let mut op = self.slots[slot].take().expect("one completion per transfer");
                        self.free.push(slot);
                        op.result = Some(cqe.result());
                        // A dropped stream has already closed its reply receiver.
                        let _ = op.reply.clone().try_send(op);
                    }
                    event.clear_ready();
                }
            }
        }
    }

    fn queue(&mut self, op: Transfer) -> io::Result<()> {
        let slot = self
            .free
            .pop()
            .ok_or_else(|| io::Error::other("ring full"))?;
        let op = self.slots[slot].insert(op);
        let fd = types::Fd(op.socket.tcp.as_raw_fd());
        let entry = if op.read {
            opcode::Recv::new(fd, op.bytes.as_mut_ptr(), BUFFER as u32).build()
        } else {
            let bytes = &op.bytes[op.range.clone()];
            opcode::Send::new(fd, bytes.as_ptr(), bytes.len() as u32)
                .flags(libc::MSG_NOSIGNAL)
                .build()
        }
        .user_data(slot as u64);
        // SAFETY: The slot exclusively owns the fixed-length Vec and socket
        // through the single final CQE, including cancellation in Driver::drop.
        if unsafe { self.ring.get_mut().submission().push(&entry) }.is_err() {
            self.slots[slot] = None;
            return Err(io::Error::other("submission queue full"));
        }
        Ok(())
    }
}

impl Drop for Driver {
    fn drop(&mut self) {
        // A runtime can drop its tasks in either order. Unblock pending TCP
        // operations before the final drain, even if a Stream is still alive.
        for op in self.slots.iter().flatten() {
            let _ = op.socket.tcp.shutdown(Shutdown::Both);
        }
        let ring = self.ring.get_mut();
        while self.slots.iter().any(Option::is_some) {
            if let Err(e) = ring.submit_and_wait(1) {
                if e.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                // A broken ring cannot prove release. Retain only the buffers
                // that the kernel might still reference, never the descriptors.
                for op in self.slots.iter_mut().flatten() {
                    std::mem::forget(std::mem::take(&mut op.bytes));
                }
                return;
            }
            for cqe in ring.completion() {
                self.slots[cqe.user_data() as usize] = None;
            }
        }
    }
}

struct Direction {
    idle: Option<Transfer>,
    completed: mpsc::Receiver<Transfer>,
}

impl Direction {
    fn new(socket: Arc<Socket>, read: bool) -> Self {
        let (reply, completed) = mpsc::channel(1);
        Self {
            idle: Some(Transfer {
                socket,
                bytes: vec![0; BUFFER],
                range: 0..0,
                read,
                result: None,
                reply,
            }),
            completed,
        }
    }

    fn poll_buffer(&mut self, cx: &mut Context<'_>) -> Poll<io::Result<&mut Transfer>> {
        if self.idle.is_none() {
            let mut op = ready!(self.completed.poll_recv(cx)).ok_or(io::ErrorKind::BrokenPipe)?;
            let n = op.result.expect("completed transfer");
            if n < 0 {
                return Poll::Ready(Err(io::Error::from_raw_os_error(-n)));
            }
            if op.read {
                op.range = 0..n as usize;
            } else if n == 0 {
                return Poll::Ready(Err(io::ErrorKind::WriteZero.into()));
            } else {
                op.range.start += n as usize;
            }
            self.idle = Some(op);
        }
        Poll::Ready(Ok(self.idle.as_mut().unwrap()))
    }

    fn start(&mut self, commands: &mpsc::Sender<Transfer>) -> io::Result<()> {
        commands
            .try_send(self.idle.take().unwrap())
            .map_err(|_| io::ErrorKind::BrokenPipe.into())
    }
}

pub(super) struct Stream {
    read: Direction,
    write: Direction,
    socket: Arc<Socket>,
    commands: mpsc::Sender<Transfer>,
    copies: Arc<AtomicU64>,
}

impl Drop for Stream {
    fn drop(&mut self) {
        // Cancel reads even if there is no more traffic. The driver still
        // waits for the original operations before releasing their storage.
        let _ = self.socket.tcp.shutdown(Shutdown::Both);
    }
}

impl AsyncRead for Stream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        dst: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if dst.remaining() == 0 {
            return Poll::Ready(Ok(()));
        }
        let this = self.get_mut();
        loop {
            let op = ready!(this.read.poll_buffer(cx))?;
            if !op.range.is_empty() || op.result == Some(0) {
                let n = dst.remaining().min(op.range.len());
                dst.put_slice(&op.bytes[op.range.start..op.range.start + n]);
                op.range.start += n;
                this.copies.fetch_add(n as u64, Ordering::Relaxed);
                return Poll::Ready(Ok(()));
            }
            this.read.start(&this.commands)?;
        }
    }
}

impl AsyncWrite for Stream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        ready!(self.as_mut().poll_flush(cx))?;
        let this = self.get_mut();
        let op = this.write.idle.as_mut().unwrap();
        let n = BUFFER.min(bytes.len());
        if n != 0 {
            op.bytes[..n].copy_from_slice(&bytes[..n]);
            this.copies.fetch_add(n as u64, Ordering::Relaxed);
            op.range = 0..n;
            this.write.start(&this.commands)?;
        }
        Poll::Ready(Ok(n))
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        loop {
            if ready!(this.write.poll_buffer(cx))?.range.is_empty() {
                return Poll::Ready(Ok(()));
            }
            this.write.start(&this.commands)?;
        }
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        ready!(self.as_mut().poll_flush(cx))?;
        Poll::Ready(self.socket.tcp.shutdown(Shutdown::Write))
    }
}

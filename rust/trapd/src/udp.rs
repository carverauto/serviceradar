//! Batched UDP receiver with requested/granted receive buffer reporting.
//!
//! On Linux this uses `recvmmsg` with `MSG_TRUNC` detection and reads socket
//! drop totals from `SO_MEMINFO` (~1s interval and before closing). On other
//! platforms it falls back to a portable `recv_from` loop with a short read
//! timeout so batcher deadlines and shutdown remain responsive.

use crate::metrics::Metrics;
use anyhow::{Context, Result};
use std::io;
use std::net::{SocketAddr, UdpSocket};
use std::os::fd::AsRawFd;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

/// Larger than any UDP payload over IPv4 or IPv6 so datagrams are never cut.
pub const MAX_DATAGRAM_BYTES: usize = 65_535;

/// Number of datagrams fetched per `recvmmsg` syscall on Linux.
#[cfg(target_os = "linux")]
const RECV_BATCH_LEN: usize = 64;

const DROP_POLL_INTERVAL: Duration = Duration::from_secs(1);

/// A single UDP receive socket owned by one worker thread.
pub struct UdpBatchReceiver {
    socket: UdpSocket,
    buffers: Vec<Vec<u8>>,
    last_drop_poll: Instant,
    last_raw_drops: u32,
}

impl UdpBatchReceiver {
    /// Binds a UDP socket at `addr`, requests `desired_rcvbuf` bytes, and
    /// records the granted size in `metrics`.
    pub fn bind(
        addr: SocketAddr,
        desired_rcvbuf: usize,
        reuse_port: bool,
        metrics: &Arc<Metrics>,
    ) -> Result<Self> {
        let socket = bind_socket(addr, reuse_port)
            .with_context(|| format!("failed to bind UDP trap socket on {addr}"))?;
        socket.set_read_timeout(Some(Duration::from_millis(20)))?;

        let granted_buf_bytes = configure_rcvbuf(&socket, desired_rcvbuf);
        metrics
            .granted_buf_bytes
            .store(granted_buf_bytes as u64, Ordering::Relaxed);
        if granted_buf_bytes < desired_rcvbuf {
            log::warn!(
                "UDP receive buffer granted {granted_buf_bytes} bytes < requested {desired_rcvbuf} bytes (check net.core.rmem_max)"
            );
        } else {
            log::info!("UDP receive buffer granted {granted_buf_bytes} bytes on {addr}");
        }

        #[cfg(target_os = "linux")]
        let buffers = vec![vec![0u8; MAX_DATAGRAM_BYTES]; RECV_BATCH_LEN];
        #[cfg(not(target_os = "linux"))]
        let buffers = vec![vec![0u8; MAX_DATAGRAM_BYTES]];

        Ok(Self {
            socket,
            buffers,
            last_drop_poll: Instant::now(),
            last_raw_drops: 0,
        })
    }

    /// Sends an inform response directly on the receive socket.
    ///
    /// Response bytes carry the sender's community string and must never be
    /// logged or persisted.
    pub fn reply(&self, to: SocketAddr, bytes: &[u8]) {
        if let Err(err) = self.socket.send_to(bytes, to) {
            log::debug!("failed to send SNMP inform response to {to}: {err}");
        }
    }

    /// Receives up to one batch of datagrams, invoking `on_datagram(source, bytes)`
    /// while holding the receive buffer lease.
    pub fn turn(
        &mut self,
        metrics: &Metrics,
        mut on_datagram: impl FnMut(SocketAddr, &[u8]),
    ) -> io::Result<usize> {
        let count = self.receive_batch(metrics, &mut on_datagram)?;
        if self.last_drop_poll.elapsed() >= DROP_POLL_INTERVAL {
            self.poll_drops(metrics);
        }
        Ok(count)
    }

    /// Flushes the final kernel drop count before closing.
    pub fn record_final_drops(&mut self, metrics: &Metrics) {
        self.poll_drops(metrics);
    }

    #[cfg(target_os = "linux")]
    fn receive_batch(
        &mut self,
        metrics: &Metrics,
        on_datagram: &mut impl FnMut(SocketAddr, &[u8]),
    ) -> io::Result<usize> {
        use std::mem;
        let fd = self.socket.as_raw_fd();
        let mut addrs: [libc::sockaddr_storage; RECV_BATCH_LEN] = unsafe { mem::zeroed() };
        let mut iovecs: [libc::iovec; RECV_BATCH_LEN] = unsafe { mem::zeroed() };
        let mut msgs: [libc::mmsghdr; RECV_BATCH_LEN] = unsafe { mem::zeroed() };

        for i in 0..RECV_BATCH_LEN {
            iovecs[i] = libc::iovec {
                iov_base: self.buffers[i].as_mut_ptr().cast(),
                iov_len: self.buffers[i].len(),
            };
            msgs[i].msg_hdr.msg_name = (&mut addrs[i] as *mut libc::sockaddr_storage).cast();
            msgs[i].msg_hdr.msg_namelen =
                mem::size_of::<libc::sockaddr_storage>() as libc::socklen_t;
            msgs[i].msg_hdr.msg_iov = &mut iovecs[i];
            msgs[i].msg_hdr.msg_iovlen = 1;
        }

        let mut timeout = libc::timespec {
            tv_sec: 0,
            tv_nsec: 20_000_000,
        };
        let n = unsafe {
            libc::recvmmsg(
                fd,
                msgs.as_mut_ptr(),
                RECV_BATCH_LEN as libc::c_uint,
                libc::MSG_TRUNC,
                &mut timeout,
            )
        };
        if n < 0 {
            let err = io::Error::last_os_error();
            if matches!(
                err.kind(),
                io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut | io::ErrorKind::Interrupted
            ) {
                return Ok(0);
            }
            return Err(err);
        }

        let received = n as usize;
        for i in 0..received {
            let reported_len = msgs[i].msg_len as usize;
            if reported_len > MAX_DATAGRAM_BYTES {
                metrics.truncated_datagrams.fetch_add(1, Ordering::Relaxed);
                metrics.malformed.fetch_add(1, Ordering::Relaxed);
                metrics.received.fetch_add(1, Ordering::Relaxed);
                continue;
            }
            if let Some(source) = sockaddr_to_std(&addrs[i], msgs[i].msg_hdr.msg_namelen) {
                on_datagram(source, &self.buffers[i][..reported_len]);
            }
        }
        Ok(received)
    }

    #[cfg(not(target_os = "linux"))]
    fn receive_batch(
        &mut self,
        _metrics: &Metrics,
        on_datagram: &mut impl FnMut(SocketAddr, &[u8]),
    ) -> io::Result<usize> {
        let mut count = 0usize;
        for _ in 0..32 {
            match self.socket.recv_from(&mut self.buffers[0]) {
                Ok((len, source)) => {
                    on_datagram(source, &self.buffers[0][..len]);
                    count += 1;
                    // Switch to non-blocking peek only after first packet? Keeping
                    // short read timeout bounds wait time on idle sockets.
                    if count == 1 {
                        let _ = self.socket.set_nonblocking(true);
                    }
                }
                Err(err)
                    if matches!(
                        err.kind(),
                        io::ErrorKind::WouldBlock
                            | io::ErrorKind::TimedOut
                            | io::ErrorKind::Interrupted
                    ) =>
                {
                    break;
                }
                Err(err) => {
                    if count > 0 {
                        let _ = self.socket.set_nonblocking(false);
                        let _ = self
                            .socket
                            .set_read_timeout(Some(Duration::from_millis(20)));
                    }
                    return Err(err);
                }
            }
        }
        if count > 0 {
            let _ = self.socket.set_nonblocking(false);
            let _ = self
                .socket
                .set_read_timeout(Some(Duration::from_millis(20)));
        }
        Ok(count)
    }

    fn poll_drops(&mut self, metrics: &Metrics) {
        self.last_drop_poll = Instant::now();
        #[cfg(target_os = "linux")]
        {
            if let Some(drops) = read_so_meminfo_drops(self.socket.as_raw_fd()) {
                let delta = drops.wrapping_sub(self.last_raw_drops);
                self.last_raw_drops = drops;
                if delta > 0 {
                    metrics
                        .kernel_drops
                        .fetch_add(u64::from(delta), Ordering::Relaxed);
                }
            }
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = metrics;
            let _ = self.last_raw_drops;
        }
    }
}

fn bind_socket(addr: SocketAddr, reuse_port: bool) -> io::Result<UdpSocket> {
    if !reuse_port {
        return UdpSocket::bind(addr);
    }
    #[cfg(unix)]
    {
        use std::os::fd::FromRawFd;
        let domain = match addr {
            SocketAddr::V4(_) => libc::AF_INET,
            SocketAddr::V6(_) => libc::AF_INET6,
        };
        #[cfg(target_os = "linux")]
        let sock_type = libc::SOCK_DGRAM | libc::SOCK_CLOEXEC;
        #[cfg(not(target_os = "linux"))]
        let sock_type = libc::SOCK_DGRAM;
        let fd = unsafe { libc::socket(domain, sock_type, 0) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        #[cfg(not(target_os = "linux"))]
        unsafe {
            let _ = libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
        }
        let socket = unsafe { UdpSocket::from_raw_fd(fd) };
        let one: libc::c_int = 1;
        unsafe {
            libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_REUSEADDR,
                (&one as *const libc::c_int).cast(),
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            );
            libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_REUSEPORT,
                (&one as *const libc::c_int).cast(),
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            );
        }
        bind_raw(fd, addr)?;
        Ok(socket)
    }
    #[cfg(not(unix))]
    {
        UdpSocket::bind(addr)
    }
}

#[cfg(unix)]
fn bind_raw(fd: libc::c_int, addr: SocketAddr) -> io::Result<()> {
    match addr {
        SocketAddr::V4(v4) => {
            let sin = libc::sockaddr_in {
                #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
                sin_len: std::mem::size_of::<libc::sockaddr_in>() as u8,
                sin_family: libc::AF_INET as libc::sa_family_t,
                sin_port: v4.port().to_be(),
                sin_addr: libc::in_addr {
                    s_addr: u32::from_ne_bytes(v4.ip().octets()),
                },
                sin_zero: [0; 8],
            };
            let rc = unsafe {
                libc::bind(
                    fd,
                    (&sin as *const libc::sockaddr_in).cast(),
                    std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
                )
            };
            if rc < 0 {
                return Err(io::Error::last_os_error());
            }
        }
        SocketAddr::V6(v6) => {
            let sin6 = libc::sockaddr_in6 {
                #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
                sin6_len: std::mem::size_of::<libc::sockaddr_in6>() as u8,
                sin6_family: libc::AF_INET6 as libc::sa_family_t,
                sin6_port: v6.port().to_be(),
                sin6_flowinfo: v6.flowinfo(),
                sin6_addr: libc::in6_addr {
                    s6_addr: v6.ip().octets(),
                },
                sin6_scope_id: v6.scope_id(),
            };
            let rc = unsafe {
                libc::bind(
                    fd,
                    (&sin6 as *const libc::sockaddr_in6).cast(),
                    std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
                )
            };
            if rc < 0 {
                return Err(io::Error::last_os_error());
            }
        }
    }
    Ok(())
}

fn configure_rcvbuf(socket: &UdpSocket, desired: usize) -> usize {
    let fd = socket.as_raw_fd();
    let req = desired.min(i32::MAX as usize) as libc::c_int;
    unsafe {
        let _ = libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_RCVBUF,
            (&req as *const libc::c_int).cast(),
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
    }
    let mut granted: libc::c_int = 0;
    let mut len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_RCVBUF,
            (&mut granted as *mut libc::c_int).cast(),
            &mut len,
        )
    };
    if rc == 0 && granted > 0 {
        granted as usize
    } else {
        0
    }
}

#[cfg(target_os = "linux")]
fn read_so_meminfo_drops(fd: libc::c_int) -> Option<u32> {
    // SO_MEMINFO returns an array of u32; index 5 is SK_MEMINFO_DROPS.
    const SK_MEMINFO_DROPS: usize = 5;
    let mut info = [0u32; 9];
    let mut len = std::mem::size_of_val(&info) as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_MEMINFO,
            info.as_mut_ptr().cast(),
            &mut len,
        )
    };
    if rc == 0 && (len as usize) >= (SK_MEMINFO_DROPS + 1) * std::mem::size_of::<u32>() {
        Some(info[SK_MEMINFO_DROPS])
    } else {
        None
    }
}

#[cfg(target_os = "linux")]
fn sockaddr_to_std(storage: &libc::sockaddr_storage, len: libc::socklen_t) -> Option<SocketAddr> {
    use std::net::{Ipv4Addr, Ipv6Addr, SocketAddrV4, SocketAddrV6};
    match i32::from(storage.ss_family) {
        libc::AF_INET if (len as usize) >= std::mem::size_of::<libc::sockaddr_in>() => {
            let sin: &libc::sockaddr_in =
                unsafe { &*(storage as *const _ as *const libc::sockaddr_in) };
            let ip = Ipv4Addr::from(sin.sin_addr.s_addr.to_ne_bytes());
            Some(SocketAddr::V4(SocketAddrV4::new(
                ip,
                u16::from_be(sin.sin_port),
            )))
        }
        libc::AF_INET6 if (len as usize) >= std::mem::size_of::<libc::sockaddr_in6>() => {
            let sin6: &libc::sockaddr_in6 =
                unsafe { &*(storage as *const _ as *const libc::sockaddr_in6) };
            let ip = Ipv6Addr::from(sin6.sin6_addr.s6_addr);
            Some(SocketAddr::V6(SocketAddrV6::new(
                ip,
                u16::from_be(sin6.sin6_port),
                sin6.sin6_flowinfo,
                sin6.sin6_scope_id,
            )))
        }
        _ => None,
    }
}

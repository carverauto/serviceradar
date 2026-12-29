// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Socket adapters below the common TLS and HTTP/2 stack.
//! Create one transport on each worker's current-thread runtime.

use std::{io, net::SocketAddr};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpStream;

#[cfg(target_os = "linux")]
mod uring;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Backend {
    Portable,
    Uring,
}

#[derive(Clone)]
pub struct Transport {
    #[cfg(target_os = "linux")]
    ring: Option<uring::Worker>,
}

impl Transport {
    /// No platform has qualified for io_uring yet. Avoid even attempting
    /// ring setup in deployments where the syscall may be disallowed.
    pub fn automatic() -> Self {
        Self {
            #[cfg(target_os = "linux")]
            ring: None,
        }
    }

    /// Exact selection for comparisons. A failed probe invalidates the run.
    pub fn for_comparison(backend: Backend) -> io::Result<Self> {
        #[cfg(not(target_os = "linux"))]
        if backend == Backend::Uring {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "io_uring needs Linux",
            ));
        }
        Ok(Self {
            #[cfg(target_os = "linux")]
            ring: (backend == Backend::Uring)
                .then(uring::Worker::new)
                .transpose()?,
        })
    }

    pub fn active_backend(&self) -> Backend {
        #[cfg(target_os = "linux")]
        if self.ring.is_some() {
            return Backend::Uring;
        }
        Backend::Portable
    }

    /// Cumulative userspace payload copies in this worker's TCP adapter,
    /// including cloned handles. Excludes kernel, TLS, HTTP/2 and codec work.
    pub fn copied_bytes(&self) -> u64 {
        #[cfg(target_os = "linux")]
        if let Some(worker) = &self.ring {
            return worker.copied_bytes();
        }
        0
    }

    pub async fn connect(
        &self,
        addr: SocketAddr,
    ) -> io::Result<impl AsyncRead + AsyncWrite + Unpin + Send + 'static + use<>> {
        // Use the same connect path and TCP settings for both adapters.
        let tcp = TcpStream::connect(addr).await?;
        tcp.set_nodelay(true)?;
        #[cfg(target_os = "linux")]
        if let Some(worker) = &self.ring {
            return Ok(Box::new(worker.attach(tcp.into_std()?)?) as Box<dyn Socket>);
        }
        Ok(Box::new(tcp) as Box<dyn Socket>)
    }
}

trait Socket: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Socket for T {}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{pin::Pin, task::Poll, time::Duration};
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt, ReadBuf},
        net::TcpListener,
        time::timeout,
    };

    async fn exercise(backend: Backend) -> io::Result<()> {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let addr = listener.local_addr()?;
        let transport = match backend {
            Backend::Portable => Transport::automatic(),
            Backend::Uring => Transport::for_comparison(backend)?,
        };
        assert_eq!(transport.active_backend(), backend);
        let observer = transport.clone();

        // Close more times than the ring's socket limit. The outstanding read
        // must neither strand admission credit nor consume the next reply.
        for _ in 0..130 {
            let mut client = transport.connect(addr).await?;
            let (mut peer, _) = listener.accept().await?;
            std::future::poll_fn(|cx| {
                let mut buf = [0u8; 1];
                assert!(
                    Pin::new(&mut client)
                        .poll_read(cx, &mut ReadBuf::new(&mut buf))
                        .is_pending()
                );
                Poll::Ready(())
            })
            .await;
            client.write_all(b"x").await?;
            client.flush().await?;
            assert_eq!(peer.read_u8().await?, b'x');
            drop(client);
            assert_eq!(peer.read(&mut [0u8; 1]).await?, 0);
        }

        let mut client = transport.connect(addr).await?;
        let (mut peer, _) = listener.accept().await?;
        let payload = (0..65_537).map(|i| (i % 251) as u8).collect::<Vec<_>>();
        let server = async {
            let mut received = Vec::new();
            peer.read_to_end(&mut received).await?;
            assert_eq!(received, payload);
            peer.write_all(&received).await?;
            peer.shutdown().await
        };
        let round_trip = async {
            client.write_all(&payload).await?;
            client.shutdown().await?;
            // A small destination must not discard the unread tail of a CQE.
            let mut prefix = [0; 3];
            client.read_exact(&mut prefix).await?;
            let mut rest = Vec::new();
            client.read_to_end(&mut rest).await?;
            assert_eq!(prefix, payload[..3]);
            assert_eq!(rest, payload[3..]);
            Ok(())
        };
        tokio::try_join!(server, round_trip)?;
        // Each probe sends one byte, followed by the two-way transfer. Short
        // reads and partial sends must not charge an entire buffer repeatedly.
        let expected = match backend {
            Backend::Portable => 0,
            Backend::Uring => 130 + 2 * payload.len() as u64,
        };
        assert_eq!(observer.copied_bytes(), expected);
        Ok(())
    }

    #[tokio::test]
    async fn portable_transfer_and_reconnect() -> io::Result<()> {
        timeout(Duration::from_secs(10), exercise(Backend::Portable)).await?
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    #[ignore = "requires io_uring in the worker's kernel and container policy"]
    async fn uring_transfer_and_reconnect() -> io::Result<()> {
        timeout(Duration::from_secs(10), exercise(Backend::Uring)).await?
    }
}

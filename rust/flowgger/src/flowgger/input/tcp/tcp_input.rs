use super::*;
use crate::flowgger::config::Config;
use crate::flowgger::decoder::{Decoder, RemoteAddrDecoder};
use crate::flowgger::encoder::Encoder;
#[cfg(feature = "capnp-recompile")]
use crate::flowgger::splitter::CapnpSplitter;
use crate::flowgger::splitter::{LineSplitter, NulSplitter, Splitter, SyslenSplitter};
use std::io::{BufReader, ErrorKind};
use std::net::{TcpListener, TcpStream};
use std::sync::mpsc::SyncSender;
use std::thread;
use std::time::Duration;

pub struct TcpInput {
    listen: String,
    tcp_config: TcpConfig,
    timeout: Option<Duration>,
}

impl TcpInput {
    pub fn new(config: &Config) -> TcpInput {
        let (tcp_config, listen, timeout) = config_parse(config);
        TcpInput {
            listen,
            tcp_config,
            timeout: Some(Duration::from_secs(timeout)),
        }
    }
}

impl Input for TcpInput {
    fn accept(
        &self,
        tx: SyncSender<Vec<u8>>,
        decoder: Box<dyn Decoder + Send>,
        encoder: Box<dyn Encoder + Send>,
    ) {
        let listener = TcpListener::bind(&self.listen as &str)
            .unwrap_or_else(|err| panic!("Unable to listen to {}: {err}", self.listen));
        for client in listener.incoming() {
            let client = match client {
                Ok(client) => client,
                Err(err)
                    if matches!(
                        err.kind(),
                        ErrorKind::Interrupted | ErrorKind::ConnectionAborted
                    ) =>
                {
                    continue;
                }
                Err(err) if listener_unusable(&err) => {
                    panic!("Unable to accept TCP connection on {}: {err}", self.listen)
                }
                Err(err) => {
                    eprintln!("Unable to accept TCP connection on {}: {err}", self.listen);
                    thread::sleep(ACCEPT_RETRY_DELAY);
                    continue;
                }
            };
            let _ = client.set_read_timeout(self.timeout);
            let tx = tx.clone();
            let tcp_config = self.tcp_config.clone();
            let (decoder, encoder) = (decoder.clone_boxed(), encoder.clone_boxed());
            if let Err(err) = thread::Builder::new().spawn(move || {
                handle_client(client, tx, decoder, encoder, tcp_config);
            }) {
                eprintln!(
                    "Unable to start TCP connection handler on {}: {err}",
                    self.listen
                );
                thread::sleep(ACCEPT_RETRY_DELAY);
            }
        }
    }
}

const ACCEPT_RETRY_DELAY: Duration = Duration::from_millis(100);

#[cfg(target_os = "linux")]
const ENOTSOCK: i32 = 88;
#[cfg(not(target_os = "linux"))]
const ENOTSOCK: i32 = 38;
const EBADF: i32 = 9;

fn listener_unusable(err: &std::io::Error) -> bool {
    err.kind() == ErrorKind::InvalidInput || matches!(err.raw_os_error(), Some(EBADF | ENOTSOCK))
}

#[cfg(feature = "capnp-recompile")]
pub fn get_capnp_splitter<T>(max_message_bytes: usize) -> Box<dyn Splitter<T>>
where
    T: std::io::Read,
{
    Box::new(CapnpSplitter::new(max_message_bytes)) as Box<dyn Splitter<_>>
}

#[cfg(not(feature = "capnp-recompile"))]
pub fn get_capnp_splitter(_max_message_bytes: usize) -> ! {
    panic!("Support for CapNProto is not compiled in")
}

fn handle_client(
    client: TcpStream,
    tx: SyncSender<Vec<u8>>,
    decoder: Box<dyn Decoder>,
    encoder: Box<dyn Encoder>,
    tcp_config: TcpConfig,
) {
    let remote_addr = match client.peer_addr() {
        Ok(peer_addr) => {
            eprintln!("Connection over TCP from [{peer_addr}]");
            Some(peer_addr.ip().to_string())
        }
        Err(_) => None,
    };
    let decoder = match remote_addr {
        Some(remote_addr) => {
            Box::new(RemoteAddrDecoder::new(decoder, remote_addr)) as Box<dyn Decoder>
        }
        None => decoder,
    };
    let reader = BufReader::new(client);
    let max_bytes = tcp_config.max_message_bytes;
    let splitter = match &tcp_config.framing as &str {
        "capnp" => get_capnp_splitter(max_bytes),
        "line" => Box::new(LineSplitter::new(max_bytes)) as Box<dyn Splitter<_>>,
        "syslen" => Box::new(SyslenSplitter::new(max_bytes)) as Box<dyn Splitter<_>>,
        "nul" => Box::new(NulSplitter::new(max_bytes)) as Box<dyn Splitter<_>>,
        _ => panic!("Unsupported framing scheme"),
    };
    splitter.run(reader, tx, decoder, encoder);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::flowgger::record::Record;
    use std::io::{Read, Write};
    use std::sync::mpsc::sync_channel;

    #[derive(Clone)]
    struct PassthroughDecoder;

    impl Decoder for PassthroughDecoder {
        fn decode(&self, line: &str) -> Result<Record, &'static str> {
            Ok(Record {
                ts: 1.0,
                hostname: "test".to_string(),
                remote_addr: None,
                facility: None,
                severity: None,
                appname: None,
                procid: None,
                msgid: None,
                msg: Some(line.to_string()),
                full_msg: None,
                sd: None,
            })
        }
    }

    #[derive(Clone)]
    struct MsgEncoder;

    impl Encoder for MsgEncoder {
        fn encode(&self, record: Record) -> Result<Vec<u8>, &'static str> {
            Ok(record.msg.unwrap_or_default().into_bytes())
        }
    }

    #[test]
    fn tcp_config_rejects_non_positive_max_message_bytes() {
        for value in ["0", "-1", "\"64\""] {
            let cfg =
                Config::from_string(&format!("[input]\nmax_message_bytes = {value}\n")).unwrap();
            let result = std::panic::catch_unwind(|| config_parse(&cfg));
            assert!(
                result.is_err(),
                "expected panic for input.max_message_bytes = {value}"
            );
        }
    }

    #[test]
    fn oversized_tcp_connection_closes_without_affecting_subsequent_connections() {
        let probe = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = probe.local_addr().unwrap();
        drop(probe);

        let cfg = Config::from_string(&format!(
            r#"
[input]
listen = "{addr}"
framing = "line"
max_message_bytes = 64
"#
        ))
        .unwrap();
        let input = TcpInput::new(&cfg);
        let (tx, rx) = sync_channel(8);

        thread::spawn(move || {
            input.accept(tx, Box::new(PassthroughDecoder), Box::new(MsgEncoder));
        });

        let connect = || {
            let deadline = std::time::Instant::now() + Duration::from_secs(2);
            loop {
                match TcpStream::connect(addr) {
                    Ok(stream) => return stream,
                    Err(_) if std::time::Instant::now() < deadline => {
                        thread::sleep(Duration::from_millis(10));
                    }
                    Err(err) => panic!("failed to connect to TcpInput on {addr}: {err}"),
                }
            }
        };

        // First connection sends an oversized line; server must close it and forward nothing.
        let mut oversized = connect();
        oversized
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let payload = vec![b'a'; 64 + 1024];
        let _ = oversized.write_all(&payload);
        let _ = oversized.write_all(b"\n");
        let _ = oversized.flush();

        let mut sink = [0u8; 16];
        match oversized.read(&mut sink) {
            Ok(0) | Err(_) => {}
            Ok(n) => panic!("unexpected bytes from server: {n}"),
        }
        assert!(
            rx.recv_timeout(Duration::from_millis(150)).is_err(),
            "oversized TCP message must not be forwarded"
        );

        // Second connection sends a valid line and must succeed normally.
        let mut valid = connect();
        valid
            .write_all(b"<14>1 2026-01-01T00:00:00Z host app - - - hello\n")
            .unwrap();
        valid.flush().unwrap();
        let received = rx
            .recv_timeout(Duration::from_secs(2))
            .expect("valid TCP message must be forwarded");
        assert_eq!(received, b"<14>1 2026-01-01T00:00:00Z host app - - - hello");
    }
}

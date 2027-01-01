use super::*;
use crate::flowgger::config::Config;
use crate::flowgger::decoder::{Decoder, RemoteAddrDecoder};
use crate::flowgger::encoder::Encoder;
use crate::flowgger::splitter::{
    CapnpSplitter, LineSplitter, NulSplitter, Splitter, SyslenSplitter,
};
use may::net::{TcpListener, TcpStream};
use std::io::BufReader;
use std::net::SocketAddr;
use std::sync::mpsc::SyncSender;

pub struct TcpCoInput {
    listen: String,
    tcp_config: TcpConfig,
}

impl TcpCoInput {
    pub fn new(config: &Config) -> TcpCoInput {
        let (tcp_config, listen, _timeout) = config_parse(&config);
        TcpCoInput { listen, tcp_config }
    }
}

impl Input for TcpCoInput {
    fn accept(
        &self,
        tx: SyncSender<Vec<u8>>,
        decoder: Box<Decoder + Send>,
        encoder: Box<Encoder + Send>,
    ) {
        let tcp_config = self.tcp_config.clone();
        may::config().set_workers(tcp_config.threads);

        let listen: SocketAddr = self.listen.parse().unwrap();
        let listener = TcpListener::bind(&listen).unwrap();

        while let Ok((socket, _)) = listener.accept() {
            let tx = tx.clone();
            let (decoder, encoder) = (decoder.clone_boxed(), encoder.clone_boxed());
            let tcp_config = tcp_config.clone();
            go!(move || {
                handle_client(socket, tx, decoder, encoder, tcp_config);
            });
        }
    }
}

fn handle_client(
    client: TcpStream,
    tx: SyncSender<Vec<u8>>,
    decoder: Box<Decoder>,
    encoder: Box<Encoder>,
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
        Some(remote_addr) => Box::new(RemoteAddrDecoder::new(decoder, remote_addr)) as Box<Decoder>,
        None => decoder,
    };
    let reader = BufReader::new(client);
    let max_bytes = tcp_config.max_message_bytes;
    let splitter = match &tcp_config.framing as &str {
        "capnp" => Box::new(CapnpSplitter::new(max_bytes)) as Box<Splitter<_>>,
        "line" => Box::new(LineSplitter::new(max_bytes)) as Box<Splitter<_>>,
        "syslen" => Box::new(SyslenSplitter::new(max_bytes)) as Box<Splitter<_>>,
        "nul" => Box::new(NulSplitter::new(max_bytes)) as Box<Splitter<_>>,
        _ => panic!("Unsupported framing scheme"),
    };
    splitter.run(reader, tx, decoder, encoder);
}

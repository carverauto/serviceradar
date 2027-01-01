use super::Input;
use crate::flowgger::config::Config;
use crate::flowgger::decoder::Decoder;
use crate::flowgger::encoder::Encoder;
#[cfg(feature = "capnp-recompile")]
use crate::flowgger::splitter::CapnpSplitter;
use crate::flowgger::splitter::{
    LineSplitter, NulSplitter, Splitter, SyslenSplitter, parse_max_message_bytes,
};
use std::io::{BufReader, stdin};
use std::sync::mpsc::SyncSender;

const DEFAULT_FRAMING: &str = "line";

#[derive(Clone)]
pub struct StdinConfig {
    framing: String,
    max_message_bytes: usize,
}

pub struct StdinInput {
    stdin_config: StdinConfig,
}

impl StdinInput {
    pub fn new(config: &Config) -> StdinInput {
        let framing = config
            .lookup("input.framing")
            .map_or(DEFAULT_FRAMING, |x| {
                x.as_str()
                    .expect(r#"input.framing must be a string set to "line", "nul" or "syslen""#)
            })
            .to_owned();
        let max_message_bytes = parse_max_message_bytes(config);
        let stdin_config = StdinConfig {
            framing,
            max_message_bytes,
        };
        StdinInput { stdin_config }
    }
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

impl Input for StdinInput {
    fn accept(
        &self,
        tx: SyncSender<Vec<u8>>,
        decoder: Box<dyn Decoder + Send>,
        encoder: Box<dyn Encoder + Send>,
    ) {
        let reader = BufReader::new(stdin());
        let max_bytes = self.stdin_config.max_message_bytes;
        let splitter = match &self.stdin_config.framing as &str {
            "capnp" => get_capnp_splitter(max_bytes),
            "line" => Box::new(LineSplitter::new(max_bytes)) as Box<dyn Splitter<_>>,
            "syslen" => Box::new(SyslenSplitter::new(max_bytes)) as Box<dyn Splitter<_>>,
            "nul" => Box::new(NulSplitter::new(max_bytes)) as Box<dyn Splitter<_>>,
            _ => panic!("Unsupported framing scheme"),
        };
        splitter.run(reader, tx, decoder, encoder);
    }
}

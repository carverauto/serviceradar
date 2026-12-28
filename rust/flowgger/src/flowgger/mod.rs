#[cfg(not(test))]
mod config;
#[cfg(not(test))]
mod decoder;
#[cfg(not(test))]
mod encoder;
mod grpc;
#[cfg(not(test))]
mod input;
#[cfg(not(test))]
mod merger;
#[cfg(not(test))]
mod output;

#[cfg(test)]
pub mod config;
#[cfg(test)]
pub mod decoder;
#[cfg(test)]
pub mod encoder;
#[cfg(test)]
pub mod input;
#[cfg(test)]
pub mod merger;
#[cfg(test)]
pub mod output;

#[cfg(feature = "nats-output")]
pub mod normalized;
mod record;
mod splitter;
#[cfg(feature = "tls")]
mod tls_utils;
mod utils;

#[cfg(all(test, feature = "syslog", feature = "gelf"))]
mod listener_tests;
#[cfg(test)]
mod test_fuzzer;

use std::io::{Write, stderr};

#[cfg(feature = "capnp-recompile")]
extern crate capnp;
extern crate clap;
extern crate flate2;
#[cfg(feature = "file")]
extern crate glob;
#[cfg(feature = "kafka-output")]
extern crate kafka;
#[cfg(feature = "file")]
extern crate notify;
extern crate rand;
#[cfg(feature = "redis-input")]
extern crate redis;
#[cfg(feature = "tls")]
extern crate rustls;
#[cfg(feature = "tls")]
extern crate rustls_pemfile;
#[cfg(feature = "gelf")]
extern crate serde_json;
extern crate time;
extern crate toml;

use self::config::Config;
#[cfg(all(feature = "rfc3164", feature = "rfc5424"))]
use self::decoder::AutoDecoder;
#[cfg(feature = "gelf")]
use self::decoder::GelfDecoder;
#[cfg(feature = "ltsv")]
use self::decoder::LTSVDecoder;
#[cfg(feature = "rfc3164")]
use self::decoder::RFC3164Decoder;
#[cfg(feature = "rfc5424")]
use self::decoder::RFC5424Decoder;
use self::decoder::{Decoder, InvalidDecoder};
#[cfg(feature = "capnp-recompile")]
use self::encoder::CapnpEncoder;
use self::encoder::Encoder;
#[cfg(feature = "gelf")]
use self::encoder::GelfEncoder;
#[cfg(feature = "ltsv")]
use self::encoder::LTSVEncoder;
#[cfg(feature = "passthrough")]
use self::encoder::PassthroughEncoder;
#[cfg(feature = "rfc3164")]
use self::encoder::RFC3164Encoder;
#[cfg(feature = "rfc5424")]
use self::encoder::RFC5424Encoder;
#[cfg(feature = "file")]
use self::input::FileInput;
#[cfg(feature = "redis-input")]
use self::input::RedisInput;
#[cfg(feature = "tls")]
use self::input::TlsInput;
use self::input::{Input, StdinInput};
#[cfg(feature = "coroutines")]
use self::input::{TcpCoInput, TlsCoInput};
#[cfg(feature = "syslog")]
use self::input::{TcpInput, UdpInput};
use self::merger::{LineMerger, Merger, NulMerger, SyslenMerger};
#[cfg(feature = "file")]
use self::output::FileOutput;
#[cfg(feature = "kafka-output")]
use self::output::KafkaOutput;
#[cfg(feature = "tls")]
use self::output::TlsOutput;
use self::output::{DebugOutput, Output};
use std::sync::mpsc::{Receiver, SyncSender, sync_channel};
use std::sync::{Arc, Mutex};
use std::{collections::HashSet, panic, thread};

#[cfg(feature = "nats-output")]
use self::normalized::Normalization;
/// Normalizing at the collector needs the NATS output, so without it there is
/// no value of this type and the pipeline always publishes its configured format.
#[cfg(not(feature = "nats-output"))]
type Normalization = std::convert::Infallible;

const DEFAULT_INPUT_FORMAT: &str = "auto";
const DEFAULT_INPUT_TYPE: &str = "syslog-tls";
/// The address UDP and TCP inputs bind when `listen` is omitted.
pub const DEFAULT_SYSLOG_LISTEN: &str = "0.0.0.0:514";
const DEFAULT_OUTPUT_FORMAT: &str = "rfc5424";
const DEFAULT_OUTPUT_FRAMING: &str = "noop";
#[cfg(feature = "kafka-output")]
const DEFAULT_OUTPUT_TYPE: &str = "kafka";
#[cfg(not(feature = "kafka-output"))]
const DEFAULT_OUTPUT_TYPE: &str = "tls";
const DEFAULT_QUEUE_SIZE: usize = 10_000_000;

mod factory;
#[cfg(all(feature = "file", test))]
pub use factory::get_output_file;
use factory::*;
#[cfg(all(feature = "rfc3164", test))]
pub use factory::{get_decoder_rfc3164, get_encoder_rfc3164};

/// Validate that the time format used are in
/// conform to https://docs.rs/time/0.3.7/time/format_description/index.html
///
/// This is to raise a warning to users that are still using the old format from
/// `chrono` library.
///
/// If '%' is still desirable to be part of the time format string, it needs to be escaped, like:
///     file_rotation_timeformat = "[year][month][day]\\%T[hour][minute]Z"
///     This will result in a file with name: "20220425%T1043Z"
///
/// # Paramters
/// - `name`: the name of the param. Like `file_rotation_timeformat`
/// - `time_format`: the format to be validated
/// - `time_format_default`: the default value to use if `time_format` is invalid
///
/// # Returns
/// Return an `String` which is the same value as `time_format` if valid
///     or `time_format_default`
///
pub fn validate_time_format_input(
    name: &str,
    time_format: &str,
    time_format_default: String,
) -> String {
    if time_format.matches("%").count() != time_format.matches("\\%").count() {
        let _ = writeln!(
            stderr(),
            "WARNING: Wrong {name} value received: {time_format}.\n\
            From version \"0.3.0\" forward the time format needs to be compliant with:\n\
            https://docs.rs/time/0.3.7/time/format_description/index.html \n\
            Will use the default one: {time_format_default}. If you want to use %, you need to escape it (\\\\%)\n"
        );
        time_format_default
    } else {
        //replacing the escaped chars so the file has the correct name
        time_format.replace("\\%", "%").to_string()
    }
}

pub fn start(config_file: &str) {
    let config = match Config::from_path(config_file) {
        Ok(config) => config,
        Err(e) => panic!("Unable to read the config file [{}]: {}", config_file, e),
    };
    start_with_grpc(config, true, None);
}

fn parse_embedded_config(config_toml: &str) -> Config {
    match Config::from_string(config_toml) {
        Ok(config) => config,
        Err(e) => panic!("Unable to parse the flowgger config: {}", e),
    }
}

/// Start the syslog pipeline from TOML text when the embedding application owns
/// its health listener.
pub fn start_pipeline(config_toml: &str) {
    start_with_grpc(parse_embedded_config(config_toml), false, None);
}

/// Start the OTLP syslog publisher with a live ruleset. The default
/// mapping handles records received before the first ruleset arrives.
#[cfg(feature = "nats-output")]
pub fn start_normalized_pipeline(config_toml: &str, normalization: Normalization) {
    start_with_grpc(
        parse_embedded_config(config_toml),
        false,
        Some(normalization),
    );
}

#[cfg(feature = "nats-output")]
fn normalized_encoder(config: &Config, normalization: &Normalization) -> Box<dyn Encoder + Send> {
    Box::new(normalized::NormalizedEncoder::new(config, normalization)) as Box<dyn Encoder + Send>
}

#[cfg(not(feature = "nats-output"))]
fn normalized_encoder(_config: &Config, normalization: &Normalization) -> Box<dyn Encoder + Send> {
    match *normalization {}
}

/// Preserve the native health endpoint's TLS policy on an embedding application's listener.
pub fn health_tls_config(
    config_toml: &str,
) -> anyhow::Result<Option<tonic::transport::ServerTlsConfig>> {
    grpc::tls_config(&Config::from_string(config_toml)?)
}

fn start_with_grpc(config: Config, grpc_enabled: bool, normalization: Option<Normalization>) {
    let output_format = output_format(&config);
    let output_type = config
        .lookup("output.type")
        .map_or(DEFAULT_OUTPUT_TYPE, |x| {
            x.as_str().expect("output.type must be a string")
        });
    #[cfg(feature = "nats-output")]
    let normalization = match output_type {
        "nats" => Some(normalization.unwrap_or_default()),
        _ if normalization.is_some() => {
            panic!("Syslog rule evaluation requires output.type = nats")
        }
        _ => None,
    };
    let listeners = configured_listeners(&config, normalization.as_ref());
    let output = get_output(output_type, &config);
    let output_framing = match config.lookup("output.framing") {
        Some(framing) => framing.as_str().expect("output.framing must be a string"),
        None => match (output_format, output_type) {
            ("capnp", _) | (_, "kafka") | (_, "nats") => "noop",
            (_, "debug") | ("ltsv", _) => "line",
            ("gelf", _) => "nul",
            _ => DEFAULT_OUTPUT_FRAMING,
        },
    };
    let merger: Option<Box<dyn Merger>> = match output_framing {
        "noop" | "nop" | "none" => None,
        "capnp" => None,
        "line" => Some(Box::new(LineMerger::new(&config)) as Box<dyn Merger>),
        "nul" => Some(Box::new(NulMerger::new(&config)) as Box<dyn Merger>),
        "syslen" => Some(Box::new(SyslenMerger::new(&config)) as Box<dyn Merger>),
        _ => panic!("Invalid framing type: {}", output_framing),
    };
    let queue_size = config
        .lookup("input.queuesize")
        .map_or(DEFAULT_QUEUE_SIZE, |x| {
            x.as_integer()
                .expect("input.queuesize must be a size integer") as usize
        });
    let (tx, rx): (SyncSender<Vec<u8>>, Receiver<Vec<u8>>) = sync_channel(queue_size);
    let arx = Arc::new(Mutex::new(rx));

    if grpc_enabled {
        grpc::maybe_spawn(&config);
    }
    output.start(arx, merger);
    run_listeners(listeners, tx);
}

struct Listener {
    name: String,
    input: Box<dyn Input>,
    decoder: Box<dyn Decoder + Send>,
    encoder: Box<dyn Encoder + Send>,
}

fn configured_listeners(config: &Config, normalization: Option<&Normalization>) -> Vec<Listener> {
    let mut sockets = HashSet::new();
    config
        .input_configs()
        .expect("Invalid listener configuration")
        .into_iter()
        .map(|config| {
            let input_type = config.lookup("input.type").map_or(DEFAULT_INPUT_TYPE, |x| {
                x.as_str().expect("input.type must be a string")
            });
            let input = get_input(input_type, &config);
            let socket =
                match input_type {
                    "udp" => Some(("udp", DEFAULT_SYSLOG_LISTEN)),
                    "tcp" | "syslog-tcp" | "tcp_co" | "tcpco" | "syslog-tcp_co"
                    | "syslog-tcpco" => Some(("tcp", DEFAULT_SYSLOG_LISTEN)),
                    "tls" | "syslog-tls" | "tls_co" | "tlsco" | "syslog-tls_co"
                    | "syslog-tlsco" => Some(("tcp", "0.0.0.0:6514")),
                    _ => None,
                };
            let name = if let Some((transport, default_listen)) = socket {
                let listen = config.lookup("input.listen").map_or(default_listen, |x| {
                    x.as_str().expect("input.listen must be an ip:port string")
                });
                assert!(
                    sockets.insert((transport.to_owned(), listen.to_owned())),
                    "Duplicate input listener: {transport} {listen}"
                );
                format!("{input_type} {listen}")
            } else {
                input_type.to_owned()
            };
            Listener {
                name,
                input,
                decoder: configured_decoder(&config),
                encoder: match normalization {
                    Some(normalization) => normalized_encoder(&config, normalization),
                    None => configured_encoder(&config),
                },
            }
        })
        .collect()
}

fn configured_decoder(config: &Config) -> Box<dyn Decoder + Send> {
    let input_format = config
        .lookup("input.format")
        .map_or(DEFAULT_INPUT_FORMAT, |x| {
            x.as_str().expect("input.format must be a string")
        });
    match input_format {
        _ if input_format == "capnp" => {
            Box::new(InvalidDecoder::new(config)) as Box<dyn Decoder + Send>
        }
        "gelf" => get_gelf_decoder(config),
        "ltsv" => get_ltvs_decoder(config),
        "rfc5424" => get_decoder_rfc5424(config),
        "rfc3164" => get_decoder_rfc3164(config),
        "auto" => get_decoder_auto(config),
        _ => panic!("Unknown input format: {}", input_format),
    }
}

fn output_format(config: &Config) -> &str {
    config
        .lookup("output.format")
        .map_or(DEFAULT_OUTPUT_FORMAT, |x| {
            x.as_str().expect("output.format must be a string")
        })
}

fn configured_encoder(config: &Config) -> Box<dyn Encoder + Send> {
    match output_format(config) {
        "capnp" => get_capnp_encoder(config),
        "gelf" | "json" => get_gelf_encoder(config),
        "ltsv" => get_ltvs_encoder(config),
        "rfc3164" => get_encoder_rfc3164(config),
        "rfc5424" => get_encoder_rfc5424(config),
        "passthrough" => get_encoder_passthrough(config),
        other => panic!("Unknown output format: {other}"),
    }
}

fn run_listeners(mut listeners: Vec<Listener>, tx: SyncSender<Vec<u8>>) {
    if listeners.len() == 1 {
        let listener = listeners.pop().unwrap();
        listener
            .input
            .accept(tx, listener.decoder, listener.encoder);
        return;
    }

    // Forward any listener failure to the pipeline owner. A detached panic would leave
    // the other listeners and the embedding application's health endpoint running.
    let (completed_tx, completed_rx) = std::sync::mpsc::channel();
    for (index, listener) in listeners.into_iter().enumerate() {
        let tx = tx.clone();
        let completed_tx = completed_tx.clone();
        thread::Builder::new()
            .name(format!("flowgger-input-{index}"))
            .spawn(move || {
                let result = panic::catch_unwind(panic::AssertUnwindSafe(|| {
                    listener
                        .input
                        .accept(tx, listener.decoder, listener.encoder);
                }));
                let _ = completed_tx.send((listener.name, result));
            })
            .expect("Unable to start input listener");
    }
    drop(tx);
    drop(completed_tx);
    let (name, result) = completed_rx
        .recv()
        .expect("Input listener supervisor stopped");
    match result {
        Ok(()) => panic!("Input listener {name} exited unexpectedly"),
        Err(cause) => panic::resume_unwind(cause),
    }
}

#[cfg(test)]
mod tests {
    use super::validate_time_format_input;

    #[test]
    fn test_invalid_time_format() {
        let default_value = "DEFAULT VALUE";
        let time_format = validate_time_format_input(
            "file_rotation_timeformat",
            "%Y%M",
            default_value.to_string(),
        );

        assert!(time_format.eq(default_value));
    }

    #[test]
    fn test_valid_time_format() {
        let input_time_format = "[year][month]]";
        let time_format = validate_time_format_input(
            "file_rotation_timeformat",
            input_time_format,
            "default_value".to_string(),
        );

        assert!(time_format.eq(input_time_format));
    }

    #[test]
    fn test_valid_time_format_escaped() {
        let input_time_format = "[year]\\%T[month]]";
        let input_time_format_without_escaped_char = "[year]%T[month]]";
        let time_format = validate_time_format_input(
            "file_rotation_timeformat",
            input_time_format,
            "default_value".to_string(),
        );

        assert!(time_format.eq(input_time_format_without_escaped_char));
    }
}

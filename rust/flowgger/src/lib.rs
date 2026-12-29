#[cfg(feature = "coroutines")]
#[macro_use]
extern crate may;

#[cfg(feature = "capnp-recompile")]
pub mod record_capnp;

#[cfg(all(test, feature = "nats-output"))]
#[path = "../../jetstream-push/tests/support/allocations.rs"]
mod allocations;

pub mod flowgger;

pub use flowgger::{DEFAULT_SYSLOG_LISTEN, health_tls_config, start_pipeline};
#[cfg(feature = "nats-output")]
pub use flowgger::{normalized, start_normalized_pipeline};

/// Start a flowgger instance starting from a file path
///
/// # Parameters
/// - `config_file`: path to a configuration file in &str format
///
/// # Panics
/// This panics when the configuration file was not able to be parsed, when there's non supported input/outputs or encoder/decoders in the configuration
/// file.
pub fn start(config_file: &str) {
    flowgger::start(config_file);
}

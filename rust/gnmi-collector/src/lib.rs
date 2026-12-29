//! Rust gNMI client and native metrics projection.

pub mod gnmi_ext {
    tonic::include_proto!("gnmi_ext");
}
pub mod gnmi {
    tonic::include_proto!("gnmi");
}

pub mod batch;
mod batch_wire;
mod config;
mod grpc_frame;
pub mod projection;
mod wire;

mod client;
pub use client::Subscription;
pub use config::{Event, LeafSelection, Profile, SessionConfig};

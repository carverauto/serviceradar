//! Rust gNMI client and native metrics projection.

pub mod gnmi_ext {
    tonic::include_proto!("gnmi_ext");
}
pub mod gnmi {
    tonic::include_proto!("gnmi");
}

pub mod batch;
pub mod projection;
pub mod transport;

mod client;
pub use client::{Event, Subscription};

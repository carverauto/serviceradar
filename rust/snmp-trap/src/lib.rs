//! The parts of the SNMP trap engine that need no I/O.
//!
//! Trapd currently uses only the decoder. A receive worker can drive the full
//! engine with datagrams and elapsed time:
//!
//! 1. [`Trap::decode`] reads a datagram and borrows from it.
//! 2. The worker writes the trap's record.
//! 3. [`Batcher`] collects records and hands out batches to publish.
//! 4. [`InformTracker`] recognises repeated informs and gives the answer to an
//!    inform when its batch is stored.
//!
//! Nothing here opens a socket, reads a clock or takes a lock. Time is a
//! [`Duration`](std::time::Duration) since any fixed moment that the worker
//! chooses, and it must not run backwards. Decoding allocates nothing. Batching
//! allocates nothing for records of at most [`Batcher::MAX_BYTES`], once the batch
//! buffers and queues have grown.
//!
//! Community strings are secret. The decoder skips the one in the message header
//! and withholds the value of `snmpTrapCommunity`. The answer to an inform has to
//! repeat them, so its bytes must never be logged or stored.

mod batcher;
mod ber;
mod block;
mod decoder;
mod inform;
mod oid;
mod value;

pub use batcher::{Batch, BatchId, Batcher};
pub use ber::Error;
pub use block::Block;
pub use decoder::{Inform, Pdu, Trap, TrapOid, TrapV1, Undecoded, Varbind, Varbinds, Version};
pub use inform::{Answer, Arrival, InformTracker};
pub use oid::Oid;
pub use value::{Type, Value};

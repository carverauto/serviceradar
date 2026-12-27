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
mod catalog;
mod decoder;
mod format;
mod inform;
mod oid;
mod otlp;
mod partition;
mod translate;
mod value;

pub use batcher::{Batch, BatchId, Batcher};
pub use ber::Error;
pub use block::Block;
pub use catalog::{LayeredCatalog, catalog_digest_hex};
pub use decoder::{Inform, Pdu, Trap, TrapOid, TrapV1, Undecoded, Varbind, Varbinds, Version};
pub use format::{display_value, raw_hex, readable_octets, readable_value, type_name};
pub use inform::{Answer, Arrival, InformTracker};
pub use oid::Oid;
pub use otlp::{
    CollectorInfo, LOG_SCHEMA_HEADER, OTLP_NORMALIZED_SCHEMA, compress_otlp_batch,
    encode_log_record_entry, wrap_scope_logs_request,
};
pub use partition::{
    PartitionTokenError, SNMP_TRAPS_SUBJECT_PREFIX, decode_partition_token, encode_partition_token,
    encode_partition_token_into, parse_trap_subject_partition, trap_subject,
};
pub use translate::{
    DEFAULT_OVERSIZED_LIMIT, TranslatedTrap, TranslatedVarbind, TrapIdentity, TrapV1Fields,
    severity_to_otlp, translate_trap, translate_trap_with_limit,
};
pub use value::{Type, Value};

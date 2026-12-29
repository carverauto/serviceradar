//! Immutable wire data for one normalized batch, reused across ACK retries.

use super::*;
use prost::bytes::Bytes;

const PREFIX: &[u8] = b"flowgger-";

pub(super) struct Message {
    pub(super) payload: Bytes,
    ruleset: String,
    message_id: [u8; PREFIX.len() + 32],
}

impl Message {
    pub(super) fn new(batch: Batch, ids: &mut IngressIdGenerator) -> Self {
        let mut message_id = [0; PREFIX.len() + 32];
        let (prefix, suffix) = message_id.split_at_mut(PREFIX.len());
        prefix.copy_from_slice(PREFIX);
        ids.next_into(suffix.try_into().expect("32-byte ingress ID"));
        Self {
            // We always share ownership with the I/O thread and retain the
            // original bytes for retries. Establish that owner once here.
            // Bytes::from(Vec) defers allocation until first clone for a full Vec.
            payload: Bytes::from_owner(batch.payload),
            ruleset: batch.ruleset,
            message_id,
        }
    }

    pub(super) fn id(&self) -> &str {
        std::str::from_utf8(&self.message_id).expect("ASCII ingress ID")
    }

    pub(super) async fn publish(
        &self,
        push: &PushClient,
        config: &NATSConfig,
    ) -> Result<(), PublishFailure> {
        let (schema, version) = normalized::SCHEMA_HEADER;
        let headers = [
            (
                b"Content-Type".as_slice(),
                b"application/x-protobuf".as_slice(),
            ),
            (schema.as_bytes(), version.as_bytes()),
            (
                normalized::RULESET_HEADER.as_bytes(),
                self.ruleset.as_bytes(),
            ),
        ];
        let count = if self.ruleset.is_empty() { 2 } else { 3 };
        // Start the clock before submission. Only an attempted publish
        // could have been stored without a corresponding ACK reaching us.
        let started = Instant::now();
        push.publish(
            config.subject.as_bytes(),
            config.stream.as_bytes(),
            config.domain.as_deref().map(str::as_bytes),
            &self.message_id,
            &headers[..count],
            self.payload.clone(),
            config.timeout,
        )
        .await
        .map(|_| ())
        .map_err(|error| PublishFailure::new(error, started))
    }
}

impl PublishFailure {
    fn new(error: PushError, started: Instant) -> Self {
        let attempted = error.was_attempted();
        Self {
            stage: if attempted {
                PublishStage::Acknowledgment
            } else {
                PublishStage::Send
            },
            possible_store_started: attempted.then_some(started),
            error,
        }
    }
}

# async-nats 0.53.0

The library sources come from the published `async-nats-0.53.0.crate` with
SHA-256 `486635b3139935dcea5b88d219c5998aefa3c5b99e9a204312b93ac3aa10b30f`.
The license is from the package's source commit
`808c149028166135f2cdcf50151fbebacc61cac8`. This copy includes the library
and its runtime manifest. The root Cargo patch selects it for Cargo and Bazel.

The patch adds `ConnectOptions::tls_crypto_provider` and threads it to the
default rustls configuration builder. It lets the collectors add a hybrid
key-exchange group and keeps async-nats responsible for reloading trust roots
and client credentials on each TLS connect. The normal TLS selection and
explicit `tls_client_config` behavior are unchanged.

The patch also prunes closed `oneshot::Sender` entries from
`ConnectionHandler`'s request `Multiplexer::senders` map both on reconnect
and periodically every 256 request inserts (backporting the leak fix merged
upstream in `nats-io/nats.rs#1641` after `0.53.0` was published). This prevents
unbounded memory growth when request/reply callers (such as JetStream `PubAck`
waiters) time out and drop their receivers without the client disconnecting,
while keeping open in-flight requests intact across reconnects.

Remove the path patch and refresh the crate mirror when the registry client
offers an equivalent provider option and multiplexer cleanup.

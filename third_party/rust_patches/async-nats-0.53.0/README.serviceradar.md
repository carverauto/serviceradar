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

Remove the path patch and refresh the crate mirror when the registry client
offers an equivalent provider option.

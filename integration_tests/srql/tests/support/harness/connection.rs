use anyhow::Context;
use srql::db::PgRustlsConnect;
use std::{
    env,
    fs::{self, File, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
    process,
    sync::atomic::{AtomicU64, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};
use tokio::task::JoinHandle;
use tokio_postgres::{Client, Config as PgConfig, NoTls};

static TEMP_CA_SEQUENCE: AtomicU64 = AtomicU64::new(0);

pub(super) async fn connect_with_tls(
    config: PgConfig,
    label: &str,
    tls_config: &FixtureTlsConfig,
) -> anyhow::Result<(Client, JoinHandle<()>)> {
    let label = label.to_string();
    if let Some(connector) = tls_config.connector()? {
        let (client, connection) = config.connect(connector).await?;
        let task = tokio::spawn(async move {
            if let Err(err) = connection.await {
                eprintln!("{label} connection closed with error: {err}");
            }
        });
        Ok((client, task))
    } else {
        let (client, connection) = config.connect(NoTls).await?;
        let task = tokio::spawn(async move {
            if let Err(err) = connection.await {
                eprintln!("{label} connection closed with error: {err}");
            }
        });
        Ok((client, task))
    }
}

/// The fixture's TLS material, as PEM CONTENT.
///
/// It used to be paths, which is why this file carried machinery to turn a PEM into a temporary
/// file: `PGSSLROOTCERT` was a path, `SRQL_TEST_DATABASE_CA_CERT` was either a path or PEM, and
/// the consumer only accepted a path. srql now takes content, so all of that is gone -- along
/// with the four variables, which could each disagree about which server was being verified.
pub(super) struct FixtureTlsConfig {
    pub(super) ca_pem: Option<Vec<u8>>,
    pub(super) client_cert_pem: Option<Vec<u8>>,
    pub(super) client_key_pem: Option<Vec<u8>>,
    pub(super) server_name: Option<String>,
}

impl FixtureTlsConfig {
    /// Resolved by srql's own code, not a second implementation. The harness must verify the
    /// fixture exactly as the service does, or it proves the wrong thing.
    pub(super) fn from_env() -> anyhow::Result<Self> {
        let tls = srql::config::DatabaseTls::resolve()?;
        Ok(Self {
            ca_pem: tls.ca_pem,
            client_cert_pem: tls.client_cert_pem,
            client_key_pem: tls.client_key_pem,
            server_name: tls.server_name,
        })
    }

    /// Built by srql's shared builder, so the harness's connection verifies the fixture by
    /// exactly the code path the service uses.
    fn connector(&self) -> anyhow::Result<Option<PgRustlsConnect>> {
        let Some(ca) = self.ca_pem.as_deref() else {
            return Ok(None);
        };

        Ok(Some(srql::tls::postgres_connector(
            ca,
            self.client_cert_pem.as_deref(),
            self.client_key_pem.as_deref(),
            self.server_name.as_deref(),
        )?))
    }
}

struct TemporaryCaCert {
    path: PathBuf,
    pending_file: Option<File>,
}

impl TemporaryCaCert {
    fn materialize(contents: &str) -> anyhow::Result<Self> {
        const CREATE_ATTEMPTS: usize = 16;

        for _ in 0..CREATE_ATTEMPTS {
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos();
            let sequence = TEMP_CA_SEQUENCE.fetch_add(1, Ordering::Relaxed);
            let path = env::temp_dir().join(format!(
                "srql-test-ca-{}-{nanos}-{sequence}.crt",
                process::id()
            ));

            let mut options = OpenOptions::new();
            options.write(true).create_new(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                options.mode(0o600);
            }

            let file = match options.open(&path) {
                Ok(file) => file,
                Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(err) => {
                    return Err(err).with_context(|| {
                        format!(
                            "failed to create temporary fixture CA in {}",
                            env::temp_dir().display()
                        )
                    });
                }
            };

            let mut cert = Self {
                path,
                pending_file: Some(file),
            };

            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                fs::set_permissions(&cert.path, fs::Permissions::from_mode(0o600))
                    .context("failed to restrict temporary fixture CA permissions")?;
            }

            cert.pending_file
                .as_mut()
                .expect("temporary fixture CA file should remain open during setup")
                .write_all(contents.as_bytes())
                .context("failed to write temporary fixture CA")?;
            drop(cert.pending_file.take());
            return Ok(cert);
        }

        anyhow::bail!("failed to allocate a unique temporary fixture CA path")
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TemporaryCaCert {
    fn drop(&mut self) {
        drop(self.pending_file.take());
        let _ = fs::remove_file(&self.path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn materialized_ca_is_private_and_removed_on_drop() {
        let cert = TemporaryCaCert::materialize(
            "-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----",
        )
        .unwrap();
        let path = cert.path().to_path_buf();

        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            "-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(&path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }

        drop(cert);
        assert!(!path.exists());
    }

    #[test]
    fn materialized_ca_is_removed_during_unwind() {
        let mut path = None;
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let cert = TemporaryCaCert::materialize(
                "-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----",
            )
            .unwrap();
            path = Some(cert.path().to_path_buf());
            panic!("exercise temporary CA cleanup during unwind");
        }));

        assert!(result.is_err());
        assert!(!path.unwrap().exists());
    }
}

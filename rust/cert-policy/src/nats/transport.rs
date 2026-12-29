//! Construct the authenticated NATS client and report its connection state.

use super::{
    EnforcementStatus, Guard, LocalLeafBinding, ManagedPolicy, Result, checked_addresses, monitor,
};
use crate::{PolicyVerifier, Store, VerifiedPeer};
use async_nats::{Client, ConnectOptions, Event, ToServerAddrs};
use rustls::client::{Resumption, WebPkiServerVerifier};
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::{ClientConfig, RootCertStore, crypto::CryptoProvider};
use std::path::Path;
use std::sync::{Arc, Mutex};
use tokio::sync::watch;

fn hybrid_provider() -> Arc<CryptoProvider> {
    #[allow(deprecated)]
    let mut provider = rustls::crypto::ring::default_provider();
    provider
        .kx_groups
        .insert(0, rustls::crypto::aws_lc_rs::kx_group::X25519MLKEM768);
    Arc::new(provider)
}

/// Prefers hybrid key exchange whenever these NATS options use TLS.
pub fn prefer_hybrid_key_exchange(options: ConnectOptions) -> ConnectOptions {
    options.tls_crypto_provider(hybrid_provider())
}

type TlsConfigWithPeer = (Arc<ClientConfig>, Arc<Mutex<Option<VerifiedPeer>>>);

pub(super) fn build_managed_client_config(
    store: Arc<Store>,
    local_leaf: Option<&LocalLeafBinding>,
    ca_file: &Path,
    cert_file: &Path,
    key_file: &Path,
) -> Result<TlsConfigWithPeer> {
    let mut roots = RootCertStore::empty();
    for cert in CertificateDer::pem_file_iter(ca_file)? {
        roots.add(cert?)?;
    }
    let provider = hybrid_provider();
    let base =
        WebPkiServerVerifier::builder_with_provider(Arc::new(roots), provider.clone()).build()?;
    let verifier = PolicyVerifier::new(base, store);
    let verifier = match local_leaf {
        Some(binding) => verifier.for_local_leaf(binding.server_dns_name.clone()),
        None => verifier,
    };
    let peer = verifier.peer();
    let certificates =
        CertificateDer::pem_file_iter(cert_file)?.collect::<std::result::Result<Vec<_>, _>>()?;
    let key = PrivateKeyDer::from_pem_file(key_file)?;
    let mut tls = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_client_auth_cert(certificates, key)?;
    tls.resumption = Resumption::disabled();
    Ok((Arc::new(tls), peer))
}

pub(super) async fn connect_managed<A: ToServerAddrs>(
    mut options: ConnectOptions,
    addresses: A,
    policy: ManagedPolicy,
    ca_file: &Path,
    cert_file: &Path,
    key_file: &Path,
) -> Result<(Client, Option<Guard>)> {
    let ManagedPolicy {
        store,
        file: policy_file,
        local_leaf,
    } = policy;
    let addresses = checked_addresses(addresses, local_leaf.as_ref())?;
    if local_leaf.is_some() {
        options = options.ignore_discovered_servers();
    }
    let (tls, peer) = build_managed_client_config(
        store.clone(),
        local_leaf.as_ref(),
        ca_file,
        cert_file,
        key_file,
    )?;
    let tls = Arc::try_unwrap(tls).unwrap_or_else(|arc| (*arc).clone());
    let (status_tx, status) = watch::channel(EnforcementStatus::Disconnected);
    let event_tx = status_tx.clone();
    let (disconnects_tx, disconnects) = watch::channel(0_u64);
    let options = options
        .require_tls(true)
        .tls_client_config(tls)
        .event_callback(move |event| {
            let event_tx = event_tx.clone();
            let disconnects_tx = disconnects_tx.clone();
            async move {
                match event {
                    Event::Connected => {
                        event_tx.send_replace(EnforcementStatus::Connected);
                    }
                    Event::Disconnected | Event::Closed => {
                        event_tx.send_replace(EnforcementStatus::Disconnected);
                        disconnects_tx.send_modify(|count| *count = count.wrapping_add(1));
                    }
                    _ => {}
                }
            }
        });
    let client = options.connect(addresses).await?;
    // connect returning successfully is a completed NATS authentication, even
    // if the asynchronous Connected event has not yet been dispatched.
    status_tx.send_replace(EnforcementStatus::Connected);
    let task = tokio::spawn(monitor(
        client.clone(),
        store.clone(),
        peer.clone(),
        policy_file.clone(),
        status_tx,
        disconnects,
    ));
    Ok((
        client,
        Some(Guard {
            store,
            peer,
            local_leaf,
            policy_file,
            status,
            task,
        }),
    ))
}

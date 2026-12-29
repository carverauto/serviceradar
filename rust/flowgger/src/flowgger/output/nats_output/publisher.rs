use super::*;
use jetstream_push::{slots::MAX_META_LEN, worker::WorkerConfigError};
use serviceradar_cert_policy::push::CheckedEndpoint;

fn validate_token(name: &str, value: &str) -> Result<(), WorkerConfigError> {
    if value.is_empty() || !value.bytes().all(|byte| byte.is_ascii_graphic()) {
        return Err(WorkerConfigError::Invalid(format!(
            "{name} must be a non-empty printable ASCII token without whitespace"
        )));
    }
    Ok(())
}

fn validate_jetstream_name(name: &str, value: &str) -> Result<(), WorkerConfigError> {
    if value.is_empty() || value.len() > MAX_META_LEN {
        return Err(WorkerConfigError::Invalid(format!(
            "{name} must be 1..={MAX_META_LEN} bytes, got {} bytes",
            value.len()
        )));
    }
    validate_token(name, value)?;
    if value
        .bytes()
        .any(|byte| matches!(byte, b'.' | b'*' | b'>' | b'/' | b'\\'))
    {
        return Err(WorkerConfigError::Invalid(format!(
            "{name} must not contain '.', '*', '>', '/', or '\\'"
        )));
    }
    Ok(())
}

pub(super) struct NATSPublisher {
    pub(super) cfg: NATSConfig,
}

impl NATSPublisher {
    fn push_endpoint(&self) -> PushEndpoint<'_> {
        PushEndpoint {
            url: &self.cfg.url,
            creds_file: self.cfg.creds_file.as_deref(),
            ca_file: self.cfg.tls_ca.as_deref(),
            cert_file: self.cfg.tls_cert.as_deref(),
            key_file: self.cfg.tls_key.as_deref(),
        }
    }

    fn validate(&self) -> Result<CheckedEndpoint<'_>, WorkerConfigError> {
        if self.cfg.timeout.is_zero() {
            return Err(WorkerConfigError::Invalid(
                "output.nats_timeout must be positive".into(),
            ));
        }
        validate_token("output.nats_subject", &self.cfg.subject)?;
        validate_jetstream_name("output.nats_stream", &self.cfg.stream)?;
        if let Some(domain) = &self.cfg.domain {
            validate_jetstream_name("output.nats_domain", domain)?;
        }
        if self.cfg.cert_policy_file.is_none() && self.cfg.cert_policy_local_leaf_file.is_some() {
            return Err(WorkerConfigError::Invalid(
                "local leaf binding requires a managed certificate policy file".into(),
            ));
        }
        self.push_endpoint()
            .validate(self.cfg.cert_policy_file.is_some())
    }

    #[cfg(test)]
    pub(super) async fn connect_once(&self) -> Result<NATSConnection, async_nats::Error> {
        self.connect_checked(&self.validate()?).await
    }

    async fn connect_checked(
        &self,
        endpoint: &CheckedEndpoint<'_>,
    ) -> Result<NATSConnection, async_nats::Error> {
        // The control connection provisions the stream and tracks trust policy.
        // Only the dedicated PushClient sends syslog data.
        let mut options = serviceradar_cert_policy::nats::prefer_hybrid_key_exchange(
            ConnectOptions::new().max_reconnects(1),
        );

        if let Some(creds_file) = &self.cfg.creds_file {
            options = match options.credentials_file(creds_file).await {
                Ok(options) => options,
                Err(e) if e.kind() == std::io::ErrorKind::InvalidData => {
                    return Err(WorkerConfigError::Invalid(
                        "invalid NATS USER JWT or key in credentials file".into(),
                    )
                    .into());
                }
                Err(e) => return Err(e.into()),
            };
        }

        // Apply CA file if provided, to verify the server's certificate.
        if let Some(ca_file) = &self.cfg.tls_ca {
            options = options.add_root_certificates(ca_file.clone());
        }

        // Apply client certificate and key for mTLS client authentication.
        if let (Some(cert_file), Some(key_file)) = (&self.cfg.tls_cert, &self.cfg.tls_key) {
            options = options.add_client_certificate(cert_file.clone(), key_file.clone());
        }

        // Connect to the server using the constructed options.
        let (client, cert_policy) = serviceradar_cert_policy::nats::connect(
            options,
            endpoint.servers(),
            self.cfg.cert_policy_file.as_deref(),
            self.cfg.cert_policy_local_leaf_file.as_deref(),
            self.cfg.tls_ca.as_deref(),
            self.cfg.tls_cert.as_deref(),
            self.cfg.tls_key.as_deref(),
        )
        .await?;
        let mut push_options =
            endpoint.options("flowgger-js-push", self.cfg.timeout, cert_policy.as_ref())?;
        push_options.max_in_flight = self.cfg.max_inflight;
        // A single record may exceed the batch target, but never the
        // worker's byte budget. The broker also enforces its own ceiling.
        push_options.max_payload_bytes = self.cfg.max_inflight_bytes;

        let builder = ContextBuilder::new()
            .timeout(self.cfg.timeout)
            .ack_timeout(self.cfg.timeout);
        let js = match &self.cfg.domain {
            Some(domain) => builder.domain(domain.clone()).build(client.clone()),
            None => builder.build(client.clone()),
        };

        match nats_stream_limit::ensure_shared_stream(
            &js,
            &self.cfg.stream,
            vec![self.cfg.subject.clone()],
            self.cfg.stream_replicas,
            self.cfg.stream_max_bytes,
        )
        .await?
        {
            StreamSetup::Resized(change) => eprintln!("NATS {change}"),
            StreamSetup::Unchanged => {}
            StreamSetup::Warning(error) => eprintln!("NATS {error}"),
        }

        // Read back the server-normalized stream configuration. A zero value in
        // a create request becomes the server's configured default duplicate
        // window, and that actual window defines the safe ACK retry horizon.
        let stream = js.get_stream(&self.cfg.stream).await?;
        let duplicate_window = stream.cached_info().config.duplicate_window;

        let push = PushClient::connect(push_options).await?;

        Ok(NATSConnection {
            cert_policy,
            client,
            push,
            duplicate_window,
        })
    }

    pub(super) async fn connect_with_retry(&self) -> Result<NATSConnection, async_nats::Error> {
        let endpoint = self.validate()?;
        let mut attempt: u32 = 0;
        let mut backoff = min(
            self.cfg.connect_initial_backoff,
            self.cfg.connect_max_backoff,
        );

        loop {
            attempt += 1;
            match self.connect_checked(&endpoint).await {
                Ok(conn) => return Ok(conn),
                Err(err) => {
                    if err.is::<nats_stream_limit::StreamCreateRefused>() {
                        eprintln!("NATS stream creation refused: {err}");
                        return Err(err);
                    }

                    if matches!(err.downcast_ref(), Some(WorkerConfigError::Invalid(_)))
                        || matches!(
                            err.downcast_ref(),
                            Some(serviceradar_cert_policy::Error::InvalidConfig(_))
                        )
                    {
                        return Err(err);
                    }

                    let limit = self.cfg.connect_attempts;

                    if limit != 0 && attempt >= limit {
                        eprintln!(
                            "NATS connection attempt {attempt} failed: {err}. Giving up after {limit} attempts."
                        );
                        return Err(err);
                    }

                    eprintln!(
                        "NATS connection attempt {attempt} failed: {err}. Retrying in {:?}...",
                        backoff
                    );
                    sleep(backoff).await;

                    backoff = next_backoff(backoff, self.cfg.connect_max_backoff);
                }
            }
        }
    }

    pub(super) async fn publish_with_retry(
        &self,
        shared: &AsyncMutex<Arc<NATSConnection>>,
        message: &Message,
    ) -> Result<(), String> {
        let subject = &self.cfg.subject;
        let message_id = message.id();
        let payload_size = message.payload.len();
        let mut connection = shared.lock().await.clone();
        let mut retry_count = 0_u64;
        let mut first_possible_store = None;
        let mut retry_deadline = None;
        let mut backoff = min(
            self.cfg.connect_initial_backoff,
            self.cfg.connect_max_backoff,
        );

        loop {
            if let Some(first_store) = first_possible_store {
                let candidate_deadline = ack_retry_deadline(
                    first_store,
                    connection.duplicate_window,
                    self.cfg.timeout,
                )
                .ok_or_else(|| {
                    format!(
                        "NATS reconnected for message_id={message_id}, but stream duplicate_window={:?} no longer leaves a safe acknowledgment retry horizon",
                        connection.duplicate_window
                    )
                })?;
                retry_deadline = Some(match retry_deadline {
                    Some(existing) => min(existing, candidate_deadline),
                    None => candidate_deadline,
                });
            }
            if let Some(deadline) = retry_deadline {
                remaining_retry_budget(deadline, Instant::now()).ok_or_else(|| {
                    format!(
                        "NATS acknowledgment retry horizon exhausted for message_id={message_id} subject={} (duplicate_window={:?}); refusing an unsafe duplicate retry",
                        subject, connection.duplicate_window
                    )
                })?;
            }

            if connection
                .cert_policy
                .as_ref()
                .is_some_and(|guard| guard.ensure_authorized().is_err())
            {
                let delay = match retry_deadline {
                    Some(deadline) => remaining_retry_budget(deadline, Instant::now())
                        .and_then(|remaining| retry_delay(backoff, remaining))
                        .ok_or(
                            "NATS policy reconnect would exceed the acknowledgment retry horizon",
                        )?,
                    None => backoff,
                };
                sleep(delay).await;
                connection = self.reconnect(shared, &connection, retry_deadline).await?;
                continue;
            }
            match message.publish(&connection.push, &self.cfg).await {
                Ok(()) => return Ok(()),
                Err(failure) if permanent_publish_error(&failure.error.kind) => {
                    eprintln!(
                        "Dropping NATS record message_id={message_id} subject={} bytes={payload_size}: permanent {} error: {}",
                        subject, failure.stage, failure.error
                    );
                    return Ok(());
                }
                Err(failure) if matches!(failure.error.kind, PushErrorKind::InvalidInput(_)) => {
                    return Err(format!(
                        "NATS {} rejected invalid input for message_id={message_id} subject={}: {}",
                        failure.stage, subject, failure.error
                    ));
                }
                Err(failure) => {
                    if let Some(possible_store_started) = failure.possible_store_started {
                        let first_store =
                            *first_possible_store.get_or_insert(possible_store_started);
                        let candidate_deadline = ack_retry_deadline(
                            first_store,
                            connection.duplicate_window,
                            self.cfg.timeout,
                        )
                        .ok_or_else(|| {
                            format!(
                                "NATS {} failed for message_id={message_id} subject={}, but stream duplicate_window={:?} does not leave a safe retry horizon beyond publish timeout {:?}: {}",
                                failure.stage,
                                subject,
                                connection.duplicate_window,
                                self.cfg.timeout,
                                failure.error
                            )
                        })?;
                        retry_deadline = Some(match retry_deadline {
                            Some(existing) => min(existing, candidate_deadline),
                            None => candidate_deadline,
                        });
                    }

                    retry_count = retry_count.saturating_add(1);
                    let delay = match retry_deadline {
                        Some(deadline) => {
                            let remaining = remaining_retry_budget(deadline, Instant::now())
                                .ok_or_else(|| {
                                    format!(
                                        "NATS acknowledgment retry horizon exhausted for message_id={message_id} subject={} after {} error: {}",
                                        subject, failure.stage, failure.error
                                    )
                                })?;
                            retry_delay(backoff, remaining).ok_or_else(|| {
                                format!(
                                    "NATS acknowledgment retry horizon has only {remaining:?} remaining for message_id={message_id} subject={}, less than retry backoff {backoff:?}; refusing an unsafe duplicate retry",
                                    subject
                                )
                            })?
                        }
                        None => backoff,
                    };
                    eprintln!(
                        "NATS {} failed for message_id={message_id} subject={} (retry {retry_count}): {}. Reconnecting in {:?}...",
                        failure.stage, subject, failure.error, delay
                    );

                    sleep(delay).await;
                    let new_connection =
                        self.reconnect(shared, &connection, retry_deadline).await?;

                    connection = new_connection;
                    backoff = next_backoff(backoff, self.cfg.connect_max_backoff);
                }
            }
        }
    }

    async fn reconnect(
        &self,
        shared: &AsyncMutex<Arc<NATSConnection>>,
        previous: &Arc<NATSConnection>,
        deadline: Option<Instant>,
    ) -> Result<Arc<NATSConnection>, String> {
        let reconnect = async {
            let mut current = shared.lock().await;
            // A different record may already have replaced the failed client.
            // Reconnect once, while existing ACK futures keep being polled.
            if Arc::ptr_eq(&current, previous) {
                *current = Arc::new(self.connect_with_retry().await.map_err(|err| {
                    format!("NATS reconnect failed while retaining pending records: {err}")
                })?);
            }
            Ok(current.clone())
        };
        match deadline {
            Some(deadline) => {
                let remaining = remaining_retry_budget(deadline, Instant::now())
                    .ok_or("NATS acknowledgment retry horizon exhausted before reconnect")?;
                timeout(remaining, reconnect).await.map_err(|_| {
                    format!("NATS reconnect exceeded the remaining {remaining:?} acknowledgment retry horizon")
                })?
            }
            // Before a possibly stored attempt, preserve configured reconnect
            // behavior, including unlimited connection attempts.
            None => reconnect.await,
        }
    }

    pub(super) async fn flush_on_close(&self, connection: &NATSConnection) {
        match timeout(self.cfg.timeout, connection.client.flush()).await {
            Ok(Ok(())) => {}
            Ok(Err(err)) => {
                eprintln!("Failed to flush NATS connection while closing output queue: {err}");
            }
            Err(_) => {
                eprintln!(
                    "NATS flush timed out after {:?} while closing output queue",
                    self.cfg.timeout
                );
            }
        }
    }
}

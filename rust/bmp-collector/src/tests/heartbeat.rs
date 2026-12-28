use super::*;

#[derive(Clone)]
struct SessionTestSink {
    updates: tokio::sync::mpsc::UnboundedSender<arancini_lib::update::Update>,
    peers: tokio::sync::mpsc::UnboundedSender<(std::net::IpAddr, model::PeerEventPayload)>,
    routers: tokio::sync::mpsc::UnboundedSender<(std::net::IpAddr, model::RouterEventPayload)>,
}

impl UpdateSender for SessionTestSink {
    fn send<'a>(
        &'a self,
        update: arancini_lib::update::Update,
    ) -> std::pin::Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
        Box::pin(async move {
            self.updates
                .send(update)
                .map_err(|err| anyhow::anyhow!("{err}"))
        })
    }
}

impl BmpEventSender for SessionTestSink {
    fn send_peer_event<'a>(
        &'a self,
        router_addr: std::net::IpAddr,
        event: model::PeerEventPayload,
    ) -> std::pin::Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
        Box::pin(async move {
            self.peers
                .send((router_addr, event))
                .map_err(|err| anyhow::anyhow!("{err}"))
        })
    }

    fn send_router_event<'a>(
        &'a self,
        router_addr: std::net::IpAddr,
        event: model::RouterEventPayload,
    ) -> std::pin::Pin<Box<dyn Future<Output = Result<()>> + Send + 'a>> {
        Box::pin(async move {
            self.routers
                .send((router_addr, event))
                .map_err(|err| anyhow::anyhow!("{err}"))
        })
    }
}

struct SessionTestReceivers {
    _updates: tokio::sync::mpsc::UnboundedReceiver<arancini_lib::update::Update>,
    _peers: tokio::sync::mpsc::UnboundedReceiver<(std::net::IpAddr, model::PeerEventPayload)>,
    routers: tokio::sync::mpsc::UnboundedReceiver<(std::net::IpAddr, model::RouterEventPayload)>,
}

fn session_test_sink() -> (SessionTestSink, SessionTestReceivers) {
    let (updates_tx, updates_rx) = tokio::sync::mpsc::unbounded_channel();
    let (peers_tx, peers_rx) = tokio::sync::mpsc::unbounded_channel();
    let (routers_tx, routers_rx) = tokio::sync::mpsc::unbounded_channel();
    (
        SessionTestSink {
            updates: updates_tx,
            peers: peers_tx,
            routers: routers_tx,
        },
        SessionTestReceivers {
            _updates: updates_rx,
            _peers: peers_rx,
            routers: routers_rx,
        },
    )
}

#[tokio::test(start_paused = true)]
async fn session_emits_connected_periodic_heartbeat_and_disconnected_with_same_connection_id() {
    let (mut tx, mut rx) = tokio::io::duplex(256);
    let socket: std::net::SocketAddr = "192.0.2.10:11019".parse().unwrap();
    let (sink, mut rx_all) = session_test_sink();
    let routers_rx = &mut rx_all.routers;

    let session = tokio::spawn(async move {
        run_connection_session(
            &mut rx,
            socket,
            256,
            FRAME_TIMEOUT,
            None,
            Duration::from_secs(30),
            sink,
        )
        .await
    });

    tx.write_all(&bmp_frame(BMP_INITIATION_MESSAGE_TYPE, &[]))
        .await
        .unwrap();
    let (_, connected) = within(
        Duration::from_secs(1),
        "receiving connected event",
        routers_rx.recv(),
    )
    .await
    .unwrap();
    assert_eq!(connected.router_addr, "192.0.2.10");
    assert_eq!(connected.state, "connected");
    assert_eq!(connected.event, "connected");
    assert!(!connected.connection_id.is_empty());

    // Advance time to trigger one liveness heartbeat repeating the same connection id.
    tokio::time::advance(Duration::from_secs(30)).await;
    let (_, heartbeat) = within(
        Duration::from_secs(1),
        "receiving liveness heartbeat",
        routers_rx.recv(),
    )
    .await
    .unwrap();
    assert_eq!(heartbeat.state, "connected");
    assert_eq!(heartbeat.event, "heartbeat");
    assert_eq!(heartbeat.connection_id, connected.connection_id);

    // Dropping the TCP peer emits a single disconnected event with the same connection id.
    drop(tx);
    within(Duration::from_secs(1), "closing session", session)
        .await
        .unwrap()
        .unwrap();
    let (_, disconnected) = routers_rx.try_recv().unwrap();
    assert_eq!(disconnected.state, "disconnected");
    assert_eq!(disconnected.event, "disconnected");
    assert_eq!(disconnected.connection_id, connected.connection_id);
    assert!(routers_rx.try_recv().is_err());
}

#[tokio::test]
async fn termination_message_does_not_emit_duplicate_disconnected_on_eof() {
    let (mut tx, mut rx) = tokio::io::duplex(256);
    let socket: std::net::SocketAddr = "192.0.2.11:11019".parse().unwrap();
    let (sink, mut rx_all) = session_test_sink();
    let routers_rx = &mut rx_all.routers;

    tx.write_all(&bmp_frame(BMP_INITIATION_MESSAGE_TYPE, &[]))
        .await
        .unwrap();
    tx.write_all(&bmp_frame(5, &[])).await.unwrap();
    drop(tx);

    run_connection_session(
        &mut rx,
        socket,
        256,
        FRAME_TIMEOUT,
        None,
        Duration::from_secs(30),
        sink,
    )
    .await
    .unwrap();

    let (_, first) = routers_rx.try_recv().unwrap();
    let (_, second) = routers_rx.try_recv().unwrap();
    assert_eq!(first.event, "connected");
    assert_eq!(second.event, "disconnected");
    assert_eq!(first.connection_id, second.connection_id);
    assert!(routers_rx.try_recv().is_err());
}

#[tokio::test]
async fn rejected_non_initiation_connection_emits_no_router_events() {
    let (mut tx, mut rx) = tokio::io::duplex(256);
    let socket: std::net::SocketAddr = "192.0.2.12:11019".parse().unwrap();
    let (sink, mut rx_all) = session_test_sink();
    let routers_rx = &mut rx_all.routers;

    tx.write_all(&bmp_frame(0, &[])).await.unwrap();
    drop(tx);

    run_connection_session(
        &mut rx,
        socket,
        256,
        FRAME_TIMEOUT,
        None,
        Duration::from_secs(30),
        sink,
    )
    .await
    .unwrap();

    assert!(routers_rx.try_recv().is_err());
}

//! How long a listener stays in the inventory, and how one that predates netprobe
//! gets into it.

use std::{collections::HashMap, fs, path::Path, time::Instant};

use super::{
    AF_INET, AttributedFlow, EVENT_INET_SOCK_SET_STATE, FLOW_ATTRIBUTION_CACHE_TTL,
    FLOW_ENDPOINT_A, FlowAttributionRecord, FlowKey, FlowPidRecord, FlowTupleRecord, IPPROTO_TCP,
    ProcessDetails, ProcessSnapshotEntry, ProcfsEnricher, SocketInventory, TCP_CLOSE_STATE,
    TCP_LISTEN_STATE,
};

const SSH_PORT: u16 = 22;
const WEB_PORT: u16 = 8080;

/// Writes the one procfs file the liveness check reads. The command name carries a
/// space and a `)` because the kernel allows both and they sit before the field read.
fn write_stat(proc_root: &Path, tgid: u32, start_time: u64) {
    let dir = proc_root.join(tgid.to_string());
    fs::create_dir_all(&dir).unwrap();
    let fields_4_to_21 = "1 1 1 0 -1 4194560 100 0 0 0 5 3 0 0 20 0 1 0";
    fs::write(
        dir.join("stat"),
        format!("{tgid} (web) srv) S {fields_4_to_21} {start_time} 1000000 200\n"),
    )
    .unwrap();
}

fn listen_event(local_port: u16, tgid: u32, generation: u64, comm: &str) -> AttributedFlow {
    let mut endpoint_a_addr = [0u8; 16];
    endpoint_a_addr[..4].copy_from_slice(&[192, 0, 2, 10]);
    AttributedFlow {
        flow: FlowKey {
            address_family: AF_INET,
            transport_protocol: IPPROTO_TCP,
            endpoint_a_port: local_port,
            endpoint_b_port: 0,
            endpoint_a_addr,
            endpoint_b_addr: [0; 16],
        },
        pid: FlowPidRecord {
            version: 1,
            event_kind: EVENT_INET_SOCK_SET_STATE,
            pid: tgid,
            tgid,
            uid: 1000,
            gid: 1000,
            socket_address: u64::from(local_port),
            last_seen_ns: 0,
            process_generation_ns: generation,
            old_state: 7,
            new_state: TCP_LISTEN_STATE,
            local_endpoint: FLOW_ENDPOINT_A,
            reserved: [0; 7],
        },
        process: Some(ProcessDetails {
            pid: tgid,
            tgid,
            uid: 1000,
            gid: 1000,
            comm: comm.to_string(),
            cmdline: vec![format!("/usr/sbin/{comm}")],
            container_id: None,
            last_seen_ns: 0,
            process_generation_ns: generation,
            executable: None,
        }),
    }
}

fn existing_listener(local_port: u16, tgid: u32, comm: &str) -> ProcessSnapshotEntry {
    ProcessSnapshotEntry {
        local_ip: "192.0.2.10".to_string(),
        local_port: u32::from(local_port),
        transport_protocol: "tcp".to_string(),
        pid: tgid,
        tgid,
        uid: 1000,
        gid: 1000,
        comm: comm.to_string(),
        ..ProcessSnapshotEntry::default()
    }
}

/// `(port, tgid, comm)` for every listener in the next snapshot, by port.
fn snapshot(inventory: &mut SocketInventory, now: Instant) -> Vec<(u32, u32, String)> {
    let mut rows = inventory
        .snapshot_if_dirty_at(1, now)
        .expect("the inventory changed, so a snapshot is due")
        .entries
        .into_iter()
        .map(|entry| (entry.local_port, entry.tgid, entry.comm))
        .collect::<Vec<_>>();
    rows.sort();
    rows
}

#[test]
fn an_idle_listener_stays_while_its_owner_runs_and_goes_when_the_owner_does() {
    let proc_root = tempfile::tempdir().unwrap();
    write_stat(proc_root.path(), 700, 5_000);
    write_stat(proc_root.path(), 701, 5_100);
    write_stat(proc_root.path(), 702, 5_200);
    let mut inventory = SocketInventory::with_proc_root(proc_root.path());
    let start = Instant::now();

    inventory.update_at(&listen_event(SSH_PORT, 700, 10, "sshd"), start);
    inventory.update_at(&listen_event(WEB_PORT, 701, 11, "web"), start);
    inventory.update_at(&listen_event(9090, 702, 12, "metrics"), start);
    snapshot(&mut inventory, start);
    assert!(
        !inventory.is_dirty(),
        "snapshot clears dirty before quiet-host pruning"
    );

    // Nothing reports a listening socket again until it closes. Well past the
    // inventory lifetime on an otherwise quiet host (no unrelated events):
    // sshd is still running, web exited, and pid 702 now names a different
    // process. Pruning alone must mark the clean inventory dirty and publish
    // the updated listing.
    fs::remove_dir_all(proc_root.path().join("701")).unwrap();
    write_stat(proc_root.path(), 702, 9_999);
    let later = start + FLOW_ATTRIBUTION_CACHE_TTL * 3;
    inventory.prune(later);
    assert!(
        inventory.is_dirty(),
        "exited and pid-reused owners must dirty a clean inventory on prune"
    );
    assert_eq!(
        snapshot(&mut inventory, later),
        vec![(22, 700, "sshd".to_string())]
    );

    // Pruning again while sshd is still running must keep the listener and
    // leave the inventory clean so a quiet host does not emit redundant snapshots.
    let much_later = later + FLOW_ATTRIBUTION_CACHE_TTL * 2;
    inventory.prune(much_later);
    assert!(
        !inventory.is_dirty(),
        "refreshing a still-running owner must not dirty the inventory"
    );
    assert!(inventory.snapshot_if_dirty_at(2, much_later).is_none());
}

#[test]
fn listeners_open_before_startup_are_seeded_and_then_follow_events() {
    let proc_root = tempfile::tempdir().unwrap();
    write_stat(proc_root.path(), 700, 5_000);
    write_stat(proc_root.path(), 701, 5_100);
    let mut inventory = SocketInventory::with_proc_root(proc_root.path());
    let start = Instant::now();

    // An event beat the startup read for the web listener; its owner must win.
    inventory.update_at(&listen_event(WEB_PORT, 701, 11, "web"), start);
    inventory.seed_at(
        vec![
            existing_listener(SSH_PORT, 700, "sshd"),
            existing_listener(WEB_PORT, 999, "stale"),
            ProcessSnapshotEntry {
                transport_protocol: "udp".to_string(),
                ..existing_listener(5353, 700, "sshd")
            },
        ],
        start,
    );
    assert_eq!(
        snapshot(&mut inventory, start),
        vec![
            (22, 700, "sshd".to_string()),
            (8080, 701, "web".to_string())
        ]
    );

    // sshd restarts on the same port under a new pid: the seeded row is the same
    // listener to the inventory, so the event replaces its owner, not adds a row.
    write_stat(proc_root.path(), 710, 7_000);
    fs::remove_dir_all(proc_root.path().join("700")).unwrap();
    let later = start + FLOW_ATTRIBUTION_CACHE_TTL * 2;
    inventory.update_at(&listen_event(SSH_PORT, 710, 20, "sshd"), later);

    assert_eq!(
        snapshot(&mut inventory, later),
        vec![
            (22, 710, "sshd".to_string()),
            (8080, 701, "web".to_string())
        ]
    );
}

/// A seeded row is published under the same single-string, 256-byte command-line
/// contract as a row an event created (`ProcessSnapshotEntry.redacted_cmdline`).
#[test]
fn a_seeded_listener_publishes_the_capped_command_line() {
    let proc_root = tempfile::tempdir().unwrap();
    write_stat(proc_root.path(), 700, 5_000);
    let mut inventory = SocketInventory::with_proc_root(proc_root.path());
    let start = Instant::now();
    let argv0 = format!("/opt/{}/server", "a".repeat(300));

    inventory.seed_at(
        vec![ProcessSnapshotEntry {
            redacted_cmdline: vec![argv0.clone(), "[redacted 2 arg(s)]".to_string()],
            ..existing_listener(WEB_PORT, 700, "server")
        }],
        start,
    );

    let entries = inventory
        .snapshot_if_dirty_at(1, start)
        .expect("seeding publishes a snapshot")
        .entries;
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].redacted_cmdline, vec![argv0[..256].to_string()]);
}

/// Closing a seeded listener produces a `TCP_LISTEN -> TCP_CLOSE` tracepoint
/// record with zero owner IDs (the socket never passed `inet_csk_listen_start`
/// while netprobe was running). Userspace must remove the listener by tuple,
/// while ignoring non-listen closes (e.g. an accepted child socket closing on
/// the same local port).
#[test]
fn closing_a_seeded_listener_without_a_cached_owner_removes_it() {
    let proc_root = tempfile::tempdir().unwrap();
    write_stat(proc_root.path(), 700, 5_000);
    let mut inventory = SocketInventory::with_proc_root(proc_root.path());
    let start = Instant::now();

    inventory.seed_at(vec![existing_listener(SSH_PORT, 700, "sshd")], start);
    assert_eq!(
        snapshot(&mut inventory, start),
        vec![(SSH_PORT as u32, 700, "sshd".to_string())]
    );
    assert!(!inventory.is_dirty());

    let mut local_addr = [0u8; 16];
    local_addr[..4].copy_from_slice(&[192, 0, 2, 10]);

    // Adversarial boundary: an accepted child socket closing (TCP_ESTABLISHED ->
    // TCP_CLOSE) on the same local IP/port must NOT remove the listener row.
    let child_close = FlowAttributionRecord {
        version: 1,
        event_kind: EVENT_INET_SOCK_SET_STATE,
        pid: 0,
        tgid: 0,
        uid: 0,
        gid: 0,
        socket_address: 0xdead,
        process_generation_ns: 0,
        old_state: 1, // TCP_ESTABLISHED
        new_state: TCP_CLOSE_STATE,
        tuple: FlowTupleRecord {
            family: AF_INET,
            protocol: IPPROTO_TCP,
            source_port: SSH_PORT,
            destination_port: 51_234,
            source_addr: local_addr,
            destination_addr: [192, 0, 2, 99, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        },
        comm: [0; 16],
    };
    inventory.remove_record(&child_close);
    assert!(
        !inventory.is_dirty(),
        "closing an established connection must not remove the listener"
    );

    // Ownerless listener close (TCP_LISTEN -> TCP_CLOSE, pid=0, tgid=0).
    let listen_close = FlowAttributionRecord {
        old_state: TCP_LISTEN_STATE,
        tuple: FlowTupleRecord {
            destination_port: 0,
            destination_addr: [0; 16],
            ..child_close.tuple
        },
        ..child_close
    };
    inventory.remove_record(&listen_close);
    assert!(
        inventory.is_dirty(),
        "ownerless TCP_LISTEN -> TCP_CLOSE must remove the seeded listener"
    );
    assert!(snapshot(&mut inventory, start).is_empty());
}

/// Startup procfs seeding reads TCP `LISTEN` (`0A`) sockets from `net/tcp` and
/// `net/tcp6` only (ignoring `net/udp`, `net/udp6`, and non-`0A` TCP rows), and
/// an empty startup seed still publishes an initial empty snapshot.
#[test]
fn startup_procfs_seeding_reads_tcp_listeners_only_and_empty_seed_publishes() {
    let root = tempfile::tempdir().unwrap();
    fs::create_dir(root.path().join("net")).unwrap();
    fs::write(
        root.path().join("net/tcp"),
        concat!(
            "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n",
            "   0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 4242 1 0000000000000000 100 0 0 10 0\n",
            "   1: 0100007F:1F90 0A0200C0:C350 01 00000000:00000000 00:00000000 00000000 1000 0 4243 1 0000000000000000 100 0 0 10 0\n",
        ),
    )
    .unwrap();
    fs::write(
        root.path().join("net/tcp6"),
        concat!(
            "  sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n",
            "   0: 00000000000000000000000001000000:20FB 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 4244 1 0000000000000000 100 0 0 10 0\n",
        ),
    )
    .unwrap();
    fs::write(
        root.path().join("net/udp"),
        concat!(
            "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n",
            "   0: 00000000:14E9 00000000:0000 07 00000000:00000000 00:00000000 00000000 1000 0 4245 2 0000000000000000 0\n",
        ),
    )
    .unwrap();
    fs::write(
        root.path().join("net/udp6"),
        concat!(
            "  sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n",
            "   0: 00000000000000000000000000000000:14EA 00000000000000000000000000000000:0000 07 00000000:00000000 00:00000000 00000000 1000 0 4246 2 0000000000000000 0\n",
        ),
    )
    .unwrap();

    let pid_dir = root.path().join("700");
    fs::create_dir_all(pid_dir.join("fd")).unwrap();
    write_stat(root.path(), 700, 5_000);
    fs::write(pid_dir.join("cmdline"), b"/usr/bin/demo\0--flag\0").unwrap();
    fs::write(pid_dir.join("cgroup"), "").unwrap();
    fs::write(pid_dir.join("comm"), "demo\n").unwrap();
    fs::write(
        pid_dir.join("status"),
        "Uid:\t1000\t1000\t1000\t1000\nGid:\t1000\t1000\t1000\t1000\nVmSize:\t1234 kB\n",
    )
    .unwrap();
    for (fd, inode) in [
        ("3", 4242),
        ("4", 4243),
        ("5", 4244),
        ("6", 4245),
        ("7", 4246),
    ] {
        std::os::unix::fs::symlink(format!("socket:[{inode}]"), pid_dir.join("fd").join(fd))
            .unwrap();
    }

    let seeded = ProcfsEnricher::with_root(root.path()).process_snapshot(&HashMap::new(), 1);
    let mut observed: Vec<(String, String, u32)> = seeded
        .entries
        .iter()
        .map(|entry| {
            (
                entry.transport_protocol.clone(),
                entry.local_ip.clone(),
                entry.local_port,
            )
        })
        .collect();
    observed.sort();
    assert_eq!(
        observed,
        vec![
            ("tcp".to_string(), "127.0.0.1".to_string(), 8080),
            ("tcp".to_string(), "::1".to_string(), 8443),
        ]
    );

    // Empty host startup still publishes an initial empty snapshot.
    let mut empty_inventory = SocketInventory::with_proc_root(root.path());
    let start = Instant::now();
    empty_inventory.seed_at(Vec::new(), start);
    let empty_snapshot = empty_inventory
        .snapshot_if_dirty_at(1, start)
        .expect("empty startup seed must still publish a snapshot");
    assert!(empty_snapshot.entries.is_empty());
}

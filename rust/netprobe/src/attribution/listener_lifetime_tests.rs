//! How long a listener stays in the inventory, and how one that predates netprobe
//! gets into it.

use std::{fs, path::Path, time::Instant};

use super::{
    AF_INET, AttributedFlow, EVENT_INET_SOCK_SET_STATE, FLOW_ATTRIBUTION_CACHE_TTL,
    FLOW_ENDPOINT_A, FlowKey, FlowPidRecord, IPPROTO_TCP, ProcessDetails, ProcessSnapshotEntry,
    SocketInventory, TCP_LISTEN_STATE,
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

    // Nothing reports a listening socket again until it closes. Well past the
    // inventory lifetime: sshd is still running, web exited, and pid 702 now
    // names a different process.
    fs::remove_dir_all(proc_root.path().join("701")).unwrap();
    write_stat(proc_root.path(), 702, 9_999);
    let later = start + FLOW_ATTRIBUTION_CACHE_TTL * 3;
    write_stat(proc_root.path(), 703, 6_000);
    inventory.update_at(&listen_event(8443, 703, 13, "api"), later);

    assert_eq!(
        snapshot(&mut inventory, later),
        vec![
            (22, 700, "sshd".to_string()),
            (8443, 703, "api".to_string())
        ]
    );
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

//! Per-CPU perf-event packet tap consumer for default-route TC-tap interfaces.
//!
//! Decodes `PacketTapMeta || packet_bytes` samples emitted by
//! `netprobe_tc_packet_tap` (see `rust/netprobe/ebpf/src/lib.rs`) and feeds
//! them as `AfXdpPacket` values into the same classifier / DPI / fingerprint
//! pipeline used by AF_XDP capture.

pub const PACKET_TAP_VERSION: u16 = 1;
pub const PACKET_TAP_META_LEN: usize = 16;
pub const TAP_SNAPLEN: usize = 2048;

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub const PACKET_TAP_MAP: &str = "packet_tap";

/// Decoded header matching the eBPF `PacketTapMeta` `#[repr(C)]` ABI.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PacketTapMeta {
    pub version: u16,
    pub ifindex: u32,
    pub original_len: u32,
    pub captured_len: u32,
}

/// Validate and split a raw perf-event sample into `(PacketTapMeta, packet_bytes)`.
pub fn parse_tap_record(bytes: &[u8]) -> Option<(PacketTapMeta, &[u8])> {
    if bytes.len() < PACKET_TAP_META_LEN {
        return None;
    }

    let version = u16::from_ne_bytes(bytes.get(0..2)?.try_into().ok()?);
    if version != PACKET_TAP_VERSION {
        return None;
    }
    let ifindex = u32::from_ne_bytes(bytes.get(4..8)?.try_into().ok()?);
    let original_len = u32::from_ne_bytes(bytes.get(8..12)?.try_into().ok()?);
    let captured_len = u32::from_ne_bytes(bytes.get(12..16)?.try_into().ok()?);

    let capture_usize = usize::try_from(captured_len).ok()?;
    if capture_usize == 0 || capture_usize > TAP_SNAPLEN || captured_len > original_len {
        return None;
    }

    let end = PACKET_TAP_META_LEN.checked_add(capture_usize)?;
    let packet = bytes.get(PACKET_TAP_META_LEN..end)?;
    Some((
        PacketTapMeta {
            version,
            ifindex,
            original_len,
            captured_len,
        },
        packet,
    ))
}

#[cfg(target_os = "linux")]
mod linux {
    use std::{
        collections::HashMap,
        io,
        os::fd::AsRawFd,
        sync::{
            Arc,
            atomic::{AtomicBool, Ordering},
        },
        thread::{self, JoinHandle},
        time::Duration,
    };

    use anyhow::{Context, Result, bail};
    use aya::{
        maps::{PerfEventArray, perf::PerfEventArrayBuffer},
        util::online_cpus,
    };
    use bytes::BytesMut;
    use crossbeam_channel::{Sender, TrySendError, bounded};
    use nix::libc;

    use super::{PACKET_TAP_MAP, PACKET_TAP_META_LEN, TAP_SNAPLEN, parse_tap_record};
    use crate::{
        af_xdp::{
            AfXdpConsumerConfig, AfXdpInterface, AfXdpPacket, AfXdpStream, DEFAULT_REDIRECT_BUDGET,
        },
        dpi::LinkType,
        metrics::Metrics,
    };

    // 32 * 4 KiB = 128 KiB per CPU, power-of-two as required by perf mmap rings.
    const PERF_PAGE_COUNT: usize = 32;
    const PERF_BATCH_SIZE: usize = 16;
    const PERF_MAX_BATCHES_PER_CPU_PASS: usize = 4;
    const PERF_POLL_TIMEOUT_MS: libc::c_int = 100;
    const PERF_ERROR_BACKOFF: Duration = Duration::from_millis(10);
    const CHANNEL_CAPACITY: usize = 4096;

    pub struct PacketTapConsumers {
        stop: Arc<AtomicBool>,
        thread: Option<JoinHandle<()>>,
        streams: Vec<AfXdpStream>,
    }

    struct InterfaceSink {
        name: String,
        sender: Sender<AfXdpPacket>,
    }

    impl PacketTapConsumers {
        /// Open per-CPU perf buffers for `packet_tap` while privileged so the
        /// reader thread can keep polling after privileges are dropped.
        pub fn start_from_ebpf(
            ebpf: &mut aya::Ebpf,
            interfaces: &[AfXdpInterface],
            metrics: Metrics,
        ) -> Result<Self> {
            let map = ebpf.take_map(PACKET_TAP_MAP).ok_or_else(|| {
                anyhow::anyhow!("{PACKET_TAP_MAP} map is missing from netprobe eBPF object")
            })?;
            let mut perf_array = PerfEventArray::try_from(map)
                .with_context(|| format!("failed to open {PACKET_TAP_MAP} perf event array"))?;
            let cpus = online_cpus().map_err(|(msg, err)| {
                anyhow::anyhow!("failed to enumerate online CPUs ({msg}): {err}")
            })?;

            let mut buffers = Vec::with_capacity(cpus.len());
            for cpu_id in cpus {
                let buf = perf_array
                    .open(cpu_id, Some(PERF_PAGE_COUNT))
                    .with_context(|| {
                        format!("failed to open {PACKET_TAP_MAP} perf buffer on CPU {cpu_id}")
                    })?;
                buffers.push(buf);
            }
            if buffers.is_empty() {
                bail!("no online CPUs to open {PACKET_TAP_MAP} perf buffers on");
            }

            let mut sinks = HashMap::with_capacity(interfaces.len());
            let mut streams = Vec::with_capacity(interfaces.len());
            for interface in interfaces {
                let (tx, rx) = bounded(CHANNEL_CAPACITY);
                sinks.insert(
                    interface.ifindex,
                    InterfaceSink {
                        name: interface.name.clone(),
                        sender: tx,
                    },
                );
                streams.push(AfXdpStream {
                    config: AfXdpConsumerConfig {
                        interface: interface.name.clone(),
                        ifindex: interface.ifindex,
                        queue_id: 0,
                        xsk_slot: 0,
                        preferred_core: None,
                        redirect_budget: DEFAULT_REDIRECT_BUDGET,
                    },
                    receiver: rx,
                });
            }

            let stop = Arc::new(AtomicBool::new(false));
            let stop_worker = Arc::clone(&stop);
            let thread = thread::Builder::new()
                .name("netprobe-tc-packet-tap".to_owned())
                .spawn(move || {
                    run_tap_loop(buffers, sinks, metrics, stop_worker);
                })
                .context("failed to spawn TC packet tap reader thread")?;

            Ok(Self {
                stop,
                thread: Some(thread),
                streams,
            })
        }

        pub fn take_streams(&mut self) -> Vec<AfXdpStream> {
            std::mem::take(&mut self.streams)
        }
    }

    impl Drop for PacketTapConsumers {
        fn drop(&mut self) {
            self.stop.store(true, Ordering::SeqCst);
            if let Some(thread) = self.thread.take()
                && thread.join().is_err()
            {
                log::warn!("TC packet tap reader thread panicked during shutdown");
            }
        }
    }

    fn run_tap_loop(
        mut buffers: Vec<PerfEventArrayBuffer<aya::maps::MapData>>,
        sinks: HashMap<u32, InterfaceSink>,
        metrics: Metrics,
        stop: Arc<AtomicBool>,
    ) {
        let mut pollfds: Vec<libc::pollfd> = buffers
            .iter()
            .map(|buf| libc::pollfd {
                fd: buf.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            })
            .collect();
        let sample_capacity = PACKET_TAP_META_LEN + TAP_SNAPLEN + 64;
        let mut scratch: Vec<BytesMut> = (0..PERF_BATCH_SIZE)
            .map(|_| BytesMut::with_capacity(sample_capacity))
            .collect();

        let mut backlog = false;
        while !stop.load(Ordering::Relaxed) {
            for fd in &mut pollfds {
                fd.revents = 0;
            }
            // SAFETY: pollfds points to a live slice initialized above and
            // remains valid for the duration of the syscall.
            let rc = unsafe {
                libc::poll(
                    pollfds.as_mut_ptr(),
                    pollfds.len() as libc::nfds_t,
                    if backlog { 0 } else { PERF_POLL_TIMEOUT_MS },
                )
            };
            if rc < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                log::warn!("TC packet tap poll failed: {err}");
                thread::sleep(PERF_ERROR_BACKOFF);
                continue;
            }

            backlog = false;
            for (idx, buf) in buffers.iter_mut().enumerate() {
                if pollfds[idx].revents & libc::POLLIN == 0 && !buf.readable() {
                    continue;
                }
                match drain_buffer(buf, &mut scratch, &sinks, &metrics) {
                    Some(more) => backlog |= more,
                    None => return,
                }
            }
        }
    }

    fn drain_buffer(
        buf: &mut PerfEventArrayBuffer<aya::maps::MapData>,
        scratch: &mut [BytesMut],
        sinks: &HashMap<u32, InterfaceSink>,
        metrics: &Metrics,
    ) -> Option<bool> {
        for _ in 0..PERF_MAX_BATCHES_PER_CPU_PASS {
            let events = match buf.read_events(scratch) {
                Ok(events) => events,
                Err(err) => {
                    log::warn!("failed to read {PACKET_TAP_MAP} perf buffer: {err:#}");
                    metrics.inc_packets_dropped();
                    return Some(false);
                }
            };
            for _ in 0..events.lost {
                metrics.inc_packets_dropped();
            }
            for sample in &scratch[..events.read] {
                let Some((meta, packet_bytes)) = parse_tap_record(sample.as_ref()) else {
                    metrics.inc_packets_dropped();
                    continue;
                };
                let Some(sink) = sinks.get(&meta.ifindex) else {
                    continue;
                };
                let packet = AfXdpPacket {
                    interface: sink.name.clone(),
                    ifindex: meta.ifindex,
                    queue_id: 0,
                    link_type: LinkType::Ethernet,
                    data: packet_bytes.to_vec(),
                };
                match sink.sender.try_send(packet) {
                    Ok(()) => {}
                    Err(TrySendError::Full(_)) => {
                        metrics.inc_packets_dropped();
                    }
                    Err(TrySendError::Disconnected(_)) => {
                        return None;
                    }
                }
            }
            if events.read < scratch.len() {
                return Some(false);
            }
        }
        Some(buf.readable())
    }
}

#[cfg(target_os = "linux")]
pub use linux::PacketTapConsumers;

#[cfg(test)]
mod tests {
    use std::{
        collections::HashMap,
        sync::{Arc, Mutex},
    };

    use anyhow::Result;

    use super::{PacketTapMeta, parse_tap_record};

    // eBPF producer wire contract (rust/netprobe/ebpf/src/lib.rs): PacketTapMeta
    // is 16 bytes, PACKET_TAP_VERSION is 1 and TAP_SNAPLEN is 2048.
    const WIRE_META_LEN: usize = 16;
    const WIRE_VERSION: u16 = 1;
    const WIRE_SNAPLEN: usize = 2048;
    use crate::af_xdp::AfXdpPacket;
    use crate::af_xdp_classifier::{
        AfXdpClassifier, FlowTableEntry, FlowTableKey, FlowTableWriter,
    };
    use crate::dpi::LinkType;

    fn encode_tap_sample(
        version: u16,
        ifindex: u32,
        original_len: u32,
        captured_len: u32,
        payload: &[u8],
    ) -> Vec<u8> {
        let mut out = Vec::with_capacity(WIRE_META_LEN + payload.len());
        out.extend_from_slice(&version.to_ne_bytes());
        out.extend_from_slice(&0u16.to_ne_bytes());
        out.extend_from_slice(&ifindex.to_ne_bytes());
        out.extend_from_slice(&original_len.to_ne_bytes());
        out.extend_from_slice(&captured_len.to_ne_bytes());
        out.extend_from_slice(payload);
        out
    }

    fn eth_ipv4_tcp_http() -> Vec<u8> {
        let payload = b"GET / HTTP/1.1\r\nHost: example.com\r\n\r\n";
        let ip_len = 20 + 20 + payload.len();
        let mut frame = Vec::with_capacity(14 + ip_len);
        // Synthetic Ethernet header; the locally administered destination MAC
        // starts with an IPv4 version nibble and must still parse as Ethernet.
        frame.extend_from_slice(&[0x42, 0x00, 0x00, 0x00, 0x00, 0x01]);
        frame.extend_from_slice(&[0x00, 0x00, 0x5e, 0x00, 0x53, 0x02]);
        frame.extend_from_slice(&0x0800u16.to_be_bytes());
        // IPv4 header (TEST-NET-1 -> TEST-NET-2).
        frame.extend_from_slice(&[
            0x45,
            0x00,
            ((ip_len >> 8) & 0xff) as u8,
            (ip_len & 0xff) as u8,
            0x12,
            0x34,
            0x40,
            0x00,
            0x40,
            6,
            0x00,
            0x00,
            192,
            0,
            2,
            10,
            198,
            51,
            100,
            20,
        ]);
        // TCP header (49152 -> 80).
        frame.extend_from_slice(&49152u16.to_be_bytes());
        frame.extend_from_slice(&80u16.to_be_bytes());
        frame.extend_from_slice(&[0, 0, 0, 1, 0, 0, 0, 1, 0x50, 0x18, 0xfa, 0xf0, 0, 0, 0, 0]);
        frame.extend_from_slice(payload);
        frame
    }

    #[derive(Clone, Default)]
    struct RecordingFlowTable {
        entries: Arc<Mutex<HashMap<FlowTableKey, FlowTableEntry>>>,
    }

    impl FlowTableWriter for RecordingFlowTable {
        fn update_classification(
            &mut self,
            key: FlowTableKey,
            classified_as: u32,
            observed_at_unix_nano: i64,
        ) -> Result<()> {
            self.entries.lock().unwrap().insert(
                key,
                FlowTableEntry {
                    classified_as,
                    packets_seen: 1,
                    packets_redirected: 1,
                    reserved: 0,
                    last_seen_ns: observed_at_unix_nano as u64,
                },
            );
            Ok(())
        }
    }

    #[test]
    fn parse_tap_record_validates_abi_and_bounds() {
        let valid = encode_tap_sample(WIRE_VERSION, 2, 1500, 4, &[1, 2, 3, 4, 9, 9]);
        let (meta, bytes) = parse_tap_record(&valid).expect("valid truncated sample");
        assert_eq!(
            meta,
            PacketTapMeta {
                version: WIRE_VERSION,
                ifindex: 2,
                original_len: 1500,
                captured_len: 4,
            }
        );
        assert_eq!(bytes, &[1, 2, 3, 4]);

        let full = encode_tap_sample(
            WIRE_VERSION,
            2,
            9000,
            WIRE_SNAPLEN as u32,
            &vec![7u8; WIRE_SNAPLEN],
        );
        let (meta, bytes) = parse_tap_record(&full).expect("full-snaplen sample");
        assert_eq!(meta.captured_len as usize, WIRE_SNAPLEN);
        assert_eq!(bytes.len(), WIRE_SNAPLEN);

        let cases = [
            ("short header", vec![0u8; WIRE_META_LEN - 1]),
            (
                "version mismatch",
                encode_tap_sample(WIRE_VERSION + 1, 2, 4, 4, &[1, 2, 3, 4]),
            ),
            (
                "zero captured_len",
                encode_tap_sample(WIRE_VERSION, 2, 64, 0, &[]),
            ),
            (
                "captured exceeds snaplen",
                encode_tap_sample(
                    WIRE_VERSION,
                    2,
                    (WIRE_SNAPLEN + 1) as u32,
                    (WIRE_SNAPLEN + 1) as u32,
                    &vec![0u8; WIRE_SNAPLEN + 1],
                ),
            ),
            (
                "captured exceeds original",
                encode_tap_sample(WIRE_VERSION, 2, 3, 4, &[1, 2, 3, 4]),
            ),
            (
                "sample shorter than captured_len",
                encode_tap_sample(WIRE_VERSION, 2, 10, 10, &[1, 2, 3]),
            ),
        ];
        for (label, raw) in cases {
            assert!(
                parse_tap_record(&raw).is_none(),
                "expected None for {label}"
            );
        }
    }

    #[test]
    fn tapped_sample_flows_into_dpi_classifier_and_flow_table() {
        let frame = eth_ipv4_tcp_http();
        let raw = encode_tap_sample(
            WIRE_VERSION,
            2,
            frame.len() as u32,
            frame.len() as u32,
            &frame,
        );
        let (meta, payload) = parse_tap_record(&raw).expect("valid tap sample");
        let packet = AfXdpPacket {
            interface: "eth-default0".to_owned(),
            ifindex: meta.ifindex,
            queue_id: 0,
            link_type: LinkType::Ethernet,
            data: payload.to_vec(),
        };
        let flow_table = RecordingFlowTable::default();
        let mut classifier = AfXdpClassifier::new(flow_table.clone());

        let events = classifier.classify_packet(&packet, 42).expect("classify");

        assert_eq!(events.len(), 1);
        assert_eq!(events[0].protocol, "http1");
        assert_eq!(events[0].interface_name, "eth-default0");
        let entries = flow_table.entries.lock().unwrap();
        assert_eq!(entries.len(), 1);
        let (key, entry) = entries.iter().next().unwrap();
        assert_eq!(key.interface_index, 2);
        assert_eq!(key.flow.endpoint_a_port, 49152);
        assert_eq!(key.flow.endpoint_b_port, 80);
        // FNV-1a 32-bit of "http1" (offset basis 0x811c9dc5, prime 0x01000193).
        assert_eq!(entry.classified_as, 0x9cde_40fc);
    }
}

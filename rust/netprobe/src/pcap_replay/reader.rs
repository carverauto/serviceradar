//! Streaming classic `.pcap` and `.pcapng` block readers and link-layer
//! frame unwrappers. Detects format strictly by magic bytes, never by file
//! extension, and bounds-checks every block and frame length.

use std::{borrow::Cow, io::Read};

use anyhow::{Context, Result, bail};

use crate::dpi::LinkType;

const PCAP_MAGIC_US_LE: [u8; 4] = [0xd4, 0xc3, 0xb2, 0xa1];
const PCAP_MAGIC_US_BE: [u8; 4] = [0xa1, 0xb2, 0xc3, 0xd4];
const PCAP_MAGIC_NS_LE: [u8; 4] = [0x4d, 0x3c, 0xb2, 0xa1];
const PCAP_MAGIC_NS_BE: [u8; 4] = [0xa1, 0xb2, 0x3c, 0x4d];
const PCAPNG_BLOCK_SHB: [u8; 4] = [0x0a, 0x0d, 0x0d, 0x0a];

const PCAPNG_BYTE_ORDER_MAGIC_LE: [u8; 4] = [0x4d, 0x3c, 0x2b, 0x1a];
const PCAPNG_BYTE_ORDER_MAGIC_BE: [u8; 4] = [0x1a, 0x2b, 0x3c, 0x4d];

const PCAPNG_BLOCK_IDB: u32 = 0x0000_0001;
const PCAPNG_BLOCK_SPB: u32 = 0x0000_0003;
const PCAPNG_BLOCK_EPB: u32 = 0x0000_0006;

const PCAPNG_OPT_ENDOFOPT: u16 = 0;
const PCAPNG_OPT_IF_NAME: u16 = 2;
const PCAPNG_OPT_IF_TSRESOL: u16 = 9;

pub const LINKTYPE_NULL: u32 = 0;
pub const LINKTYPE_ETHERNET: u32 = 1;
pub const LINKTYPE_RAW: u32 = 101;
pub const LINKTYPE_LINUX_SLL: u32 = 113;
pub const LINKTYPE_LINUX_SLL2: u32 = 276;

const ETHERTYPE_IPV4: u16 = 0x0800;
const ETHERTYPE_IPV6: u16 = 0x86dd;
const ETHERTYPE_VLAN: u16 = 0x8100;
const ETHERTYPE_PROFINET_DCP: u16 = 0x8892;

const MAX_PCAP_PACKET_LEN: usize = 16 * 1024 * 1024;
const MAX_PCAPNG_BLOCK_LEN: usize = 32 * 1024 * 1024;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum ByteOrder {
    Little,
    Big,
}

impl ByteOrder {
    #[inline]
    fn u16(self, bytes: &[u8]) -> u16 {
        match self {
            Self::Little => u16::from_le_bytes([bytes[0], bytes[1]]),
            Self::Big => u16::from_be_bytes([bytes[0], bytes[1]]),
        }
    }

    #[inline]
    fn u32(self, bytes: &[u8]) -> u32 {
        match self {
            Self::Little => u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]),
            Self::Big => u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]),
        }
    }
}

pub(crate) struct DecodedFrame<'a> {
    pub(crate) link_type: LinkType,
    pub(crate) packet: &'a [u8],
    pub(crate) eth_frame: Option<Cow<'a, [u8]>>,
}

pub(crate) trait PacketSink {
    fn on_packet_read(&mut self);
    fn on_packet_skipped(&mut self);
    fn on_packet(&mut self, link_type: u32, interface_name: &str, ts_ns: i64, raw: &[u8]);
}

struct PcapNgInterface {
    link_type: u32,
    snaplen: u32,
    name: String,
    ts_base_is_pow2: bool,
    ts_exponent: u32,
}

impl PcapNgInterface {
    fn timestamp_to_ns(&self, ts_raw: u64) -> i64 {
        let denom: u128 = if self.ts_base_is_pow2 {
            1u128.checked_shl(self.ts_exponent).unwrap_or(u128::MAX)
        } else {
            10u128.saturating_pow(self.ts_exponent)
        }
        .max(1);
        let raw = u128::from(ts_raw);
        let secs = raw / denom;
        let rem = raw % denom;
        let ns = secs
            .saturating_mul(1_000_000_000)
            .saturating_add(rem.saturating_mul(1_000_000_000) / denom);
        ns.min(i64::MAX as u128) as i64
    }
}

pub(crate) fn read_capture_stream(
    reader: &mut dyn Read,
    default_iface: &str,
    sink: &mut dyn PacketSink,
) -> Result<&'static str> {
    let mut magic = [0u8; 4];
    reader
        .read_exact(&mut magic)
        .context("capture file is too short to contain a valid PCAP or PCAPNG header")?;

    match magic {
        PCAP_MAGIC_US_LE => {
            read_classic_pcap(reader, ByteOrder::Little, false, default_iface, sink)?;
            Ok("pcap")
        }
        PCAP_MAGIC_US_BE => {
            read_classic_pcap(reader, ByteOrder::Big, false, default_iface, sink)?;
            Ok("pcap")
        }
        PCAP_MAGIC_NS_LE => {
            read_classic_pcap(reader, ByteOrder::Little, true, default_iface, sink)?;
            Ok("pcap")
        }
        PCAP_MAGIC_NS_BE => {
            read_classic_pcap(reader, ByteOrder::Big, true, default_iface, sink)?;
            Ok("pcap")
        }
        PCAPNG_BLOCK_SHB => {
            read_pcapng(reader, default_iface, sink)?;
            Ok("pcapng")
        }
        _ => bail!(
            "unsupported capture magic {:02x}{:02x}{:02x}{:02x}; expected classic PCAP or PCAPNG",
            magic[0],
            magic[1],
            magic[2],
            magic[3]
        ),
    }
}

fn read_classic_pcap(
    reader: &mut dyn Read,
    order: ByteOrder,
    nanosecond: bool,
    default_iface: &str,
    sink: &mut dyn PacketSink,
) -> Result<()> {
    let mut rest = [0u8; 20];
    reader
        .read_exact(&mut rest)
        .context("truncated classic PCAP global header")?;
    let link_type = order.u32(&rest[16..20]);
    let mut pkt_hdr = [0u8; 16];
    let mut buf = Vec::new();

    loop {
        match read_exact_or_eof(reader, &mut pkt_hdr)? {
            ReadOutcome::Eof => break,
            ReadOutcome::Truncated => {
                sink.on_packet_read();
                sink.on_packet_skipped();
                break;
            }
            ReadOutcome::Full => {}
        }
        sink.on_packet_read();
        let ts_sec = u64::from(order.u32(&pkt_hdr[0..4]));
        let ts_frac = u64::from(order.u32(&pkt_hdr[4..8]));
        let incl_len = order.u32(&pkt_hdr[8..12]) as usize;
        if incl_len > MAX_PCAP_PACKET_LEN {
            sink.on_packet_skipped();
            break;
        }
        buf.resize(incl_len, 0);
        if read_exact_or_eof(reader, &mut buf)? != ReadOutcome::Full {
            sink.on_packet_skipped();
            break;
        }
        let subsec_ns = if nanosecond {
            ts_frac
        } else {
            ts_frac.saturating_mul(1_000)
        };
        let ts_ns = i128::from(ts_sec)
            .saturating_mul(1_000_000_000)
            .saturating_add(i128::from(subsec_ns))
            .min(i128::from(i64::MAX)) as i64;
        sink.on_packet(link_type, default_iface, ts_ns, &buf);
    }
    Ok(())
}

fn read_pcapng(
    reader: &mut dyn Read,
    default_iface: &str,
    sink: &mut dyn PacketSink,
) -> Result<()> {
    let mut cur_order = parse_pcapng_shb(reader)?;
    let mut interfaces: Vec<PcapNgInterface> = Vec::new();
    let mut block_hdr = [0u8; 8];
    let mut body = Vec::new();

    loop {
        match read_exact_or_eof(reader, &mut block_hdr)? {
            ReadOutcome::Eof => break,
            ReadOutcome::Truncated => {
                sink.on_packet_skipped();
                break;
            }
            ReadOutcome::Full => {}
        }
        if block_hdr[0..4] == PCAPNG_BLOCK_SHB {
            let mut bom = [0u8; 4];
            if read_exact_or_eof(reader, &mut bom)? != ReadOutcome::Full {
                sink.on_packet_skipped();
                break;
            }
            cur_order = parse_pcapng_shb_with_len_and_bom(reader, &block_hdr[4..8], &bom)?;
            interfaces.clear();
            continue;
        }
        let block_type = cur_order.u32(&block_hdr[0..4]);
        let total_len = cur_order.u32(&block_hdr[4..8]) as usize;
        if total_len < 12 || !total_len.is_multiple_of(4) || total_len > MAX_PCAPNG_BLOCK_LEN {
            sink.on_packet_skipped();
            break;
        }
        let body_len = total_len - 12;
        body.resize(body_len + 4, 0);
        if read_exact_or_eof(reader, &mut body)? != ReadOutcome::Full {
            sink.on_packet_skipped();
            break;
        }
        if cur_order.u32(&body[body_len..body_len + 4]) as usize != total_len {
            sink.on_packet_skipped();
            break;
        }
        let payload = &body[..body_len];
        match block_type {
            PCAPNG_BLOCK_IDB => {
                if let Some(iface) = parse_pcapng_idb(payload, cur_order, default_iface) {
                    interfaces.push(iface);
                }
            }
            PCAPNG_BLOCK_EPB => dispatch_epb(payload, cur_order, &interfaces, sink),
            PCAPNG_BLOCK_SPB => dispatch_spb(payload, cur_order, &interfaces, sink),
            _ => {}
        }
    }
    Ok(())
}

fn dispatch_epb(
    payload: &[u8],
    order: ByteOrder,
    interfaces: &[PcapNgInterface],
    sink: &mut dyn PacketSink,
) {
    sink.on_packet_read();
    if payload.len() < 20 {
        sink.on_packet_skipped();
        return;
    }
    let iface_id = order.u32(&payload[0..4]) as usize;
    let ts_raw =
        (u64::from(order.u32(&payload[4..8])) << 32) | u64::from(order.u32(&payload[8..12]));
    let cap_len = order.u32(&payload[12..16]) as usize;
    let Some(end) = 20usize.checked_add(cap_len) else {
        sink.on_packet_skipped();
        return;
    };
    if end > payload.len() || cap_len > MAX_PCAP_PACKET_LEN {
        sink.on_packet_skipped();
        return;
    }
    let Some(iface) = interfaces.get(iface_id) else {
        sink.on_packet_skipped();
        return;
    };
    sink.on_packet(
        iface.link_type,
        &iface.name,
        iface.timestamp_to_ns(ts_raw),
        &payload[20..end],
    );
}

fn dispatch_spb(
    payload: &[u8],
    order: ByteOrder,
    interfaces: &[PcapNgInterface],
    sink: &mut dyn PacketSink,
) {
    sink.on_packet_read();
    if payload.len() < 4 {
        sink.on_packet_skipped();
        return;
    }
    let orig_len = order.u32(&payload[0..4]) as usize;
    let Some(iface) = interfaces.first() else {
        sink.on_packet_skipped();
        return;
    };
    let avail = payload.len() - 4;
    let snap_cap = if iface.snaplen == 0 {
        avail
    } else {
        avail.min(iface.snaplen as usize)
    };
    let cap_len = snap_cap.min(orig_len);
    sink.on_packet(iface.link_type, &iface.name, 0, &payload[4..4 + cap_len]);
}

fn parse_pcapng_shb(reader: &mut dyn Read) -> Result<ByteOrder> {
    let mut len_and_bom = [0u8; 8];
    reader
        .read_exact(&mut len_and_bom)
        .context("truncated PCAPNG Section Header Block")?;
    parse_pcapng_shb_with_len_and_bom(reader, &len_and_bom[0..4], &len_and_bom[4..8])
}

fn parse_pcapng_shb_with_len_and_bom(
    reader: &mut dyn Read,
    len_bytes: &[u8],
    bom_bytes: &[u8],
) -> Result<ByteOrder> {
    let order = if bom_bytes == PCAPNG_BYTE_ORDER_MAGIC_LE {
        ByteOrder::Little
    } else if bom_bytes == PCAPNG_BYTE_ORDER_MAGIC_BE {
        ByteOrder::Big
    } else {
        bail!("invalid PCAPNG byte-order magic");
    };
    let total_len = order.u32(len_bytes) as usize;
    if total_len < 28 || !total_len.is_multiple_of(4) || total_len > MAX_PCAPNG_BLOCK_LEN {
        bail!("invalid PCAPNG Section Header Block length {total_len}");
    }
    let remaining = total_len - 12;
    let mut rest = vec![0u8; remaining];
    reader
        .read_exact(&mut rest)
        .context("truncated PCAPNG Section Header Block body")?;
    let trailing = order.u32(&rest[remaining - 4..remaining]) as usize;
    if trailing != total_len {
        bail!("PCAPNG Section Header Block trailer length {trailing} != header {total_len}");
    }
    Ok(order)
}

fn parse_pcapng_idb(
    payload: &[u8],
    order: ByteOrder,
    default_iface: &str,
) -> Option<PcapNgInterface> {
    if payload.len() < 8 {
        return None;
    }
    let link_type = u32::from(order.u16(&payload[0..2]));
    let snaplen = order.u32(&payload[4..8]);
    let mut name = default_iface.to_owned();
    let mut ts_base_is_pow2 = false;
    let mut ts_exponent = 6u32;

    let mut offset = 8usize;
    while offset + 4 <= payload.len() {
        let code = order.u16(&payload[offset..offset + 2]);
        let opt_len = usize::from(order.u16(&payload[offset + 2..offset + 4]));
        offset += 4;
        if code == PCAPNG_OPT_ENDOFOPT {
            break;
        }
        let end = offset.checked_add(opt_len)?;
        let val = payload.get(offset..end)?;
        offset = offset.checked_add((opt_len + 3) & !3)?;

        match code {
            PCAPNG_OPT_IF_NAME => {
                if let Ok(text) = std::str::from_utf8(val) {
                    let trimmed = text.trim_matches('\0').trim();
                    if !trimmed.is_empty() {
                        name = trimmed.to_owned();
                    }
                }
            }
            PCAPNG_OPT_IF_TSRESOL if val.len() == 1 => {
                ts_base_is_pow2 = val[0] & 0x80 != 0;
                ts_exponent = u32::from(val[0] & 0x7f);
            }
            _ => {}
        }
    }

    Some(PcapNgInterface {
        link_type,
        snaplen,
        name,
        ts_base_is_pow2,
        ts_exponent,
    })
}

pub(crate) fn decode_link_frame(link_type: u32, raw: &[u8]) -> Option<DecodedFrame<'_>> {
    match link_type {
        LINKTYPE_NULL => {
            if raw.len() < 4 {
                return None;
            }
            let af_le = u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]);
            let af_be = u32::from_be_bytes([raw[0], raw[1], raw[2], raw[3]]);
            let is_ip = |af: u32| matches!(af, 2 | 24 | 28 | 30);
            if !is_ip(af_le) && !is_ip(af_be) {
                return None;
            }
            Some(DecodedFrame {
                link_type: LinkType::RawIp,
                packet: &raw[4..],
                eth_frame: None,
            })
        }
        LINKTYPE_ETHERNET => Some(DecodedFrame {
            link_type: LinkType::Ethernet,
            packet: raw,
            eth_frame: Some(Cow::Borrowed(raw)),
        }),
        LINKTYPE_RAW => Some(DecodedFrame {
            link_type: LinkType::RawIp,
            packet: raw,
            eth_frame: None,
        }),
        LINKTYPE_LINUX_SLL => {
            if raw.len() < 16 {
                return None;
            }
            let addr_len = u16::from_be_bytes([raw[4], raw[5]]) as usize;
            let src_mac = (addr_len == 6).then(|| {
                let mut mac = [0u8; 6];
                mac.copy_from_slice(&raw[6..12]);
                mac
            });
            decode_cooked_payload(u16::from_be_bytes([raw[14], raw[15]]), src_mac, &raw[16..])
        }
        LINKTYPE_LINUX_SLL2 => {
            if raw.len() < 20 {
                return None;
            }
            let addr_len = usize::from(raw[11]);
            let src_mac = (addr_len == 6).then(|| {
                let mut mac = [0u8; 6];
                mac.copy_from_slice(&raw[12..18]);
                mac
            });
            decode_cooked_payload(u16::from_be_bytes([raw[0], raw[1]]), src_mac, &raw[20..])
        }
        _ => None,
    }
}

fn decode_cooked_payload<'a>(
    mut proto: u16,
    src_mac: Option<[u8; 6]>,
    mut payload: &'a [u8],
) -> Option<DecodedFrame<'a>> {
    if proto == ETHERTYPE_VLAN {
        if payload.len() < 4 {
            return None;
        }
        proto = u16::from_be_bytes([payload[2], payload[3]]);
        payload = &payload[4..];
    }
    match proto {
        ETHERTYPE_IPV4 | ETHERTYPE_IPV6 => Some(DecodedFrame {
            link_type: LinkType::RawIp,
            packet: payload,
            eth_frame: None,
        }),
        ETHERTYPE_PROFINET_DCP => {
            let mut eth = Vec::with_capacity(14 + payload.len());
            eth.extend_from_slice(&[0x01, 0x0e, 0xcf, 0x00, 0x00, 0x00]);
            eth.extend_from_slice(&src_mac.unwrap_or([0; 6]));
            eth.extend_from_slice(&ETHERTYPE_PROFINET_DCP.to_be_bytes());
            eth.extend_from_slice(payload);
            Some(DecodedFrame {
                link_type: LinkType::Ethernet,
                packet: payload,
                eth_frame: Some(Cow::Owned(eth)),
            })
        }
        _ => None,
    }
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum ReadOutcome {
    Full,
    Eof,
    Truncated,
}

fn read_exact_or_eof(reader: &mut dyn Read, buf: &mut [u8]) -> Result<ReadOutcome> {
    let mut filled = 0usize;
    while filled < buf.len() {
        match reader.read(&mut buf[filled..]) {
            Ok(0) => {
                return Ok(if filled == 0 {
                    ReadOutcome::Eof
                } else {
                    ReadOutcome::Truncated
                });
            }
            Ok(n) => filled += n,
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err.into()),
        }
    }
    Ok(ReadOutcome::Full)
}

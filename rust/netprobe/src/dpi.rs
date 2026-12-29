use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

pub mod dhcp;
pub mod ipp;
pub mod llmnr;
pub mod nbns;
pub mod ot;
pub mod rtsp_onvif;
pub mod sip;
pub mod ssdp;
pub mod text_headers;

use etherparse::{LaxPacketHeaders, LaxPayloadSlice, NetHeaders, TransportHeader};

use crate::{
    af_xdp_classifier::{canonical_flow_key, transport_protocol},
    census::MacAddress,
    classifier::{AnchorKey, CaptureFlags, EvidenceFamily, HostSignals, ModelState},
    fingerprint::{DpiPayloadContext, FLOW_ENDPOINT_A, FLOW_ENDPOINT_B, FingerprintAccumulator},
    proto::netprobe::DpiEvent,
    runtime_config::OtProtocolFlags,
};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum LinkType {
    Ethernet,
    #[cfg_attr(not(test), allow(dead_code))]
    RawIp,
}

#[derive(Clone, Debug)]
pub struct DpiPipeline {
    dissectors: Vec<Dissector>,
}

#[derive(Clone, Copy, Debug)]
struct Dissector {
    id: &'static str,
    protocol: &'static str,
    classify: fn(&Flow, &[u8]) -> Option<f32>,
}

#[derive(Clone, Debug, Eq, PartialEq)]
struct Flow {
    source_ip: IpAddr,
    destination_ip: IpAddr,
    source_port: u16,
    destination_port: u16,
    transport_protocol: &'static str,
}

const GNMI_PORTS: [u16; 4] = [6030, 9339, 57400, 50051];
const GNMI_TLS_ALPN_H2_CONFIDENCE: f32 = 0.97;

impl DpiPipeline {
    pub fn phase2() -> Self {
        Self {
            dissectors: vec![
                Dissector {
                    id: "bittorrent_handshake",
                    protocol: "bittorrent",
                    classify: classify_bittorrent,
                },
                Dissector {
                    id: "http2_cleartext_preface",
                    protocol: "http2",
                    classify: classify_http2,
                },
                Dissector {
                    id: "http1_start_line",
                    protocol: "http1",
                    classify: classify_http1,
                },
                Dissector {
                    id: "gnmi_tls_alpn_h2",
                    protocol: "gnmi.candidate",
                    classify: classify_gnmi_tls_alpn_h2,
                },
                Dissector {
                    id: "tls_sni",
                    protocol: "tls",
                    classify: classify_tls,
                },
                Dissector {
                    id: "dns_header",
                    protocol: "dns",
                    classify: classify_dns,
                },
                Dissector {
                    id: "dhcp_options",
                    protocol: "dhcp",
                    classify: classify_dhcp,
                },
                Dissector {
                    id: "dhcpv6_options",
                    protocol: "dhcpv6",
                    classify: classify_dhcpv6,
                },
                Dissector {
                    id: "ssh_banner",
                    protocol: "ssh",
                    classify: classify_ssh,
                },
                Dissector {
                    id: "ftp_control",
                    protocol: "ftp",
                    classify: classify_ftp,
                },
                Dissector {
                    id: "quic_version_negotiation",
                    protocol: "quic",
                    classify: classify_quic,
                },
                Dissector {
                    id: "mqtt_fixed_header",
                    protocol: "mqtt",
                    classify: classify_mqtt,
                },
            ],
        }
    }

    #[allow(dead_code)]
    pub fn analyze_packet(
        &self,
        interface_name: &str,
        observed_at_unix_nano: i64,
        link_type: LinkType,
        packet: &[u8],
    ) -> Vec<DpiEvent> {
        self.analyze_packet_with_fingerprints(
            interface_name,
            0,
            observed_at_unix_nano,
            link_type,
            packet,
            None,
        )
    }

    pub fn analyze_packet_with_fingerprints(
        &self,
        interface_name: &str,
        ifindex: u32,
        observed_at_unix_nano: i64,
        link_type: LinkType,
        packet: &[u8],
        fingerprint_accumulator: Option<&FingerprintAccumulator>,
    ) -> Vec<DpiEvent> {
        let Some((flow, payload)) = parse_flow(link_type, packet) else {
            return Vec::new();
        };
        if let Some(accumulator) = fingerprint_accumulator
            && let Some(flow_key) = flow_key(&flow)
        {
            accumulator.observe_dpi_payload_with_context(
                DpiPayloadContext {
                    ifindex,
                    flow_key,
                    source_endpoint: source_endpoint(&flow, &flow_key),
                    source_port: flow.source_port,
                    destination_port: flow.destination_port,
                    transport_protocol: flow.transport_protocol,
                },
                payload,
                observed_at_unix_nano,
            );
        }

        self.dissectors
            .iter()
            .filter_map(|dissector| {
                (dissector.classify)(&flow, payload).map(|confidence| (dissector, confidence))
            })
            .max_by(|(_left, left_confidence), (_right, right_confidence)| {
                left_confidence.total_cmp(right_confidence)
            })
            .map(|(dissector, confidence)| {
                vec![event_from_match(
                    interface_name,
                    observed_at_unix_nano,
                    &flow,
                    dissector,
                    confidence,
                )]
            })
            .unwrap_or_default()
    }
}

impl DpiPipeline {
    /// Extract local classification signals separately from [`Self::analyze_packet`].
    /// Treat the result as sensitive even with default [`CaptureFlags`].
    ///
    /// Attribute DHCP to the client, discovery announcements and SIP to
    /// the sender, and printing and RTSP to the service endpoint. Ignore
    /// SSDP searches and LLMNR queries.
    #[allow(dead_code)]
    pub fn observe_classification_packet(
        packet: &[u8],
        capture_flags: CaptureFlags,
    ) -> Option<(AnchorKey, EvidenceFamily, HostSignals)> {
        let (flow, payload) = parse_flow_auto(packet)?;
        if flow.transport_protocol == "udp" {
            match (flow.source_port, flow.destination_port) {
                (68, 67) => {
                    let obs = dhcp::parse_dhcpv4_internal(payload)?;
                    let is_client_message = matches!(
                        obs.summary.message_type,
                        Some(
                            dhcp::DhcpMessageType::Discover
                                | dhcp::DhcpMessageType::Request
                                | dhcp::DhcpMessageType::Decline
                                | dhcp::DhcpMessageType::Release
                                | dhcp::DhcpMessageType::Inform
                        )
                    );
                    if !is_client_message {
                        return None;
                    }
                    let anchor = ip_anchor(flow.source_ip).or_else(|| {
                        AnchorKey::from_mac_or_ip(obs.chaddr.map(MacAddress::new), None)
                    })?;
                    return Some((anchor, EvidenceFamily::Dhcp, dhcp_signals("dhcp", &obs)));
                }
                (546, 547) => {
                    let obs = dhcp::parse_dhcpv6_internal(payload)?;
                    return Some((
                        ip_anchor(flow.source_ip)?,
                        EvidenceFamily::Dhcp,
                        dhcp_signals("dhcpv6", &obs),
                    ));
                }
                (1900, _) | (_, 1900) => {
                    let obs = ssdp::parse_ssdp(payload)?;
                    if obs.kind == ssdp::SsdpKind::MSearch {
                        return None;
                    }
                    return Some((
                        ip_anchor(flow.source_ip)?,
                        EvidenceFamily::Ssdp,
                        HostSignals {
                            protocol: Some("ssdp".to_owned()),
                            ssdp_server: obs.server,
                            ssdp_target_type: obs.target_type,
                            ..Default::default()
                        },
                    ));
                }
                (137, _) | (_, 137) => {
                    let obs = nbns::parse_nbns(payload, flow.source_ip)?;
                    return Some((
                        ip_anchor(flow.source_ip)?,
                        EvidenceFamily::Nbns,
                        HostSignals {
                            protocol: Some("nbns".to_owned()),
                            nbns_roles: obs
                                .roles
                                .into_iter()
                                .map(|r| r.as_str().to_owned())
                                .collect(),
                            ..Default::default()
                        },
                    ));
                }
                (5355, _) | (_, 5355) => {
                    let obs = llmnr::parse_llmnr(payload)?;
                    if !obs.is_response {
                        return None;
                    }
                    return Some((
                        ip_anchor(flow.source_ip)?,
                        EvidenceFamily::Llmnr,
                        HostSignals {
                            protocol: Some("llmnr".to_owned()),
                            llmnr_responder: obs.is_response,
                            ..Default::default()
                        },
                    ));
                }
                (3702, _) | (_, 3702) => {
                    let obs = rtsp_onvif::parse_rtsp_or_onvif(payload)?;
                    return Some((
                        ip_anchor(flow.source_ip)?,
                        EvidenceFamily::RtspOnvif,
                        HostSignals {
                            protocol: Some("onvif".to_owned()),
                            onvif_types: obs.device_types,
                            onvif_hardware: obs.hardware,
                            ..Default::default()
                        },
                    ));
                }
                (5060, _) | (_, 5060) | (5061, _) | (_, 5061) => {
                    let obs = sip::parse_sip(payload)?;
                    return Some((
                        ip_anchor(flow.source_ip)?,
                        EvidenceFamily::SipSdp,
                        sip_signals(obs),
                    ));
                }
                _ => return None,
            }
        }

        if flow.transport_protocol == "tcp" {
            match (flow.source_port, flow.destination_port) {
                (631, _) | (_, 631) | (9100, _) | (_, 9100) => {
                    let obs = ipp::parse_ipp_or_jetdirect(payload, capture_flags.http_uri)?;
                    let proto = match obs.protocol {
                        ipp::PrintProtocol::Ipp => "ipp",
                        ipp::PrintProtocol::JetDirectPjl => "jetdirect",
                    };
                    return Some((
                        service_owner(&flow, &[631, 9100])?,
                        EvidenceFamily::IppJetdirect,
                        HostSignals {
                            protocol: Some(proto.to_owned()),
                            ipp_model_hint: obs.model_hint,
                            ..Default::default()
                        },
                    ));
                }
                (554, _) | (_, 554) | (8554, _) | (_, 8554) => {
                    let obs = rtsp_onvif::parse_rtsp_or_onvif(payload)?;
                    return Some((
                        service_owner(&flow, &[554, 8554])?,
                        EvidenceFamily::RtspOnvif,
                        HostSignals {
                            protocol: Some("rtsp".to_owned()),
                            rtsp_server: obs.server,
                            ..Default::default()
                        },
                    ));
                }
                (5060, _) | (_, 5060) | (5061, _) | (_, 5061) => {
                    let obs = sip::parse_sip(payload)?;
                    return Some((
                        ip_anchor(flow.source_ip)?,
                        EvidenceFamily::SipSdp,
                        sip_signals(obs),
                    ));
                }
                _ => return None,
            }
        }

        None
    }

    /// Extract Phase 2 OT / ICS / BMS classification signals for IP-carried
    /// protocols, gated by explicit opt-in [`OtProtocolFlags`] (all `false` by
    /// default). L2 PROFINET DCP (`0x8892`) is handled by
    /// [`Self::observe_profinet_dcp_frame`].
    #[allow(dead_code)]
    pub fn observe_ot_classification_packet(
        packet: &[u8],
        ot_flags: OtProtocolFlags,
        capture_flags: CaptureFlags,
    ) -> Option<(AnchorKey, EvidenceFamily, HostSignals)> {
        if !ot_flags.any_enabled() {
            return None;
        }
        let (flow, payload) = parse_flow_auto(packet)?;
        let anchor = ip_anchor(flow.source_ip)?;

        if flow.transport_protocol == "tcp" {
            match (flow.source_port, flow.destination_port) {
                (502, _) | (_, 502) if ot_flags.modbus_tcp => {
                    let obs = ot::modbus_tcp::parse_modbus_tcp(
                        payload,
                        flow.source_port,
                        flow.destination_port,
                    )?;
                    return Some((
                        anchor,
                        EvidenceFamily::OtIdentity,
                        HostSignals {
                            protocol: Some("modbus_tcp".to_owned()),
                            ot_role: Some(obs.role.as_str().to_owned()),
                            ot_model_hint: obs.model_hint,
                            firmware_version: obs.firmware_version,
                            ..Default::default()
                        },
                    ));
                }
                (44818, _) | (_, 44818) if ot_flags.ethernet_ip_cip => {
                    let obs =
                        ot::ethernet_ip_cip::parse_ethernet_ip(payload, capture_flags.ot_serial)?;
                    return Some((
                        anchor,
                        EvidenceFamily::OtIdentity,
                        HostSignals {
                            protocol: Some("ethernet_ip_cip".to_owned()),
                            ot_role: Some(obs.role.as_str().to_owned()),
                            ot_vendor_id: obs.vendor_id.map(u32::from),
                            ot_device_type: obs.device_type_name.map(str::to_owned),
                            ot_model_hint: obs.model_hint,
                            firmware_version: obs.firmware_version,
                            ..Default::default()
                        },
                    ));
                }
                (102, _) | (_, 102) if ot_flags.s7comm => {
                    let obs = ot::s7comm::parse_s7comm(payload)?;
                    return Some((
                        anchor,
                        EvidenceFamily::OtIdentity,
                        HostSignals {
                            protocol: Some("s7comm".to_owned()),
                            ot_role: Some(obs.role.as_str().to_owned()),
                            ot_family: obs.family.map(str::to_owned),
                            ot_model_hint: obs.model_hint,
                            firmware_version: obs.firmware_version,
                            ..Default::default()
                        },
                    ));
                }
                (4840, _) | (_, 4840) if ot_flags.opc_ua => {
                    let obs = ot::opc_ua::parse_opc_ua(payload, capture_flags.opc_ua_url)?;
                    return Some((
                        anchor,
                        EvidenceFamily::OtIdentity,
                        HostSignals {
                            protocol: Some("opc_ua".to_owned()),
                            ot_role: Some(obs.role.as_str().to_owned()),
                            ..Default::default()
                        },
                    ));
                }
                (20000, _) | (_, 20000) if ot_flags.dnp3 => {
                    let obs = ot::dnp3::parse_dnp3(payload)?;
                    return Some((
                        anchor,
                        EvidenceFamily::OtIdentity,
                        HostSignals {
                            protocol: Some("dnp3".to_owned()),
                            ot_role: Some(obs.role.as_str().to_owned()),
                            ..Default::default()
                        },
                    ));
                }
                (2404, _) | (_, 2404) if ot_flags.iec104 => {
                    let obs = ot::iec104::parse_iec104(payload)?;
                    return Some((
                        anchor,
                        EvidenceFamily::OtIdentity,
                        HostSignals {
                            protocol: Some("iec104".to_owned()),
                            ot_role: Some(obs.role.as_str().to_owned()),
                            ..Default::default()
                        },
                    ));
                }
                _ => return None,
            }
        }

        if flow.transport_protocol == "udp" {
            match (flow.source_port, flow.destination_port) {
                (44818, _) | (_, 44818) if ot_flags.ethernet_ip_cip => {
                    let obs =
                        ot::ethernet_ip_cip::parse_ethernet_ip(payload, capture_flags.ot_serial)?;
                    return Some((
                        anchor,
                        EvidenceFamily::OtIdentity,
                        HostSignals {
                            protocol: Some("ethernet_ip_cip".to_owned()),
                            ot_role: Some(obs.role.as_str().to_owned()),
                            ot_vendor_id: obs.vendor_id.map(u32::from),
                            ot_device_type: obs.device_type_name.map(str::to_owned),
                            ot_model_hint: obs.model_hint,
                            firmware_version: obs.firmware_version,
                            ..Default::default()
                        },
                    ));
                }
                (2222, _) | (_, 2222) if ot_flags.ethernet_ip_cip => {
                    let obs = ot::ethernet_ip_cip::parse_cip_implicit_io(payload)?;
                    return Some((
                        anchor,
                        EvidenceFamily::OtIdentity,
                        HostSignals {
                            protocol: Some("ethernet_ip_cip".to_owned()),
                            ot_role: Some(obs.role.as_str().to_owned()),
                            ..Default::default()
                        },
                    ));
                }
                (47808, _) | (_, 47808) if ot_flags.bacnet_ip => {
                    let obs = ot::bacnet_ip::parse_bacnet_ip(payload)?;
                    return Some((
                        anchor,
                        EvidenceFamily::OtIdentity,
                        HostSignals {
                            protocol: Some("bacnet_ip".to_owned()),
                            ot_role: Some(obs.role.as_str().to_owned()),
                            ot_vendor_id: obs.vendor_id,
                            ot_model_hint: obs.model_hint,
                            firmware_version: obs.firmware_version,
                            ..Default::default()
                        },
                    ));
                }
                (20000, _) | (_, 20000) if ot_flags.dnp3 => {
                    let obs = ot::dnp3::parse_dnp3(payload)?;
                    return Some((
                        anchor,
                        EvidenceFamily::OtIdentity,
                        HostSignals {
                            protocol: Some("dnp3".to_owned()),
                            ot_role: Some(obs.role.as_str().to_owned()),
                            ..Default::default()
                        },
                    ));
                }
                (1628, _) | (_, 1628) | (1629, _) | (_, 1629) if ot_flags.cea852_lonworks => {
                    let obs = ot::cea852_lonworks::parse_cea852_lonworks(payload)?;
                    return Some((
                        anchor,
                        EvidenceFamily::OtIdentity,
                        HostSignals {
                            protocol: Some("cea852_lonworks".to_owned()),
                            ot_role: Some(obs.role.as_str().to_owned()),
                            ..Default::default()
                        },
                    ));
                }
                _ => return None,
            }
        }

        None
    }

    /// Extract Phase 2 L2 PROFINET DCP (`0x8892`) signals, gated by both
    /// `ot_flags.profinet_dcp` and the explicit per-interface allowlist.
    #[allow(dead_code)]
    pub fn observe_profinet_dcp_frame(
        ethernet_frame: &[u8],
        interface_name: &str,
        allowed_interfaces: &[String],
        ot_flags: OtProtocolFlags,
        capture_flags: CaptureFlags,
    ) -> Option<(AnchorKey, EvidenceFamily, HostSignals)> {
        if !ot_flags.profinet_dcp {
            return None;
        }
        let obs = ot::profinet_dcp::parse_profinet_dcp_ethernet(
            ethernet_frame,
            interface_name,
            allowed_interfaces,
            capture_flags.profinet_name_of_station,
        )?;
        let anchor = AnchorKey::from_mac_or_ip(Some(MacAddress::new(obs.source_mac)), None)?;
        let mut ot_model_hint = ModelState::Unseen;
        if let Some(device_type) = obs.device_type.as_deref() {
            ot_model_hint.add(device_type);
        }
        Some((
            anchor,
            EvidenceFamily::OtIdentity,
            HostSignals {
                protocol: Some("profinet_dcp".to_owned()),
                ot_role: Some(obs.role.as_str().to_owned()),
                ot_vendor_id: obs.vendor_id.map(u32::from),
                ot_model_hint,
                ..Default::default()
            },
        ))
    }
}

fn ip_anchor(ip: IpAddr) -> Option<AnchorKey> {
    (!ip.is_unspecified()).then_some(AnchorKey::Ip(ip))
}

/// The endpoint holding exactly one of `service_ports` owns the evidence;
/// flows where neither or both endpoints use a service port are ambiguous.
fn service_owner(flow: &Flow, service_ports: &[u16]) -> Option<AnchorKey> {
    match (
        service_ports.contains(&flow.source_port),
        service_ports.contains(&flow.destination_port),
    ) {
        (true, false) => ip_anchor(flow.source_ip),
        (false, true) => ip_anchor(flow.destination_ip),
        _ => None,
    }
}

fn dhcp_signals(protocol: &str, obs: &dhcp::DhcpInternalObservation) -> HostSignals {
    HostSignals {
        protocol: Some(protocol.to_owned()),
        dhcp_prl_csv: (!obs.summary.parameter_request_list.is_empty())
            .then(|| obs.summary.parameter_request_list_csv()),
        dhcp_vendor_class: obs.vendor_class().map(str::to_owned),
        dhcp_hostname: obs.hostname().map(str::to_owned),
        ..Default::default()
    }
}

fn sip_signals(obs: sip::SipObservation) -> HostSignals {
    HostSignals {
        protocol: Some("sip".to_owned()),
        sip_banner: obs.banner,
        sip_has_audio: obs.has_audio,
        sip_has_video: obs.has_video,
        ..Default::default()
    }
}

fn source_endpoint(flow: &Flow, flow_key: &crate::af_xdp_classifier::FlowKey) -> u8 {
    let source_addr = match flow.source_ip {
        IpAddr::V4(addr) => {
            let mut out = [0u8; 16];
            out[..4].copy_from_slice(&addr.octets());
            out
        }
        IpAddr::V6(addr) => addr.octets(),
    };
    if flow_key.endpoint_a_port == flow.source_port && flow_key.endpoint_a_addr == source_addr {
        FLOW_ENDPOINT_A
    } else {
        FLOW_ENDPOINT_B
    }
}

fn flow_key(flow: &Flow) -> Option<crate::af_xdp_classifier::FlowKey> {
    canonical_flow_key(
        flow.source_ip,
        flow.destination_ip,
        flow.source_port,
        flow.destination_port,
        transport_protocol(flow.transport_protocol)?,
    )
}

/// Decode a captured packet, preferring Ethernet framing whenever it yields
/// an IP and transport header, so a destination MAC whose first nibble is 4
/// or 6 is never mistaken for a raw IP version field.
fn parse_flow_auto(packet: &[u8]) -> Option<(Flow, &[u8])> {
    let complete =
        |headers: &LaxPacketHeaders<'_>| headers.net.is_some() && headers.transport.is_some();
    let headers = LaxPacketHeaders::from_ethernet(packet)
        .ok()
        .filter(complete)
        .or_else(|| LaxPacketHeaders::from_ip(packet).ok().filter(complete))?;
    flow_from_headers(headers)
}

fn parse_flow(link_type: LinkType, packet: &[u8]) -> Option<(Flow, &[u8])> {
    let headers = match link_type {
        LinkType::Ethernet => LaxPacketHeaders::from_ethernet(packet).ok()?,
        LinkType::RawIp => LaxPacketHeaders::from_ip(packet).ok()?,
    };
    flow_from_headers(headers)
}

fn flow_from_headers(headers: LaxPacketHeaders<'_>) -> Option<(Flow, &[u8])> {
    let (source_ip, destination_ip) = ip_pair(headers.net.as_ref()?)?;
    let payload = match headers.payload {
        LaxPayloadSlice::Tcp { payload, .. } | LaxPayloadSlice::Udp { payload, .. } => payload,
        _ => return None,
    };

    match headers.transport.as_ref()? {
        TransportHeader::Tcp(tcp) => Some((
            Flow {
                source_ip,
                destination_ip,
                source_port: tcp.source_port,
                destination_port: tcp.destination_port,
                transport_protocol: "tcp",
            },
            payload,
        )),
        TransportHeader::Udp(udp) => Some((
            Flow {
                source_ip,
                destination_ip,
                source_port: udp.source_port,
                destination_port: udp.destination_port,
                transport_protocol: "udp",
            },
            payload,
        )),
        _ => None,
    }
}

fn ip_pair(headers: &NetHeaders) -> Option<(IpAddr, IpAddr)> {
    match headers {
        NetHeaders::Ipv4(header, _) => Some((
            IpAddr::V4(Ipv4Addr::from(header.source)),
            IpAddr::V4(Ipv4Addr::from(header.destination)),
        )),
        NetHeaders::Ipv6(header, _) => Some((
            IpAddr::V6(Ipv6Addr::from(header.source)),
            IpAddr::V6(Ipv6Addr::from(header.destination)),
        )),
        NetHeaders::Arp(_) => None,
    }
}

fn event_from_match(
    interface_name: &str,
    observed_at_unix_nano: i64,
    flow: &Flow,
    dissector: &Dissector,
    confidence: f32,
) -> DpiEvent {
    DpiEvent {
        source_ip: flow.source_ip.to_string(),
        destination_ip: flow.destination_ip.to_string(),
        source_port: u32::from(flow.source_port),
        destination_port: u32::from(flow.destination_port),
        transport_protocol: flow.transport_protocol.to_string(),
        protocol: dissector.protocol.to_string(),
        confidence,
        observed_at_unix_nano,
        interface_name: interface_name.to_string(),
        profile_id: String::new(),
        dissector_id: dissector.id.to_string(),
    }
}

fn classify_http1(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.transport_protocol != "tcp" {
        return None;
    }

    const METHODS: [&[u8]; 9] = [
        b"GET ",
        b"POST ",
        b"PUT ",
        b"PATCH ",
        b"DELETE ",
        b"HEAD ",
        b"OPTIONS ",
        b"TRACE ",
        b"CONNECT ",
    ];
    if METHODS.iter().any(|method| payload.starts_with(method))
        || payload.starts_with(b"HTTP/1.0 ")
        || payload.starts_with(b"HTTP/1.1 ")
    {
        return Some(0.95);
    }

    None
}

fn classify_http2(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.transport_protocol == "tcp" && payload.starts_with(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
    {
        Some(0.98)
    } else {
        None
    }
}

fn classify_gnmi_tls_alpn_h2(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.transport_protocol != "tcp" {
        return None;
    }
    if !GNMI_PORTS.contains(&flow.destination_port) {
        return None;
    }
    if crate::ja4::tls_client_hello_has_alpn(payload, b"h2") {
        Some(GNMI_TLS_ALPN_H2_CONFIDENCE)
    } else {
        None
    }
}

fn classify_tls(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.transport_protocol != "tcp" || payload.len() < 5 {
        return None;
    }
    if payload[0] != 0x16 || payload[1] != 0x03 || !(0x00..=0x04).contains(&payload[2]) {
        return None;
    }

    if tls_client_hello_has_sni(payload) {
        Some(0.95)
    } else {
        Some(0.75)
    }
}

fn tls_client_hello_has_sni(payload: &[u8]) -> bool {
    if payload.len() < 9 || payload[5] != 0x01 {
        return false;
    }
    let record_len = u16::from_be_bytes([payload[3], payload[4]]) as usize;
    if payload.len() < 5 + record_len || record_len < 4 {
        return false;
    }
    let handshake_len =
        ((payload[6] as usize) << 16) | ((payload[7] as usize) << 8) | payload[8] as usize;
    let mut offset = 9;
    if handshake_len < 38 || payload.len() < offset + handshake_len {
        return false;
    }

    offset += 2 + 32;
    let Some(session_len) = payload.get(offset).copied().map(usize::from) else {
        return false;
    };
    offset += 1 + session_len;
    if payload.len() < offset + 2 {
        return false;
    }
    let cipher_len = u16::from_be_bytes([payload[offset], payload[offset + 1]]) as usize;
    offset += 2 + cipher_len;
    let Some(compression_len) = payload.get(offset).copied().map(usize::from) else {
        return false;
    };
    offset += 1 + compression_len;
    if payload.len() < offset + 2 {
        return false;
    }
    let extensions_len = u16::from_be_bytes([payload[offset], payload[offset + 1]]) as usize;
    offset += 2;
    let extensions_end = offset.saturating_add(extensions_len).min(payload.len());

    while offset + 4 <= extensions_end {
        let extension_type = u16::from_be_bytes([payload[offset], payload[offset + 1]]);
        let extension_len = u16::from_be_bytes([payload[offset + 2], payload[offset + 3]]) as usize;
        offset += 4;
        if offset + extension_len > extensions_end {
            return false;
        }
        if extension_type == 0 && extension_len > 2 {
            return true;
        }
        offset += extension_len;
    }

    false
}

fn classify_dns(flow: &Flow, payload: &[u8]) -> Option<f32> {
    match flow.transport_protocol {
        "udp" => classify_dns_message(flow, payload),
        "tcp" => {
            if payload.len() < 14 {
                return None;
            }
            let message_len = u16::from_be_bytes([payload[0], payload[1]]) as usize;
            if message_len < 12 || payload.len() < 2 + message_len {
                return None;
            }
            classify_dns_message(flow, &payload[2..2 + message_len])
        }
        _ => None,
    }
}

fn classify_dns_message(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.source_port != 53 && flow.destination_port != 53 {
        return None;
    }
    if payload.len() < 12 {
        return None;
    }
    let qdcount = u16::from_be_bytes([payload[4], payload[5]]);
    let ancount = u16::from_be_bytes([payload[6], payload[7]]);
    let nscount = u16::from_be_bytes([payload[8], payload[9]]);
    let arcount = u16::from_be_bytes([payload[10], payload[11]]);
    if qdcount == 0 && ancount == 0 && nscount == 0 && arcount == 0 {
        return None;
    }
    let opcode = (payload[2] >> 3) & 0x0f;
    if opcode > 5 {
        return None;
    }

    Some(0.95)
}

fn classify_dhcp(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.transport_protocol != "udp" {
        return None;
    }
    if !matches!(
        (flow.source_port, flow.destination_port),
        (67, 68) | (68, 67)
    ) {
        return None;
    }

    dhcp::parse_dhcpv4(payload).map(|_| 0.98)
}

fn classify_dhcpv6(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.transport_protocol != "udp" {
        return None;
    }
    if !matches!(
        (flow.source_port, flow.destination_port),
        (546, 547) | (547, 546)
    ) {
        return None;
    }

    dhcp::parse_dhcpv6(payload).map(|_| 0.98)
}

fn classify_ssh(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.transport_protocol == "tcp" && payload.starts_with(b"SSH-") {
        Some(0.98)
    } else {
        None
    }
}

fn classify_ftp(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.transport_protocol != "tcp" {
        return None;
    }
    if payload.starts_with(b"USER ")
        || payload.starts_with(b"PASS ")
        || payload.starts_with(b"SYST")
        || payload.starts_with(b"220 ")
        || payload.starts_with(b"331 ")
        || payload.starts_with(b"230 ")
    {
        return Some(0.90);
    }
    None
}

fn classify_quic(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.transport_protocol != "udp" || payload.len() < 6 || payload[0] & 0x80 == 0 {
        return None;
    }
    let version = u32::from_be_bytes([payload[1], payload[2], payload[3], payload[4]]);
    if version == 0 { Some(0.98) } else { None }
}

fn classify_mqtt(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.transport_protocol != "tcp" || payload.len() < 2 {
        return None;
    }

    let packet_type = payload[0] >> 4;
    if packet_type != 1 {
        return None;
    }

    let (_remaining_len, used) = mqtt_remaining_length(&payload[1..])?;
    let protocol_offset = 1 + used;
    if payload.len() < protocol_offset + 2 {
        return None;
    }
    let protocol_len =
        u16::from_be_bytes([payload[protocol_offset], payload[protocol_offset + 1]]) as usize;
    let protocol_start = protocol_offset + 2;
    let protocol_end = protocol_start + protocol_len;
    if payload.len() < protocol_end {
        return None;
    }

    if &payload[protocol_start..protocol_end] == b"MQTT"
        || &payload[protocol_start..protocol_end] == b"MQIsdp"
    {
        Some(0.95)
    } else {
        None
    }
}

fn mqtt_remaining_length(bytes: &[u8]) -> Option<(usize, usize)> {
    let mut value = 0usize;
    let mut multiplier = 1usize;

    for (idx, byte) in bytes.iter().take(4).enumerate() {
        value = value.saturating_add(usize::from(byte & 0x7f).saturating_mul(multiplier));
        if byte & 0x80 == 0 {
            return Some((value, idx + 1));
        }
        multiplier = multiplier.saturating_mul(128);
    }
    None
}

fn classify_bittorrent(flow: &Flow, payload: &[u8]) -> Option<f32> {
    if flow.transport_protocol == "tcp" && payload.starts_with(b"\x13BitTorrent protocol") {
        Some(0.98)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::{DpiPipeline, LinkType};
    use prost::Message;

    struct DpiCase {
        protocol: &'static str,
        dissector_id: &'static str,
        packet: Vec<u8>,
    }

    #[test]
    fn classifies_phase2_protocols_without_payload_fields() {
        let pipeline = DpiPipeline::phase2();

        for case in dpi_cases() {
            let events = pipeline.analyze_packet("eth0", 123, LinkType::RawIp, &case.packet);

            assert_eq!(events.len(), 1, "expected one event for {}", case.protocol);
            let event = &events[0];
            assert_eq!(event.protocol, case.protocol);
            assert_eq!(event.dissector_id, case.dissector_id);
            assert_eq!(event.source_ip, "192.0.2.10");
            assert_eq!(event.destination_ip, "198.51.100.20");
            assert_eq!(event.interface_name, "eth0");
            assert_eq!(event.observed_at_unix_nano, 123);
            assert!(event.confidence > 0.5);
        }
    }

    #[test]
    fn classifies_each_phase2_protocol_from_pcap_fixtures() {
        let pipeline = DpiPipeline::phase2();

        for case in dpi_cases() {
            let written = fixture_pcap(&[case.packet]);
            let packets = read_fixture_pcap(&written);
            assert_eq!(packets.len(), 1, "one packet per fixture");
            let events = pipeline.analyze_packet("eth0", 456, LinkType::RawIp, &packets[0]);

            assert_eq!(
                events.len(),
                1,
                "expected one pcap fixture event for {}",
                case.protocol
            );
            let event = &events[0];
            assert_eq!(event.protocol, case.protocol);
            assert_eq!(event.dissector_id, case.dissector_id);
            assert_eq!(event.source_ip, "192.0.2.10");
            assert_eq!(event.destination_ip, "198.51.100.20");
            assert_eq!(event.interface_name, "eth0");
            assert_eq!(event.observed_at_unix_nano, 456);
            assert!(event.confidence > 0.5);
        }
    }

    #[test]
    fn does_not_emit_uri_or_dns_names() {
        let pipeline = DpiPipeline::phase2();
        let events = pipeline.analyze_packet(
            "eth0",
            123,
            LinkType::RawIp,
            &tcp_packet(
                49152,
                80,
                b"GET /top-secret HTTP/1.1\r\nHost: internal\r\n\r\n",
            ),
        );

        let encoded = format!("{:?}", events[0]);
        assert!(!encoded.contains("top-secret"));
        assert!(!encoded.contains("internal"));

        let encoded = events[0].encode_to_vec();
        assert!(
            !encoded
                .windows(b"top-secret".len())
                .any(|w| w == b"top-secret")
        );
        assert!(!encoded.windows(b"internal".len()).any(|w| w == b"internal"));

        let gnmi_events = pipeline.analyze_packet(
            "eth0",
            123,
            LinkType::RawIp,
            &tcp_packet(
                49152,
                6030,
                &tls_client_hello_with_sni_and_alpn(b"secret-spine.example.com", &[b"h2"]),
            ),
        );
        assert_eq!(gnmi_events.len(), 1);
        assert_eq!(gnmi_events[0].protocol, "gnmi.candidate");
        assert!(!format!("{:?}", gnmi_events[0]).contains("secret-spine"));
        let gnmi_encoded = gnmi_events[0].encode_to_vec();
        assert!(
            !gnmi_encoded
                .windows(b"secret-spine".len())
                .any(|w| w == b"secret-spine")
        );
    }

    #[test]
    fn classifies_gnmi_candidate_on_gnmi_ports_with_alpn_h2_only() {
        let pipeline = DpiPipeline::phase2();
        let multi_alpn_hello =
            tls_client_hello_with_sni_and_alpn(b"router-01.example.com", &[b"http/1.1", b"h2"]);
        let h2_only_hello = tls_client_hello_with_sni_and_alpn(b"router-01.example.com", &[b"h2"]);

        for port in [6030u16, 9339, 57400, 50051] {
            for hello in [&h2_only_hello, &multi_alpn_hello] {
                let events = pipeline.analyze_packet(
                    "eth0",
                    999,
                    LinkType::RawIp,
                    &tcp_packet(49152, port, hello),
                );
                assert_eq!(events.len(), 1, "port 49152->{port}");
                let event = &events[0];
                assert_eq!(event.protocol, "gnmi.candidate");
                assert_eq!(event.dissector_id, "gnmi_tls_alpn_h2");
                assert!((event.confidence - 0.97).abs() < 1e-6);
                assert_eq!(event.source_port, 49152);
                assert_eq!(event.destination_port, u32::from(port));
                assert_eq!(event.transport_protocol, "tcp");
                assert_eq!(event.observed_at_unix_nano, 999);
            }

            for dst_port in [443u16, 49152] {
                let reverse_events = pipeline.analyze_packet(
                    "eth0",
                    999,
                    LinkType::RawIp,
                    &tcp_packet(port, dst_port, &h2_only_hello),
                );
                assert_eq!(reverse_events.len(), 1, "port {port}->{dst_port}");
                assert_eq!(reverse_events[0].protocol, "tls");
                assert_eq!(reverse_events[0].dissector_id, "tls_sni");
            }
        }

        // Negative control 1: port 443 with ALPN h2 stays tls, never gnmi.candidate.
        let https_events = pipeline.analyze_packet(
            "eth0",
            999,
            LinkType::RawIp,
            &tcp_packet(49152, 443, &h2_only_hello),
        );
        assert_eq!(https_events.len(), 1);
        assert_eq!(https_events[0].protocol, "tls");
        assert_eq!(https_events[0].dissector_id, "tls_sni");

        // Negative control 2: gNMI port with non-h2 ALPN stays tls, never gnmi.candidate.
        let non_h2_hello =
            tls_client_hello_with_sni_and_alpn(b"router-01.example.com", &[b"http/1.1"]);
        let non_h2_events = pipeline.analyze_packet(
            "eth0",
            999,
            LinkType::RawIp,
            &tcp_packet(49152, 6030, &non_h2_hello),
        );
        assert_eq!(non_h2_events.len(), 1);
        assert_eq!(non_h2_events[0].protocol, "tls");
        assert_eq!(non_h2_events[0].dissector_id, "tls_sni");

        // Negative control 3: cleartext HTTP/2 preface on gNMI ports stays http2, never gnmi.candidate.
        for port in [6030u16, 50051] {
            let h2c_events = pipeline.analyze_packet(
                "eth0",
                999,
                LinkType::RawIp,
                &tcp_packet(49152, port, b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"),
            );
            assert_eq!(h2c_events.len(), 1);
            assert_eq!(h2c_events[0].protocol, "http2");
            assert_eq!(h2c_events[0].dissector_id, "http2_cleartext_preface");
        }

        // Negative control 4: UDP on a gNMI port with ClientHello bytes never emits gnmi.candidate.
        let udp_events = pipeline.analyze_packet(
            "eth0",
            999,
            LinkType::RawIp,
            &udp_packet(49152, 6030, &h2_only_hello),
        );
        assert!(udp_events.iter().all(|e| e.protocol != "gnmi.candidate"));
    }

    #[test]
    fn observe_classification_packet_routes_phase1_protocols_and_rejects_port_only() {
        use crate::classifier::{AnchorKey, CaptureFlags, EvidenceFamily};
        let source = AnchorKey::Ip("192.0.2.10".parse().unwrap());
        let destination = AnchorKey::Ip("198.51.100.20".parse().unwrap());
        let opted_in = CaptureFlags {
            http_uri: true,
            ..Default::default()
        };
        let cases = [
            (udp_packet(68, 67, &dhcp_discover()), source, EvidenceFamily::Dhcp, "dhcp"),
            (
                udp_packet(546, 547, &dhcpv6_solicit()),
                source,
                EvidenceFamily::Dhcp,
                "dhcpv6",
            ),
            (
                udp_packet(
                    1900,
                    1900,
                    b"NOTIFY * HTTP/1.1\r\nNT: urn:schemas-upnp-org:device:Printer:1\r\n\r\n",
                ),
                source,
                EvidenceFamily::Ssdp,
                "ssdp",
            ),
            (
                udp_packet(
                    3702,
                    49152,
                    b"<s:Envelope><d:ProbeMatches><d:ProbeMatch><d:Types>dn:NetworkVideoTransmitter</d:Types></d:ProbeMatch></d:ProbeMatches></s:Envelope>",
                ),
                source,
                EvidenceFamily::RtspOnvif,
                "onvif",
            ),
            (
                tcp_packet(49152, 631, b"POST /ipp/print HTTP/1.1\r\n\r\n"),
                destination,
                EvidenceFamily::IppJetdirect,
                "ipp",
            ),
            (
                tcp_packet(9100, 49152, b"@PJL INFO ID\r\n\"ExampleLaser\"\r\n"),
                source,
                EvidenceFamily::IppJetdirect,
                "jetdirect",
            ),
            (
                tcp_packet(554, 49152, b"RTSP/1.0 200 OK\r\nServer: ExampleCam\r\n\r\n"),
                source,
                EvidenceFamily::RtspOnvif,
                "rtsp",
            ),
            (
                tcp_packet(49152, 554, b"OPTIONS rtsp://cam RTSP/1.0\r\nCSeq: 1\r\n\r\n"),
                destination,
                EvidenceFamily::RtspOnvif,
                "rtsp",
            ),
            (
                udp_packet(5060, 5060, b"SIP/2.0 200 OK\r\nServer: Asterisk\r\n\r\n"),
                source,
                EvidenceFamily::SipSdp,
                "sip",
            ),
        ];

        for (pkt, expected_anchor, expected_family, expected_proto) in cases {
            let (anchor, family, signals) =
                DpiPipeline::observe_classification_packet(&pkt, opted_in)
                    .expect("phase1 packet classified");
            assert_eq!(anchor, expected_anchor, "{expected_proto}");
            assert_eq!(family, expected_family);
            assert_eq!(signals.protocol.as_deref(), Some(expected_proto));
        }

        // Port-only opaque bytes must never emit classification signals.
        for opaque in [
            tcp_packet(631, 49152, b"opaque"),
            tcp_packet(9100, 49152, b"opaque"),
            tcp_packet(554, 49152, b"opaque"),
            udp_packet(1900, 1900, b"opaque"),
            udp_packet(5060, 5060, b"opaque"),
        ] {
            assert!(DpiPipeline::observe_classification_packet(&opaque, opted_in).is_none());
        }
    }

    #[test]
    fn classification_skips_queries_and_server_replies_describing_other_hosts() {
        use crate::classifier::CaptureFlags;
        let flags = CaptureFlags::default();

        let m_search = udp_packet(
            49152,
            1900,
            b"M-SEARCH * HTTP/1.1\r\nST: urn:schemas-upnp-org:device:Printer:1\r\n\r\n",
        );
        assert!(DpiPipeline::observe_classification_packet(&m_search, flags).is_none());

        let nbns_query = udp_packet(137, 137, &nbns_packet(0x0000, 0x1c));
        assert!(DpiPipeline::observe_classification_packet(&nbns_query, flags).is_none());
        let nbns_response = udp_packet(137, 137, &nbns_packet(0x8400, 0x1c));
        let (anchor, _, signals) =
            DpiPipeline::observe_classification_packet(&nbns_response, flags)
                .expect("NBNS response attributed to responder");
        assert_eq!(anchor.ip_string().as_deref(), Some("192.0.2.10"));
        assert_eq!(signals.nbns_roles, vec!["domain_controller"]);

        let mut wins_answer = nbns_packet(0x8400, 0x1c);
        let owner = wins_answer.len() - 4;
        wins_answer[owner..].copy_from_slice(&[198, 51, 100, 7]);
        assert!(
            DpiPipeline::observe_classification_packet(&udp_packet(137, 137, &wins_answer), flags)
                .is_none()
        );

        let mut llmnr_query = vec![0xaa, 0xbb, 0x00, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0];
        llmnr_query.push(6);
        llmnr_query.extend_from_slice(b"host01");
        llmnr_query.push(0);
        llmnr_query.extend_from_slice(&[0x00, 0x01, 0x00, 0x01]);
        assert!(
            DpiPipeline::observe_classification_packet(
                &udp_packet(49152, 5355, &llmnr_query),
                flags
            )
            .is_none()
        );
        let mut llmnr_response = llmnr_query.clone();
        llmnr_response[2] = 0x80;
        let (anchor, _, signals) = DpiPipeline::observe_classification_packet(
            &udp_packet(5355, 49152, &llmnr_response),
            flags,
        )
        .expect("LLMNR response attributed to responder");
        assert_eq!(anchor.ip_string().as_deref(), Some("192.0.2.10"));
        assert!(signals.llmnr_responder);

        let mut offer = dhcp_discover();
        offer[242] = 2;
        assert!(
            DpiPipeline::observe_classification_packet(&udp_packet(67, 68, &offer), flags)
                .is_none()
        );
        assert!(
            DpiPipeline::observe_classification_packet(&udp_packet(68, 67, &offer), flags)
                .is_none()
        );
    }

    #[test]
    fn http_ipp_uri_needs_opt_in_and_dhcp_discover_anchors_on_chaddr() {
        use crate::classifier::{AnchorKey, CaptureFlags};
        let flags = CaptureFlags::default();
        let uri_only = tcp_packet(49152, 631, b"POST /ipp/print HTTP/1.1\r\n\r\n");
        assert!(DpiPipeline::observe_classification_packet(&uri_only, flags).is_none());

        let mut discover = dhcp_discover();
        discover[28..34].copy_from_slice(&[0x00, 0x00, 0x5e, 0x00, 0x53, 0x11]);
        let mut packet = udp_packet(68, 67, &discover);
        packet[12..16].copy_from_slice(&[0, 0, 0, 0]);
        let (anchor, _, signals) = DpiPipeline::observe_classification_packet(&packet, flags)
            .expect("DHCP discover from 0.0.0.0 anchors on chaddr");
        assert_eq!(anchor, AnchorKey::Mac([0x00, 0x00, 0x5e, 0x00, 0x53, 0x11]));
        assert_eq!(
            signals.dhcp_vendor_class.as_deref(),
            Some("secret-vendor-class")
        );
        assert!(!format!("{signals:?}").contains("secret-vendor-class"));

        discover[28..34].copy_from_slice(&[0x02, 0x00, 0x5e, 0x00, 0x53, 0x11]);
        let mut randomized = udp_packet(68, 67, &discover);
        randomized[12..16].copy_from_slice(&[0, 0, 0, 0]);
        assert!(DpiPipeline::observe_classification_packet(&randomized, flags).is_none());
    }

    fn nbns_packet(flags: u16, suffix: u8) -> Vec<u8> {
        let mut packet = vec![0x12, 0x34];
        packet.extend_from_slice(&flags.to_be_bytes());
        let is_response = flags & 0x8000 != 0;
        packet.extend_from_slice(&u16::from(!is_response).to_be_bytes());
        packet.extend_from_slice(&u16::from(is_response).to_be_bytes());
        packet.extend_from_slice(&[0, 0, 0, 0]);
        let name = *b"EXAMPLE        ";
        packet.push(32);
        for byte in name.iter().copied().chain(std::iter::once(suffix)) {
            packet.push(b'A' + (byte >> 4));
            packet.push(b'A' + (byte & 0x0f));
        }
        packet.push(0);
        packet.extend_from_slice(&[0x00, 0x20, 0x00, 0x01]);
        if is_response {
            packet.extend_from_slice(&[0, 0, 0, 0]);
            packet.extend_from_slice(&6u16.to_be_bytes());
            packet.extend_from_slice(&[0x80, 0x00, 192, 0, 2, 10]);
        }
        packet
    }

    #[test]
    fn rejects_port_only_dpi_false_positives() {
        let pipeline = DpiPipeline::phase2();
        let cases = [
            tcp_packet(49152, 80, b"opaque binary protocol"),
            tcp_packet(49152, 21, b"opaque binary protocol"),
            udp_packet(49152, 443, &[0x80, 0, 0, 0, 1, 1]),
            tcp_packet(49152, 1883, b"\x10\x10random MQTT literal"),
        ];

        for packet in cases {
            assert!(
                pipeline
                    .analyze_packet("eth0", 123, LinkType::RawIp, &packet)
                    .is_empty()
            );
        }
    }

    #[test]
    fn classifies_dns_over_tcp_length_prefixed_messages() {
        let pipeline = DpiPipeline::phase2();
        let dns = dns_query_header();
        let mut payload = Vec::new();
        payload.extend_from_slice(&(dns.len() as u16).to_be_bytes());
        payload.extend_from_slice(&dns);

        let events = pipeline.analyze_packet(
            "eth0",
            123,
            LinkType::RawIp,
            &tcp_packet(49152, 53, &payload),
        );

        assert_eq!(events.len(), 1);
        assert_eq!(events[0].protocol, "dns");
        assert_eq!(events[0].dissector_id, "dns_header");
    }

    #[test]
    fn non_port_53_binary_udp_does_not_false_positive_as_dns() {
        let pipeline = DpiPipeline::phase2();
        // Synthetic BACnet/IP I-Am frame on UDP/47808 whose header bytes satisfy
        // the bare 12-byte DNS count/opcode check.
        let bacnet_i_am = [
            0x81, 0x0a, 0x00, 0x15, 0x01, 0x00, 0x10, 0x00, 0xc4, 0x02, 0x00, 0x00, 0x64, 0x22,
            0x05, 0xc4, 0x91, 0x03, 0x22, 0x03, 0xe7,
        ];
        let events = pipeline.analyze_packet(
            "eth0",
            123,
            LinkType::RawIp,
            &udp_packet(47808, 47808, &bacnet_i_am),
        );
        assert!(
            events.iter().all(|event| event.protocol != "dns"),
            "unexpected DNS classification on UDP/47808: {events:?}"
        );
    }

    #[test]
    fn classification_decodes_ethernet_and_raw_ip_framing_alike() {
        use crate::classifier::CaptureFlags;
        let notify: &[u8] =
            b"NOTIFY * HTTP/1.1\r\nNT: urn:schemas-upnp-org:device:Printer:1\r\n\r\n";
        let build = |builder: etherparse::PacketBuilderStep<etherparse::UdpHeader>| {
            let mut out = Vec::new();
            builder.write(&mut out, notify).expect("packet builds");
            out
        };
        let v4_source = [192, 0, 2, 10];
        let v4_destination = [239, 255, 255, 250];
        let ethernet = build(
            etherparse::PacketBuilder::ethernet2(
                [0x02, 0x00, 0x5e, 0x00, 0x53, 0x02],
                [0x40, 0x00, 0x5e, 0x00, 0x53, 0x01],
            )
            .ipv4(v4_source, v4_destination, 4)
            .udp(1900, 1900),
        );
        let ethernet_six = build(
            etherparse::PacketBuilder::ethernet2(
                [0x02, 0x00, 0x5e, 0x00, 0x53, 0x02],
                [0x60, 0x00, 0x5e, 0x00, 0x53, 0x01],
            )
            .ipv4(v4_source, v4_destination, 4)
            .udp(1900, 1900),
        );
        let raw_v4 =
            build(etherparse::PacketBuilder::ipv4(v4_source, v4_destination, 4).udp(1900, 1900));
        let v6_source: std::net::Ipv6Addr = "2001:db8::10".parse().unwrap();
        let v6_destination: std::net::Ipv6Addr = "ff02::c".parse().unwrap();
        let raw_v6 = build(
            etherparse::PacketBuilder::ipv6(v6_source.octets(), v6_destination.octets(), 4)
                .udp(1900, 1900),
        );

        for (packet, expected_ip) in [
            (ethernet, "192.0.2.10"),
            (ethernet_six, "192.0.2.10"),
            (raw_v4, "192.0.2.10"),
            (raw_v6, "2001:db8::10"),
        ] {
            let (anchor, family, signals) =
                DpiPipeline::observe_classification_packet(&packet, CaptureFlags::default())
                    .expect("SSDP NOTIFY is attributed in every framing");
            assert_eq!(anchor.ip_string().as_deref(), Some(expected_ip));
            assert_eq!(family, crate::classifier::EvidenceFamily::Ssdp);
            assert_eq!(signals.protocol.as_deref(), Some("ssdp"));
        }
    }

    #[test]
    fn parses_ethernet_frame_whose_destination_mac_starts_with_ip_version_nibble() {
        let pipeline = DpiPipeline::phase2();
        let frame = ethernet_frame(
            [0x42, 0x00, 0x00, 0x00, 0x00, 0x01],
            0x0800,
            &tcp_packet(49152, 80, b"GET / HTTP/1.1\r\nHost: example\r\n\r\n"),
        );

        let events = pipeline.analyze_packet("eth0", 123, LinkType::Ethernet, &frame);

        assert_eq!(events.len(), 1);
        assert_eq!(events[0].protocol, "http1");
        assert_eq!(events[0].source_ip, "192.0.2.10");
        assert_eq!(events[0].destination_ip, "198.51.100.20");
    }

    #[test]
    fn classifies_captured_prefix_of_snaplen_truncated_frames() {
        const ORIGINAL_FRAME_LEN: usize = 4096;
        const SNAPLEN: usize = 2048;
        let pipeline = DpiPipeline::phase2();

        let mut http = b"GET / HTTP/1.1\r\nHost: example\r\n\r\n".to_vec();
        http.resize(ORIGINAL_FRAME_LEN - 14 - 20 - 20, b'a');
        let ipv4_tcp = ethernet_frame(
            [0x00, 0x00, 0x5e, 0x00, 0x53, 0x01],
            0x0800,
            &tcp_packet(49152, 80, &http),
        );
        let mut quic = vec![0x80, 0, 0, 0, 0, 1];
        quic.resize(ORIGINAL_FRAME_LEN - 14 - 40 - 8, 0);
        let ipv6_udp = ethernet_frame(
            [0x00, 0x00, 0x5e, 0x00, 0x53, 0x01],
            0x86dd,
            &ipv6_udp_packet(443, 49152, &quic),
        );

        for (expected, frame) in [("http1", ipv4_tcp), ("quic", ipv6_udp)] {
            assert_eq!(frame.len(), ORIGINAL_FRAME_LEN);
            let events =
                pipeline.analyze_packet("eth0", 123, LinkType::Ethernet, &frame[..SNAPLEN]);
            assert_eq!(
                events.len(),
                1,
                "expected one event for truncated {expected}"
            );
            assert_eq!(events[0].protocol, expected);
        }
    }

    #[test]
    fn classifies_segmentation_offload_frame_with_zero_ipv4_total_length() {
        let pipeline = DpiPipeline::phase2();
        let mut packet = tcp_packet(49152, 80, b"GET / HTTP/1.1\r\nHost: example\r\n\r\n");
        packet[2] = 0;
        packet[3] = 0;
        let frame = ethernet_frame([0x00, 0x00, 0x5e, 0x00, 0x53, 0x01], 0x0800, &packet);

        let events = pipeline.analyze_packet("eth0", 123, LinkType::Ethernet, &frame);

        assert_eq!(events.len(), 1);
        assert_eq!(events[0].protocol, "http1");
    }

    fn ethernet_frame(destination_mac: [u8; 6], ether_type: u16, packet: &[u8]) -> Vec<u8> {
        let mut frame = Vec::with_capacity(14 + packet.len());
        frame.extend_from_slice(&destination_mac);
        frame.extend_from_slice(&[0x00, 0x00, 0x5e, 0x00, 0x53, 0x02]);
        frame.extend_from_slice(&ether_type.to_be_bytes());
        frame.extend_from_slice(packet);
        frame
    }

    fn ipv6_udp_packet(source_port: u16, destination_port: u16, payload: &[u8]) -> Vec<u8> {
        let udp_len = (8 + payload.len()) as u16;
        let mut packet = Vec::with_capacity(40 + usize::from(udp_len));
        packet.extend_from_slice(&[0x60, 0, 0, 0]);
        packet.extend_from_slice(&udp_len.to_be_bytes());
        packet.extend_from_slice(&[17, 64]);
        packet.extend_from_slice(&[
            0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x0a,
        ]);
        packet.extend_from_slice(&[
            0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x14,
        ]);
        packet.extend_from_slice(&source_port.to_be_bytes());
        packet.extend_from_slice(&destination_port.to_be_bytes());
        packet.extend_from_slice(&udp_len.to_be_bytes());
        packet.extend_from_slice(&0u16.to_be_bytes());
        packet.extend_from_slice(payload);
        packet
    }

    fn tcp_packet(source_port: u16, destination_port: u16, payload: &[u8]) -> Vec<u8> {
        ipv4_packet(6, source_port, destination_port, payload)
    }

    fn udp_packet(source_port: u16, destination_port: u16, payload: &[u8]) -> Vec<u8> {
        ipv4_packet(17, source_port, destination_port, payload)
    }

    fn dpi_cases() -> Vec<DpiCase> {
        vec![
            DpiCase {
                protocol: "http1",
                dissector_id: "http1_start_line",
                packet: tcp_packet(49152, 80, b"GET /secret HTTP/1.1\r\nHost: example\r\n\r\n"),
            },
            DpiCase {
                protocol: "http2",
                dissector_id: "http2_cleartext_preface",
                packet: tcp_packet(49152, 8080, b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"),
            },
            DpiCase {
                protocol: "tls",
                dissector_id: "tls_sni",
                packet: tcp_packet(49152, 443, &tls_client_hello_with_sni()),
            },
            DpiCase {
                protocol: "gnmi.candidate",
                dissector_id: "gnmi_tls_alpn_h2",
                packet: tcp_packet(
                    49152,
                    6030,
                    &tls_client_hello_with_sni_and_alpn(b"internal.test", &[b"h2"]),
                ),
            },
            DpiCase {
                protocol: "dns",
                dissector_id: "dns_header",
                packet: udp_packet(49152, 53, &dns_query_header()),
            },
            DpiCase {
                protocol: "dhcp",
                dissector_id: "dhcp_options",
                packet: udp_packet(68, 67, &dhcp_discover()),
            },
            DpiCase {
                protocol: "dhcpv6",
                dissector_id: "dhcpv6_options",
                packet: udp_packet(546, 547, &dhcpv6_solicit()),
            },
            DpiCase {
                protocol: "ssh",
                dissector_id: "ssh_banner",
                packet: tcp_packet(22, 49152, b"SSH-2.0-OpenSSH_9.9\r\n"),
            },
            DpiCase {
                protocol: "ftp",
                dissector_id: "ftp_control",
                packet: tcp_packet(21, 49152, b"220 ready\r\n"),
            },
            DpiCase {
                protocol: "quic",
                dissector_id: "quic_version_negotiation",
                packet: udp_packet(443, 49152, &[0x80, 0, 0, 0, 0, 1]),
            },
            DpiCase {
                protocol: "mqtt",
                dissector_id: "mqtt_fixed_header",
                packet: tcp_packet(49152, 1883, &mqtt_connect_header()),
            },
            DpiCase {
                protocol: "bittorrent",
                dissector_id: "bittorrent_handshake",
                packet: tcp_packet(
                    49152,
                    6881,
                    b"\x13BitTorrent protocol\x00\x00\x00\x00\x00\x00\x00\x00",
                ),
            },
        ]
    }

    fn ipv4_packet(
        protocol: u8,
        source_port: u16,
        destination_port: u16,
        payload: &[u8],
    ) -> Vec<u8> {
        let transport_len = match protocol {
            6 => 20,
            17 => 8,
            _ => 0,
        };
        let total_len = 20 + transport_len + payload.len();
        let mut packet = Vec::with_capacity(total_len);
        packet.extend_from_slice(&[
            0x45,
            0x00,
            ((total_len >> 8) & 0xff) as u8,
            (total_len & 0xff) as u8,
            0x12,
            0x34,
            0x40,
            0x00,
            0x40,
            protocol,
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
        packet.extend_from_slice(&source_port.to_be_bytes());
        packet.extend_from_slice(&destination_port.to_be_bytes());

        match protocol {
            6 => {
                packet.extend_from_slice(&[0x01, 0x02, 0x03, 0x04]);
                packet.extend_from_slice(&[0x00, 0x00, 0x00, 0x01]);
                packet.extend_from_slice(&[0x50, 0x18]);
                packet.extend_from_slice(&0xfa_f0u16.to_be_bytes());
                packet.extend_from_slice(&0u16.to_be_bytes());
                packet.extend_from_slice(&0u16.to_be_bytes());
            }
            17 => {
                let udp_len = (8 + payload.len()) as u16;
                packet.extend_from_slice(&udp_len.to_be_bytes());
                packet.extend_from_slice(&0u16.to_be_bytes());
            }
            _ => {}
        }
        packet.extend_from_slice(payload);
        packet
    }

    fn tls_client_hello_with_sni() -> Vec<u8> {
        tls_client_hello_with_sni_and_alpn(b"internal.test", &[])
    }

    fn tls_client_hello_with_sni_and_alpn(sni_host: &[u8], alpn_protocols: &[&[u8]]) -> Vec<u8> {
        let mut body = Vec::new();
        body.extend_from_slice(&[0x03, 0x03]);
        body.extend_from_slice(&[0u8; 32]);
        body.push(0);
        body.extend_from_slice(&2u16.to_be_bytes());
        body.extend_from_slice(&0x1301u16.to_be_bytes());
        body.push(1);
        body.push(0);

        let mut extensions = Vec::new();
        if !sni_host.is_empty() {
            let mut sni = Vec::new();
            sni.extend_from_slice(&((sni_host.len() + 3) as u16).to_be_bytes());
            sni.push(0);
            sni.extend_from_slice(&(sni_host.len() as u16).to_be_bytes());
            sni.extend_from_slice(sni_host);
            extensions.extend_from_slice(&0u16.to_be_bytes());
            extensions.extend_from_slice(&(sni.len() as u16).to_be_bytes());
            extensions.extend_from_slice(&sni);
        }
        if !alpn_protocols.is_empty() {
            let mut list = Vec::new();
            for proto in alpn_protocols {
                list.push(proto.len() as u8);
                list.extend_from_slice(proto);
            }
            let mut alpn = Vec::with_capacity(2 + list.len());
            alpn.extend_from_slice(&(list.len() as u16).to_be_bytes());
            alpn.extend_from_slice(&list);
            extensions.extend_from_slice(&0x0010u16.to_be_bytes());
            extensions.extend_from_slice(&(alpn.len() as u16).to_be_bytes());
            extensions.extend_from_slice(&alpn);
        }
        body.extend_from_slice(&(extensions.len() as u16).to_be_bytes());
        body.extend_from_slice(&extensions);

        let body_len = body.len() as u32;
        let mut handshake = vec![
            0x01,
            ((body_len >> 16) & 0xff) as u8,
            ((body_len >> 8) & 0xff) as u8,
            (body_len & 0xff) as u8,
        ];
        handshake.extend_from_slice(&body);

        let mut record = vec![0x16, 0x03, 0x03];
        record.extend_from_slice(&(handshake.len() as u16).to_be_bytes());
        record.extend_from_slice(&handshake);
        record
    }

    fn dns_query_header() -> Vec<u8> {
        vec![0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
    }

    fn mqtt_connect_header() -> Vec<u8> {
        let mut packet = vec![0x10, 0x0c, 0x00, 0x04];
        packet.extend_from_slice(b"MQTT");
        packet.extend_from_slice(&[0x04, 0x02, 0x00, 0x3c]);
        packet
    }

    fn dhcp_discover() -> Vec<u8> {
        let mut packet = vec![0u8; 240];
        packet[0] = 1;
        packet[1] = 1;
        packet[2] = 6;
        packet[236..240].copy_from_slice(&[99, 130, 83, 99]);
        packet.extend_from_slice(&[53, 1, 1]);
        packet.extend_from_slice(&[55, 4, 1, 3, 6, 15]);
        packet.extend_from_slice(&[60, 19]);
        packet.extend_from_slice(b"secret-vendor-class");
        packet.push(255);
        packet
    }

    fn dhcpv6_solicit() -> Vec<u8> {
        let mut packet = vec![1, 0xaa, 0xbb, 0xcc];
        packet.extend_from_slice(&6u16.to_be_bytes());
        packet.extend_from_slice(&4u16.to_be_bytes());
        packet.extend_from_slice(&23u16.to_be_bytes());
        packet.extend_from_slice(&24u16.to_be_bytes());
        packet.extend_from_slice(&16u16.to_be_bytes());
        packet.extend_from_slice(&13u16.to_be_bytes());
        packet.extend_from_slice(b"secret-vendor");
        packet
    }

    fn fixture_pcap(packets: &[Vec<u8>]) -> Vec<u8> {
        let mut pcap = Vec::new();
        pcap.extend_from_slice(&0xa1b2c3d4u32.to_le_bytes());
        pcap.extend_from_slice(&2u16.to_le_bytes());
        pcap.extend_from_slice(&4u16.to_le_bytes());
        pcap.extend_from_slice(&0i32.to_le_bytes());
        pcap.extend_from_slice(&0u32.to_le_bytes());
        pcap.extend_from_slice(&65_535u32.to_le_bytes());
        pcap.extend_from_slice(&101u32.to_le_bytes());

        for packet in packets {
            pcap.extend_from_slice(&1u32.to_le_bytes());
            pcap.extend_from_slice(&0u32.to_le_bytes());
            pcap.extend_from_slice(&(packet.len() as u32).to_le_bytes());
            pcap.extend_from_slice(&(packet.len() as u32).to_le_bytes());
            pcap.extend_from_slice(packet);
        }

        pcap
    }

    /// Reads back what `fixture_pcap` writes.
    ///
    /// Symmetric with the writer above rather than a libpcap call: the pcap
    /// file format here is a 24-byte global header followed by a 16-byte header
    /// per packet, so parsing it costs less than carrying a C dependency that
    /// exists only for these fixtures.
    fn read_fixture_pcap(bytes: &[u8]) -> Vec<Vec<u8>> {
        assert!(bytes.len() >= 24, "pcap fixture is shorter than its header");
        assert_eq!(
            u32::from_le_bytes(bytes[0..4].try_into().unwrap()),
            0xa1b2_c3d4,
            "fixture is not a little-endian pcap"
        );

        let mut packets = Vec::new();
        let mut offset = 24;
        while offset + 16 <= bytes.len() {
            let incl_len =
                u32::from_le_bytes(bytes[offset + 8..offset + 12].try_into().unwrap()) as usize;
            let start = offset + 16;
            let end = start + incl_len;
            assert!(end <= bytes.len(), "pcap record runs past the buffer");
            packets.push(bytes[start..end].to_vec());
            offset = end;
        }
        packets
    }

    #[test]
    fn ot_dissectors_are_off_by_default_and_gate_per_protocol() {
        use crate::{
            classifier::{CaptureFlags, ClassifierEngine, EvidenceFamily, RulePack},
            runtime_config::OtProtocolFlags,
        };
        use std::sync::Arc;
        use std::time::Duration;

        // Synthetic Modbus TCP FC 03 request (client -> tcp/502)
        let modbus_req = tcp_packet(
            51234,
            502,
            &[
                0x00, 0x01, 0x00, 0x00, 0x00, 0x06, 0x01, 0x03, 0x00, 0x00, 0x00, 0x01,
            ],
        );

        // Default flags must ignore all OT packets.
        assert!(
            DpiPipeline::observe_ot_classification_packet(
                &modbus_req,
                OtProtocolFlags::default(),
                CaptureFlags::default(),
            )
            .is_none()
        );

        // Enabling a different OT protocol must still ignore Modbus.
        let only_dnp3 = OtProtocolFlags {
            dnp3: true,
            ..Default::default()
        };
        assert!(
            DpiPipeline::observe_ot_classification_packet(
                &modbus_req,
                only_dnp3,
                CaptureFlags::default(),
            )
            .is_none()
        );

        // Enabling Modbus classifies the client request as SCADA Level 2.
        let only_modbus = OtProtocolFlags {
            modbus_tcp: true,
            ..Default::default()
        };
        let (anchor, family, signals) = DpiPipeline::observe_ot_classification_packet(
            &modbus_req,
            only_modbus,
            CaptureFlags::default(),
        )
        .expect("opted-in Modbus parses");
        assert_eq!(family, EvidenceFamily::OtIdentity);

        let pack = Arc::new(RulePack::bundled().expect("bundled pack valid"));
        let mut engine =
            ClassifierEngine::new(pack, 16, Duration::from_secs(60), CaptureFlags::default());
        let obs = engine
            .observe(1, anchor, family, signals, 1_000)
            .expect("Modbus client classifies");
        assert_eq!(obs.asset_class, "scada_server");
        assert_eq!(obs.purdue_level, Some(2));

        // Port-only noise on tcp/502 must be rejected even when enabled.
        let noise = tcp_packet(51234, 502, b"not modbus bytes");
        assert!(
            DpiPipeline::observe_ot_classification_packet(
                &noise,
                only_modbus,
                CaptureFlags::default(),
            )
            .is_none()
        );

        // PROFINET DCP L2 frame must be rejected without both flag and allowlisted interface.
        let mut dcp_eth = vec![
            0x01, 0x0e, 0xcf, 0x00, 0x00, 0x00, 0x00, 0x00, 0x5e, 0x00, 0x53, 0x44, 0x88, 0x92,
            0xfe, 0xff, 0x05, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x08, 0x02, 0x04,
            0x00, 0x04, 0x00, 0x00, 0x01, 0x00,
        ];
        let allowed = vec!["eth1".to_owned()];
        assert!(
            DpiPipeline::observe_profinet_dcp_frame(
                &dcp_eth,
                "eth1",
                &allowed,
                OtProtocolFlags::default(),
                CaptureFlags::default(),
            )
            .is_none()
        );
        let only_pn = OtProtocolFlags {
            profinet_dcp: true,
            ..Default::default()
        };
        assert!(
            DpiPipeline::observe_profinet_dcp_frame(
                &dcp_eth,
                "eth0",
                &allowed,
                only_pn,
                CaptureFlags::default(),
            )
            .is_none()
        );
        let (pn_anchor, pn_family, pn_signals) = DpiPipeline::observe_profinet_dcp_frame(
            &dcp_eth,
            "eth1",
            &allowed,
            only_pn,
            CaptureFlags::default(),
        )
        .expect("allowlisted PROFINET parses");
        let pn_obs = engine
            .observe(1, pn_anchor, pn_family, pn_signals, 2_000)
            .expect("PROFINET IO device classifies");
        assert_eq!(pn_obs.asset_class, "io_adapter");
        assert_eq!(pn_obs.purdue_level, Some(0));

        // Corrupt EtherType rejected.
        dcp_eth[13] = 0x00;
        assert!(
            DpiPipeline::observe_profinet_dcp_frame(
                &dcp_eth,
                "eth1",
                &allowed,
                only_pn,
                CaptureFlags::default(),
            )
            .is_none()
        );
    }
}

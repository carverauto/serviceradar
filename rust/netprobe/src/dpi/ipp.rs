//! Bounded passive IPP (`tcp/631`) and JetDirect/PJL (`tcp/9100`) dissector.
//!
//! Requires valid IPP binary/HTTP framing or PJL command/UEL signatures; rejects
//! arbitrary opaque bytes sent on printer ports.

use crate::dpi::text_headers::{MAX_TOKEN_LEN, bounded_slice, sanitize_token, split_header_block};

const PJL_UEL: &[u8] = b"\x1b%-12345X";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PrintProtocol {
    Ipp,
    JetDirectPjl,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct PrinterObservation {
    pub protocol: PrintProtocol,
    pub model_hint: Option<String>,
}

pub fn parse_ipp_or_jetdirect(payload: &[u8]) -> Option<PrinterObservation> {
    let slice = bounded_slice(payload);
    parse_pjl(slice)
        .or_else(|| parse_ipp_http(slice))
        .or_else(|| parse_ipp_binary(slice))
}

fn parse_ipp_http(slice: &[u8]) -> Option<PrinterObservation> {
    let (first_line, headers) = split_header_block(slice)?;
    let lower = first_line.to_ascii_lowercase();
    let is_ipp_request = lower.starts_with("post /ipp")
        || lower.starts_with("post /printers/")
        || lower.starts_with("get /ipp");
    if !is_ipp_request {
        return None;
    }
    let model_hint = crate::dpi::text_headers::header_token(headers, "server");
    Some(PrinterObservation {
        protocol: PrintProtocol::Ipp,
        model_hint,
    })
}

fn parse_ipp_binary(slice: &[u8]) -> Option<PrinterObservation> {
    if slice.len() < 9 {
        return None;
    }
    let major = slice[0];
    let minor = slice[1];
    if !matches!((major, minor), (1, 0) | (1, 1) | (2, 0) | (2, 1)) {
        return None;
    }
    let op_or_status = u16::from_be_bytes([slice[2], slice[3]]);
    let request_id = u32::from_be_bytes([slice[4], slice[5], slice[6], slice[7]]);
    let tag = slice[8];
    if request_id == 0 || !matches!(tag, 0x01..=0x05) {
        return None;
    }
    let valid_code = (0x0002..=0x003d).contains(&op_or_status)
        || (0x0000..=0x050a).contains(&op_or_status) && tag == 0x01;
    if !valid_code {
        return None;
    }
    Some(PrinterObservation {
        protocol: PrintProtocol::Ipp,
        model_hint: None,
    })
}

fn parse_pjl(slice: &[u8]) -> Option<PrinterObservation> {
    let trimmed = if slice.starts_with(PJL_UEL) {
        &slice[PJL_UEL.len()..]
    } else {
        slice
    };
    if !trimmed.starts_with(b"@PJL") {
        return None;
    }
    let text = std::str::from_utf8(trimmed).ok()?;
    let model_hint = extract_pjl_info_id(text);
    Some(PrinterObservation {
        protocol: PrintProtocol::JetDirectPjl,
        model_hint,
    })
}

fn extract_pjl_info_id(text: &str) -> Option<String> {
    let mut lines = text.lines().take(16);
    while let Some(line) = lines.next() {
        let upper = line.trim().to_ascii_uppercase();
        if upper.starts_with("@PJL INFO ID") {
            let next = lines.next()?;
            return sanitize_token(next.trim().trim_matches('"'), MAX_TOKEN_LEN);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::{PrintProtocol, parse_ipp_or_jetdirect};

    #[test]
    fn parses_ipp_binary_and_http_and_pjl_info_id() {
        let ipp_bin = [0x02, 0x00, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x01, 0x01];
        let obs = parse_ipp_or_jetdirect(&ipp_bin).expect("IPP binary parses");
        assert_eq!(obs.protocol, PrintProtocol::Ipp);

        let ipp_http = b"POST /ipp/print HTTP/1.1\r\nContent-Type: application/ipp\r\n\r\n";
        let obs = parse_ipp_or_jetdirect(ipp_http).expect("IPP HTTP parses");
        assert_eq!(obs.protocol, PrintProtocol::Ipp);

        let pjl = b"\x1b%-12345X@PJL INFO ID\r\n\"ExampleLaser 4000\"\r\n\x0c";
        let obs = parse_ipp_or_jetdirect(pjl).expect("PJL parses");
        assert_eq!(obs.protocol, PrintProtocol::JetDirectPjl);
        assert_eq!(obs.model_hint.as_deref(), Some("ExampleLaser 4000"));

        for prefix_len in 0..pjl.len() {
            let _ = parse_ipp_or_jetdirect(&pjl[..prefix_len]);
        }
    }

    #[test]
    fn rejects_opaque_bytes_on_printer_ports() {
        assert!(parse_ipp_or_jetdirect(b"opaque binary payload").is_none());
        assert!(parse_ipp_or_jetdirect(&[0x09, 0x09, 0x00, 0x02, 0, 0, 0, 1, 0x01]).is_none());
    }
}

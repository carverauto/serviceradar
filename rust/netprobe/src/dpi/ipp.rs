//! Bounded passive IPP (`tcp/631`) and JetDirect/PJL (`tcp/9100`) dissector.
//!
//! Requires valid IPP binary framing (raw, or as an `application/ipp` HTTP
//! body) or a PJL `@PJL INFO ID` response; the HTTP `POST /ipp/` request line
//! alone is accepted only under explicit opt-in.
//! Rejects arbitrary opaque bytes sent on printer ports.

use crate::classifier::ModelState;
use crate::dpi::text_headers::{
    MAX_TOKEN_LEN, bounded_slice, header_token, sanitize_token, split_header_block,
};

const PJL_UEL: &[u8] = b"\x1b%-12345X";

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PrintProtocol {
    Ipp,
    JetDirectPjl,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct PrinterObservation {
    pub protocol: PrintProtocol,
    pub model_hint: ModelState,
}

pub fn parse_ipp_or_jetdirect(
    payload: &[u8],
    capture_http_uri: bool,
) -> Option<PrinterObservation> {
    let slice = bounded_slice(payload);
    parse_pjl(slice)
        .or_else(|| parse_ipp_http_body(slice))
        .or_else(|| capture_http_uri.then(|| parse_ipp_http(slice)).flatten())
        .or_else(|| parse_ipp_binary(slice))
}

fn parse_ipp_http(slice: &[u8]) -> Option<PrinterObservation> {
    let (first_line, _) = split_header_block(slice)?;
    let (target, version) = first_line.strip_prefix("POST ")?.split_once(' ')?;
    if !target.starts_with("/ipp/") || !matches!(version, "HTTP/1.0" | "HTTP/1.1") {
        return None;
    }
    Some(PrinterObservation {
        protocol: PrintProtocol::Ipp,
        model_hint: ModelState::Unseen,
    })
}

fn parse_ipp_http_body(slice: &[u8]) -> Option<PrinterObservation> {
    let (first_line, headers) = split_header_block(slice)?;
    if !first_line.starts_with("HTTP/1.") && !first_line.starts_with("POST ") {
        return None;
    }
    let content_type = header_token(headers, "content-type")?;
    let media_type = content_type.split(';').next().unwrap_or("").trim();
    if !media_type.eq_ignore_ascii_case("application/ipp") {
        return None;
    }
    let body_start = slice.windows(4).position(|w| w == b"\r\n\r\n")? + 4;
    parse_ipp_binary(slice.get(body_start..)?)
}

fn parse_ipp_binary(slice: &[u8]) -> Option<PrinterObservation> {
    if slice.len() < 9 {
        return None;
    }
    let major = slice[0];
    let minor = slice[1];
    if !matches!((major, minor), (1, 0) | (1, 1) | (2, 0) | (2, 1) | (2, 2)) {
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
        model_hint: ModelState::Unseen,
    })
}

fn parse_pjl(slice: &[u8]) -> Option<PrinterObservation> {
    let trimmed = if slice.starts_with(PJL_UEL) {
        &slice[PJL_UEL.len()..]
    } else {
        slice
    };
    let text = std::str::from_utf8(trimmed).ok()?;
    let mut lines = text.lines();
    if !lines.next()?.trim().eq_ignore_ascii_case("@PJL INFO ID") {
        return None;
    }
    let model = lines.next()?.trim();
    let quoted = model.strip_prefix('"')?.strip_suffix('"')?;
    let model = sanitize_token(quoted, usize::MAX)?;
    let model_hint = if model.len() > MAX_TOKEN_LEN {
        ModelState::Conflict
    } else {
        ModelState::Unique(model)
    };
    Some(PrinterObservation {
        protocol: PrintProtocol::JetDirectPjl,
        model_hint,
    })
}

#[cfg(test)]
mod tests {
    use super::{ModelState, PrintProtocol, parse_ipp_or_jetdirect};

    #[test]
    fn parses_ipp_binary_and_pjl_info_id_response() {
        let ipp_bin = [0x02, 0x00, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x01, 0x01];
        let obs = parse_ipp_or_jetdirect(&ipp_bin, false).expect("IPP binary parses");
        assert_eq!(obs.protocol, PrintProtocol::Ipp);

        let ipp_2_2 = [0x02, 0x02, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x01, 0x01];
        let obs = parse_ipp_or_jetdirect(&ipp_2_2, false).expect("IPP/2.2 binary parses");
        assert_eq!(obs.protocol, PrintProtocol::Ipp);
        let mut framed_2_2 = b"HTTP/1.1 200 OK\r\nContent-Type: application/ipp\r\n\r\n".to_vec();
        framed_2_2.extend_from_slice(&ipp_2_2);
        assert!(parse_ipp_or_jetdirect(&framed_2_2, false).is_some());
        assert!(parse_ipp_or_jetdirect(&[0x02, 0x03, 0x00, 0x0b, 0, 0, 0, 1, 1], false).is_none());

        let pjl = b"\x1b%-12345X@PJL INFO ID\r\n\"ExampleLaser 4000\"\r\n\x0c";
        let obs = parse_ipp_or_jetdirect(pjl, false).expect("PJL parses");
        assert_eq!(obs.protocol, PrintProtocol::JetDirectPjl);
        assert_eq!(
            obs.model_hint,
            ModelState::Unique("ExampleLaser 4000".to_owned())
        );

        for prefix_len in 0..pjl.len() {
            let _ = parse_ipp_or_jetdirect(&pjl[..prefix_len], false);
        }
    }

    #[test]
    fn http_ipp_uri_requires_opt_in_and_exact_path_boundary() {
        let ipp_http = b"POST /ipp/print HTTP/1.1\r\nServer: ExampleServer\r\n\r\n";
        assert!(parse_ipp_or_jetdirect(ipp_http, false).is_none());
        let obs = parse_ipp_or_jetdirect(ipp_http, true).expect("opted-in IPP URI parses");
        assert_eq!(obs.protocol, PrintProtocol::Ipp);
        assert_eq!(obs.model_hint, ModelState::Unseen);

        for rejected in [
            &b"POST /ippother HTTP/1.1\r\n\r\n"[..],
            b"POST /printers/queue HTTP/1.1\r\n\r\n",
            b"GET /ipp/print HTTP/1.1\r\n\r\n",
        ] {
            assert!(parse_ipp_or_jetdirect(rejected, true).is_none());
        }
    }

    #[test]
    fn http_framed_ipp_body_parses_without_uri_opt_in() {
        let body = [0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01];
        let mut response =
            b"HTTP/1.1 200 OK\r\nContent-Type: application/ipp\r\nContent-Length: 9\r\n\r\n"
                .to_vec();
        response.extend_from_slice(&body);
        let obs = parse_ipp_or_jetdirect(&response, false).expect("IPP HTTP response parses");
        assert_eq!(obs.protocol, PrintProtocol::Ipp);

        let mut request =
            b"POST /ipp/print HTTP/1.1\r\nContent-Type: application/ipp\r\n\r\n".to_vec();
        request.extend_from_slice(&[0x02, 0x00, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x01, 0x01]);
        assert!(parse_ipp_or_jetdirect(&request, false).is_some());

        let headers_only = b"HTTP/1.1 200 OK\r\nContent-Type: application/ipp\r\n\r\n";
        assert!(parse_ipp_or_jetdirect(headers_only, false).is_none());
        let mut wrong_type = b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_vec();
        wrong_type.extend_from_slice(&body);
        assert!(parse_ipp_or_jetdirect(&wrong_type, false).is_none());
    }

    #[test]
    fn overlength_pjl_model_is_ambiguous_rather_than_truncated() {
        let long = format!("@PJL INFO ID\r\n\"{}-A\"\r\n", "ExampleLaser".repeat(11));
        let obs = parse_ipp_or_jetdirect(long.as_bytes(), false).expect("PJL parses");
        assert_eq!(obs.protocol, PrintProtocol::JetDirectPjl);
        assert_eq!(obs.model_hint, ModelState::Conflict);

        let at_limit = "L".repeat(128);
        let fits = format!("@PJL INFO ID\r\n\"{at_limit}\"\r\n");
        let obs = parse_ipp_or_jetdirect(fits.as_bytes(), false).expect("PJL parses");
        assert_eq!(obs.model_hint, ModelState::Unique(at_limit));
    }

    #[test]
    fn pjl_accepts_only_info_id_responses() {
        for rejected in [
            &b"\x1b%-12345X@PJL JOB NAME=\"Example\"\r\n@PJL ENTER LANGUAGE=PCL\r\n"[..],
            b"@PJL INFO ID\r\n",
            b"@PJL INFO ID\r\n@PJL INFO STATUS\r\n",
            b"@PJL SET COPIES=1\r\n@PJL INFO ID\r\n\"ExampleLaser\"\r\n",
        ] {
            assert!(parse_ipp_or_jetdirect(rejected, false).is_none());
        }
    }

    #[test]
    fn rejects_opaque_bytes_on_printer_ports() {
        assert!(parse_ipp_or_jetdirect(b"opaque binary payload", true).is_none());
        assert!(
            parse_ipp_or_jetdirect(&[0x09, 0x09, 0x00, 0x02, 0, 0, 0, 1, 0x01], true).is_none()
        );
    }
}

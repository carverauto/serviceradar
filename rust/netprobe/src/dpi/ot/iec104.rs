//! Clean-room passive IEC 60870-5-104 dissector (`tcp/2404`).
//!
//! Validates APCI start byte (`0x68`), APDU length (`4..=253`), I/S/U frame
//! control fields, and ASDU type ID profile to infer controlling SCADA
//! (`OtRole::Client`, Purdue L2) vs controlled RTU/IED (`OtRole::Server`,
//! Purdue L1) roles.

use crate::dpi::ot::OtRole;
use crate::dpi::text_headers::bounded_slice;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Iec104FrameType {
    I,
    S,
    U,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Iec104Observation {
    pub frame_type: Iec104FrameType,
    pub asdu_type_id: Option<u8>,
    pub role: OtRole,
}

pub fn parse_iec104(payload: &[u8]) -> Option<Iec104Observation> {
    let slice = bounded_slice(payload);
    if slice.len() < 6 || slice[0] != 0x68 {
        return None;
    }

    let apdu_len = usize::from(slice[1]);
    if !(4..=253).contains(&apdu_len) {
        return None;
    }
    let frame_end = 2usize.checked_add(apdu_len)?;
    if frame_end > slice.len() {
        return None;
    }

    let cf0 = slice[2];
    let cf1 = slice[3];
    let cf2 = slice[4];
    let cf3 = slice[5];

    if cf0 & 0x01 == 0 {
        // I-frame: requires cf2 bit 0 == 0 and at least a 6-byte ASDU header
        if cf2 & 0x01 != 0 || apdu_len < 10 {
            return None;
        }
        let type_id = slice[6];
        let vsq = slice[7];
        let cot = slice[8] & 0x3f;
        if type_id == 0 || (vsq & 0x7f) == 0 || cot == 0 {
            return None;
        }
        let role = match type_id {
            1..=40 | 70 => OtRole::Server,         // Monitor direction (RTU/IED)
            45..=64 | 100..=107 => OtRole::Client, // Control direction (SCADA)
            _ => OtRole::Unknown,
        };
        return Some(Iec104Observation {
            frame_type: Iec104FrameType::I,
            asdu_type_id: Some(type_id),
            role,
        });
    }

    if cf0 & 0x03 == 0x01 {
        // S-frame
        if apdu_len != 4 || cf0 != 0x01 || cf1 != 0x00 || (cf2 & 0x01) != 0 {
            return None;
        }
        return Some(Iec104Observation {
            frame_type: Iec104FrameType::S,
            asdu_type_id: None,
            role: OtRole::Unknown,
        });
    }

    // U-frame
    if apdu_len != 4 || cf1 != 0 || cf2 != 0 || cf3 != 0 {
        return None;
    }
    let role = match cf0 {
        0x07 | 0x13 => OtRole::Client,  // STARTDT act / STOPDT act
        0x0b | 0x23 => OtRole::Server,  // STARTDT con / STOPDT con
        0x43 | 0x83 => OtRole::Unknown, // TESTFR act / con
        _ => return None,
    };

    Some(Iec104Observation {
        frame_type: Iec104FrameType::U,
        asdu_type_id: None,
        role,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_u_s_and_i_frames_and_roles() {
        // STARTDT act (controlling SCADA)
        let startdt_act = [0x68, 0x04, 0x07, 0x00, 0x00, 0x00];
        let obs = parse_iec104(&startdt_act).expect("STARTDT act parses");
        assert_eq!(obs.frame_type, Iec104FrameType::U);
        assert_eq!(obs.role, OtRole::Client);

        // STARTDT con (controlled RTU/IED)
        let startdt_con = [0x68, 0x04, 0x0b, 0x00, 0x00, 0x00];
        let obs = parse_iec104(&startdt_con).expect("STARTDT con parses");
        assert_eq!(obs.frame_type, Iec104FrameType::U);
        assert_eq!(obs.role, OtRole::Server);

        // S-frame
        let s_frame = [0x68, 0x04, 0x01, 0x00, 0x04, 0x00];
        let obs = parse_iec104(&s_frame).expect("S-frame parses");
        assert_eq!(obs.frame_type, Iec104FrameType::S);

        // I-frame, ASDU type 1 (M_SP_NA_1 single-point info -> monitor direction -> Server)
        let i_frame = [
            0x68, 0x0e, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x03, 0x00, 0x01, 0x00, 0x01, 0x00,
            0x00, 0x01,
        ];
        let obs = parse_iec104(&i_frame).expect("I-frame parses");
        assert_eq!(obs.frame_type, Iec104FrameType::I);
        assert_eq!(obs.asdu_type_id, Some(1));
        assert_eq!(obs.role, OtRole::Server);

        // I-frame, ASDU type 100 (C_IC_NA_1 interrogation command -> control direction -> Client)
        let cmd = [
            0x68, 0x0e, 0x00, 0x00, 0x00, 0x00, 0x64, 0x01, 0x06, 0x00, 0x01, 0x00, 0x00, 0x00,
            0x00, 0x14,
        ];
        let obs = parse_iec104(&cmd).expect("command I-frame parses");
        assert_eq!(obs.role, OtRole::Client);

        for prefix_len in 0..i_frame.len() {
            let _ = parse_iec104(&i_frame[..prefix_len]);
        }
    }

    #[test]
    fn rejects_invalid_apci_and_port_only_noise() {
        assert!(parse_iec104(b"not iec104 traffic").is_none());
        // Invalid U-frame byte
        assert!(parse_iec104(&[0x68, 0x04, 0x53, 0x00, 0x00, 0x00]).is_none());
        // Length too small
        assert!(parse_iec104(&[0x68, 0x02, 0x07, 0x00, 0x00, 0x00]).is_none());
    }
}

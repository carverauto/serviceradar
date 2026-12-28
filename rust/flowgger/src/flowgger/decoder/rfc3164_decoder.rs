use super::{Decoder, mark_syslog};
use crate::flowgger::config::Config;
use crate::flowgger::record::Record;
use crate::flowgger::utils;
use std::env;
use std::fs;
use time::format_description::well_known::Rfc3339;
use time::{OffsetDateTime, PrimitiveDateTime, format_description};
use time_tz::TimeZone;
use time_tz::timezones::get_by_name;

#[derive(Clone)]
pub struct RFC3164Decoder {
    default_timezone: Option<String>,
}

impl RFC3164Decoder {
    pub fn new(_config: &Config) -> RFC3164Decoder {
        let default_timezone = resolve_default_timezone(_config);
        RFC3164Decoder { default_timezone }
    }
}

impl Decoder for RFC3164Decoder {
    /// Implementation of the RF3164 decoder. Decode a string into a record object.alloc
    /// RFC3164 is quite lenient and allow many different implementation.
    /// This decoder starts decoding the most common format, as exampled provided in RFC.
    /// If this fails, device specific implementations are looked for.
    ///
    /// # Arguments
    /// * `line` - String to decode
    ///
    /// # Returns
    /// * Record object containing the log info extracted
    ///
    fn decode(&self, line: &str) -> Result<Record, &'static str> {
        // Get the optional pri part and remove it from the string
        let (pri, _msg) = parse_strip_pri(line)?;

        let default_timezone = self.default_timezone.as_deref();
        let mut record = decode_rfc_standard(&pri, _msg, line, default_timezone)
            .or_else(|_| decode_rfc_custom(&pri, _msg, line, default_timezone))?;
        mark_syslog(&mut record, "rfc3164", false);
        Ok(record)
    }
}

#[derive(Clone)]
pub struct ClearPassDecoder {
    default_timezone: Option<String>,
}

impl ClearPassDecoder {
    pub fn new(config: &Config) -> ClearPassDecoder {
        ClearPassDecoder {
            default_timezone: resolve_default_timezone(config),
        }
    }
}

impl Decoder for ClearPassDecoder {
    fn decode(&self, line: &str) -> Result<Record, &'static str> {
        let (pri, message) = parse_strip_pri(line)?;
        let (date, message) = take_token(message).ok_or("Missing ClearPass date")?;
        let (time, message) = take_token(message).ok_or("Missing ClearPass time")?;
        let (hostname, message) = take_token(message).ok_or("Missing ClearPass hostname")?;
        let (appname, message) = take_token(message).ok_or("Missing ClearPass application")?;
        let (procid, message) = take_token(message).ok_or("Missing ClearPass process id")?;
        let (msgid, message) = take_token(message).ok_or("Missing ClearPass message id")?;
        let timestamp = parse_clearpass_timestamp(date, time, self.default_timezone.as_deref())?;
        let body = message.trim_start();

        Ok(Record {
            ts: timestamp,
            hostname: hostname.to_owned(),
            remote_addr: None,
            facility: pri.facility,
            severity: pri.severity,
            appname: Some(appname.to_owned()),
            procid: Some(procid.to_owned()),
            msgid: Some(msgid.to_owned()),
            msg: if body.is_empty() {
                None
            } else {
                Some(body.to_owned())
            },
            full_msg: Some(line.trim_end().to_owned()),
            sd: None,
        })
    }
}

fn take_token(input: &str) -> Option<(&str, &str)> {
    let input = input.trim_start();
    if input.is_empty() {
        return None;
    }

    let end = input
        .char_indices()
        .find_map(|(index, character)| character.is_whitespace().then_some(index))
        .unwrap_or(input.len());
    Some((&input[..end], &input[end..]))
}

fn parse_clearpass_timestamp(
    date: &str,
    time: &str,
    default_timezone: Option<&str>,
) -> Result<f64, &'static str> {
    let format_item = format_description::parse_borrowed::<1>(
        "[year]-[month]-[day] [hour]:[minute]:[second],[subsecond digits:3]",
    )
    .map_err(|_| "Invalid ClearPass timestamp format")?;
    let timestamp = PrimitiveDateTime::parse(&format!("{date} {time}"), &format_item)
        .map_err(|_| "Invalid ClearPass timestamp format")?;

    if let Some(default_timezone) = default_timezone
        && let Some(timezone) = get_by_name(default_timezone)
    {
        return assume_syslog_timezone(timestamp, timezone.name());
    }

    Ok(utils::PreciseTimestamp::from_primitive_datetime(timestamp).as_f64())
}

struct Pri {
    facility: Option<u8>,
    severity: Option<u8>,
}

fn decode_rfc_standard(
    pri: &Pri,
    msg: &str,
    line: &str,
    default_timezone: Option<&str>,
) -> Result<Record, &'static str> {
    // Decoding "recommended" rfc input as advised in the rfc: [<pri>]<datetime> <hostname> <message>

    // The event may have several consecutive spaces as separator
    let tokens_vec = msg.split_whitespace().collect::<Vec<&str>>();

    // If we have less than 4 tokens, the input can't be valid
    if tokens_vec.len() > 3 {
        // Parse the date; the next token is normally the hostname
        let (ts, log_tokens) = parse_date_token(&tokens_vec, default_timezone)?;
        let first = log_tokens
            .first()
            .copied()
            .ok_or("Malformed RFC3164 standard event: Missing hostname")?;

        // A sender that omits HOSTNAME puts MSG right after the header timestamp.
        // When MSG starts with its own timestamp, that token is not a hostname:
        // leave the hostname empty, as for an RFC5424 NILVALUE, and keep the
        // timestamp in the message.
        let (hostname, message_tokens) = if rfc3339_to_unix(first).is_ok() {
            ("", &log_tokens[..])
        } else {
            (first, &log_tokens[1..])
        };

        // All that remains is the message that may contain several spaces, so rebuild it
        let message = message_tokens.join(" ");

        let record = Record {
            ts,
            hostname: hostname.to_owned(),
            remote_addr: None,
            facility: pri.facility,
            severity: pri.severity,
            appname: None,
            procid: None,
            msgid: None,
            msg: Some(message),
            full_msg: Some(line.trim_end().to_owned()),
            sd: None,
        };
        Ok(record)
    } else {
        Err("Malformed RFC3164 standard event: Invalid timestamp or hostname")
    }
}

fn decode_rfc_custom(
    pri: &Pri,
    msg: &str,
    line: &str,
    default_timezone: Option<&str>,
) -> Result<Record, &'static str> {
    // Decoding custom rfc input formatted as : [<pri>]<hostname>: <datetime>: <message>

    // The event separator for hostname/timestamp/message is ": "
    let tokens_vec = msg.split(": ").collect::<Vec<&str>>();

    // If we have less than 2 tokens, the input can't be valid
    if tokens_vec.len() > 2 {
        let _hostname = tokens_vec[0];

        // The date is space separated, but make sure to remove consecutive spaces
        let date_tokens_vec = tokens_vec[1].split_whitespace().collect::<Vec<&str>>();
        let (ts, _) = parse_date_token(&date_tokens_vec, default_timezone)?;

        // All that remains is the message, rebuild it
        let _message = tokens_vec[2..].join(": ");

        let record = Record {
            ts,
            hostname: _hostname.to_owned(),
            remote_addr: None,
            facility: pri.facility,
            severity: pri.severity,
            appname: None,
            procid: None,
            msgid: None,
            msg: Some(_message.to_owned()),
            full_msg: Some(line.trim_end().to_owned()),
            sd: None,
        };
        Ok(record)
    } else {
        Err("Malformed RFC3164 event: Invalid timestamp or hostname")
    }
}

fn parse_strip_pri(event: &str) -> Result<(Pri, &str), &'static str> {
    if event.starts_with('<') {
        let pri_end_index = event
            .find('>')
            .ok_or("Malformed RFC3164 event: Invalid priority")?;
        let (pri, msg) = event.split_at(pri_end_index + 1);
        let npri: u8 = pri
            .trim_start_matches('<')
            .trim_end_matches('>')
            .parse()
            .or(Err("Invalid priority"))?;
        Ok((
            Pri {
                facility: Some(npri >> 3),
                severity: Some(npri & 7),
            },
            msg,
        ))
    } else {
        Ok((
            Pri {
                facility: None,
                severity: None,
            },
            event,
        ))
    }
}

fn parse_date_token<'a>(
    ts_tokens: &'a [&str],
    default_timezone: Option<&str>,
) -> Result<(f64, Vec<&'a str>), &'static str> {
    if let Some(ts_token) = ts_tokens.first()
        && let Ok(ts) = rfc3339_to_unix(ts_token)
    {
        return Ok((ts, ts_tokens[1..].to_vec()));
    }

    // If we don't have at least 3 tokens, don't even try, parsing will fail
    if ts_tokens.len() < 3 {
        return Err("Invalid time format");
    }
    // Decode the date/time without year (expected), and if it fails, try  add the year
    parse_date(ts_tokens, false, default_timezone)
        .or_else(|_| parse_date(ts_tokens, true, default_timezone))
}

fn parse_date<'a>(
    ts_tokens: &'a [&str],
    has_year: bool,
    default_timezone: Option<&str>,
) -> Result<(f64, Vec<&'a str>), &'static str> {
    // Decode the date/time from the given tokens with optional year specified.
    // If no year in the string, parse and manually add the current year.
    let (mut idx, ts_str) = if has_year {
        let idx = 4;
        let ts_str = match ts_tokens.get(0..idx) {
            Some(s) => s.join(" "),
            None => return Err("Unable to parse RFC3164 date with year"),
        };
        (idx, ts_str)
    } else {
        let idx = 3;
        let current_year = OffsetDateTime::now_utc().year();
        let ts_str = match ts_tokens.get(0..idx) {
            Some(s) => format!("{} {}", current_year, s.join(" ")),
            None => return Err("Unable to parse RFC3164 date without year"),
        };
        (idx, ts_str)
    };

    let format_item = format_description::parse_borrowed::<1>(
        "[year] [month repr:short] [day padding:none] [hour]:[minute]:[second]",
    )
    .unwrap();
    match PrimitiveDateTime::parse(&ts_str, &format_item) {
        Ok(primitive_date) => {
            // See if the next token is a timezone
            let mut ts: Option<f64> = None;
            if ts_tokens.len() > idx
                && let Some(tz) = get_by_name(ts_tokens[idx])
            {
                ts = Some(assume_syslog_timezone(primitive_date, tz.name())?);
                idx += 1;
            }

            if ts.is_none()
                && let Some(default_tz) = default_timezone
                && let Some(tz) = get_by_name(default_tz)
            {
                ts = Some(assume_syslog_timezone(primitive_date, tz.name())?);
            }

            let ts = ts.unwrap_or_else(|| {
                utils::PreciseTimestamp::from_primitive_datetime(primitive_date).as_f64()
            });

            Ok((ts, ts_tokens[idx..].to_vec()))
        }
        Err(_) => Err("Unable to parse the date in RFC3164 decoder"),
    }
}

// Local wall times convert through the workspace's chrono-tz database: a repeated
// time takes its first occurrence, and a time skipped by DST is an error, which
// the auto decoder turns into a raw record stamped on receipt. time-tz only
// recognizes the zone name.
fn assume_syslog_timezone(date: PrimitiveDateTime, zone: &str) -> Result<f64, &'static str> {
    use chrono::{NaiveDate, TimeZone};
    let zone: chrono_tz::Tz = zone.parse().map_err(|_| "Unknown syslog timezone")?;
    let local = NaiveDate::from_ymd_opt(date.year(), date.month() as u32, date.day() as u32)
        .and_then(|day| {
            day.and_hms_nano_opt(
                date.hour() as u32,
                date.minute() as u32,
                date.second() as u32,
                date.nanosecond(),
            )
        })
        .ok_or("Invalid syslog local timestamp")?;
    zone.from_local_datetime(&local)
        .earliest()
        .map(|date| date.timestamp_micros() as f64 / 1e6)
        .ok_or("Syslog local timestamp falls in a DST gap")
}

fn rfc3339_to_unix(rfc3339: &str) -> Result<f64, &'static str> {
    match OffsetDateTime::parse(rfc3339, &Rfc3339) {
        Ok(date) => Ok(utils::PreciseTimestamp::from_offset_datetime(date).as_f64()),
        Err(_) => Err("Unable to parse RFC3339 timestamp in RFC3164 decoder"),
    }
}

pub(crate) fn resolve_default_timezone(config: &Config) -> Option<String> {
    let tz_value = config
        .lookup("input.rfc3164_timezone")
        .and_then(|value| value.as_str())
        .or_else(|| {
            config
                .lookup("input.timezone")
                .and_then(|value| value.as_str())
        });

    match tz_value {
        Some(value) => normalize_timezone_value(value),
        None => None,
    }
}

fn normalize_timezone_value(value: &str) -> Option<String> {
    let value = value.trim();
    if value.is_empty() {
        return None;
    }

    if value.eq_ignore_ascii_case("local") {
        return detect_system_timezone();
    }

    Some(value.to_string())
}

fn detect_system_timezone() -> Option<String> {
    if let Ok(tz_env) = env::var("TZ") {
        let tz_env = tz_env.trim();
        if !tz_env.is_empty() {
            return Some(tz_env.to_string());
        }
    }

    if let Ok(contents) = fs::read_to_string("/etc/timezone") {
        let tz = contents.lines().next().unwrap_or("").trim();
        if !tz.is_empty() {
            return Some(tz.to_string());
        }
    }

    if let Ok(link) = fs::read_link("/etc/localtime") {
        let path = link.to_string_lossy();
        if let Some(index) = path.find("zoneinfo/") {
            let tz = &path[index + "zoneinfo/".len()..];
            if !tz.is_empty() {
                return Some(tz.to_string());
            }
        }
    }

    None
}

#[cfg(test)]
use crate::flowgger::utils::test_utils::rfc_test_utils::{
    ts_from_date_time, ts_from_partial_date_time,
};
#[cfg(test)]
use time::Month;

#[test]
fn timestamp_only_records_are_rejected_without_panicking() {
    let cfg = Config::from_string("[input]\nrfc3164_timezone = \"UTC\"\n").unwrap();
    let decoder = RFC3164Decoder::new(&cfg);
    for timestamp in [
        "2030 Jan 2 03:04:05",
        "Jan 2 03:04:05 UTC",
        "2030 Jan 2 03:04:05 UTC",
    ] {
        assert!(decoder.decode(timestamp).is_err());
        let valid = format!("{timestamp} host01.example.com synthetic message");
        let record = decoder.decode(&valid).unwrap();
        assert_eq!(record.hostname, "host01.example.com");
        assert_eq!(record.msg.as_deref(), Some("synthetic message"));
    }
}

#[test]
fn test_rfc3164_decode_nopri() {
    let msg = r#"Aug  6 11:15:24 testhostname appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#;
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();
    let expected_ts = ts_from_partial_date_time(Month::August, 6, 11, 15, 24);

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg).unwrap();
    assert_eq!(res.facility, None);
    assert_eq!(res.severity, None);
    assert_eq!(res.ts, expected_ts);
    assert_eq!(res.hostname, "testhostname");
    assert_eq!(res.appname, None);
    assert_eq!(res.procid, None);
    assert_eq!(res.msgid, None);
    assert_eq!(res.msg, Some(r#"appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#.to_string()));
    assert_eq!(res.full_msg, Some(msg.to_string()));
}

#[test]
fn test_rfc3164_decode_with_pri() {
    let msg = r#"<13>Aug  6 11:15:24 testhostname appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#;
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();
    let expected_ts = ts_from_partial_date_time(Month::August, 6, 11, 15, 24);

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg).unwrap();
    assert_eq!(res.facility, Some(1));
    assert_eq!(res.severity, Some(5));
    assert_eq!(res.ts, expected_ts);
    assert_eq!(res.hostname, "testhostname");
    assert_eq!(res.appname, None);
    assert_eq!(res.procid, None);
    assert_eq!(res.msgid, None);
    assert_eq!(res.msg, Some(r#"appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#.to_string()));
    assert_eq!(res.full_msg, Some(msg.to_string()));
}

#[test]
fn test_rfc3164_decode_with_pri_year() {
    let msg = r#"<13>2020 Aug  6 11:15:24 testhostname appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#;
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();
    let expected_ts = ts_from_date_time(2020, Month::August, 6, 11, 15, 24, 0);

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg).unwrap();
    assert_eq!(res.facility, Some(1));
    assert_eq!(res.severity, Some(5));
    assert_eq!(res.ts, expected_ts);
    assert_eq!(res.hostname, "testhostname");
    assert_eq!(res.appname, None);
    assert_eq!(res.procid, None);
    assert_eq!(res.msgid, None);
    assert_eq!(res.msg, Some(r#"appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#.to_string()));
    assert_eq!(res.full_msg, Some(msg.to_string()));
}

#[test]
fn test_rfc3164_decode_with_pri_year_tz() {
    let msg = r#"<13>2020 Aug 6 05:15:24 America/Sao_Paulo testhostname appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#;
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();
    let expected_ts = ts_from_date_time(2020, Month::August, 6, 8, 15, 24, 0);

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg).unwrap();
    assert_eq!(res.facility, Some(1));
    assert_eq!(res.severity, Some(5));
    assert_eq!(res.ts, expected_ts);
    assert_eq!(res.hostname, "testhostname");
    assert_eq!(res.appname, None);
    assert_eq!(res.procid, None);
    assert_eq!(res.msgid, None);
    assert_eq!(res.msg, Some(r#"appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#.to_string()));
    assert_eq!(res.full_msg, Some(msg.to_string()));
}

#[test]
fn test_rfc3164_decode_tz_no_year() {
    let msg = r#"Aug  6 11:15:24 UTC testhostname appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#;
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();
    let expected_ts = ts_from_partial_date_time(Month::August, 6, 11, 15, 24);

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg).unwrap();
    assert_eq!(res.facility, None);
    assert_eq!(res.severity, None);
    assert_eq!(res.ts, expected_ts);
    assert_eq!(res.hostname, "testhostname");
    assert_eq!(res.appname, None);
    assert_eq!(res.procid, None);
    assert_eq!(res.msgid, None);
    assert_eq!(res.msg, Some(r#"appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#.to_string()));
    assert_eq!(res.full_msg, Some(msg.to_string()));
}

#[test]
fn test_rfc3164_decode_invalid_event() {
    let msg = "test message";
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg);
    assert!(res.is_err());
}

#[test]
fn test_rfc3164_decode_invalid_date() {
    let msg = r#"Aug  36 11:15:24 testhostname appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#;
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg);
    assert!(res.is_err());
}

#[test]
fn test_rfc3164_decode_custom_with_year() {
    let msg = r#"testhostname: 2020 Aug  6 11:15:24 UTC: appname 69 42 some test message"#;
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();
    let expected_ts = ts_from_date_time(2020, Month::August, 6, 11, 15, 24, 0);

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg).unwrap();
    assert_eq!(res.facility, None);
    assert_eq!(res.severity, None);
    assert_eq!(res.ts, expected_ts);
    assert_eq!(res.hostname, "testhostname");
    assert_eq!(res.appname, None);
    assert_eq!(res.procid, None);
    assert_eq!(res.msgid, None);
    assert_eq!(
        res.msg,
        Some(r#"appname 69 42 some test message"#.to_string())
    );
    assert_eq!(res.full_msg, Some(msg.to_string()));
}

#[test]
fn test_rfc3164_decode_custom_with_year_notz() {
    let msg = r#"testhostname: 2019 Mar 27 12:09:39: appname: a test message"#;
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();
    let expected_ts = ts_from_date_time(2019, Month::March, 27, 12, 9, 39, 0);

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg).unwrap();
    assert_eq!(res.facility, None);
    assert_eq!(res.severity, None);
    assert_eq!(res.ts, expected_ts);
    assert_eq!(res.hostname, "testhostname");
    assert_eq!(res.appname, None);
    assert_eq!(res.procid, None);
    assert_eq!(res.msgid, None);
    assert_eq!(res.msg, Some(r#"appname: a test message"#.to_string()));
    assert_eq!(res.full_msg, Some(msg.to_string()));
}

#[test]
fn test_rfc3164_decode_custom_with_pri() {
    let msg = r#"<13>testhostname: 2019 Mar 27 12:09:39 UTC: appname: test message"#;
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();
    let expected_ts = ts_from_date_time(2019, Month::March, 27, 12, 9, 39, 0);

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg).unwrap();
    assert_eq!(res.facility, Some(1));
    assert_eq!(res.severity, Some(5));
    assert_eq!(res.ts, expected_ts);
    assert_eq!(res.hostname, "testhostname");
    assert_eq!(res.appname, None);
    assert_eq!(res.procid, None);
    assert_eq!(res.msgid, None);
    assert_eq!(res.msg, Some(r#"appname: test message"#.to_string()));
    assert_eq!(res.full_msg, Some(msg.to_string()));
}

#[test]
fn test_rfc3164_decode_custom_trimed() {
    let msg = "<13>testhostname: 2019 Mar 27 12:09:39 UTC: appname: test message \n";
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();
    let expected_ts = ts_from_date_time(2019, Month::March, 27, 12, 9, 39, 0);

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg).unwrap();
    assert_eq!(res.facility, Some(1));
    assert_eq!(res.severity, Some(5));
    assert_eq!(res.ts, expected_ts);
    assert_eq!(res.hostname, "testhostname");
    assert_eq!(res.appname, None);
    assert_eq!(res.procid, None);
    assert_eq!(res.msgid, None);
    assert_eq!(
        res.full_msg,
        Some("<13>testhostname: 2019 Mar 27 12:09:39 UTC: appname: test message".to_string())
    );
}

#[test]
fn test_rfc3164_decode_rfc3339_timestamp_prefix() {
    let msg = r#"<6>2026-04-04T07:52:18Z harbor-core-5db8776484-b5rht audit[1]: action:create, resource:serviceradar/serviceradar-web"#;
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();
    let expected_ts = ts_from_date_time(2026, Month::April, 4, 7, 52, 18, 0);

    let decoder = RFC3164Decoder::new(&cfg);
    let res = decoder.decode(msg).unwrap();
    assert_eq!(res.facility, Some(0));
    assert_eq!(res.severity, Some(6));
    assert_eq!(res.ts, expected_ts);
    assert_eq!(res.hostname, "harbor-core-5db8776484-b5rht");
    assert_eq!(
        res.msg,
        Some("audit[1]: action:create, resource:serviceradar/serviceradar-web".to_string())
    );
    assert_eq!(res.full_msg, Some(msg.to_string()));
}

#[test]
fn test_rfc3164_does_not_decode_rfc5424_in_strict_mode() {
    let msg = r#"<23>1 2015-08-05T15:53:45.637824Z testhostname appname 69 42 [origin@123 software="te\st sc\"ript" swVersion="0.0.1"] test message"#;
    let cfg = Config::from_string(
        "[input]\nrfc3164_timezone = \"UTC\"\n[input.ltsv_schema]\nformat = \"rfc3164\"\n",
    )
    .unwrap();

    let decoder = RFC3164Decoder::new(&cfg);
    assert!(decoder.decode(msg).is_err());
}

#[test]
fn rfc3164_records_identify_the_format_for_durable_clock_skew_guard() {
    let config = Config::from_string("[input]\nrfc3164_timezone = \"America/New_York\"\n").unwrap();
    let decoder = RFC3164Decoder::new(&config);
    let record = decoder
        .decode("<11>Oct  5 22:20:29 host01.example.com app[100]: synthetic example")
        .unwrap();
    let year = OffsetDateTime::now_utc().year();
    let expected = time::Date::from_calendar_date(year, time::Month::October, 6)
        .unwrap()
        .with_hms(2, 20, 29)
        .unwrap()
        .assume_utc()
        .unix_timestamp() as f64;
    assert_eq!(record.ts, expected);
    assert!(record.sd.as_ref().is_some_and(|data| data.iter().any(|sd| sd.pairs.iter().any(|(key, value)| {
        key == "_syslog_format" && matches!(value, crate::flowgger::record::SDValue::String(format) if format == "rfc3164")
    }))));
}

#[test]
fn rfc3164_timestamp_after_the_header_is_not_a_hostname() {
    let cfg = Config::from_string("[input]\nrfc3164_timezone = \"UTC\"\n").unwrap();
    let decoder = RFC3164Decoder::new(&cfg);
    for line in [
        "<14>Mar  7 09:15:42 2030-03-07T09:15:42.517Z INFO synthetic worker started",
        "<14>2030-03-07T09:15:42Z 2030-03-07T09:15:42.517Z INFO synthetic worker started",
    ] {
        let record = decoder.decode(line).unwrap();
        assert_eq!(record.hostname, "", "{line}");
        assert_eq!(
            record.msg.as_deref(),
            Some("2030-03-07T09:15:42.517Z INFO synthetic worker started"),
            "{line}"
        );
    }
}

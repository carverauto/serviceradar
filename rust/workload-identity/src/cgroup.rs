use crate::{CgroupIdentity, RuntimeSource};

pub fn parse_cgroup_identity(cgroup_payload: &str) -> CgroupIdentity {
    let mut identity = CgroupIdentity::default();

    for line in cgroup_payload.lines() {
        let path = cgroup_path_from_record(line);
        if path.is_empty() {
            continue;
        }

        if identity.pod_uid.is_none() {
            identity.pod_uid = extract_pod_uid(path);
        }

        if identity.container_id.is_none()
            && let Some((runtime, container_id)) = extract_container_id(path)
        {
            identity.runtime_source = Some(runtime);
            identity.container_id = Some(container_id);
        }

        if identity.pod_uid.is_some() && identity.container_id.is_some() {
            break;
        }
    }

    identity
}

fn cgroup_path_from_record(record: &str) -> &str {
    let record = record.trim();
    let mut parts = record.splitn(3, ':');
    let first = parts.next().unwrap_or_default();
    let second = parts.next();
    let third = parts.next();

    if !first.is_empty()
        && first.bytes().all(|b| b.is_ascii_digit())
        && let (Some(_controllers), Some(path)) = (second, third)
    {
        return path.trim();
    }

    record
}

fn extract_pod_uid(path: &str) -> Option<String> {
    for (idx, _) in path.match_indices("pod") {
        let rest = &path[idx + 3..];
        let raw: String = rest
            .chars()
            .take_while(|ch| ch.is_ascii_hexdigit() || *ch == '-' || *ch == '_')
            .collect();
        if let Some(uid) = normalize_pod_uid(&raw).filter(|uid| is_uuid_like(uid)) {
            return Some(uid);
        }
    }

    None
}

fn extract_container_id(path: &str) -> Option<(RuntimeSource, String)> {
    let marker_match = [
        ("cri-containerd", RuntimeSource::Containerd),
        ("containerd", RuntimeSource::Containerd),
        ("crio", RuntimeSource::Crio),
        ("docker", RuntimeSource::Docker),
    ]
    .into_iter()
    .find_map(|(marker, runtime)| {
        path.find(marker).and_then(|idx| {
            let tail = &path[idx + marker.len()..];
            extract_hex_token(tail, 64).map(|container_id| (runtime, container_id))
        })
    });

    marker_match.or_else(|| extract_hex_token(path, 64).map(|id| (RuntimeSource::Containerd, id)))
}

fn extract_hex_token(value: &str, len: usize) -> Option<String> {
    let mut start = None;
    let mut count = 0usize;

    for (idx, ch) in value.char_indices() {
        if ch.is_ascii_hexdigit() {
            start.get_or_insert(idx);
            count += 1;

            if count == len {
                let start = start?;
                return Some(value[start..idx + ch.len_utf8()].to_ascii_lowercase());
            }
        } else {
            start = None;
            count = 0;
        }
    }

    None
}

fn normalize_pod_uid(raw: &str) -> Option<String> {
    let normalized = raw.trim_end_matches(".slice").replace('_', "-");

    if normalized.len() == 36 {
        return Some(normalized.to_ascii_lowercase());
    }

    if normalized.len() == 32 && normalized.chars().all(|ch| ch.is_ascii_hexdigit()) {
        return Some(format!(
            "{}-{}-{}-{}-{}",
            &normalized[0..8],
            &normalized[8..12],
            &normalized[12..16],
            &normalized[16..20],
            &normalized[20..32]
        ));
    }

    None
}

fn is_uuid_like(value: &str) -> bool {
    let bytes = value.as_bytes();
    bytes.len() == 36
        && [8, 13, 18, 23].into_iter().all(|idx| bytes[idx] == b'-')
        && value
            .chars()
            .filter(|ch| *ch != '-')
            .all(|ch| ch.is_ascii_hexdigit())
}

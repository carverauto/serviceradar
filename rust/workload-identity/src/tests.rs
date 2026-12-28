use super::*;
use std::{fs, os::unix::net::UnixListener};
#[test]
fn parses_k3s_systemd_cgroup_identity() {
    let identity = parse_cgroup_identity(
        "kubepods-burstable-pod57e67067_89e4_4001_bdd4_8632d39ea02b.slice:cri-containerd:6d393320601b821561e43bd46f658284cb172cf297ecc3d3665be657870d32e2",
    );

    assert_eq!(
        identity.pod_uid.as_deref(),
        Some("57e67067-89e4-4001-bdd4-8632d39ea02b")
    );
    assert_eq!(
        identity.container_id.as_deref(),
        Some("6d393320601b821561e43bd46f658284cb172cf297ecc3d3665be657870d32e2")
    );
    assert_eq!(identity.runtime_source, Some(RuntimeSource::Containerd));
}

#[test]
fn parses_procfs_cgroup_record_with_containerd_scope() {
    let identity = parse_cgroup_identity(
        "0::/kubepods.slice/kubepods-burstable.slice/kubepods-burstable-pod57e67067_89e4_4001_bdd4_8632d39ea02b.slice/cri-containerd-6d393320601b821561e43bd46f658284cb172cf297ecc3d3665be657870d32e2.scope",
    );

    assert_eq!(
        identity.pod_uid.as_deref(),
        Some("57e67067-89e4-4001-bdd4-8632d39ea02b")
    );
    assert_eq!(
        identity.container_id.as_deref(),
        Some("6d393320601b821561e43bd46f658284cb172cf297ecc3d3665be657870d32e2")
    );
    assert_eq!(identity.runtime_source, Some(RuntimeSource::Containerd));
}

#[test]
fn parses_docker_scope_identity() {
    let identity = parse_cgroup_identity(
        "1:name=systemd:/system.slice/docker-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef.scope",
    );

    assert_eq!(identity.pod_uid, None);
    assert_eq!(
        identity.container_id.as_deref(),
        Some("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
    );
    assert_eq!(identity.runtime_source, Some(RuntimeSource::Docker));
}

#[test]
fn discovers_explicit_cri_endpoint() {
    let temp = tempfile::tempdir().unwrap();
    let socket_path = temp.path().join("runtime.sock");
    let _listener = UnixListener::bind(&socket_path).unwrap();

    let endpoint = discover_cri_endpoint(temp.path(), Some(Path::new("runtime.sock"))).unwrap();

    assert_eq!(endpoint.path, PathBuf::from("runtime.sock"));
    assert_eq!(endpoint.source, CriEndpointSource::Explicit);
}

#[test]
fn discovers_cri_endpoint_from_crictl_config() {
    let temp = tempfile::tempdir().unwrap();
    let socket_path = temp.path().join("run/k3s/containerd/containerd.sock");
    fs::create_dir_all(socket_path.parent().unwrap()).unwrap();
    let _listener = UnixListener::bind(&socket_path).unwrap();
    let config_path = temp.path().join("etc/crictl.yaml");
    fs::create_dir_all(config_path.parent().unwrap()).unwrap();
    fs::write(
        &config_path,
        "runtime-endpoint: unix:///run/k3s/containerd/containerd.sock\n",
    )
    .unwrap();

    let endpoint = discover_cri_endpoint(temp.path(), None).unwrap();

    assert_eq!(
        endpoint.path,
        PathBuf::from("/run/k3s/containerd/containerd.sock")
    );
    assert_eq!(
        endpoint.source,
        CriEndpointSource::ConfigFile(PathBuf::from("/etc/crictl.yaml"))
    );
}

#[test]
fn discovers_cri_endpoint_from_common_paths() {
    let temp = tempfile::tempdir().unwrap();
    let socket_path = temp.path().join("run/k3s/containerd/containerd.sock");
    fs::create_dir_all(socket_path.parent().unwrap()).unwrap();
    let _listener = UnixListener::bind(&socket_path).unwrap();

    let endpoint = discover_cri_endpoint(temp.path(), None).unwrap();

    assert_eq!(
        endpoint.path,
        PathBuf::from("/run/k3s/containerd/containerd.sock")
    );
    assert_eq!(endpoint.source, CriEndpointSource::CommonPath);
}

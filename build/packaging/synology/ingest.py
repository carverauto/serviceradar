"""Opt-in LAN bindings for the released DSM collectors."""

from dataclasses import dataclass
from ipaddress import IPv4Address, IPv4Network
import json
import tomllib


# is_private also includes documentation, loopback and other non-LAN ranges.
PRIVATE_LANS = tuple(IPv4Network(cidr) for cidr in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))
CONFIG_ROOT = "serviceradar/docker/compose/"


def _lan_address(value):
    message = "ingestion requires --lan-ip with a specific RFC 1918 NAS IPv4 address"
    try:
        address = IPv4Address(value)
    except ValueError as exc:
        raise ValueError(message) from exc
    if not any(net.network_address < address < net.broadcast_address for net in PRIVATE_LANS):
        raise ValueError(message)
    return str(address)


def _config(files, service, name, extension="toml"):
    filename = f"{name}.docker.{extension}"
    mount = f"./docker/compose/{filename}:/etc/serviceradar/{name}.{extension}:ro"
    data = files.get(CONFIG_ROOT + filename)
    if not data or mount not in service.get("volumes", []):
        raise ValueError(f"missing release configuration for {name}")
    if extension == "json":
        return json.loads(data)
    return tomllib.loads(data.decode())


def _check_log_inputs(files, collector, syslog, otlp):
    settings = _config(files, collector, "log-collector")
    for name, port in (("flowgger", syslog), ("otel", otlp)):
        if port is not None:
            entry = settings.get(name, {})
            if entry.get("enabled") is not True or entry.get("config_file") != f"/etc/serviceradar/{name}.toml":
                raise ValueError(f"release does not enable {name} in log-collector")
    if syslog is not None:
        config = _config(files, collector, "flowgger")
        inputs = [config.get("input", {}), *config.get("inputs", [])]
        protocols = {item.get("type") for item in inputs if item.get("listen") == "0.0.0.0:1514"}
        if protocols != {"tcp", "udp"}:
            raise ValueError("syslog requires both TCP and UDP listeners on port 1514")
    if otlp is not None:
        config = _config(files, collector, "otel")
        server = config.get("server", {})
        tls = config.get("grpc_tls", {})
        if (server.get("bind_address") != "0.0.0.0" or server.get("port") != 4317
                or tls.get("client_auth", "required") != "required"
                or tls.get("ca_file") != "/etc/serviceradar/certs/root.pem"
                or tls.get("cert_file") != "/etc/serviceradar/certs/log-collector.pem"
                or tls.get("key_file") != "/etc/serviceradar/certs/log-collector-key.pem"):
            raise ValueError("OTLP requires the release's mTLS gRPC listener on port 4317")


def _configure_traps(files, receiver):
    if ("trapd-data:/var/lib/serviceradar" not in receiver.get("volumes", [])
            or "TRAPD_SPOOL_PERSISTENT=true" not in receiver.get("environment", [])
            or receiver.get("user") != "10001:10001"):
        raise ValueError("trapd requires the release's persistent spool")
    config = _config(files, receiver, "trapd", "json")
    config["listen_addr"] = "0.0.0.0:1162"
    files[CONFIG_ROOT + "trapd.docker.json"] = json.dumps(config, indent=2).encode()


@dataclass(frozen=True)
class Listeners:
    syslog: int | None = None
    otlp: int | None = None
    trap: int | None = None

    @property
    def selected(self):
        return any(value is not None for value in (self.syslog, self.otlp, self.trap))

    def publish(self, files, services, lan_ip, agent_host):
        address = _lan_address(lan_ip)
        used = {(443, "tcp"), (50052, "tcp")} if agent_host is not None else set()
        bindings = (
            ("log-collector", self.syslog, 1514, "tcp"),
            ("log-collector", self.syslog, 1514, "udp"),
            ("log-collector", self.otlp, 4317, "tcp"),
            ("trapd", self.trap, 1162, "udp"),
        )
        for name, port, target, protocol in bindings:
            if port is None:
                continue
            if type(port) is not int or not 1 <= port <= 65535:
                raise ValueError("host ports must be in 1..65535")
            if (port, protocol) in used:
                raise ValueError(f"conflicting listener on {port}/{protocol}")
            used.add((port, protocol))
            if name not in services:
                raise ValueError(f"release does not include {name}")
            service = services[name]
            service.setdefault("ports", []).append(f"{address}:{port}:{target}/{protocol}")
            # Both collectors now bind unprivileged ports inside the project.
            service.pop("cap_add", None)
        if self.syslog is not None or self.otlp is not None:
            _check_log_inputs(files, services["log-collector"], self.syslog, self.otlp)
        if self.trap is not None:
            _configure_traps(files, services["trapd"])

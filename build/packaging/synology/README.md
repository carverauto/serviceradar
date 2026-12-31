# Synology Package Center trial

This target wraps a trusted, checksummed ServiceRadar Compose release from
the same source version. It is for fresh installations on x86_64 DSM 7.2.1-69057+
with Container Manager 20.10.23-1432+. It does not migrate pre-existing
Compose projects. By default, the SPK publishes only the web interface on
loopback. The bundled agent updates with the stack image. To update the local
agent through Agent Releases, choose the
[native agent](#optional-native-agent-on-dsm) before installing. You can
enable [remote agents](#optional-remote-agents) and
[ingestion listeners](#optional-ingestion-listeners) independently.
The result is unsigned. Do not disable DSM signature checks or change global
trust settings to install it.

## Build

Download the official Compose tarball and its .sha256 sidecar into the same
directory. Verify the release signature on SHA256SUMS and the archive digest
before packaging. The sidecar checks integrity only. Provide an absolute path.

```sh
bazel run --config=remote --platforms=@platforms//host //build/packaging/synology:spk -- \
  "$PWD/serviceradar-compose-$(cat VERSION).tar.gz" --revision 1
```

The builder writes the SPK and a SHA256 sidecar beside the archive. Use
a higher revision when rebuilding for the same application version.

For native agents managed through **Settings > Agents > Releases**, the
builder fills in missing settings even when packaging older Compose archives.
Web-ng verifies release manifests with the public key embedded in ServiceRadar
agents. The gateway uses its own client certificate to retrieve mirrored
artifacts from DataService over mTLS. The build rejects conflicting settings
or a missing read-only gateway certificate mount. Release verification alone
leaves the Docker agent, enrollment and published ports unchanged.

## Install and test

An isolated DSM package exercised the install hooks and both uninstall
choices with synthetic data and scripted wizard values. A fresh install
through the graphical wizard and sign-in with the chosen password still
need verification.

1. Check that the host has no existing ServiceRadar project, containers or
   volumes and that TCP port 18080 on loopback is free. Check available Docker
   storage and memory against the Compose release guide. The images and
   bootstrap packages require registry and Alpine mirror access.
2. Verify the SPK checksum. Use Package Center > Manual Install and select
   the SPK. In the ServiceRadar administrator step, enter and confirm a new
   password for `root@localhost`. Use 12-72 printable ASCII characters with
   no leading or trailing spaces. Save it in a password manager.
   DSM registers the serviceradar project with Container Manager.
   Start ServiceRadar in Package Center. Monitor project tasks and verify
   bootstrap jobs complete successfully. Keep package logs private.
3. From your workstation, run
   `ssh -L 18080:127.0.0.1:18080 user@nas.example.com`. Open
   <http://localhost:18080> and sign in as `root@localhost` with the password
   you chose in Package Center. The SSH account needs local forwarding to
   `127.0.0.1:18080`. Confirm the bundled agent connects, or follow the
   [native setup](#optional-native-agent-on-dsm) to enroll the companion.
4. Stop the package in Package Center. Verify the project stops and the URL
   becomes unreachable. Start it again and verify the same login and data.
   Back up the package data before upgrades or removal. Do not use uninstall as
   a restart mechanism. Upgrade and restore support are still under test.

The [install wizard](https://help.synology.com/developer-guide/synology_package/wizard/WIZARD_UIFILES_v2.html)
runs only on a fresh installation. An unattended fresh install without wizard
values fails. On first start, config-updater transfers the password from
private package storage to the administrator directory and removes the
staging copy. It suppresses credential output. Restarting or upgrading keeps
the existing login. To change it, sign in and change your password in the
application. Upgrading cannot erase old container logs from earlier trials.

The package uses the [DSM Docker Project worker](https://help.synology.com/developer-guide/resource_acquisition/docker-project.html).
The package account checks `/health/ready` over loopback without direct Docker
access. A login redirect alone does not confirm database readiness.

## Data and uninstall

This trial requires a fresh install. It does not migrate Docker volumes
from earlier trials. Do not install it over a named-volume deployment.
The package keeps private state under `/var/packages/ServiceRadar/var/data`
on its installation volume. Individual containers receive only the bind
mounts they need. Stop the package before taking a consistent backup and
preserve file ownership and permissions.

Uninstall keeps data by default. Reinstall on the same volume and use the
previous login even though the install wizard asks for a password.
Missing or conflicting wizard selections also keep data.

If you confirm permanent deletion, the uninstall hook moves only the private
data directory into DSM temporary storage on the same filesystem. The hook
fails if it cannot verify the paths or move the directory. DSM then removes
the staged data during uninstall. This permanently deletes database records,
history, configuration, credentials and keys. Older named volumes and backups
stored outside the data directory are unaffected.

## Optional native agent on DSM

Choose this mode for a fresh stack with one local agent managed through
**Settings > Agents > Releases**. Fresh single-agent installs still need
end-to-end DSM validation. Build with a matching Compose release that
provisions a persistent enrollment signing key.

```sh
bazel run --config=remote --platforms=@platforms//host //build/packaging/synology:spk -- \
  "$PWD/serviceradar-compose-$(cat VERSION).tar.gz" --revision 2 --native-agent
```

The project omits the agent container and its private data and checker
directories. Keep the same mode on upgrades and when reinstalling over
retained data. Switching modes in place is unsupported. Keep the bundled
agent if you depend on its raw socket privileges for ICMP or traceroute.

1. Check that TCP 50052 and 50053 are free on `127.0.0.1` in addition to
   the web port. Install and start the stack first. Confirm Container
   Manager shows the gateway, with no `agent` service. Both additional
   ports bind only to loopback unless you opt into remote agents below.
2. Follow the [companion setup](companion.md) to install ServiceRadarAgent,
   import its own enrollment bundle and start the package. Use the
   NAS address for host monitoring. The importer sets `gateway_addr` to
   `127.0.0.1:50052` and `gateway_security.server_name` to
   `agent-gateway.serviceradar` in
   `/var/packages/ServiceRadarAgent/var/private/config/agent.json`.
   Both the control and release artifact connections use mTLS and must
   verify this gateway identity against the enrollment CA.
3. Record the agent UID and version. Target the NAS with a Host Health
   profile. Under **Settings > Networks**, assign a `tcp_connect` group
   to just this UID using **Selected agents**. Use a single approved local
   service IP and its known listening port. Confirm new CPU or memory
   samples on the NAS device and a successful connection result from this
   agent. The package's own readiness check does not verify monitoring.
4. Target only this agent with a different signed Linux amd64 version in
   **Settings > Agents > Releases**. Confirm the new executable digest and
   version as described in the companion guide. Restart ServiceRadarAgent
   in Package Center. Verify the same UID, activated version and fresh
   results for both monitoring jobs after restart. Missing or stale results
   mean the rollout still needs investigation.

With `--agent-host` and `--lan-ip`, remote bundles advertise the chosen
DNS name on TCP 50052. The companion importer still sets its own address
to loopback. Release artifact delivery on TCP 50053 stays local even in
this mode. Remote agents need separate connectivity for artifact delivery.

## Optional remote agents

Set `NAS_LAN_IPV4` to the private IPv4 address of the NAS. Add
`--agent-host monitor.example.com` and `--lan-ip "$NAS_LAN_IPV4"` to the
build command, substituting your DNS name. If you also enable
[ingestion listeners](#optional-ingestion-listeners), specify `--lan-ip`
only once and use an address that meets the listener requirements.
The DNS name must resolve to that address from the agent host. In DSM,
configure a reverse proxy with a trusted HTTPS certificate on port 443
to HTTP on 127.0.0.1 port 18080. Preserve the Host header and enable
WebSockets. Restrict inbound access to intended clients. The site-specific
build accepts the configured HTTPS origin and the SSH tunnel at
`http://localhost:18080` or `http://127.0.0.1:18080`.

Use a matching Compose release that provisions a persistent enrollment signing
key through config-updater. For remote enrollment, the builder rejects archives
that lack this setup or override the key file with an inline setting, even
an empty one. It stops before writing the SPK. This check applies even
when remote agents and ingestion listeners are enabled together. Builds
with the bundled agent and no remote agents can omit enrollment signing.

Use that HTTPS origin when creating an agent package. The remote agent
downloads its bundle over HTTPS and connects to the same DNS name on
TCP 50052 with mTLS, verifying the gateway certificate using the
agent-gateway.serviceradar identity bundled by the server. Test from a
second host. Confirm enrollment, configuration delivery and new telemetry
after startup. External enrollment has not yet been verified on DSM.

## Optional ingestion listeners

Choose only the listeners you need when building the SPK. Set
`NAS_LAN_IPV4` to a stable, private IPv4 address assigned to the NAS
(RFC 1918). For example, to include all three listeners, run

```sh
bazel run --config=remote --platforms=@platforms//host //build/packaging/synology:spk -- \
  "$PWD/serviceradar-compose-$(cat VERSION).tar.gz" --revision 2 \
  --lan-ip "$NAS_LAN_IPV4" --syslog-port 5514 --otlp-port 14317 --trap-port 1162
```

Omit any unwanted port flag. Each host port must be in 1-65535 and unique
per transport. If you also specify `--agent-host`, remote enrollment
reserves TCP 443 for the DSM HTTPS reverse proxy and TCP 50052 for the
agent gateway on the same address. The builder cannot check which other
ports DSM already uses. Before installing, verify the ports are free and
restrict access to known senders with a site firewall. The SPK adds no
firewall rules.

| Option | Sender requirements |
| --- | --- |
| `--syslog-port` | Send one message per UDP datagram or one line per TCP message. Both transports use the selected host port. Syslog is plaintext. |
| `--otlp-port` | Use OTLP/gRPC over TCP with mutual TLS. The collector listens internally on 4317. OTLP/HTTP is unavailable. |
| `--trap-port` | Send SNMPv1 or v2c traps or v2c informs over UDP. This enables trapd on internal port 1162 with a persistent spool in private package storage. Polling on UDP 161 is separate. |

For OTLP, configure the sender to trust the deployment CA (`root.pem`)
and verify the collector's certificate as `log-collector.serviceradar`.
Use this TLS server name when connecting to the NAS address. Each sender
needs its own client certificate signed by the deployment CA and the
corresponding private key. Provision these separately. The SPK does not
enroll OTLP clients. Never distribute CA or collector private keys.

The package tests check rendered configuration. Live ingestion still
needs verification on DSM. After installation, send one synthetic log
or trap per selected transport and check `in:logs time:last_15m` for
the new message or trap OID with its timestamp. Confirm unselected
ports remain unpublished in Container Manager. NetFlow, IPFIX and sFlow
require StarRocks and are unavailable in this package.

## DSM compatibility

The 1.15.1, 1.16.1 and 1.16.2 web images ship the same MDEx native library,
which can crash on x86_64 CPUs without AVX. For only those versions the SPK
mounts the portable build of mdex_native 0.3.6 read-only in the web container.
Bazel checks the upstream archive hash. Verify web startup on a non-AVX
system before deploying a new release. The internal syslog listeners
use TCP and UDP 1514 so the collector can run without privileged port access.

A successful DSM stop can still leave Dgraph and the collector with exit
code 137. Check the container exit states, database health, agent connection
and collector status after restarting. A reachable web page alone does not
prove graceful shutdown or data recovery. Keep independent backups.

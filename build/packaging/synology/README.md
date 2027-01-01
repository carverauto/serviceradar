# Synology Package Center trial

Install the full stack and its bundled agent from your browser. Look for
**HTTPS on port 18443** in the SPK description in Package Center. With
this package, DSM sets up the portal and **Open** takes you to ServiceRadar.
You can install and use it without SSH or a manual reverse proxy.

The first published SPK (v1.16.9) uses [private access](#private-packages).
For v1.16.8, [build from the verified Compose archive](#build). The same
filename pattern can apply to different builds, so check the description
before installing.

## Install and test

Use an x86_64 NAS with DSM 7.2.1-69057 or later. The SPK requires a fresh
installation and does not migrate existing projects or volumes. If you
already have ServiceRadar on this NAS, check
[Data and uninstall](#data-and-uninstall) before proceeding.

- Install **Container Manager** 20.10.23-1432 or later and **Web Station**
  (3.0.0-0302 or later, 4.x recommended) in Package Center. Check memory and
  disk space against the [Compose release guide](../../../docker/compose/self-hosted.md). The NAS
  needs access to image registries and Alpine mirrors.
- Sign in to DSM over HTTPS using a NAS address covered by a certificate your
  browser trusts. The portal uses the same address, so it needs no separate
  DNS record. On a fresh install, DSM checks TCP `18443` and the package
  checks `127.0.0.1:18080`. An IPv6-only listener on port `18080` can stay
  in place if the IPv4 loopback address is free.
  Restrict TCP `18443` to trusted clients with your firewall before installing.
  Do not forward this port from the internet. The SPK adds no firewall rules.

1. [Download and verify](#verify-a-download) the SPK on your workstation.
   It has no DSM signature. Keep DSM signature checks and global trust
   settings intact.
2. Choose **Package Center > Manual Install** and select the SPK. Confirm
   the description lists port `18443`. In **ServiceRadar administrator**,
   set and confirm a password for `root@localhost`. Use 12-72 printable
   ASCII characters with no leading or trailing spaces. Save it in a
   password manager.
3. Start **ServiceRadar**. Container Manager creates the `serviceradar`
   project. Allow time for the images to download and the setup jobs to
   finish. Those jobs should exit with code `0`. Keep package logs private.
4. Select **Package Center > Installed > ServiceRadar > Open**. To open
   it directly, use `https://nas.example.com:18443/` with your NAS name.
   If your browser shows a certificate warning, check the hostname and
   certificate in DSM before entering your password.
5. Sign in as `root@localhost` with the wizard password. Open **Agents**
   and confirm the bundled agent is connected. If the page keeps
   reconnecting, check that Web Station is running and that the URL
   still uses HTTPS and port `18443`. For IPv6, use the NAS hostname.
   A literal IPv6 address can load the page but fail the live connection.

Web Station handles HTTPS and WebSocket connections through the
[DSM Web Service worker](https://help.synology.com/developer-guide/resource_acquisition/web_service.html).
It forwards requests to Caddy on `127.0.0.1:18080` on the NAS. Keep this
backend private. Direct HTTP access on loopback serves only `/health/ready`.
An SSH tunnel to that port cannot open the portal sign-in page. To check
readiness in your browser, open `/health/ready` on the same HTTPS address
and look for HTTP 200.

Use the wizard account for this evaluation. The package has no fixed
public hostname. Generated password reset links and OIDC callback URLs
can still point to `https://localhost/` instead of the NAS portal.

Stopping ServiceRadar stops the project and disables routing. Web Station
can still answer with HTTP 404 on the reserved port until uninstall. Start
the package again to check that the same login and data work. Back up the package
data before upgrades or removal. Upgrade and restore support are still
under test.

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

## Private packages

The v1.16.9 release SPK and older local builds bind the web interface
to `127.0.0.1:18080` on the NAS. They have no Web Station portal. For an
existing private installation, keep using a private build. With a builder
that supports the portal, add `--private-web` to the [build command](#build).
The installer rejects a change of access mode for existing or retained data.
Custom [native agent](#optional-native-agent-on-dsm),
[remote agent](#optional-remote-agents) and
[ingestion listener](#optional-ingestion-listeners) builds also keep the
web backend on loopback and omit the portal.

Install private packages with **Package Center > Manual Install** and the
same password wizard. They need Container Manager and a free loopback port
`18080`. Web Station and TCP `18443` are unnecessary. If you configured
[remote agents](#optional-remote-agents), use your configured HTTPS address.

For an older or private build without an HTTPS address, forward the private
port from your workstation. Use your own NAS account and hostname.
The account must allow local forwarding to `127.0.0.1:18080`.

```sh
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:18080:127.0.0.1:18080 user@nas.example.com
```

Keep the tunnel open while using this build. When
<http://127.0.0.1:18080/health/ready> returns HTTP 200, open
<http://127.0.0.1:18080> and sign in with the wizard password.
Retained installations keep their existing login.

## Verify a download

Choose a stable [GitHub release](https://github.com/carverauto/serviceradar/releases).
In **Assets**, download the SPK and its `.sha256` file. Use a checksum tool
on your workstation to compare the SPK's SHA256 digest with the value in
that file. Stop if they differ. Package Center only needs the SPK.

### Verify the publisher signature

To authenticate the download, check the signed list of release checksums.
You can also use a package your administrator has verified. For the
command-line check below, put these four files from the same release in
an empty directory on your workstation.

- `ServiceRadar-<version>-0001.spk` and `ServiceRadar-<version>-0001.spk.sha256`
- `SHA256SUMS` and `SHA256SUMS.sigstore.json`

Use the version without the leading `v`. If the release has no SPK, as
with v1.16.8, substitute `serviceradar-compose-<version>.tar.gz` and its
`.tar.gz.sha256` file for the first pair. Only use releases that provide
the signed checksums.

Edit the first line below to name the exact download. For v1.16.8, use
`asset=serviceradar-compose-1.16.8.tar.gz`. In the download directory, run
[Cosign](https://docs.sigstore.dev/cosign/system_config/installation/) 3+
and `sha256sum` to verify the release signature and match both checksums.

```sh
asset='ServiceRadar-<version>-0001.spk'
cosign verify-blob \
  --key https://raw.githubusercontent.com/carverauto/serviceradar/staging/docs/cosign.pub \
  --bundle SHA256SUMS.sigstore.json SHA256SUMS &&
  line=$(sha256sum "$asset") &&
  grep -Fxq "$line" SHA256SUMS &&
  test "$line" = "$(cat "$asset.sha256")" &&
  printf 'Verified %s\n' "$asset"
```

Stop unless the last line says `Verified` followed by the exact filename.
The release signature covers `SHA256SUMS`, which lists the digest of the
downloaded SPK or Compose archive. For a local build such as v1.16.8, only
the input archive is covered. The locally generated sidecar checks the
integrity of your build. A sidecar alone cannot verify the publisher.
For a verified SPK, continue with [Install and test](#install-and-test)
or [Private packages](#private-packages) as appropriate.

## Build

Build for a stable release without an SPK or to customize the package.
DSM requires a numeric version, so prerelease suffixes are unsupported.
[Verify the Compose archive](#verify-a-download) first. Use a source checkout
at the matching release tag that includes the Synology builder. Put the
archive and its `.sha256` file in the checkout root and run Bazel there.
Omit `--config=remote` if you do not use the project's remote build service.

```sh
bazel run --config=remote --platforms=@platforms//host //build/packaging/synology:spk -- \
  "$PWD/serviceradar-compose-$(cat VERSION).tar.gz" --revision 1 &&
  sha256sum -c "ServiceRadar-$(cat VERSION)-0001.spk.sha256"
```

The builder writes the SPK and a SHA256 sidecar beside the archive. Use
a higher revision when rebuilding for the same application version.
Check the builder in your checkout. If it supports `--private-web`, the
command above creates a Web Station portal for a fresh evaluation with the
bundled agent. Add `--private-web` when upgrading a private installation.
Older builders without this flag already produce
[private packages](#private-packages).

For native agents managed through **Settings > Agents > Releases**, the
builder fills in missing settings even when packaging older Compose archives.
Web-ng verifies release manifests with the public key embedded in ServiceRadar
agents. The gateway uses its own client certificate to retrieve mirrored
artifacts from DataService over mTLS. The build rejects conflicting settings
or a missing read-only gateway certificate mount. Release verification alone
leaves the Docker agent, enrollment and published ports unchanged.

## Data and uninstall

This trial requires a fresh install. It does not migrate Docker volumes
from earlier trials. Do not install it over a named-volume deployment.
The package keeps private state under `/var/packages/ServiceRadar/var/data`
on its installation volume. Individual containers receive only the bind
mounts they need. Stop the package before taking a consistent backup and
preserve file ownership, permissions and hidden files, including the
`.agent-mode` marker and the `.web-portal` directory on HTTPS installs.
Storage without `.web-portal` is treated as private.

Uninstall keeps data by default. Missing or conflicting wizard selections
also keep data. Keep the same agent and web access modes on upgrades or
reinstalls. Reinstall on the same volume and use the previous login even
though the install wizard asks for a password.
Upgrades and reinstalls reject conflicting or ambiguous storage. Older
data without `.agent-mode` is accepted only in bundled mode with the
`bootstrap`, `agent-data` and `agent-checkers` directories intact.
Switching modes requires a fresh installation.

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
directories. See [Data and uninstall](#data-and-uninstall) for retained
storage requirements. Keep the bundled
agent if you depend on its raw socket privileges for ICMP or traceroute.

1. Check that TCP 50052 and 50053 are free on `127.0.0.1` in addition to
   the web port. Install and start the stack first. Confirm Container
   Manager shows the gateway, with no `agent` service. Both ports bind to
   loopback. The [remote agent options](#optional-remote-agents) also
   publish TCP 50052 on the LAN. TCP 50053 stays local, so remote agents
   need separate connectivity for artifact delivery.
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
4. Follow the [companion rollout checks](companion.md#update-and-verify)
   to verify activation and both monitoring jobs after restart.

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

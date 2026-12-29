# Synology Package Center trial

This target wraps a trusted, checksummed ServiceRadar Compose release from
the same source version. It is for fresh installations on x86_64 DSM 7.2.1-69057+
with Container Manager 20.10.23-1432+. It does not migrate pre-existing
Compose projects or include optional Compose profiles.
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
   `127.0.0.1:18080`. Confirm the local agent connects. The trial publishes
   no remote ingestion or gateway ports by default.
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

## Optional remote agents

Use a matching Compose release that provisions a persistent enrollment signing
key through config-updater. For remote enrollment, the builder rejects archives
that lack this setup or override the key file with an inline setting, even
an empty one. It stops before writing the SPK. Local-only builds skip this check.

For a site-specific SPK, add both `--agent-host monitor.example.com` and
`--lan-ip 192.0.2.10` to the build command, substituting the DNS name and
private IPv4 address of the NAS. Use a distinct revision for that build.
The DNS name must resolve to that address from the agent host. In DSM,
configure a reverse proxy with a trusted HTTPS certificate on port 443
to HTTP on 127.0.0.1 port 18080. Preserve the Host header and enable
WebSockets. Restrict inbound access to intended clients. The site-specific
build accepts the configured HTTPS origin and the SSH tunnel at
`http://localhost:18080` or `http://127.0.0.1:18080`.

Use that HTTPS origin when creating an agent package. The remote agent
downloads its bundle over HTTPS and connects to the same DNS name on
TCP 50052 with mTLS, verifying the gateway certificate using the
agent-gateway.serviceradar identity bundled by the server. Test from a
second host. Confirm enrollment, configuration delivery and new telemetry
after startup. External enrollment has not yet been verified on DSM.
No other backend ports are published. External syslog, OTLP, flow and
trap ingestion are outside this trial. Flows require StarRocks.

## DSM compatibility

The 1.15.1 web image's default MDEx native library can crash on x86_64 CPUs without
AVX. The package mounts the same release's legacy CPU build read-only over
the library inside the web container. Bazel checks the upstream archive hash.
This workaround applies only to 1.15.1. Repeat the startup test on a non-AVX
system before supporting a new release. The internal syslog listeners
use TCP and UDP 1514 so the collector can run without privileged port access.

A successful DSM stop can still leave Dgraph and the collector with exit
code 137. Check the container exit states, database health, agent connection
and collector status after restarting. A reachable web page alone does not
prove graceful shutdown or data recovery. Keep independent backups.

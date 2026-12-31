# ServiceRadar Agent for DSM

This experimental x86-64 companion runs one native Linux agent under
[DSM's systemd user unit worker](https://help.synology.com/developer-guide/resource_acquisition/systemd_user_unit.html).
Use it with a [fresh native-mode stack](README.md#optional-native-agent-on-dsm).
The stack supplies the local mTLS gateway and stores the release artifacts.
The agent keeps its own enrollment and active executable across restarts.
The default Compose agent still updates with the Compose images.

## Build from a signed release

On a trusted build host, choose a stable release that includes the agent
manifest and detached signature. Run from the repository root. Use a new
output directory for each release.

```sh
version=$(cat VERSION)
out="$PWD/dsm-$version"
mkdir -m 700 "$out"
gh release download "v$version" --repo carverauto/serviceradar -D "$out" \
  -p "serviceradar-agent_${version}_linux_amd64.tar.gz" \
  -p serviceradar-agent-release-manifest.json \
  -p serviceradar-agent-release-manifest.sig
bazel run --config=remote -c opt --platforms=@platforms//host \
  //build/packaging/synology:companion -- \
  "$out/serviceradar-agent_${version}_linux_amd64.tar.gz" --revision 1
```

The builder verifies the manifest against the agent's embedded signing
public key, checks the archive SHA-256 and packages its Linux amd64
executable with the DSM supervisor. Keep the printed **Updater SHA-256**
and the SPK checksum from the trusted build host. The SPK itself is
unsigned. Use a trusted transfer, verify the checksum and leave DSM's
global trust settings unchanged. No enrollment or private key ships in
either SPK.

## Install the companion

1. Start the fresh native-mode ServiceRadar stack. Verify its health and
   confirm it has no bundled agent. Never install a second stack to test
   this package.
2. Check that both `/var/lib/serviceradar` and
   `/usr/local/bin/serviceradar-agent-updater` are absent, including
   dangling symlinks. Stop here if either path belongs to another install.
3. In Package Center, choose **Manual Install**, select
   `ServiceRadarAgent-<version>-0001.spk` and clear **Run after installation**.
   Complete the one-time host setup below before starting the service.

Published Linux agents have fixed runtime and updater paths. In an
administrator's root shell set `UPDATER_SHA256` to the trusted build's
updater digest. The following commands stage a regular root-owned helper
without setuid or setgid and link the package's private data directory.
They refuse to replace existing paths. Keep a record of these two paths
and the digest for removal.

```sh
(
  set -eu
  umask 077
  p=/var/packages/ServiceRadarAgent
  updater=/usr/local/bin/serviceradar-agent-updater
  runtime=/var/lib/serviceradar
  test -n "$UPDATER_SHA256"
  test ! -e "$runtime" && test ! -L "$runtime" || exit 1
  test ! -e "$updater" && test ! -L "$updater" || exit 1
  test ! -L "$p/var/private"
  test "$(stat -c '%u:%a' "$p/var/private")" = "$(id -u ServiceRadarAgent):700"
  tmp=$(mktemp /usr/local/bin/.serviceradar-updater.XXXXXX)
  trap 'unlink "$tmp"' EXIT
  cat "$p/target/bin/serviceradar-agent-updater" > "$tmp"
  printf '%s  %s\n' "$UPDATER_SHA256" "$tmp" | sha256sum -c -
  chmod 755 "$tmp"
  ln -T "$tmp" "$updater"
  ln -sT "$p/var/private" "$runtime"
)
```

The package account runs the helper. Never run it as root. A system
update that removes either path prevents startup. Inspect the remaining
path and its ownership before restoring only the missing one.

## Enroll once

Use the JavaScript `serviceradar-cli` authenticated to this stack with
permission to issue an agent package. The example uses an SSH tunnel to
the stack's loopback web port and requires jq and curl. Choose a unique
label. Keep the output in a new private directory. Fetch the bundle
once using the complete signed onboarding token.

```sh
(
  set -eu
  umask 077
  url=http://127.0.0.1:18080
  mkdir -m 700 agent-enrollment
  cd agent-enrollment
  serviceradar-cli edge package create --instance "$url" --label nas-example \
    --component-type agent --security-mode mtls --json > enrollment.json
  id=$(jq -er '.package.package_id' enrollment.json)
  jq -er '.onboarding_token | select(length > 0) | "X-ServiceRadar-Download-Token: " + .' enrollment.json > token.header
  curl --noproxy '*' --fail --silent --show-error -X POST -H @token.header \
    -H 'Accept: application/gzip' "$url/api/edge-packages/$id/bundle" -o bundle.tar.gz
)
```

Transfer the bundle privately to a directory accessible only to the
administrator on the NAS. In that directory, set `NAS_LAN_IPV4` to the
NAS address and run the following from the administrator's root shell.

```sh
sudo -u ServiceRadarAgent /usr/local/bin/serviceradar-agent-updater \
  configure --host-ip "$NAS_LAN_IPV4" < bundle.tar.gz
```

For an existing independent Workload Identity collector, append
`--snapshot /absolute/path/to/latest.json` to configure before redirecting
stdin. Grant the package user read access to the published snapshots and
traversal of their parent directories only. Keep Docker socket access and
collector management separate. The companion does not install a collector.

Use only the bundle fetched from your authenticated stack. The importer
checks the mTLS key pair and parses the CA bundle but cannot authenticate
the archive's source. It writes private configuration and refuses to replace
an existing enrollment. Remove temporary copies of the enrollment JSON, header and
bundle on both machines after successful import. Start **ServiceRadar
Agent** in Package Center. Confirm the new agent in ServiceRadar, record
its UID and assign [both monitoring workloads](README.md#optional-native-agent-on-dsm).

## Update and verify

1. Open the native agent's details and choose **Roll Out This Agent**.
   Under **Settings > Agents > Releases**, import a newer signed release
   with a Linux amd64 artifact and wait for it to appear as mirrored.
   Select **Use for Rollout** on that release. Check the selected version,
   the native UID under **Custom Agent IDs**, and the preview showing one
   selected and one compatible agent. Leave the bundled agent out. Check
   **Recent Rollouts** for an active rollout for this UID and version.
   If none exists, choose **Start Rollout** once. Open **Details** on
   the rollout and confirm a command was dispatched. Selecting the
   already active version can skip dispatch.
2. Wait for gateway confirmation and verify that the same UID reports
   the target version. On the NAS, check
   `readlink /var/lib/serviceradar/agent/current` and compare
   `sha256sum /proc/<agent-pid>/exe` with the executable extracted from
   the independently verified release archive. The archive and executable
   have different digests.
3. Check fresh host measurements and a new local job result. Stop and
   start the companion in Package Center. Confirm the same UID, executable
   and new results from both workloads. The separate collector should
   continue refreshing its snapshot during the stop.

The supervisor restores the previous executable if the candidate exits
three times without gateway confirmation or misses its activation deadline.
If the deadline passes during a retry delay, the supervisor skips the
retry and rolls back. A run of at least one minute resets the failure
count only for a confirmed release. Check the rollout error and active
version before retrying.

Repeated crashes without a pending release leave the package stopped.
Recover the gateway or repair the configuration and start it explicitly.
Stopping the companion in Package Center also stops automatic retries
until you start it again.

Keep the private directory intact. The seed initializes a new runtime
only. Upgrading the companion SPK preserves the active agent. If the
updater digest changes, stop the companion and have an administrator
verify and remove only the old helper as described under [Remove](#remove)
before upgrading. The install hooks reject a mismatched helper. Provision
the new helper with its new digest, leaving the runtime link in place,
before starting the companion.

## Remove

Stop the companion. Back up the private package data securely if needed
and revoke a retired enrollment in ServiceRadar. Remove only the two
administrator-created paths recorded during installation. Check that
`readlink /var/lib/serviceradar` exactly matches
`/var/packages/ServiceRadarAgent/var/private` before unlinking that
symlink. For the helper, verify it is a regular file, owned by root
with mode 0755, with the recorded SHA-256 before unlinking it. If
either check fails, stop and investigate. Never recursively remove the
runtime path. Uninstall **ServiceRadar Agent** in Package Center.
Manage the separate collector and the ServiceRadar stack independently.

## Supervised trial on an existing two-agent deployment

This procedure applies only to an authorized trial on an existing
two-agent stack that already runs a manual native host agent alongside
the bundled container agent. Keep fresh single-agent setup and enrollment
above separate; a clean single-agent deployment remains a separate,
unverified scenario.

1. Leave the existing ServiceRadar stack, its bundled container agent,
   and any independent Workload Identity collector running throughout the
   trial. Do not stop or reconfigure the stack, do not create a separate
   trial enrollment, and do not retire the existing host enrollment.
2. Back up the existing native host enrollment directory (configuration,
   mTLS certificates, private key, and any Workload Identity snapshot
   settings) in an administrator-only directory so the manual host agent
   can be restored unchanged on failure.
3. Install `ServiceRadarAgent-<version>-0001.spk` in Package Center with
   **Run after installation** cleared, and complete the verified helper
   and `/var/lib/serviceradar` mapping steps above (confirming neither
   path belongs to another installation first).
4. Stage the preserved host enrollment under
   `/var/packages/ServiceRadarAgent/var/private/config` (matching the
   layout required by the companion startup guard and supervisor), owned
   by `ServiceRadarAgent` with `0700` directories and `0600` private
   files:
   - Place the configuration at
     `/var/packages/ServiceRadarAgent/var/private/config/agent.json`,
     keeping the existing `agent_id`, `host_ip`, and mTLS gateway
     identity (`gateway_security.mode: "mtls"`, `role: "agent"`,
     `server_name: "agent-gateway.serviceradar"`), with `gateway_addr`
     pointing at the existing gateway's reachable control endpoint and
     `logging` set to `{"level": "info", "output": "stdout"}`.
     Check [gateway reachability](#gateway-reachability-on-a-bundled-stack)
     while staging `gateway_addr`, and leave **ServiceRadar Agent**
     stopped until step 5.
   - Copy the existing mTLS PEM files into
     `/var/packages/ServiceRadarAgent/var/private/config/certs/`
     (`component.pem`, `component-key.pem`, `ca-chain.pem`) and update
     `gateway_security.cert_dir` to
     `/var/packages/ServiceRadarAgent/var/private/config/certs` with
     `gateway_security.tls` referencing those filenames (`ca_file`,
     `client_ca_file`, `cert_file`, `key_file`).
   - Create `/var/packages/ServiceRadarAgent/var/private/config/checkers`
     and `/var/packages/ServiceRadarAgent/var/private/config/edge-records`,
     and set `checkers_dir` to
     `/var/packages/ServiceRadarAgent/var/private/config/checkers` and
     `edge_record_sender.spool_dir` to
     `/var/packages/ServiceRadarAgent/var/private/config/edge-records`.
   - In the staged copy of `agent.json`, check `bumblebee` and
     `endpoint_inventory` for paths owned by the old service account.
     Remove obsolete `profile_path`, `tmp_dir` and `spool_path` overrides,
     plus stale `bumblebee.catalog_path`, `endpoint_inventory.cache_dir`
     and `endpoint_inventory.config_path`. If a section contains only
     stale paths, remove that section. Preserve intentional settings.
     If a separate inventory config is required, copy it into private
     storage and update its paths and `config_path`. The default runtime
     profiles use the package's `/var/lib/serviceradar` mapping. Leave
     the original enrollment and its permissions intact.
   - If the host uses an independent Workload Identity collector, write
     its absolute snapshot path to
     `/var/packages/ServiceRadarAgent/var/private/config/checkers/workload-identity-snapshot.path`
     (mode `0600`). Verify that `ServiceRadarAgent` can already traverse
     the parent directories and read the published snapshots. If access
     is missing, stop the trial before switching agents. Leave account
     permissions unchanged.
5. Stop the manually started native host agent and verify the process
   has exited before starting **ServiceRadar Agent** in Package Center.
   Never run the manual process and the supervised companion concurrently
   against the same enrollment.
6. Confirm the supervised companion reconnects under the existing host
   agent UID with its existing monitoring assignments intact, while the
   bundled container agent and independent collector keep running. On
   Agent Details, wait for a new acknowledgment under **Config Apply**.
   Verify **healthy** and check that both `bumblebee` and
   `endpoint_inventory` show **ok**.
   A connected agent can still fail to write either runtime profile,
   even when collection is disabled.
7. Follow [Update and verify](#update-and-verify) for the existing
   native host agent UID only.
8. If startup, reconnection, or confirmation fails under the existing
   enrollment, stop **ServiceRadar Agent** in Package Center, confirm no
   supervised agent process remains running, and restore and restart the
   previous manual native host agent from the preserved enrollment before
   investigating.

### Gateway reachability on a bundled stack

Only a fresh [native-mode stack](README.md#optional-native-agent-on-dsm)
publishes both gateway ports on loopback by default. The bundled stack's
web listener does not provide agent connectivity. The native agent needs
the gateway's control port (TCP 50052) and release download port (TCP
50053) on the same host. Publishing only the control port can leave a
connected agent unable to download a release.

If the trial uses the gateway's Docker bridge address, check it in
Container Manager during initial staging and after any project
recreation. The address can change. Verify the current `agent-gateway`
service belongs to the intended project and both ports are reachable
from DSM with the enrolled TLS identity. Keep the certificate files and
`gateway_security.server_name` unchanged.

- **During initial staging (step 4):** Update only `gateway_addr` in the
  staged `/var/packages/ServiceRadarAgent/var/private/config/agent.json`.
  Do not start **ServiceRadar Agent** yet; finish step 4 and continue to
  step 5 to stop the manual native host agent and verify it has exited
  before starting the companion.
- **After migration (companion already supervised):** If the address
  changed, stop only **ServiceRadar Agent**, update only `gateway_addr`
  in its private `config/agent.json`, and start it again, leaving the
  bundled stack, bundled container agent, and any independent collector
  running.

After the supervised companion starts, verify a fresh heartbeat,
configuration acknowledgment, and local job result under the same UID
before attempting a rollout.

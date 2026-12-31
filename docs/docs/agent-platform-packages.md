# Agent platform packages

The official release publishes installation packages for Linux amd64, Linux
arm64, and Apple Silicon Macs. Linux packages include the agent, package-owned
updater, and enrollment CLI. The macOS installer uses the existing launchd layout.

| Host | Installer | Managed agent updates |
| --- | --- | --- |
| Debian-based Linux, amd64 | `serviceradar-agent_<version>_amd64.deb` | Supported |
| Debian-based Linux, arm64 | `serviceradar-agent_<version>_arm64.deb` | Supported |
| Red Hat-based Linux, x86_64 | Agent `.x86_64.rpm` | Supported |
| Red Hat-based Linux, aarch64 | Agent `.aarch64.rpm` | Supported |
| macOS, Apple Silicon | `serviceradar-agent_<version>_darwin_arm64.pkg` | Install a newer signed package |

The macOS installer is a standalone release asset. It does not install the Linux
managed-updater layout and is not advertised as a selectable managed runtime.
Native add-ons have their own supported platform lists; an ARM64 agent package
does not imply every add-on supports that host.

Standalone Linux release packages are limited to `serviceradar-agent` and
`serviceradar-cli` (`RELEASE_PACKAGES = ["agent", "cli"]`). The standalone
`serviceradar-nats` `.deb`/`.rpm` package is retired from release artifacts;
deploy edge NATS leaf nodes as the `nats-leaf` native add-on
(`serviceradar-addon-nats-leaf`) via [Native Add-ons](./native-addons.md). To
migrate an existing `serviceradar-nats.service` host, follow the
[Edge NATS Leaf Migration Runbook](https://github.com/carverauto/serviceradar/blob/staging/docs/nats-leaf-addon-migration-runbook.md).

## Verify a downloaded package

Releases published after v1.5.2 include a SHA256 checksum for every installer.
Each `.deb`, `.rpm`, `.pkg`, `.msi` and agent runtime `.tar.gz` has a sidecar
asset named `<package name>.sha256`, and one `SHA256SUMS` asset lists them all.
The release job computes these from the files it uploads.

Download the sidecar into the same directory as the package and check it:

```console
sha256sum -c serviceradar-agent_<version>_arm64.deb.sha256
```

On macOS, use `shasum -a 256 -c` with the same file. To check several
downloads at once, use the release-wide list:

```console
sha256sum -c --ignore-missing SHA256SUMS
```

On Windows, compare the digest in the sidecar with the output of:

```console
Get-FileHash .\serviceradar-agent_<version>_windows_amd64.msi -Algorithm SHA256
```

The `serviceradar-ansible` agent role does this by itself when it discovers a
release: it finds the sidecar and gives its URL to `get_url` as the package
checksum. For v1.5.2 and earlier releases, which have no sidecar, pin the
package with `serviceradar_agent_package_url`,
`serviceradar_agent_package_sha256` and `serviceradar_version`.

A checksum alone shows that the download matches the file beside it on the
release page. To confirm that the checksums come from the ServiceRadar release
job, verify the signature on `SHA256SUMS` first. It is signed with the same
Cosign key as the container images. Download `SHA256SUMS`,
`SHA256SUMS.sigstore.json` and
[`cosign.pub`](https://github.com/carverauto/serviceradar/blob/staging/docs/cosign.pub),
then run [Cosign](https://docs.sigstore.dev/cosign/system_config/installation/)
3.0 or later:

```console
cosign verify-blob --key cosign.pub --bundle SHA256SUMS.sigstore.json SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
```

The first command must print `Verified OK`. The second checks every package in
the current directory against the signed list. The `.sha256` sidecars carry the
same lines and are not signed separately.

## Install on a Raspberry Pi

Use a 64-bit operating system. On Debian-based distributions, check userspace
architecture before downloading the package:

```console
dpkg --print-architecture
```

The result must be `arm64`. An `armhf` installation cannot use this package,
even when the Raspberry Pi hardware supports 64-bit execution.

Install the downloaded package using APT so its declared dependencies are resolved:

```console
sudo apt install ./serviceradar-agent_<version>_arm64.deb
```

For a Red Hat-based ARM64 installation, use the `.aarch64.rpm` package:

```console
sudo dnf install ./serviceradar-agent-<version>-<release>.aarch64.rpm
```

Complete the normal [agent onboarding](./edge-agent-onboarding.md) process for a
new host. Installing a package does not provide enrollment credentials. Inspect
service status and logs after enrollment:

```console
systemctl status serviceradar-agent --no-pager
journalctl -u serviceradar-agent -n 50 --no-pager
```

Package upgrades preserve an existing managed runtime selection. The installed
seed binary's version can be checked without starting the launcher:

```console
/usr/local/lib/serviceradar/agent/serviceradar-agent-seed --version
```

## Install on macOS

Use the `.pkg` for Apple Silicon. Release packaging signs the agent with a
Developer ID Application identity, signs the installer with a Developer ID
Installer identity, submits it to Apple's notarization service, and staples the
accepted notarization ticket. The signed installer is included only when every
one of those checks succeeds.

Check the downloaded installer before installing it:

```console
pkgutil --check-signature ./serviceradar-agent_<version>_darwin_arm64.pkg
xcrun stapler validate ./serviceradar-agent_<version>_darwin_arm64.pkg
sudo installer -pkg ./serviceradar-agent_<version>_darwin_arm64.pkg -target /
```

The installer retains the existing launchd service and configuration layout.
Configure enrollment before expecting the agent to connect to ServiceRadar.
Apply subsequent macOS versions by installing their signed packages.

Apple installer signatures and the ServiceRadar Ed25519 agent manifest serve
different purposes. Apple validates the macOS installation package. ServiceRadar
uses its signed manifest to authenticate Linux managed-runtime updates. See
[agent release management](./agent-release-management.md) for importing those
runtime releases and rolling them out to an enrolled fleet.

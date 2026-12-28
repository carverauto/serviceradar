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

The install scripts have been checked in isolation on DSM. A fresh install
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
   no remote ingestion or gateway ports.
4. Stop the package in Package Center. Verify the project stops and the URL
   becomes unreachable. Start it again and verify the same login and data.
   Back up named volumes before upgrades or removal. Do not use uninstall as
   a restart mechanism. Upgrade and restore support are still under test.

The [install wizard](https://help.synology.com/developer-guide/synology_package/wizard/WIZARD_UIFILES_v2.html)
runs only on a fresh installation. An unattended fresh install without wizard
values fails. On first start, config-updater transfers the password from
private package storage to the existing administrator volume and removes the
staging copy. It suppresses credential output. Restarting or upgrading keeps
the existing login. To change it, sign in and change your password in the
application. Upgrading cannot erase old container logs from earlier trials.

The package uses the [DSM Docker Project worker](https://help.synology.com/developer-guide/resource_acquisition/docker-project.html).
The package account checks `/health/ready` over loopback without direct Docker
access. A login redirect alone does not confirm database readiness.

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

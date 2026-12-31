## 1. Build and release

- [ ] 1.1 Inventory default services, image architectures, mounts, writable paths and published ports. Establish minimum tested Compose and host versions.
- [ ] 1.2 Generate a versioned archive from the canonical Compose stack and tracked runtime inputs. Pin release images, remove local builds and separate operator settings.
- [ ] 1.3 Provide configurable web and conflicting collector ports. Keep source checkout defaults and internal bindings intact.
- [ ] 1.4 Validate a clean extraction with Compose config and pull. Reject missing files, build contexts, floating application tags and unexpected archive members.
- [ ] 1.5 Attach the validated archive and checksum to release automation and verify downloaded contents against the checksum.

## 2. Installation and lifecycle

- [ ] 2.1 Document checksum verification, prerequisites, storage, port checks, startup, initial login, health checks, backups, upgrade and restore.
- [ ] 2.2 Exercise Unraid with occupied management ports and persistent project storage.
- [ ] 2.3 Verify mount permissions for the DSM project's bind mounts.
- [ ] 2.4 Exercise Proxmox VE in a Linux VM and verify guest reboot and network reachability.
- [ ] 2.5 On each advertised target, verify login, agent connectivity, retained synthetic inventory and credentials after restart, upgrade and backup restore. Publish the tested matrix and link the guides from the quick start.

## 3. Synology package

- [x] 3.1 Build an SPK from a verified release archive with Container Manager project metadata.
- [ ] 3.2 Verify installation, start, stop, restart and data retention on DSM.
- [ ] 3.3 Validate upgrades and backup restore before claiming platform support.
- [ ] 3.4 Verify the fresh-install wizard and sign in with the chosen password on DSM.
- [x] 3.5 Verify a DSM-supported cleanup mechanism without granting Docker access to package scripts or containers.
- [x] 3.6 Add the optional uninstall choice and tests for default retention, explicit deletion, upgrades and failed staging.
- [ ] 3.6.1 Cover cancellation, ownership checks and incomplete cleanup.
- [ ] 3.7 Exercise both choices in Package Center with synthetic data, verify unrelated files survive, and test sign-in after reinstall.
- [ ] 3.8 Verify HTTPS enrollment, mTLS check-in, configuration and newly ingested telemetry from a separate agent host.
- [x] 3.9 Build the default x86_64 SPK for stable releases and cover it with the signed checksums and a sidecar.
- [x] 3.10 Verify stable draft completeness, failure cases and unchanged prerelease behavior with synthetic inputs.
- [x] 3.11 Document package selection, verification and the evaluation login path.
- [x] 3.12 Add HTTPS portal registration and browser launch for fresh DSM evaluations. Preserve private and custom modes.
- [x] 3.13 Test launch metadata, proxy headers, WebSockets, isolation, conflicts and lifecycle behavior.
- [x] 3.14 Document DSM installation, browser sign-in, certificate and firewall prerequisites, and the older package fallback.

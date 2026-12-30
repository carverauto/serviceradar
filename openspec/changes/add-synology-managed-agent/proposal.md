# Change: Manage a native Synology agent through Agent Releases

## Why

The Synology stack ships a container agent whose lifetime and binary belong to
Compose. A second, manually launched host agent can collect NAS metrics, but
has no supervisor to restart it after a signed release switch. Operators need
a single agent they can update from Settings > Agents > Releases.

## What Changes

- Package a supervised native Linux amd64 agent for DSM 7.2.1+ with a verified
  seed, persistent private state and a non-privileged release helper.
- Offer a fresh-install stack option that uses the native agent in place of the
  bundled one. Preserve existing projects and the default installation.
- Reuse signed releases, gateway enrollment, artifact delivery, health reporting
  and rollback. Keep the optional Docker collector separate.

## Impact

- [Issue #590](https://github.com/carverauto/serviceradar/issues/590)
  covers the Synology distribution. [Issue #8111](https://github.com/carverauto/serviceradar/issues/8111)
  covers NAS monitoring.
- Affects agent-release-management, docker-compose-stack, native packaging
  and operator instructions. No new release API, signing format or image
  update mechanism. Existing container agents stay externally managed.

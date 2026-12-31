# Change: Package ServiceRadar for Unraid, Proxmox VE and Synology

## Why

[Issue #590](https://github.com/carverauto/serviceradar/issues/590) asks for
self-hosted installation packages. The current quick start requires a source
checkout. Copying docker-compose.yml alone misses bootstrap scripts, profile
files and bind mounts. The default Caddy ports can also conflict with a NAS
management interface.

## What Changes

- Publish one versioned Compose archive and checksum per release, for Unraid and a
  Linux VM on Proxmox VE. Wrap the same default stack in a native Synology
  SPK for manual Package Center installation with Container Manager.
- Give fresh DSM evaluations a browser login through an HTTPS Web Station
  portal. Keep the HTTP backend on loopback. Require neither SSH nor
  manual reverse proxy configuration for installation or normal use.
- Attach the default x86_64 evaluation SPK to stable GitHub releases. Cover
  it with the release checksums and signature. Keep custom listener builds,
  native-agent mode and the separate agent companion as manual builds.
- Generate the archive from the release tree. Pull prebuilt images and keep
  optional profiles disabled by default in the archive. Preserve source
  checkout defaults.
- Give standalone Compose users a stable project name, configurable host
  ports, persistent storage instructions and a tested upgrade and recovery
  procedure.
- Store DSM data in private package directories with service-specific bind mounts.
- Offer an optional permanent removal of ServiceRadar data during DSM uninstall.
  Keep data by default.

## Impact

- Extends docker-compose-stack. Touches Compose packaging, release automation
  and installation documentation. No new application API or storage backend.
- Excludes native NAS store submissions, VM images, LXC templates, hypervisor
  host modifications and offline distribution of container images.
- Support is limited to tested host, Compose and CPU combinations. Document
  unverified combinations separately.

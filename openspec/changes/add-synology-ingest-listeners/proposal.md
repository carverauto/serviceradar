# Opt in to specific NAS ingestion listeners

## Why

The local Synology package for [#590](https://github.com/carverauto/serviceradar/issues/590)
strips host ports. Operators need a way to send syslog, OTLP and SNMP traps
to the NAS without publishing the rest of the stack.

## What Changes

- Accept individual syslog, OTLP/gRPC and trap host ports at SPK build time
  with an explicit LAN IPv4 bind address. Keep all three off by default.
- Reuse the released collectors and their configuration. Scope the opt-in
  independently from remote enrollment. Do not expose any internal service.
- Document sender setup, protocol limits, port checks and synthetic verification.

## Impact

This changes packaging only. No updates to existing NAS projects, firewall
rules or default listeners. Flow collectors remain off without StarRocks.

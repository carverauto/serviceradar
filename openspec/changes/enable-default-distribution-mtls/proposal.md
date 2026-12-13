# Change: Enable Erlang distribution mTLS by default

## Why

The chart can enable mTLS for Erlang distribution, but an opt-in leaves
ordinary Helm installs and upgrades on plaintext TCP. The production Compose
stack already enables TLS for the three clustered releases. A release can
still start with plaintext if an explicitly configured TLS options file is
missing. Both deployment paths need to make mutual TLS the default.

## What Changes

- Enable mTLS automatically for Core, Web-NG, and Agent Gateway in Helm
  installs and upgrades, using the deployment's existing runtime CA and PEM
  credentials.
- **BREAKING** A Helm upgrade from plaintext restarts the three control-plane
  roles together. The first transition briefly interrupts the control plane
  while NATS and CNPG stay available. See the
  [cutover runbook](../../../docs/agent-runbooks.md#helm-installs-and-upgrades)
  for when the restart is required.
- Preserve the managed certificate-policy path and the production Compose
  stack's default TLS configuration. Fail startup when the required options
  file is missing, unreadable, or empty. Peers require valid credentials.
- Document how to recover or deliberately roll back a first transition.

## Impact

- Affected spec: ash-cluster.
- Affected code: Helm chart and upgrade hooks, production Compose contract,
  and Core, Agent Gateway, and Web-NG release startup configuration.

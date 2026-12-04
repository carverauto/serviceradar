# Default Erlang distribution mTLS

## Decisions

### Helm uses the existing runtime certificates

The default chart projects an OTP options file for each BEAM role, using the
current deployment CA and its Core, Web-NG, and Agent Gateway certificate
pairs. The packaged signed peer policy remains authoritative on deployments
that already use it. Chart settings must not replace that policy or silently
disable TLS. Fresh installs need no peer migration.

### Helm coordinates the first upgrade from TCP

Place a pre-upgrade hook after the hooks that need a running Core, including
flow stream bootstrap. The hook inspects only the release's Core, Web-NG,
and Agent Gateway workloads. If a legacy peer is present, record the scale
and stop all three roles. Wait for the old Pods, including terminating Pods,
to disappear before the normal upgrade applies the TLS templates and desired
replica counts. The hook skips the restart for a cohort it can identify as
encrypted from its workload configuration.
NATS, CNPG, collectors, existing credentials, and persistent volumes stay
available.

Use the chart's existing Kubernetes utility image and a hook-scoped service
account. Bind namespace-local read access required to inspect the target
workloads and Pods, and write access only to the three Deployment scale
subresources. Bound the wait, restore the recorded scale if the hook fails
before handover, and test that a retry can finish a partially applied
upgrade. An operator who intentionally rolls back to a plaintext chart
revision follows the same stop-and-wait barrier. Document the recovery path
after handover and verify the normal Helm command on supported versions.

### Compose starts encrypted or fails startup

The supported production Compose topology already gives each of the three
releases a role-specific options file, deployment CA, and certificate pair.
Keep that topology working across upgrades with existing Compose volumes.
Each release must fail startup when explicitly requested TLS options are
unavailable, and the TLS transport must reject peers with invalid credentials.
Use separate configuration for standalone development releases with no
inter-node cluster.

# Direct OTLP to an edge NATS leaf

The normal OTLP add-on path is the agent-to-gateway relay. It does not need a
NATS credential on the agent. Use this procedure only when an operator has
deliberately selected `output.backend = "jetstream"` for an add-on assigned to
an active, connected EdgeSite with a registered leaf URL.

New edge deployments run the leaf as the `nats-leaf` native add-on
(`serviceradar-addon-nats-leaf`), supervised by `serviceradar-agent`. The
standalone `serviceradar-nats` OS package is retired from release artifacts
(`RELEASE_PACKAGES = ["agent", "cli"]`). On hosts running the `nats-leaf`
add-on, config and direct-leaf identity updates are delivered over
`ControlStream` and live-reloaded via `SIGHUP` without running `setup.sh`. To
migrate an existing `serviceradar-nats.service` host, see the
[Edge NATS Leaf Migration Runbook](https://github.com/carverauto/serviceradar/blob/staging/docs/nats-leaf-addon-migration-runbook.md).

Direct access uses a short-lived certificate issued through the authenticated
agent gateway. The certificate and private key are encrypted in CNPG and are
materialized only in the running add-on. The base agent bundle never contains
these values or a NATS `.creds` file.

## Running the lifecycle commands

Issuing, activating, and revoking a direct-leaf identity are calls to
`ServiceRadar.Edge.DirectLeafAccessProvisioner` in the running core release.
Run them with the release's `rpc` command in the core container. The commands
below are for Kubernetes. With Docker Compose, replace
`kubectl -n <namespace> exec deploy/serviceradar-core -c core-elx --` with
`docker compose exec core-elx`.

Each command prints the assignment ID, direct-access status, generation,
expiry, and last error, or the error tuple if the call fails. It never prints
certificate or key material. A printed map does not by itself mean the call
succeeded: check the fields as described in each step, and stop on an error
tuple.

## Lifecycle

1. Select the EdgeSite in the add-on assignment and save the direct JetStream
   configuration. The assignment remains `pending`.
2. Issue the assignment identity:

   ```bash
   kubectl -n <namespace> exec deploy/serviceradar-core -c core-elx -- \
     /app/bin/serviceradar_core_elx rpc '
     ServiceRadar.Edge.DirectLeafAccessProvisioner.issue("<assignment-uuid>")
     |> case do
       {:ok, a} -> Map.take(a, [:id, :direct_access_status, :direct_access_generation, :direct_access_expires_at, :direct_access_error])
       error -> error
     end
     |> IO.inspect()'
   ```

   Issuance succeeded only if `direct_access_expires_at` is populated and
   `direct_access_error` is `"leaf_authorization_pending"`. If the expiry is
   `nil` or the error shows any other reason, no identity was issued: stop and
   fix the reported cause before continuing. The certificate is valid for 30
   days. Note the printed `direct_access_generation`; step 5 needs it.

3. For edge sites running the `nats-leaf` native add-on, reconcile/push the
   updated `nats-leaf` add-on assignment so `direct_leaf_identities` is
   delivered over `ControlStream` and live-reloaded via `SIGHUP`.
4. For legacy `serviceradar-nats.service` hosts only, download a fresh bundle
   from the EdgeSite admin page, install it with `setup.sh` (which validates
   and restarts `serviceradar-nats`), and verify the service is healthy before
   continuing. The generated `nats-leaf.conf` contains the assignment
   certificate identity and its exact OTEL publish, stream-management, and
   request/ack subject permissions. The bundle does not contain the add-on
   certificate or key.
5. Mark the exact issued generation ready:

   ```bash
   kubectl -n <namespace> exec deploy/serviceradar-core -c core-elx -- \
     /app/bin/serviceradar_core_elx rpc '
     ServiceRadar.Edge.DirectLeafAccessProvisioner.mark_ready("<assignment-uuid>", <generation>)
     |> case do
       {:ok, a} -> Map.take(a, [:id, :direct_access_status, :direct_access_generation, :direct_access_expires_at, :direct_access_error])
       error -> error
     end
     |> IO.inspect()'
   ```

   Only a matching `pending` generation with all encrypted identity fields can
   transition to `ready`. Confirm that `direct_access_status` is `:ready` and
   `direct_access_error` is `nil`. The next agent configuration poll can then receive
   the add-on-scoped mTLS material.

## Rotation and revocation

To rotate the identity, repeat steps 2 through 5. Use the generation returned
by the new issuance and reinstall the updated leaf bundle before marking it
ready. Even a failed reissue can clear the old identity and trigger a
revocation request.

To disable direct access, switch the assignment back to gateway relay or
revoke the identity:

```bash
kubectl -n <namespace> exec deploy/serviceradar-core -c core-elx -- \
  /app/bin/serviceradar_core_elx rpc '
  ServiceRadar.Edge.DirectLeafAccessProvisioner.revoke("<assignment-uuid>", reason: "direct output disabled")
  |> case do
    {:ok, a} -> Map.take(a, [:id, :direct_access_status, :direct_access_generation, :direct_access_expires_at, :direct_access_error])
    error -> error
  end
  |> IO.inspect()'
```

For this command, confirm that `direct_access_status` is `:revoked` and
`direct_access_expires_at` is `nil`. The `direct_access_error` field records
the supplied reason, `"direct output disabled"`. Gateway revocation is
best effort. Check the core logs for revocation warnings after rotation or
revocation. After disabling direct access, regenerate and reinstall the
EdgeSite bundle to remove the old certificate-CN authorization from the leaf.

The leaf's upstream account credentials remain a leaf-to-platform concern;
they are not delivered to the base agent or to the OTLP add-on.

From a source checkout, `mix serviceradar.edge.direct_leaf` wraps the same
three calls for development use.

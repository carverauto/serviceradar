---
sidebar_position: 80
---

# Object Store Retention

ServiceRadar stores durable internal artifacts in NATS JetStream Object Store. The current ServiceRadar-owned namespaces are:

- `agent-releases/<version>/...` for mirrored agent release artifacts stored through datasvc
- `plugins/<plugin_id>/<version>/<package_id>.wasm` for uploaded Wasm plugin packages when plugin storage uses the JetStream backend
- `dashboards/<dashboard_id>/<version>/<package_id>.wasm` for uploaded dashboard WASM packages

Retention is enabled by default. Agent release cleanup keeps one locally imported
release by default, plus any release referenced by active or paused rollouts and
non-terminal rollout targets.

## Helm Configuration

```yaml
objectStoreRetention:
  enabled: true
  dryRun: false
  cron: "0 3 * * *"
  agentReleaseKeepLatest: 1
  pluginOrphanGraceSeconds: 604800
  datasvcTimeoutMs: 30000
```

`cron` controls when cleanup runs, as a cron expression in UTC. The default is once daily at 03:00. web-ng does not start with an invalid expression and names the setting.

`agentReleaseKeepLatest` controls how many locally imported agent releases are always retained. The default is `1`, so importing an older release effectively replaces the previous unreferenced import in datasvc object storage. The retention planner also protects release artifacts referenced by active or paused rollouts and non-terminal rollout targets.

`pluginOrphanGraceSeconds` controls how old inactive plugin blobs must be before they are eligible for deletion. Staged and approved packages are protected, as are packages referenced by enabled assignments or target policies, including both packages of a running plugin rollout.

The release-management UI is intentionally bounded to the latest five published releases and the latest five agent releases discovered from the repository. See [Agent Release Management](./agent-release-management.md). The retention planner is the source of truth for artifact cleanup; the UI limit prevents old object-store history from looking like recommended rollout choices.

The plugin admin UI paginates installed plugin packages ten rows at a time. Object-store retention still protects staged, approved, assigned, and policy-referenced plugin blobs; operators should treat older unreferenced blobs as cleanup candidates rather than active package recommendations.

## Running Cleanup

Agent release artifact cleanup is handled by `ServiceRadar.ObjectStore.RetentionWorker` in the `maintenance` Oban queue. Plugin blob cleanup is handled by `ServiceRadarWebNG.Plugins.BlobRetentionWorker` in the `web_maintenance` queue. Dashboard package version cleanup is handled by `ServiceRadarWebNG.Dashboards.PackageRetentionWorker` in the `web_maintenance` queue; both web-ng workers require web-ng to process the `web_maintenance` queue.

web-ng schedules its two cleanup jobs itself. Earlier releases accepted the same settings but never ran these jobs on schedule, so the first run after an upgrade can find old packages of many months. To see what it would delete, start with a dry run (below).

Dashboard package retention is disabled by default. Enable it and tune it with environment variables:

| Variable | Default | Description |
| --- | --- | --- |
| `DASHBOARD_PACKAGE_RETENTION_ENABLED` | `false` | Set to `true` to run the cleanup on schedule |
| `DASHBOARD_PACKAGE_RETENTION_CRON` | `0 4 * * *` | Cron expression in UTC (daily at 04:00) |
| `DASHBOARD_PACKAGE_RETENTION_COUNT` | `2` | Versions to keep per dashboard_id |
| `DASHBOARD_PACKAGE_RETENTION_DRY_RUN` | `false` | Log deletions without executing them |

Enabled packages and packages referenced by a `DashboardInstance` are always protected. At least one version per dashboard is always kept even when all versions are disabled.

Manual dry-run enqueue from an attached IEx shell:

```elixir
ServiceRadar.ObjectStore.RetentionWorker.enqueue_manual(dry_run?: true)
ServiceRadarWebNG.Plugins.BlobRetentionWorker.enqueue_manual(dry_run?: true)
ServiceRadarWebNG.Dashboards.PackageRetentionWorker.enqueue_manual(dry_run?: true)
```

To preview cleanup before deleting anything, temporarily set `dryRun: true` (for object-store/plugin retention) or `DASHBOARD_PACKAGE_RETENTION_DRY_RUN=true` (for dashboard package retention) and inspect the summary logs:

```text
ObjectStoreRetention: release artifact cleanup completed scanned=... protected=... eligible=... deleted=0 dry_run=true
PluginBlobRetention: cleanup completed scanned=... protected=... eligible=... deleted=0 dry_run=true
DashboardPackageRetention completed scanned=... protected=... eligible=... deleted_blobs=0 deleted_records=0 dry_run=true
```

Set the flag back to `false` after the eligible counts look correct.

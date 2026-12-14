# Design: Space limit for the telemetry warehouse

## D1. The limit lowers the number of days

Retention already works by keeping the newest N daily partitions of each table.
The limit uses the same mechanism:

    days kept for a dataset = min(its retention setting, days that fit)

"Days that fit" is one number for all datasets. Datasets with a shorter setting
are not affected until the number drops below it. So the oldest data goes first,
whatever its kind.

It comes from one formula, which also gives the space needed (D5):

    size(N) = bytes of tables that cannot be deleted for space (D2)
              + for each dataset, the bytes of its newest min(N, its setting) days

A day that is stored counts with its stored size. A day before the dataset's
oldest stored day counts with the dataset's growth per day, the average size of
its last 7 full days. A dataset without data counts as 0.

The target is 90% of the limit. Days that fit is the largest N, from 7 to the
longest setting, for which size(N) is at most the target. It is 7 when not even
size(7) is. When size(longest setting) is at most the target, everything fits and
every dataset keeps its setting.

The growth of a dataset with fewer than 7 full days of data is unknown. While a
day that is not stored needs it, days that fit and space needed are shown as
unknown, and deletion uses stored sizes only: days that are not stored count as 0.
So a warehouse whose stored data is within the target loses nothing.

Example: the limit is 450 GB, flows, logs and metrics are set to 365 days,
process attribution to 30. 120 days fit. Flows, logs and metrics keep 120 days,
process attribution keeps 30.

The setting itself is never changed. When the limit is raised or less data
arrives, more days are kept again, up to the setting: 200 days can fit while only
120 are stored. Deleted data does not come back.

## D2. What counts

Sizes come from `information_schema.partitions_meta`, which the schema migrator
already reads, for every table and materialized view in the warehouse database.

| Data | Counts | Can be deleted for space |
| --- | --- | --- |
| Datasets on the retention page | yes | yes, oldest days |
| Their hourly summaries | yes, with their dataset | not directly; their daily partitions follow their base tables |
| Other tables, such as exposure facts | yes | no |

If any size is missing or unreadable, the days that fit are not recalculated and
the last known number stays. Nothing is deleted on a guess. After an hour without
sizes, the page and an event say so.

Object storage can hold more than these sizes say: files of deleted partitions
and of older versions are removed later. How much and how long is measured before
the 90% is settled (task 1.1).

## D3. How it runs

The retention applier recalculates every 15 minutes on one core node. When the
number of days that fit changes the days kept of a dataset, it applies the new
partition count as it does for a changed setting, with the same retries and
status.

- **Lower bound.** At least 7 days of each dataset are kept, or its setting if
  shorter. If 7 days do not fit, nothing more is deleted and an event reports
  that the limit is exceeded. A limit that is far too small must not empty the
  dashboards.
- **Telemetry is never refused.** Writing goes on when the limit is exceeded.

Correlation and other jobs read the days that are really kept, not the setting.

## D4. Where the limit comes from

**Settings.** Data retention gets one field, "Space limit", empty by default, in
GB. Changing it needs `settings.data_retention.manage`. Before saving, the page
shows how many days fit and which data would be deleted, and asks for
confirmation when that is any.

**Storage entitlement.** On a managed installation, `consumers.warehouse`
applies, with the same rules as `consumers.recordings`. The page shows the limit
read-only.

- `allocation_bytes` is the limit. With metered overage, `overage.cap_bytes` is.
- `pending` is shown before it applies and takes effect at its `effective_at`. A
  pending allocation below the metered cap then becomes the limit.
- `retention.max_days` caps the settings. The stored setting is kept, and the
  smaller of the two counts as the retention setting everywhere in this design.
- `capacity_policy` has to be `reap_oldest`. An enabled warehouse part with
  `stop_archiving` is refused: stopping would drop telemetry.
- `enabled: false`, or no warehouse part, means no limit.

An entitlement is applied as a whole or refused as a whole, as today. The sender
uses the existing `storage_entitlement` chart capability with the first version
that applies the warehouse part.

## D5. What is reported

| Figure | Page | Prometheus | Storage usage report |
| --- | --- | --- | --- |
| Limit and space used | yes | yes | yes |
| Growth per day, average of the last 7 full days | yes | yes | yes |
| Days kept, oldest day | per dataset | yes | shortest and longest |
| Days that fit | yes | yes | yes |
| Retention wanted | per dataset | no | longest |
| Space needed for the wanted retention | yes | yes | yes |

Space needed is size(longest setting) / 0.9, with size from D1. It is at most the
limit exactly when everything fits. When it is unknown, it is not shown as 0.

The 15 minute job stores these figures in one row per UTC day, so the row ends up
with the last reading of that day. A run with missing sizes does not write it.
The storage usage report reads the row. A day without a row is unknown and is
never filled from today's numbers.

Events: "fewer days fit than wanted", when it begins and when it ends; "telemetry
deleted for space", once when it begins; "space limit exceeded", when 7 days do
not fit.

## Rejected

- **A limit per dataset.** Ten limits to balance by hand. Days per dataset
  already say what matters most.
- **Deleting partitions directly.** A second deletion path beside the applier,
  and late data would create the partitions again.
- **Stopping writes when full.** It would lose the newest data to keep the
  oldest.

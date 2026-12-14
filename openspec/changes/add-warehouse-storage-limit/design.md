# Design: Space limit for the telemetry warehouse

## D1. The limit lowers the number of days

Retention already works by keeping the newest N daily partitions of each table.
The limit uses the same mechanism:

    a dataset keeps min(its retention setting, days to keep)

"Days to keep" is one number for all datasets, so the oldest data goes first,
whatever its kind. Days are UTC calendar days, counted back from today.

**Deletion** uses stored sizes only. The target is 90% of the limit. Days to keep
is the largest N, from 7 to the longest setting, for which this sum is at most the
target:

    bytes of tables that cannot be deleted for space (D2)
    + for each dataset, its stored days among the newest min(N, its setting) days

When everything stored fits, it is the longest setting. When not even 7 days fit,
it is 7.

Example: the limit is 450 GB, flows, logs and metrics are set to 365 days,
process attribution to 30. The newest 120 days fit. Flows, logs and metrics keep
120 days, process attribution keeps 30.

**The forecast** is for display and for one event (D5). It never deletes anything.
It uses the same sum, but a day before the oldest stored day of a dataset counts
with the dataset's daily growth. "Days that fit" is the largest N from 7 to the
longest setting for which that sum is at most the target, or 7 when there is none.
"Space needed" is the sum for the longest setting, divided by 0.9.

Daily growth is the bytes of the last 7 full days divided by 7. Days without data
count as 0. When the oldest stored day of a dataset is more recent than that, only
the full days since then count. A dataset without a full day of data has growth 0.
Only a warehouse without one full day has no forecast.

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

If any size is missing or unreadable, days to keep is not recalculated and the
last number stays. Nothing is deleted on a guess. After an hour without sizes,
the page and an event say so.

Object storage can hold more than these sizes say: files of deleted partitions
and of older versions are removed later. How much and how long is measured before
the 90% is settled (task 1.1).

## D3. How it runs

The retention applier recalculates days to keep every 15 minutes on one core node.
It applies a changed partition count as it does for a changed setting, with the
same floors, retries and status.

StarRocks counts existing partitions, not calendar days, and a day without data
has no partition. When a dataset has partitions older than the days it keeps, the
applier sets the number of existing partitions inside those days. Otherwise it
sets the number of days, so that a new day does not push out an old one.

- **Lower bound.** At least 7 days of each dataset are kept, or its setting if
  shorter. If 7 days of stored data do not fit, nothing more is deleted and an
  event reports that the limit is exceeded. A limit that is far too small must
  not empty the dashboards.
- **Telemetry is never refused.** Writing goes on when the limit is exceeded.

Correlation and other jobs read how many days are really stored, not the setting.

## D4. Where the limit comes from

**Settings.** Data retention gets one field, "Space limit", empty by default, in
GB. Changing it needs `settings.data_retention.manage`. Before saving, the page
shows the days to keep and which data would be deleted, and asks for confirmation
when that is any.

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
| Daily growth | yes | yes | yes |
| Days stored, oldest day | per dataset | yes | shortest and longest |
| Days that fit | yes | yes | yes |
| Retention wanted | per dataset | no | longest |
| Space needed for the wanted retention | yes | yes | yes |

Daily growth, days that fit and space needed are the forecast of D1. Without a
forecast they are unknown, not 0.

The 15 minute job stores these figures in one row per UTC day, so the row ends up
with the last reading of that day. A run with missing sizes does not write it.
The storage usage report reads the row. A day without a row is unknown and is
never filled from today's numbers.

Events:

- "Fewer days fit than wanted", when it begins and when it ends. It holds while
  days that fit or days to keep is below a setting.
- "Telemetry deleted for space", once, at the first deletion in such a period.
- "Space limit exceeded", when 7 days of stored data do not fit.

## Rejected

- **A limit per dataset.** Ten limits to balance by hand. Days per dataset
  already say what matters most.
- **Deleting partitions directly.** A second deletion path beside the applier,
  and late data would create the partitions again.
- **Stopping writes when full.** It would lose the newest data to keep the
  oldest.

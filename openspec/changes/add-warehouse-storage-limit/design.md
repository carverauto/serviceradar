# Design: Space limit for the telemetry warehouse

## D1. The limit lowers the number of days

Telemetry is stored in daily partitions. With a limit:

    kept days of a dataset for N = max(min(its retention setting, N), its floor)

A dataset keeps its kept days for N = days to keep. Its floor is the existing
`Retention.min_partitions`: 2 for process attribution, because correlation looks
across midnight, and 1 for every other dataset.

"Days to keep" is one number for all datasets, so the oldest data goes first,
whatever its kind. Days are UTC calendar days, counted back from today.

**Deletion** uses stored sizes only. The target is 90% of the limit. Days to keep
is the largest N, from the lower bound to the longest setting, for which this sum
is at most the target:

    bytes of tables that cannot be deleted for space (D2)
    + for each dataset, its stored days among its kept days for N

The lower bound is min(7, longest setting). When not even the lower bound fits,
days to keep is the lower bound.

Example: the limit is 450 GB, flows, logs and metrics are set to 365 days,
process attribution to 30. The newest 120 days fit. Flows, logs and metrics keep
120 days, process attribution keeps 30.

**The forecast** is for display and for one event (D5). It never deletes anything.
It uses the same sum, and adds the dataset's daily growth for each of its kept days
for N that is before its oldest stored day. "Days that fit" is the largest N, from
0 to the longest setting, for which that sum is at most the target, or 0 when there
is none. It has no lower bound, because it deletes nothing.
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

If any size is missing or unreadable, days to keep is not recalculated and nothing
is deleted for space. After an hour without sizes, the page and an event say so.

Object storage can hold more than these sizes say. Dropped partitions go through
the StarRocks recycle bin like any other dropped partition, so their space is
returned after its normal delay. Files of older versions are removed later too.
How much and how long is measured before the 90% is settled (task 1.1).

## D3. How it runs

The space limit does not use `partition_live_number`. The retention applier sets
it, as today, from each dataset's own setting. The only change is that it uses
min(stored setting, `retention.max_days`) (D4), and runs when that value changes,
also when a pending `max_days` takes effect.

A job on one core node calculates days to keep every 15 minutes. While all stored
bytes together (D2) are above the target, it drops the daily partitions of each
dataset that lie completely before the first of its kept days (D1):

- by name, with `ALTER TABLE ... DROP PARTITION`, for each table of the dataset;
- only after every size was read;
- only after checking once more that the end of the partition is not after the
  start of that first day.

This includes partitions older than the kept days that `partition_live_number` still
keeps, because it counts partitions, not days. At or below the target, they are
left to the setting.

Data that arrives in between cannot cause a newer day to be deleted. A failed drop
is tried again in the next run. Raising the limit needs no change to a table.

- **Lower bound.** At least 7 days of each dataset are kept, or its setting if
  shorter, but never less than its floor (D1). If the lower bound of D1 does not
  fit, nothing more is deleted and an event reports that the limit is exceeded. A
  limit that is far too small must not empty the dashboards.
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
- "Space limit exceeded", when the stored data of the lower bound does not fit.

## Rejected

- **A limit per dataset.** Ten limits to balance by hand. Days per dataset
  already say what matters most.
- **Lowering `partition_live_number`.** It counts existing partitions, not days. A
  dataset with days without data could lose a day that should be kept as soon as
  a new day arrives.
- **Stopping writes when full.** It would lose the newest data to keep the
  oldest.

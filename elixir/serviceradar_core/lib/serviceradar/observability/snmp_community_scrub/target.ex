defmodule ServiceRadar.Observability.SnmpCommunityScrub.Target do
  @moduledoc """
  A table whose stored rows can hold an SNMP community, and how its rows are
  read and written.

  `time` is the column a table is partitioned by; such a table is read one hour
  at a time. `columns` lists every column that can hold the community. `copies?`
  marks a table whose rows can repeat the text of a trap that another row holds.
  `origin` is a column that says where a row comes from, and `created` tells the
  rows that an earlier release can have written from newer ones. `route` is the column with
  the notification route whose template made the deduplication key.

  A trap's attributes identify the community in copied text. The worker sweeps
  for copies before removing that evidence, including when a warehouse event
  follows its source log in the scan order.

  The records of the actions that a trap started repeat its text. Some of their
  columns hold values that are still used: the inputs of an action, which an agent
  receives, and the metadata of an event handler. In these columns (`used`), the
  worker masks traps and alert group keys but preserves unrelated credentials.
  A matching custom message identifies a copy only in a rendered field. An
  operator argument stays an argument even if it contains a nested `message`
  field with the same text.

  The group key of an incident is redacted in the alert and in the deduplication
  key of its deliveries. Both change in the same way, so the incident is still
  known as notified. The two tables follow each other to keep the time between
  the two changes short.

  Pending alert inputs and rule state are checked but never rewritten. Their
  values preserve real rule matching, grouping, cadence and recovery until the
  evaluator drains or retires them, while persisted outputs are masked. Any
  remaining copy prevents a clean result until it has been drained or retired.

  Not listed, because nothing is gained or the row must not change:

    * rows that expire by themselves: agent commands (2 days) and finished
      background jobs (7 days);
    * what an operator wrote: rules, routes, silences, saved queries and
      dashboards, and the history of their changes.
  """

  alias ServiceRadar.Observability.SnmpCommunityScrub.Postgres
  alias ServiceRadar.Observability.SnmpCommunityScrub.Warehouse

  @enforce_keys [:name, :store, :table, :columns]
  defstruct [
    :name,
    :store,
    :table,
    :time,
    :columns,
    :origin,
    :created,
    :route,
    :alert_id,
    id: "id",
    copies?: false,
    used: []
  ]

  @type column_type :: :text | :json_text | :jsonb | :jsonb_array
  @type t :: %__MODULE__{
          name: String.t(),
          store: module(),
          table: String.t(),
          time: String.t() | nil,
          id: String.t(),
          columns: [{String.t(), column_type()}],
          origin: String.t() | nil,
          created: String.t() | nil,
          route: String.t() | nil,
          alert_id: String.t() | nil,
          copies?: boolean(),
          used: [String.t()]
        }

  @log_columns [
    {"body", :text},
    {"attributes", :json_text},
    {"resource_attributes", :json_text},
    {"scope_attributes", :json_text}
  ]

  @event_options [time: "time", copies?: true, origin: "log_name", created: "time"]
  @log_options [time: "timestamp", copies?: true, origin: "source", created: "timestamp"]

  @doc "The tables of a deployment, with those of the warehouse when it has one."
  @spec all(boolean()) :: [t()]
  def all(warehouse?) do
    Enum.filter(targets(), &(warehouse? or &1.store != Warehouse))
  end

  @doc "The names of the columns that hold a JSON document."
  @spec json_columns(t()) :: [String.t()]
  def json_columns(target), do: for({name, type} <- target.columns, type != :text, do: name)

  defp targets do
    [
      postgres(
        "lifecycle_pending_admissions",
        [{"occurrence", :jsonb}],
        id: "occurrence_id",
        copies?: true
      ),
      postgres("alert_evaluation_work", [{"payload", :jsonb}], copies?: true),
      postgres(
        "alerts",
        [{"title", :text}, {"description", :text}, {"metadata", :jsonb}],
        copies?: true,
        alert_id: "id",
        created: "created_at"
      ),
      postgres("notification_deliveries", [{"alert_snapshot", :jsonb}, {"dedupe_key", :text}],
        copies?: true,
        route: "route_id",
        alert_id: "alert_id",
        created: "inserted_at"
      ),
      postgres("notification_delivery_members", [{"alert_snapshot", :jsonb}],
        copies?: true,
        alert_id: "alert_id",
        created: "inserted_at"
      ),
      # Evaluating an older queued trap can create a new snapshot after the grace period.
      postgres(
        "stateful_alert_rule_states",
        [{"group_key", :text}, {"group_values", :jsonb}, {"diagnostics", :jsonb}],
        copies?: true
      ),
      postgres("stateful_alert_rule_histories", [{"group_key", :text}, {"details", :jsonb}],
        time: "event_time",
        copies?: true,
        created: "created_at"
      ),
      postgres(
        "northbound_action_invocations",
        [
          {"metadata", :jsonb},
          {"redacted_input_values", :jsonb},
          {"target_snapshots", :jsonb_array},
          {"result_summary", :jsonb},
          {"error_message", :text},
          {"input_values", :jsonb}
        ],
        copies?: true,
        used: ["input_values"],
        created: "inserted_at"
      ),
      postgres(
        "northbound_action_invocation_targets",
        [{"target_snapshot", :jsonb}, {"result", :jsonb}],
        copies?: true,
        created: "inserted_at"
      ),
      postgres("northbound_action_invocation_versions", [{"changes", :jsonb}],
        copies?: true,
        created: "version_inserted_at"
      ),
      # The deduplication key of the last event that a handler acted on.
      postgres("northbound_action_event_handlers", [{"metadata", :jsonb}],
        copies?: true,
        used: ["metadata"],
        created: "updated_at"
      ),
      postgres(
        "northbound_action_event_handler_versions",
        [{"changes", :jsonb}, {"version_action_inputs", :jsonb}],
        copies?: true,
        used: ["changes", "version_action_inputs"],
        created: "version_inserted_at"
      ),
      postgres(
        "ocsf_events",
        [{"message", :text}, {"metadata", :jsonb}, {"unmapped", :jsonb}],
        @event_options
      ),
      postgres("logs", @log_columns, @log_options),
      warehouse("logs", @log_columns, @log_options),
      warehouse(
        "events",
        [{"message", :text}, {"metadata", :json_text}, {"unmapped", :json_text}],
        @event_options
      )
    ]
  end

  defp postgres(table, columns, opts), do: new("cnpg", Postgres, table, columns, opts)
  defp warehouse(table, columns, opts), do: new("starrocks", Warehouse, table, columns, opts)

  defp new(prefix, store, table, columns, opts) do
    struct!(
      __MODULE__,
      [name: "#{prefix}.#{table}", store: store, table: table, columns: columns] ++ opts
    )
  end
end

defmodule ServiceRadar.TelemetryWriter.Settings do
  @moduledoc """
  Singleton CNPG runtime settings for `serviceradar-telemetry-writer` and the
  optional SRQL read-time redaction policy (tasks 4.7 and 7.1).

  All defaults mirror `serviceradar.writer.v1.TelemetryWriterSettings` in
  `rust/telemetry-proto/src/writer.rs`. Read-time redaction defaults to
  disabled (`read_time_redaction_enabled: false`) with built-in patterns
  enabled when turned on (`read_time_redaction_use_builtin: true`) and an
  empty operator-supplied attribute key list.
  """

  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query

  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.StarRocksTuning

  @schema_prefix "platform"
  @primary_key {:id, :binary_id, autogenerate: false}
  @default_redaction_replacement "[REDACTED]"

  @max_candidate_bytes 524_288
  @default_values %{
    singleton: true,
    version: 1,
    dataset_flush: %{},
    default_flush_max_rows: 10_000,
    default_flush_max_bytes: 8_388_608,
    default_flush_max_age_ms: 5_000,
    load_concurrency_min: 1,
    load_concurrency_max: 4,
    load_concurrency_increase_after_successes: 8,
    in_flight_budget_messages: 4_096,
    in_flight_budget_bytes: 33_554_432,
    bucket_counts: %{},
    candidate_inline_max_bytes: @max_candidate_bytes,
    ack_wait_ms: 15_000,
    progress_interval_ms: 5_000,
    pull_batch_size: 256,
    pull_max_bytes: 8_388_608,
    pull_expires_ms: 5_000,
    publish_retry_backoff_max_ms: 5_000,
    state_stream_max_bytes: nil,
    read_time_redaction_enabled: false,
    read_time_redaction_use_builtin: true,
    read_time_redaction_extra_keys: []
  }

  @editable_fields [
    :dataset_flush,
    :default_flush_max_rows,
    :default_flush_max_bytes,
    :default_flush_max_age_ms,
    :load_concurrency_min,
    :load_concurrency_max,
    :load_concurrency_increase_after_successes,
    :in_flight_budget_messages,
    :in_flight_budget_bytes,
    :bucket_counts,
    :candidate_inline_max_bytes,
    :ack_wait_ms,
    :progress_interval_ms,
    :pull_batch_size,
    :pull_max_bytes,
    :pull_expires_ms,
    :publish_retry_backoff_max_ms,
    :state_stream_max_bytes,
    :read_time_redaction_enabled,
    :read_time_redaction_use_builtin,
    :read_time_redaction_extra_keys
  ]

  @flush_datasets ~w(
    logs snmp_traps metrics otel_metrics otel_traces flows flow_attribution_observations
    flow_attribution_updates events powerdns axis_mqtt falco rum_beacons
    availability_transitions mtr adhoc_scan trivy analytics_signals edge_record edge_record_recovery
  )
  @writer_datasets @flush_datasets ++ ~w(
    exposure_transitions exposure_dimensions exposure_snapshots k8s_nodes k8s_public_endpoints
    bmp_router_state edge_record_audit edge_record_quarantine edge_record_dlq default
  )

  @snapshot_scalar_fields [
    :version,
    :default_flush_max_rows,
    :default_flush_max_bytes,
    :default_flush_max_age_ms,
    :load_concurrency_increase_after_successes,
    :in_flight_budget_messages,
    :in_flight_budget_bytes,
    :ack_wait_ms,
    :progress_interval_ms,
    :pull_batch_size,
    :pull_max_bytes,
    :pull_expires_ms,
    :publish_retry_backoff_max_ms
  ]

  @positive_integer_fields [
    :default_flush_max_rows,
    :default_flush_max_bytes,
    :default_flush_max_age_ms,
    :load_concurrency_min,
    :load_concurrency_max,
    :load_concurrency_increase_after_successes,
    :in_flight_budget_messages,
    :in_flight_budget_bytes,
    :candidate_inline_max_bytes,
    :ack_wait_ms,
    :progress_interval_ms,
    :pull_batch_size,
    :pull_max_bytes,
    :pull_expires_ms,
    :publish_retry_backoff_max_ms
  ]

  schema "telemetry_writer_settings" do
    field :singleton, :boolean, default: true
    field :version, :integer, default: 1

    field :dataset_flush, :map, default: %{}
    field :default_flush_max_rows, :integer, default: @default_values.default_flush_max_rows
    field :default_flush_max_bytes, :integer, default: @default_values.default_flush_max_bytes
    field :default_flush_max_age_ms, :integer, default: @default_values.default_flush_max_age_ms

    field :load_concurrency_min, :integer, default: @default_values.load_concurrency_min
    field :load_concurrency_max, :integer, default: @default_values.load_concurrency_max

    field :load_concurrency_increase_after_successes, :integer,
      default: @default_values.load_concurrency_increase_after_successes

    field :in_flight_budget_messages, :integer, default: @default_values.in_flight_budget_messages
    field :in_flight_budget_bytes, :integer, default: @default_values.in_flight_budget_bytes

    field :bucket_counts, :map, default: %{}

    field :candidate_inline_max_bytes, :integer,
      default: @default_values.candidate_inline_max_bytes

    field :ack_wait_ms, :integer, default: @default_values.ack_wait_ms
    field :progress_interval_ms, :integer, default: @default_values.progress_interval_ms
    field :pull_batch_size, :integer, default: @default_values.pull_batch_size
    field :pull_max_bytes, :integer, default: @default_values.pull_max_bytes
    field :pull_expires_ms, :integer, default: @default_values.pull_expires_ms

    field :publish_retry_backoff_max_ms, :integer,
      default: @default_values.publish_retry_backoff_max_ms

    field :state_stream_max_bytes, :integer

    field :read_time_redaction_enabled, :boolean,
      default: @default_values.read_time_redaction_enabled

    field :read_time_redaction_use_builtin, :boolean,
      default: @default_values.read_time_redaction_use_builtin

    field :read_time_redaction_extra_keys, {:array, :string},
      default: @default_values.read_time_redaction_extra_keys

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Returns the code-default settings struct."
  @spec defaults() :: %__MODULE__{}
  def defaults, do: struct!(__MODULE__, @default_values)

  @doc "Returns the replacement token shared with `rust/srql/src/redaction.rs`."
  @spec default_redaction_replacement() :: String.t()
  def default_redaction_replacement, do: @default_redaction_replacement

  @doc """
  Reads the persisted singleton settings row from CNPG.

  Distinguishes a genuinely absent row (`{:ok, nil}`) from transient database
  failures (`{:error, reason}`), including an unavailable Repo process, raised
  errors, and pool exits.
  """
  @spec get_settings() :: {:ok, %__MODULE__{} | nil} | {:error, term()}
  def get_settings do
    if Process.whereis(Repo) do
      {:ok, Repo.one(from(s in __MODULE__, where: s.singleton == true, limit: 1))}
    else
      {:error, :repo_unavailable}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  @doc """
  Returns the persisted settings row when present, otherwise code defaults.
  """
  @spec effective_settings() :: %__MODULE__{}
  def effective_settings do
    case get_settings() do
      {:ok, %__MODULE__{} = settings} -> settings
      _ -> defaults()
    end
  end

  @redaction_policy_cache_table :serviceradar_telemetry_writer_redaction_cache
  @redaction_policy_cache_key :redaction_policy
  @default_redaction_policy_cache_ttl_ms 5_000

  @doc "Initializes the shared ETS cache table for read-time redaction policy lookups."
  @spec init_cache() :: :ok
  def init_cache do
    case :ets.whereis(@redaction_policy_cache_table) do
      :undefined ->
        :ets.new(@redaction_policy_cache_table, [
          :named_table,
          :public,
          :set,
          read_concurrency: true
        ])

        :ok

      _tid ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc "Invalidates any cached read-time redaction policy on this node."
  @spec invalidate_redaction_policy_cache() :: :ok
  def invalidate_redaction_policy_cache do
    case :ets.whereis(@redaction_policy_cache_table) do
      :undefined -> :ok
      _tid -> :ets.delete(@redaction_policy_cache_table, @redaction_policy_cache_key)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Creates or updates the singleton settings row.

  The supplied attributes are validated against the current row, then written
  in one statement as an insert of the validated values or, on conflict
  with the existing singleton, an update of only the changed fields with
  `version = version + 1`. Concurrent updates therefore never lose a version
  bump or overwrite each other's untouched fields; the cross-field concurrency
  bound is also enforced by a database check constraint.
  """
  @spec update_settings(map()) :: {:ok, %__MODULE__{}} | {:error, Ecto.Changeset.t() | term()}
  def update_settings(attrs) when is_map(attrs) do
    with {:ok, current} <- get_settings() do
      changeset = changeset(current || defaults(), attrs)

      if changeset.valid? do
        case upsert_changes(changeset) do
          {:ok, %__MODULE__{}} = ok ->
            invalidate_redaction_policy_cache()
            ok

          other ->
            other
        end
      else
        {:error, changeset}
      end
    end
  end

  defp upsert_changes(changeset) do
    changes = Map.take(changeset.changes, @editable_fields)
    values = changeset |> apply_changes() |> Map.take(@editable_fields)
    now = DateTime.utc_now()
    set = Map.to_list(changes) ++ [updated_at: now]

    Repo.transaction(fn ->
      with {:ok, settings} <- insert_settings(values, set),
           :ok <- enqueue_snapshot(settings) do
        settings
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp enqueue_snapshot(settings) do
    if ServiceRadar.TelemetryWriter.Supervisor.enabled?() do
      ServiceRadar.TelemetryWriter.SnapshotOutbox.enqueue(settings)
    else
      :ok
    end
  end

  defp insert_settings(values, set) do
    defaults()
    |> change(values)
    |> put_change(:id, Ash.UUIDv7.generate())
    |> put_change(:singleton, true)
    |> put_change(:version, 1)
    |> check_constraint(:load_concurrency_max,
      name: :telemetry_writer_settings_valid_load_concurrency
    )
    |> Repo.insert(
      on_conflict: from(s in __MODULE__, update: [set: ^set, inc: [version: 1]]),
      conflict_target: [:singleton],
      returning: true
    )
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "Builds a validated changeset for `settings`."
  @spec changeset(%__MODULE__{}, map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = settings, attrs) when is_map(attrs) do
    settings
    |> cast(attrs, @editable_fields)
    |> validate_positive_integers(@positive_integer_fields)
    |> validate_number(:candidate_inline_max_bytes, less_than_or_equal_to: @max_candidate_bytes)
    |> validate_number(:state_stream_max_bytes, greater_than_or_equal_to: 1)
    |> validate_concurrency_bounds()
    |> validate_number(:default_flush_max_rows, less_than_or_equal_to: 2_147_483_647)
    |> validate_number(:default_flush_max_bytes, less_than_or_equal_to: 9_223_372_036_854_775_807)
    |> validate_number(:default_flush_max_age_ms,
      less_than_or_equal_to: 9_223_372_036_854_775_807
    )
    |> validate_dataset_flush()
    |> validate_bucket_counts()
    |> normalize_redaction_extra_keys()
  end

  @doc """
  Loads the redaction policy map expected by `rust/srql/src/redaction.rs`,
  failing closed with `{:error, {:redaction_policy_unavailable, reason}}` on
  transient CNPG read errors while treating a genuinely absent settings row as
  the disabled default policy.
  """
  @spec fetch_redaction_policy((-> {:ok, %__MODULE__{} | nil | :not_found} | {:error, term()})) ::
          {:ok, map()} | {:error, {:redaction_policy_unavailable, term()}}
  def fetch_redaction_policy(loader \\ &get_settings/0) when is_function(loader, 0) do
    case loader.() do
      {:ok, %__MODULE__{} = settings} -> {:ok, redaction_policy(settings)}
      {:ok, absent} when absent in [nil, :not_found] -> {:ok, redaction_policy(defaults())}
      {:error, reason} -> {:error, {:redaction_policy_unavailable, reason}}
    end
  end

  @doc """
  Returns `{:ok, policy_map}` for the stored redaction policy, or
  `{:error, {:redaction_policy_unavailable, reason}}` when CNPG cannot be read.

  Successful reads are cached in ETS for a short TTL (default 5s) so high-rate
  SRQL queries do not check out a CNPG connection on every read. Transient read
  errors are never cached, preserving fail-closed behavior.
  """
  @spec redaction_policy() :: {:ok, map()} | {:error, {:redaction_policy_unavailable, term()}}
  def redaction_policy,
    do: cached_redaction_policy(&get_settings/0, redaction_policy_cache_ttl_ms())

  @doc false
  @spec cached_redaction_policy(
          (-> {:ok, %__MODULE__{} | nil | :not_found} | {:error, term()}),
          non_neg_integer()
        ) :: {:ok, map()} | {:error, {:redaction_policy_unavailable, term()}}
  def cached_redaction_policy(loader, ttl_ms)
      when is_function(loader, 0) and is_integer(ttl_ms) and ttl_ms <= 0 do
    fetch_redaction_policy(loader)
  end

  def cached_redaction_policy(loader, ttl_ms)
      when is_function(loader, 0) and is_integer(ttl_ms) and ttl_ms > 0 do
    now_ms = System.monotonic_time(:millisecond)

    case read_cached_redaction_policy(now_ms) do
      {:ok, policy} ->
        {:ok, policy}

      :miss ->
        case fetch_redaction_policy(loader) do
          {:ok, policy} ->
            write_cached_redaction_policy(policy, now_ms + ttl_ms)
            {:ok, policy}

          {:error, _reason} = error ->
            error
        end
    end
  end

  defp redaction_policy_cache_ttl_ms do
    case Application.get_env(
           :serviceradar_core,
           :redaction_policy_cache_ttl_ms,
           @default_redaction_policy_cache_ttl_ms
         ) do
      ttl when is_integer(ttl) and ttl >= 0 -> ttl
      _ -> @default_redaction_policy_cache_ttl_ms
    end
  end

  defp read_cached_redaction_policy(now_ms) do
    case :ets.whereis(@redaction_policy_cache_table) do
      :undefined ->
        :miss

      _tid ->
        case :ets.lookup(@redaction_policy_cache_table, @redaction_policy_cache_key) do
          [{@redaction_policy_cache_key, policy, expires_at_ms}] when now_ms < expires_at_ms ->
            {:ok, policy}

          _ ->
            :miss
        end
    end
  rescue
    ArgumentError -> :miss
  end

  defp write_cached_redaction_policy(policy, expires_at_ms) do
    case :ets.whereis(@redaction_policy_cache_table) do
      :undefined ->
        :ok

      _tid ->
        :ets.insert(
          @redaction_policy_cache_table,
          {@redaction_policy_cache_key, policy, expires_at_ms}
        )

        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @spec redaction_policy(%__MODULE__{} | map()) :: map()
  def redaction_policy(%{} = settings) do
    %{
      "enabled" => Map.get(settings, :read_time_redaction_enabled, false) == true,
      "use_builtin_patterns" => Map.get(settings, :read_time_redaction_use_builtin, true) == true,
      "extra_attribute_keys" =>
        settings
        |> Map.get(:read_time_redaction_extra_keys, [])
        |> clean_string_list(),
      "replacement" => @default_redaction_replacement
    }
  end

  @doc """
  Writer dataset tokens (`DatasetId::as_str` in
  `rust/telemetry-writer/src/tables/mod.rs`) that per-dataset snapshot maps
  are materialized for.
  """
  @spec writer_datasets() :: [String.t()]
  def writer_datasets, do: @writer_datasets

  @doc """
  Converts settings into the JSON-compatible map published as the `settings`
  snapshot.

  The keys of `TelemetryWriterSettingsSnapshot` in
  `rust/snapshot-client/src/snapshots/settings_rules.rs` are per-dataset maps
  with no fallback entry. Flush defaults and `dataset_flush` overrides apply
  only to datasets that buffer rows. Every remaining
  `TelemetryWriterSettings` runtime field is published under its own name.
  """
  @spec to_snapshot_map(%__MODULE__{} | map()) :: map()
  def to_snapshot_map(%{} = settings) do
    value = fn key -> settings |> Map.get(key) |> default_if_nil(key) end
    limit = value.(:candidate_inline_max_bytes)

    if limit not in 1..@max_candidate_bytes do
      raise ArgumentError, "invalid candidate_inline_max_bytes"
    end

    dataset_flush = Map.get(settings, :dataset_flush) || %{}

    flush = fn field, default ->
      Map.new(@flush_datasets, fn dataset ->
        entry = Map.get(dataset_flush, dataset) || find_atom_key(dataset_flush, dataset)
        {dataset, fetch_entry(entry, field, default)}
      end)
    end

    per_dataset = fn default -> Map.new(@writer_datasets, &{&1, default}) end

    bucket_counts = StarRocksTuning.valid_bucket_counts(Map.get(settings, :bucket_counts) || %{})

    scalars = Map.new(@snapshot_scalar_fields, &{Atom.to_string(&1), value.(&1)})

    Map.merge(scalars, %{
      "flush_rows" => flush.(:max_rows, value.(:default_flush_max_rows)),
      "flush_bytes" => flush.(:max_bytes, value.(:default_flush_max_bytes)),
      "flush_age_ms" => flush.(:max_age_ms, value.(:default_flush_max_age_ms)),
      "load_concurrency_min" => per_dataset.(value.(:load_concurrency_min)),
      "load_concurrency_max" => per_dataset.(value.(:load_concurrency_max)),
      "max_ack_pending" => value.(:in_flight_budget_messages),
      "max_in_flight_messages" => value.(:in_flight_budget_messages),
      "max_in_flight_bytes" => value.(:in_flight_budget_bytes),
      "candidate_inline_max_bytes" => limit,
      "bucket_counts" => bucket_counts
    })
  end

  defp default_if_nil(nil, key), do: Map.get(@default_values, key)
  defp default_if_nil(value, _key), do: value

  defp find_atom_key(map, dataset) do
    Enum.find_value(map, fn
      {key, entry} when is_atom(key) -> if Atom.to_string(key) == dataset, do: entry
      _ -> nil
    end)
  end

  defp fetch_entry(entry, key, default) when is_map(entry) do
    value = Map.get(entry, key, Map.get(entry, Atom.to_string(key), default))
    if valid_limit?(Atom.to_string(key), value), do: value, else: default
  end

  defp fetch_entry(_entry, _key, default), do: default

  defp validate_positive_integers(changeset, fields) do
    Enum.reduce(fields, changeset, fn field, cs ->
      validate_number(cs, field, greater_than_or_equal_to: 1)
    end)
  end

  defp validate_concurrency_bounds(changeset) do
    min_conc = get_field(changeset, :load_concurrency_min)
    max_conc = get_field(changeset, :load_concurrency_max)

    if is_integer(min_conc) and is_integer(max_conc) and max_conc < min_conc do
      add_error(
        changeset,
        :load_concurrency_max,
        "must be greater than or equal to load_concurrency_min"
      )
    else
      changeset
    end
  end

  defp validate_dataset_flush(changeset) do
    validate_change(changeset, :dataset_flush, fn :dataset_flush, value ->
      if is_map(value) and Enum.all?(value, &valid_dataset_flush_entry?/1) do
        []
      else
        [
          dataset_flush:
            "entries must map coalesced datasets to valid max_rows/max_bytes/max_age_ms"
        ]
      end
    end)
  end

  defp valid_dataset_flush_entry?({dataset, entry})
       when (is_binary(dataset) or is_atom(dataset)) and is_map(entry) do
    to_string(dataset) in @flush_datasets and
      Enum.all?(entry, fn {field, value} ->
        (is_binary(field) or is_atom(field)) and valid_limit?(to_string(field), value)
      end)
  end

  defp valid_dataset_flush_entry?(_), do: false

  defp valid_limit?("max_rows", value), do: value in 1..4_294_967_295

  defp valid_limit?(field, value) when field in ["max_bytes", "max_age_ms"],
    do: value in 1..18_446_744_073_709_551_615

  defp valid_limit?(_, _), do: false

  defp validate_bucket_counts(changeset) do
    validate_change(changeset, :bucket_counts, fn :bucket_counts, value ->
      valid? =
        is_map(value) and map_size(StarRocksTuning.valid_bucket_counts(value)) == map_size(value)

      if valid? do
        []
      else
        [bucket_counts: "entries must map supported tables to counts from 1 to 1024"]
      end
    end)
  end

  defp normalize_redaction_extra_keys(changeset) do
    case fetch_change(changeset, :read_time_redaction_extra_keys) do
      {:ok, keys} ->
        put_change(changeset, :read_time_redaction_extra_keys, clean_string_list(keys))

      :error ->
        changeset
    end
  end

  defp clean_string_list(list) when is_list(list) do
    list
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp clean_string_list(_), do: []
end

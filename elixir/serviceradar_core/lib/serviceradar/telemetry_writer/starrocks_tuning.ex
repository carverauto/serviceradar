defmodule ServiceRadar.TelemetryWriter.StarRocksTuning do
  @moduledoc """
  StarRocks resource group and future-partition bucket-count DDL generators for
  `serviceradar-telemetry-writer` (add-rust-telemetry-writer task 6.7).

  The writer's SQL sessions (load-state probes, version reads) run in the
  dedicated `rg_telemetry_writer` resource group so heavy background queries
  cannot starve them. Per-dataset bucket counts from
  `ServiceRadar.TelemetryWriter.Settings` are applied strictly through
  `DEFAULT BUCKETS n`, so existing partitions are never rewritten.
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.Query
  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadar.Analytics.StarRocks.Schema

  @resource_group "rg_telemetry_writer"
  @max_buckets 1024

  @default_limits [
    {"mem_limit", "20%"},
    {"concurrency_limit", "16"},
    {"big_query_mem_limit", "536870912"}
  ]

  # Table names and distribution keys match `priv/starrocks/*.sql`.
  @dataset_table_specs %{
    "logs" => %{table: "logs", hash_key: "id", default_buckets: 2},
    "events" => %{table: "events", hash_key: "id", default_buckets: 2},
    "timeseries_metrics" => %{
      table: "timeseries_metrics",
      hash_key: "series_key",
      default_buckets: 4
    },
    "otel_metrics" => %{table: "otel_metrics", hash_key: "id", default_buckets: 1},
    "otel_metric_points" => %{
      table: "otel_metric_points",
      hash_key: "id",
      default_buckets: 1
    },
    "otel_traces" => %{table: "otel_traces", hash_key: "trace_id", default_buckets: 2},
    "flows" => %{table: "ocsf_network_activity", hash_key: "id", default_buckets: 2},
    "flow_attribution" => %{
      table: "flow_process_attribution_observations",
      hash_key: "`partition`, local_ip",
      default_buckets: 8
    },
    "bmp_routing_events" => %{
      table: "bmp_routing_events",
      hash_key: "id",
      default_buckets: 1
    },
    "mtr_traces" => %{table: "mtr_traces", hash_key: "id", default_buckets: 1},
    "mtr_hops" => %{table: "mtr_hops", hash_key: "id", default_buckets: 2},
    "device_availability_transitions" => %{
      table: "device_availability_transitions",
      hash_key: "device_uid",
      default_buckets: 1
    },
    "rum_beacons" => %{
      table: "rum_beacons",
      hash_key: "web_property_id",
      default_buckets: 4
    }
  }

  @doc "Dedicated StarRocks resource group name for writer sessions."
  @spec resource_group_name() :: String.t()
  def resource_group_name, do: @resource_group

  @doc "Canonical dataset-to-StarRocks table specs and default bucket counts."
  @spec dataset_table_specs() :: map()
  def dataset_table_specs, do: @dataset_table_specs

  @doc """
  Builds `CREATE RESOURCE GROUP` or `ALTER RESOURCE GROUP` DDL for
  `rg_telemetry_writer`, scaling `cpu_weight` against the smallest live node's
  core count.

  Every property is validated before it is interpolated: `cpu_weight` and
  `concurrency_limit` are positive integers, `big_query_mem_limit` a
  non-negative byte count and `mem_limit` a whole percentage (`"1%"` to
  `"100%"`). Anything else is `{:error, {:invalid_option, key, value}}`.
  """
  @spec build_resource_group_ddl(pos_integer(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def build_resource_group_ddl(cores, opts \\ [])

  def build_resource_group_ddl(cores, opts) when is_integer(cores) and cores > 0 do
    exists? = Keyword.get(opts, :exists?, false)

    with {:ok, cpu_weight} <-
           validate_option(:cpu_weight, Keyword.get(opts, :cpu_weight, max(div(cores, 4), 1))),
         {:ok, mem_limit} <-
           validate_option(:mem_limit, Keyword.get(opts, :mem_limit, limit_default("mem_limit"))),
         {:ok, concurrency} <-
           validate_option(
             :concurrency_limit,
             Keyword.get(opts, :concurrency_limit, limit_default("concurrency_limit"))
           ),
         {:ok, big_query_mem} <-
           validate_option(
             :big_query_mem_limit,
             Keyword.get(opts, :big_query_mem_limit, limit_default("big_query_mem_limit"))
           ) do
      properties =
        Enum.map_join(
          [
            {"cpu_weight", Integer.to_string(min(cpu_weight, cores))},
            {"mem_limit", mem_limit},
            {"concurrency_limit", concurrency},
            {"big_query_mem_limit", big_query_mem}
          ],
          ", ",
          fn {key, value} -> ~s("#{key}" = "#{value}") end
        )

      {:ok,
       if exists? do
         "ALTER RESOURCE GROUP #{@resource_group} WITH (#{properties})"
       else
         "CREATE RESOURCE GROUP #{@resource_group} TO (user='#{@resource_group}') " <>
           "WITH (#{properties})"
       end}
    end
  end

  def build_resource_group_ddl(cores, _opts), do: {:error, {:invalid_cores, cores}}

  @doc """
  Same as `build_resource_group_ddl/2`, raising `ArgumentError` on an invalid
  option.
  """
  @spec resource_group_ddl(pos_integer(), keyword()) :: String.t()
  def resource_group_ddl(cores, opts \\ []) do
    case build_resource_group_ddl(cores, opts) do
      {:ok, sql} -> sql
      {:error, reason} -> raise ArgumentError, "invalid resource group option: #{inspect(reason)}"
    end
  end

  @doc """
  Builds `ALTER TABLE ... DISTRIBUTED BY HASH(...) DEFAULT BUCKETS n` DDL for
  each configured dataset so only future partitions adopt the new bucket count.
  """
  @spec future_partition_bucket_ddl(String.t(), map()) :: {:ok, [String.t()]} | {:error, term()}
  def future_partition_bucket_ddl(database, bucket_counts)
      when is_binary(database) and is_map(bucket_counts) do
    if Schema.valid_database?(database) and identifier?(database) do
      bucket_counts
      |> Enum.sort_by(fn {dataset, _count} -> to_string(dataset) end)
      |> Enum.reduce_while({:ok, []}, fn {dataset, count}, {:ok, acc} ->
        key = to_string(dataset)

        case Map.fetch(@dataset_table_specs, key) do
          {:ok, spec} when is_integer(count) and count >= 1 and count <= @max_buckets ->
            sql =
              "ALTER TABLE #{database}.#{spec.table} " <>
                "DISTRIBUTED BY HASH(#{spec.hash_key}) DEFAULT BUCKETS #{count}"

            {:cont, {:ok, [sql | acc]}}

          {:ok, _spec} ->
            {:halt, {:error, {:invalid_bucket_count, key, count}}}

          :error ->
            {:halt, {:error, {:unknown_dataset, key}}}
        end
      end)
      |> case do
        {:ok, statements} -> {:ok, Enum.reverse(statements)}
        error -> error
      end
    else
      {:error, {:invalid_database, database}}
    end
  end

  @doc """
  Applies or converges `rg_telemetry_writer` using `query_fun` (or the default
  `ServiceRadar.Analytics.StarRocks.Query.execute/1` adapter when omitted).

  A failed or unrecognised `SHOW RESOURCE GROUPS ALL` is returned as an error
  instead of being read as "absent", which would issue a `CREATE` against an
  existing group.
  """
  @spec apply_resource_group(pos_integer(), keyword()) :: :ok | {:error, term()}
  def apply_resource_group(cores, opts) when is_integer(cores) and cores > 0 and is_list(opts) do
    apply_resource_group(&default_query_fun/1, cores, opts)
  end

  @spec apply_resource_group(
          (String.t() -> {:ok, map()} | {:error, term()}),
          pos_integer(),
          keyword()
        ) ::
          :ok | {:error, term()}
  def apply_resource_group(query_fun, cores, opts \\ [])

  def apply_resource_group(query_fun, cores, opts)
      when is_function(query_fun, 1) and is_integer(cores) and cores > 0 do
    with {:ok, exists?} <- resource_group_exists?(query_fun),
         {:ok, ddl} <- build_resource_group_ddl(cores, Keyword.put(opts, :exists?, exists?)) do
      case query_fun.(ddl) do
        {:ok, _result} -> :ok
        {:error, reason} -> {:error, {@resource_group, reason}}
      end
    end
  end

  defp resource_group_exists?(query_fun) do
    case query_fun.("SHOW RESOURCE GROUPS ALL") do
      {:ok, %{columns: columns, rows: rows}} when is_list(columns) and is_list(rows) ->
        case Enum.find_index(columns, &(String.downcase(to_string(&1)) == "name")) do
          nil ->
            {:error, {:show_resource_groups, :missing_name_column}}

          idx ->
            {:ok, Enum.any?(rows, &resource_group_row?(&1, idx))}
        end

      {:ok, other} ->
        {:error, {:show_resource_groups, {:unexpected_result, other}}}

      {:error, reason} ->
        {:error, {:show_resource_groups, reason}}
    end
  end

  @doc """
  Applies future-partition bucket counts using `query_fun` (or the default
  `ServiceRadar.Analytics.StarRocks.Query.execute/1` adapter when omitted).
  """
  @spec apply_bucket_counts(String.t(), map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def apply_bucket_counts(database, bucket_counts)
      when is_binary(database) and is_map(bucket_counts) do
    apply_bucket_counts(&default_query_fun/1, database, bucket_counts)
  end

  @spec apply_bucket_counts((String.t() -> {:ok, term()} | {:error, term()}), String.t(), map()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def apply_bucket_counts(query_fun, database, bucket_counts)
      when is_function(query_fun, 1) and is_binary(database) and is_map(bucket_counts) do
    with {:ok, statements} <- future_partition_bucket_ddl(database, bucket_counts) do
      Enum.reduce_while(statements, {:ok, 0}, fn sql, {:ok, applied} ->
        case query_fun.(sql) do
          {:ok, _result} -> {:cont, {:ok, applied + 1}}
          {:error, reason} -> {:halt, {:error, {sql, reason}}}
        end
      end)
    end
  end

  @doc """
  Reconciles `Settings.bucket_counts` (and optionally `rg_telemetry_writer` when
  `:cores` is given) against the configured StarRocks frontend.

  Returns `{:ok, :disabled}` without querying StarRocks when StarRocks is not
  enabled.
  """
  @spec reconcile_settings(map(), keyword()) :: {:ok, :disabled | map()} | {:error, term()}
  def reconcile_settings(settings, opts \\ []) when is_map(settings) do
    enabled? = Keyword.get_lazy(opts, :starrocks_enabled?, &Readers.enabled?/0)

    if enabled? do
      query_fun = Keyword.get(opts, :query_fun, &default_query_fun/1)
      database = Keyword.get_lazy(opts, :database, &Env.database/0)
      bucket_counts = Map.get(settings, :bucket_counts, Map.get(settings, "bucket_counts")) || %{}

      with {:ok, rg_status} <- maybe_reconcile_resource_group(query_fun, opts),
           {:ok, applied} <- maybe_reconcile_buckets(query_fun, database, bucket_counts) do
        {:ok, %{resource_group: rg_status, bucket_counts_applied: applied}}
      end
    else
      {:ok, :disabled}
    end
  end

  defp maybe_reconcile_resource_group(query_fun, opts) do
    case Keyword.get(opts, :cores) do
      cores when is_integer(cores) and cores > 0 ->
        rg_opts = Keyword.get(opts, :resource_group_opts, [])

        case apply_resource_group(query_fun, cores, rg_opts) do
          :ok -> {:ok, :applied}
          {:error, _} = err -> err
        end

      _ ->
        {:ok, :skipped}
    end
  end

  defp maybe_reconcile_buckets(_query_fun, _database, bucket_counts)
       when map_size(bucket_counts) == 0, do: {:ok, 0}

  defp maybe_reconcile_buckets(query_fun, database, bucket_counts),
    do: apply_bucket_counts(query_fun, database, bucket_counts)

  defp default_query_fun(sql), do: Query.execute(sql)

  defp resource_group_row?(row, idx) when is_list(row),
    do: to_string(Enum.at(row, idx)) == @resource_group

  defp resource_group_row?(_row, _idx), do: false

  defp validate_option(key, value) when key in [:cpu_weight, :concurrency_limit] do
    case to_integer(value) do
      n when is_integer(n) and n >= 1 -> {:ok, if(key == :cpu_weight, do: n, else: to_string(n))}
      _ -> {:error, {:invalid_option, key, value}}
    end
  end

  defp validate_option(:big_query_mem_limit, value) do
    case to_integer(value) do
      n when is_integer(n) and n >= 0 -> {:ok, Integer.to_string(n)}
      _ -> {:error, {:invalid_option, :big_query_mem_limit, value}}
    end
  end

  defp validate_option(:mem_limit, value) when is_binary(value) do
    with [_, digits] <- Regex.run(~r/\A([0-9]{1,3})%\z/, value),
         n when n in 1..100 <- String.to_integer(digits) do
      {:ok, "#{n}%"}
    else
      _ -> {:error, {:invalid_option, :mem_limit, value}}
    end
  end

  defp validate_option(key, value), do: {:error, {:invalid_option, key, value}}

  defp to_integer(value) when is_integer(value), do: value

  defp to_integer(value) when is_binary(value) do
    if Regex.match?(~r/\A[0-9]{1,18}\z/, value), do: String.to_integer(value)
  end

  defp to_integer(_value), do: nil

  defp identifier?(value), do: Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, value)

  defp limit_default(key) do
    @default_limits
    |> List.keyfind(key, 0)
    |> elem(1)
  end
end

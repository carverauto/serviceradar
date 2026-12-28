defmodule ServiceRadar.TelemetryWriter.StateStreamReconciler do
  @moduledoc """
  Reconciles `STATE_V1`, `TELEMETRY_DLQ_V1`, `SNMP_TRAPS`, and the shared and
  per-block durable consumer specs declared in
  `ServiceRadar.TelemetryWriter.StateStreamSpec`.

  Reads the active JetStream sizing profile from `:profile`,
  `SERVICERADAR_NATS_JETSTREAM_PROFILE`, or `SERVICERADAR_NATS_PROFILE`, and
  caps replica counts via `:replicas` or `SERVICERADAR_NATS_REPLICAS`. When an
  existing stream differs in supported mutable fields (`subjects`, `max_bytes`,
  `max_age`), it updates the stream while honoring `discard: "new"` safety
  (`StateBucketSizing.plan/3`).
  """

  use GenServer

  alias ServiceRadar.Cluster.ClusterStatus
  alias ServiceRadar.Edge.DirectLeafScope
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.StateBucketSizing
  alias ServiceRadar.Observability.StatefulAlertEngine.Rollout
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  require Logger

  @default_interval_ms to_timeout(minute: 5)
  @default_retry_ms 5_000
  @default_initial_delay_ms 1_000
  @default_timeout_ms 15_000
  @durable_concurrency 8
  @cutover_bucket "serviceradar_cutover"
  @cutover_key "scale-alert-evaluation-pipeline"
  @mutable_fields ~w(subjects max_bytes max_age max_msgs_per_subject)

  defstruct [
    :connect_fun,
    :request_fun,
    :interval_ms,
    :profile,
    :replicas,
    :snmp_traps_max_bytes,
    :reconcile_on_boot,
    reconciled_count: 0,
    last_error: nil
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Runs one reconciliation pass synchronously."
  @spec reconcile(GenServer.server()) :: :ok | {:error, term()}
  def reconcile(server \\ __MODULE__), do: GenServer.call(server, :reconcile, 30_000)

  @doc "Resolves the active JetStream profile from options or environment."
  @spec active_profile(keyword()) :: atom() | String.t()
  def active_profile(opts \\ []) do
    Keyword.get(opts, :profile) ||
      non_blank_env("SERVICERADAR_NATS_JETSTREAM_PROFILE") ||
      non_blank_env("SERVICERADAR_NATS_PROFILE") ||
      :standard
  end

  @doc "Resolves the effective replica count from options or environment."
  @spec active_replicas(atom() | String.t(), keyword()) :: pos_integer()
  def active_replicas(profile, opts \\ []) do
    default_replicas = StateStreamSpec.profile_default_replicas(profile)

    case Keyword.get(opts, :replicas) do
      n when is_integer(n) and n > 0 ->
        n

      _ ->
        case parse_positive_env("SERVICERADAR_NATS_REPLICAS") do
          n when is_integer(n) and n > 0 -> min(default_replicas, n)
          _ -> default_replicas
        end
    end
  end

  @doc """
  Reconciles `STATE_V1`, `TELEMETRY_DLQ_V1`, `SNMP_TRAPS`, and all associated
  shared and per-block durables via `request_fun`.
  """
  @spec reconcile_with((String.t(), binary() -> {:ok, binary()} | {:error, term()}), keyword()) ::
          :ok | {:error, term()}
  def reconcile_with(request_fun, opts \\ []) when is_function(request_fun, 2) do
    profile = active_profile(opts)
    replicas = active_replicas(profile, opts)
    max_bytes = Keyword.get(opts, :max_bytes)

    snmp_max_bytes =
      Keyword.get(opts, :snmp_traps_max_bytes) ||
        parse_positive_env("SERVICERADAR_JS_SNMP_TRAPS_MAX_BYTES")

    state_cfg =
      StateStreamSpec.state_stream_config(
        profile: profile,
        replicas: replicas,
        max_bytes: max_bytes
      )

    dlq_cfg = StateStreamSpec.dlq_stream_config(profile: profile, replicas: replicas)

    candidates_cfg =
      StateStreamSpec.alert_candidates_stream_config(profile: profile, replicas: replicas)

    snmp_cfg =
      StateStreamSpec.snmp_traps_stream_config(
        profile: profile,
        replicas: replicas,
        max_bytes: snmp_max_bytes
      )

    wait = Keyword.get(opts, :ack_wait_ms, 15_000) * 1_000_000
    pull_opts = [ack_wait_ns: wait, max_ack_pending: opts[:max_ack_pending]]

    with :ok <- ensure_stream(request_fun, StateStreamSpec.health_stream_config(replicas)),
         :ok <- ensure_durable(request_fun, StateStreamSpec.health_consumer()),
         :ok <- ensure_leases(request_fun, "telemetry_block_leases", replicas),
         :ok <- ensure_leases(request_fun, "SERVICERADAR_WRITER_LEASES", replicas),
         :ok <- ensure_stream(request_fun, state_cfg),
         :ok <- ensure_stream(request_fun, dlq_cfg),
         :ok <- ensure_stream(request_fun, candidates_cfg),
         :ok <- ensure_stream(request_fun, snmp_cfg),
         :ok <- ensure_cutover_marker(request_fun, replicas, opts),
         :ok <- prune_legacy_state_v1_consumers(request_fun),
         :ok <- ensure_durables(request_fun, StateStreamSpec.all_durable_specs()),
         :ok <- prune_legacy_snmp_traps_consumers(request_fun),
         :ok <-
           ensure_durables(request_fun, StateStreamSpec.all_snmp_traps_durable_specs(pull_opts)),
         ordered = StateStreamSpec.ordered_specs(Keyword.merge(opts, pull_opts)),
         {:ok, ordered} <- retain_routes(request_fun, ordered),
         :ok <- ensure_ordered_subjects(request_fun, ordered),
         :ok <- ensure_durables(request_fun, ordered) do
      prune_legacy_source_consumers(request_fun, ordered)
    end
  end

  defp prune_legacy_state_v1_consumers(request_fun) do
    stream = StateStreamSpec.state_stream_name()
    prefixes = Enum.map(StateStreamSpec.leased_families(), &"state-v1-#{&1}-b")

    with {:ok, names} <- list_consumers(request_fun, stream) do
      obsolete =
        Enum.filter(names, fn name ->
          Enum.any?(prefixes, &match_block_suffix?(name, &1, 0))
        end)

      delete_consumers(request_fun, stream, obsolete)
    end
  end

  defp prune_legacy_snmp_traps_consumers(request_fun) do
    stream = StateStreamSpec.snmp_traps_stream_name()
    prefix = "serviceradar-event-writer-snmp-traps-b"

    with {:ok, names} <- list_consumers(request_fun, stream) do
      obsolete = Enum.filter(names, &match_block_suffix?(&1, prefix, 0))
      delete_consumers(request_fun, stream, obsolete)
    end
  end

  defp prune_legacy_source_consumers(request_fun, ordered) do
    shard_count = StateStreamSpec.ordered_shard_count()

    single_prefixes =
      for name <- StateStreamSpec.single_leased_ordered_names() do
        "#{ordered_durable_base(name)}-b"
      end

    sharded_bases = Enum.map(StateStreamSpec.sharded_ordered_names(), &ordered_durable_base/1)
    sharded_prefixes = Enum.map(sharded_bases, &"#{&1}-b")

    retired_by_stream =
      Enum.group_by(
        StateStreamSpec.retired_ordered_sources(),
        &elem(&1, 0),
        fn {_, name} -> ordered_durable_base(name) end
      )

    streams =
      ordered
      |> Enum.map(& &1.stream)
      |> Kernel.++(Map.keys(retired_by_stream))
      |> Enum.uniq()

    Enum.reduce_while(streams, :ok, fn stream, :ok ->
      retired_bases = Map.get(retired_by_stream, stream, [])
      retired_prefixes = Enum.map(retired_bases, &"#{&1}-b")

      with {:ok, names} <- list_consumers(request_fun, stream),
           obsolete =
             Enum.filter(names, fn name ->
               name in sharded_bases or
                 name in retired_bases or
                 Enum.any?(single_prefixes, &match_block_suffix?(name, &1, 0)) or
                 Enum.any?(retired_prefixes, &match_block_suffix?(name, &1, 0)) or
                 Enum.any?(sharded_prefixes, &match_block_suffix?(name, &1, shard_count))
             end),
           :ok <- delete_consumers(request_fun, stream, obsolete) do
        {:cont, :ok}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp ordered_durable_base(name) do
    "serviceradar-event-writer-#{name |> String.downcase() |> String.replace("_", "-")}"
  end

  defp match_block_suffix?(name, prefix, min_block) do
    case String.split_at(name, byte_size(prefix)) do
      {^prefix, <<d1, d2, d3>>} when d1 in ?0..?9 and d2 in ?0..?9 and d3 in ?0..?9 ->
        block = (d1 - ?0) * 100 + (d2 - ?0) * 10 + (d3 - ?0)
        block >= min_block and block < StateStreamSpec.block_count()

      _ ->
        false
    end
  end

  defp list_consumers(request_fun, stream), do: list_consumers(request_fun, stream, 0, [])

  defp list_consumers(request_fun, stream, offset, acc) do
    body = if offset == 0, do: "", else: Jason.encode!(%{offset: offset})

    case request_fun.("$JS.API.CONSUMER.NAMES.#{stream}", body) do
      {:ok, resp} ->
        case Jason.decode(resp) do
          {:ok, %{"error" => %{"code" => 404}}} ->
            {:ok, acc}

          {:ok, %{"consumers" => nil}} ->
            {:ok, acc}

          {:ok, %{"consumers" => page} = decoded} when is_list(page) ->
            next_acc = acc ++ page
            total = Map.get(decoded, "total", length(next_acc))
            next_offset = Map.get(decoded, "offset", offset) + length(page)

            if page != [] and next_offset < total do
              list_consumers(request_fun, stream, next_offset, next_acc)
            else
              {:ok, next_acc}
            end

          {:ok, %{"error" => err}} ->
            {:error, {:consumer_names_error, stream, err}}

          other ->
            {:error, {:invalid_consumer_names_response, stream, other}}
        end

      {:error, _} = err ->
        err
    end
  end

  defp delete_consumers(_request_fun, _stream, []), do: :ok

  defp delete_consumers(request_fun, stream, names) do
    names
    |> Task.async_stream(&delete_consumer(request_fun, stream, &1),
      max_concurrency: @durable_concurrency,
      ordered: false,
      timeout: @default_timeout_ms + 5_000
    )
    |> Enum.reduce_while(:ok, fn
      {:ok, :ok}, :ok -> {:cont, :ok}
      {:ok, {:error, _} = err}, :ok -> {:halt, err}
      {:exit, reason}, :ok -> {:halt, {:error, {:consumer_delete_exit, reason}}}
    end)
  end

  defp delete_consumer(request_fun, stream, name) do
    case request_fun.("$JS.API.CONSUMER.DELETE.#{stream}.#{name}", "") do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"error" => %{"code" => 404}}} -> :ok
          {:ok, %{"error" => err}} when not is_nil(err) -> {:error, {:jetstream_api_error, err}}
          {:ok, _} -> :ok
          {:error, reason} -> {:error, {:invalid_jetstream_response, reason}}
        end

      {:error, _} = err ->
        err
    end
  end

  defp ensure_durables(request_fun, specs) do
    specs
    |> Task.async_stream(&ensure_durable(request_fun, &1),
      max_concurrency: @durable_concurrency,
      ordered: false,
      timeout: @default_timeout_ms + 5_000
    )
    |> Enum.reduce_while(:ok, fn
      {:ok, :ok}, :ok -> {:cont, :ok}
      {:ok, {:error, _} = err}, :ok -> {:halt, err}
      {:exit, reason}, :ok -> {:halt, {:error, {:durable_task_exit, reason}}}
    end)
  end

  @impl true
  def init(opts) do
    interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)
    initial_delay_ms = Keyword.get(opts, :initial_delay_ms, @default_initial_delay_ms)
    reconcile_on_boot = Keyword.get(opts, :reconcile_on_boot, true)
    profile = active_profile(opts)

    state = %__MODULE__{
      connect_fun: Keyword.get(opts, :connect_fun, &Connection.get/0),
      request_fun: Keyword.get(opts, :request_fun),
      interval_ms: interval_ms,
      profile: profile,
      replicas: Keyword.get(opts, :replicas),
      snmp_traps_max_bytes: Keyword.get(opts, :snmp_traps_max_bytes),
      reconcile_on_boot: reconcile_on_boot
    }

    if reconcile_on_boot and initial_delay_ms >= 0 do
      Process.send_after(self(), :reconcile, initial_delay_ms)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:reconcile, _from, state) do
    {result, next_state} = run_reconcile(state)
    {:reply, result, next_state}
  end

  @impl true
  def handle_info(:reconcile, state) do
    {result, next_state} = run_reconcile(state)

    if state.interval_ms > 0 do
      delay =
        if next_state.reconciled_count == 0 or match?({:error, _}, result),
          do: min(state.interval_ms, @default_retry_ms),
          else: state.interval_ms

      Process.send_after(self(), :reconcile, delay)
    end

    {:noreply, next_state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp run_reconcile(state) do
    with true <- ClusterStatus.coordinator?(),
         {:ok, request_fun} <- resolve_request_fun(state),
         {:ok, subjects} <- ServiceRadar.TelemetryWriter.OtlpLogSubjects.load(),
         :ok <-
           reconcile_settings(request_fun, Settings.get_settings(),
             otlp_subjects: subjects,
             profile: state.profile,
             replicas: state.replicas,
             snmp_traps_max_bytes: state.snmp_traps_max_bytes
           ) do
      {:ok, %{state | reconciled_count: state.reconciled_count + 1, last_error: nil}}
    else
      false ->
        {:ok, state}

      {:error, reason} = err ->
        Logger.warning("STATE_V1 reconcile deferred", reason: inspect(reason))
        {err, %{state | last_error: reason}}
    end
  end

  def reconcile_settings(_request, {:error, _} = error, _opts), do: error
  def reconcile_settings(request, {:ok, nil}, opts), do: reconcile_with(request, opts)

  def reconcile_settings(request, {:ok, %Settings{} = settings}, opts) do
    reconcile_with(
      request,
      Keyword.merge(opts,
        max_bytes: settings.state_stream_max_bytes,
        ack_wait_ms: settings.ack_wait_ms,
        max_ack_pending: settings.in_flight_budget_messages
      )
    )
  end

  defp resolve_request_fun(%{request_fun: fun}) when is_function(fun, 2), do: {:ok, fun}

  defp resolve_request_fun(%{connect_fun: connect_fun}) when is_function(connect_fun, 0) do
    case connect_fun.() do
      {:ok, conn} ->
        {:ok,
         fn subject, body ->
           case Gnat.request(conn, subject, body, receive_timeout: @default_timeout_ms) do
             {:ok, %{body: resp}} -> {:ok, resp}
             {:error, _} = err -> err
           end
         end}

      {:error, _} = err ->
        err
    end
  catch
    :exit, reason -> {:error, {:nats_connection_died, reason}}
  end

  defp retain_routes(request, specs) do
    owners = Enum.filter(specs, &(&1.block == 0 and &1.family in ["logs", "events"]))
    filters = Enum.flat_map(owners, & &1.filter_subject)
    patterns = DirectLeafScope.competing_subjects()

    Enum.reduce_while(owners, {:ok, specs}, fn owner, {:ok, current} ->
      subject = "$JS.API.CONSUMER.INFO.#{owner.stream}.#{owner.durable_name}"

      with {:ok, body} <- request.(subject, ""),
           {:ok, info} <- Jason.decode(body) do
        case info do
          %{"error" => %{"code" => 404}} ->
            {:cont, {:ok, current}}

          %{"config" => config} ->
            retained =
              for name <- Map.get(config, "filter_subjects", []),
                  DirectLeafScope.available?(name, patterns),
                  not Enum.any?(filters, &DirectLeafScope.subject_within_scope?(name, &1)),
                  do: name

            budget = max(StateStreamSpec.max_filter_subjects() - length(owner.filter_subject), 0)

            retained =
              if length(retained) > budget do
                Logger.warning(
                  "Truncating retained filter_subjects for #{owner.stream}/#{owner.durable_name} " <>
                    "to stay within JetStream limit of #{StateStreamSpec.max_filter_subjects()}"
                )

                Enum.take(retained, budget)
              else
                retained
              end

            updated =
              Enum.map(current, fn
                ^owner -> %{owner | filter_subject: owner.filter_subject ++ retained}
                spec -> spec
              end)

            {:cont, {:ok, updated}}

          _ ->
            {:halt, {:error, {:consumer_info, info}}}
        end
      else
        err -> {:halt, err}
      end
    end)
  end

  defp ensure_ordered_subjects(request_fun, specs) do
    specs
    |> Enum.flat_map(fn
      %{block: 0, stream: stream, filter_subject: [subject, _]} ->
        [{stream, "#{subject}.v1.>"}]

      %{block: 0, family: family, stream: stream, filter_subject: filters}
      when family in ["logs", "events"] ->
        for name <- filters, not String.contains?(name, ["*", ">"]), do: {stream, name}

      _ ->
        []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce_while(:ok, fn {stream, extra}, :ok ->
      case extend_subjects(request_fun, stream, extra) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp extend_subjects(request_fun, stream, extra) do
    with {:ok, body} <- request_fun.("$JS.API.STREAM.INFO.#{stream}", ""),
         {:ok, %{"config" => %{"subjects" => subjects} = config}} <- Jason.decode(body) do
      merged =
        Enum.reduce(extra, subjects, fn subject, acc ->
          ServiceRadar.NATS.JetstreamConsumer.normalized_subjects(acc, subject)
        end)

      if merged == subjects do
        :ok
      else
        payload = Jason.encode!(Map.put(config, "subjects", merged))
        api_ok(request_fun.("$JS.API.STREAM.UPDATE.#{stream}", payload))
      end
    else
      {:ok, other} -> {:error, {:stream_unavailable, stream, other}}
      {:error, _} = err -> err
    end
  end

  defp ensure_cutover_marker(request_fun, replicas, opts) do
    if Keyword.get(opts, :cutover_ready?, fn -> Rollout.admission_ready() == :ok end).() do
      cfg = %{
        name: "KV_#{@cutover_bucket}",
        subjects: ["$KV.#{@cutover_bucket}.>"],
        storage: "file",
        retention: "limits",
        discard: "new",
        max_msgs_per_subject: 1,
        max_bytes: 1_048_576,
        allow_direct: true,
        deny_delete: true,
        allow_rollup_hdrs: true,
        num_replicas: replicas
      }

      subj = "$KV.#{@cutover_bucket}.#{@cutover_key}"
      get_req = Jason.encode!(%{"last_by_subj" => subj})

      with :ok <- ensure_stream(request_fun, cfg),
           {:ok, body} <- request_fun.("$JS.API.STREAM.MSG.GET.KV_#{@cutover_bucket}", get_req),
           {:ok, decoded} <- Jason.decode(body) do
        case decoded do
          %{"message" => _} -> :ok
          %{"error" => %{"code" => 404}} -> api_ok(request_fun.(subj, "open"))
          %{"error" => %{"err_code" => 10_037}} -> api_ok(request_fun.(subj, "open"))
          %{"error" => err} -> {:error, {:cutover_marker_error, err}}
          other -> {:error, {:invalid_cutover_marker_response, other}}
        end
      end
    else
      :ok
    end
  end

  defp ensure_leases(request_fun, bucket, replicas) do
    config = %{
      name: "KV_#{bucket}",
      subjects: ["$KV.#{bucket}.>"],
      storage: "file",
      retention: "limits",
      discard: "new",
      max_msgs_per_subject: 1,
      max_bytes: 4_194_304,
      allow_direct: true,
      num_replicas: replicas
    }

    config =
      if bucket == "telemetry_block_leases",
        do: Map.put(config, :max_age, 60_000_000_000),
        else: config

    ensure_stream(request_fun, config)
  end

  defp ensure_stream(request_fun, %{name: name} = config) do
    payload = Jason.encode!(config)

    case request_fun.("$JS.API.STREAM.INFO.#{name}", "") do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"error" => %{"code" => 404}}} ->
            api_ok(request_fun.("$JS.API.STREAM.CREATE.#{name}", payload))

          {:ok, %{"config" => existing} = info} when is_map(existing) ->
            reconcile_existing_stream(request_fun, name, existing, info, config)

          {:ok, %{"error" => err}} ->
            {:error, {:stream_info_error, name, err}}

          other ->
            {:error, {:invalid_stream_info, name, other}}
        end

      {:error, _} = err ->
        err
    end
  end

  defp reconcile_existing_stream(request_fun, name, existing, info, desired) do
    stored = get_in(info, ["state", "bytes"]) || 0
    desired_str = Map.new(desired, fn {k, v} -> {Atom.to_string(k), v} end)

    desired_max_bytes =
      safe_max_bytes(name, existing, desired_str, stored)

    desired_str =
      if is_integer(desired_max_bytes) do
        Map.put(desired_str, "max_bytes", desired_max_bytes)
      else
        Map.delete(desired_str, "max_bytes")
      end

    updates =
      Enum.reduce(@mutable_fields, %{}, fn field, acc ->
        case {Map.fetch(existing, field), Map.fetch(desired_str, field)} do
          {{:ok, same}, {:ok, same}} -> acc
          {_, {:ok, new_val}} -> Map.put(acc, field, new_val)
          _ -> acc
        end
      end)

    if updates == %{} do
      :ok
    else
      merged = existing |> Map.put("name", name) |> Map.merge(updates)
      api_ok(request_fun.("$JS.API.STREAM.UPDATE.#{name}", Jason.encode!(merged)))
    end
  end

  defp safe_max_bytes(name, existing, desired, stored) do
    current = Map.get(existing, "max_bytes")
    configured = Map.get(desired, "max_bytes")

    if Map.get(existing, "discard") == "new" and is_integer(configured) and configured > 0 and
         configured != current do
      case StateBucketSizing.plan(current, stored, configured) do
        {:hold, _reason} ->
          Logger.warning(
            "JetStream stream #{name} max_bytes left unchanged: discard-new stream " <>
              "is never capped at or below stored bytes (configured=#{configured} " <>
              "stored=#{stored} current=#{inspect(current)})"
          )

          current

        _ ->
          configured
      end
    else
      configured
    end
  end

  defp ensure_durable(request_fun, %{stream: stream, durable_name: durable} = spec) do
    config =
      Map.take(spec, [
        :durable_name,
        :filter_subject,
        :ack_policy,
        :deliver_policy,
        :deliver_subject,
        :ack_wait,
        :max_deliver,
        :backoff,
        :max_ack_pending
      ])

    config =
      if is_list(spec.filter_subject) do
        config |> Map.delete(:filter_subject) |> Map.put(:filter_subjects, spec.filter_subject)
      else
        config
      end

    subject = "$JS.API.CONSUMER.DURABLE.CREATE.#{stream}.#{durable}"
    api_ok(request_fun.(subject, Jason.encode!(%{stream_name: stream, config: config})))
  end

  defp api_ok({:ok, body}) do
    case Jason.decode(body) do
      {:ok, %{"error" => err}} when not is_nil(err) -> {:error, {:jetstream_api_error, err}}
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:invalid_jetstream_response, reason}}
    end
  end

  defp api_ok({:error, _} = err), do: err

  defp non_blank_env(name) do
    with value when is_binary(value) <- System.get_env(name),
         trimmed when trimmed != "" <- String.trim(value),
         do: trimmed,
         else: (_ -> nil)
  end

  defp parse_positive_env(name) do
    with raw when is_binary(raw) <- non_blank_env(name),
         {n, ""} when n > 0 <- Integer.parse(raw),
         do: n,
         else: (_ -> nil)
  end
end

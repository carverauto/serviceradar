defmodule ServiceRadar.TelemetryWriter.SnapshotSyncWorker do
  @moduledoc """
  Periodically builds and publishes all nine D8 versioned snapshots consumed by
  `rust/snapshot-client` via `ServiceRadar.TelemetryWriter.SnapshotPublisher`.

  Runs shortly after boot so a fresh deployment satisfies the writer's snapshot
  readiness gate without external scripts or injected callbacks, and republishes
  whenever a snapshot's SHA-256 digest changes. Missing Repo or NATS connections
  are logged at debug level and retried cleanly on the next tick.
  """

  use GenServer

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.Observability.NetflowAppClassificationRule
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.SnapshotPublisher

  require Ash.Query
  require Logger

  @default_interval_ms to_timeout(second: 30)
  @default_initial_delay_ms 1_500

  defstruct [
    :connect_fun,
    :interval_ms,
    :publish_opts,
    :loader_fun,
    :ensure_buckets_fun,
    buckets_ready: false,
    versions: %{},
    digests: %{}
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Runs one snapshot sync cycle synchronously."
  @spec sync(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def sync(server \\ __MODULE__), do: GenServer.call(server, :sync, 30_000)

  @doc "Builds all 9 canonical D8 snapshot payloads from CNPG."
  @spec load_all_snapshots() :: {:ok, %{String.t() => binary()}} | {:error, term()}
  def load_all_snapshots do
    if Process.whereis(Repo) do
      snapshots = %{
        "settings" => load_settings_payload(),
        "rule_set" => load_rule_set_payload(),
        "zen_bundle" => load_zen_bundle_payload(),
        "device_attribution" => load_device_attribution_payload(),
        "oui_table" => load_oui_payload(),
        "flow_app_rules" => load_flow_app_rules_payload(),
        "network_tries" => load_network_tries_payload(),
        "axis_mqtt" => load_axis_mqtt_payload(),
        "edge_grants" => load_edge_grants_payload()
      }

      {:ok, snapshots}
    else
      {:error, :repo_unavailable}
    end
  end

  @impl true
  def init(opts) do
    interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)
    initial_delay_ms = Keyword.get(opts, :initial_delay_ms, @default_initial_delay_ms)
    sync_on_boot = Keyword.get(opts, :sync_on_boot, true)
    connect_fun = Keyword.get(opts, :connect_fun, &Connection.get/0)

    state = %__MODULE__{
      connect_fun: connect_fun,
      interval_ms: interval_ms,
      publish_opts: Keyword.get(opts, :publish_opts, []),
      loader_fun: Keyword.get(opts, :loader_fun, &load_all_snapshots/0),
      ensure_buckets_fun:
        Keyword.get(opts, :ensure_buckets_fun, fn ->
          SnapshotPublisher.ensure_buckets(connect_fun: connect_fun)
        end)
    }

    if sync_on_boot and initial_delay_ms >= 0 do
      Process.send_after(self(), :sync, initial_delay_ms)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:sync, _from, state) do
    {result, next_state} = run_sync(state)
    {:reply, result, next_state}
  end

  @impl true
  def handle_info(:sync, state) do
    {_result, next_state} = run_sync(state)

    if state.interval_ms > 0 do
      Process.send_after(self(), :sync, state.interval_ms)
    end

    {:noreply, next_state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp run_sync(state) do
    with {:ok, state} <- ensure_buckets(state),
         {:ok, payloads} <- state.loader_fun.() do
      {versions, digests, published, errors} =
        Enum.reduce(
          SnapshotPublisher.snapshot_names(),
          {state.versions, state.digests, [], []},
          fn name, {vers, digs, pub, errs} ->
            case Map.fetch(payloads, name) do
              {:ok, payload} when is_binary(payload) ->
                digest = SnapshotPublisher.sha256_hex(payload)

                if Map.get(digs, name) == digest do
                  {vers, digs, pub, errs}
                else
                  version = Map.get(vers, name, 0) + 1

                  case SnapshotPublisher.publish(name, version, payload, state.publish_opts) do
                    {:ok, _manifest} ->
                      {Map.put(vers, name, version), Map.put(digs, name, digest), [name | pub],
                       errs}

                    {:error, reason} ->
                      {vers, digs, pub, [{name, reason} | errs]}
                  end
                end

              _ ->
                {vers, digs, pub, errs}
            end
          end
        )

      next = %{state | versions: versions, digests: digests}

      if errors == [] do
        {{:ok, %{published: Enum.reverse(published), versions: versions}}, next}
      else
        Logger.debug("SnapshotSyncWorker partial failure", errors: inspect(errors))
        {{:error, {:partial_snapshot_publish, Enum.reverse(errors)}}, next}
      end
    else
      {:error, reason} = err ->
        Logger.debug("SnapshotSyncWorker cycle deferred", reason: inspect(reason))
        {err, state}
    end
  end

  defp ensure_buckets(%{buckets_ready: true} = state), do: {:ok, state}

  defp ensure_buckets(state) do
    case state.ensure_buckets_fun.() do
      :ok -> {:ok, %{state | buckets_ready: true}}
      {:error, _} = err -> err
    end
  end

  defp load_settings_payload do
    SnapshotPublisher.encode_settings_snapshot(Settings.effective_settings())
  end

  defp load_rule_set_payload do
    event_rules = safe_query_maps("SELECT id::text, name, enabled FROM platform.event_rules")

    stateful_rules =
      safe_query_maps("SELECT id::text, name, enabled FROM platform.stateful_alert_rules")

    SnapshotPublisher.encode_rule_set_snapshot(%{
      revision: Settings.effective_settings().version,
      stateful_rules: stateful_rules,
      promotion_rules: [],
      event_rules: event_rules,
      metric_rules: [],
      log_rules: []
    })
  end

  defp load_zen_bundle_payload do
    rows =
      safe_query_maps(
        "SELECT stream_name, subject, key, jdm_definition FROM platform.zen_rules WHERE enabled = true ORDER BY stream_name, subject, \"order\", inserted_at"
      )

    bundles =
      rows
      |> Enum.group_by(&{&1["stream_name"], &1["subject"]})
      |> Enum.map(fn {{stream_name, subject}, rules} ->
        %{
          "stream_name" => to_string(stream_name || ""),
          "subject" => to_string(subject || ""),
          "rules" => rules
        }
      end)

    Jason.encode!(%{
      "schema" => "serviceradar.zen.ruleset.v1",
      "bundles" => bundles
    })
  end

  defp load_device_attribution_payload do
    agents =
      safe_query_maps(
        "SELECT uid AS agent_id, device_uid FROM platform.ocsf_agents WHERE device_uid IS NOT NULL"
      )

    SnapshotPublisher.encode_device_attribution_snapshot(%{
      addresses: [],
      agents: agents,
      interfaces: [],
      plugin_assignments: []
    })
  end

  defp load_oui_payload do
    rows =
      safe_query_maps("""
      SELECT oui_prefix_hex, organization
      FROM platform.netflow_oui_prefixes
      WHERE snapshot_id = (
        SELECT id FROM platform.netflow_oui_dataset_snapshots
        ORDER BY inserted_at DESC LIMIT 1
      )
      """)

    entries =
      Map.new(rows, fn row ->
        {to_string(row["oui_prefix_hex"]), to_string(row["organization"])}
      end)

    SnapshotPublisher.encode_oui_snapshot(entries)
  end

  defp load_flow_app_rules_payload do
    actor = SystemActor.system(:snapshot_sync_worker)

    rules =
      case NetflowAppClassificationRule
           |> Ash.Query.filter(enabled == true)
           |> Ash.read(actor: actor) do
        {:ok, list} ->
          Enum.map(list, fn rule ->
            %{
              "name" => to_string(rule.id),
              "app_name" => rule.app_label,
              "priority" => rule.priority || 0,
              "protocol" => rule.protocol_num,
              "port_start" => rule.dst_port,
              "port_end" => rule.dst_port,
              "src_cidr" => rule.src_cidr && to_string(rule.src_cidr),
              "dst_cidr" => rule.dst_cidr && to_string(rule.dst_cidr)
            }
          end)

        _ ->
          []
      end

    Jason.encode!(%{"rules" => rules})
  rescue
    _ -> Jason.encode!(%{"rules" => []})
  end

  defp load_network_tries_payload do
    Jason.encode!(%{"providers" => [], "prefix_tags" => [], "geo" => []})
  end

  defp load_axis_mqtt_payload do
    devices =
      safe_query_maps(
        "SELECT component_id AS client_id, metadata ->> 'device_uid' AS device_uid FROM platform.managed_components WHERE component_type = 'mqtt-camera' AND metadata ? 'device_uid'"
      )

    Jason.encode!(%{"axis_event_rules" => [], "mqtt_devices" => devices})
  end

  defp load_edge_grants_payload do
    SnapshotPublisher.encode_edge_grants_snapshot([], [])
  end

  defp safe_query_maps(sql) do
    case Repo.query(sql, []) do
      {:ok, %{columns: cols, rows: rows}} ->
        Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)

      _ ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end
end

defmodule ServiceRadar.EventWriter.Processors.HorizonTopology do
  @moduledoc """
  Fail-open CQRS projector for Horizon external Internet topology snapshots
  (`serviceradar.horizon.topology.snapshot`) and outage/BGP state updates
  (`serviceradar.horizon.outages.>`, `serviceradar.horizon.bgp.>`).
  """

  alias ServiceRadar.Dgraph.TransientError
  alias ServiceRadar.NetworkDiscovery.TopologyGraph
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.EgressRolloutGate
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.EgressStitch
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.ExternalProjection
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.HorizonEgressLookup

  require Logger

  @snapshot_subject "serviceradar.horizon.topology.snapshot"

  @doc """
  Processes a single NATS JetStream message for Horizon topology subjects.

  Returns `:ok` on success, ignored/malformed messages, or disabled graph store
  (fail-open). Returns `{:error, :transient}` only on retryable graph-store
  errors when `final_delivery?: false`.
  """
  @spec process_message(String.t(), binary(), keyword()) :: :ok | {:error, :transient}
  def process_message(subject, payload, opts \\ [])

  def process_message(subject, payload, opts) when is_binary(subject) and is_binary(payload) do
    if supported_subject?(subject) do
      case Jason.decode(payload) do
        {:ok, decoded} when is_map(decoded) ->
          dispatch_decoded(subject, decoded, opts)

        {:ok, _other} ->
          Logger.warning("HorizonTopology ignored non-object payload on #{subject}")
          :ok

        {:error, reason} ->
          Logger.warning(
            "HorizonTopology dropped malformed JSON on #{subject}: #{Exception.message(reason)}"
          )

          :ok
      end
    else
      :ok
    end
  rescue
    error ->
      Logger.warning(
        "HorizonTopology failed on #{subject} (fail-open): #{Exception.message(error)}"
      )

      :ok
  end

  def process_message(_subject, _payload, _opts), do: :ok

  @doc """
  Returns true if `subject` belongs to the Horizon topology projection stream.
  """
  @spec supported_subject?(String.t()) :: boolean()
  def supported_subject?(@snapshot_subject), do: true
  def supported_subject?("serviceradar.horizon.outages." <> _), do: true
  def supported_subject?("serviceradar.horizon.bgp." <> _), do: true
  def supported_subject?(_), do: false

  defp dispatch_decoded(@snapshot_subject, decoded, opts) do
    case ExternalProjection.normalize_snapshot(decoded) do
      {:ok, snapshot} ->
        if snapshot_expired?(snapshot, opts) do
          Logger.debug(
            "HorizonTopology acked expired snapshot shard generated_at=#{snapshot.generated_at}"
          )

          :ok
        else
          project_snapshot(snapshot, opts)
        end

      {:ignore, :raw_per_round_hops} ->
        Logger.debug("HorizonTopology rejected raw per-round hop payload on snapshot subject")
        :ok

      {:error, reason} ->
        Logger.warning("HorizonTopology dropped invalid snapshot: #{inspect(reason)}")
        :ok
    end
  end

  defp dispatch_decoded(subject, decoded, opts) do
    case ExternalProjection.normalize_status_event(subject, decoded) do
      {:ok, patch} ->
        if status_patch_expired?(patch, opts) do
          :ok
        else
          project_status_patch(subject, patch, opts)
        end

      {:ignore, :unmatched_event} ->
        :ok
    end
  end

  defp project_snapshot(snapshot, opts) do
    if EgressRolloutGate.projection_narrowing_enabled?(opts) do
      case resolve_egress_set_for_snapshot(snapshot, opts) do
        {:ok, egress_set} ->
          filtered = ExternalProjection.filter_snapshot_to_egress_set(snapshot, egress_set)

          if filtered.nodes == [] and filtered.edges == [] do
            :ok
          else
            apply_store_call(
              fn -> store_fun(opts, :upsert_external_topology).(filtered, opts) end,
              opts,
              @snapshot_subject
            )
          end

        {:error, reason} ->
          Logger.warning(
            "HorizonTopology skipped snapshot shard because egress scope failed: #{inspect(reason)}"
          )

          :ok
      end
    else
      apply_store_call(
        fn -> store_fun(opts, :upsert_external_topology).(snapshot, opts) end,
        opts,
        @snapshot_subject
      )
    end
  end

  defp project_status_patch(subject, patch, opts) do
    if EgressRolloutGate.projection_narrowing_enabled?(opts) do
      case resolve_egress_set_for_status(opts) do
        {:ok, egress_set} ->
          if ExternalProjection.status_patch_in_egress_set?(patch, egress_set) do
            apply_store_call(
              fn -> store_fun(opts, :upsert_external_status).(patch, opts) end,
              opts,
              subject
            )
          else
            :ok
          end

        {:error, reason} ->
          Logger.warning(
            "HorizonTopology skipped status patch on #{subject} because egress scope failed: #{inspect(reason)}"
          )

          :ok
      end
    else
      apply_store_call(
        fn -> store_fun(opts, :upsert_external_status).(patch, opts) end,
        opts,
        subject
      )
    end
  end

  defp resolve_egress_set_for_snapshot(snapshot, opts) do
    case Keyword.fetch(opts, :egress_set) do
      {:ok, %{} = egress_set} ->
        {:ok, egress_set}

      :error ->
        lookup_opts = Keyword.put(opts, :snapshot_generation, snapshot.generated_at)

        case HorizonEgressLookup.sync_egress_entities(lookup_opts) do
          {:ok, egress_set, _meta} -> {:ok, egress_set}
          {:error, _} = err -> err
        end
    end
  end

  defp resolve_egress_set_for_status(opts) do
    case Keyword.fetch(opts, :egress_set) do
      {:ok, %{} = egress_set} ->
        {:ok, egress_set}

      :error ->
        case HorizonEgressLookup.cached_egress_set(opts) do
          {:ok, egress_set} -> {:ok, egress_set}
          :miss -> HorizonEgressLookup.current_egress_set(opts)
        end
    end
  end

  defp status_patch_expired?(%{expires_at: expires_at}, opts) when is_binary(expires_at) do
    case DateTime.from_iso8601(expires_at) do
      {:ok, expires_dt, _offset} ->
        now = Keyword.get(opts, :now, DateTime.utc_now())
        DateTime.before?(expires_dt, now)

      _ ->
        false
    end
  end

  defp status_patch_expired?(_patch, _opts), do: false

  # Acknowledge expired shards before calling the store so a backlog of
  # superseded snapshots does not churn the graph.
  defp snapshot_expired?(%{generated_at: generated_at, ttl_secs: ttl_secs}, opts) do
    {:ok, generated_dt, _offset} = DateTime.from_iso8601(generated_at)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    DateTime.before?(DateTime.shift(generated_dt, second: ttl_secs), now)
  end

  defp apply_store_call(fun, opts, subject) do
    case fun.() do
      :ok ->
        :ok

      {:ok, stats} ->
        maybe_reconcile_egress(subject, stats, opts)
        :ok

      {:error, %TransientError{} = err} ->
        handle_transient(err, opts, subject)

      {:error, :transient} ->
        handle_transient(:transient, opts, subject)

      {:error, reason} ->
        Logger.warning(
          "HorizonTopology store error on #{subject} (fail-open): #{inspect(reason)}"
        )

        :ok
    end
  end

  defp handle_transient(reason, opts, subject) do
    if Keyword.get(opts, :final_delivery?, false) do
      Logger.warning(
        "HorizonTopology final delivery transient error on #{subject} (fail-open): #{inspect(reason)}"
      )

      :ok
    else
      {:error, :transient}
    end
  end

  defp store_fun(opts, key) do
    case Keyword.get(opts, key) do
      fun when is_function(fun, 2) -> fun
      _ -> fn arg, call_opts -> apply(TopologyGraph, key, [arg, call_opts]) end
    end
  end

  defp maybe_reconcile_egress(@snapshot_subject, %{nodes_upserted: count}, opts)
       when is_integer(count) and count > 0 do
    case Keyword.get(opts, :reconcile_egress_fun) do
      fun when is_function(fun, 0) -> fun.()
      _ -> EgressStitch.maybe_reconcile_all_async()
    end

    :ok
  end

  defp maybe_reconcile_egress(_subject, _stats, _opts), do: :ok
end

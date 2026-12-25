defmodule ServiceRadar.SweepJobs.MapperPromotion do
  @moduledoc """
  Promotes eligible sweep-discovered live hosts into on-demand mapper discovery.
  """

  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Identity.IdentityCache
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperTargets
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepMonitorWorker

  require Ash.Query
  require Logger

  @default_cooldown_seconds 900
  @promotion_state_batch_size 1_000
  @promotion_key "sweep_mapper_promotion"
  @status_dispatched "dispatched"
  @status_suppressed "suppressed"
  @status_skipped "skipped"
  @status_failed "failed"

  @type decision :: %{
          device_uid: String.t(),
          ip: String.t(),
          job: MapperJob.t() | nil,
          reason: String.t(),
          status: atom(),
          command_id: String.t() | nil,
          cooldown_until: String.t() | nil
        }

  def promote(results, device_map, sweep_group_id, sweep_agent_id, opts \\ []) do
    actor = Keyword.get(opts, :actor)
    dispatcher = Keyword.get_lazy(opts, :dispatcher, &default_dispatcher/0)
    now = Keyword.get(opts, :now, DateTime.truncate(DateTime.utc_now(), :second))
    cooldown_seconds = Keyword.get(opts, :cooldown_seconds, cooldown_seconds())
    partition = sweep_group_partition(sweep_group_id, actor)
    sweep_agent_id = normalize_agent_id(sweep_agent_id)

    candidates = promotion_candidates(results, device_map)

    if candidates == [] do
      %{dispatched: 0, suppressed: 0, skipped: 0, failed: 0}
    else
      devices = load_devices(candidates, actor)
      jobs = load_mapper_jobs(partition, sweep_agent_id, actor)

      decisions =
        Enum.map(candidates, fn candidate ->
          build_decision(candidate, devices, jobs, sweep_agent_id, now)
        end)

      {promotable, final_decisions} =
        Enum.split_with(decisions, fn decision -> decision.status == :promote end)

      Enum.each(final_decisions, &log_decision/1)
      record_promotion_states(final_decisions, devices, now, cooldown_seconds)

      dispatched_decisions =
        maybe_defer_promotions(
          promotable,
          dispatcher,
          actor,
          devices,
          now,
          cooldown_seconds,
          sweep_agent_id
        )

      summarize(final_decisions ++ dispatched_decisions)
    end
  end

  defp default_dispatcher do
    Application.get_env(
      :serviceradar_core,
      :sweep_mapper_promotion_dispatcher,
      &AgentCommandBus.run_mapper_job/2
    )
  end

  defp cooldown_seconds do
    Application.get_env(
      :serviceradar_core,
      :sweep_mapper_promotion_cooldown_seconds,
      @default_cooldown_seconds
    )
  end

  defp promotion_candidates(results, device_map) do
    results
    |> Enum.filter(&(result_available?(&1) and is_binary(extract_ip(&1))))
    |> Enum.map(fn result ->
      ip = extract_ip(result)

      %{
        ip: ip,
        device_uid: device_uid_for_ip(device_map, ip)
      }
    end)
    |> Enum.reject(&is_nil(&1.device_uid))
    |> Enum.uniq_by(fn candidate -> {candidate.device_uid, candidate.ip} end)
  end

  @doc false
  def load_devices(candidates, actor) do
    device_uids =
      candidates
      |> Enum.map(& &1.device_uid)
      |> Enum.uniq()

    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(uid in ^device_uids)
    |> Page.stream!(actor: actor)
    |> Map.new(&{&1.uid, &1})
  end

  defp load_mapper_jobs(_partition, nil, _actor), do: []

  defp load_mapper_jobs(partition, sweep_agent_id, actor) do
    MapperJob
    |> Ash.Query.for_read(:for_agent_partition, %{agent_id: sweep_agent_id, partition: partition})
    |> Ash.read(actor: actor)
    |> Page.unwrap!()
    |> Enum.filter(fn job ->
      mapper_job_eligible?(job) and normalize_agent_id(job.agent_id) in [nil, sweep_agent_id]
    end)
    |> Enum.sort_by(&job_rank(&1, sweep_agent_id))
  end

  defp mapper_job_eligible?(job) do
    job.discovery_mode in [:snmp, :snmp_api] and job.discovery_type != :topology
  end

  defp job_rank(job, sweep_agent_id) do
    {
      agent_rank(job, sweep_agent_id),
      discovery_type_rank(job.discovery_type),
      discovery_mode_rank(job.discovery_mode),
      job.name
    }
  end

  defp agent_rank(%{agent_id: agent_id}, sweep_agent_id)
       when is_binary(agent_id) and is_binary(sweep_agent_id) and agent_id == sweep_agent_id,
       do: 0

  defp agent_rank(%{agent_id: nil}, _sweep_agent_id), do: 1
  defp agent_rank(_, _), do: 2

  defp discovery_type_rank(:full), do: 0
  defp discovery_type_rank(:interfaces), do: 1
  defp discovery_type_rank(:basic), do: 2
  defp discovery_type_rank(_), do: 3

  defp discovery_mode_rank(:snmp), do: 0
  defp discovery_mode_rank(:snmp_api), do: 1
  defp discovery_mode_rank(_), do: 2

  defp build_decision(candidate, devices, jobs, sweep_agent_id, now) do
    device = Map.get(devices, candidate.device_uid)
    cooldown_until = current_cooldown_until(device, now)

    cond do
      device == nil ->
        %{
          device_uid: candidate.device_uid,
          ip: candidate.ip,
          job: nil,
          reason: "device_not_loaded",
          status: :skipped,
          command_id: nil,
          cooldown_until: nil
        }

      is_binary(sweep_agent_id) and device.agent_id == sweep_agent_id ->
        %{
          device_uid: candidate.device_uid,
          ip: candidate.ip,
          job: nil,
          reason: "sweep_agent_device",
          status: :skipped,
          command_id: nil,
          cooldown_until: nil
        }

      cooldown_until != nil ->
        %{
          device_uid: candidate.device_uid,
          ip: candidate.ip,
          job: nil,
          reason: "cooldown_active",
          status: :suppressed,
          command_id: nil,
          cooldown_until: cooldown_until
        }

      true ->
        case List.first(jobs) do
          nil ->
            %{
              device_uid: candidate.device_uid,
              ip: candidate.ip,
              job: nil,
              reason: "no_eligible_mapper_job",
              status: :skipped,
              command_id: nil,
              cooldown_until: nil
            }

          job ->
            if job_interval_active?(job, now) do
              %{
                device_uid: candidate.device_uid,
                ip: candidate.ip,
                job: job,
                reason: "job_interval_active",
                status: :suppressed,
                command_id: nil,
                cooldown_until: job_interval_cooldown_until(job, now)
              }
            else
              %{
                device_uid: candidate.device_uid,
                ip: candidate.ip,
                job: job,
                reason: promotion_reason(job, sweep_agent_id),
                status: :promote,
                command_id: nil,
                cooldown_until: nil
              }
            end
        end
    end
  end

  defp promotion_reason(job, sweep_agent_id)
       when is_binary(sweep_agent_id) and is_binary(job.agent_id) and
              job.agent_id == sweep_agent_id,
       do: "eligible_agent_mapper_job"

  defp promotion_reason(_job, _sweep_agent_id), do: "eligible_partition_mapper_job"

  defp current_cooldown_until(nil, _now), do: nil

  defp current_cooldown_until(device, now) do
    metadata = device.metadata || %{}

    with %{} = promotion <- metadata[@promotion_key],
         cooldown_until when is_binary(cooldown_until) <- promotion["cooldown_until"],
         {:ok, cooldown_at, _offset} <- DateTime.from_iso8601(cooldown_until) do
      if DateTime.after?(cooldown_at, now), do: cooldown_until
    else
      _ -> nil
    end
  end

  defp job_interval_active?(%MapperJob{} = job, now) do
    case job_interval_cooldown_at(job) do
      %DateTime{} = cooldown_at -> DateTime.after?(cooldown_at, now)
      _ -> false
    end
  end

  defp job_interval_cooldown_until(%MapperJob{} = job, now) do
    case job_interval_cooldown_at(job) do
      %DateTime{} = cooldown_at ->
        if DateTime.after?(cooldown_at, now) do
          DateTime.to_iso8601(cooldown_at)
        end

      _ ->
        nil
    end
  end

  defp job_interval_cooldown_at(
         %MapperJob{last_run_at: %DateTime{} = last_run_at, interval: interval} = job
       )
       when is_binary(interval) do
    interval_seconds = interval_seconds(job)

    if interval_seconds > 0 do
      DateTime.shift(last_run_at, second: interval_seconds)
    end
  end

  defp job_interval_cooldown_at(_job), do: nil

  defp interval_seconds(%MapperJob{interval: interval} = job) do
    with true <- MapperTargets.dynamic?(job),
         {:ok, seconds} <- MapperTargets.interval_seconds(interval) do
      seconds
    else
      _ -> SweepMonitorWorker.parse_interval_to_seconds(interval)
    end
  end

  defp maybe_defer_promotions(
         [],
         _dispatcher,
         _actor,
         _devices,
         _now,
         _cooldown_seconds,
         _sweep_agent_id
       ) do
    []
  end

  defp maybe_defer_promotions(
         promotable,
         dispatcher,
         actor,
         devices,
         now,
         cooldown_seconds,
         sweep_agent_id
       ) do
    if NotificationQueue.queuing?() do
      pending_decisions = mark_promotions_dispatched(promotable, nil)
      record_promotion_states(pending_decisions, devices, now, cooldown_seconds)

      NotificationQueue.after_commit(fn ->
        _ =
          dispatch_and_record_promotions(
            promotable,
            dispatcher,
            actor,
            devices,
            now,
            cooldown_seconds,
            sweep_agent_id
          )

        :ok
      end)

      pending_decisions
    else
      dispatch_and_record_promotions(
        promotable,
        dispatcher,
        actor,
        devices,
        now,
        cooldown_seconds,
        sweep_agent_id
      )
    end
  end

  defp dispatch_and_record_promotions(
         promotable,
         dispatcher,
         actor,
         devices,
         now,
         cooldown_seconds,
         sweep_agent_id
       ) do
    dispatched_decisions =
      dispatch_promotions(promotable, dispatcher, actor, cooldown_seconds, sweep_agent_id)

    Enum.each(dispatched_decisions, &log_decision/1)
    record_promotion_states(dispatched_decisions, devices, now, cooldown_seconds)
    dispatched_decisions
  end

  defp dispatch_promotions([], _dispatcher, _actor, _cooldown_seconds, _sweep_agent_id), do: []

  defp dispatch_promotions(promotable, dispatcher, actor, _cooldown_seconds, sweep_agent_id) do
    promotable
    |> Enum.group_by(& &1.job.id)
    |> Enum.flat_map(fn {_job_id, decisions} ->
      job = decisions |> List.first() |> Map.fetch!(:job)
      seeds = decisions |> Enum.map(& &1.ip) |> Enum.uniq()
      target_agent_id = normalize_agent_id(job.agent_id) || sweep_agent_id
      target_job = %{job | agent_id: target_agent_id}

      case dispatcher.(target_job,
             actor: actor,
             agent_id: target_agent_id,
             seeds: seeds,
             trigger_source: "sweep"
           ) do
        {:ok, command_id} ->
          mark_promotions_dispatched(decisions, command_id)

        {:error, reason} ->
          Logger.warning(
            "Sweep mapper promotion dispatch failed for #{job.name}: #{inspect(reason)}"
          )

          mark_promotions_failed(decisions)
      end
    end)
  end

  defp mark_promotions_dispatched(decisions, command_id) do
    Enum.map(decisions, fn decision ->
      %{
        decision
        | status: :dispatched,
          reason: "mapper_dispatched",
          command_id: command_id,
          cooldown_until: nil
      }
    end)
  end

  defp mark_promotions_failed(decisions) do
    Enum.map(decisions, fn decision ->
      %{
        decision
        | status: :failed,
          reason: "mapper_dispatch_failed",
          command_id: nil,
          cooldown_until: nil
      }
    end)
  end

  # Writes every decision's promotion state in one statement per batch rather than
  # one :merge_metadata update per device: run per device, it was most of the time
  # a sweep chunk spent in ingestion. It writes what that action writes -- the
  # database-side jsonb merge (never a read-modify-write, see MergeDeviceMetadata)
  # and modified_time, on live rows only, as the action's atomic update does -- and
  # sends the same DeviceNotifier notifications for each row it changed.
  defp record_promotion_states(decisions, devices, now, cooldown_seconds) do
    decisions
    |> Enum.flat_map(&promotion_patch(&1, devices, now, cooldown_seconds))
    # Applied in order, a later decision for the same device overwrote an
    # earlier one; keep only the last.
    |> Map.new()
    |> Enum.sort_by(fn {uid, _patch} -> uid end)
    |> Enum.chunk_every(@promotion_state_batch_size)
    |> Enum.each(&merge_promotion_patches(&1, devices))
  end

  defp promotion_patch(decision, devices, now, cooldown_seconds) do
    case Map.get(devices, decision.device_uid) do
      %Device{} ->
        [
          {decision.device_uid,
           %{@promotion_key => promotion_payload(decision, now, cooldown_seconds)}}
        ]

      _ ->
        Logger.debug(
          "Skipped sweep mapper promotion metadata for #{decision.device_uid}: device not loaded"
        )

        []
    end
  end

  defp promotion_payload(decision, now, cooldown_seconds) do
    %{
      "last_status" => status_name(decision.status),
      "last_reason" => decision.reason,
      "last_attempted_at" => DateTime.to_iso8601(now),
      "last_ip" => decision.ip
    }
    |> maybe_put("mapper_job_id", decision.job && decision.job.id)
    |> maybe_put("mapper_job_name", decision.job && decision.job.name)
    |> maybe_put("command_id", decision.command_id)
    |> maybe_put("cooldown_until", cooldown_until(decision, now, cooldown_seconds))
  end

  defp merge_promotion_patches(patches, devices) do
    {uids, patch_maps} = Enum.unzip(patches)
    modified_time = NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)

    # Lock the rows in uid order before updating them, the order DeviceWrites
    # locks in, so this multi-row write does not deadlock against it.
    case Repo.query(
           """
           WITH incoming AS (
             SELECT uid, patch FROM unnest($1::text[], $2::jsonb[]) AS t(uid, patch)
           ),
           live AS (
             SELECT d.uid
             FROM platform.ocsf_devices d
             JOIN incoming i ON i.uid = d.uid
             WHERE d.deleted_at IS NULL
             ORDER BY d.uid
             FOR NO KEY UPDATE OF d
           )
           UPDATE platform.ocsf_devices d
           SET metadata = COALESCE(d.metadata, '{}'::jsonb) || i.patch,
               modified_time = $3::timestamp
           FROM incoming i
           JOIN live l ON l.uid = i.uid
           WHERE d.uid = i.uid
           RETURNING d.uid, d.metadata
           """,
           [uids, patch_maps, modified_time]
         ) do
      {:ok, %{rows: rows}} ->
        notify_promotion_updates(rows, devices, DateTime.from_naive!(modified_time, "Etc/UTC"))

      {:error, error} ->
        Logger.warning(
          "Failed to persist sweep mapper promotion metadata for #{length(uids)} device(s): " <>
            inspect(error)
        )
    end

    :ok
  rescue
    error ->
      Logger.warning(
        "Failed to persist sweep mapper promotion metadata for #{length(patches)} device(s): " <>
          inspect(error)
      )

      :ok
  end

  # What DeviceNotifier does for a Device update.
  defp notify_promotion_updates([], _devices, _modified_time), do: :ok

  defp notify_promotion_updates(rows, devices, modified_time) do
    NotificationQueue.after_commit(fn ->
      Enum.each(rows, fn [uid, metadata] ->
        device = %{Map.fetch!(devices, uid) | metadata: metadata, modified_time: modified_time}

        if is_binary(device.ip) and device.ip != "", do: IdentityCache.delete(device.ip)
        DevicePubSub.broadcast_updated(device)
      end)
    end)
  end

  defp summarize(decisions) do
    %{
      dispatched: dispatch_status_count(decisions, :dispatched),
      suppressed: Enum.count(decisions, &(&1.status == :suppressed)),
      skipped: Enum.count(decisions, &(&1.status == :skipped)),
      failed: dispatch_status_count(decisions, :failed)
    }
  end

  defp dispatch_status_count(decisions, status) do
    decisions
    |> Enum.filter(&(&1.status == status))
    |> Enum.map(&dispatch_group_key/1)
    |> Enum.uniq()
    |> length()
  end

  defp dispatch_group_key(%{job: %MapperJob{id: job_id}}), do: job_id
  defp dispatch_group_key(%{device_uid: device_uid, ip: ip}), do: {device_uid, ip}

  defp status_name(:dispatched), do: @status_dispatched
  defp status_name(:suppressed), do: @status_suppressed
  defp status_name(:skipped), do: @status_skipped
  defp status_name(:failed), do: @status_failed
  defp status_name(other), do: to_string(other)

  defp cooldown_until(%{status: :dispatched}, now, cooldown_seconds),
    do: now |> DateTime.shift(second: cooldown_seconds) |> DateTime.to_iso8601()

  defp cooldown_until(
         %{status: :suppressed, cooldown_until: cooldown_until},
         _now,
         _cooldown_seconds
       ), do: cooldown_until

  defp cooldown_until(_decision, _now, _cooldown_seconds), do: nil

  defp sweep_group_partition(nil, _actor), do: "default"
  defp sweep_group_partition("", _actor), do: "default"

  defp sweep_group_partition(sweep_group_id, actor) do
    case Ash.get(SweepGroup, sweep_group_id, actor: actor) do
      {:ok, %SweepGroup{partition: partition}} when is_binary(partition) and partition != "" ->
        partition

      _ ->
        "default"
    end
  end

  defp extract_ip(result) when is_map(result) do
    case result["host_ip"] do
      ip when is_binary(ip) ->
        case String.trim(ip) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp result_available?(result), do: result["available"] == true

  defp device_uid_for_ip(device_map, ip) do
    case Map.get(device_map, ip) do
      %{canonical_device_id: device_uid} when is_binary(device_uid) and device_uid != "" ->
        device_uid

      _ ->
        nil
    end
  end

  defp normalize_agent_id(nil), do: nil

  defp normalize_agent_id(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_agent_id(value), do: value |> to_string() |> normalize_agent_id()

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp log_decision(%{
         status: :dispatched,
         device_uid: device_uid,
         ip: ip,
         job: job,
         command_id: command_id
       }) do
    Logger.info(
      "Sweep mapper promotion dispatched device=#{device_uid} ip=#{ip} mapper_job=#{job && job.name} command_id=#{command_id}"
    )
  end

  defp log_decision(%{status: :suppressed, device_uid: device_uid, ip: ip, reason: reason}) do
    Logger.debug(
      "Sweep mapper promotion suppressed device=#{device_uid} ip=#{ip} reason=#{reason}"
    )
  end

  defp log_decision(%{status: :skipped, device_uid: device_uid, ip: ip, reason: reason}) do
    Logger.debug("Sweep mapper promotion skipped device=#{device_uid} ip=#{ip} reason=#{reason}")
  end

  defp log_decision(%{status: :failed, device_uid: device_uid, ip: ip, reason: reason, job: job}) do
    Logger.warning(
      "Sweep mapper promotion failed device=#{device_uid} ip=#{ip} mapper_job=#{job && job.name} reason=#{reason}"
    )
  end
end

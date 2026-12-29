defmodule ServiceRadar.TestSupport.SweepResultsFixtures do
  @moduledoc false

  import ExUnit.Assertions

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepHostResult
  alias ServiceRadar.SweepJobs.SweepResultsIngestor
  alias ServiceRadar.TestSupport

  require Ash.Query

  def start_sweep_core(_context) do
    TestSupport.start_core!()
    :ok
  end

  def sweep_context(_context) do
    actor = SystemActor.system(:test)
    agent_id = "agent-" <> Ash.UUID.generate()

    {:ok, actor: actor, agent_id: agent_id}
  end

  def results_from(read_result) when is_list(read_result), do: read_result
  def results_from(%{results: results}), do: results

  def unique_ip(seed) when is_binary(seed) do
    <<second, third, fourth, _rest::binary>> = :crypto.hash(:sha256, seed)
    "10.#{1 + rem(second, 254)}.#{1 + rem(third, 254)}.#{1 + rem(fourth, 254)}"
  end

  def register_reporter!(actor, agent_id) do
    assert {:ok, _agent} =
             Agent
             |> Ash.Changeset.for_create(:register, %{uid: agent_id, name: agent_id},
               actor: actor
             )
             |> Ash.create(actor: actor)
  end

  def reporter_device!(actor, unique_id, suffix, available?, attrs \\ []) do
    ip = unique_ip("reporter-#{suffix}-#{unique_id}")

    base_attrs = %{
      uid: "device-reporter-#{suffix}-#{unique_id}",
      ip: ip,
      partition: "default",
      hostname: "reporter-#{suffix}-#{unique_id}",
      discovery_sources: ["manual"],
      is_available: available?,
      metadata: %{}
    }

    assert {:ok, device} =
             Device
             |> Ash.Changeset.for_create(:create, Map.merge(base_attrs, Map.new(attrs)),
               actor: actor
             )
             |> Ash.create(actor: actor)

    device
  end

  def reporter_group!(actor, unique_id, suffix, agent_ids, attrs \\ %{}) do
    group_attrs =
      Map.merge(
        %{
          name: "Reporter #{suffix} #{unique_id}",
          partition: "default",
          agent_ids: agent_ids,
          interval: "1h"
        },
        attrs
      )

    assert {:ok, group} =
             SweepGroup
             |> Ash.Changeset.for_create(
               :create,
               group_attrs,
               actor: actor
             )
             |> Ash.create(actor: actor)

    group
  end

  def ingest_report(actor, group_id, agent_id, result, opts \\ []) do
    execution_id = Keyword.get(opts, :execution_id, Ash.UUID.generate())
    authenticated_partition_id = Keyword.get(opts, :authenticated_partition_id, "default")

    SweepResultsIngestor.ingest_results([result], execution_id,
      actor: actor,
      sweep_group_id: group_id,
      agent_id: agent_id,
      authenticated_agent_id: agent_id,
      authenticated_partition_id: authenticated_partition_id,
      config_version: "reporter-policy-#{execution_id}"
    )
  end

  def ingest_chunk(actor, group_id, agent_id, execution_id, results, chunk_opts) do
    SweepResultsIngestor.ingest_results(
      results,
      execution_id,
      [
        actor: actor,
        sweep_group_id: group_id,
        agent_id: agent_id,
        authenticated_agent_id: agent_id,
        authenticated_partition_id: "default",
        config_version: "chunked-#{execution_id}"
      ] ++ chunk_opts
    )
  end

  # A documentation address (RFC 5737) in the given /24, drawn from the seed.
  def doc_ip(seed, prefix) when is_binary(seed) do
    <<octet, _rest::binary>> = :crypto.hash(:sha256, seed)
    "#{prefix}.#{1 + rem(octet, 254)}"
  end

  def available_result(ip, checked_at \\ DateTime.utc_now()) do
    %{
      "host_ip" => ip,
      "available" => true,
      "icmp_status" => %{"available" => true},
      "last_sweep_time" => DateTime.to_iso8601(checked_at)
    }
  end

  def unavailable_result(ip, checked_at \\ DateTime.utc_now()) do
    %{
      "host_ip" => ip,
      "available" => false,
      "icmp_status" => %{"available" => false},
      "port_results" => [],
      "last_sweep_time" => DateTime.to_iso8601(checked_at)
    }
  end

  def reload_device!(actor, uid) do
    assert {:ok, device} = Device.get_by_uid(uid, false, actor: actor)
    single_result(device)
  end

  def include_deleted_device!(actor, uid) do
    assert {:ok, page} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(uid == ^uid)
             |> Ash.read(actor: actor)

    [device] = results_from(page)
    device
  end

  # Everything a sweep could write to a device row, and the row's version, which moves on any
  # write, including one that rewrites equal values. The test's sandbox runs every write in one
  # transaction, so xmin alone can stay the same; the tuple's position (ctid) moves.
  def row_state(actor, uid) do
    device = include_deleted_device!(actor, uid)

    %{rows: [version]} =
      Repo.query!(
        "SELECT xmin::text, ctid::text FROM platform.ocsf_devices WHERE uid = $1",
        [uid]
      )

    device
    |> Map.take([
      :deleted_at,
      :deleted_by,
      :deleted_reason,
      :discovery_sources,
      :hostname,
      :identity_revision,
      :is_available,
      :last_seen_time,
      :metadata,
      :modified_time
    ])
    |> Map.put(:version, version)
  end

  def revival_audit_rows(uid) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT previous_deleted_by, previous_deleted_reason
        FROM platform.device_revival_audit
        WHERE device_uid = $1
        ORDER BY event_id
        """,
        [uid]
      )

    rows
  end

  def devices_at(actor, ip) do
    assert {:ok, page} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(ip == ^ip and partition == "default")
             |> Ash.read(actor: actor)

    results_from(page)
  end

  def single_result([result]), do: result
  def single_result(result), do: result

  # The group sweeps `ip` as a static target, so the sweep may seed a device there.
  def seed_sweep_group!(actor, name, ip, enabled \\ true) do
    assert {:ok, group} =
             SweepGroup
             |> Ash.Changeset.for_create(
               :create,
               %{
                 name: name,
                 partition: "default",
                 agent_ids: [],
                 static_targets: [ip],
                 enabled: enabled
               },
               actor: actor
             )
             |> Ash.create()

    group
  end

  def ingest_seed(actor, group, agent_id, ip) do
    ingest_report(actor, group.id, agent_id, %{"host_ip" => ip, "available" => true})
  end

  # Sweeps an address no row holds and returns the seed it creates.
  def sweep_seed!(actor, group, agent_id, ip) do
    assert {:ok, stats} = ingest_seed(actor, group, agent_id, ip)
    assert stats.devices_created == 1

    assert {:ok, page} =
             Device
             |> Ash.Query.filter(ip == ^ip)
             |> Ash.read(actor: actor)

    [seed] = results_from(page)
    assert seed.discovery_sources == ["sweep"]
    seed
  end

  def retire_and_purge!(actor, seed) do
    assert {:ok, _} =
             Device.soft_delete(seed, "seed_released", "system:seed_release", actor: actor)

    purge!(seed.uid)
  end

  def identity_revision!(uid) do
    %{rows: [[revision]]} =
      Repo.query!("SELECT identity_revision FROM platform.ocsf_devices WHERE uid = $1", [uid])

    revision
  end

  def address_seed_uid(ip) do
    IdentityReconciler.generate_deterministic_device_id(%{
      agent_id: nil,
      armis_id: nil,
      integration_id: nil,
      netbox_id: nil,
      mac: nil,
      ip: ip,
      partition: "default"
    })
  end

  def purge!(uid) do
    assert {_stats, 1} =
             DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [%{uid: uid}])
  end

  def devices_with_uids(actor, uids) do
    assert {:ok, page} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(uid in ^uids)
             |> Ash.read(actor: actor)

    results_from(page)
  end

  def execution_snapshot(execution_id) do
    execution = Repo.get!(SweepGroupExecution, execution_id)

    Map.take(execution, [
      :id,
      :agent_id,
      :sweep_group_id,
      :status,
      :started_at,
      :completed_at,
      :duration_ms,
      :hosts_total,
      :hosts_available,
      :hosts_failed,
      :error_message,
      :config_version,
      :scanner_metrics,
      :banner_grab_summary,
      :inserted_at,
      :updated_at
    ])
  end

  def host_result_snapshots(actor, execution_id) do
    assert {:ok, page} =
             SweepHostResult
             |> Ash.Query.for_read(:by_execution, %{execution_id: execution_id})
             |> Ash.read(actor: actor)

    page
    |> results_from()
    |> Enum.map(
      &Map.take(&1, [
        :id,
        :ip,
        :hostname,
        :status,
        :response_time_ms,
        :open_ports,
        :error_message,
        :device_id
      ])
    )
  end

  def execution_audit_count(execution_id) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT count(*)
        FROM platform.sweep_group_execution_versions
        WHERE version_source_id = ($1::text)::uuid
        """,
        [execution_id]
      )

    count
  end
end

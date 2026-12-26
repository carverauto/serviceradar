defmodule ServiceRadar.TestSupport.OperatorDeletionFixtures do
  @moduledoc false

  import ExUnit.Assertions

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @doc "A fresh device description: address, name, NetBox id and MACs, all invented."
  def operator_deletion_context(component) do
    n = System.unique_integer([:positive, :monotonic])

    %{
      actor: SystemActor.system(component),
      ip: TestSupport.unique_device_ip(),
      hostname: "deleted-#{n}.example.com",
      netbox_id: "operator-deletion-#{n}",
      mac: mac(n),
      live_mac: mac(System.unique_integer([:positive, :monotonic]))
    }
  end

  def sync_device!(ctx) do
    assert :ok = SyncIngestor.ingest_updates([netbox_update(ctx)], actor: ctx.actor)
    assert [uid] = live_uids(ctx)
    {:ok, device} = Device.get_by_uid(uid, false, actor: ctx.actor)
    device
  end

  def netbox_update(ctx) do
    %{
      "ip" => ctx.ip,
      "mac" => ctx.mac,
      "hostname" => ctx.hostname,
      "source" => "netbox",
      "metadata" => %{"netbox_device_id" => ctx.netbox_id}
    }
  end

  # A device named by its address alone, as a sweep seeds it.
  def address_seed!(ctx) do
    uid =
      IdentityReconciler.generate_deterministic_device_id(%{
        agent_id: nil,
        armis_id: nil,
        integration_id: nil,
        netbox_id: nil,
        mac: nil,
        ip: ctx.ip,
        partition: "default"
      })

    Device
    |> Ash.Changeset.for_create(:create, %{
      uid: uid,
      ip: ctx.ip,
      partition: "default",
      discovery_sources: ["sweep"]
    })
    |> Ash.create!(actor: ctx.actor)
  end

  def expire!(ctx, device) do
    assert {:ok, _} =
             Device.soft_delete(device, "stale_ephemeral", "system:ephemeral_device_expiry",
               actor: ctx.actor
             )
  end

  def delete!(ctx, device, reason, state) do
    assert {:ok, _} = Device.soft_delete(device, reason, "operator-1", actor: ctx.actor)

    if state == :purged do
      assert {%{errors: 0}, 1} =
               DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [
                 %{uid: device.uid}
               ])
    end
  end

  def restore!(ctx, %Device{uid: uid}) do
    assert %Ash.BulkResult{status: :success} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(uid == ^uid)
             |> Ash.bulk_update(:restore, %{allow_retained: true},
               actor: ctx.actor,
               return_errors?: true
             )
  end

  def address_update(ctx) do
    %{"ip" => ctx.ip, "hostname" => ctx.hostname, "source" => "netbox"}
  end

  def address_payload(ip) do
    Jason.encode!([
      %{
        "device_id" => "default:#{ip}",
        "partition" => "default",
        "device_ip" => ip,
        "if_index" => 1,
        "if_name" => "eth0",
        "timestamp" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      }
    ])
  end

  # The device a source would bring back, by the address or the name it reports.
  def live_uids(ctx) do
    %{rows: rows} =
      Repo.query!(
        "SELECT uid FROM platform.ocsf_devices WHERE deleted_at IS NULL AND (ip = $1 OR hostname = $2) ORDER BY uid",
        [ctx.ip, ctx.hostname]
      )

    List.flatten(rows)
  end

  def row(uid) do
    %{rows: [row]} =
      Repo.query!(
        "SELECT deleted_at, deleted_by, deleted_reason, identity_revision, last_seen_time FROM platform.ocsf_devices WHERE uid = $1",
        [uid]
      )

    row
  end

  # A globally unique address: a locally administered one does not identify a device.
  def mac(n) do
    <<a, b, c>> = <<rem(n, 16_777_216)::24>>

    Enum.map_join([0x00, 0x00, 0x5E, a, b, c], ":", fn octet ->
      octet |> Integer.to_string(16) |> String.pad_leading(2, "0")
    end)
  end
end

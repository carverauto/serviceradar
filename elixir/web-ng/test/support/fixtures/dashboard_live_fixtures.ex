defmodule ServiceRadarWebNG.Dashboards.LiveFixtures do
  @moduledoc false

  import ServiceRadarWebNG.AshTestHelpers, only: [alert_fixture: 1, system_actor: 0]

  alias ServiceRadar.Inventory.IntegrationIdentity
  alias ServiceRadar.Inventory.VirtualizationDatastore
  alias ServiceRadar.Inventory.VirtualizationGuest
  alias ServiceRadar.Inventory.VirtualizationHost
  alias ServiceRadar.Inventory.VirtualizationStorageSystem
  alias ServiceRadarWebNG.Dashboards.PackageFixtures
  alias ServiceRadarWebNG.Repo

  def default_map!(route_slug) do
    {_package, %{is_default: true, placement: :map} = instance} =
      PackageFixtures.instance_fixture(%{
        name: "Default Map Package",
        route_slug: route_slug,
        placement: :map,
        is_default: true
      })

    instance
  end

  def insert_availability_devices! do
    unique = System.unique_integer([:positive])
    observed_at = DateTime.truncate(DateTime.utc_now(), :second)

    Repo.insert_all("ocsf_devices", [
      %{
        uid: "sr:dash-summary-avail-#{unique}",
        type_id: 1,
        hostname: "site01-avail-#{unique}",
        is_active: true,
        is_available: true,
        availability_state: "available",
        first_seen_time: observed_at,
        last_seen_time: observed_at
      },
      %{
        uid: "sr:dash-summary-unavail-#{unique}",
        type_id: 1,
        hostname: "site01-unavail-#{unique}",
        is_active: true,
        is_available: false,
        availability_state: "unavailable",
        first_seen_time: observed_at,
        last_seen_time: observed_at
      },
      %{
        uid: "sr:dash-summary-unknown-#{unique}",
        type_id: 1,
        hostname: "site01-unknown-#{unique}",
        is_active: true,
        is_available: nil,
        availability_state: "unknown",
        first_seen_time: observed_at,
        last_seen_time: observed_at
      },
      %{
        uid: "sr:dash-summary-retired-#{unique}",
        type_id: 1,
        hostname: "site01-retired-#{unique}",
        is_active: true,
        is_available: false,
        availability_state: "unavailable",
        source_retired_at: observed_at,
        first_seen_time: observed_at,
        last_seen_time: observed_at
      },
      %{
        uid: "sr:dash-summary-deleted-#{unique}",
        type_id: 1,
        hostname: "site01-deleted-#{unique}",
        is_active: true,
        is_available: true,
        availability_state: "available",
        deleted_at: observed_at,
        first_seen_time: observed_at,
        last_seen_time: observed_at
      }
    ])
  end

  def insert_virtualization_inventory! do
    unique = System.unique_integer([:positive])
    observed_at = DateTime.truncate(DateTime.utc_now(), :second)
    host_uid = "sr:dashboard-pve-#{unique}"
    guest_uid = "sr:dashboard-vm-#{unique}"

    Repo.insert_all("ocsf_devices", [
      %{
        uid: host_uid,
        type_id: 1,
        hostname: "dashboard-pve-#{unique}",
        is_available: true,
        first_seen_time: observed_at,
        last_seen_time: observed_at
      },
      %{
        uid: guest_uid,
        type_id: 1,
        hostname: "dashboard-vm-#{unique}",
        is_available: true,
        first_seen_time: observed_at,
        last_seen_time: observed_at
      }
    ])

    # New Proxmox rows must carry an authoritative v3 identity (insert guard).
    integration_id = Ecto.UUID.generate()
    controller_id = Ecto.UUID.generate()
    cluster = "dashboard-cluster-#{unique}"

    {:ok, host_identity} =
      IntegrationIdentity.proxmox_v3_fields(
        integration_id,
        controller_id,
        cluster,
        "node",
        "dashboard-pve-#{unique}"
      )

    {:ok, guest_identity} =
      IntegrationIdentity.proxmox_v3_fields(integration_id, controller_id, cluster, "qemu", 100)

    host_attrs =
      Map.merge(host_identity, %{
        provider: "proxmox",
        device_uid: host_uid,
        name: "dashboard-pve-#{unique}",
        status: "online",
        cpu_ratio: 0.91,
        memory_used_bytes: 90,
        memory_total_bytes: 100,
        observed_at: observed_at
      })

    {:ok, host} =
      VirtualizationHost
      |> Ash.Changeset.for_create(:create, host_attrs)
      |> Ash.create(actor: system_actor())

    guest_attrs =
      Map.merge(guest_identity, %{
        provider: "proxmox",
        host_id: host.id,
        device_uid: guest_uid,
        name: "dashboard-vm-#{unique}",
        guest_type: "vm",
        vmid: 100,
        status: "running",
        cpu_ratio: 0.42,
        memory_used_bytes: 1,
        memory_total_bytes: 4,
        disk_used_bytes: 2,
        disk_total_bytes: 10,
        observed_at: observed_at
      })

    {:ok, _guest} =
      VirtualizationGuest
      |> Ash.Changeset.for_create(:create, guest_attrs)
      |> Ash.create(actor: system_actor())

    # Created before the fuller one, so taking the first row would name the
    # wrong datastore.
    {:ok, _roomy_datastore} =
      VirtualizationDatastore
      |> Ash.Changeset.for_create(:create, %{
        provider: "proxmox",
        provider_ref: "proxmox:datastore:dashboard-pve-#{unique}:archive-dir",
        host_id: host.id,
        name: "archive-dir",
        storage_type: "dir",
        used_bytes: 10,
        total_bytes: 1000,
        observed_at: observed_at
      })
      |> Ash.create(actor: system_actor())

    {:ok, _datastore} =
      VirtualizationDatastore
      |> Ash.Changeset.for_create(:create, %{
        provider: "proxmox",
        provider_ref: "proxmox:datastore:dashboard-pve-#{unique}:local-zfs",
        host_id: host.id,
        name: "local-zfs",
        storage_type: "zfspool",
        used_bytes: 92,
        total_bytes: 100,
        observed_at: observed_at
      })
      |> Ash.create(actor: system_actor())

    {:ok, _storage} =
      VirtualizationStorageSystem
      |> Ash.Changeset.for_create(:create, %{
        provider: "proxmox",
        provider_ref: "proxmox:ceph:dashboard-pve-#{unique}",
        host_id: host.id,
        name: "Ceph",
        storage_system_type: "ceph",
        health: "HEALTH_WARN",
        observed_at: observed_at
      })
      |> Ash.create(actor: system_actor())

    unique
  end

  def retained_alert! do
    observed_at =
      DateTime.utc_now()
      |> DateTime.shift(day: -2)
      |> DateTime.truncate(:second)

    alert =
      alert_fixture(%{
        title: "Older retained alert",
        severity: :critical,
        description: "Still retained in the alert stream"
      })

    %{num_rows: 1} =
      Repo.query!(
        """
        UPDATE platform.alerts
        SET triggered_at = $2, created_at = $2
        WHERE id = $1
        """,
        [Ecto.UUID.dump!(alert.id), observed_at]
      )

    alert
  end
end

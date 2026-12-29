defmodule ServiceRadar.Inventory.Identity.FenceEnforcementTest.Fixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  # An address-only device: DeviceWrites adopts it for a strong-identified write at
  # its address (a provisional IP seed), remapping the write onto it.
  def address_only_holder!(ctx) do
    uid = "sr:" <> Ecto.UUID.generate()
    ip = unique_ip()

    {:ok, _} =
      Device
      |> Ash.Changeset.for_create(:create, %{uid: uid, ip: ip})
      |> Ash.create(actor: ctx.actor)

    track_device(ctx, uid)
    %{uid: uid, ip: ip}
  end

  # Runs `fun` once, in another process (its own connection, committing on its own),
  # after DeviceWrites has chosen its active-IP holders and before it writes.
  def once_before_write(fun) do
    run = once_fun(fn -> fun |> Task.async() |> Task.await(30_000) end)

    Application.put_env(:serviceradar_core, :device_writes_test_hooks, %{
      after_active_ip_precheck: run
    })
  end

  def agent_attrs(agent_id, ip) do
    %{
      hostname: agent_id,
      os: "linux",
      arch: "amd64",
      partition: "default",
      source_ip: ip,
      capabilities: [],
      host_macs: []
    }
  end

  def seed!(%{actor: actor} = ctx, name) do
    integration_id = "#{name}-#{System.unique_integer([:positive])}"
    ip = unique_ip()

    assert :ok = ingest(actor, [update(integration_id, ip, name, nil)])

    uid = owner(integration_id, actor)
    track_device(ctx, uid)

    %{uid: uid, integration_id: integration_id, ip: ip}
  end

  def ingest(actor, updates), do: SyncIngestor.ingest_updates(updates, actor: actor)

  def update(integration_id, ip, hostname, mac) do
    base = %{
      "ip" => ip,
      "hostname" => hostname,
      "source" => "integration-test",
      "metadata" => %{
        "integration_type" => "test-integration",
        "integration_id" => integration_id
      }
    }

    if mac, do: Map.put(base, "mac", mac), else: base
  end

  # A source that already knows the device by uid (NetBox-style).
  def uid_update(uid, ip, hostname) do
    %{
      "device_id" => uid,
      "ip" => ip,
      "hostname" => hostname,
      "source" => "netbox",
      "metadata" => %{}
    }
  end

  def once(fun), do: hook(once_fun(fun))

  def once_fun(fun) do
    fired = :atomics.new(1, [])

    fn ->
      if :atomics.compare_exchange(fired, 1, 0, 1) == :ok, do: fun.()
    end
  end

  def hook(fun) do
    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sync_ingestor_after_pin: fun
    })
  end

  def merge!(from, to, actor) do
    IdentityReconciler.merge_devices(from, to, actor: actor, reason: "manual_merge")
  end

  def purge!(uid),
    do: DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [%{uid: uid}])

  def device!(uid, actor) do
    {:ok, device} = Device.get_by_uid(uid, true, actor: actor)
    device
  end

  def owner(value, actor) do
    DeviceIdentifier
    |> Ash.Query.filter(identifier_value == ^value)
    |> Ash.read!(actor: actor)
    |> case do
      [%DeviceIdentifier{device_id: uid}] -> uid
      other -> flunk("expected one identifier row for #{value}, got #{inspect(other)}")
    end
  end

  # The shared sandbox rolls back boxed seeds. Running identity teardown there
  # would request exclusive table locks even though nothing was committed.
  def track_device(%{sandbox: :boxed, sandbox_owner: owner}, _uid) when is_pid(owner), do: :ok

  def track_device(%{sandbox: :unboxed}, uid), do: on_exit(fn -> cleanup!(uid) end)

  def cleanup!(uid) do
    Repo.query!("DELETE FROM platform.device_agent_availability WHERE device_uid = $1", [uid])
    Repo.query!("DELETE FROM platform.device_revival_audit WHERE device_uid = $1", [uid])

    TestSupport.delete_device_fixtures!([uid], fn ->
      Repo.query!("DELETE FROM platform.device_identifiers WHERE device_id = $1", [uid])
      Repo.query!("DELETE FROM platform.device_source_observations WHERE device_id = $1", [uid])
    end)

    Repo.query!(
      "DELETE FROM platform.merge_audit WHERE from_device_id = $1 OR to_device_id = $1",
      [uid]
    )

    %{rows: [[0]]} =
      Repo.query!("SELECT count(*) FROM platform.ocsf_devices WHERE uid = $1", [uid])
  end

  def unique_ip do
    n = System.unique_integer([:positive, :monotonic])
    "192.0.2.#{rem(n, 54) + 200}"
  end

  # Invented MAC in the IANA 00:00:5E block, unique for the VM and clear of the
  # 00:00:5E:00:53:xx addresses other suites hard-code (unboxed rows are committed).
  def doc_mac do
    n = [:positive, :monotonic] |> System.unique_integer() |> rem(0x10000)
    <<a, b>> = <<n::16>>

    "00:00:5E:F1:" <>
      Enum.map_join([a, b], ":", &(&1 |> Integer.to_string(16) |> String.pad_leading(2, "0")))
  end
end

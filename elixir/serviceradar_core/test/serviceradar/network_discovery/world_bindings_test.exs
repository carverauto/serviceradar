defmodule ServiceRadar.NetworkDiscovery.WorldBindingsTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.IntegrationIdentity
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Inventory.VirtualizationGuest
  alias ServiceRadar.Inventory.VirtualizationHost
  alias ServiceRadar.Inventory.VirtualizationNetworkInterface
  alias ServiceRadar.NetworkDiscovery.WorldBindings

  @moduletag :integration
  @now ~U[2032-02-04 14:30:00Z]

  setup do
    id = "sr:" <> Ash.UUID.generate()
    create(Device, %{uid: id, hostname: "compute.example.test"})
    %{id: id}
  end

  test "only current operational physical ports are streamed and a rejected page stops publication",
       %{id: id} do
    port(id, 6, "en1", "physical")
    port(id, 7, "br0", "physical")
    port(id, 15, "br-lan", "physical")
    port(id, 8, "down", "physical", %{if_oper_status: 2})
    port(id, 9, "old", "physical", %{timestamp: DateTime.shift(@now, day: -2)})
    port(id, 10, "later", "physical", %{timestamp: DateTime.shift(@now, second: 1)})
    port(id, 12, "lan1.35", "physical")
    port(id, 13, "wg-old", "unknown", %{timestamp: DateTime.shift(@now, day: -3)})
    port(id, 14, "wg-down", "unknown", %{if_oper_status: 2})
    port(id, 11, "duplicate", "physical")
    port(id, 11, "alias", "physical", %{interface_uid: "renamed"})

    assert Enum.sort(rows(id)) == [
             {:ambiguous, id, 11, "alias", "02:12:34:56:78:9a"},
             {:ambiguous, id, 11, "duplicate", "02:12:34:56:78:9a"},
             {:physical, id, 6, "en1", "02:12:34:56:78:9a"}
           ]

    assert {:error, :busy} = WorldBindings.stream(fn _ -> {:error, :busy} end, @now)
  end

  test "tunnel matching requires an active named interface on the owning device", %{id: id} do
    port(id, 19, "wg-red", "unknown")
    port(id, 20, "wg-blue", "virtual")
    port(id, 21, "other", "unknown")
    assert Enum.sort(rows(id)) == [{:tunnel, id, 19, "wg-red"}, {:tunnel, id, 20, "wg-blue"}]

    port(id, 22, "wg-red", "unknown")
    port(id, 22, "wg-old", "unknown", %{interface_uid: "renamed"})

    assert Enum.sort(rows(id)) ==
             Enum.sort([
               {:ambiguous, id, 22, "wg-old", nil},
               {:ambiguous, id, 22, "wg-red", nil},
               {:tunnel, id, 19, "wg-red"},
               {:tunnel, id, 20, "wg-blue"}
             ])
  end

  test "an active physical port without a name still reports its address as contested", %{id: id} do
    port(id, 6, "en1", "physical")
    port(id, 7, nil, "physical")

    assert Enum.sort(rows(id)) == [
             {:ambiguous, id, nil, "", "02:12:34:56:78:9a"},
             {:physical, id, 6, "en1", "02:12:34:56:78:9a"}
           ]
  end

  test "an active port without a usable index competes but never supplies a port", %{id: id} do
    port(id, 6, "en1", "physical")
    port(id, 19, "wg-red", "unknown")
    usable = [{:physical, id, 6, "en1", "02:12:34:56:78:9a"}, {:tunnel, id, 19, "wg-red"}]

    unindexed = fn name, kind, attrs ->
      port(id, nil, name, kind, Map.put(attrs, :interface_uid, "ifname:#{name}"))
    end

    unindexed.("down", "physical", %{if_oper_status: 2})
    unindexed.("old", "physical", %{timestamp: DateTime.shift(@now, day: -2)})
    unindexed.("br0", "physical", %{})
    unindexed.("lo", "loopback", %{})
    assert Enum.sort(rows(id)) == Enum.sort(usable)

    competitors =
      for {index, name} <- [{nil, "en2"}, {0, "en3"}, {-1, "en4"}, {2_147_483_648, "en5"}] do
        unindexed.(name, "physical", %{if_index: index})
        {:ambiguous, id, nil, name, "02:12:34:56:78:9a"}
      end

    unindexed.("wg-red", "unknown", %{})

    assert Enum.sort(rows(id)) ==
             Enum.sort(competitors ++ [{:ambiguous, id, nil, "wg-red", nil}] ++ usable)
  end

  test "only the sole configured NIC of a running guest on its own host may supply a port", %{
    id: id
  } do
    {:ok, fields} =
      IntegrationIdentity.proxmox_v3_fields(
        Ash.UUID.generate(),
        Ash.UUID.generate(),
        "example",
        "node",
        "compute"
      )

    host =
      create(
        VirtualizationHost,
        Map.merge(fields, %{
          provider: "proxmox",
          name: "compute.example.test",
          device_uid: id,
          observed_at: @now,
          status: "online"
        })
      )

    vm = guest(host, "vm", 742, "running")
    container = guest(host, "container", 846, "running")
    stopped = guest(host, "vm", 851, "stopped")
    nic(vm, "net3")
    nic(vm, nil)
    nic(container, "net1")
    nic(stopped, "net0")
    port(id, 44, "tap742i3", "virtual")
    port(id, 45, "veth846i1", "virtual")
    port(id, 46, "tap851i0", "virtual")
    port(id, 47, "tap742i0", "virtual")

    vm_row = {:guest, id, 44, "tap742i3", vm.device_uid}
    container_row = {:guest, id, 45, "veth846i1", container.device_uid}
    assert Enum.sort(rows(id)) == [vm_row, container_row]

    unindexed = %{interface_uid: "ifname:tap742i3"}
    port(id, nil, "tap742i3", "virtual", Map.put(unindexed, :if_oper_status, 2))
    assert Enum.sort(rows(id)) == [vm_row, container_row]

    other = guest(host, "vm", 743, "running")
    nic(other, "net0")
    port(id, 49, "tap743i0", "virtual")
    other_row = {:guest, id, 49, "tap743i0", other.device_uid}
    assert Enum.sort(rows(id)) == [vm_row, container_row, other_row]
    port(id, nil, "tap743i0", "virtual", %{interface_uid: "ifname:tap743i0"})
    assert Enum.sort(rows(id)) == [vm_row, container_row]

    port(id, 48, "veth846i1", "virtual")
    port(id, 48, "renamed", "virtual", %{interface_uid: "renamed"})
    contested = List.duplicate({:ambiguous, id, 48, "", nil}, 2)
    assert Enum.sort(rows(id)) == contested ++ [vm_row]

    nic(vm, "net5")
    assert rows(id) == contested
    assert rows(id, DateTime.shift(@now, minute: 31)) == contested
  end

  defp rows(id, now \\ @now) do
    owner = self()
    ref = make_ref()

    assert :ok =
             WorldBindings.stream(
               fn page ->
                 assert length(page) <= 500
                 send(owner, {ref, Enum.filter(page, &(elem(&1, 1) == id))})
                 :ok
               end,
               now
             )

    received(ref, [])
  end

  defp received(ref, all) do
    receive do
      {^ref, batch} -> received(ref, all ++ batch)
    after
      0 -> all
    end
  end

  defp port(id, index, name, kind, attrs \\ %{}) do
    create(
      Interface,
      Map.merge(
        %{
          device_id: id,
          interface_uid: "ifindex:#{index}",
          if_index: index,
          if_name: name,
          timestamp: @now,
          if_oper_status: 1,
          interface_kind: kind,
          if_phys_address: "02:12:34:56:78:9a"
        },
        attrs
      )
    )
  end

  defp guest(host, type, number, status) do
    id = "sr:" <> Ash.UUID.generate()
    create(Device, %{uid: id, hostname: "guest#{number}.example.test"})
    kind = IntegrationIdentity.proxmox_guest_kind(type)

    {:ok, fields} =
      IntegrationIdentity.proxmox_v3_fields(
        host.integration_id,
        host.controller_id,
        host.native_cluster_id,
        kind,
        to_string(number)
      )

    create(
      VirtualizationGuest,
      Map.merge(fields, %{
        provider: "proxmox",
        host_id: host.id,
        device_uid: id,
        guest_type: type,
        vmid: number,
        status: status,
        observed_at: @now
      })
    )
  end

  defp nic(guest, slot) do
    create(VirtualizationNetworkInterface, %{
      provider: "proxmox",
      provider_ref: Ash.UUID.generate(),
      host_id: guest.host_id,
      guest_id: guest.id,
      device_uid: guest.device_uid,
      name: slot || "observed",
      observed_at: @now,
      metadata: %{"config_key" => slot}
    })
  end

  defp create(resource, attrs) do
    resource
    |> Ash.Changeset.for_create(:create, attrs, actor: SystemActor.system(:topology_world_test))
    |> Ash.create!()
  end
end

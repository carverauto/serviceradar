defmodule ServiceRadar.Inventory.Identity.AgentHostRelinkTest do
  @moduledoc """
  An agent's link follows its own hardware (`AgentHostRelink`): when the stored link names one
  device and the check-in's MACs name another, known to be a different machine, the check-in
  moves the link instead of confirming it forever.

  The tests drive `AgentGatewaySync.ensure_device_for_agent/2`, the only caller, and read back
  the identifier rows, the device and agent records, and the recorded decisions.
  """

  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.AgentGatewaySync
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.AgentHostRelink
  alias ServiceRadar.Inventory.IdentityDecision
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.MergeAudit
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  # The stored link names `linked`, a virtual machine; the agent's NIC is registered on `host`,
  # another virtual machine of the same cluster.
  setup do
    ctx = %{
      actor: SystemActor.system(:agent_host_relink_test),
      agent_id: "agent-relink-#{System.unique_integer([:positive])}",
      agent_mac: universal_mac()
    }

    linked = device!(ctx, "host01.example.com", agent_id: ctx.agent_id)
    identifier!(ctx, linked, :agent_id, ctx.agent_id)
    identifier!(ctx, linked, :mac, universal_mac())
    identifier!(ctx, linked, :integration_id, guest_id(101))

    host = device!(ctx, "host02.example.com")
    identifier!(ctx, host, :mac, ctx.agent_mac)
    identifier!(ctx, host, :integration_id, guest_id(102))

    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{uid: ctx.agent_id, name: ctx.agent_id, device_uid: linked},
      actor: ctx.actor
    )
    |> Ash.create!()

    {:ok, Map.merge(ctx, %{linked: linked, host: host})}
  end

  test "a link to a different machine moves to the device holding the agent's MAC, once", ctx do
    %{agent_id: agent_id, linked: linked, host: host} = ctx
    revisions = {revision(ctx, linked), revision(ctx, host)}

    assert {:ok, landed} = check_in(ctx, [ctx.agent_mac])

    assert %{
             landed: landed,
             identifier: holder(ctx, agent_id),
             linked_owner: device(ctx, linked).agent_id,
             host_owner: device(ctx, host).agent_id,
             agent_device: agent_device(ctx),
             decisions: recorded(ctx, linked)
           } == %{
             landed: host,
             identifier: host,
             linked_owner: nil,
             host_owner: agent_id,
             agent_device: host,
             # The conflict is gone before resolution sees it: no merge was tried or refused.
             decisions: []
           }

    {linked_before, host_before} = revisions
    assert revision(ctx, linked) > linked_before
    assert revision(ctx, host) > host_before

    # "unmerge" keeps the row from redirecting the released device to the agent's host.
    assert [%MergeAudit{from_device_id: ^linked, to_device_id: ^host, reason: "unmerge"} = audit] =
             audits(ctx, linked)

    assert %{"agent_uid" => ^agent_id, "guard" => "distinct_guest_identity"} = audit.details

    settled = state(ctx)
    assert {:ok, ^host} = check_in(ctx, [ctx.agent_mac])
    assert state(ctx) == settled
  end

  test "a host bound to another agent is not taken, and the refusal is recorded", ctx do
    other_agent = "agent-other-#{System.unique_integer([:positive])}"
    identifier!(ctx, ctx.host, :agent_id, other_agent)

    assert_link_kept(ctx, [ctx.agent_mac])
    assert holder(ctx, other_agent) == ctx.host

    assert %IdentityDecision{decision_kind: :policy_block, evidence: evidence} =
             Enum.find(
               decisions(ctx, ctx.host),
               &(&1.reason == "agent_host_held_by_other_agent")
             )

    assert %{"agent_uid" => agent_id, "other_agents" => [^other_agent]} = evidence
    assert agent_id == ctx.agent_id
  end

  test "a host whose record names another agent is not taken", ctx do
    other_agent = "agent-other-#{System.unique_integer([:positive])}"

    {:ok, _} =
      ctx
      |> device(ctx.host)
      |> Ash.Changeset.for_update(:gateway_sync, %{agent_id: other_agent})
      |> Ash.update(actor: ctx.actor)

    assert_link_kept(ctx, [ctx.agent_mac])
    assert device(ctx, ctx.host).agent_id == other_agent
  end

  test "MACs held by two other devices are ambiguous", ctx do
    third = device!(ctx, "host03.example.com")
    third_mac = universal_mac()
    identifier!(ctx, third, :mac, third_mac)
    identifier!(ctx, third, :integration_id, guest_id(103))

    assert_link_kept(ctx, [ctx.agent_mac, third_mac])
  end

  test "a linked device that holds one of the agent's MACs keeps the agent", ctx do
    linked_nic = universal_mac()
    identifier!(ctx, ctx.linked, :mac, linked_nic)

    assert_link_kept(ctx, [ctx.agent_mac, linked_nic])
  end

  test "a deleted device holding the agent's MAC takes no link and stays deleted", ctx do
    {:ok, _} =
      ctx |> device(ctx.host) |> Device.soft_delete("operator_delete", "test", actor: ctx.actor)

    assert_link_kept(ctx, [ctx.agent_mac])
    assert %Device{deleted_at: %DateTime{}} = device(ctx, ctx.host)
  end

  test "a deleted device holding another of the MACs does not make them ambiguous", ctx do
    host = ctx.host
    deleted = device!(ctx, "host03.example.com")
    deleted_mac = universal_mac()
    identifier!(ctx, deleted, :mac, deleted_mac)

    {:ok, _} =
      ctx |> device(deleted) |> Device.soft_delete("operator_delete", "test", actor: ctx.actor)

    assert {:moved, ^host} = follow_hardware(ctx, [ctx.agent_mac, deleted_mac])
  end

  test "a locally administered or multicast MAC never moves the link", ctx do
    for prefix <- ["02", "01"] do
      mac = prefix <> String.slice(universal_mac(), 2, 10)
      identifier!(ctx, ctx.host, :mac, mac)

      assert_link_kept(ctx, [mac])

      # The check-in already leaves such a MAC out; the step refuses one on its own as well.
      update = %{
        mac: nil,
        mac_addresses: [mac],
        partition: "default",
        metadata: %{"agent_id" => ctx.agent_id}
      }

      assert :unchanged = AgentHostRelink.follow_hardware(ctx.agent_id, update, ctx.actor)
      assert holder(ctx, ctx.agent_id) == ctx.linked
    end
  end

  test "records not known to be different machines still merge into the agent's device", ctx do
    host = device!(ctx, "host04.example.com")
    mac = universal_mac()
    identifier!(ctx, host, :mac, mac)
    linked = ctx.linked

    assert {:ok, ^linked} = check_in(ctx, [mac])
    assert %Device{deleted_reason: "merged"} = device(ctx, host)
    assert holder(ctx, ctx.agent_id) == linked
  end

  test "a host that may merge into a multi-guest linked record merges, and the link stays",
       ctx do
    identifier!(ctx, ctx.linked, :integration_id, guest_id(103))
    host = device!(ctx, "host05.example.com")
    mac = universal_mac()
    identifier!(ctx, host, :mac, mac)
    linked = ctx.linked

    assert {:ok, ^linked} = check_in(ctx, [mac])
    assert %Device{deleted_reason: "merged"} = device(ctx, host)
    assert holder(ctx, ctx.agent_id) == linked
    assert ctx |> audits(linked) |> Enum.filter(&(&1.reason == "unmerge")) == []
  end

  test "a multi-guest host that may not merge into the linked record takes the link", ctx do
    %{agent_id: agent_id, linked: linked, host: host} = ctx

    [guest] =
      DeviceIdentifier
      |> Ash.Query.filter(device_id == ^linked and identifier_type == :integration_id)
      |> Ash.read!(actor: ctx.actor)

    guest
    |> Ash.Changeset.for_update(:reassign_device, %{device_id: host})
    |> Ash.update!(actor: ctx.actor)

    assert {:ok, ^host} = check_in(ctx, [ctx.agent_mac])
    assert holder(ctx, agent_id) == host
    assert agent_device(ctx) == host
    assert device(ctx, linked).agent_id == nil

    assert [%MergeAudit{to_device_id: ^host, reason: "unmerge"} = audit] = audits(ctx, linked)
    assert %{"guard" => "distinct_guest_identity"} = audit.details
  end

  test "another source reporting the same identifiers does not move the link", ctx do
    linked = ctx.linked

    update = %{
      device_id: nil,
      ip: nil,
      mac: ctx.agent_mac,
      partition: "default",
      source: "integration-test",
      metadata: %{"agent_id" => ctx.agent_id}
    }

    assert {:ok, ^linked} = IdentityReconciler.resolve_device_id(update, actor: ctx.actor)
    assert holder(ctx, ctx.agent_id) == linked
    assert agent_device(ctx) == linked
  end

  # The records move together, so nothing reads a half-moved link before the check-in finishes.
  test "the move carries the identifier, the released device and the agent's own link", ctx do
    host = ctx.host

    assert {:moved, ^host} = follow_hardware(ctx)
    assert holder(ctx, ctx.agent_id) == host
    assert device(ctx, ctx.linked).agent_id == nil
    assert agent_device(ctx) == host
  end

  # An identifier can be registered without moving the device's revision, so only planning
  # again under the locks sees this one.
  test "a host another agent takes while the move waits for its locks is not taken", ctx do
    other_agent = "agent-other-#{System.unique_integer([:positive])}"

    register = fn -> identifier!(ctx, ctx.host, :agent_id, other_agent) end

    assert :unchanged =
             after_first_query(~r/FOR NO KEY UPDATE/, register, fn -> follow_hardware(ctx) end)

    assert holder(ctx, other_agent) == ctx.host
    assert holder(ctx, ctx.agent_id) == ctx.linked
    assert device(ctx, ctx.linked).agent_id == ctx.agent_id
    assert agent_device(ctx) == ctx.linked
    assert audits(ctx, ctx.linked) == []
  end

  test "a failed lookup changes nothing", ctx do
    before = state(ctx)
    parent = self()

    # A process outside the test's sandbox cannot check out a connection, so every read it
    # makes fails the way one does when the pool gives out under load.
    spawn(fn -> send(parent, {:relink, follow_hardware(ctx)}) end)

    assert_receive {:relink, :unchanged}, 30_000
    assert state(ctx) == before
  end

  # -- assertions ---------------------------------------------------------------------------

  defp assert_link_kept(ctx, macs) do
    linked = ctx.linked

    assert {:ok, ^linked} = check_in(ctx, macs)
    assert holder(ctx, ctx.agent_id) == linked
    assert device(ctx, linked).agent_id == ctx.agent_id
    assert agent_device(ctx) == linked
    assert audits(ctx, linked) == []
  end

  # Everything the move writes, plus what a repeated conflict would record.
  defp state(ctx) do
    for uid <- [ctx.linked, ctx.host], into: %{agent_device: agent_device(ctx)} do
      {uid,
       %{
         owner: device(ctx, uid).agent_id,
         revision: revision(ctx, uid),
         identifiers: identifiers(ctx, uid),
         audits: length(audits(ctx, uid)),
         decisions: recorded(ctx, uid)
       }}
    end
  end

  # -- reads --------------------------------------------------------------------------------

  defp holder(ctx, agent_id) do
    [identifier] =
      DeviceIdentifier
      |> Ash.Query.filter(identifier_type == :agent_id and identifier_value == ^agent_id)
      |> Ash.read!(actor: ctx.actor)

    identifier.device_id
  end

  defp identifiers(ctx, uid) do
    DeviceIdentifier
    |> Ash.Query.filter(device_id == ^uid)
    |> Ash.read!(actor: ctx.actor)
    |> Enum.map(&{&1.identifier_type, &1.identifier_value})
    |> Enum.sort()
  end

  defp device(ctx, uid) do
    {:ok, %Device{} = device} = Device.get_by_uid(uid, true, actor: ctx.actor)
    device
  end

  defp revision(ctx, uid), do: device(ctx, uid).identity_revision

  defp agent_device(ctx) do
    {:ok, %Agent{device_uid: uid}} = Agent.get_by_uid(ctx.agent_id, actor: ctx.actor)
    uid
  end

  defp decisions(ctx, uid) do
    {:ok, decisions} = IdentityDecision.for_device(uid, actor: ctx.actor)
    decisions
  end

  defp recorded(ctx, uid),
    do: Enum.map(decisions(ctx, uid), &{&1.decision_kind, &1.reason, &1.occurrence_count})

  defp audits(ctx, uid) do
    {:ok, audits} = MergeAudit.get_by_device(uid, actor: ctx.actor)
    audits
  end

  # -- fixtures -----------------------------------------------------------------------------

  defp check_in(ctx, macs),
    do: AgentGatewaySync.ensure_device_for_agent(ctx.agent_id, attrs(ctx, macs))

  defp follow_hardware(ctx, macs \\ nil) do
    macs = macs || [ctx.agent_mac]
    update = AgentGatewaySync.build_device_update_from_agent(ctx.agent_id, attrs(ctx, macs))

    AgentHostRelink.follow_hardware(ctx.agent_id, update, ctx.actor)
  end

  # Runs `fun`, and `side_effect` right after this process's first query matching `pattern`.
  defp after_first_query(pattern, side_effect, fun) do
    matches = :atomics.new(1, [])
    handler = "agent-host-relink-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:service_radar, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if self() == test_pid and query =~ pattern and :atomics.add_get(matches, 1, 1) == 1,
            do: side_effect.()
        end,
        nil
      )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end
  end

  defp attrs(ctx, macs) do
    %{
      hostname: "#{ctx.agent_id}.example.com",
      partition: "default",
      capabilities: [],
      host_macs: macs
    }
  end

  defp device!(ctx, hostname, attrs \\ []) do
    uid = "sr:" <> Ecto.UUID.generate()

    Device
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{uid: uid, hostname: hostname, ip: TestSupport.unique_device_ip()},
        Map.new(attrs)
      )
    )
    |> Ash.create!(actor: ctx.actor)

    uid
  end

  defp identifier!(ctx, uid, type, value) do
    DeviceIdentifier
    |> Ash.Changeset.for_create(:register, %{
      device_id: uid,
      identifier_type: type,
      identifier_value: value,
      partition: "default",
      source: "test"
    })
    |> Ash.create!(actor: ctx.actor)
  end

  defp guest_id(vmid) do
    "proxmox:v3:6f1d3c2a-0b4e-4c7a-9e21-5a8d7f3b1c01:" <>
      "0c9e8d7f-6a5b-4c3d-8e2f-1a0b9c8d7e02:relink01:qemu:#{vmid}"
  end

  # An invented, globally administered MAC, as `device_identifiers` stores one.
  defp universal_mac, do: "001A2C" <> Base.encode16(:crypto.strong_rand_bytes(3))
end

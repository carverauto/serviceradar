defmodule ServiceRadar.SweepJobs.SweepGroupAssignmentIntegrationTest do
  use ServiceRadar.DataCase, async: false

  alias Ash.Error.Invalid
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup

  @moduletag :integration

  setup do
    suffix = System.unique_integer([:positive, :monotonic])
    actor = %{id: Ash.UUID.generate(), email: "operator-#{suffix}@example.test", role: :operator}

    {:ok, actor: actor, suffix: suffix}
  end

  test "an authorized operator persists all-agents and selected-agent assignments", %{
    actor: actor,
    suffix: suffix
  } do
    agent_a = register_agent("agent-a-#{suffix}", actor)
    agent_b = register_agent("agent-b-#{suffix}", actor)
    agent_c = register_agent("agent-c-#{suffix}", actor)
    agent_z = register_agent("agent-z-#{suffix}", actor)

    {:ok, all_agents} = create_group("All #{suffix}", %{agent_ids: []}, actor)

    assert %{agent_ids: [], agent_id: nil} = all_agents

    {:ok, selected} =
      create_group(
        "Selected #{suffix}",
        %{agent_ids: [agent_b.uid, agent_a.uid]},
        actor
      )

    assert %{agent_ids: agent_ids, agent_id: agent_id} = selected
    assert agent_ids == [agent_a.uid, agent_b.uid]
    assert agent_id == agent_a.uid

    assert {:ok, kept_selection} = update_group(selected, %{agent_id: agent_c.uid}, actor)
    assert kept_selection.agent_ids == [agent_a.uid, agent_b.uid]
    assert kept_selection.agent_id == agent_a.uid

    assert {:ok, one_agent} =
             update_group(kept_selection, %{agent_ids: [agent_a.uid]}, actor)

    assert {:ok, reassigned} = update_group(one_agent, %{agent_id: agent_c.uid}, actor)
    assert reassigned.agent_ids == [agent_c.uid]
    assert reassigned.agent_id == agent_c.uid

    assert {:ok, many_agents} =
             update_group(reassigned, %{agent_ids: [agent_c.uid, agent_b.uid]}, actor)

    assert many_agents.agent_ids == [agent_b.uid, agent_c.uid]
    assert many_agents.agent_id == agent_b.uid

    assert {:ok, same_first_member} =
             update_group(
               many_agents,
               %{agent_ids: [agent_z.uid, agent_b.uid, agent_c.uid]},
               actor
             )

    assert same_first_member.agent_ids == [agent_b.uid, agent_c.uid, agent_z.uid]
    assert same_first_member.agent_id == agent_b.uid

    assert {:ok, all_agents_after_update} =
             update_group(same_first_member, %{agent_ids: []}, actor)

    assert all_agents_after_update.agent_ids == []
    assert is_nil(all_agents_after_update.agent_id)
  end

  test "a legacy scalar assignment becomes a one-agent canonical assignment", %{
    actor: actor,
    suffix: suffix
  } do
    agent = register_agent("agent-legacy-#{suffix}", actor)

    assert {:ok, group} = create_group("Legacy #{suffix}", %{agent_id: agent.uid}, actor)
    assert group.agent_ids == [agent.uid]
    assert group.agent_id == agent.uid
  end

  test "an unknown newly selected agent is rejected for the authorized operator", %{
    actor: actor,
    suffix: suffix
  } do
    first_missing = "agent-missing-a-#{suffix}"
    later_missing = "agent-missing-z-#{suffix}"

    assert {:error, %Invalid{errors: errors}} =
             create_group(
               "Missing #{suffix}",
               %{agent_ids: [later_missing, first_missing]},
               actor
             )

    assert Enum.any?(
             errors,
             &(&1.field == :agent_ids and
                 &1.message == "agent '#{first_missing}' not found")
           )
  end

  test "an unresolved legacy member survives an unrelated update", %{actor: actor, suffix: suffix} do
    known = register_agent("agent-known-#{suffix}", actor)
    {:ok, group} = create_group("Stale #{suffix}", %{agent_ids: [known.uid]}, actor)
    stale_uid = "agent-stale-#{suffix}"
    {:ok, group_id} = Ecto.UUID.dump(group.id)

    assert %{num_rows: 1} =
             Repo.query!(
               """
               UPDATE platform.sweep_groups
               SET agent_ids = $1, agent_id = $2
               WHERE id = $3::uuid
               """,
               [[stale_uid], stale_uid, group_id]
             )

    {:ok, stale_group} = Ash.get(SweepGroup, group.id, actor: actor)

    assert {:ok, updated_group} =
             stale_group
             |> Ash.Changeset.for_update(:update, %{description: "updated"}, actor: actor)
             |> Ash.update()

    assert updated_group.agent_ids == [stale_uid]
    assert updated_group.agent_id == stale_uid
    assert updated_group.description == "updated"
  end

  test "known agents are accepted regardless of current capability or liveness", %{
    actor: actor,
    suffix: suffix
  } do
    agent = register_agent("agent-offline-#{suffix}", actor)

    assert agent.capabilities == []
    assert agent.status == :connecting

    assert {:ok, group} = create_group("Offline #{suffix}", %{agent_ids: [agent.uid]}, actor)
    assert group.agent_ids == [agent.uid]
  end

  test "one query validates a 1,000-agent newly selected set", %{
    actor: actor,
    suffix: suffix
  } do
    agent_ids =
      for index <- 1..1_000, do: "agent-batch-#{suffix}-#{index}"

    assert {1_000, nil} =
             Repo.insert_all(
               "ocsf_agents",
               Enum.map(agent_ids, &%{uid: &1}),
               prefix: "platform"
             )

    handler_id = {__MODULE__, :agent_query_count, suffix}
    test_pid = self()
    telemetry_event = Repo.config() |> Keyword.fetch!(:telemetry_prefix) |> Kernel.++([:query])

    :telemetry.attach(
      handler_id,
      telemetry_event,
      fn _event, _measurements, metadata, %{test_pid: test_pid} ->
        if String.contains?(metadata.query, "ocsf_agents") do
          send(test_pid, :agent_lookup_query)
        end
      end,
      %{test_pid: test_pid}
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, group} =
             create_group("Batch #{suffix}", %{agent_ids: Enum.reverse(agent_ids)}, actor)

    assert group.agent_ids == Enum.sort(agent_ids)
    assert drain_agent_lookup_query_count(0) == 1
  end

  test "an assignment update records the previous scanners and the actor", %{
    actor: actor,
    suffix: suffix
  } do
    agent_a = register_agent("agent-audit-a-#{suffix}", actor)
    agent_b = register_agent("agent-audit-b-#{suffix}", actor)
    agent_c = register_agent("agent-audit-c-#{suffix}", actor)

    {:ok, group} =
      create_group(
        "Audit #{suffix}",
        %{agent_ids: [agent_a.uid, agent_b.uid]},
        actor
      )

    {:ok, updated} =
      update_group(group, %{agent_ids: [agent_c.uid, agent_b.uid]}, actor)

    assert updated.agent_ids == [agent_b.uid, agent_c.uid]

    [first] = assignment_versions(group.id, "update")
    assert first.actor_id == to_string(actor.id)
    assert first.action_inputs["actor_id"] == to_string(actor.id)
    assert first.action_inputs["actor"]["id"] == to_string(actor.id)
    assert first.action_inputs["actor"]["email"] == actor.email
    assert assignment_delta(first.changes) == {[agent_a.uid], [agent_c.uid]}

    {:ok, narrowed} = update_group(updated, %{agent_ids: [agent_c.uid]}, actor)
    [still_first, second] = assignment_versions(group.id, "update")
    assert still_first == first
    assert assignment_delta(second.changes) == {[agent_b.uid], []}
    assert narrowed.agent_ids == [agent_c.uid]

    assert {:ok, _ran} =
             narrowed
             |> Ash.Changeset.for_update(:record_execution, %{}, actor: actor)
             |> Ash.update()

    assert assignment_versions(group.id, "record_execution") == []
    assert assignment_versions(group.id, "update") == [still_first, second]
  end

  test "enabling emit_availability_events turns on deployment transition_events without overriding later mutes",
       %{actor: actor, suffix: suffix} do
    set_transition_events!(false)

    {:ok, group} =
      create_group("Events Off #{suffix}", %{emit_availability_events: false}, actor)

    refute transition_events_enabled?()

    {:ok, enabled} = update_group(group, %{emit_availability_events: true}, actor)
    assert enabled.emit_availability_events
    assert transition_events_enabled?()

    # An explicit deployment mute must not be undone by an unrelated sweep group edit.
    set_transition_events!(false)
    {:ok, edited} = update_group(enabled, %{description: "updated #{suffix}"}, actor)
    assert edited.emit_availability_events
    refute transition_events_enabled?()

    {:ok, created_enabled} =
      create_group("Events On #{suffix}", %{emit_availability_events: true}, actor)

    assert created_enabled.emit_availability_events
    assert transition_events_enabled?()
  end

  defp set_transition_events!(enabled?) do
    Repo.query!(
      "UPDATE platform.availability_settings SET transition_events = $1 WHERE singleton",
      [enabled?]
    )
  end

  defp transition_events_enabled? do
    %{rows: [[enabled?]]} =
      Repo.query!("SELECT transition_events FROM platform.availability_settings WHERE singleton")

    enabled?
  end

  defp assignment_versions(group_id, action) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT version_action_name, actor_id, changes, version_action_inputs
        FROM platform.sweep_group_versions
        WHERE version_source_id = ($1::text)::uuid
          AND version_action_name = $2
        ORDER BY version_inserted_at ASC, id ASC
        """,
        [to_string(group_id), action]
      )

    Enum.map(rows, fn [action_name, actor_id, changes, action_inputs] ->
      %{action: action_name, actor_id: actor_id, changes: changes, action_inputs: action_inputs}
    end)
  end

  # FullDiff persists array items as %{"added"/"removed"/"unchanged" => value}
  # maps (each with an "index" map) under %{"to" => [...]} -- see
  # AshPaperTrail.ChangeBuilders.FullDiff.ListChange. There are no per-item
  # "from"/"to" keys.
  defp assignment_delta(%{"agent_ids" => %{"to" => items}}) when is_list(items) do
    removed = for %{"removed" => uid} <- items, is_binary(uid), do: uid
    added = for %{"added" => uid} <- items, is_binary(uid), do: uid
    {Enum.sort(removed), Enum.sort(added)}
  end

  defp create_group(name, attrs, actor) do
    SweepGroup
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{name: name, partition: "default", interval: "15m"}, attrs),
      actor: actor
    )
    |> Ash.create()
  end

  defp register_agent(uid, actor) do
    assert {:ok, agent} =
             Agent
             |> Ash.Changeset.for_create(:register, %{uid: uid}, actor: actor)
             |> Ash.create()

    agent
  end

  defp update_group(group, attrs, actor) do
    group
    |> Ash.Changeset.for_update(:update, attrs, actor: actor)
    |> Ash.update()
  end

  defp drain_agent_lookup_query_count(count) do
    receive do
      :agent_lookup_query -> drain_agent_lookup_query_count(count + 1)
    after
      0 -> count
    end
  end
end

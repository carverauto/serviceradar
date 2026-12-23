defmodule ServiceRadar.Plugins.WasmPluginRolloutBaselineDbTest do
  @moduledoc """
  Updating a Wasm plugin that was already unhealthy before the update, and
  candidates an earlier rollout blamed without checking that.
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.TestSupport.WasmPluginRolloutFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Plugins.AddonRollout
  alias ServiceRadar.Plugins.AddonRolloutCoordinator

  @moduletag :integration

  @system SystemActor.system(:wasm_plugin_rollout_baseline_db_test)

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, rollout_context!()}
  end

  test "a plugin that already failed updates, and is not recorded as verified", ctx do
    member = manual_member!(ctx)
    result!(member, ctx.previous, "UNKNOWN", at(ctx, -60))
    rollout = start!(ctx, member)

    result!(member, ctx.candidate, "UNKNOWN", at(ctx, 1))
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 2))

    assert %{state: :completed} = reload(rollout)
    assert assignment(member).plugin_package_id == ctx.candidate.id
    assert %{state: :promoted, reason_code: "unhealthy_before_update"} = target(rollout, member)
  end

  test "only the previous package's results from before the update excuse the candidate", ctx do
    member = manual_member!(ctx)
    result!(member, ctx.previous, "UNKNOWN", at(ctx, -120))
    result!(member, ctx.previous, "OK", at(ctx, -60))
    rollout = start!(ctx, member)

    # The agent flushed a last result of the previous package after the update
    # started.
    result!(member, ctx.previous, "UNKNOWN", at(ctx, 1))
    result!(member, ctx.candidate, "UNKNOWN", at(ctx, 2))
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 3))

    assert %{state: :rolling_back, blocked_reason: "candidate_reported_unhealthy"} =
             reload(rollout)

    assert %{plugin_package_id: stable_id, rollout_plugin_package_id: nil} = assignment(member)
    assert stable_id == ctx.previous.id
  end

  test "a candidate blamed without the comparison is tried once more, and only once", ctx do
    member =
      member!(ctx, "agent-#{ctx.unique}-tracking", "manual", nil,
        update_policy: "track_latest_approved"
      )

    legacy = rolled_back_without_comparison!(ctx, member)
    reconcile!(ctx, 0)

    assert [%AddonRollout{state: :running, trigger: :track_latest} = retry] =
             :assignment |> rollouts(member) |> Enum.reject(&(&1.id == legacy.id))

    result!(member, ctx.candidate, "UNKNOWN", at(ctx, 1))
    reconcile!(ctx, 2)
    result!(member, ctx.previous, "OK", at(ctx, 3))
    reconcile!(ctx, 4)
    assert %{state: :rolled_back} = reload(retry)

    reconcile!(ctx, 5)

    assert :assignment |> rollouts(member) |> Enum.map(& &1.id) |> Enum.sort() ==
             Enum.sort([legacy.id, retry.id])
  end

  defp start!(ctx, member) do
    {:ok, rollout} =
      AddonRolloutCoordinator.start(assignment(member), ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 0)
      )

    rollout
  end

  # The row an earlier release left: its policy records no comparison.
  defp rolled_back_without_comparison!(ctx, member) do
    AddonRollout
    |> Ash.Changeset.for_create(:create, %{
      artifact_kind: :wasm_plugin,
      addon_id: ctx.candidate.plugin_id,
      source_type: :assignment,
      source_id: member.id,
      previous_plugin_package_id: ctx.previous.id,
      candidate_plugin_package_id: ctx.candidate.id,
      state: :rolled_back,
      policy: %{"soak_seconds" => 300, "on_no_evidence" => "pass_after_soak"},
      blocked_reason: "candidate_reported_unhealthy",
      completed_at: at(ctx, -300)
    })
    |> Ash.create!(actor: @system)
  end
end

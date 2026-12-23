defmodule ServiceRadar.Camera.LiveBudgetDbTest do
  @moduledoc """
  The per-viewer live camera limit, as `RelaySessionManager` enforces it
  (OpenSpec `add-camera-walls-and-dashboard-catalog`, camera-walls "The server
  issues a live budget per viewer").
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.Test.CameraAccessFixtures, only: [user!: 1]
  import ServiceRadar.Test.CameraLifecycleFixtures, only: [create_source!: 2, system_actor: 0]

  alias ServiceRadar.Camera.LiveBudget
  alias ServiceRadar.Camera.LiveBudgetSettings
  alias ServiceRadar.Camera.RelaySessionManager
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.Repo
  alias ServiceRadar.Test.CameraRelayFixtures
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    %{viewer: viewer()}
  end

  test "a 64-tile page with a budget of 16 opens at most 16 sessions", ctx do
    set_limit!(16)
    cameras = for _ <- 1..64, do: camera!()

    results = Enum.map(cameras, &open(&1, ctx.viewer))

    {opened, refused} = Enum.split_with(results, &match?({:ok, _}, &1))
    assert length(opened) == 16
    assert Enum.uniq(refused) == [{:error, :live_budget_exhausted}]
    assert {:ok, %{limit: 16, in_use: 16, available: 0}} = LiveBudget.status(ctx.viewer)

    # A refusal leaves no relay behind.
    assert cameras |> Enum.flat_map(&CameraRelayFixtures.sessions/1) |> length() == 16
  end

  test "watching the same camera again takes no more budget", ctx do
    set_limit!(1)
    camera = camera!()

    {:ok, session} = open(camera, ctx.viewer)
    assert {:ok, %{id: id}} = open(camera, ctx.viewer)
    assert id == session.id
    assert :ok = LiveBudget.hold(ctx.viewer, session.id, "tab-1")
    assert :ok = LiveBudget.hold(ctx.viewer, session.id, "tab-2")
    assert {:ok, %{in_use: 1}} = LiveBudget.status(ctx.viewer)

    # The other tab still plays it.
    assert :ok = LiveBudget.release(ctx.viewer, session.id, "tab-1")
    assert {:error, :live_budget_exhausted} = open(camera!(), ctx.viewer)
    assert :ok = LiveBudget.release(ctx.viewer, session.id, "tab-2")
    assert {:ok, _session} = open(camera!(), ctx.viewer)
  end

  test "each viewer of a shared session spends their own budget; the system spends none", ctx do
    set_limit!(1)
    camera = camera!()
    other = viewer()

    for _ <- 1..2, do: assert({:ok, _session} = open(camera!(), system_actor()))
    assert {:ok, session} = open(camera, ctx.viewer)
    assert {:ok, %{id: shared}} = open(camera, other)
    assert shared == session.id

    assert {:error, :live_budget_exhausted} = open(camera!(), other)
  end

  test "a session that failed, or whose media lease lapsed, stops counting", ctx do
    set_limit!(1)
    {:ok, failed} = open(camera!(), ctx.viewer)
    sql!("UPDATE platform.camera_relay_sessions SET status = 'failed' WHERE id = $1", failed.id)
    {:ok, lapsed} = open(camera!(), ctx.viewer)

    sql!(
      "UPDATE platform.camera_relay_sessions SET lease_expires_at = now() - interval '1 second' WHERE id = $1",
      lapsed.id
    )

    assert {:ok, _session} = open(camera!(), ctx.viewer)
  end

  test "an agent that refuses the open costs no budget", ctx do
    set_limit!(1)

    assert {:error, :agent_busy} =
             open(camera!(), ctx.viewer,
               dispatch_open: fn _, _, _, _ -> {:error, :agent_busy} end
             )

    assert {:ok, %{in_use: 0}} = LiveBudget.status(ctx.viewer)
  end

  test "closing a session others still watch gives the budget back", ctx do
    set_limit!(1)
    camera = camera!()
    {:ok, session} = open(camera, ctx.viewer)

    {:ok, _active} =
      CameraRelayFixtures.activate(camera, session, Ecto.UUID.generate(), %{
        viewer_count: 1,
        viewer_ids: [Ecto.UUID.generate()]
      })

    assert {:ok, %{status: :active}} =
             RelaySessionManager.request_close(session.id, actor: ctx.viewer)

    assert {:ok, %{in_use: 0}} = LiveBudget.status(ctx.viewer)
  end

  test "a claim nobody renews lapses, and its viewer is admitted again only within the limit",
       ctx do
    set_limit!(1)
    {:ok, session} = open(camera!(), ctx.viewer)
    assert :ok = LiveBudget.hold(ctx.viewer, session.id, "tab-1")

    sql!(
      "UPDATE platform.camera_live_claims SET expires_at = now() - interval '1 second' WHERE relay_session_id = $1",
      session.id
    )

    assert {:ok, _session} = open(camera!(), ctx.viewer)
    assert {:error, :live_budget_exhausted} = LiveBudget.hold(ctx.viewer, session.id, "tab-1")

    assert :ok = LiveBudget.prune()

    assert %{rows: [[0]]} =
             sql!(
               "SELECT count(*) FROM platform.camera_live_claims WHERE relay_session_id = $1",
               session.id
             )
  end

  test "lowering the limit keeps running sessions and refuses new ones", ctx do
    set_limit!(2)
    sessions = for _ <- 1..2, do: ctx.viewer |> then(&open(camera!(), &1)) |> elem(1)

    set_limit!(1)

    for session <- sessions,
        do: assert(:ok = LiveBudget.hold(ctx.viewer, session.id, "tab-1"))

    assert {:error, :live_budget_exhausted} = open(camera!(), ctx.viewer)
  end

  test "only recording managers change the limit, within its bounds" do
    manager = %{
      id: "user-manager",
      role: :operator,
      permissions: MapSet.new(["settings.recording.manage"])
    }

    reader = %{manager | permissions: MapSet.new(["settings.recording.view"])}

    assert {:ok, %{per_viewer_live_limit: 24}} =
             LiveBudgetSettings.save_settings(%{per_viewer_live_limit: 24}, actor: manager)

    assert {:ok, %{per_viewer_live_limit: 24}} = LiveBudgetSettings.get_settings(actor: reader)

    assert {:error, %Ash.Error.Forbidden{}} =
             LiveBudgetSettings.save_settings(%{per_viewer_live_limit: 8}, actor: reader)

    for limit <- [0, LiveBudgetSettings.max_limit() + 1] do
      assert {:error, %Ash.Error.Invalid{}} =
               LiveBudgetSettings.save_settings(%{per_viewer_live_limit: limit}, actor: manager)
    end
  end

  defp viewer, do: user!(["devices.cameras.view"])

  defp set_limit!(limit),
    do: LiveBudgetSettings.save_settings!(%{per_viewer_live_limit: limit}, actor: system_actor())

  defp camera! do
    opts = [actor: system_actor()]

    source =
      create_source!("sr:live-budget-#{Ecto.UUID.generate()}", %{
        assigned_gateway_id: "gateway-invented"
      })

    {:ok, profile} =
      StreamProfile.create_profile(%{camera_source_id: source.id, profile_name: "main"}, opts)

    %{source: source, profile: profile, actor: system_actor(), opts: opts}
  end

  defp open(camera, requester, opts \\ []),
    do: CameraRelayFixtures.open(camera, Keyword.merge([actor: requester], opts))

  defp sql!(statement, id), do: Repo.query!(statement, [Ecto.UUID.dump!(id)])
end

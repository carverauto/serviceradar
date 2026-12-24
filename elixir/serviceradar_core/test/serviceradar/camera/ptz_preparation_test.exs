defmodule ServiceRadar.Camera.PtzPreparationTest do
  @moduledoc """
  Preparing a camera for control, against a stand-in for the agent's control
  stream (OpenSpec `add-camera-ptz-control`, camera-ptz-control).
  """

  # The session's supervisors, the PubSub and the permission cache have fixed names.
  use ExUnit.Case, async: false

  import ServiceRadar.Test.CameraPtzFixtures

  alias Monitoring.CameraPtzOpened
  alias Monitoring.CameraPtzPreset
  alias ServiceRadar.Camera.PtzPubSub
  alias ServiceRadar.Camera.PtzSession

  setup do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    if !Process.whereis(ServiceRadar.PubSub),
      do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})

    if !Process.whereis(PtzSession.Supervisor), do: start_supervised!(PtzSession.Supervisor)

    %{target: target(), operator: operator!("user-a", "Operator A"), stream: control_stream!()}
  end

  test "names the camera's presets and gives nobody control", ctx do
    id = ctx.target.camera_source_id
    assert :ok = prepare(ctx)

    assert_receive {:frame, %{session_id: request_id, action: {:prepare, prepare}}}
    assert prepare.plugin_assignment_id == ctx.target.plugin_assignment_id
    assert prepare.vendor_camera_id == ctx.target.vendor_camera_id
    assert PtzSession.controller(id) == nil

    # Only the stream that was asked may answer.
    answer(control_stream!(), request_id, "Forged")
    answer(ctx.stream, request_id, "Loading dock")

    assert_receive {:camera_ptz_prepared, ^id, prepared}
    assert prepared.presets == [%{id: "3", name: "Loading dock"}]

    assert prepared.capabilities == %{"pan_tilt" => true, "zoom" => false, "presets" => true}

    # Someone else may take control meanwhile.
    open!(%{ctx | operator: operator!("user-b", "Operator B")})
    assert next_action(:open)
  end

  test "is refused, with nothing sent, to a viewer who may not move the camera", ctx do
    viewer = %{ctx | operator: operator!("user-viewer", "Viewer", [view()])}
    assert {:error, :forbidden} = prepare(viewer)

    stranger = %{ctx | operator: operator!("user-stranger", "Stranger", [])}
    assert {:error, :not_found} = prepare(stranger)

    refute_received {:frame, _frame}
  end

  test "is refused when the camera or its agent cannot be controlled", ctx do
    missing = %{ctx | target: %{ctx.target | missing_since: ~U[2026-12-01 00:00:00Z]}}
    assert {:error, :camera_missing} = prepare(missing)

    old = fn _agent_id -> {:error, :agent_upgrade_required} end
    assert {:error, :agent_upgrade_required} = prepare(ctx, find_prepare_session: old)

    refute_received {:frame, _frame}
  end

  defp prepare(ctx, opts \\ []) do
    defaults = [
      load_target: fn _id -> {:ok, ctx.target} end,
      find_prepare_session: fn "agent-example" -> {:ok, ctx.stream} end
    ]

    PtzSession.prepare(
      %{actor: ctx.operator},
      ctx.target.camera_source_id,
      Keyword.merge(defaults, opts)
    )
  end

  defp answer(stream, request_id, preset) do
    prepared = %CameraPtzOpened{
      presets: [%CameraPtzPreset{id: "3", name: preset}],
      capabilities_json: ~s({"pan_tilt":true,"zoom":false,"presets":true})
    }

    :ok = PtzPubSub.broadcast_event(event(request_id, 1, {:prepared, prepared}), stream)
  end
end

defmodule ServiceRadar.Camera.PtzSessionDbTest do
  @moduledoc """
  Camera control through stored cameras, device group grants and audit rows
  (OpenSpec `add-camera-ptz-control`, camera-ptz-control).
  """

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Test.CameraAccessFixtures
  import ServiceRadar.Test.CameraPtzFixtures, only: [control_stream!: 0, move: 2, ptz: 0, view: 0]

  alias ServiceRadar.Camera.PtzAudit
  alias ServiceRadar.Camera.PtzSession
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Test.CameraLifecycleFixtures
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    on_exit(&RBAC.invalidate_all_caches/0)
    gate = group!()

    attrs = %{
      ptz_capabilities: %{"pan_tilt" => true, "zoom" => true, "presets" => false},
      discovery_assignment_id:
        CameraLifecycleFixtures.insert_plugin_assignment!(
          "ptz-#{System.unique_integer([:positive])}"
        )
    }

    %{
      gate: gate,
      camera: camera!([gate], attrs),
      elsewhere: camera!([group!()], attrs),
      fixed: camera!([gate]),
      stream: control_stream!()
    }
  end

  test "an operator scoped to a group controls its cameras until the grant is revoked", ctx do
    user = user!(["analytics.view"])
    grant = grant!(user, ctx.gate, [view(), ptz()])

    assert {:error, :not_found} = open(ctx, user, ctx.elsewhere)
    assert_receive {:audited, :refused, {:ok, _row}}
    assert {:error, :ptz_unsupported} = open(ctx, user, ctx.fixed)
    assert_receive {:audited, :refused, {:ok, _row}}

    assert {:ok, session} = open(ctx, user, ctx.camera)
    assert_receive {:frame, %{action: {:open, _open}}}
    assert ["control_taken"] = kinds(ctx.camera)

    :ok = PtzSession.move(session, move("press-1", pan: 50))
    revoke!(user, grant)
    assert {:error, :forbidden} = PtzSession.hold(session, "press-1")

    assert_receive {:frame, %{action: {:close, _close}}}
    assert_receive {:audited, :refused, {:ok, _row}}
    assert_receive {:audited, :control_released, {:ok, _row}}
    assert Enum.sort(kinds(ctx.camera)) == ~w(control_released control_taken refused)
  end

  test "an operator with the fleet-wide keys controls any camera", ctx do
    user = user!([view(), ptz()])

    for camera <- [ctx.camera, ctx.elsewhere] do
      assert {:ok, session} = open(ctx, user, camera)
      :ok = PtzSession.release(session)
      assert_receive {:audited, :control_released, {:ok, _row}}
      assert kinds(camera) == ~w(control_taken control_released)
    end
  end

  defp open(ctx, user, camera) do
    test_pid = self()

    record = fn row ->
      result = PtzAudit.record(row)
      send(test_pid, {:audited, row.event_kind, result})
      result
    end

    # The permissions a web actor carries; the current ones are read from the cache.
    actor = %{
      id: user.id,
      role: user.role,
      email: user.email,
      permissions: RBAC.permissions_for_user(user)
    }

    PtzSession.open(%{actor: actor}, camera.id,
      find_control_session: fn "agent-example" -> {:ok, ctx.stream} end,
      record_audit: record
    )
  end

  defp kinds(camera) do
    {:ok, rows} = PtzAudit.list_for_camera(camera.id, actor: system())
    Enum.map(rows, &to_string(&1.event_kind))
  end
end

defmodule ServiceRadar.Camera.LifecycleDbTest do
  @moduledoc """
  Operator camera removal and restore, and which device restores bring cameras
  back (OpenSpec `add-camera-walls-and-dashboard-catalog`, device-inventory
  "Operators can remove a camera directly", "Device deletion retires the device's
  camera sources" and "Camera readers exclude retired sources by default").
  """

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Test.CameraAccessFixtures, only: [cache_actor!: 1]
  import ServiceRadar.Test.CameraLifecycleFixtures

  alias ServiceRadar.Camera.CameraRecordingPolicies
  alias ServiceRadar.Camera.CameraRecordingPolicy
  alias ServiceRadar.Camera.Lifecycle
  alias ServiceRadar.Camera.RelaySessionManager
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  @operator %{
    id: "user-operator",
    role: :operator,
    permissions: MapSet.new(["devices.view", "devices.cameras.view", "devices.delete"])
  }
  @viewer %{
    id: "user-viewer",
    role: :viewer,
    permissions: MapSet.new(["devices.view", "devices.cameras.view"])
  }

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    Enum.each([@operator, @viewer], &cache_actor!/1)
    :ok
  end

  setup do
    uid = "sr:camera-lifecycle-#{unique()}"
    create_device!(uid)
    %{uid: uid, source: create_source!(uid)}
  end

  test "an operator device restore brings back the cameras its deletion retired, not removed ones",
       ctx do
    removed = create_source!(ctx.uid)
    assert {:ok, _} = Lifecycle.remove(removed.id, actor: @operator)

    soft_delete!(ctx.uid, "ui_delete")
    restore_device!(ctx.uid, :restore, %{allow_retained: true})

    assert {:ok, 1} = Lifecycle.reactivate_device_cameras(ctx.uid, actor: @operator)

    assert %{lifecycle_state: :active} = reload!(ctx.source)
    assert {:retired, :active, "device_restored", "user-operator"} in events(ctx.source)

    assert %{retired_reason: "operator_removed", retired_by: "user-operator"} = reload!(removed)
  end

  for {name, action, args} <- [
        {"a gateway check-in", :gateway_restore, %{}},
        {"a sweep", :restore, %{}}
      ] do
    test "#{name} restoring the device leaves its cameras retired", ctx do
      soft_delete!(ctx.uid, "stale_ephemeral")
      restore_device!(ctx.uid, unquote(action), unquote(Macro.escape(args)))

      assert device!(ctx.uid).deleted_at == nil
      assert %{retired_reason: "device_deleted"} = reload!(ctx.source)
    end
  end

  test "removing a camera needs devices.delete and keeps its device", ctx do
    assert {:error, :forbidden} = Lifecycle.remove(ctx.source.id, actor: @viewer)
    assert %{retired_at: nil} = reload!(ctx.source)

    assert {:ok, %{retired_reason: "operator_removed"}} =
             Lifecycle.remove(ctx.source.id, actor: @operator)

    assert {:error, :already_retired} = Lifecycle.remove(ctx.source.id, actor: @operator)
    assert device!(ctx.uid).deleted_at == nil
  end

  test "restoring a removed camera is refused while its device is deleted", ctx do
    assert {:ok, _} = Lifecycle.remove(ctx.source.id, actor: @operator)
    soft_delete!(ctx.uid, "ui_delete")

    assert {:error, :device_deleted} = Lifecycle.restore(ctx.source.id, actor: @operator)
    assert %{retired_reason: "operator_removed"} = reload!(ctx.source)

    restore_device!(ctx.uid, :restore, %{allow_retained: true})
    assert {:ok, 0} = Lifecycle.reactivate_device_cameras(ctx.uid, actor: @operator)
    assert %{retired_reason: "operator_removed"} = reload!(ctx.source)

    assert {:error, :forbidden} = Lifecycle.restore(ctx.source.id, actor: @viewer)
    assert {:ok, %{retired_at: nil}} = Lifecycle.restore(ctx.source.id, actor: @operator)
    assert {:error, :not_retired} = Lifecycle.restore(ctx.source.id, actor: @operator)
  end

  test "the removed list pages retired cameras, most recently retired first", ctx do
    later = create_source!(ctx.uid)
    assert {:ok, _} = Lifecycle.remove(ctx.source.id, actor: @operator)
    assert {:ok, _} = Lifecycle.remove(later.id, actor: @operator)

    assert {:ok, %Ash.Page.Offset{results: results}} =
             Lifecycle.list_removed(actor: @viewer, limit: 500)

    mine = for %{id: id} <- results, id in [ctx.source.id, later.id], do: id
    assert mine == [later.id, ctx.source.id]
  end

  test "opening a relay of a retired camera is refused", ctx do
    assert {:ok, _} = Lifecycle.remove(ctx.source.id, actor: @operator)

    assert {:error, :camera_retired} =
             RelaySessionManager.request_open(ctx.source.id, Ecto.UUID.generate(),
               actor: system_actor()
             )
  end

  test "a retired camera's continuous policy is no longer recorded", ctx do
    kept = create_source!(ctx.uid)
    policy_ids = Enum.map([ctx.source, kept], &continuous_policy!/1)

    assert {:ok, _} = Lifecycle.remove(ctx.source.id, actor: @operator)

    {:ok, recordable} = CameraRecordingPolicy.list_continuous_for_recording(actor: system_actor())

    recorded =
      for %{id: id, camera_source_id: source_id} <- recordable, id in policy_ids, do: source_id

    assert recorded == [kept.id]
  end

  defp continuous_policy!(source) do
    {:ok, profile} =
      StreamProfile.create_profile(%{camera_source_id: source.id, profile_name: "main"},
        actor: system_actor()
      )

    {:ok, policy} =
      CameraRecordingPolicies.upsert_policy(
        %{
          camera_source_id: source.id,
          stream_profile_id: profile.id,
          mode: :continuous,
          nvr_member: "nvr-0",
          storage: :local_only
        },
        actor: %{
          id: "user-recording-admin",
          role: :admin,
          permissions: MapSet.new(["settings.recording.view", "settings.recording.manage"])
        }
      )

    policy.id
  end

  defp restore_device!(uid, action, args) do
    assert %Ash.BulkResult{status: :success} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(uid == ^uid)
             |> Ash.bulk_update(action, args,
               actor: system_actor(),
               return_errors?: true,
               return_records?: false
             )
  end
end

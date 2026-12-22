defmodule ServiceRadar.Camera.SourceLifecycleDbTest do
  @moduledoc """
  The camera source lifecycle as the database stores it (OpenSpec
  `add-camera-walls-and-dashboard-catalog`, device-inventory "Camera sources
  carry a lifecycle" and "Device deletion retires the device's camera sources").
  The oracle is the spec: a device soft delete, single or bulk, retires its
  cameras in the same statement with an event each; a merge does not; an
  operator removal keeps its reason; the log cannot be rewritten.
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.Test.CameraLifecycleFixtures

  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    uid = "sr:camera-lifecycle-#{unique()}"
    create_device!(uid)
    %{uid: uid, source: create_source!(uid)}
  end

  test "deleting a camera's device retires it with an event, and an operator removal keeps its reason",
       ctx do
    removed =
      ctx.uid
      |> create_source!()
      |> transition!(:retire, %{
        reason: "operator_removed",
        changed_by: "user-operator",
        at: DateTime.utc_now()
      })

    soft_delete!(ctx.uid, "ui_delete", "user-deleter")

    retired = reload!(ctx.source)
    assert retired.lifecycle_state == :retired
    assert retired.retired_reason == "device_deleted"
    assert retired.retired_by == "user-deleter"
    assert %DateTime{} = retired.retired_at
    assert events(retired) == [{:active, :retired, "device_deleted", "user-deleter"}]

    still_removed = reload!(removed)
    assert still_removed.retired_reason == "operator_removed"
    assert still_removed.retired_by == "user-operator"
    assert events(still_removed) == [{:active, :retired, "operator_removed", "user-operator"}]
  end

  test "deleting the device of a vendor-removed camera retires it as device_deleted", ctx do
    transition!(ctx.source, :retire, %{
      reason: "vendor_removed",
      changed_by: "system:test",
      at: DateTime.utc_now()
    })

    soft_delete!(ctx.uid, "ui_delete", "user-deleter")

    assert %{retired_reason: "device_deleted", retired_by: "user-deleter"} = reload!(ctx.source)

    assert Enum.sort(events(ctx.source)) ==
             Enum.sort([
               {:active, :retired, "vendor_removed", "system:test"},
               {:retired, :retired, "device_deleted", "user-deleter"}
             ])
  end

  test "a missing camera retired by a device delete records that it was missing", ctx do
    transition!(ctx.source, :mark_missing, %{changed_by: "system:test", at: DateTime.utc_now()})
    soft_delete!(ctx.uid, "ui_delete")

    retired = reload!(ctx.source)
    assert retired.missing_since == nil
    assert {:missing, :retired, "device_deleted", "user-invented"} in events(retired)
  end

  test "bulk deletion retires the cameras of every deleted device", ctx do
    other_uid = "sr:camera-lifecycle-#{unique()}"
    create_device!(other_uid)
    other = create_source!(other_uid)

    assert :ok =
             Device.bulk_soft_delete([ctx.uid, other_uid], "bulk_delete", actor: system_actor())

    for source <- [ctx.source, other] do
      assert %{retired_reason: "device_deleted"} = reload!(source)
      assert [{:active, :retired, "device_deleted", _actor}] = events(source)
    end
  end

  test "a merge tombstone retires nothing", ctx do
    soft_delete!(ctx.uid, "merged")

    assert %{lifecycle_state: :active, retired_at: nil} = reload!(ctx.source)
    assert events(ctx.source) == []
  end

  # The migration backfills through this function for every device already
  # soft-deleted (not merged) when it runs.
  test "the backfill retires the cameras of an already-deleted device as the migration" do
    uid = "sr:camera-lifecycle-#{unique()}"
    create_device!(uid)
    soft_delete!(uid, "ui_delete")
    # A source whose device was deleted before the trigger existed.
    source = create_source!(uid)

    assert %{rows: [[1]]} =
             Repo.query!("SELECT platform.camera_sources_retire_for_device($1, 'migration')", [
               uid
             ])

    assert %{retired_reason: "device_deleted", retired_by: "migration"} = reload!(source)
    assert events(source) == [{:active, :retired, "device_deleted", "migration"}]
  end

  test "the lifecycle log refuses UPDATE and DELETE, and keeps its source from being deleted",
       ctx do
    soft_delete!(ctx.uid, "ui_delete")
    id = Ecto.UUID.dump!(ctx.source.id)

    for sql <- [
          "UPDATE platform.camera_source_lifecycle_events SET reason = 'x' WHERE camera_source_id = $1",
          "DELETE FROM platform.camera_source_lifecycle_events WHERE camera_source_id = $1"
        ] do
      assert {:error,
              %Postgrex.Error{
                postgres: %{constraint: "camera_source_lifecycle_events_append_only"}
              }} = Repo.query(sql, [id], mode: :savepoint)
    end

    assert {:error,
            %Postgrex.Error{
              postgres: %{constraint: "camera_source_lifecycle_events_camera_source_fkey"}
            }} =
             Repo.query("DELETE FROM platform.camera_sources WHERE id = $1", [id],
               mode: :savepoint
             )

    assert [_retire] = events(ctx.source)
  end

  test "reactivation clears the retirement and the log keeps both transitions", ctx do
    soft_delete!(ctx.uid, "ui_delete")

    ctx.source
    |> reload!()
    |> transition!(:reactivate, %{changed_by: "user-operator", reason: "operator_restore"})

    assert %{lifecycle_state: :active, retired_at: nil, retired_reason: nil, retired_by: nil} =
             reload!(ctx.source)

    assert events(ctx.source) == [
             {:active, :retired, "device_deleted", "user-invented"},
             {:retired, :active, "operator_restore", "user-operator"}
           ]
  end

  test "a transition built from a stale read leaves the newer lifecycle and logs nothing", ctx do
    stale =
      transition!(ctx.source, :mark_missing, %{changed_by: "system:test", at: DateTime.utc_now()})

    transition!(stale, :retire, %{
      reason: "operator_removed",
      changed_by: "user-operator",
      at: DateTime.utc_now()
    })

    assert {:error, %Ash.Error.Invalid{}} =
             stale
             |> Ash.Changeset.for_update(
               :retire,
               %{reason: "vendor_removed", changed_by: "system:test", at: DateTime.utc_now()},
               actor: system_actor()
             )
             |> Ash.update()

    assert %{retired_reason: "operator_removed", retired_by: "user-operator"} =
             reload!(ctx.source)

    assert [{:active, :missing, _, _}, {:missing, :retired, "operator_removed", _}] =
             events(ctx.source)
  end

  test ":viewable leaves retired cameras out and keeps missing ones", ctx do
    missing =
      ctx.uid
      |> create_source!()
      |> transition!(:mark_missing, %{changed_by: "system:test", at: DateTime.utc_now()})

    retired =
      ctx.uid
      |> create_source!()
      |> transition!(:retire, %{
        reason: "vendor_removed",
        changed_by: "system:test",
        at: DateTime.utc_now()
      })

    ids = [ctx.source.id, missing.id, retired.id]

    viewable =
      Source
      |> Ash.Query.for_read(:viewable, %{}, actor: system_actor())
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.load(:lifecycle_state)
      |> Ash.read!()
      |> Map.new(&{&1.id, &1.lifecycle_state})

    assert viewable == %{ctx.source.id => :active, missing.id => :missing}
  end
end

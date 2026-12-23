defmodule ServiceRadar.Camera.PtzAuditDbTest do
  @moduledoc """
  The record of who moved a camera cannot be changed, and is kept for 90 days
  (OpenSpec `add-camera-ptz-control`, "Camera control is audited").
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.Test.CameraLifecycleFixtures

  alias ServiceRadar.Camera.PtzAudit
  alias ServiceRadar.Camera.PtzAuditPruneWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    uid = "sr:camera-ptz-audit-#{unique()}"
    create_device!(uid)
    source = create_source!(uid)

    {:ok, refused} =
      PtzAudit.record(%{
        camera_source_id: source.id,
        event_kind: :refused,
        actor_id: "user-invented",
        reason: "forbidden"
      })

    %{source: source, refused: refused}
  end

  test "a row can be neither changed nor deleted within the retention", ctx do
    id = Ecto.UUID.dump!(ctx.refused.id)

    for sql <- [
          "UPDATE platform.camera_ptz_audits SET reason = 'x' WHERE id = $1",
          "DELETE FROM platform.camera_ptz_audits WHERE id = $1"
        ] do
      assert {:error, %Postgrex.Error{postgres: %{constraint: "camera_ptz_audits_append_only"}}} =
               Repo.query(sql, [id], mode: :savepoint)
    end
  end

  test "the daily prune removes only rows past 90 days", ctx do
    insert_aged!(ctx.source, 91)
    kept = insert_aged!(ctx.source, 89)

    assert :ok = PtzAuditPruneWorker.perform(%Oban.Job{})

    assert {:ok, rows} = PtzAudit.list_for_camera(ctx.source.id, actor: system_actor())
    assert Enum.map(rows, & &1.id) == [kept, ctx.refused.id]
  end

  defp insert_aged!(source, days) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO platform.camera_ptz_audits
          (camera_source_id, event_kind, actor_id, reason, inserted_at)
        VALUES ($1, 'refused', 'user-invented', 'in_use',
                (now() AT TIME ZONE 'utc') - make_interval(days => $2))
        RETURNING id::text
        """,
        [Ecto.UUID.dump!(source.id), days]
      )

    id
  end
end

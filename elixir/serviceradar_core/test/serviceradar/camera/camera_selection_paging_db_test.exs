defmodule ServiceRadar.Camera.CameraSelectionPagingDbTest do
  @moduledoc """
  A camera selection read in ID order over several pages keeps every camera that
  was there when the walk began, whatever is added or renamed between pages.
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.Test.CameraLifecycleFixtures

  alias ServiceRadar.Observability.SRQLRunner
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "a camera added and one renamed between pages leave the others in the selection" do
    uid = "sr:camera-paging-#{unique()}"
    create_device!(uid)

    cameras =
      for n <- 1..5, do: create_source!(uid, %{display_name: "Dock #{n}"}).id

    query = ~s(in:cameras device_uid:"#{uid}" sort:id:asc)

    assert {:ok, %{rows: first, next_cursor: cursor}} = SRQLRunner.query_page(query, limit: 2)

    # In name order these two would shift every later page by two rows.
    create_source!(uid, %{display_name: "Aisle"})
    last_id = Enum.max(cameras)

    Repo.query!(
      "UPDATE platform.camera_sources SET display_name = 'Atrium' WHERE id = $1",
      [Ecto.UUID.dump!(last_id)]
    )

    seen = ids(first) ++ rest_of_walk(query, cursor)

    assert cameras -- seen == []
    assert seen == Enum.uniq(seen)
  end

  defp rest_of_walk(_query, nil), do: []

  defp rest_of_walk(query, cursor) do
    assert {:ok, %{rows: rows, next_cursor: next}} =
             SRQLRunner.query_page(query, limit: 2, cursor: cursor)

    ids(rows) ++ rest_of_walk(query, next)
  end

  defp ids(rows), do: Enum.map(rows, & &1["payload"]["id"])
end

defmodule ServiceRadarWebNGWeb.CameraGrid.PagerTest do
  use ExUnit.Case, async: false

  import ServiceRadarWebNG.TestSupport.CameraCatalogSRQLStub, only: [camera_id: 1, cameras: 1, cameras: 2, install: 1]

  alias ServiceRadar.Dashboards.CameraGrid
  alias ServiceRadarWebNGWeb.CameraGrid.Pager

  @moduletag :db_free

  setup do
    srql_module = Application.get_env(:serviceradar_web_ng, :srql_module)

    on_exit(fn ->
      Application.delete_env(:serviceradar_web_ng, :camera_catalog_srql_stub)

      if srql_module,
        do: Application.put_env(:serviceradar_web_ng, :srql_module, srql_module),
        else: Application.delete_env(:serviceradar_web_ng, :srql_module)
    end)
  end

  test "8,000 cameras are read one page at a time, each camera once, and the page after the last is the first" do
    install(cameras(8_000))
    pager = pager(%{"page_size" => 64})

    {pages, wrapped} = walk(pager)

    assert List.flatten(pages) == Enum.map(1..8_000, &camera_id/1)
    assert Enum.all?(pages, &(length(&1) == 64))
    assert wrapped.index == 0
    assert wrapped.camera_ids == hd(pages)
    assert Enum.all?(queries(), fn {_query, opts} -> opts.limit == 64 and opts.scope == :viewer end)
  end

  test "pinned cameras come first in their order, over several pages, and never appear again" do
    install(cameras(11))
    pins = Enum.map([9, 2, 7, 11, 1, 4], &camera_id/1)

    {pages, _wrapped} = walk(pager(%{"page_size" => 4, "pinned_camera_ids" => pins}))

    assert pages == [
             Enum.map([9, 2, 7, 11], &camera_id/1),
             Enum.map([1, 4, 3, 5], &camera_id/1),
             Enum.map([6, 8, 10], &camera_id/1)
           ]
  end

  test "a pin the viewer may not see leaves no gap" do
    install(cameras(3))
    pins = [camera_id(900), camera_id(3)]

    assert {:ok, _pager, page} = Pager.load(pager(%{"page_size" => 2, "pinned_camera_ids" => pins}), 0, :viewer)
    assert page.camera_ids == [camera_id(3), camera_id(1)]
  end

  test "offline cameras, pinned or not, are left out only when the grid says so" do
    install(cameras(5, [2, 4]))
    pins = [camera_id(4), camera_id(5)]
    config = %{"page_size" => 8, "pinned_camera_ids" => pins}

    assert {:ok, _pager, %{camera_ids: ids}} = Pager.load(pager(config), 0, :viewer)
    assert ids == Enum.map([4, 5, 1, 2, 3], &camera_id/1)

    assert {:ok, _pager, %{camera_ids: ids, more?: false}} =
             Pager.load(pager(Map.put(config, "show_offline", false)), 0, :viewer)

    assert ids == Enum.map([5, 1, 3], &camera_id/1)
  end

  test "a page can be read again, and going back shows the page that was there" do
    install(cameras(10))
    {:ok, pager, first} = Pager.load(pager(%{"page_size" => 4}), 0, :viewer)
    {:ok, pager, second} = Pager.load(pager, 1, :viewer)
    {:ok, pager, _third} = Pager.load(pager, 2, :viewer)

    assert {:ok, pager, ^second} = Pager.load(pager, 1, :viewer)
    assert {:ok, _pager, ^first} = Pager.load(pager, 0, :viewer)
  end

  test "a later page of pins read again leaves out the pins that went offline, or starts over when none are left" do
    pins = Enum.map(1..4, &camera_id/1)
    config = %{"page_size" => 2, "pinned_camera_ids" => pins, "show_offline" => false}
    install(cameras(7))
    {:ok, pager, _first} = Pager.load(pager(config), 0, :viewer)
    {:ok, pager, second} = Pager.load(pager, 1, :viewer)
    {:ok, pager, _third} = Pager.load(pager, 2, :viewer)
    {:ok, pager, _fourth} = Pager.load(pager, 3, :viewer)
    assert second.camera_ids == Enum.map([3, 4], &camera_id/1)

    install(cameras(7, [3]))
    assert {:ok, one_left, %{index: 1, camera_ids: ids}} = Pager.load(pager, 1, :viewer)
    assert ids == Enum.map([4, 5], &camera_id/1)
    # The pages after it follow the new list: no camera twice, none missed.
    assert {:ok, _pager, %{index: 2, camera_ids: ids}} = Pager.load(one_left, 2, :viewer)
    assert ids == Enum.map([6, 7], &camera_id/1)

    install(cameras(4, [2, 3, 4]))
    assert {:ok, _pager, %{index: 0, camera_ids: ids}} = Pager.load(pager, 1, :viewer)
    assert ids == [camera_id(1)]
  end

  test "keeps the panel's filters and sort, drops its limit, and makes the sort total" do
    install(cameras(1))
    query = ~s|in:cameras group:"Gate B12" sort:vendor:desc limit:5 tags.zone:(a, b)|
    settings = CameraGrid.settings(%{"page_size" => 9, "pinned_camera_ids" => [camera_id(1)]})

    {:ok, _pager, _page} = Pager.load(Pager.new(query, settings), 0, :viewer)

    assert [_pins, {query, %{limit: 8}}] = queries()

    assert query ==
             ~s|in:cameras !id:(#{camera_id(1)}) group:"Gate B12" sort:vendor:desc tags.zone:(a, b) sort:id:asc|
  end

  test "tag keys keep their case in filters and sorts, whatever the case of the query's own keywords" do
    install(cameras(1))
    query = ~s|IN:cameras tags.Building:North Sort:tags.Building:asc LIMIT:5|
    settings = CameraGrid.settings(%{"page_size" => 9})

    {:ok, _pager, _page} = Pager.load(Pager.new(query, settings), 0, :viewer)

    assert [{"in:cameras tags.Building:North Sort:tags.Building:asc sort:id:asc", %{limit: 9}}] = queries()
  end

  test "adds the id tie-breaker only when the panel's sort does not already order by id" do
    for {query, sent} <- [
          {"in:cameras sort:id:desc", "in:cameras sort:id:desc"},
          {"in:cameras sort:vendor:asc,id:desc", "in:cameras sort:vendor:asc,id:desc"},
          {"in:cameras order:ID", "in:cameras order:ID"},
          {"in:cameras sort:device_id:desc", "in:cameras sort:device_id:desc sort:id:asc"},
          {"in:cameras sort:vendor", "in:cameras sort:vendor sort:id:asc"}
        ] do
      install(cameras(1))
      settings = CameraGrid.settings(%{"page_size" => 9})

      {:ok, _pager, _page} = Pager.load(Pager.new(query, settings), 0, :viewer)

      assert [{^sent, %{limit: 9}}] = queries()
    end
  end

  defp pager(config), do: Pager.new("in:cameras", CameraGrid.settings(config))

  # Every page until the grid is back at its first one, as a tour reads them.
  defp walk(pager) do
    {:ok, pager, page} = Pager.load(pager, 0, :viewer)
    walk(pager, page, [page.camera_ids])
  end

  defp walk(pager, page, pages) do
    case Pager.load(pager, page.index + 1, :viewer) do
      {:ok, _pager, %{index: 0} = first} -> {Enum.reverse(pages), first}
      {:ok, pager, next} -> walk(pager, next, [next.camera_ids | pages])
    end
  end

  defp queries do
    receive do
      {:srql, query, opts} -> [{query, opts} | queries()]
    after
      0 -> []
    end
  end
end

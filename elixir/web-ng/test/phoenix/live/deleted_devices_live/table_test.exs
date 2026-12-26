defmodule ServiceRadarWebNGWeb.DeletedDevicesLive.TableTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Devices.DeletedStillSeen
  alias ServiceRadarWebNGWeb.DeletedDevicesLive.Table
  alias ServiceRadarWebNGWeb.DeviceLive.DeletionSightingsComponents
  alias ServiceRadarWebNGWeb.DeviceLive.IndexView.Header

  @moduletag :db_free

  @seen ~U[2026-03-04 05:06:07Z]

  test "offers each user only the actions they may take" do
    assert buttons(can_manage: true, can_add: true) == ["restore", "add_as_new", "keep"]
    assert buttons(can_manage: false, can_add: true) == ["add_as_new"]
    assert buttons(can_manage: true, can_add: false) == ["restore", "keep"]
    assert buttons(can_manage: false, can_add: false) == []
  end

  test "a kept device can still be restored or added, and has nothing left to keep" do
    kept = entry([sighting(acknowledged: true, acknowledged_at: @seen, acknowledged_by: "op@example.com")])

    assert buttons([can_manage: true, can_add: true], kept) == ["restore", "add_as_new"]
  end

  test "a device seen at two addresses can be added at either" do
    entry = entry([sighting(address: "192.0.2.10"), sighting(id: "s-2", address: "192.0.2.11")])

    assert [entry]
           |> table(can_manage: false, can_add: true)
           |> LazyHTML.query("button")
           |> LazyHTML.attribute("phx-value-address") == ["192.0.2.10", "192.0.2.11"]
  end

  test "shows a reported hostname or MAC only when it differs from the device's own" do
    same = entry([sighting(hostname: "HOST01.example.com", mac: "00005E005301")])
    other = entry([sighting(hostname: "host02.example.com", mac: "00005E005302")])

    assert reported(same) == []

    assert ["Hostname host02.example.com was host01.example.com", "MAC 00005E005302 was 00:00:5E:00:53:01"] =
             reported(other)

    # The display name stands in for a hostname only when the device has none.
    renamed = entry([sighting(hostname: "printer")], name: "printer")
    assert ["Hostname printer was host01.example.com"] = reported(renamed)
    assert reported(entry([sighting(hostname: "printer")], name: "printer", hostname: nil)) == []
  end

  test "text a device reports is never markup" do
    html = table([entry([sighting(hostname: "<img src=x>")])], can_manage: true, can_add: true)

    assert html |> LazyHTML.query("img") |> Enum.empty?()
    assert LazyHTML.text(html) =~ "<img src=x>"
  end

  test "links an observer only for a user who may open its page" do
    links = fn permissions ->
      [entry([sighting([])])]
      |> table(can_manage: false, can_add: false, permissions: permissions)
      |> LazyHTML.query("li a")
      |> LazyHTML.attribute("href")
    end

    assert links.(["devices.view", "settings.networks.manage"]) == ["/settings/networks/groups/group-1"]
    assert links.(["devices.view"]) == []
  end

  test "the device's own page shows who kept it and that a later report differs" do
    entry =
      entry([
        sighting(hostname: "host02.example.com", acknowledged_at: @seen, acknowledged_by: "op@example.com")
      ])

    text =
      (&DeletionSightingsComponents.section/1)
      |> render_component(sightings: entry, current_scope: scope([]), timezone: "Etc/UTC")
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()

    assert text =~ "op@example.com"
    assert text =~ "Hostname or MAC changed since"
  end

  test "the Devices page links to open devices with their count, else to the kept ones" do
    assert header_links(2, 5) == [{"/devices/deleted-seen", "Deleted, still seen 2"}]
    assert header_links(0, 5) == [{"/devices/deleted-seen?show=kept", "Kept deleted"}]
    assert header_links(0, 0) == []
  end

  defp header_links(open, kept) do
    (&Header.render/1)
    |> render_component(
      page_title: "Devices",
      live_action: :index,
      current_scope: scope(["devices.view"]),
      managed_device_limit_exceeded: false,
      device_stats: %{deleted_still_seen: open, deleted_kept: kept}
    )
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(a[href^="/devices/deleted-seen"]))
    |> Enum.map(&{&1 |> LazyHTML.attribute("href") |> hd(), &1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")})
  end

  defp buttons(opts, entry \\ entry([sighting([])])) do
    [entry] |> table(opts) |> LazyHTML.query("button") |> LazyHTML.attribute("phx-click")
  end

  defp reported(entry) do
    [entry]
    |> table(can_manage: false, can_add: false)
    |> LazyHTML.query("[data-reported]")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
  end

  defp table(entries, opts) do
    {permissions, opts} = Keyword.pop(opts, :permissions, [])

    (&Table.device_table/1)
    |> render_component([entries: entries, current_scope: scope(permissions), timezone: "Etc/UTC"] ++ opts)
    |> LazyHTML.from_fragment()
  end

  defp scope(permissions), do: %Scope{user: %{id: "user-1"}, permissions: MapSet.new(permissions)}

  defp entry(sightings, device_attrs \\ []) do
    device =
      Map.merge(
        %{
          uid: "sr:device-1",
          name: "host01.example.com",
          hostname: "host01.example.com",
          ip: "192.0.2.10",
          mac: "00:00:5E:00:53:01",
          deleted_at: @seen,
          deleted_by: "op@example.com"
        },
        Map.new(device_attrs)
      )

    observers = %{{:sweep, "group-1"} => %{name: "Branch sweep", target: {:sweep, "group-1"}}}
    DeletedStillSeen.build_entry(device, sightings, observers, %{})
  end

  defp sighting(attrs) do
    Map.merge(
      %{
        id: "s-1",
        observer_kind: :sweep,
        observer_ref: "group-1",
        address: "192.0.2.10",
        hostname: nil,
        mac: nil,
        first_seen_at: @seen,
        last_seen_at: @seen,
        seen_count: 1,
        acknowledged: false,
        acknowledged_at: nil,
        acknowledged_by: nil
      },
      Map.new(attrs)
    )
  end
end

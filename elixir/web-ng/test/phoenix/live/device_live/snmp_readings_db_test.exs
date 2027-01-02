defmodule ServiceRadarWebNGWeb.DeviceLive.SNMPReadingsDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.Inventory.DeviceSNMPFactWriter
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  @disk ".1.3.6.1.4.1.6574.2.1.1"
  @pool ".1.3.6.1.4.1.6574.3.1.1"

  test "a read-only API key can distinguish an empty device from an unknown one", %{conn: conn} do
    user = AshTestHelpers.viewer_user_fixture()
    {_, key} = AshTestHelpers.api_token_with_raw_fixture(user, scope: "read")
    %{uid: uid} = AshTestHelpers.device_fixture()
    client = put_req_header(conn, "x-api-key", key)

    assert %{"data" => [], "pagination" => %{"has_more" => false}} =
             json_response(get(client, ~p"/api/devices/#{uid}/snmp"), 200)

    assert json_response(get(client, ~p"/api/devices/#{Ecto.UUID.generate()}/snmp"), 404)

    {:ok, view, _} = live(log_in_user(conn, user), ~p"/devices/#{uid}?tab=snmp")
    render_async(view, 10_000)
    assert has_element?(view, "#snmp-empty")
    refute has_element?(view, "a", "Manage profiles")
  end

  test "device and CLI use scoped facts, keep full indexes and preserve raw snapshot values", %{conn: conn} do
    user = AshTestHelpers.admin_user_fixture()
    %{uid: uid} = AshTestHelpers.device_fixture(uid: "sr:" <> Ecto.UUID.generate())
    other = AshTestHelpers.device_fixture()
    profile = profile(uid)
    now = DateTime.utc_now()

    DeviceSNMPFactWriter.write_rows([
      point(uid, profile, now, "temperature", ".1.3.6.1.4.1.6574.1.2.0", "", "41"),
      point(uid, profile, now, "drive", @disk <> ".12", "2.1", "Bay A", "string"),
      point(uid, profile, now, "health", @disk <> ".13", "2.1", "3"),
      point(uid, profile, now, "health", @disk <> ".13", "2.10", "0"),
      point(uid, profile, now, "health", @pool <> ".7", "2.1", "3"),
      point(uid, profile, now, "counter", ".1.3.6.1.2.1.31.1.1.1.6", "2", "12"),
      point(other.uid, profile, now, "foreign", @disk <> ".12", "2.1", "Other device", "string")
    ])

    path = ~p"/api/devices/#{uid}/snmp"
    assert json_response(get(conn, path), 401)
    assert json_response(get(with_scope(conn, user, "snmp.walk"), path), 403)
    assert json_response(get(with_scope(conn, user, "snmp.read"), path <> "?page=-1"), 400)

    response = get(with_scope(conn, user, "snmp.read"), "/api/devices/#{URI.encode_www_form(uid)}/snmp")
    assert %{"data" => rows, "device_uid" => ^uid, "pagination" => %{"has_more" => false}} = json_response(response, 200)
    assert length(rows) == 5
    assert [%{"oid_index" => "", "unit" => nil, "state" => nil, "value" => "41"} | _] = rows
    instances = Map.new(rows, &{&1["oid"], &1})

    assert %{"value" => "3", "state" => nil, "unit" => nil, "label" => "Bay A", "freshness" => "recent"} =
             instances[@disk <> ".13.2.1"]

    assert %{"value" => "3", "state" => nil, "unit" => nil, "label" => nil} = instances[@pool <> ".7.2.1"]
    assert %{"value" => "0", "state" => nil, "label" => nil, "oid_index" => "2.10"} = instances[@disk <> ".13.2.10"]

    {:ok, view, _} = live(log_in_user(conn, user), ~p"/devices/#{uid}?tab=snmp")
    render_async(view, 10_000)
    assert has_element?(view, "button[phx-value-tab='snmp'][aria-current='true']")
    assert has_element?(view, "tr[data-oid='#{@disk}.13.2.1'] th", "Bay A")
    assert has_element?(view, "tr[data-oid='#{@disk}.13.2.1'] td", "3")
    refute has_element?(view, "tr[data-oid='#{@disk}.13.2.1'] td", "Critical")
    refute has_element?(view, "tr[data-index='2.10'] th", "Bay A")
  end

  test "pagination loads missing companion labels from the device and exposes stale observations", %{conn: conn} do
    user = AshTestHelpers.admin_user_fixture()
    %{uid: uid} = AshTestHelpers.device_fixture()
    profile = profile(uid)
    now = DateTime.utc_now()
    old = DateTime.shift(now, hour: -1)

    scalars = for i <- 1..49, do: point(uid, profile, now, "sensor", ".1.3.6.1.4.1.32473.#{i}.0", "", "#{i}")

    DeviceSNMPFactWriter.write_rows(
      scalars ++
        [
          point(uid, profile, now, "drive", @disk <> ".12", "3", "003", "string"),
          point(uid, profile, now, "health", @disk <> ".13", "3", "1"),
          point(uid, profile, old, "drive", @disk <> ".12", "4", "Obsolete", "string"),
          point(uid, profile, now, "health", @disk <> ".13", "4", "2")
        ]
    )

    {:ok, view, _} = live(log_in_user(conn, user), ~p"/devices/#{uid}?tab=snmp")
    render_async(view, 10_000)
    view |> element("button[phx-value-direction='next']") |> render_click()
    render_async(view, 10_000)
    assert has_element?(view, "tr[data-index='3'] th", "003")
    assert has_element?(view, "tr[data-oid='#{@disk}.12.4'] td", "stale")
    refute has_element?(view, "tr[data-oid='#{@disk}.13.4'] th", "Obsolete")
  end

  defp with_scope(conn, user, name) do
    {:ok, token, _} = Guardian.create_api_token(user, scopes: [name])
    put_req_header(conn, "authorization", "Bearer " <> token)
  end

  defp profile(uid) do
    SNMPProfile
    |> Ash.Changeset.for_create(:create, %{
      name: "Synthetic #{uid}",
      target_query: ~s(in:devices uid:"#{uid}"),
      poll_interval: 60,
      enabled: true
    })
    |> Ash.create!(actor: AshTestHelpers.admin_actor())
  end

  defp point(uid, profile, time, name, oid, index, value, type \\ "gauge") do
    %{
      metric_type: "snmp",
      metric_name: name,
      timestamp: time,
      device_id: uid,
      metadata: %{
        "oid" => if(index == "", do: oid, else: oid <> "." <> index),
        "oid_index" => index,
        "snmp_profile_id" => profile.id,
        "data_type" => type,
        "raw_value" => value
      }
    }
  end
end

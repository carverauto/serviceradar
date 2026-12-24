defmodule ServiceRadarWebNGWeb.MobilePackageDashboardsDbTest do
  @moduledoc "Package dashboards with a mobile view, as a signed-in phone opens them and with real queries."
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Dashboards.DashboardPackage
  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadar.Repo
  alias ServiceRadarSRQL.Native
  alias ServiceRadarWebNG.AccountsFixtures
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Dashboards.PackageFixtures

  @moduletag :web_ng_shared_fixture_db

  @base "/api/mobile/v1/dashboards"
  @not_found %{"error" => "not_found", "message" => "Not found"}
  @position ["longitude", "latitude"]

  setup do
    region = "region-#{System.unique_integer([:positive])}"
    sites!(region, [{"SITE01", -87.5, 41.5}, {"SITE02", -104.5, 39.5}, {"SITE03", nil, nil}])

    owner = operator_user_fixture()
    viewer = viewer_user_fixture()
    %{region: region, owner: owner, viewer: viewer, phone: phone(viewer)}
  end

  test "a map is drawn from its definition, its layers and their rows", ctx do
    slug = instance!(ctx, visibility: :public).route_slug
    path = "#{@base}/package/#{slug}"

    assert %{"id" => ^slug, "basemap" => nil, "panels" => panels} = ctx.phone |> get_json(path) |> json_response(200)
    assert [%{"id" => map, "type" => "map"}, %{"id" => table, "type" => "table"}, _audit] = panels

    answer = ctx.phone |> post_json("#{path}/panels/#{map}/data", %{}) |> json_response(200)
    assert %{"error" => nil, "data" => %{"kind" => "map", "layers" => [%{"id" => "sites"} = layer, _, _]}} = answer
    refute Map.has_key?(layer, "frame") or Map.has_key?(layer, "where")

    layer = &post_arrow(ctx.phone, "#{path}/panels/#{map}/layers/#{&1}/data", &2)

    # The instance's settings hold the region.
    sites = layer.("sites", %{})
    assert response(sites, 200) == arrow([["SITE01", -87.5, 41.5], ["SITE02", -104.5, 39.5]])
    assert get_resp_header(sites, "content-type") == ["application/vnd.apache.arrow.file"]
    assert headers(sites) == {["false"], ["1"]}

    none = layer.("sites", %{"variables" => %{"region" => "elsewhere"}})
    assert {response(none, 200), headers(none)} == {arrow([]), {["false"], ["0"]}}

    first = layer.("first", %{})
    assert {response(first, 200), headers(first)} == {arrow([["SITE01", -87.5, 41.5]]), {["true"], ["0"]}}

    body = %{"variables" => %{"region" => ctx.region}}
    answer = ctx.phone |> post_json("#{path}/panels/#{table}/data", body) |> json_response(200)
    assert %{"data" => %{"kind" => "table", "truncated" => false, "rows" => rows}} = answer
    assert Enum.sort(rows) == [["SITE01"], ["SITE02"], ["SITE03"]]
  end

  test "every viewer gets the tile source that an administrator set", ctx do
    path = "#{@base}/package/#{instance!(ctx, visibility: :public).route_slug}"
    light = "https://tiles.example.com/{z}/{x}/{y}.png"
    {:ok, settings} = MapboxSettings.get_settings(actor: system_actor())
    source = %{tile_url_light: light, tile_attribution: "Example Maps"}
    {:ok, _saved} = MapboxSettings.update_settings(settings, source, actor: system_actor())

    # The helpdesk role may not read the settings themselves.
    for token <- [ctx.phone, phone(AccountsFixtures.user_fixture(%{role: :helpdesk}))] do
      assert %{"basemap" => basemap} = token |> get_json(path) |> json_response(200)
      assert basemap == %{"light_url" => light, "dark_url" => light, "attribution" => "Example Maps"}
    end
  end

  test "a query the viewer may not run is refused for that panel or layer alone", ctx do
    slug = instance!(ctx, visibility: :public).route_slug
    path = "#{@base}/package/#{slug}"
    %{"panels" => [map, _table, audit]} = ctx.phone |> get_json(path) |> json_response(200)

    layer = post_json(ctx.phone, "#{path}/panels/#{map["id"]}/layers/audit/data", %{})
    assert %{"error" => %{"code" => "forbidden", "message" => _}} = json_response(layer, 403)
    assert ctx.phone |> post_json("#{path}/panels/#{map["id"]}/layers/sites/data", %{}) |> response(200)

    panel = ctx.phone |> post_json("#{path}/panels/#{audit["id"]}/data", %{}) |> json_response(200)
    assert %{"data" => nil, "error" => %{"code" => "forbidden"}} = panel
  end

  test "a private instance is only its owner's", ctx do
    slug = instance!(ctx, visibility: :private, owner_id: ctx.owner.id).route_slug
    [map | _] = panel_ids(phone(ctx.owner), slug)

    assert_not_found(ctx.phone, slug, map)
    assert_not_found(ctx.phone, "no-such-dashboard", map)
  end

  test "a package that the web does not run, or without a mobile view, is not found", ctx do
    instance = instance!(ctx, visibility: :public)
    slug = instance.route_slug
    [map | _] = panel_ids(ctx.phone, slug)
    assert native?(ctx, slug)

    package = Ash.get!(DashboardPackage, instance.dashboard_package_id, actor: system_actor())

    for {action, attrs} <- [
          {:disable, %{}},
          {:revoke, %{}},
          {:mark_failed, %{}},
          {:update, %{manifest: Map.delete(package.manifest, "mobile_view")}}
        ] do
      # Each change alone, on a package that was drawn a moment ago.
      restore!(package)
      assert ctx.phone |> get_json("#{@base}/package/#{slug}") |> json_response(200)
      change!(package, action, attrs)

      assert_not_found(ctx.phone, slug, map)
      refute native?(ctx, slug), "#{action} left the package marked as native"
    end

    restore!(package)
    instance |> Ash.Changeset.for_update(:disable, %{}, actor: system_actor()) |> Ash.update!()
    assert_not_found(ctx.phone, slug, map)
  end

  test "a panel and a layer that are not in the dashboard are not found", ctx do
    slug = instance!(ctx, visibility: :public).route_slug
    [map, table | _] = panel_ids(ctx.phone, slug)
    path = "#{@base}/package/#{slug}/panels"

    for missing <- [
          "#{path}/#{Ecto.UUID.generate()}/data",
          "#{path}/#{Ecto.UUID.generate()}/layers/sites/data",
          "#{path}/#{map}/layers/other/data",
          "#{path}/#{table}/layers/sites/data"
        ] do
      assert ctx.phone |> post_json(missing, %{}) |> json_response(404) == @not_found
    end
  end

  test "an API token that may only read can load a layer", ctx do
    slug = instance!(ctx, visibility: :public).route_slug
    {:ok, token, _claims} = Guardian.create_api_token(ctx.owner, scopes: [:read])
    [map | _] = panel_ids(token, slug)

    assert token |> post_json("#{@base}/package/#{slug}/panels/#{map}/data", %{}) |> json_response(200)
    assert token |> post_json("#{@base}/package/#{slug}/panels/#{map}/layers/sites/data", %{}) |> response(200)
  end

  defp instance!(ctx, attrs) do
    {package, instance} = PackageFixtures.instance_fixture([name: "Map #{ctx.region}"] ++ attrs)

    manifest =
      Map.merge(package.manifest, %{
        "settings_schema" => %{"type" => "object", "properties" => %{"region" => %{"type" => "string"}}},
        "data_frames" => [
          frame("sites", "in:wifi_sites sort:site_code:asc", 10),
          frame("first", "in:wifi_sites sort:site_code:asc", 1),
          Map.put(frame("codes", "in:wifi_sites", 10), "fields", ["site_code"]),
          frame("audit", "in:security_events", 10)
        ],
        "mobile_view" => %{
          "version" => 1,
          "variables" => %{"region" => %{"label" => "Region"}},
          "panels" => [
            %{
              "title" => "Sites",
              "visual_type" => "map",
              "layers" => [layer("sites"), layer("first"), "audit" |> layer() |> Map.delete("where")]
            },
            %{"title" => "Codes", "visual_type" => "table", "frame" => "codes", "where" => %{"region" => "$region"}},
            %{"title" => "Audit", "visual_type" => "table", "frame" => "audit"}
          ]
        }
      })

    change!(package, :update, %{manifest: manifest, data_frames: manifest["data_frames"]})

    instance
    |> Ash.Changeset.for_update(:update, %{settings: %{"region" => ctx.region}}, actor: system_actor())
    |> Ash.update!()
  end

  defp frame(id, query, limit), do: %{"id" => id, "query" => query, "limit" => limit, "encoding" => "json_rows"}

  defp layer(frame) do
    %{
      "id" => frame,
      "type" => "text",
      "frame" => frame,
      "where" => %{"region" => "$region"},
      "position" => @position,
      "text_field" => "site_code"
    }
  end

  defp change!(package, action, attrs) do
    DashboardPackage
    |> Ash.get!(package.id, actor: system_actor())
    |> Ash.Changeset.for_update(action, attrs, actor: system_actor())
    |> Ash.update!()
  end

  defp restore!(package) do
    change!(package, :update, %{manifest: package.manifest})
    change!(package, :mark_verified, %{})
    change!(package, :enable, %{})
  end

  # What the viewer may not see answers exactly like what does not exist.
  defp assert_not_found(token, slug, panel) do
    path = "#{@base}/package/#{slug}"
    assert token |> get_json(path) |> json_response(404) == @not_found
    assert token |> post_json("#{path}/panels/#{panel}/data", %{}) |> json_response(404) == @not_found
    assert token |> post_json("#{path}/panels/#{panel}/layers/sites/data", %{}) |> json_response(404) == @not_found
  end

  defp panel_ids(token, slug) do
    definition = token |> get_json("#{@base}/package/#{slug}") |> json_response(200)
    Enum.map(definition["panels"], & &1["id"])
  end

  # A dashboard that is no longer listed at all is not marked either.
  defp native?(ctx, slug) do
    found = ctx.phone |> get_json("#{@base}/search?q=#{ctx.region}") |> json_response(200)
    Enum.any?(found["dashboards"], &(&1["id"] == slug and &1["native"]))
  end

  defp sites!(region, sites) do
    source = Ecto.UUID.bingenerate()

    Repo.query!(
      "INSERT INTO platform.wifi_map_sources (source_id, name, source_kind, inserted_at, updated_at) " <>
        "VALUES ($1, $2, 'test', now(), now())",
      [source, region]
    )

    for {code, longitude, latitude} <- sites do
      Repo.query!(
        "INSERT INTO platform.wifi_sites " <>
          "(source_id, site_code, name, site_type, region, longitude, latitude, last_seen_at, inserted_at, updated_at) " <>
          "VALUES ($1, $2, $2, 'office', $3, $4, $5, now(), now(), now())",
        [source, code, region, longitude, latitude]
      )
    end
  end

  # Latitude and longitude are always numbers with a fraction in the file.
  defp arrow(rows) do
    columns = @position ++ ["site_code"]
    rows = Enum.map(rows, fn [code, longitude, latitude] -> Map.new(Enum.zip(columns, [longitude, latitude, code])) end)
    {:ok, arrow} = Native.encode_arrow_json(columns, Jason.encode!(rows), @position)
    arrow
  end

  defp headers(conn) do
    {get_resp_header(conn, "x-serviceradar-truncated"), get_resp_header(conn, "x-serviceradar-unplaced")}
  end

  defp phone(user) do
    {_grant, tokens} = sign_in(user, installation())
    tokens.access_token
  end

  defp get_json(token, path), do: token |> signed_in() |> get(path)

  defp post_json(token, path, body) do
    token
    |> signed_in()
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end

  defp post_arrow(token, path, body) do
    token
    |> signed_in()
    |> put_req_header("accept", "application/vnd.apache.arrow.file")
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end

  defp signed_in(token), do: put_req_header(build_conn(), "authorization", "Bearer #{token}")
end

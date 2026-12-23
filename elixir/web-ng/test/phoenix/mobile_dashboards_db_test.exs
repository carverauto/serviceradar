defmodule ServiceRadarWebNGWeb.MobileDashboardsDbTest do
  @moduledoc "The dashboard endpoints as a signed-in phone calls them."
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Dashboards.DashboardPanel
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Catalog.Folders
  alias ServiceRadarWebNG.Dashboards.PackageFixtures

  @moduletag :web_ng_shared_fixture_db

  @base "/api/mobile/v1/dashboards"

  defmodule SRQLStub do
    @moduledoc false
    def query("in:forbidden" <> _rest, _opts), do: {:error, :forbidden}

    def query("in:trend" <> _rest, _opts) do
      send(self(), :trend_query)
      {:ok, %{"results" => [%{"timestamp" => "2026-06-12T10:00:00Z", "value" => 1}]}}
    end

    def query(query, _opts), do: {:ok, %{"results" => [%{"query" => query, "value" => 3}]}}
  end

  setup do
    previous = Application.fetch_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, SRQLStub)

    on_exit(fn ->
      case previous do
        {:ok, module} -> Application.put_env(:serviceradar_web_ng, :srql_module, module)
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)

    owner = operator_user_fixture()
    member = viewer_user_fixture()
    scope = Scope.for_user(owner, permissions: RBAC.permissions_for_user(owner))
    tag = "wall#{System.unique_integer([:positive])}x"

    {:ok, west} = Folders.create(scope, nil, %{"name" => "West #{tag}", "variables" => %{"site" => "SITE01"}})
    {:ok, hall} = Folders.create(scope, west.id, %{"name" => "Hall A", "variables" => %{"hall" => "A"}})
    {:ok, east} = Folders.create(scope, nil, %{"name" => "East #{tag}"})
    {:ok, _grant} = Folders.grant(scope, west.id, :user, member.id, :view)

    %{owner: owner, member: member, scope: scope, tag: tag, west: west, hall: hall, east: east, phone: phone(member)}
  end

  test "a grant on a folder reaches the folders and shared dashboards below it, and nothing else", ctx do
    shared = dashboard!(ctx, "Shared wall", folder_id: ctx.hall.id)
    private = dashboard!(ctx, "Private wall", folder_id: ctx.hall.id, visibility: :private)
    hidden = dashboard!(ctx, "East wall", folder_id: ctx.east.id)

    root = ctx.phone |> get_json(@base) |> json_response(200)
    assert ctx.west.id in ids(root["folders"])
    refute ctx.east.id in ids(root["folders"])

    hall = ctx.phone |> get_json("#{@base}?folder=#{ctx.hall.id}") |> json_response(200)
    assert hall["folder"] == %{"id" => ctx.hall.id, "title" => "Hall A"}
    assert ids(hall["breadcrumbs"]) == [ctx.west.id, ctx.hall.id]
    assert [%{"type" => "authored", "favorite" => false} = entry] = hall["dashboards"]
    assert entry["id"] == shared.id
    assert ids(entry["path"]) == [ctx.west.id, ctx.hall.id]

    search = ctx.phone |> get_json("#{@base}/search?q=#{ctx.tag}") |> json_response(200)
    assert ids(search["dashboards"]) == [shared.id]
    assert ids(search["folders"]) == [ctx.west.id]

    # What the member may not see answers exactly like what does not exist.
    missing = Ecto.UUID.generate()

    for path <- [
          "#{@base}?folder=#{missing}",
          "#{@base}?folder=#{ctx.east.id}",
          "#{@base}/authored/#{missing}",
          "#{@base}/authored/#{private.id}",
          "#{@base}/authored/#{hidden.id}"
        ] do
      assert ctx.phone |> get_json(path) |> json_response(404) == %{"error" => "not_found", "message" => "Not found"}
    end

    panel = panel!(private, "in:devices")
    path = "#{@base}/authored/#{private.id}/panels/#{panel.id}/data"
    assert ctx.phone |> post_json(path, %{}) |> json_response(404)
    favorite = %{"type" => "authored", "id" => private.id, "favorite" => true}
    assert ctx.phone |> post_json("#{@base}/favorite", favorite) |> json_response(404)
  end

  test "a template opened at a folder renders with that folder's variables", ctx do
    template =
      dashboard!(ctx, "Hall wall",
        folder_id: ctx.west.id,
        folder_template: true,
        variables: %{
          "site" => %{"default" => "ANY"},
          "hall" => %{"default" => "none"},
          "least" => %{"type" => "integer", "default" => "1"}
        }
      )

    panel = panel!(template, "in:devices site:${site} hall:${hall} online:${least}")

    hall = ctx.phone |> get_json("#{@base}?folder=#{ctx.hall.id}") |> json_response(200)
    assert [entry] = hall["templates"]
    assert %{"template" => true, "folder_id" => folder_id, "web_path" => web_path} = entry
    assert folder_id == ctx.hall.id
    assert web_path =~ "?folder=#{ctx.hall.id}"

    upper = ctx.phone |> get_json("#{@base}?folder=#{String.upcase(ctx.hall.id)}") |> json_response(200)
    assert ids(upper["templates"]) == [template.id]

    path = "#{@base}/authored/#{template.id}"
    definition = ctx.phone |> get_json("#{path}?folder=#{ctx.hall.id}") |> json_response(200)
    assert definition["folder"]["id"] == ctx.hall.id
    assert ids(definition["panels"]) == [panel.id]
    assert %{"hall" => "A", "site" => "SITE01", "least" => "1"} = defaults(definition)

    # Opened at a folder the member may not see, it renders in its own.
    own = ctx.phone |> get_json("#{path}?folder=#{ctx.east.id}") |> json_response(200)
    assert own["folder"]["id"] == ctx.west.id
    assert defaults(own)["hall"] == "none"

    data = "#{path}/panels/#{panel.id}/data"
    body = %{"folder" => ctx.hall.id, "variables" => %{"least" => "2 or 1"}, "time" => "last_6h"}

    assert ctx.phone |> post_json(data, body) |> json_response(200) |> ran() ==
             ~s(in:devices site:"SITE01" hall:"A" online:1 time:last_6h limit:250)

    body = %{"folder" => ctx.hall.id, "variables" => %{"least" => "2", "site" => "SITE02"}, "time" => nil}

    assert ctx.phone |> post_json(data, body) |> json_response(200) |> ran() ==
             ~s(in:devices site:"SITE02" hall:"A" online:2 time:last_24h limit:250)
  end

  test "a dashboard filed in a folder the user may not see does not name that folder", ctx do
    public = dashboard!(ctx, "Public wall", folder_id: ctx.east.id, visibility: :public)

    response = get_json(ctx.phone, "#{@base}/authored/#{public.id}")
    assert %{"folder" => nil, "title" => title} = json_response(response, 200)
    assert title == public.title
    refute response.resp_body =~ ctx.east.id
    refute response.resp_body =~ "East #{ctx.tag}"
  end

  test "a folder below one the user may not see does not name it", ctx do
    {:ok, gate} = Folders.create(ctx.scope, ctx.east.id, %{"name" => "Gate"})
    {:ok, _grant} = Folders.grant(ctx.scope, gate.id, :user, ctx.member.id, :view)
    shared = dashboard!(ctx, "Gate wall", folder_id: gate.id)

    for path <- ["#{@base}?folder=#{gate.id}", "#{@base}/search?q=#{ctx.tag}", "#{@base}/authored/#{shared.id}", @base] do
      response = get_json(ctx.phone, path)
      assert json_response(response, 200)
      assert response.resp_body =~ gate.id
      refute response.resp_body =~ ctx.east.id
      refute response.resp_body =~ "East #{ctx.tag}"
    end
  end

  test "a panel is reached only through its own dashboard", ctx do
    shared = dashboard!(ctx, "Shared wall", folder_id: ctx.hall.id)
    own = panel!(shared, "in:devices")
    private = dashboard!(ctx, "Private wall", folder_id: ctx.hall.id, visibility: :private)
    other = panel!(private, "in:devices")
    path = &"#{@base}/authored/#{shared.id}/panels/#{&1}/data"

    assert ctx.phone |> post_json(path.(own.id), %{}) |> json_response(200)
    assert ctx.phone |> post_json(path.(other.id), %{}) |> json_response(404)
    assert ctx.phone |> post_json(path.(Ecto.UUID.generate()), %{}) |> json_response(404)
  end

  test "a panel runs its trend query only when it shows one, and a refused query says so", ctx do
    dashboard = dashboard!(ctx, "Panels", folder_id: ctx.hall.id)
    config = %{"trend_query" => "in:trend"}
    stat = panel!(dashboard, "in:devices", visual_type: :stat, visual_config: config)
    table = panel!(dashboard, "in:devices", visual_config: config, position: 1)
    refused = panel!(dashboard, "in:forbidden", visual_type: :stat, visual_config: config, position: 2)
    path = &"#{@base}/authored/#{dashboard.id}/panels/#{&1.id}/data"

    body = ctx.phone |> post_json(path.(stat), %{}) |> json_response(200)
    assert %{"type" => "stat", "error" => nil, "data" => data} = body
    assert %{"kind" => "value", "value" => 3, "trend" => [["2026-06-12T10:00:00Z", 1]]} = data
    assert_received :trend_query

    assert %{"data" => %{"kind" => "table"}} = ctx.phone |> post_json(path.(table), %{}) |> json_response(200)

    assert %{"data" => nil, "error" => %{"code" => "forbidden"}} =
             ctx.phone |> post_json(path.(refused), %{}) |> json_response(200)

    refute_received :trend_query
  end

  test "favorites appear at the root and stay the user's own", ctx do
    wall = dashboard!(ctx, "Favorite wall", folder_id: ctx.hall.id)

    {_package, instance} =
      PackageFixtures.instance_fixture(name: "Terminal map #{ctx.tag}", visibility: :shared, folder_id: ctx.hall.id)

    favorite = fn type, id, value ->
      ctx.phone
      |> post_json("#{@base}/favorite", %{"type" => type, "id" => id, "favorite" => value})
      |> json_response(200)
    end

    assert favorite.("authored", wall.id, true) == %{"favorite" => true}
    assert favorite.("package", instance.route_slug, true) == %{"favorite" => true}

    root = ctx.phone |> get_json(@base) |> json_response(200)
    assert Enum.sort(ids(root["favorites"])) == Enum.sort([wall.id, instance.route_slug])
    assert Enum.all?(root["favorites"], & &1["favorite"])

    package = Enum.find(root["favorites"], &(&1["type"] == "package"))
    assert package["title"] == instance.name
    assert package["web_path"] == "/dashboards/#{instance.route_slug}"
    assert ids(package["path"]) == [ctx.west.id, ctx.hall.id]

    assert ctx.owner |> phone() |> get_json(@base) |> json_response(200) |> Map.fetch!("favorites") == []

    assert favorite.("authored", wall.id, false) == %{"favorite" => false}
    root = ctx.phone |> get_json(@base) |> json_response(200)
    assert ids(root["favorites"]) == [instance.route_slug]
  end

  test "a private package dashboard stays with its owner", ctx do
    {_package, instance} =
      PackageFixtures.instance_fixture(
        name: "Private map #{ctx.tag}",
        visibility: :private,
        owner_id: ctx.owner.id,
        folder_id: ctx.hall.id
      )

    hall = ctx.phone |> get_json("#{@base}?folder=#{ctx.hall.id}") |> json_response(200)
    assert hall["dashboards"] == []

    body = %{"type" => "package", "id" => instance.route_slug, "favorite" => true}
    assert ctx.phone |> post_json("#{@base}/favorite", body) |> json_response(404)
  end

  test "a phone token reaches these routes and no other dashboard route", ctx do
    assert build_conn() |> get(@base) |> json_response(401)
    assert ctx.phone |> post_json("/api/v1/dashboard-packages", %{}) |> json_response(403)
    assert ctx.phone |> get_json("/api/admin/plugin-packages") |> json_response(403)
  end

  test "an API token that may only read can load a panel but not change favorites", ctx do
    dashboard = dashboard!(ctx, "Read wall", folder_id: ctx.hall.id)
    panel = panel!(dashboard, "in:devices")
    {:ok, token, _claims} = Guardian.create_api_token(ctx.owner, scopes: [:read])

    path = "#{@base}/authored/#{dashboard.id}/panels/#{panel.id}/data"
    assert %{"error" => nil} = token |> post_json(path, %{}) |> json_response(200)

    favorite = %{"type" => "authored", "id" => dashboard.id, "favorite" => true}
    assert token |> post_json("#{@base}/favorite", favorite) |> json_response(403)
  end

  defp dashboard!(ctx, title, opts) do
    {folder_id, opts} = Keyword.pop!(opts, :folder_id)
    attrs = Map.merge(%{title: "#{title} #{ctx.tag}", visibility: :shared, status: :active}, Map.new(opts))

    {:ok, dashboard} = Dashboards.create_authored_dashboard(ctx.scope, attrs)
    {:ok, dashboard} = Folders.move(ctx.scope, :authored, dashboard.id, folder_id)
    dashboard
  end

  defp panel!(dashboard, query, attrs \\ []) do
    attrs =
      Map.merge(
        %{
          dashboard_id: dashboard.id,
          title: "Panel",
          srql_query: query,
          visual_type: :table,
          layout: %{"x" => 0, "y" => 0, "w" => 12, "h" => 4},
          position: 0
        },
        Map.new(attrs)
      )

    DashboardPanel |> Ash.Changeset.for_create(:create, attrs) |> Ash.create!(actor: system_actor())
  end

  defp ran(%{"data" => %{"columns" => columns, "rows" => [row]}}) do
    columns |> Enum.map(& &1["key"]) |> Enum.zip(row) |> Map.new() |> Map.fetch!("query")
  end

  defp defaults(definition), do: Map.new(definition["variables"], &{&1["name"], &1["default"]})
  defp ids(entries), do: Enum.map(entries, & &1["id"])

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

  defp signed_in(token), do: put_req_header(build_conn(), "authorization", "Bearer #{token}")
end

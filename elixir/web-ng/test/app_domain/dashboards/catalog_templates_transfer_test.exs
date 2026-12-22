defmodule ServiceRadarWebNG.Dashboards.CatalogTemplatesTransferTest do
  @moduledoc """
  Folder variables and folder templates render through the same variable path
  panels use, and folder subtrees export what the exporter may see and import
  create-only (dashboard-catalog spec).
  """
  use ServiceRadarWebNG.DataCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Dashboards.DashboardPanel
  alias ServiceRadar.Dashboards.FolderTree
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Authored.Visuals
  alias ServiceRadarWebNG.Dashboards.Catalog
  alias ServiceRadarWebNG.Dashboards.Catalog.Folders
  alias ServiceRadarWebNG.Dashboards.Catalog.Transfer
  alias ServiceRadarWebNG.Dashboards.SystemReports
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.DashboardVariables
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelParams
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.SourceQueries

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @query "in:cameras group:${site} terminal:${terminal}"
  @result_marker "result-marker-5b1e"
  @key_marker "keymarker7c2d"
  @panel_config [:data_binding, :display_config, :visual_config, :metadata, :builder_state, :field_metadata]

  setup do
    owner = operator_user_fixture()
    scope = scope(owner)
    tag = System.unique_integer([:positive])

    {:ok, ord} =
      Folders.create(scope, nil, %{"name" => "ORD #{tag}", "variables" => %{"site" => "ORD", "terminal" => "none"}})

    {:ok, t1} = Folders.create(scope, ord.id, %{"name" => "T1", "variables" => %{"terminal" => "T1"}})
    {:ok, t2} = Folders.create(scope, ord.id, %{"name" => "T2", "variables" => %{"terminal" => "T2"}})

    %{owner: owner, scope: scope, tag: tag, ord: ord, t1: t1, t2: t2}
  end

  test "a dashboard renders with its folder chain's variables, the nearer folder winning", ctx do
    dashboard = authored!(ctx.scope, "Terminal wall #{ctx.tag}", folder_id: ctx.t1.id)

    {:ok, {resolved, context}} = Catalog.with_folder_variables(ctx.scope, dashboard, nil)

    assert render(resolved) == ~s(in:cameras group:"ORD" terminal:"T1")
    assert Enum.map(context.path, & &1.id) == [ctx.ord.id, ctx.t1.id]
    refute context.template_at?
  end

  test "a template opened at a folder below it renders with that folder's values", ctx do
    template =
      authored!(ctx.scope, "Gate wall #{ctx.tag}",
        folder_id: ctx.ord.id,
        folder_template: true,
        variables: %{"site" => %{"default" => "ANY"}}
      )

    assert template.id in Enum.map(Catalog.templates_at(ctx.scope, ctx.t2.id).entries, & &1.id)

    {:ok, {at_t2, context}} = Catalog.with_folder_variables(ctx.scope, template, ctx.t2.id)
    assert context.template_at?
    assert render(at_t2) == ~s(in:cameras group:"ORD" terminal:"T2")

    {:ok, {at_own, _context}} = Catalog.with_folder_variables(ctx.scope, template, nil)
    assert render(at_own) == ~s(in:cameras group:"ORD" terminal:"none")
  end

  test "a folder link is ignored unless the dashboard is a template above that folder", ctx do
    plain = authored!(ctx.scope, "Plain #{ctx.tag}", folder_id: ctx.t1.id)
    sibling_template = authored!(ctx.scope, "Sibling #{ctx.tag}", folder_id: ctx.t1.id, folder_template: true)

    for dashboard <- [plain, sibling_template] do
      {:ok, {resolved, context}} = Catalog.with_folder_variables(ctx.scope, dashboard, ctx.t2.id)
      refute context.template_at?
      assert render(resolved) =~ ~s(terminal:"T1")
    end

    refute sibling_template.id in Enum.map(Catalog.templates_at(ctx.scope, ctx.t2.id).entries, & &1.id)
  end

  test "export leaves out another user's private dashboard", ctx do
    other = operator_user_fixture()
    other_scope = scope(other)
    shared = authored!(ctx.scope, "Shared #{ctx.tag}", folder_id: ctx.t1.id, visibility: :shared, panel?: true)
    hidden = authored!(other_scope, "Hidden #{ctx.tag}", folder_id: ctx.t1.id, visibility: :private, panel?: true)

    {:ok, %{"folders" => [ord]}} = Transfer.export(ctx.scope, ctx.ord.id)
    t1 = Enum.find(ord["folders"], &(&1["name"] == "T1"))
    titles = Enum.map(t1["dashboards"], & &1["title"])

    assert shared.title in titles
    refute hidden.title in titles
  end

  test "import creates a catalog once; importing it again changes nothing", ctx do
    {:ok, parent} = Folders.create(ctx.scope, nil, %{"name" => "Import #{ctx.tag}"})
    document = Jason.encode!(catalog_document(ctx.tag))

    assert {:ok, %{folders_created: 4, dashboards_created: 1, folders_kept: 0, dashboards_kept: 0}} =
             Transfer.import(ctx.scope, parent.id, document)

    tree = FolderTree.subtree(parent.id)
    gate = Enum.find(tree, &(&1.slug == "b12"))
    assert gate.variables == %{"gate" => "B12"}

    assert {:ok, %{folders_created: 0, dashboards_created: 0, folders_kept: 4, dashboards_kept: 1}} =
             Transfer.import(ctx.scope, parent.id, document)

    assert length(FolderTree.subtree(parent.id)) == length(tree)
  end

  test "import keeps an existing dashboard with the slug, even one without panels", ctx do
    {:ok, parent} = Folders.create(ctx.scope, nil, %{"name" => "Keep #{ctx.tag}"})
    empty = authored!(ctx.scope, "Empty #{ctx.tag}", folder_id: ctx.t1.id, slug: "gate-wall-#{ctx.tag}")

    assert {:ok, %{dashboards_created: 0, dashboards_kept: 1}} =
             Transfer.import(ctx.scope, parent.id, Jason.encode!(catalog_document(ctx.tag)))

    {:ok, kept} = Dashboards.get_authored_dashboard(ctx.scope, empty.id, load: [:panels])
    assert kept.panels == []
    assert kept.folder_id == ctx.t1.id
    refute kept.folder_template
  end

  test "import refuses a malformed document before writing anything", ctx do
    {:ok, parent} = Folders.create(ctx.scope, nil, %{"name" => "Refuse #{ctx.tag}"})

    for {bad, field} <- [
          {%{"visibility" => "secret"}, "folders[1].visibility"},
          {%{"variables" => %{"site" => %{"nested" => true}}}, "folders[1].variables"},
          {%{"folders" => %{"slug" => "x", "name" => "X"}}, "folders[1].folders"},
          {%{"name" => String.duplicate("n", 201)}, "folders[1]: name"},
          {%{"dashboards" => [Map.put(gate_wall(ctx.tag, "sfo"), "variables", "site")]}, "folders[1].dashboards[0]"},
          {%{"dashboards" => [put_in(gate_wall(ctx.tag, "sfo"), ["panels", Access.at(0), "position"], "first")]},
           "folders[1].dashboards[0]"},
          {%{"dashboards" => [put_in(gate_wall(ctx.tag, "sfo"), ["panels", Access.at(0), "position"], -1)]},
           "folders[1].dashboards[0]"},
          {%{"dashboards" => [Map.put(gate_wall(ctx.tag, "sfo"), "variables", %{"gate" => %{"options" => [%{}]}})]},
           "folders[1].dashboards[0]"},
          {%{
             "dashboards" => [
               put_in(gate_wall(ctx.tag, "sfo"), ["panels", Access.at(0), "data_binding"], %{"value_field" => %{}})
             ]
           }, "folders[1].dashboards[0]"}
        ] do
      document = catalog_document(ctx.tag)
      document = update_in(document, ["folders"], fn [first, second] -> [first, Map.merge(second, bad)] end)

      assert {:error, message} = Transfer.import(ctx.scope, parent.id, Jason.encode!(document))
      assert message =~ field
      assert [_parent_only] = FolderTree.subtree(parent.id)
    end
  end

  test "a failure after the first folder was written leaves the destination unchanged", ctx do
    {:ok, parent} = Folders.create(ctx.scope, nil, %{"name" => "Atomic #{ctx.tag}"})
    blank_title = Map.put(gate_wall(ctx.tag, "sfo"), "title", "   ")
    document = put_in(catalog_document(ctx.tag), ["folders", Access.at(1), "dashboards"], [blank_title])

    assert {:error, message} = Transfer.import(ctx.scope, parent.id, Jason.encode!(document))
    assert message =~ "sfo-wall-#{ctx.tag}"
    assert [_parent_only] = FolderTree.subtree(parent.id)

    assert {:ok, nil} =
             AuthoredDashboard
             |> Ash.Query.filter(slug == ^"gate-wall-#{ctx.tag}")
             |> Ash.read_one(actor: system_actor())
  end

  test "import refuses what would store but not render, and a dashboard slug used twice", ctx do
    {:ok, parent} = Folders.create(ctx.scope, nil, %{"name" => "Shape #{ctx.tag}"})
    columns = put_in(gate_wall(ctx.tag, "sfo"), ["panels", Access.at(0), "display_config"], %{"table_columns" => "ip"})

    for {dashboards, expected} <- [
          {[columns], "display_config"},
          {[gate_wall(ctx.tag)], "appears more than once"}
        ] do
      document = put_in(catalog_document(ctx.tag), ["folders", Access.at(1), "dashboards"], dashboards)

      assert {:error, message} = Transfer.import(ctx.scope, parent.id, Jason.encode!(document))
      assert message =~ expected
      assert [_parent_only] = FolderTree.subtree(parent.id)
    end
  end

  test "export never derives a slug that another exported dashboard uses", ctx do
    slugless = authored!(ctx.scope, "Gate #{ctx.tag}", folder_id: ctx.t2.id, panel?: true)
    taken = "gate-#{ctx.tag}-#{slugless.dashboard_ref}"
    authored!(ctx.scope, "Explicit #{ctx.tag}", folder_id: ctx.t2.id, slug: taken, panel?: true)

    {:ok, %{"folders" => [%{"dashboards" => exported}]}} = Transfer.export(ctx.scope, ctx.t2.id)
    slugs = Enum.map(exported, & &1["slug"])

    assert length(slugs) == 2
    assert taken in slugs
    assert slugs == Enum.uniq(slugs)
  end

  test "panels built in the workbench survive export and import without their query results", ctx do
    source_query = workbench_source()
    metadata = SourceQueries.upsert_source_metadata(%{}, source_query)
    source = authored!(ctx.scope, "Workbench #{ctx.tag}", folder_id: ctx.t1.id, metadata: metadata)
    assert Jason.encode!(source.metadata) =~ @result_marker
    assert Jason.encode!(source.metadata) =~ @key_marker

    [
      {"Devices", "in:devices limit:10", :table, %{"dataset" => "panel_0a1b2c3d4e"},
       %{"x" => 0, "y" => 8, "w" => 12, "h" => 4}},
      {"Device count", "in:devices", :count, %{"aggregate" => "count", "dataset" => "panel_1b2c3d4e5f"},
       %{"x" => 8, "y" => 12, "w" => 12, "h" => 1}},
      {"Uptime by host", "in:devices limit:20", :bar,
       %{"label_field" => "hostname", "value_field" => "uptime", "dataset" => "source"},
       %{"x" => 0, "y" => 16, "w" => 12, "h" => 4}}
    ]
    |> Enum.with_index(2)
    |> Enum.each(fn {{title, query, visual, binding, layout}, position} ->
      panel!(source, %{
        title: title,
        srql_query: query,
        visual_type: visual,
        data_binding: binding,
        layout: layout,
        position: position
      })
    end)

    panel!(source, %{title: "API default layout", srql_query: "in:devices limit:5", position: 7})
    panel!(source, %{title: "API partial layout", srql_query: "in:devices limit:6", layout: %{"w" => 6}, position: 8})

    table = SourceQueries.panel_attrs_from_output(%{source | panels: []}, source_query, :table, %{})
    panel!(source, table)
    bar = SourceQueries.panel_attrs_from_output(%{source | panels: [table]}, source_query, :bar, %{})
    panel!(source, bar)

    assert {Map.take(table.layout, ~w(x y w h)), Map.take(bar.layout, ~w(x y w h))} ==
             {%{"x" => 0, "y" => 0, "w" => 12, "h" => 8}, %{"x" => 4, "y" => 0, "w" => 4, "h" => 4}}

    {:ok, document} = Transfer.export(ctx.scope, ctx.t1.id)
    refute Jason.encode!(document) =~ @result_marker
    refute Jason.encode!(document) =~ @key_marker
    [%{"dashboards" => [exported]}] = document["folders"]
    assert [%{"srql_query" => _} = exported_source] = exported["metadata"]["source_queries"]
    refute Map.has_key?(exported_source, "sample_rows")
    assert field_shapes(exported_source) == [{"detail", "object"}, {"total", "number"}, {"vendor_name", "string"}]

    carried =
      exported_source
      |> Map.merge(%{"sample_rows" => [%{"vendor_name" => @result_marker}], @key_marker => %{"rows" => 1}})
      |> Map.update!("fields", fn fields ->
        Enum.map(fields, &Map.merge(&1, %{"sample" => @result_marker, "json_paths" => [@key_marker]}))
      end)

    document =
      put_in(document, ["folders", Access.at(0), "dashboards", Access.at(0), "metadata", "source_queries"], [carried])

    {:ok, target} = Folders.create(ctx.scope, nil, %{"name" => "Copy #{ctx.tag}"})
    assert {:ok, %{dashboards_created: 1}} = Transfer.import(ctx.scope, target.id, Jason.encode!(document))

    copy =
      AuthoredDashboard
      |> Ash.Query.filter(title == ^source.title and id != ^source.id)
      |> Ash.Query.load(:panels)
      |> Ash.read_one!(actor: system_actor())

    {:ok, source} = Dashboards.get_authored_dashboard(ctx.scope, source.id, load: [:panels])
    assert panel_shapes(copy) == panel_shapes(source)
    assert length(copy.panels) == 7
    assert [copied_source] = copy.metadata["source_queries"]
    assert copied_source["srql_query"] == source_query.srql_query
    refute Map.has_key?(copied_source, "sample_rows")
    assert field_shapes(copied_source) == field_shapes(exported_source)
    stored = Jason.encode!([copy.metadata, Enum.map(copy.panels, &Map.take(&1, @panel_config))])
    refute stored =~ @result_marker
    refute stored =~ @key_marker

    assert [%{srql_query: query, fields: [_, _, _], panel_count: 2} = reopened] = SourceQueries.source_queries(copy)
    assert query == source_query.srql_query

    assert %{data_binding: %{"label_field" => "vendor_name", "value_field" => "total"}} =
             SourceQueries.panel_attrs_from_output(copy, reopened, :bar, %{})
  end

  test "a panel cloned into another dashboard exports without its link and imports", ctx do
    source_query = workbench_source()
    metadata = SourceQueries.upsert_source_metadata(%{}, source_query)
    origin = authored!(ctx.scope, "Origin #{ctx.tag}", folder_id: ctx.t1.id, metadata: metadata)
    linked = panel!(origin, SourceQueries.panel_attrs_from_output(%{origin | panels: []}, source_query, :table, %{}))
    assert linked.metadata["source_query_id"] == source_query.id

    clone = authored!(ctx.scope, "Clone #{ctx.tag}", folder_id: ctx.t1.id)
    {:ok, clone} = Dashboards.get_authored_dashboard(ctx.scope, clone.id, load: [:panels])
    {:ok, cloned} = Dashboards.create_authored_panel(ctx.scope, PanelParams.duplicate_attrs(linked, clone))
    assert cloned.metadata["source_query_id"] == source_query.id

    {:ok, document} = Transfer.export(ctx.scope, ctx.t1.id)
    [%{"dashboards" => exported}] = document["folders"]
    links = Map.new(exported, fn %{"title" => title, "panels" => [panel]} -> {title, panel["source_query_id"]} end)
    assert links == %{origin.title => source_query.id, clone.title => nil}

    {:ok, target} = Folders.create(ctx.scope, nil, %{"name" => "Clone copy #{ctx.tag}"})
    assert {:ok, %{dashboards_created: 2}} = Transfer.import(ctx.scope, target.id, Jason.encode!(document))

    copy =
      AuthoredDashboard
      |> Ash.Query.filter(title == ^origin.title and id != ^origin.id)
      |> Ash.Query.load(:panels)
      |> Ash.read_one!(actor: system_actor())

    assert %{panel_count: 1} = SourceQueries.find_source(copy, source_query.id)
  end

  test "dashboard references are drawn unused by stored dashboards and by each other", ctx do
    stored = authored!(ctx.scope, "Stored ref #{ctx.tag}", folder_id: ctx.t1.id).dashboard_ref

    %{rows: used} =
      ServiceRadar.Repo.query!(
        "SELECT dashboard_ref FROM platform.authored_dashboards WHERE dashboard_ref BETWEEN 9999000 AND 9999999"
      )

    used = MapSet.new(used, fn [ref] -> ref end)
    [first, second] = 9_999_000..9_999_999 |> Enum.reject(&MapSet.member?(used, &1)) |> Enum.take(2)
    Process.put(:ref_draws, [stored, first, first, second])

    draw = fn ->
      [ref | rest] = Process.get(:ref_draws)
      Process.put(:ref_draws, rest)
      ref
    end

    assert {:ok, [^first, ^second]} = SystemReports.allocate_dashboard_refs(2, draw)
  end

  defp workbench_source do
    rows =
      Visuals.normalize_rows([
        %{"vendor_name" => @result_marker, "total" => 42, "detail" => %{@key_marker => 1}}
      ])

    fields = Visuals.infer_fields(rows)
    preview = %{fields: fields, rows: rows, compatible_visuals: Visuals.compatible_visuals(rows, fields)}

    SourceQueries.source_from_preview(
      %{"name" => "Device total", "srql_query" => "in:devices stats:\"count() as total\" by vendor_name"},
      preview
    )
  end

  defp field_shapes(source), do: Enum.map(source["fields"], &{&1["name"], &1["type"]})

  defp panel_shapes(dashboard) do
    dashboard.panels
    |> Enum.sort_by(& &1.position)
    |> Enum.map(&{&1.title, &1.srql_query, &1.visual_type, &1.data_binding, &1.layout})
  end

  defp render(dashboard) do
    variables = DashboardVariables.list(dashboard)
    DashboardVariables.substitute(@query, DashboardVariables.values(variables, %{}), variables)
  end

  defp authored!(scope, title, opts) do
    {folder_id, opts} = Keyword.pop(opts, :folder_id)
    {panel?, opts} = Keyword.pop(opts, :panel?, false)
    attrs = Map.merge(%{title: title, visibility: :shared, status: :active}, Map.new(opts))

    {:ok, dashboard} = Dashboards.create_authored_dashboard(scope, attrs)
    {:ok, dashboard} = Folders.move(scope, :authored, dashboard.id, folder_id)

    if panel? do
      panel!(dashboard, %{
        title: "Devices",
        srql_query: "in:devices limit:10",
        visual_type: :table,
        layout: %{"x" => 0, "y" => 0, "w" => 12, "h" => 4},
        position: 0
      })
    end

    dashboard
  end

  defp panel!(dashboard, attrs) do
    DashboardPanel
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :dashboard_id, dashboard.id))
    |> Ash.create!(actor: system_actor())
  end

  defp gate_wall(tag, site \\ "gate") do
    %{
      "version" => 1,
      "slug" => "#{site}-wall-#{tag}",
      "title" => "Gate wall #{tag}",
      "folder_template" => true,
      "panels" => [
        %{
          "title" => "Cameras",
          "srql_query" => "in:devices limit:10",
          "visual_type" => "table",
          "layout" => %{"x" => 0, "y" => 0, "w" => 12, "h" => 4}
        }
      ]
    }
  end

  defp catalog_document(tag) do
    %{
      "format" => "serviceradar.dashboard-catalog",
      "version" => 1,
      "folders" => [
        %{
          "slug" => "ord",
          "name" => "ORD",
          "variables" => %{"site" => "ORD"},
          "dashboards" => [gate_wall(tag)],
          "folders" => [
            %{
              "slug" => "t1",
              "name" => "Terminal 1",
              "folders" => [%{"slug" => "b12", "name" => "Gate B12", "variables" => %{"gate" => "B12"}}]
            }
          ]
        },
        %{"slug" => "sfo", "name" => "SFO", "variables" => %{"site" => "SFO"}}
      ]
    }
  end

  defp scope(user), do: Scope.for_user(user, permissions: RBAC.permissions_for_user(user))
end

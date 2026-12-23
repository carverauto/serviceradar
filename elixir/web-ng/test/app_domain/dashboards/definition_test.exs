defmodule ServiceRadarWebNG.Dashboards.DefinitionTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards.Definition
  alias ServiceRadarWebNG.Dashboards.DefinitionLoader
  alias ServiceRadarWebNG.Dashboards.DefinitionSerializer
  alias ServiceRadarWebNG.Dashboards.SystemReports
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.SourceQueries

  @moduletag :db_free

  # Every assertion below exercises Definition.validate/2 or
  # Definition.selects_field?/2 -- the production rules -- rather than
  # recomputing them here. A test that reimplements the rule it is checking
  # passes even when the two have drifted, which is how three earlier tests in
  # this work managed to assert nothing.

  defp panel(overrides \\ %{}) do
    Map.merge(
      %{
        "title" => "A panel",
        "srql_query" => "in:mtr_hops time:last_24h stats:loss_ratio(sent, received) as loss by addr limit:20",
        "visual_type" => "bar",
        "data_binding" => %{"label_field" => "addr", "value_field" => "loss"},
        "layout" => %{"x" => 0, "y" => 0, "w" => 6, "h" => 5},
        "position" => 0
      },
      overrides
    )
  end

  defp definition(overrides \\ %{}) do
    Map.merge(
      %{
        "version" => 1,
        "slug" => "example",
        "title" => "Example",
        "panels" => [panel()]
      },
      overrides
    )
  end

  defp usable_source(id) do
    %{
      "id" => id,
      "name" => "Source #{id}",
      "srql_query" => "in:devices limit:5",
      "fields" => [],
      "compatible_visuals" => [],
      "outputs" => []
    }
  end

  describe "slug" do
    test "refuses a slug the builder would refuse" do
      for slug <- ["Fleet_Report", "-leading", "trailing-", "double--dash", "9starts-with-digit"] do
        assert {:error, message} = Definition.validate(definition(%{"slug" => slug}), "example.json")
        assert message =~ "slug", "#{slug} must be refused"
      end
    end

    test "accepts a lowercase dashed slug" do
      assert {:ok, %{slug: "fleet-report-2"}} =
               Definition.validate(definition(%{"slug" => "fleet-report-2"}), "example.json")
    end
  end

  describe "version handling" do
    test "accepts a supported version" do
      assert {:ok, parsed} = Definition.validate(definition(), "example.json")
      assert parsed.version == 1
      assert parsed.slug == "example"
    end

    test "refuses an unrecognised version and names the file" do
      # A refusal, never a skip: a definition the loader ignores is
      # indistinguishable from one that was never shipped.
      assert {:error, message} =
               Definition.validate(definition(%{"version" => 99}), "future.json")

      assert message =~ "future.json"
      assert message =~ "99"
    end

    test "refuses a missing version" do
      raw = Map.delete(definition(), "version")
      assert {:error, message} = Definition.validate(raw, "nover.json")
      assert message =~ "version"
    end

    test "refuses a non-object definition" do
      assert {:error, message} = Definition.validate(%{}, "empty.json")
      assert message =~ "empty.json"
    end
  end

  describe "layout rules" do
    test "refuses a panel with no layout" do
      # The defect this prevents shipped once: panels that all omit layout
      # default to the same grid cell and only one renders, while the builder
      # canvas still shows them spread out.
      raw = definition(%{"panels" => [Map.delete(panel(), "layout")]})

      assert {:error, message} = Definition.validate(raw, "nolayout.json")
      assert message =~ "layout"
      assert message =~ "same"
    end

    test "refuses a layout missing integer dimensions" do
      raw = definition(%{"panels" => [panel(%{"layout" => %{"x" => 0, "y" => 0, "w" => "6"}})]})

      assert {:error, message} = Definition.validate(raw, "badlayout.json")
      assert message =~ "integer"
    end

    test "refuses a layout that overflows the grid" do
      raw =
        definition(%{
          "panels" => [panel(%{"layout" => %{"x" => 8, "y" => 0, "w" => 6, "h" => 4}})]
        })

      assert {:error, message} = Definition.validate(raw, "overflow.json")
      assert message =~ "overflow"
    end

    test "refuses panels that occupy the same grid cell" do
      same = %{"x" => 0, "y" => 0, "w" => 6, "h" => 4}

      raw =
        definition(%{
          "panels" => [
            panel(%{"layout" => same, "position" => 0}),
            panel(%{"layout" => same, "position" => 1})
          ]
        })

      assert {:error, message} = Definition.validate(raw, "overlap.json")
      assert message =~ "overlap"
      assert {:ok, %{panels: [_, _]}} = Definition.validate(raw, "overlap.json", catalog: true)
    end

    test "keeps an off-grid layout the workbench stored only under the catalog option" do
      stored = %{"x" => 8, "y" => -2, "w" => 12, "h" => 0}
      raw = definition(%{"panels" => [panel(%{"layout" => stored})]})

      assert {:error, _message} = Definition.validate(raw, "offgrid.json")
      assert {:ok, %{panels: [%{layout: ^stored}]}} = Definition.validate(raw, "offgrid.json", catalog: true)
    end

    test "keeps a missing, empty or partial stored layout only under the catalog option" do
      for {layout, kept} <- [{nil, %{}}, {%{}, %{}}, {%{"w" => 6}, %{"w" => 6}}] do
        raw = definition(%{"panels" => [Map.put(panel(), "layout", layout)]})

        assert {:error, message} = Definition.validate(raw, "layout.json")
        assert message =~ "layout"
        assert {:ok, %{panels: [%{layout: ^kept}]}} = Definition.validate(raw, "layout.json", catalog: true)
      end

      raw = definition(%{"panels" => [panel(%{"layout" => [1, 2]})]})
      assert {:error, message} = Definition.validate(raw, "layout.json", catalog: true)
      assert message =~ "layout is malformed"
    end
  end

  describe "source query linkage" do
    test "a catalog panel keeps a link to a source query of its own dashboard" do
      metadata = %{"source_queries" => [usable_source("src_a")]}
      raw = definition(%{"metadata" => metadata, "panels" => [panel(%{"source_query_id" => "src_a"})]})

      assert {:ok, %{panels: [%{metadata: %{"source_query_id" => "src_a"}}]}} =
               Definition.validate(raw, "linked.json", catalog: true)

      assert {:ok, %{panels: [panel]}} = Definition.validate(raw, "linked.json")
      refute Map.has_key?(panel, :metadata)
    end

    test "a catalog panel naming another source or a non-string is refused at its location" do
      metadata = %{"source_queries" => [usable_source("src_a")]}

      for link <- ["src_b", 7] do
        raw = definition(%{"metadata" => metadata, "panels" => [panel(%{"source_query_id" => link})]})
        assert {:error, message} = Definition.validate(raw, "linked.json", catalog: true)
        assert message =~ "linked.json panel 0: source_query_id"
      end
    end

    test "a link to a source the editor would discard is refused" do
      metadata = %{"source_queries" => [%{"id" => "src_a"}]}
      raw = definition(%{"metadata" => metadata, "panels" => [panel(%{"source_query_id" => "src_a"})]})

      assert {:error, message} = Definition.validate(raw, "linked.json", catalog: true)
      assert message =~ ~s(linked.json panel 0: source_query_id "src_a" names no source query)
    end

    test "two usable source queries sharing an id are refused" do
      metadata = %{"source_queries" => [usable_source("src_a"), usable_source("src_a")]}
      raw = definition(%{"metadata" => metadata})

      assert {:error, message} = Definition.validate(raw, "linked.json", catalog: true)
      assert message =~ ~s(linked.json: source query id "src_a" appears more than once)
    end

    test "accepts panels tiled without overlap" do
      raw =
        definition(%{
          "panels" => [
            panel(%{"layout" => %{"x" => 0, "y" => 0, "w" => 6, "h" => 5}, "position" => 0}),
            panel(%{"layout" => %{"x" => 6, "y" => 0, "w" => 6, "h" => 5}, "position" => 1})
          ]
        })

      assert {:ok, parsed} = Definition.validate(raw, "tiled.json")
      assert length(parsed.panels) == 2
    end
  end

  describe "visual type" do
    test "refuses a type the panel resource would not accept" do
      raw = definition(%{"panels" => [panel(%{"visual_type" => "sunburst"})]})

      assert {:error, message} = Definition.validate(raw, "badvisual.json")
      assert message =~ "sunburst"
    end

    test "resolves a known type to the resource's own atom without creating one" do
      assert {:ok, parsed} = Definition.validate(definition(), "ok.json")
      assert hd(parsed.panels).visual_type in Definition.allowed_visual_types()
    end

    test "the allowed list comes from the resource, not a local copy" do
      # If the resource gains or loses a visual type, this follows it.
      assert :table in Definition.allowed_visual_types()
      assert :bar in Definition.allowed_visual_types()
    end
  end

  describe "selects_field?/2" do
    test "recognises a stats alias" do
      query = "in:mtr_hops stats:loss_ratio(sent, received) as loss by addr limit:20"
      assert Definition.selects_field?(query, "loss")
    end

    test "does not match a field that is merely a substring of a function name" do
      # The precise trap: "loss" is a substring of "loss_ratio", so a naive
      # substring check passes even when no `as loss` alias exists.
      query = "in:mtr_hops stats:loss_ratio(sent, received) as packet_loss by addr limit:20"
      refute Definition.selects_field?(query, "loss")
      assert Definition.selects_field?(query, "packet_loss")
    end

    test "recognises a bare group dimension" do
      query = "in:mtr_hops stats:count() as n by addr limit:10"
      assert Definition.selects_field?(query, "addr")
    end

    test "recognises a group dimension in a multi-dimension clause" do
      query = "in:mtr_hops stats:count() as n by addr,hop_number limit:10"
      assert Definition.selects_field?(query, "addr")
      assert Definition.selects_field?(query, "hop_number")
    end

    test "recognises the implicit bucket only when a time dimension exists" do
      bucketed = "in:mtr_hops stats:count() as n by time:1h limit:100"
      plain = "in:mtr_hops stats:count() as n by addr limit:100"

      assert Definition.selects_field?(bucketed, "bucket")
      refute Definition.selects_field?(plain, "bucket")
    end

    test "recognises a dimension at the end of a quoted stats expression" do
      # A multi-aggregation projection is quoted, so the by clause ends at a
      # closing quote rather than whitespace. Splitting naively yields
      # `hop_number"` and the dimension silently fails to match its binding.
      # The shipped MTR definition caught this before any test did.
      query =
        "in:mtr_hops time:last_24h stats:\"loss_ratio(sent, received) as loss, " <>
          "count() as samples by hop_number\" sort:hop_number:asc limit:40"

      assert Definition.selects_field?(query, "hop_number")
      assert Definition.selects_field?(query, "loss")
      assert Definition.selects_field?(query, "samples")
    end

    test "does not treat sort or limit tokens as dimensions" do
      query = "in:mtr_hops stats:count() as n by addr sort:n:desc limit:10"
      refute Definition.selects_field?(query, "sort")
      refute Definition.selects_field?(query, "limit")
    end
  end

  describe "data bindings" do
    test "refuses a binding naming a field the query does not select" do
      raw =
        definition(%{
          "panels" => [panel(%{"data_binding" => %{"value_field" => "nonexistent"}})]
        })

      assert {:error, message} = Definition.validate(raw, "badbind.json")
      assert message =~ "nonexistent"
    end

    test "accepts an empty binding" do
      raw = definition(%{"panels" => [panel(%{"data_binding" => %{}})]})
      assert {:ok, _} = Definition.validate(raw, "nobind.json")
    end

    test "accepts the bindings the workbench saves on a query that returns entity columns" do
      binding = %{
        "dataset" => "panel_0a1b2c3d4e",
        "label_field" => "hostname",
        "aggregate" => "count",
        "empty_value" => "0"
      }

      workbench_panel =
        panel(%{"srql_query" => "in:devices limit:10", "visual_type" => "table", "data_binding" => binding})

      raw = definition(%{"panels" => [workbench_panel]})

      assert {:ok, %{panels: [%{data_binding: ^binding}]}} = Definition.validate(raw, "workbench.json")
    end

    test "accepts what the workbench saves for a numeric-only stats query, whose label is unset" do
      fields = [%{"name" => "total", "type" => "number"}]
      preview = %{fields: fields, rows: [%{"total" => 42}], compatible_visuals: ["bar"]}
      params = %{"name" => "Device total", "srql_query" => "in:devices stats:\"count() as total\""}
      source = SourceQueries.source_from_preview(params, preview)
      attrs = SourceQueries.panel_attrs_from_output(%{id: nil, panels: []}, source, :bar, %{})

      raw =
        %{slug: "bench", title: "Bench", description: nil, default_time_range: nil, variables: %{}}
        |> Map.put(:metadata, SourceQueries.upsert_source_metadata(%{}, source))
        |> Map.put(:panels, [attrs])
        |> DefinitionSerializer.serialize()
        |> Jason.encode!()
        |> Jason.decode!()

      assert %{"label_field" => nil, "value_field" => "total"} = attrs.data_binding
      assert {:ok, %{panels: [%{data_binding: %{"value_field" => "total"}}]}} = Definition.validate(raw, "bench.json")

      unknown = put_in(raw, ["panels", Access.at(0), "data_binding", "value_field"], "missing")
      assert {:error, message} = Definition.validate(unknown, "bench.json")
      assert message =~ "missing"
    end

    test "a query whose only stats-like key is rollup_stats: is not held to the projection check" do
      rollup =
        panel(%{
          "srql_query" => "in:logs time:last_24h rollup_stats:severity",
          "data_binding" => %{"value_field" => "total"}
        })

      assert {:ok, _} = Definition.validate(definition(%{"panels" => [rollup]}), "rollup.json")
    end

    test "a catalog transfer keeps a stored binding its query does not name, but not a non-string field" do
      stored = definition(%{"panels" => [panel(%{"data_binding" => %{"value_field" => "nonexistent"}})]})

      assert {:ok, %{panels: [%{data_binding: %{"value_field" => "nonexistent"}}]}} =
               Definition.validate(stored, "c.json", catalog: true)

      numeric = definition(%{"panels" => [panel(%{"data_binding" => %{"value_field" => 7}})]})
      assert {:error, message} = Definition.validate(numeric, "c.json", catalog: true)
      assert message =~ ~s(c.json panel 0: data_binding is malformed)
      assert message =~ "data_binding.value_field"
    end

    test "a stats query keeps its field check but ignores entries that are not fields" do
      binding = %{"label_field" => "addr", "value_field" => "loss", "dataset" => "source"}
      assert {:ok, _} = Definition.validate(definition(%{"panels" => [panel(%{"data_binding" => binding})]}), "s.json")
    end
  end

  describe "attribute types" do
    test "refuses a dashboard or panel attribute the resource could not store" do
      labelled = %{"table_columns" => [%{"field" => "addr", "label" => %{"text" => "Address"}}]}

      for {raw, field} <- [
            {definition(%{"variables" => "site"}), "variables"},
            {definition(%{"metadata" => ["x"]}), "metadata"},
            {definition(%{"description" => 7}), "description"},
            {definition(%{"default_time_range" => %{}}), "default_time_range"},
            {definition(%{"panels" => [panel(%{"display_config" => "big"})]}), "display_config"},
            {definition(%{"panels" => [panel(%{"visual_config" => 1})]}), "visual_config"},
            {definition(%{"panels" => [panel(%{"position" => "first"})]}), "position"},
            {definition(%{"panels" => [panel(%{"position" => -1})]}), "position"},
            {definition(%{"panels" => [panel(%{"data_binding" => false})]}), "data_binding"},
            {definition(%{"panels" => [panel(%{"data_binding" => %{"value_field" => %{"x" => 1}}})]}), "value_field"},
            {definition(%{"panels" => [panel(%{"data_binding" => %{"label_field" => 7}})]}), "label_field"},
            {definition(%{"variables" => %{"site" => %{"options" => [%{}]}}}), "site"},
            {definition(%{"variables" => %{"site" => %{"default" => ["a"]}}}), "site"},
            {definition(%{"panels" => [panel(%{"display_config" => labelled})]}), "table_column_label"},
            {definition(%{"panels" => [panel(%{"display_config" => %{"table_columns" => [%{"field" => false}]}})]}),
             "invalid_field_reference"},
            {definition(%{"panels" => [panel(%{"visual_config" => %{"trend_lookback_days" => %{"d" => 7}}})]}),
             "visual_config.trend_lookback_days"},
            {definition(%{"panels" => [panel(%{"display_config" => %{"unit" => ["ms"]}})]}), "display_config.unit"},
            {definition(%{"panels" => [panel(%{"data_binding" => %{"empty_value" => true}})]}),
             "data_binding.empty_value"}
          ] do
        assert {:error, message} = Definition.validate(raw, "typed.json")
        assert message =~ field
      end
    end

    test "accepts unset bindings and scalar variable settings" do
      binding = %{"label_field" => nil, "status_field" => "", "value_field" => "loss", "empty_value" => 0}
      variables = %{"site" => %{"options" => ["a", 2, true], "default" => "a", "label" => "Site"}}
      raw = definition(%{"variables" => variables, "panels" => [panel(%{"data_binding" => binding})]})

      assert {:ok, %{variables: ^variables, panels: [%{data_binding: ^binding}]}} = Definition.validate(raw, "ok.json")
    end

    test "accepts a null or absent table column list and a string or absent column label" do
      for display <- [
            %{"table_columns" => nil, "unit" => "ms", "caption" => nil},
            %{"table_columns" => [%{"field" => "addr"}, %{"field" => "loss", "label" => "Loss"}]}
          ] do
        raw = definition(%{"panels" => [panel(%{"display_config" => display})]})
        assert {:ok, %{panels: [%{display_config: ^display}]}} = Definition.validate(raw, "columns.json")
      end
    end
  end

  describe "shipped definitions" do
    test "every definition that ships with the product validates" do
      # The definitions are data, so nothing else would catch a malformed one
      # until a dashboard failed to appear in the library with no explanation.
      assert SystemReports.definition_errors() == []
    end

    test "the shipped set includes all built-in dashboards" do
      slugs = Enum.map(SystemReports.dashboard_specs(), & &1.slug)

      assert SystemReports.new_devices_slug() in slugs
      assert SystemReports.mtr_path_analytics_slug() in slugs
      assert SystemReports.result_ingestion_lanes_slug() in slugs
    end

    test "the new-devices query is still derived from its definition" do
      # Callers outside this module read this; it used to be a module constant.
      assert SystemReports.new_devices_query() =~ "in:devices"
      assert SystemReports.new_devices_query() =~ "first_seen:last_30d"
    end

    test "the loader reports a bad file rather than skipping it" do
      with_definition_dir(
        %{
          "index.json" => index_json([{"broken", "broken.json", true}]),
          "broken.json" => ~s({"version": 1, "slug": "broken"})
        },
        fn dir ->
          assert %{definitions: [], errors: [error]} = DefinitionLoader.load_all(dir)
          assert error =~ "broken.json"
        end
      )
    end

    test "a definition file the index does not list is an error, not an omission" do
      with_definition_dir(
        %{
          "index.json" => index_json([{"example", "example.json", true}]),
          "example.json" => Jason.encode!(definition()),
          "forgotten.json" => Jason.encode!(definition(%{"slug" => "forgotten"}))
        },
        fn dir ->
          assert %{definitions: [%{slug: "example"}], errors: [error]} = DefinitionLoader.load_all(dir)
          assert error =~ "forgotten.json"
          assert error =~ "not listed"
        end
      )
    end

    test "a definition whose slug differs from its index entry is refused" do
      with_definition_dir(
        %{
          "index.json" => index_json([{"advertised", "example.json", true}]),
          "example.json" => Jason.encode!(definition())
        },
        fn dir ->
          assert %{definitions: [], errors: [error]} = DefinitionLoader.load_all(dir)
          assert error =~ "does not match its index entry"
        end
      )
    end

    test "definition files without an index are refused" do
      with_definition_dir(%{"example.json" => Jason.encode!(definition())}, fn dir ->
        assert %{definitions: [], errors: [error]} = DefinitionLoader.load_all(dir)
        assert error =~ "index.json"
      end)
    end

    test "each loaded definition carries its index flag, path and content hash" do
      body = Jason.encode!(definition())

      with_definition_dir(
        %{"index.json" => index_json([{"example", "example.json", false}]), "example.json" => body},
        fn dir ->
          assert %{definitions: [loaded], errors: []} = DefinitionLoader.load_all(dir)
          assert loaded.enabled_by_default == false
          assert loaded.source_path == "example.json"
          assert loaded.content_hash == :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)
        end
      )
    end

    test "an unreadable directory yields no definitions and no crash" do
      assert %{definitions: [], errors: []} =
               DefinitionLoader.load_all(Path.join(System.tmp_dir!(), "sr_defs_absent"))
    end
  end

  defp index_json(entries) do
    Jason.encode!(%{
      "version" => 1,
      "reports" =>
        Enum.map(entries, fn {slug, path, enabled} ->
          %{"slug" => slug, "path" => path, "enabled_by_default" => enabled}
        end)
    })
  end

  defp with_definition_dir(files, fun) do
    dir = Path.join(System.tmp_dir!(), "sr_defs_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Enum.each(files, fn {name, body} -> File.write!(Path.join(dir, name), body) end)

    try do
      fun.(dir)
    after
      File.rm_rf!(dir)
    end
  end

  describe "camera grid panels" do
    defp camera_grid(overrides) do
      panel(
        Map.merge(
          %{"srql_query" => "in:cameras group:$site", "visual_type" => "camera_grid", "data_binding" => %{}},
          overrides
        )
      )
    end

    test "an exported wall imports with the same query, pins, options and layout" do
      config = %{
        "page_size" => 16,
        "pinned_camera_ids" => ["00000000-0000-4000-8000-00000000000b", "00000000-0000-4000-8000-00000000000a"],
        "tour_interval_seconds" => 20,
        "show_offline" => false
      }

      wall = definition(%{"panels" => [camera_grid(%{"visual_config" => config})]})
      assert {:ok, spec} = Definition.validate(wall, "wall.json")
      assert [%{visual_type: :camera_grid, visual_config: ^config}] = spec.panels

      exported =
        spec
        |> Map.new()
        |> Map.put(:panels, Enum.map(spec.panels, &struct!(ServiceRadar.Dashboards.DashboardPanel, &1)))
        |> DefinitionSerializer.serialize()

      assert {:ok, again} = Definition.validate(exported, "exported.json")
      assert again.panels == spec.panels
    end

    test "refuses a query for anything but cameras and an option outside the format" do
      for {overrides, reason} <- [
            {%{"srql_query" => "in:devices group:$site"}, "in:cameras"},
            {%{"visual_config" => %{"page_size" => 12}}, "page_size"}
          ] do
        wall = definition(%{"panels" => [camera_grid(overrides)]})
        assert {:error, message} = Definition.validate(wall, "wall.json")
        assert message =~ "wall.json panel 0"
        assert message =~ reason
      end
    end
  end
end

defmodule ServiceRadarWebNGWeb.Components.SRQLComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Socket
  alias ServiceRadarSRQL.Native
  alias ServiceRadarWebNGWeb.Layouts
  alias ServiceRadarWebNGWeb.SRQL.Builder
  alias ServiceRadarWebNGWeb.SRQL.Page
  alias ServiceRadarWebNGWeb.SRQLComponents

  @moduletag :db_free

  test "resource context survives filter edits and is offered only with both permissions" do
    scope = %{permissions: MapSet.new(~w(devices.view observability.events.view))}
    assert {:ok, state} = Builder.parse("in:events context:resource time:last_1h sort:time:asc limit:7")
    filters = [%{"field" => "severity", "op" => "equals", "value" => "High"}]
    updated = Builder.update(state, %{"filters" => filters})
    query = Builder.build(updated)
    assert query =~ "in:events context:resource time:last_1h"
    assert query =~ "severity:"
    assert query =~ "sort:time:asc limit:7"
    assert {:ok, ^updated} = Builder.parse(query)

    render = fn current ->
      render_component(&SRQLComponents.srql_query_builder/1, builder: updated, current_scope: current)
    end

    assert render.(scope) =~ "Resource context"
    refute render.(%{permissions: MapSet.new(["observability.events.view"])}) =~ "Resource context"
    refute render.(nil) =~ "Resource context"
    refute Builder.build(Builder.update(updated, %{"entity" => "devices"})) =~ "context:"
    refute Builder.build(Builder.update(updated, %{"context" => ""})) =~ "context:"
  end

  test "unsupported projections stay in the text editor" do
    for suffix <-
          ~w[context:resource fields:id stats:count() mode:stream bucket:1m agg:avg rollup_stats:severity in:logs time:last_13h] do
      assert {:error, _} = Builder.parse("in:events context:resource sort:time:desc limit:5 " <> suffix)
    end

    for query <- [
          "in:events context:resource time:last_1h time:last_7d sort:time:desc limit:5",
          "in:events context:resource sort:time:desc limit:5 limit:10",
          "in:logs context:resource sort:timestamp:asc sort:severity_number:desc limit:5",
          "in:logs context:resource sort:timestamp:asc,severity_number:desc limit:5",
          ~s(in:logs context:resource message:"disk,full" sort:timestamp:desc limit:5),
          ~s(in:logs context:resource !message:"disk,full" sort:timestamp:desc limit:5),
          "in:logs context:resource limit:1",
          "in:events context:resource sort:time:desc",
          "in:activity context:resource sort:time:desc limit:5",
          "in:events CONTEXT:resource sort:time:desc limit:5",
          "in:events context:Resource sort:time:desc limit:5",
          ~s(in:events context:"resource" sort:time:desc limit:5)
        ] do
      assert {:error, _} = Builder.parse(query)
    end

    assert {:ok, %{"context" => "resource"}} =
             Builder.parse(~s(in:logs context:resource message:"disk full" sort:timestamp:asc limit:5))

    assert {:error, _} = Builder.parse("in:devices context:resource")
    assert {:error, _} = Builder.parse("in:logs context:other")
    assert {:ok, state} = Builder.parse(~s(in:events message:"context:resource"))
    refute Map.has_key?(state, "context")
  end

  test "resource context edits only filters and sorts that native SRQL supports" do
    logs_scope = %{permissions: MapSet.new(~w(devices.view observability.logs.view))}

    source_sql = fn query ->
      assert {:ok, json} = Native.translate(query, nil, nil, nil, "legacy")
      json |> Jason.decode!() |> get_in(["read_model", "source", "sql"])
    end

    for query <- [
          "in:logs context:resource message:%disk% sort:timestamp:desc limit:5",
          "in:events context:resource !severity:%low% sort:time:asc limit:5",
          "in:alerts context:resource title:%disk% sort:title:asc limit:5"
        ] do
      assert {:ok, state} = Builder.parse(query)
      assert source_sql.(Builder.build(state)) =~ ~r/ilike/i
    end

    assert source_sql.("in:logs context:resource severity_text:%ERR% sort:timestamp:desc limit:5") =~ "= "
    refute source_sql.("in:logs context:resource severity_text:%ERR% sort:timestamp:desc limit:5") =~ ~r/ilike/i

    for query <- [
          "in:logs context:resource severity_text:%ERR% sort:timestamp:desc limit:5",
          "in:events context:resource event_id:abc sort:time:desc limit:5",
          "in:logs context:resource severity_number:>=4 sort:timestamp:desc limit:5",
          "in:events context:resource severity_id:4 sort:time:desc limit:5",
          "in:alerts context:resource !event_id:abc sort:timestamp:desc limit:5",
          "in:logs context:resource sort:time:asc limit:5"
        ] do
      assert {:error, _} = Builder.parse(query)
    end

    assert {:ok, state} = Builder.parse("in:logs context:resource message:%4% sort:timestamp:desc limit:5")
    assert Builder.update(state, %{"filters" => [%{"field" => "severity", "op" => "gte", "value" => "4"}]}) == state

    assert {:ok, %{"filters" => [%{"op" => "gte"}]} = compared} =
             Builder.parse("in:logs message:>=4 sort:timestamp:desc limit:5")

    kept = Builder.update(compared, %{"context" => "resource"})
    refute Map.has_key?(kept, "context")
    assert Builder.build(kept) =~ " message:>=4 "

    edited = Builder.update(state, %{"filters" => [%{"field" => "message", "op" => "contains", "value" => "disk"}]})
    assert {:ok, json} = Native.translate(Builder.build(edited), nil, nil, nil, "legacy")
    translated = Jason.decode!(json)
    assert translated["pagination"]["limit"] == 5
    assert translated["read_model"]["source"]["sql"] =~ ~r/ilike/i
    assert translated["read_model"]["source"]["sql"] =~ ~r/order by[^)]*timestamp/i
    assert Jason.encode!(translated["read_model"]["source"]["params"]) =~ "%disk%"

    assert {:ok, plain_json} = Native.translate("in:logs message:100% limit:5", nil, nil, nil, "legacy")
    assert Jason.decode!(plain_json)["sql"] =~ ~r/ilike/i
    assert {:error, _} = Builder.parse("in:logs context:resource sort:timestamp:asc limit:5 message:%can't%")

    assert {:ok, ascending} = Builder.parse("in:alerts sort:triggered_at:asc limit:5")
    enabled = Builder.update(ascending, %{"context" => "resource"})
    assert Builder.build(enabled) =~ "context:resource"
    assert Builder.build(enabled) =~ "sort:triggered_at:asc"
    assert source_sql.(Builder.build(enabled)) =~ ~r/order by[^)]*triggered_at"? asc/i

    assert {:ok, resolved} = Builder.parse("in:alerts context:resource sort:resolved_at:desc limit:5")
    assert source_sql.(Builder.build(resolved)) =~ ~r/order by[^)]*resolved_at"? desc/i

    assert {:ok, unsorted} = Builder.parse("in:logs sort:observed_timestamp:asc limit:5")
    refute Map.has_key?(Builder.update(unsorted, %{"context" => "resource"}), "context")

    assert {:ok, events} = Builder.parse("in:events context:resource sort:time:asc limit:5")
    logs = Builder.update(events, %{"entity" => "logs"})
    assert logs["sort_field"] == "timestamp"
    assert source_sql.(Builder.build(logs)) =~ ~r/order by[^)]*timestamp/i
    assert {:ok, alerts} = Builder.parse("in:alerts context:resource sort:title:asc limit:5")
    assert %{"context" => "resource", "sort_field" => "time"} = Builder.update(alerts, %{"entity" => "events"})
    refute Builder.build(Builder.update(alerts, %{"entity" => "devices"})) =~ "context:"

    html = render_component(&SRQLComponents.srql_query_builder/1, builder: state, current_scope: nil)
    assert html =~ ~s(value="service_name")
    refute html =~ ~s(value="body")

    assert {:ok, plain} = Builder.parse("in:logs severity_number:4 sort:timestamp:desc limit:5")
    html = render_component(&SRQLComponents.srql_query_builder/1, builder: plain, current_scope: logs_scope)
    assert html =~ "need the query editor for context:resource"
    requested = Builder.update(plain, %{"context" => "resource"})
    assert requested["filters"] == plain["filters"]
    refute Map.has_key?(requested, "context")
  end

  test "builder edits that resource context cannot represent leave the projected draft intact" do
    change = fn socket, filters, context ->
      Page.handle_event(socket, "srql_builder_change", %{"builder" => %{"context" => context, "filters" => filters}}, [])
    end

    socket =
      %Socket{}
      |> Page.init("logs", default_limit: 20)
      |> change.(%{"0" => %{"field" => "message", "op" => "contains", "value" => "disk"}}, "resource")

    projected = socket.assigns.srql
    assert projected.draft =~ "context:resource"
    assert projected.draft =~ "message:%disk%"
    assert projected.builder_mode_notice == nil

    for filters <- [
          %{"0" => %{"field" => "message", "op" => "equals", "value" => "100%"}},
          %{"0" => %{"field" => "message", "op" => "equals", "value" => "can't"}},
          %{"0" => %{"field" => "message", "op" => "equals", "value" => "disk,full"}},
          %{"0" => %{"field" => "message", "op" => "equals", "value" => ">4"}},
          %{
            "0" => %{"field" => "message", "op" => "equals", "value" => "disk"},
            "1" => %{"field" => "message", "op" => "equals", "value" => "full"}
          },
          %{"0" => %{"field" => "message", "op" => "contains", "value" => "api_gateway"}},
          %{"0" => %{"field" => "message", "op" => "not_contains", "value" => "api_gateway"}},
          %{"0" => %{"field" => "message", "op" => "contains", "value" => " err "}},
          %{"0" => %{"field" => "message", "op" => "equals", "value" => "   "}}
        ] do
      rejected = change.(socket, filters, "resource").assigns.srql
      assert rejected.draft == projected.draft
      assert rejected.builder == projected.builder
      assert rejected.builder_mode_notice =~ "Edit this query in the text editor"
    end

    assert {:ok, json} =
             Native.translate(
               "in:logs context:resource message:%api_gateway% sort:timestamp:desc limit:5",
               nil,
               nil,
               nil,
               "legacy"
             )

    pattern = Jason.decode!(json)["read_model"]["source"]
    assert pattern["sql"] =~ ~r/ilike/i
    assert Jason.encode!(pattern["params"]) =~ "%api_gateway%"

    spaced = change.(socket, %{"0" => %{"field" => "message", "op" => "contains", "value" => "disk full"}}, "resource")
    assert {:ok, spaced_json} = Native.translate(spaced.assigns.srql.draft, nil, nil, nil, "legacy")
    assert Jason.encode!(Jason.decode!(spaced_json)["read_model"]["source"]["params"]) =~ "%disk full%"

    literal = change.(socket, %{"0" => %{"field" => "message", "op" => "equals", "value" => "api_gateway"}}, "resource")
    assert literal.assigns.srql.draft =~ "context:resource"
    assert literal.assigns.srql.draft =~ "message:api_gateway"

    unrepresentable = %{
      "context" => "resource",
      "filters" => [%{"field" => "message", "op" => "equals", "value" => "can't"}]
    }

    assert Builder.update(projected.builder, unrepresentable) == projected.builder
    refute Map.has_key?(Builder.update(projected.builder, %{unrepresentable | "context" => ""}), "context")

    source_only = change.(socket, %{"0" => %{"field" => "message", "op" => "equals", "value" => "100%"}}, "").assigns.srql
    refute source_only.draft =~ "context:"
    assert source_only.draft =~ "message:100%"
  end

  test "resource context is not offered for a plain draft the builder would rewrite" do
    scope = %{permissions: MapSet.new(~w(devices.view observability.logs.view))}

    open = fn draft ->
      socket = Page.init(%Socket{}, "logs", default_limit: 20)

      socket
      |> Phoenix.Component.assign(:srql, %{socket.assigns.srql | draft: draft})
      |> Page.handle_event("srql_builder_toggle", %{}, [])
    end

    selector_disabled = fn srql ->
      (&SRQLComponents.srql_query_builder/1)
      |> render_component(builder: srql.builder, draft: srql.draft, current_scope: scope)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(select[name="builder[context]"][disabled]))
      |> Enum.count()
    end

    enable = &Page.handle_event(&1, "srql_builder_change", %{"builder" => %{"context" => "resource"}}, [])

    windowed = "in:logs time:last_15m sort:timestamp:desc limit:5"
    lossy = open.(windowed)
    assert lossy.assigns.srql.builder_supported
    assert selector_disabled.(lossy.assigns.srql) == 1
    rejected = enable.(lossy).assigns.srql
    assert rejected.draft == windowed
    refute Map.has_key?(rejected.builder, "context")
    assert rejected.builder_mode_notice =~ "Edit this query in the text editor"

    typed =
      "in:logs sort:timestamp:desc limit:5"
      |> open.()
      |> Page.handle_event("srql_change", %{"q" => windowed}, [])
      |> enable.()

    assert typed.assigns.srql.draft == windowed

    lossless = open.("in:logs time:last_1h sort:timestamp:desc limit:5")
    assert selector_disabled.(lossless.assigns.srql) == 0
    assert enable.(lossless).assigns.srql.draft == "in:logs context:resource time:last_1h sort:timestamp:desc limit:5"
  end

  test "dashboard searches cannot opt in by switching the builder to alerts" do
    scope = %{permissions: MapSet.new(~w(devices.view observability.alerts.view))}
    assert {:ok, builder} = Builder.parse("in:alerts sort:title:asc limit:5")

    for shell <- [:standard, :operations] do
      render = fn entity ->
        render_component(&Layouts.app/1,
          flash: %{},
          current_scope: scope,
          shell: shell,
          srql: %{enabled: true, entity: entity, builder_open: true, builder_available: true, builder: builder},
          inner_block: [%{__slot__: :inner_block, inner_block: fn _, _ -> "body" end}]
        )
      end

      assert render.("alerts") =~ "Resource context"
      refute render.("dashboards") =~ "Resource context"
    end
  end

  test "an open builder cannot overwrite or run past an unsupported text edit" do
    draft = "in:logs context:resource message:%disk% limit:5"

    socket =
      %Socket{}
      |> Page.init("logs", default_limit: 20)
      |> Page.handle_event("srql_builder_toggle", %{}, [])
      |> Page.handle_event("srql_change", %{"q" => draft}, [])
      |> Page.handle_event("srql_builder_change", %{"builder" => %{"limit" => "8"}}, [])

    refute socket.assigns.srql.builder_sync
    assert socket.assigns.srql.draft == draft
    assert Page.handle_event(socket, "srql_builder_run", %{}, fallback_path: "/observability").redirected == nil

    query = "in:logs context:resource sort:timestamp:desc limit:7"
    restored = Page.handle_event(socket, "srql_change", %{"q" => query}, [])
    assert restored.assigns.srql.builder_sync
    assert Builder.build(restored.assigns.srql.builder) == query
  end

  test "an unsupported builder cannot run a replacement query" do
    socket = Page.init(%Socket{}, "logs", default_limit: 20)

    text_mode =
      socket
      |> Phoenix.Component.assign(:srql, %{socket.assigns.srql | draft: "in:logs context:resource message:%disk% limit:5"})
      |> Page.handle_event("srql_builder_toggle", %{}, [])

    refute text_mode.assigns.srql.builder_supported
    assert Page.handle_event(text_mode, "srql_builder_run", %{}, fallback_path: "/observability").redirected == nil

    applied = Page.handle_event(text_mode, "srql_builder_apply", %{}, [])
    assert Page.handle_event(applied, "srql_builder_run", %{}, fallback_path: "/observability").redirected

    run_disabled = fn supported ->
      (&SRQLComponents.srql_query_builder/1)
      |> render_component(builder: Builder.default_state("logs", 20), supported: supported)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(button[phx-click="srql_builder_run"][disabled]))
      |> Enum.count()
    end

    assert run_disabled.(false) == 1
    assert run_disabled.(true) == 0
  end

  test "literal audit search offers only the operators it can emit" do
    builder =
      "security_events"
      |> Builder.default_state(25)
      |> Map.put("filters", [%{"field" => "search", "op" => "equals", "value" => "%literal"}])

    options =
      (&SRQLComponents.srql_query_builder/1)
      |> render_component(builder: builder)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("select[name='builder[filters][0][op]'] option")
      |> LazyHTML.attribute("value")

    assert options == ["equals", "not_equals"]
  end

  test "anomaly and alert trigger lookup fields render in the visual builder with exact-only operators" do
    for {entity, field} <- [
          {"events", "episode_uid"},
          {"events", "source_event_id"},
          {"alerts", "event_id"}
        ] do
      builder =
        entity
        |> Builder.default_state(25)
        |> Map.put("filters", [%{"field" => field, "op" => "equals", "value" => "00000000-0000-4000-8000-000000000001"}])

      fragment =
        (&SRQLComponents.srql_query_builder/1)
        |> render_component(builder: builder)
        |> LazyHTML.from_fragment()

      field_options =
        fragment
        |> LazyHTML.query("select[name='builder[filters][0][field]'] option")
        |> LazyHTML.attribute("value")

      op_options =
        fragment
        |> LazyHTML.query("select[name='builder[filters][0][op]'] option")
        |> LazyHTML.attribute("value")

      assert field in field_options, "#{entity} builder missing #{field} field option"
      assert op_options == ["equals", "not_equals"], "#{entity}.#{field} offered #{inspect(op_options)}"
    end
  end

  test "compact editor keeps the SRQLInput hook and its own dropdown" do
    html =
      render_component(&SRQLComponents.srql_editor/1,
        id: "query",
        name: "q",
        value: "in:devices",
        compact: true
      )

    assert html =~ ~s(phx-hook="SRQLInput")
    assert html =~ ~s(class="relative srql-input-frame")
    # The compact frame drives its own type scale through custom properties, which is what
    # the overlay and the input have to agree on. The exact value is a design decision that
    # has already moved once (0.75rem -> 0.875rem); pinning it made this test fail on a
    # restyle while saying nothing about the hook it is named for.
    assert html =~ "--srql-font-size:"
    assert html =~ ~s(data-srql-input-overlay)
    # Completions render into the component's own dropdown, which the SRQLInput hook owns.
    assert html =~ ~s(data-srql-input-dropdown)
    # And explicitly NOT into a native <datalist>. The browser renders a datalist popup
    # above everything the page draws, so it covered the Recent-history list on an empty
    # focus; it was removed for that reason. Asserting its absence keeps it from coming
    # back as an innocent-looking "fallback".
    refute html =~ ~s(<datalist)
    refute html =~ ~s(phx-hook="SRQLEditor")
  end

  test "rich editor still renders the Monaco-backed SRQLEditor hook" do
    html =
      render_component(&SRQLComponents.srql_editor/1,
        id: "rich-query",
        name: "q",
        value: "in:devices",
        rich: true
      )

    assert html =~ ~s(id="rich-query-input")
    assert html =~ ~s(id="rich-query")
    assert html =~ ~s(phx-hook="SRQLEditor")
    assert html =~ ~s(data-input-id="rich-query-input")
    assert html =~ ~s(data-completions=)
    refute html =~ ~s(phx-hook="SRQLInput")
  end

  test "query builder renders row-only flow fields only when the bucket is cleared" do
    row_builder =
      "flows"
      |> Builder.default_state(100)
      |> Map.put("bucket", "")

    row_html =
      render_component(&SRQLComponents.srql_query_builder/1,
        builder: row_builder,
        supported: true,
        sync: true
      )

    chart_html =
      render_component(&SRQLComponents.srql_query_builder/1,
        builder: Map.put(row_builder, "bucket", "5m"),
        supported: true,
        sync: true
      )

    assert row_html =~ ~s(<option value="tag")
    assert row_html =~ ~s(<option value="cidr")
    refute chart_html =~ ~s(<option value="tag")
    assert chart_html =~ ~s(<option value="cidr")
  end

  test "results table preserves explicit column order and formats numeric cells" do
    html =
      render_component(&SRQLComponents.srql_results_table/1,
        id: "results",
        timezone: "Etc/UTC",
        rows: [
          %{
            "alpha" => "first",
            "beta" => 1234,
            "bytes_total" => 1_234_567.5,
            "gamma" => 1_234_567.5
          }
        ],
        columns: ["alpha", "beta", "bytes_total", "gamma"]
      )

    assert html =~ "first"
    assert html =~ "1,234"
    assert html =~ "1.18 MiB"
    assert html =~ "1,234,567.5"
    assert :binary.match(html, "alpha") < :binary.match(html, "beta")
    assert :binary.match(html, "beta") < :binary.match(html, "bytes_total")
    assert :binary.match(html, "bytes_total") < :binary.match(html, "gamma")
  end

  test "results table formats integer byte columns with binary units" do
    html =
      render_component(&SRQLComponents.srql_results_table/1,
        id: "results",
        timezone: "Etc/UTC",
        rows: [%{"count" => 1_234_567, "bytes_total" => 2048}],
        columns: ["bytes_total", "count"]
      )

    assert html =~ "2 KiB"
    assert html =~ "1,234,567"
    assert :binary.match(html, "bytes_total") < :binary.match(html, "count")
  end

  test "results table can render sortable headers for dashboard table plugin" do
    html =
      render_component(&SRQLComponents.srql_results_table/1,
        id: "results",
        timezone: "Etc/UTC",
        rows: [%{"count" => 2, "service" => "api"}],
        columns: ["service", "count"],
        sortable: true,
        sort_target: "table-plugin",
        sort_field: "count",
        sort_dir: "desc"
      )

    assert html =~ ~s(phx-click="table_sort")
    assert html =~ ~s(phx-target="table-plugin")
    assert html =~ ~s(phx-value-field="count")
    assert html =~ ~s(aria-sort="descending")
    assert html =~ ~s(hero-chevron-down)
  end

  test "results table infers columns across rows without sorting them alphabetically" do
    html =
      render_component(&SRQLComponents.srql_results_table/1,
        id: "results",
        timezone: "Etc/UTC",
        rows: [%{"zeta" => 1}, %{"alpha" => 2}]
      )

    assert html =~ "zeta"
    assert html =~ "alpha"
    assert :binary.match(html, "zeta") < :binary.match(html, "alpha")
  end

  test "results table renders canonical time cells in the selected timezone with unique ids" do
    html =
      render_component(&SRQLComponents.srql_results_table/1,
        id: "results",
        rows: [
          %{"timestamp" => "2026-08-30T18:00:00Z"},
          %{"timestamp" => "2026-08-30T18:01:00Z"}
        ],
        columns: ["timestamp"],
        timezone: "America/Chicago"
      )

    document = LazyHTML.from_fragment(html)
    times = LazyHTML.query(document, "time")
    ids = LazyHTML.attribute(times, "id")

    assert html =~ ~s(phx-hook="UserTime")
    assert ids == ["results-time-0-0", "results-time-1-0"]
    assert ids == Enum.uniq(ids)
    assert LazyHTML.attribute(times, "data-user-time-zone") == ["America/Chicago", "America/Chicago"]
    assert LazyHTML.attribute(times, "datetime") == ["2026-08-30T18:00:00Z", "2026-08-30T18:01:00Z"]
  end

  test "results table leaves offset-less time strings raw while accepting explicit instants" do
    html =
      render_component(&SRQLComponents.srql_results_table/1,
        id: "timestamp-boundary-results",
        rows: [
          %{"timestamp" => "2026-08-30T12:34:56"},
          %{"timestamp" => "2026-08-30T18:00:00Z"},
          %{"timestamp" => "2026-08-30T13:01:00-05:00"}
        ],
        columns: ["timestamp"],
        timezone: "America/Chicago"
      )

    document = LazyHTML.from_fragment(html)
    times = LazyHTML.query(document, "time")

    assert html =~ "2026-08-30T12:34:56"
    refute html =~ ~s(datetime="2026-08-30T12:34:56Z")

    assert LazyHTML.attribute(times, "id") == [
             "timestamp-boundary-results-time-1-0",
             "timestamp-boundary-results-time-2-0"
           ]

    assert LazyHTML.attribute(times, "datetime") == [
             "2026-08-30T18:00:00Z",
             "2026-08-30T18:01:00Z"
           ]
  end

  test "results table renders a composite timestamp semantically without rewriting its canonical instant" do
    html =
      render_component(&SRQLComponents.srql_results_table/1,
        id: "composite-results",
        rows: [%{"observed_at" => "2026-08-30T18:00:00Z, collector-a"}],
        columns: ["observed_at"],
        timezone: "America/Chicago"
      )

    document = LazyHTML.from_fragment(html)
    times = LazyHTML.query(document, "time")

    assert LazyHTML.attribute(times, "id") == ["composite-results-time-0-0"]
    assert LazyHTML.attribute(times, "datetime") == ["2026-08-30T18:00:00Z"]
    assert LazyHTML.attribute(times, "data-user-time-zone") == ["America/Chicago"]
    assert html =~ "collector-a"
    refute html =~ "2026-08-30 18:00:00 UTC"
  end

  test "category visualization renders ISO keys semantically in the explicit timezone" do
    html =
      render_component(&SRQLComponents.srql_auto_viz/1,
        id: "review-categories",
        timezone: "America/Chicago",
        viz:
          {:categories,
           %{
             label: "bucket",
             value: "count",
             items: [{"2026-08-30T18:00:00Z", 2}, {"ordinary", 1}]
           }}
      )

    document = LazyHTML.from_fragment(html)
    times = LazyHTML.query(document, "time")

    assert LazyHTML.attribute(times, "id") == ["review-categories-time-0"]
    assert LazyHTML.attribute(times, "datetime") == ["2026-08-30T18:00:00Z"]
    assert LazyHTML.attribute(times, "data-user-time-zone") == ["America/Chicago"]
    assert html =~ "ordinary"
    refute html =~ "2026-08-30 18:00:00 UTC"
  end

  test "category visualization leaves offset-less keys raw while accepting explicit instants" do
    html =
      render_component(&SRQLComponents.srql_auto_viz/1,
        id: "category-timestamp-boundary",
        timezone: "America/Chicago",
        viz:
          {:categories,
           %{
             label: "bucket",
             value: "count",
             items: [
               {"2026-08-30T12:34:56", 3},
               {"2026-08-30T18:00:00Z", 2},
               {"2026-08-30T13:01:00-05:00", 1}
             ]
           }}
      )

    document = LazyHTML.from_fragment(html)
    times = LazyHTML.query(document, "time")

    assert html =~ "2026-08-30T12:34:56"
    refute html =~ ~s(datetime="2026-08-30T12:34:56Z")

    assert LazyHTML.attribute(times, "id") == [
             "category-timestamp-boundary-time-1",
             "category-timestamp-boundary-time-2"
           ]

    assert LazyHTML.attribute(times, "datetime") == [
             "2026-08-30T18:00:00Z",
             "2026-08-30T18:01:00Z"
           ]
  end

  test "results table renders pathsense_band badges with semantic variants" do
    html =
      render_component(&SRQLComponents.srql_results_table/1,
        id: "pathsense-bands",
        columns: ["pathsense_band"],
        timezone: "Etc/UTC",
        rows: [
          %{"pathsense_band" => "unusual"},
          %{"pathsense_band" => "typical"},
          %{"pathsense_band" => "reference"},
          %{"pathsense_band" => "uncalibrated"},
          %{"pathsense_band" => "unscored"},
          %{"pathsense_band" => "UNUSUAL"},
          %{"pathsense_band" => "custom"},
          %{"pathsense_band" => nil},
          %{"pathsense_band" => "  "}
        ]
      )

    document = LazyHTML.from_fragment(html)
    badges = LazyHTML.query(document, ".sr-ui-badge")
    classes = LazyHTML.attribute(badges, "class")
    texts = Enum.map(badges, &String.trim(LazyHTML.text(&1)))

    assert texts == ["unusual", "typical", "reference", "uncalibrated", "unscored", "UNUSUAL", "custom"]

    assert Enum.map(classes, &badge_variant_class/1) == [
             "sr-ui-badge-warning",
             "sr-ui-badge-info",
             "sr-ui-badge-success",
             "sr-ui-badge-outline",
             "sr-ui-badge-ghost",
             "sr-ui-badge-warning",
             "sr-ui-badge-ghost"
           ]
  end

  test "results table formats numeric and string pathsense_score values safely" do
    html =
      render_component(&SRQLComponents.srql_results_table/1,
        id: "pathsense-scores",
        columns: ["pathsense_score"],
        timezone: "Etc/UTC",
        rows: [
          %{"pathsense_score" => 0.873412},
          %{"pathsense_score" => "0.4200"},
          %{"pathsense_score" => nil},
          %{"pathsense_score" => "n/a"},
          %{"pathsense_score" => "NaN"},
          %{"pathsense_score" => "Infinity"},
          %{"pathsense_score" => "-Infinity"}
        ]
      )

    document = LazyHTML.from_fragment(html)
    cells = LazyHTML.query(document, "tbody td span")
    texts = Enum.map(cells, &String.trim(LazyHTML.text(&1)))
    titles = LazyHTML.attribute(cells, "title")

    assert texts == ["0.8734", "0.42", "", "n/a", "", "", ""]
    assert Enum.at(titles, 0) == "0.873412"
    refute html =~ "NaN"
    refute html =~ "Infinity"
  end

  test "results table rejects overflowing, partial, non-decimal, and negative pathsense_score strings while preserving n/a and -0.0" do
    html =
      render_component(&SRQLComponents.srql_results_table/1,
        id: "pathsense-score-edge-cases",
        columns: ["pathsense_score"],
        timezone: "Etc/UTC",
        rows: [
          %{"pathsense_score" => "n/a"},
          %{"pathsense_score" => "1.0e309"},
          %{"pathsense_score" => "-1.0e309"},
          %{"pathsense_score" => "0.42abc"},
          %{"pathsense_score" => "0x10"},
          %{"pathsense_score" => "0b10"},
          %{"pathsense_score" => "0o10"},
          %{"pathsense_score" => "-0.5"},
          %{"pathsense_score" => "-1.0e-5"},
          %{"pathsense_score" => "-0.0"},
          %{"pathsense_score" => Integer.pow(10, 309)},
          %{"pathsense_score" => 1.0e300},
          %{"pathsense_score" => "1.0e300"}
        ]
      )

    document = LazyHTML.from_fragment(html)
    cells = LazyHTML.query(document, "tbody td span")
    texts = Enum.map(cells, &String.trim(LazyHTML.text(&1)))

    assert texts == ["n/a", "", "", "", "", "", "", "", "", "0", "", "1.0e300", "1.0e300"]
    refute html =~ "1.0e309"
    refute html =~ "0.42abc"
    refute html =~ "0x10"
    refute html =~ "-0.5"
    refute html =~ "-1.0e-5"
  end

  test "device boolean filters render boolean controls in the query builder and translate through the SRQL NIF" do
    for field <- ~w(is_managed is_compliant is_trusted) do
      # Switching an empty default contains row immediately normalizes op/value and updates the draft.
      switched =
        %Socket{}
        |> Page.init("devices", default_limit: 20)
        |> Page.handle_event("srql_builder_toggle", %{}, [])
        |> Page.handle_event(
          "srql_builder_change",
          %{
            "builder" => %{
              "filters" => %{"0" => %{"field" => field, "op" => "contains", "value" => ""}}
            }
          },
          []
        )

      fragment =
        (&SRQLComponents.srql_query_builder/1)
        |> render_component(builder: switched.assigns.srql.builder, supported: true, sync: true)
        |> LazyHTML.from_fragment()

      op_options =
        fragment
        |> LazyHTML.query("select[name='builder[filters][0][op]'] option")
        |> LazyHTML.attribute("value")

      selected_op =
        fragment
        |> LazyHTML.query("select[name='builder[filters][0][op]'] option[selected]")
        |> LazyHTML.attribute("value")

      value_options =
        fragment
        |> LazyHTML.query("select[name='builder[filters][0][value]'] option")
        |> LazyHTML.attribute("value")

      selected_value =
        fragment
        |> LazyHTML.query("select[name='builder[filters][0][value]'] option[selected]")
        |> LazyHTML.attribute("value")

      assert op_options == ["equals", "not_equals"]
      assert selected_op == ["equals"]
      assert value_options == ["true", "false"]
      assert selected_value == ["true"]
      assert Enum.empty?(LazyHTML.query(fragment, "input[name='builder[filters][0][value]']"))

      ran = Page.handle_event(switched, "srql_builder_run", %{}, fallback_path: "/devices")
      assert {:live, :patch, %{to: to}} = ran.redirected
      query = to |> URI.parse() |> Map.get(:query, "") |> URI.decode_query() |> Map.fetch!("q")
      assert query =~ "#{field}:true"
      assert Page.sanitize_query(query) == query

      assert {:ok, json} = Native.translate(query, nil, nil, nil, "legacy")
      translated = Jason.decode!(json)
      assert String.downcase(translated["sql"]) =~ ~s("ocsf_devices"."#{field}" = $1)
      assert [%{"t" => "bool", "v" => true} | _] = translated["params"]

      # Switching a populated not_contains row replaces the non-boolean text with "true" and emits NULL-safe negation.
      negated =
        %Socket{}
        |> Page.init("devices", default_limit: 20)
        |> Page.handle_event("srql_builder_toggle", %{}, [])
        |> Page.handle_event(
          "srql_builder_change",
          %{
            "builder" => %{
              "filters" => %{"0" => %{"field" => "hostname", "op" => "not_contains", "value" => "edge-01"}}
            }
          },
          []
        )
        |> Page.handle_event(
          "srql_builder_change",
          %{
            "builder" => %{
              "filters" => %{"0" => %{"field" => field, "op" => "not_contains", "value" => "edge-01"}}
            }
          },
          []
        )

      neg_ran = Page.handle_event(negated, "srql_builder_run", %{}, fallback_path: "/devices")
      assert {:live, :patch, %{to: neg_to}} = neg_ran.redirected
      neg_query = neg_to |> URI.parse() |> Map.get(:query, "") |> URI.decode_query() |> Map.fetch!("q")
      assert neg_query =~ "!#{field}:true"

      assert {:ok, neg_json} = Native.translate(neg_query, nil, nil, nil, "legacy")
      neg_translated = Jason.decode!(neg_json)

      assert String.downcase(neg_translated["sql"]) =~
               ~s|("ocsf_devices"."#{field}" is null) or ("ocsf_devices"."#{field}" != $1)|

      assert [%{"t" => "bool", "v" => true} | _] = neg_translated["params"]

      # Switching between two boolean fields preserves an explicit "false" value, and invalid ops normalize.
      toggled_false =
        Page.handle_event(
          switched,
          "srql_builder_change",
          %{
            "builder" => %{
              "filters" => %{"0" => %{"field" => field, "op" => "gt", "value" => "false"}}
            }
          },
          []
        )

      assert [%{"field" => ^field, "op" => "equals", "value" => "false"}] =
               toggled_false.assigns.srql.builder["filters"]

      other_bool = if field == "is_trusted", do: "is_managed", else: "is_trusted"

      switched_bool =
        Page.handle_event(
          toggled_false,
          "srql_builder_change",
          %{
            "builder" => %{
              "filters" => %{"0" => %{"field" => other_bool, "op" => "equals", "value" => "false"}}
            }
          },
          []
        )

      assert [%{"field" => ^other_bool, "op" => "equals", "value" => "false"}] =
               switched_bool.assigns.srql.builder["filters"]

      assert {:ok, false_json} = Native.translate(switched_bool.assigns.srql.draft, nil, nil, nil, "legacy")
      false_translated = Jason.decode!(false_json)
      assert String.downcase(false_translated["sql"]) =~ ~s("ocsf_devices"."#{other_bool}" = $1)
      assert [%{"t" => "bool", "v" => false} | _] = false_translated["params"]

      # Adversarial: malformed operators/values (including the pre-fix `%true%` LIKE form) are rejected by the NIF.
      for bad_query <- [
            "in:devices #{field}:%true% limit:20",
            "in:devices !#{field}:%true% limit:20",
            "in:devices #{field}:>true limit:20",
            "in:devices #{field}:maybe limit:20"
          ] do
        assert {:error, _} = Native.translate(bad_query, nil, nil, nil, "legacy")
      end
    end
  end

  defp badge_variant_class(class_attr) do
    variants = ~w(
      sr-ui-badge-warning
      sr-ui-badge-info
      sr-ui-badge-success
      sr-ui-badge-outline
      sr-ui-badge-ghost
    )

    class_attr
    |> String.split()
    |> Enum.find(&(&1 in variants))
  end
end

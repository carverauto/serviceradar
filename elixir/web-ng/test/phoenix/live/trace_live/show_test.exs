defmodule ServiceRadarWebNGWeb.TraceLive.ShowTest do
  @moduledoc """
  Tests for the trace detail view (TraceLive.Show): span waterfall ordering,
  error styling, retention/not-found states, trace id validation, and the
  correlated logs panel.
  """

  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.TraceLayout
  alias ServiceRadarWebNG.AccountsFixtures
  alias ServiceRadarWebNGWeb.TraceLive.ShowTest

  @trace_id "abcdefabcdefabcdefabcdefabcdef12"

  setup %{conn: conn} do
    user =
      %{role: :operator}
      |> AccountsFixtures.user_fixture()
      |> then(fn user ->
        Ash.update!(user, %{timezone: "America/Chicago"},
          action: :update_timezone_preference,
          actor: user
        )
      end)

    conn = log_in_user(conn, user)

    old = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__.RecordingSRQLStub)

    :persistent_term.put({__MODULE__, :test_pid}, self())
    :persistent_term.put({__MODULE__, :scenario}, :full)

    on_exit(fn ->
      :persistent_term.erase({__MODULE__, :test_pid})
      :persistent_term.erase({__MODULE__, :scenario})

      if is_nil(old) do
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      else
        Application.put_env(:serviceradar_web_ng, :srql_module, old)
      end
    end)

    %{conn: conn}
  end

  @tag :web_ng_shared_fixture_db
  test "renders the span waterfall in parent/child order", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}")

    # Stub returns spans out of order (child2, child1, root); the waterfall
    # must place the root first and order children by start time.
    assert has_element?(lv, "#trace-spans-row-0", "GET /api/devices")
    assert has_element?(lv, "#trace-spans-row-1", "core.query")
    assert has_element?(lv, "#trace-spans-row-2", "render.json")

    html = render(lv)

    # Children are depth-indented under the root.
    assert html =~ "padding-left: 16px"

    # Header summary values come from the trace summary row.
    assert html =~ "3 spans"
    assert has_element?(lv, "#trace-error-badge", "1 error")

    queries = drain_srql_queries()

    assert length(queries) == 3

    assert ~s(in:otel_trace_summaries trace_id:"#{@trace_id}" limit:1) in queries

    assert ~s(in:traces trace_id:"#{@trace_id}" time:[2026-06-10T00:00:00Z,2026-06-11T00:00:00Z] sort:start_time_unix_nano:asc limit:1000) in queries

    # Correlated logs window derives from the trace's own span times ±5m.
    assert ~s(in:logs trace_id:"#{@trace_id}" time:[2023-11-14T22:08:20Z,2023-11-14T22:18:20Z] sort:timestamp:asc limit:50) in queries
  end

  @tag :web_ng_shared_fixture_db
  test "disconnected mount does not execute SRQL queries and renders loading state", %{conn: conn} do
    conn = get(conn, ~p"/observability/traces/#{@trace_id}")
    html = html_response(conn, 200)

    assert html =~ ~s(id="trace-loading")
    assert html =~ "Loading trace"
    refute html =~ "Trace not found or expired."
    refute html =~ ~s(id="trace-summary-bar")
    refute html =~ ~s(id="trace-spans")
    assert drain_srql_queries() == []
  end

  @tag :web_ng_shared_fixture_db
  test "falls back to unbounded in:traces query when summary is absent", %{conn: conn} do
    :persistent_term.put({__MODULE__, :scenario}, :spans_without_summary)

    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}")

    assert has_element?(lv, "#trace-spans-row-0", "GET /api/devices")

    queries = drain_srql_queries()

    assert ~s(in:otel_trace_summaries trace_id:"#{@trace_id}" limit:1) in queries
    assert ~s(in:traces trace_id:"#{@trace_id}" sort:start_time_unix_nano:asc limit:1000) in queries
  end

  @tag :web_ng_shared_fixture_db
  test "derives bounded in:traces window from summary nanosecond bounds when present", %{conn: conn} do
    :persistent_term.put({__MODULE__, :scenario}, :nano_summary)

    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}")

    assert has_element?(lv, "#trace-spans-row-0", "GET /api/devices")

    queries = drain_srql_queries()

    assert ~s(in:traces trace_id:"#{@trace_id}" time:[2023-11-14T10:13:20Z,2023-11-15T10:13:20Z] sort:start_time_unix_nano:asc limit:1000) in queries
  end

  @tag :web_ng_shared_fixture_db
  test "renders correlated logs with a logs-tab pivot", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}")

    assert has_element?(lv, "#trace-logs-row-0", "query exploded")
    assert has_element?(lv, "#trace-logs-tab-link", "View in logs tab")

    html = render(lv)
    # Log rows navigate to the log detail route.
    assert html =~ "/logs/11111111-2222-3333-4444-555555555555"
  end

  @tag :web_ng_shared_fixture_db
  test "uses the canonical observed instant for correlated logs with unzoned source timestamps", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}")

    lv
    |> element("#trace-spans-row-0")
    |> render_click()

    assert has_element?(
             lv,
             ~s(time#trace-span-aaaaaaaaaaaaaaaa-start-time[datetime="2023-11-14T22:13:20.000000Z"][data-user-time-zone="America/Chicago"])
           )

    assert has_element?(
             lv,
             ~s(time#trace-span-aaaaaaaaaaaaaaaa-end-time[datetime="2023-11-14T22:13:20.050000Z"][data-user-time-zone="America/Chicago"])
           )

    assert has_element?(
             lv,
             ~s(time#trace-log-11111111-2222-3333-4444-555555555555-time[datetime="2023-11-14T22:13:20Z"][data-user-time-zone="America/Chicago"])
           )

    refute has_element?(
             lv,
             ~s(time#trace-log-11111111-2222-3333-4444-555555555555-time[datetime="2023-11-14T16:13:20Z"])
           )

    refute render(lv) =~ "2023-11-14T16:13:20Z"
  end

  @tag :web_ng_shared_fixture_db
  test "error span gets error styling and expands details", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}")

    assert has_element?(lv, "#trace-spans-row-1 .sr-ui-badge-error", "error")
    refute has_element?(lv, "#trace-spans-row-2 .sr-ui-badge-error")

    lv
    |> element("#trace-spans-row-1")
    |> render_click()

    assert has_element?(lv, "#trace-spans-detail-1")

    html = render(lv)
    assert html =~ "bbbbbbbbbbbbbbbb"
    assert html =~ "boom"
    assert html =~ "db.statement"
  end

  @tag :web_ng_shared_fixture_db
  test "?span= auto-expands and highlights the matching span", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}?span=bbbbbbbbbbbbbbbb")

    # The core.query span (waterfall row 1) is expanded without any click.
    assert has_element?(lv, "#trace-spans-detail-1")

    html = render(lv)
    assert html =~ "boom"
    assert html =~ "db.statement"

    # The matching row carries the highlight ring.
    assert has_element?(lv, "#trace-spans-row-1.ring-2")
    refute has_element?(lv, "#trace-spans-row-0.ring-2")
  end

  @tag :web_ng_shared_fixture_db
  test "?span= is normalized before matching", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}?span=BBBBBBBBBBBBBBBB")

    assert has_element?(lv, "#trace-spans-detail-1")
    assert has_element?(lv, "#trace-spans-row-1.ring-2")
  end

  @tag :web_ng_shared_fixture_db
  test "bogus or unknown ?span= params are ignored", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}?span=not-a-span-id")

    assert has_element?(lv, "#trace-spans-row-0", "GET /api/devices")
    refute has_element?(lv, "[id^='trace-spans-detail-']")

    # A well-formed span id that is not part of this trace is also ignored.
    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}?span=dddddddddddddddd")

    assert has_element?(lv, "#trace-spans-row-0", "GET /api/devices")
    refute has_element?(lv, "[id^='trace-spans-detail-']")
  end

  @tag :web_ng_shared_fixture_db
  test "span inspector shows ingest identity chips only when present", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}")

    # core.query carries ingest attribution from srql.
    lv
    |> element("#trace-spans-row-1")
    |> render_click()

    html = render(lv)
    assert html =~ "Ingest Identity"
    assert html =~ "spiffe://sr/agent/edge-1"
    assert html =~ "Ingest Agent"
    assert html =~ "agent-edge-1"
    assert html =~ "Ingest Partition"
    assert html =~ "tenant-a"

    # render.json carries the blank defaults — no chips.
    lv
    |> element("#trace-spans-row-2")
    |> render_click()

    html = render(lv)
    refute html =~ "Ingest Identity"
    refute html =~ "Ingest Partition"

    # The root span omits the fields entirely — no chips either.
    lv
    |> element("#trace-spans-row-0")
    |> render_click()

    html = render(lv)
    refute html =~ "Ingest Identity"
  end

  @tag :web_ng_shared_fixture_db
  test "shows retention notice when summary exists but spans expired", %{conn: conn} do
    :persistent_term.put({__MODULE__, :scenario}, :expired)

    {:ok, lv, html} = live(conn, ~p"/observability/traces/#{@trace_id}")

    assert html =~ "Span data for this trace is no longer retained."
    assert html =~ "3 spans"
    refute has_element?(lv, "#trace-spans")
    refute has_element?(lv, "#trace-not-found")
  end

  @tag :web_ng_shared_fixture_db
  test "does not derive correlated-log bounds from an offset-less summary string", %{conn: conn} do
    :persistent_term.put({__MODULE__, :scenario}, :unzoned_summary)

    {:ok, _lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}")

    queries = drain_srql_queries()

    assert ~s(in:traces trace_id:"#{@trace_id}" sort:start_time_unix_nano:asc limit:1000) in queries
    refute Enum.any?(queries, &String.starts_with?(&1, "in:logs "))
    refute Enum.any?(queries, &String.contains?(&1, "2026-06-10T11:55:00Z"))
  end

  @tag :web_ng_shared_fixture_db
  test "orphan trace header falls back to service_set when root service is unknown", %{conn: conn} do
    :persistent_term.put({__MODULE__, :scenario}, :orphan)

    {:ok, _lv, html} = live(conn, ~p"/observability/traces/#{@trace_id}")

    # Header renders the service from service_set rather than a blank "—".
    assert html =~ "core-elx"
    refute html =~ "Trace not found or expired."
  end

  @tag :web_ng_shared_fixture_db
  test "shows not-found state when neither summary nor spans exist", %{conn: conn} do
    :persistent_term.put({__MODULE__, :scenario}, :missing)

    {:ok, lv, html} = live(conn, ~p"/observability/traces/#{@trace_id}")

    assert html =~ "Trace not found or expired."
    refute has_element?(lv, "#trace-spans")
    refute has_element?(lv, "#trace-summary-bar")
  end

  @tag :web_ng_shared_fixture_db
  test "invalid trace id redirects back to the traces pane", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/observability/traces"}}} =
             live(conn, ~p"/observability/traces/not-a-trace-id")
  end

  @tag :web_ng_shared_fixture_db
  test "uppercase trace ids are canonicalized before querying", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{String.upcase(@trace_id)}")

    assert has_element?(lv, "#trace-spans-row-0", "GET /api/devices")

    queries = drain_srql_queries()
    assert Enum.any?(queries, &(&1 =~ ~s(trace_id:"#{@trace_id}")))
    refute Enum.any?(queries, &(&1 =~ String.upcase(@trace_id)))
  end

  # StarRocks enabled, with the warehouse answering the trace layout read
  # (`TraceLayout`, from the tables' keys) for `layout`. SRQL is stubbed as in
  # every other test here.
  defp starrocks_layout(layout) do
    prev = Application.get_env(:serviceradar_core, StarRocks, [])
    keys = layout_keys(layout)

    mysql = fn sql ->
      if sql =~ "information_schema.tables_config",
        do: {:ok, %{rows: keys}},
        else: {:error, :unexpected_sql}
    end

    Application.put_env(:serviceradar_core, StarRocks, prev |> Keyword.put(:enabled, true) |> Keyword.put(:mysql, mysql))
    TraceLayout.forget()

    on_exit(fn ->
      Application.put_env(:serviceradar_core, StarRocks, prev)
      TraceLayout.forget()
    end)
  end

  defp layout_keys(:legacy),
    do: [["otel_traces", "trace_id, timestamp", ""], ["otel_trace_summaries", "trace_id", "trace_id"]]

  defp layout_keys(:partitioned),
    do: [["otel_traces", "timestamp, trace_id", ""], ["otel_trace_summaries", "timestamp", "trace_id, day"]]

  describe "with StarRocks on the legacy trace layout" do
    setup do
      starrocks_layout(:legacy)
      :persistent_term.put({__MODULE__, :scenario}, :spans_without_summary)
      :ok
    end

    @tag :web_ng_shared_fixture_db
    test "spans without a summary are read with no time clause, as before", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}")

      assert has_element?(lv, "#trace-spans-row-0", "GET /api/devices")

      queries = drain_srql_queries()
      assert ~s(in:otel_trace_summaries trace_id:"#{@trace_id}" limit:1) in queries
      assert [span_query] = Enum.filter(queries, &String.starts_with?(&1, "in:traces"))
      refute span_query =~ "time:["
    end
  end

  describe "with StarRocks trace summaries partitioned on a fixed day" do
    setup do
      starrocks_layout(:partitioned)
      :persistent_term.put({__MODULE__, :scenario}, :split)
      :ok
    end

    @tag :web_ng_shared_fixture_db
    test "a link with day opens that exact row of a split trace and the whole trace's spans", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}?day=2026-06-10")

      # The day-bounded lookup returns both rows, the newer Tuesday row (no
      # errors) first, which a limit-one lookup would have opened; the header
      # shows the requested Monday row's error count. The span window is the
      # Monday row's span range padded by 12 hours, so the waterfall also shows
      # the Tuesday row's span at 04:00, past the Monday row's last span: all 3
      # of the trace's spans.
      assert has_element?(lv, "#trace-error-badge", "1 error")
      assert has_element?(lv, "#trace-spans-row-2")

      queries = drain_srql_queries()
      window_end = horizon_day_end(~D[2026-06-10])

      assert ~s(in:otel_trace_summaries trace_id:"#{@trace_id}" time:[2026-06-10T00:00:00Z,#{window_end}] limit:3) in queries

      refute Enum.any?(queries, &(&1 =~ "sort:timestamp:desc limit:1"))
    end

    @tag :web_ng_shared_fixture_db
    test "a link without day opens the newest row by trace id", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}")

      # The newest (Tuesday) row has no errors, and its root operation is the
      # one span it holds, not the waterfall's root span.
      refute has_element?(lv, "#trace-error-badge")
      assert has_element?(lv, "#trace-summary-bar", "web-ng · render.json")

      assert ~s(in:otel_trace_summaries trace_id:"#{@trace_id}" sort:timestamp:desc limit:1) in drain_srql_queries()
    end

    @tag :web_ng_shared_fixture_db
    test "a link whose day matches no row falls back to the newest row", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}?day=2026-06-08")

      refute has_element?(lv, "#trace-error-badge")
      assert has_element?(lv, "#trace-summary-bar", "web-ng · render.json")

      queries = drain_srql_queries()
      assert Enum.any?(queries, &(&1 =~ ~s(time:[2026-06-08T00:00:00Z,)))
      assert ~s(in:otel_trace_summaries trace_id:"#{@trace_id}" sort:timestamp:desc limit:1) in queries
    end

    @tag :web_ng_shared_fixture_db
    test "spans without a summary are read within the link day's window", %{conn: conn} do
      :persistent_term.put({__MODULE__, :scenario}, :dated_spans_without_summary)

      {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}?day=2026-06-10")

      # The day's spans run from 23:30 to 04:00 the next day, inside
      # `[day, day + 1 day + H]` padded by 12 hours on each side.
      assert has_element?(lv, "#trace-spans-row-0", "GET /api/devices")
      assert has_element?(lv, "#trace-spans-row-2")

      # The day's summary window padded by 12 hours on each side.
      window_end = ~D[2026-06-10] |> horizon_day_end() |> DateTime.from_iso8601() |> elem(1) |> DateTime.shift(hour: 12)

      assert ~s(in:traces trace_id:"#{@trace_id}" time:[2026-06-09T12:00:00Z,#{DateTime.to_iso8601(window_end)}] sort:start_time_unix_nano:asc limit:1000) in drain_srql_queries()
    end

    @tag :web_ng_shared_fixture_db
    test "spans without a summary or a day are read within the last day", %{conn: conn} do
      :persistent_term.put({__MODULE__, :scenario}, :dated_spans_without_summary)
      opened_at = DateTime.utc_now()

      {:ok, lv, _html} = live(conn, ~p"/observability/traces/#{@trace_id}")

      # The trace's spans are from June 2026, outside the last day.
      refute has_element?(lv, "#trace-spans-row-0")

      span_queries = Enum.filter(drain_srql_queries(), &String.starts_with?(&1, "in:traces"))
      assert [span_query] = span_queries
      [_, from, to] = Regex.run(~r/time:\[([^,\]]+),([^\]]+)\]/, span_query)
      {:ok, from_dt, 0} = DateTime.from_iso8601(from)
      {:ok, to_dt, 0} = DateTime.from_iso8601(to)
      assert DateTime.diff(to_dt, from_dt, :microsecond) == 86_400_000_000
      # The window ends no earlier than the page was opened, so a span started
      # a fraction of a second before then is inside it.
      assert DateTime.compare(to_dt, opened_at) != :lt
      assert DateTime.diff(DateTime.utc_now(), to_dt) < 60
    end

    # `[day, day + 1 day + H]` ends at this instant, H being the summary
    # writer's horizon (an input here, not the logic under test).
    defp horizon_day_end(day) do
      day
      |> DateTime.new!(~T[00:00:00], "Etc/UTC")
      |> DateTime.shift(second: 86_400 + ServiceRadar.Analytics.StarRocks.TraceSummaries.horizon_seconds())
      |> DateTime.to_iso8601()
    end
  end

  defp drain_srql_queries(acc \\ []) do
    receive do
      {:srql_query, query} ->
        drain_srql_queries([query | acc])
    after
      100 ->
        Enum.reverse(acc)
    end
  end

  defmodule RecordingSRQLStub do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @trace_id "abcdefabcdefabcdefabcdefabcdef12"
    @base_ns 1_700_000_000_000_000_000
    @ms 1_000_000

    def query(query) when is_binary(query), do: query(query, %{})

    @impl true
    def query(query, _opts) when is_binary(query) do
      case :persistent_term.get({ShowTest, :test_pid}, nil) do
        pid when is_pid(pid) -> send(pid, {:srql_query, query})
        _ -> :ok
      end

      scenario = :persistent_term.get({ShowTest, :scenario}, :full)

      {:ok, %{"results" => results(query, scenario), "pagination" => %{}, "error" => nil}}
    end

    # The warehouse applies a query's `time:[from,to]` to the rows' `timestamp`,
    # both ends inclusive.
    defp within_time_window(rows, query) do
      case Regex.run(~r/time:\[([^,\]]+),([^\]]+)\]/, query) do
        [_, from, to] ->
          {:ok, from_dt, _} = DateTime.from_iso8601(from)
          {:ok, to_dt, _} = DateTime.from_iso8601(to)

          Enum.filter(rows, fn row ->
            {:ok, at, _} = DateTime.from_iso8601(row["timestamp"])
            DateTime.compare(at, from_dt) != :lt and DateTime.compare(at, to_dt) != :gt
          end)

        nil ->
          rows
      end
    end

    defp query_limit(query) do
      [_, limit] = Regex.run(~r/limit:(\d+)/, query)
      String.to_integer(limit)
    end

    defp ns(iso) do
      {:ok, at, 0} = DateTime.from_iso8601(iso)
      DateTime.to_unix(at, :nanosecond)
    end

    @impl true
    def query_request(%{"query" => query}) when is_binary(query), do: query(query, %{})
    def query_request(_payload), do: {:error, :invalid_request}

    defp results("in:otel_trace_summaries" <> _rest, scenario) when scenario in [:full, :expired, :unzoned_summary] do
      [
        %{
          "trace_id" => @trace_id,
          "timestamp" =>
            if(scenario == :unzoned_summary,
              do: "2026-06-10T12:00:00",
              else: "2026-06-10T12:00:00Z"
            ),
          "root_span_name" => "GET /api/devices",
          "root_service_name" => "web-ng",
          "duration_ms" => 50.0,
          "span_count" => 3,
          "error_count" => 1,
          "status_code" => 2,
          "service_set" => ["web-ng", "core-elx"]
        }
      ]
    end

    # Orphan trace: the summary has no root span name/service (the true root was
    # never exported) but service_set still records the services seen. Spans are
    # expired, so the header must fall back to service_set for the service name.
    defp results("in:otel_trace_summaries" <> _rest, :orphan) do
      [
        %{
          "trace_id" => @trace_id,
          "timestamp" => "2026-06-10T12:00:00Z",
          "root_span_name" => nil,
          "root_service_name" => nil,
          "duration_ms" => 50.0,
          "span_count" => 3,
          "error_count" => 0,
          "status_code" => nil,
          "service_set" => ["core-elx"]
        }
      ]
    end

    defp results("in:otel_trace_summaries" <> _rest, :nano_summary) do
      [
        %{
          "trace_id" => @trace_id,
          "timestamp" => "2023-11-14T22:13:20Z",
          "start_time_unix_nano" => @base_ns,
          "end_time_unix_nano" => @base_ns + 50 * @ms,
          "root_span_name" => "GET /api/devices",
          "root_service_name" => "web-ng",
          "duration_ms" => 50.0,
          "span_count" => 3,
          "error_count" => 1,
          "status_code" => 2,
          "service_set" => ["web-ng", "core-elx"]
        }
      ]
    end

    # A split trace on StarRocks with H = 4 hours: a Monday row (day
    # 2026-06-10) holding the spans started Monday 23:30 and Tuesday 03:50,
    # and a Tuesday row holding the one span started Tuesday 04:00, where the
    # Monday row's window `[D - H, D + 1 day + H)` ends. A row's `timestamp`
    # is its newest span's. As the warehouse does, the stub filters rows on
    # `timestamp` by a query's time window, returns them newest first (every
    # summary lookup here sorts so, explicitly or by default) and applies the
    # query's limit.
    defp results("in:otel_trace_summaries" <> rest, :split) do
      [split_row(:monday), split_row(:tuesday)]
      |> within_time_window(rest)
      |> Enum.sort_by(& &1["timestamp"], :desc)
      |> Enum.take(query_limit(rest))
    end

    defp results("in:traces" <> rest, scenario) when scenario in [:split, :dated_spans_without_summary],
      do: within_time_window(split_spans(), rest)

    defp results("in:traces" <> _rest, scenario) when scenario in [:full, :spans_without_summary, :nano_summary] do
      # Deliberately out of order: child2, child1, root.
      [
        %{
          "trace_id" => @trace_id,
          "span_id" => "cccccccccccccccc",
          "parent_span_id" => "aaaaaaaaaaaaaaaa",
          "name" => "render.json",
          "service_name" => "web-ng",
          "kind" => 1,
          "start_time_unix_nano" => @base_ns + 35 * @ms,
          "end_time_unix_nano" => @base_ns + 45 * @ms,
          "status_code" => 1,
          "status_message" => "",
          "attributes" => "{}",
          "timestamp" => "2023-11-14T22:13:20Z",
          # Rows ingested before the attribution columns landed carry the
          # NOT NULL DEFAULT '' values.
          "ingest_identity" => "",
          "ingest_agent_id" => "",
          "ingest_partition" => ""
        },
        %{
          "trace_id" => @trace_id,
          "span_id" => "bbbbbbbbbbbbbbbb",
          "parent_span_id" => "aaaaaaaaaaaaaaaa",
          "name" => "core.query",
          "service_name" => "core-elx",
          "kind" => 3,
          "start_time_unix_nano" => @base_ns + 5 * @ms,
          "end_time_unix_nano" => @base_ns + 30 * @ms,
          "status_code" => 2,
          "status_message" => "boom",
          "attributes" => ~s({"db.statement":"SELECT 1"}),
          "timestamp" => "2023-11-14T22:13:20Z",
          "ingest_identity" => "spiffe://sr/agent/edge-1",
          "ingest_agent_id" => "agent-edge-1",
          "ingest_partition" => "tenant-a"
        },
        %{
          "trace_id" => @trace_id,
          "span_id" => "aaaaaaaaaaaaaaaa",
          "parent_span_id" => "",
          "name" => "GET /api/devices",
          "service_name" => "web-ng",
          "kind" => 2,
          "start_time_unix_nano" => @base_ns,
          "end_time_unix_nano" => @base_ns + 50 * @ms,
          "status_code" => 0,
          "status_message" => "",
          "attributes" => "{}",
          "timestamp" => "2023-11-14T22:13:20Z"
        }
      ]
    end

    defp results("in:logs" <> _rest, :full) do
      [
        %{
          "id" => "11111111-2222-3333-4444-555555555555",
          "timestamp" => "2023-11-14T16:13:20",
          "observed_timestamp" => "2023-11-14T22:13:20Z",
          "severity_text" => "ERROR",
          "service_name" => "core-elx",
          "body" => "query exploded",
          "trace_id" => @trace_id
        }
      ]
    end

    defp results(_query, _scenario), do: []

    defp split_spans do
      [
        %{
          "trace_id" => @trace_id,
          "span_id" => "cccccccccccccccc",
          "parent_span_id" => "aaaaaaaaaaaaaaaa",
          "name" => "render.json",
          "service_name" => "web-ng",
          "kind" => 1,
          "start_time_unix_nano" => ns("2026-06-11T04:00:00Z"),
          "end_time_unix_nano" => ns("2026-06-11T04:00:00Z") + 10 * @ms,
          "status_code" => 1,
          "status_message" => "",
          "attributes" => "{}",
          "timestamp" => "2026-06-11T04:00:00Z"
        },
        %{
          "trace_id" => @trace_id,
          "span_id" => "bbbbbbbbbbbbbbbb",
          "parent_span_id" => "aaaaaaaaaaaaaaaa",
          "name" => "core.query",
          "service_name" => "core-elx",
          "kind" => 3,
          "start_time_unix_nano" => ns("2026-06-11T03:50:00Z"),
          "end_time_unix_nano" => ns("2026-06-11T03:50:30Z"),
          "status_code" => 2,
          "status_message" => "boom",
          "attributes" => "{}",
          "timestamp" => "2026-06-11T03:50:00Z"
        },
        %{
          "trace_id" => @trace_id,
          "span_id" => "aaaaaaaaaaaaaaaa",
          "parent_span_id" => "",
          "name" => "GET /api/devices",
          "service_name" => "web-ng",
          "kind" => 2,
          "start_time_unix_nano" => ns("2026-06-10T23:30:00Z"),
          "end_time_unix_nano" => ns("2026-06-11T03:51:00Z"),
          "status_code" => 0,
          "status_message" => "",
          "attributes" => "{}",
          "timestamp" => "2026-06-10T23:30:00Z"
        }
      ]
    end

    defp split_row(:monday) do
      %{
        "trace_id" => @trace_id,
        "day" => "2026-06-10 00:00:00",
        "timestamp" => "2026-06-11T03:50:00Z",
        "start_time_unix_nano" => ns("2026-06-10T23:30:00Z"),
        "end_time_unix_nano" => ns("2026-06-11T03:51:00Z"),
        "root_span_name" => "GET /api/devices",
        "root_service_name" => "web-ng",
        "duration_ms" => 15_660_000.0,
        "span_count" => 2,
        "error_count" => 1,
        "status_code" => 2,
        "service_set" => ["web-ng", "core-elx"]
      }
    end

    defp split_row(:tuesday) do
      %{
        "trace_id" => @trace_id,
        "day" => "2026-06-11 00:00:00",
        "timestamp" => "2026-06-11T04:00:00Z",
        "start_time_unix_nano" => ns("2026-06-11T04:00:00Z"),
        "end_time_unix_nano" => ns("2026-06-11T04:00:00Z") + 10 * @ms,
        "root_span_name" => "render.json",
        "root_service_name" => "web-ng",
        "duration_ms" => 10.0,
        "span_count" => 1,
        "error_count" => 0,
        "status_code" => 1,
        "service_set" => ["web-ng"]
      }
    end
  end
end

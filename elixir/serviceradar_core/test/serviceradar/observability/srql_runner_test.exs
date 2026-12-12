defmodule ServiceRadar.Observability.SRQLRunnerTest do
  # Not async: the routing tests move `cutover_datasets`, which is application
  # environment every other reader in the node shares.
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Observability.SRQLRunner

  test "typed rate reads reject an oversized request before SQL and propagate execution failure" do
    since = ~U[2001-02-03 04:05:00Z]
    until = DateTime.shift(since, minute: 1)
    fresh_after = DateTime.shift(since, second: 30)
    put_cutover([])

    assert {:error, :invalid_interface_rate_request} =
             SRQLRunner.interface_rates([{String.duplicate("x", 1_048_576), 7}], since, until,
               fresh_after: fresh_after,
               query_fn: fn _, _ -> flunk("oversized request reached SQL") end
             )

    assert {:error, :synthetic_backend_failure} =
             SRQLRunner.interface_rates([{"sr:rate-boundary", 7}], since, until,
               fresh_after: fresh_after,
               query_fn: fn _sql, _params -> {:error, :synthetic_backend_failure} end
             )
  end

  test "typed rate reads route to warehouse and normalize actual sample times" do
    since = ~U[2001-02-03 04:05:00Z]
    until = DateTime.shift(since, minute: 1)
    put_cutover([:metrics])

    put_mysql(fn _sql ->
      send(self(), :typed_warehouse_read)

      {:ok,
       %Postgrex.Result{
         columns: ["observed_at", "previous_observed_at"],
         rows: List.duplicate([~N[2001-02-03 04:05:47], ~N[2001-02-03 04:05:37]], 10)
       }}
    end)

    assert {:ok, rows} =
             SRQLRunner.interface_rates([{"sr:rate-warehouse", 7}], since, until,
               fresh_after: DateTime.shift(since, second: 30)
             )

    assert_received :typed_warehouse_read

    assert Enum.all?(rows, fn row ->
             row == %{
               "observed_at" => ~U[2001-02-03 04:05:47Z],
               "previous_observed_at" => ~U[2001-02-03 04:05:37Z]
             }
           end)
  end

  describe "keyset pages" do
    # The translation carries no cursor for a uid-ordered device query; the
    # runner signs one from the last row of a full page, and SRQL reads the
    # next page strictly after that uid with no OFFSET.
    test "a full uid-ordered page continues after its last row; a short page ends the walk" do
      put_cutover([])
      query = "in:devices sort:uid:asc"
      parent = self()

      query_fn = fn rows ->
        fn sql, params ->
          send(parent, {:sql, sql, params})
          {:ok, %Postgrex.Result{columns: ["hostname", "uid"], rows: rows}}
        end
      end

      full = [["host01.example.com", "sr:dev-0001"], ["host02.example.com", "sr:dev-0002"]]

      assert {:ok, %{next_cursor: cursor}} =
               SRQLRunner.query_page(query, limit: 2, query_fn: query_fn.(full))

      assert is_binary(cursor)
      assert_received {:sql, first_sql, _}
      refute first_sql =~ "OFFSET"

      assert {:ok, %{next_cursor: nil}} =
               SRQLRunner.query_page(query,
                 limit: 2,
                 cursor: cursor,
                 query_fn: query_fn.([["host03.example.com", "sr:dev-0003"]])
               )

      assert_received {:sql, next_sql, next_params}
      assert next_sql =~ ~r/"uid" > \$\d+/
      refute next_sql =~ "OFFSET"
      assert "sr:dev-0002" in next_params
    end

    test "a full page whose rows lack the key column is an error, not the end of the walk" do
      put_cutover([])

      query_fn = fn _sql, _params ->
        {:ok, %Postgrex.Result{columns: ["hostname"], rows: [["host01.example.com"]]}}
      end

      assert {:error, {:keyset_key_missing, "uid"}} =
               SRQLRunner.query_page("in:devices sort:uid:asc", limit: 1, query_fn: query_fn)
    end
  end

  defp put_cutover(datasets) do
    previous = Application.get_env(:serviceradar_core, StarRocks, [])

    config =
      if :metrics in datasets do
        previous
        |> Keyword.put(:cutover_datasets, datasets)
        |> Keyword.put(:enabled, true)
      else
        Keyword.put(previous, :cutover_datasets, datasets)
      end

    Application.put_env(:serviceradar_core, StarRocks, config)

    on_exit(fn -> Application.put_env(:serviceradar_core, StarRocks, previous) end)
  end

  defp put_mysql(fun) do
    previous = Application.get_env(:serviceradar_core, StarRocks, [])
    Application.put_env(:serviceradar_core, StarRocks, Keyword.put(previous, :mysql, fun))
    on_exit(fn -> Application.put_env(:serviceradar_core, StarRocks, previous) end)
  end

  defp max_result(value) do
    {:ok,
     %Postgrex.Result{
       command: :select,
       columns: ["max"],
       rows: [[value]],
       num_rows: 1,
       connection_id: nil
     }}
  end

  test "query_page returns mapped rows and next cursor for a full page" do
    translate_fn = fn "in:devices", 2, nil, "next", nil ->
      {:ok,
       Jason.encode!(%{
         "sql" => "select ip, hostname from devices",
         "params" => [],
         "pagination" => %{"limit" => 2, "next_cursor" => "cursor-2"}
       })}
    end

    query_fn = fn "select ip, hostname from devices", [] ->
      {:ok,
       %Postgrex.Result{
         columns: ["ip", "hostname"],
         rows: [["10.0.0.1", "router-1"], ["10.0.0.2", "router-2"]]
       }}
    end

    assert {:ok, %{rows: rows, next_cursor: "cursor-2"}} =
             SRQLRunner.query_page("in:devices",
               limit: 2,
               direction: "next",
               translate_fn: translate_fn,
               query_fn: query_fn
             )

    assert rows == [
             %{"hostname" => "router-1", "ip" => "10.0.0.1"},
             %{"hostname" => "router-2", "ip" => "10.0.0.2"}
           ]
  end

  # Background jobs must not answer from CNPG for a dataset the deployment
  # serves from the warehouse, or the same question gets two different answers
  # depending on which job asked it.
  test "a cut-over dataset compiles for the warehouse" do
    put_cutover([:logs])

    translate_fn = fn "in:logs limit:1", 1, nil, nil, mode ->
      assert mode == "starrocks"

      {:ok, Jason.encode!(%{"sql" => "SELECT id FROM serviceradar.logs", "params" => []})}
    end

    query_fn = fn "SELECT id FROM serviceradar.logs", [] ->
      {:ok, %Postgrex.Result{columns: ["id"], rows: [["log-alpha-0001"]]}}
    end

    assert {:ok, [%{"id" => "log-alpha-0001"}]} =
             SRQLRunner.query("in:logs limit:1",
               limit: 1,
               translate_fn: translate_fn,
               query_fn: query_fn
             )
  end

  # CNPG hands an event's jsonb documents back as maps. The warehouse stores
  # them as JSON text, and a job that indexes into one must not have to know
  # which backend answered.
  test "a cut-over event row carries its documents as maps, as it does on CNPG" do
    put_cutover([:events])

    sql = "SELECT * FROM serviceradar.events"

    translate_fn = fn _query, 1, nil, nil, "starrocks" ->
      {:ok, Jason.encode!(%{"sql" => sql, "params" => []})}
    end

    query_fn = fn ^sql, [] ->
      {:ok,
       %Postgrex.Result{
         columns: ["id", "metadata", "unmapped"],
         rows: [["evt-alpha-0001", ~s({"security_signal":{"source":"synthetic"}}), nil]]
       }}
    end

    assert {:ok,
            [
              %{
                "id" => "evt-alpha-0001",
                "metadata" => %{"security_signal" => %{"source" => "synthetic"}},
                "unmapped" => nil
              }
            ]} =
             SRQLRunner.query("in:events limit:1",
               limit: 1,
               translate_fn: translate_fn,
               query_fn: query_fn
             )
  end

  test "an event row read from CNPG is passed through as Postgrex returned it" do
    put_cutover([])

    translate_fn = fn _query, 1, nil, nil, _mode ->
      {:ok,
       Jason.encode!(%{
         "sql" => "SELECT id, metadata FROM platform.ocsf_events",
         "params" => []
       })}
    end

    query_fn = fn _sql, [] ->
      {:ok, %Postgrex.Result{columns: ["id", "metadata"], rows: [["evt-alpha-0002", "{}"]]}}
    end

    assert {:ok, [%{"metadata" => "{}"}]} =
             SRQLRunner.query("in:events limit:1",
               limit: 1,
               translate_fn: translate_fn,
               query_fn: query_fn
             )
  end

  test "a dataset that is not cut over still compiles for CNPG" do
    put_cutover([])

    translate_fn = fn "in:logs limit:1", 1, nil, nil, mode ->
      assert mode == nil

      {:ok, Jason.encode!(%{"sql" => "SELECT id FROM platform.logs", "params" => []})}
    end

    query_fn = fn "SELECT id FROM platform.logs", [] ->
      {:ok, %Postgrex.Result{columns: ["id"], rows: [["log-alpha-0001"]]}}
    end

    assert {:ok, [%{"id" => "log-alpha-0001"}]} =
             SRQLRunner.query("in:logs limit:1",
               limit: 1,
               translate_fn: translate_fn,
               query_fn: query_fn
             )
  end

  # Flows have no CNPG serving path, so a background reader is told so rather
  # than quietly reading a table the deployment may no longer write.
  test "flows refuse to run until the dataset is cut over" do
    put_cutover([])

    translate_fn = fn _q, _l, _c, _d, _m -> flunk("uncut-over flows must not compile") end
    query_fn = fn _sql, _params -> flunk("uncut-over flows must not reach a backend") end

    assert {:error, :starrocks_required} =
             SRQLRunner.query("in:flows time:last_1h limit:1",
               limit: 1,
               translate_fn: translate_fn,
               query_fn: query_fn
             )
  end

  # The compiler strips quotes off the entity token, so a router that cannot
  # read a quoted one resolves a different entity than the query that runs --
  # here, reading flows from CNPG while every other reader refuses them.
  test "a quoted entity routes exactly like an unquoted one" do
    put_cutover([:flows])

    translate_fn = fn _query, 1, nil, nil, mode ->
      assert mode == "starrocks"

      {:ok,
       Jason.encode!(%{
         "sql" => "SELECT id FROM serviceradar.ocsf_network_activity",
         "params" => []
       })}
    end

    query_fn = fn "SELECT id FROM serviceradar.ocsf_network_activity", [] ->
      {:ok, %Postgrex.Result{columns: ["id"], rows: [["flow-alpha-0001"]]}}
    end

    for query <- [
          ~s|in:"flows" time:last_1h limit:1|,
          ~s|in:'flows' time:last_1h limit:1|,
          ~s|in:FLOWS time:last_1h limit:1|
        ] do
      assert {:ok, [%{"id" => "flow-alpha-0001"}]} =
               SRQLRunner.query(query, limit: 1, translate_fn: translate_fn, query_fn: query_fn)
    end
  end

  # Same two guards the web API applies: a stale hourly view is recompiled
  # against the raw table, and a catalog reference is refused when the JDBC
  # catalog is not provisioned.
  test "a stale hourly view is recompiled against the raw warehouse table" do
    put_cutover([:flows])

    put_mysql(fn
      "SELECT MAX(`bucket`)" <> _ -> max_result(~N[1999-06-14 00:00:00])
      "SELECT MAX(`time`)" <> _ -> max_result(~N[1999-06-15 12:00:00])
    end)

    translate_fn = fn _query, 1, nil, nil, mode ->
      sql =
        if mode == "starrocks",
          do: "SELECT bucket FROM serviceradar.ocsf_network_activity_hourly",
          else: "SELECT time FROM serviceradar.ocsf_network_activity"

      {:ok, Jason.encode!(%{"sql" => sql, "params" => []})}
    end

    query_fn = fn sql, [] ->
      refute sql =~ "_hourly"
      {:ok, %Postgrex.Result{columns: ["time"], rows: [["1999-06-15 12:00:00"]]}}
    end

    assert {:ok, [_row]} =
             SRQLRunner.query("in:flows time:last_7d bucket:1h agg:sum",
               limit: 1,
               translate_fn: translate_fn,
               query_fn: query_fn
             )
  end

  test "a catalog reference is refused while the JDBC catalog is disabled" do
    put_cutover([:flows])

    translate_fn = fn _query, 1, nil, nil, "starrocks" ->
      {:ok,
       Jason.encode!(%{
         "sql" => "SELECT hostname FROM cnpg_platform.platform.ocsf_devices",
         "params" => []
       })}
    end

    query_fn = fn sql, _params -> flunk("catalog-disabled SQL must not be submitted: #{sql}") end

    assert {:error, {:starrocks_catalog_disabled, "cnpg_platform"}} =
             SRQLRunner.query("in:flows time:last_1h hostname:host01 limit:1",
               limit: 1,
               translate_fn: translate_fn,
               query_fn: query_fn
             )
  end

  test "query_page suppresses next cursor when the page is short" do
    translate_fn = fn "in:devices", 2, nil, "next", nil ->
      {:ok,
       Jason.encode!(%{
         "sql" => "select ip from devices",
         "params" => [],
         "pagination" => %{"limit" => 2, "next_cursor" => "cursor-2"}
       })}
    end

    query_fn = fn "select ip from devices", [] ->
      {:ok, %Postgrex.Result{columns: ["ip"], rows: [["10.0.0.1"]]}}
    end

    assert {:ok, %{rows: [%{"ip" => "10.0.0.1"}], next_cursor: nil}} =
             SRQLRunner.query_page("in:devices",
               limit: 2,
               direction: "next",
               translate_fn: translate_fn,
               query_fn: query_fn
             )
  end

  test "query_page applies a custom text param decoder" do
    translate_fn = fn "in:devices ip:10.0.0.0/8", nil, nil, nil, nil ->
      {:ok,
       Jason.encode!(%{
         "sql" => "select ip from devices where ip <<= $1",
         "params" => [%{"t" => "text", "v" => "10.0.0.0/8"}]
       })}
    end

    query_fn = fn "select ip from devices where ip <<= $1", [{:decoded, "10.0.0.0/8"}] ->
      {:ok, %Postgrex.Result{columns: ["ip"], rows: []}}
    end

    text_param_decoder = fn value -> {:ok, {:decoded, value}} end

    assert {:ok, %{rows: [], next_cursor: nil}} =
             SRQLRunner.query_page("in:devices ip:10.0.0.0/8",
               translate_fn: translate_fn,
               query_fn: query_fn,
               text_param_decoder: text_param_decoder
             )
  end

  test "query_page decodes a valid date param" do
    translate_fn = fn "in:sweep_coverage time:last_30d", nil, nil, nil, nil ->
      {:ok,
       Jason.encode!(%{
         "sql" => "select day from sweep_coverage_daily where day >= $1",
         "params" => [%{"t" => "date", "v" => "2026-01-15"}]
       })}
    end

    query_fn = fn "select day from sweep_coverage_daily where day >= $1", [~D[2026-01-15]] ->
      {:ok, %Postgrex.Result{columns: ["day"], rows: [["2026-01-15"]]}}
    end

    assert {:ok, %{rows: [%{"day" => "2026-01-15"}], next_cursor: nil}} =
             SRQLRunner.query_page("in:sweep_coverage time:last_30d",
               translate_fn: translate_fn,
               query_fn: query_fn
             )
  end

  test "query_page rejects a malformed date param" do
    translate_fn = fn "in:sweep_coverage time:last_30d", nil, nil, nil, nil ->
      {:ok,
       Jason.encode!(%{
         "sql" => "select day from sweep_coverage_daily where day >= $1",
         "params" => [%{"t" => "date", "v" => "not-a-date"}]
       })}
    end

    query_fn = fn _sql, _params ->
      flunk("query_fn must not run when a param fails to decode")
    end

    assert {:error, :invalid_date_param} =
             SRQLRunner.query_page("in:sweep_coverage time:last_30d",
               translate_fn: translate_fn,
               query_fn: query_fn
             )
  end

  test "query returns only rows from the page result" do
    translate_fn = fn "in:devices", nil, nil, nil, nil ->
      {:ok, Jason.encode!(%{"sql" => "select ip from devices", "params" => []})}
    end

    query_fn = fn "select ip from devices", [] ->
      {:ok, %Postgrex.Result{columns: ["ip"], rows: [["10.0.0.1"]]}}
    end

    assert {:ok, [%{"ip" => "10.0.0.1"}]} =
             SRQLRunner.query("in:devices", translate_fn: translate_fn, query_fn: query_fn)
  end
end

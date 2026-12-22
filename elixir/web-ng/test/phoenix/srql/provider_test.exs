defmodule ServiceRadarWebNG.SRQL.ProviderTest do
  @behaviour ServiceRadarWebNG.SRQL.Provider

  use ExUnit.Case, async: false

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Mcp.Runner
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNG.SRQL.Provider.Schema
  alias ServiceRadarWebNGWeb.Api.SrqlCatalogController
  alias ServiceRadarWebNGWeb.SRQL.Catalog

  @moduletag :db_free
  @scope %Scope{user: %{id: "principal-a"}, permissions: MapSet.new(["observability.cases.view"])}
  @required ~w(id case_id revision updated_at)
  @row %{
    "id" => "case-a",
    "case_id" => "case-a",
    "revision" => 2,
    "updated_at" => "2026-01-03T12:00:00Z"
  }
  @page %{"version" => 1, "rows" => [@row], "snapshot" => "first", "has_more" => false}
  @caps %{"version" => 1, "entities" => %{"cases" => %{"fields" => @required, "history" => true}}}

  @impl true
  def capabilities(scope) do
    send(self(), {:capabilities, scope})
    Process.get(:capabilities, {:ok, @caps})
  end

  @impl true
  def read(request, scope) do
    send(self(), {:read, request, scope})
    Process.get(:page, {:ok, @page})
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:plug_crypto)
    old = Application.fetch_env(:serviceradar_web_ng, :srql_provider)
    Application.put_env(:serviceradar_web_ng, :srql_provider, __MODULE__)

    on_exit(fn ->
      case old do
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_provider)
        {:ok, original} -> Application.put_env(:serviceradar_web_ng, :srql_provider, original)
      end
    end)
  end

  test "MCP catalog intersects grants with declarations without caching caller metadata" do
    caps =
      put_in(@caps, ["entities", "recommendations"], %{
        "fields" => @required ++ ~w(action confidence sources reasons),
        "history" => false
      })

    Process.put(:capabilities, {:ok, caps})
    context = %{context: %{scope: @scope}}
    assert {:ok, catalog} = Runner.get_srql_catalog(%{arguments: %{entity: "cases"}}, context)
    assert %{"cases" => cases} = catalog["entities"]
    assert cases["fields"]["filter"] == ~w(case_id history id revision)
    assert cases["enums"] == %{"history" => ["true"]}
    assert cases["control_tokens"] == ~w(time: limit:)
    assert cases["result_fields"] == @required
    assert {:error, _} = Runner.get_srql_catalog(%{arguments: %{entity: "recommendations"}}, context)

    scope = %{@scope | permissions: MapSet.new(["observability.recommendations.view"])}
    other = Catalog.for_scope(scope)
    refute other["entities"]["cases"]
    rec = other["entities"]["recommendations"]
    assert rec["fields"]["filter"] == ~w(action case_id confidence id source_id source_kind)
    assert rec["history"] == false
    assert rec["count_by"] == ["action"]
    assert "reasons" in rec["result_fields"]
    refute other["version"] == catalog["version"]
    refute Catalog.structured()["entities"]["cases"]
    refute Catalog.structured()["entities"]["recommendations"]
    refute_received {:read, _, _}
  end

  test "browser catalog response is private and only includes the granted provider entity" do
    Process.put(:capabilities, {:ok, @caps})

    conn = SrqlCatalogController.show(catalog_conn(), %{})
    assert Plug.Conn.get_resp_header(conn, "cache-control") == ["private, no-cache"]
    assert [etag] = Plug.Conn.get_resp_header(conn, "etag")

    body = Jason.decode!(conn.resp_body)
    assert body["entities"]["cases"]["fields"]["filter"] == ~w(case_id history id revision)
    refute Map.has_key?(body["entities"], "recommendations")
    assert "updated_at" in body["entities"]["cases"]["result_fields"]
    refute "updated_at" in body["entities"]["cases"]["fields"]["filter"]

    stale =
      catalog_conn()
      |> Plug.Conn.put_req_header("if-none-match", etag)
      |> SrqlCatalogController.show(%{})

    assert stale.status == 304
    assert Plug.Conn.get_resp_header(stale, "cache-control") == ["private, no-cache"]
    refute_received {:read, _, _}
  end

  test "discovery fails closed for absent rights, disabled and invalid adapters" do
    assert Catalog.provider_entities(nil) == []
    assert Catalog.provider_entities(%{@scope | permissions: MapSet.new()}) == []
    refute_received {:capabilities, _}

    for reply <- [{:error, :unavailable}, {:error, :forbidden}, {:ok, %{@caps | "version" => 2}}] do
      Process.put(:capabilities, reply)
      assert Catalog.provider_entities(@scope) == []
      assert_received {:capabilities, @scope}
    end

    Application.delete_env(:serviceradar_web_ng, :srql_provider)
    assert Catalog.provider_entities(@scope) == []
  end

  defp catalog_conn do
    :get
    |> Plug.Test.conn("/api/srql/catalog")
    |> Plug.Conn.assign(:current_scope, @scope)
  end

  test "unscoped and unrelated callers cannot discover whether an adapter is installed" do
    assert {:error, :forbidden} = EntityAccess.authorize("in:cases", nil, optional_scope: true)
    assert {:error, :forbidden} = SRQL.query("in:cases", %{scope: %{@scope | user: nil}})
    assert {:error, :forbidden} = SRQL.query_arrow("in:recommendations", %{scope: @scope})
    refute_received {:capabilities, _}
    Application.delete_env(:serviceradar_web_ng, :srql_provider)
    assert {:error, :provider_disabled} = SRQL.query("in:cases", %{scope: @scope})
    assert {:error, :provider_disabled} = SRQL.query_arrow("in:cases", %{scope: @scope})
  end

  test "a malformed declaration disables the whole provider before reads" do
    for fields <-
          [@required ++ ["raw"], @required ++ ["id"]] ++
            Enum.map(@required, &List.delete(@required, &1)) do
      caps = put_in(@caps, ["entities", "cases", "fields"], fields)
      Process.put(:capabilities, {:ok, caps})
      assert {:error, :provider_unavailable} = SRQL.query("in:cases", %{scope: @scope})
    end

    Process.put(:capabilities, {:ok, %{@caps | "version" => 2}})
    assert {:error, :provider_unavailable} = SRQL.query("in:cases", %{scope: @scope})
    refute_received {:read, _, _}
  end

  test "optional fields and history are checked before reading" do
    Process.put(:capabilities, {:ok, put_in(@caps, ["entities", "cases", "history"], false)})

    for filter <- [
          "status:open",
          "source_id:x",
          "source_kind:log",
          "history:true case_id:case-a",
          ~s|stats:"count() as n by status"|
        ] do
      assert {:error, :provider_unsupported} = SRQL.query("in:cases " <> filter, %{scope: @scope})
    end

    refute_received {:read, _, _}
  end

  test "JSON and Arrow share scope, frozen interval, snapshot and forward position" do
    for query <- ["in:cases", "in:cases time:last_24h"] do
      Process.put(:page, {:ok, %{@page | "has_more" => true}})

      assert {:ok, %{"results" => [@row], "pagination" => %{"next_cursor" => cursor}}} =
               SRQL.query(query, %{scope: @scope, limit: 1})

      assert is_binary(cursor)
      assert_received {:read, %{"time_range" => interval} = first, @scope}
      assert interval
      refute Map.has_key?(first, "cursor")
      refute Map.has_key?(first, "sql")
      Process.put(:page, {:ok, %{@page | "rows" => []}})

      assert {:ok, %{pagination: %{"next_cursor" => nil}}} =
               SRQL.query_arrow(query, %{scope: @scope, limit: 50, cursor: cursor})

      expected_key = Map.take(@row, ~w(updated_at id revision))

      assert_received {:read,
                       %{
                         "limit" => 50,
                         "after" => ^expected_key,
                         "snapshot" => "first",
                         "time_range" => ^interval
                       }, @scope}

      # Replay the compiler output as if the clock advanced an hour.
      later =
        Map.new(interval, fn {key, value} ->
          {:ok, timestamp, 0} = DateTime.from_iso8601(value)
          {key, timestamp |> DateTime.shift(hour: 1) |> DateTime.to_iso8601()}
        end)

      shifted = Map.merge(first, %{"cursor" => cursor, "time_range" => later})
      assert {:ok, _, _} = SRQL.Provider.execute(shifted, @scope)
      assert_received {:read, %{"time_range" => ^interval}, @scope}
    end
  end

  test "continuations require current grants and an unchanged query, scope and snapshot" do
    Process.put(:page, {:ok, %{@page | "has_more" => true}})

    assert {:ok, %{"pagination" => %{"next_cursor" => cursor}}} =
             SRQL.query("in:cases case_id:case-a time:last_7d", %{scope: @scope, limit: 1})

    assert_received {:read, _, _}
    query = "in:cases case_id:case-a time:last_7d"
    opts = %{scope: @scope, cursor: cursor}

    for other <- [
          query <> " history:true",
          "in:cases case_id:case-b time:last_7d",
          "in:cases case_id:case-a time:last_24h"
        ] do
      assert {:error, :incompatible_cursor} = SRQL.query(other, opts)
    end

    assert {:error, :incompatible_cursor} = SRQL.query(query, %{opts | cursor: "x" <> cursor})

    assert {:error, :incompatible_cursor} =
             SRQL.query(query, %{opts | scope: %{@scope | user: %{id: "principal-b"}}})

    assert {:error, :forbidden} =
             SRQL.query(query, %{opts | scope: %{@scope | permissions: MapSet.new()}})

    assert {:error, _} = SRQL.query(query, Map.put(opts, :direction, "prev"))
    refute_received {:read, _, _}
    Process.put(:page, {:error, :snapshot_released})
    assert {:error, :incompatible_cursor} = SRQL.query(query, opts)
    Process.put(:page, {:ok, %{@page | "snapshot" => "other"}})
    assert {:error, :incompatible_cursor} = SRQL.query(query, opts)
  end

  test "continuations bind the effective grants, not how the scope carried them" do
    Process.put(:page, {:ok, %{@page | "has_more" => true}})
    held = MapSet.new(["observability.cases.view"])
    api = %Scope{user: %{id: "principal-a", permissions: held}, permissions: nil}

    assert {:ok, %{"pagination" => %{"next_cursor" => cursor}}} =
             SRQL.query("in:cases", %{scope: @scope, limit: 1})

    Process.put(:page, {:ok, %{@page | "rows" => []}})
    assert {:ok, _} = SRQL.query("in:cases", %{scope: api, cursor: cursor})
    assert_received {:read, %{"after" => _}, ^api}

    regranted = put_in(api.user.permissions, MapSet.put(held, "observability.logs.view"))

    assert {:error, :incompatible_cursor} =
             SRQL.query("in:cases", %{scope: regranted, cursor: cursor})
  end

  test "provider reads require an authenticated scope struct" do
    map_scope = %{
      user: %{id: "principal-a"},
      permissions: MapSet.new(["observability.cases.view"])
    }

    assert {:error, :forbidden} = SRQL.query("in:cases", %{scope: map_scope})
    assert {:error, :forbidden} = SRQL.query_arrow("in:cases", %{scope: map_scope})
    plan = %{"kind" => "provider", "version" => 1, "entity" => "cases"}
    assert {:error, :forbidden} = SRQL.Provider.execute(plan, %{})
    assert {:error, :unsupported_read_model} = SRQL.Provider.execute(%{"kind" => "other"}, @scope)
    refute_received {:capabilities, _}
  end

  test "Arrow normalizes paging inputs like JSON" do
    opts = %{scope: @scope, cursor: "", limit: "50", direction: :next}
    assert {:ok, %{schema: %{"columns" => _}}} = SRQL.query_arrow("in:cases", opts)

    assert_received {:read, %{"limit" => 50} = request, @scope}
    refute Map.has_key?(request, "after")

    assert {:error, _} = SRQL.query_arrow("in:cases", %{scope: @scope, direction: :prev})
    refute_received {:read, _, _}
  end

  test "JSON provider rows carry exactly the declared columns, like Arrow" do
    Process.put(
      :capabilities,
      {:ok, put_in(@caps, ["entities", "cases", "fields"], @required ++ ["status"])}
    )

    for {query, alias_name} <- [
          {~s|in:cases stats:"count() as type by status"|, "type"},
          {~s|in:cases stats:"count() as device_id by status"|, "device_id"},
          {~s|in:cases status:"open series:injected" stats:"count() as series by status"|, "series"}
        ] do
      row = %{"status" => "open", alias_name => 5}
      Process.put(:page, {:ok, %{@page | "rows" => [row]}})

      assert {:ok, %{"results" => [^row], "schema" => %{"columns" => columns}}} =
               SRQL.query(query, %{scope: @scope})

      assert columns == ["status", alias_name]

      assert {:ok, %{payload: <<"ARROW1", _::binary>>, schema: %{"columns" => ^columns}}} =
               SRQL.query_arrow(query, %{scope: @scope})
    end
  end

  test "an expired continuation cannot start a new snapshot" do
    token =
      :serviceradar_web_ng
      |> Application.fetch_env!(ServiceRadarWebNGWeb.Endpoint)
      |> Keyword.fetch!(:secret_key_base)
      |> Phoenix.Token.sign("srql-provider-v1", :expired, signed_at: 1)

    assert {:error, :cursor_expired} = SRQL.query("in:cases", %{scope: @scope, cursor: token})
    refute_received {:read, _, _}
  end

  test "a scoped recommendation history read passes only typed evidence and requests the exact revision" do
    scope = %{@scope | permissions: MapSet.new(["observability.recommendations.view"])}
    fields = @required ++ ~w(sources action confidence reasons)
    declaration = %{"fields" => fields, "history" => true}

    Process.put(
      :capabilities,
      {:ok, %{@caps | "entities" => %{"recommendations" => declaration}}}
    )

    source = %{"source_kind" => "event", "source_id" => "000042", "source_revision" => 3}

    row =
      Map.merge(@row, %{
        "id" => "rec-a",
        "action" => "review",
        "sources" => [source],
        "confidence" => 0.75
      })

    Process.put(:page, {:ok, %{@page | "rows" => [row]}})
    query = "in:recommendations history:true case_id:case-a id:rec-a revision:2 source_kind:event"
    assert {:ok, %{"results" => [result]}} = SRQL.query(query, %{scope: scope})
    assert result == Map.put(row, "reasons", nil)
    assert_received {:read, %{"history" => true, "filters" => filters}, ^scope}
    assert Enum.any?(filters, &match?(%{"field" => "revision", "value" => 2}, &1))
    assert {:error, :forbidden} = SRQL.query("in:cases", %{scope: scope})
  end

  test "count results contain only the requested group and integer alias" do
    Process.put(
      :capabilities,
      {:ok, put_in(@caps, ["entities", "cases", "fields"], @required ++ ["status"])}
    )

    query = ~s|in:cases stats:"count() as total by status"|
    row = %{"status" => "open", "total" => 5}
    Process.put(:page, {:ok, %{@page | "rows" => [row], "has_more" => true}})

    assert {:ok, %{"results" => [^row], "pagination" => %{"next_cursor" => cursor}}} =
             SRQL.query(query, %{scope: @scope, limit: 1})

    assert is_binary(cursor)
    assert_received {:read, _, _}

    Process.put(:page, {:ok, %{@page | "rows" => []}})
    assert {:ok, %{"results" => []}} = SRQL.query(query, %{scope: @scope, cursor: cursor, limit: 1})
    assert_received {:read, %{"after" => %{"status" => "open"}}, @scope}

    Process.put(:page, {:ok, %{@page | "rows" => [%{row | "total" => -1}]}})
    assert {:error, :invalid_provider_response} = SRQL.query(query, %{scope: @scope})
  end

  test "provider downtime differs from empty results and entitlement loss" do
    Process.put(:page, {:error, :unavailable})
    assert {:error, :provider_unavailable} = SRQL.query("in:cases", %{scope: @scope})
    Process.put(:page, {:ok, %{@page | "rows" => []}})
    assert {:ok, %{"results" => []}} = SRQL.query("in:cases", %{scope: @scope})
    Process.put(:capabilities, {:error, :forbidden})
    assert {:error, :forbidden} = SRQL.query("in:cases", %{scope: @scope})
  end

  test "invalid pages fail before either encoder" do
    for bad <- [
          %{@page | "version" => 2},
          %{@page | "rows" => [@row, @row]},
          %{@page | "rows" => [], "has_more" => true},
          %{@page | "rows" => [Map.put(@row, "raw", "payload")]},
          %{@page | "rows" => [%{@row | "revision" => nil}]}
        ] do
      Process.put(:page, {:ok, bad})

      assert {:error, :invalid_provider_response} =
               SRQL.query("in:cases", %{scope: @scope, limit: 1})

      assert {:error, :invalid_provider_response} =
               SRQL.query_arrow("in:cases", %{scope: @scope, limit: 1})
    end
  end

  test "evidence and policy fields accept bounded structured values only" do
    source = %{"source_kind" => "log", "source_id" => "evidence-a", "source_revision" => 1}

    row =
      Map.merge(@row, %{
        "sources" => List.duplicate(source, 32),
        "reasons" => List.duplicate("review", 16),
        "shadow" => true,
        "confidence" => 0.9
      })

    plan = %{"limit" => 1, "aggregate" => nil}
    fields = Map.keys(row)
    assert {:ok, _} = Schema.validate_page(%{@page | "rows" => [row]}, plan, fields)

    for {key, bad} <- [
          {"sources", List.duplicate(source, 33)},
          {"sources", [Map.put(source, "raw", "data")]},
          {"reasons", List.duplicate("x", 17)},
          {"confidence", 1.1},
          {"shadow", "true"},
          {"id", 12},
          {"updated_at", "yesterday"}
        ] do
      assert {:error, :invalid_provider_response} =
               Schema.validate_page(%{@page | "rows" => [Map.put(row, key, bad)]}, plan, fields)
    end
  end
end

defmodule ServiceRadar.Plugins.SRQLInputResolverTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Plugins.SRQLInputResolver
  alias ServiceRadar.TestSupport.PagedSRQLRunner

  defmodule ErrorRunnerStub do
    @moduledoc false
    def query_page(_query, _opts), do: {:error, :translate_failed}
  end

  @row %{"uid" => "sr:device:1", "agent_id" => "agent-1"}

  test "resolve normalizes missing in: prefix from entity" do
    defs = [%{name: "devices", entity: "devices", query: "vendor:AXIS"}]

    assert {:ok, [%{query: query, rows: rows}]} =
             SRQLInputResolver.resolve(defs, runner: PagedSRQLRunner.serving([@row]))

    assert query == "in:devices vendor:AXIS"
    assert rows == [@row]
    assert PagedSRQLRunner.queries() == ["in:devices vendor:AXIS sort:uid:asc"]
  end

  # SRQL answers a request that names no limit with 100 rows, so a resolver
  # that reads one page hands every caller a silently cut selection.
  test "resolve reads every page of a selection" do
    devices = Enum.map(1..2_150, &%{"uid" => "sr:device:#{&1}", "agent_id" => "agent-1"})
    defs = [%{name: "targets", entity: "devices", query: "in:devices"}]

    assert {:ok, [%{rows: rows}]} =
             SRQLInputResolver.resolve(defs, runner: PagedSRQLRunner.serving(devices))

    assert rows == devices
    assert length(PagedSRQLRunner.queries()) == 3
  end

  # Each page is its own offset query. Without a unique order, agents with
  # equal last_seen values can move between pages and be skipped. The device
  # default order is unique but unindexable, so every page of a fleet-wide walk
  # sorted every device row in full.
  test "agent and device selections are paged in uid order after any operator sort" do
    runner = PagedSRQLRunner.serving([%{"uid" => "uid-1"}])

    for {entity, query} <- [
          {"agents", "in:agents"},
          {"agents", "in:agents sort:last_seen:desc"},
          {"devices", "in:devices"},
          {"devices", "in:devices sort:hostname:asc"}
        ] do
      defs = [%{name: "targets", entity: entity, query: query}]
      assert {:ok, [%{query: ^query}]} = SRQLInputResolver.resolve(defs, runner: runner)
    end

    assert PagedSRQLRunner.queries() == [
             "in:agents sort:uid:asc",
             "in:agents sort:last_seen:desc sort:uid:asc",
             "in:devices sort:uid:asc",
             "in:devices sort:hostname:asc sort:uid:asc"
           ]
  end

  # SRQL reads an unclosed quote or bracket to the end of the query, so a key
  # order placed after the filters would become part of the filter value.
  test "a camera selection's id order precedes the filters, so an unclosed quote or bracket cannot absorb it" do
    for {query, paged} <- [
          {"in:cameras name:O'Brien", "in:cameras sort:id:asc name:O'Brien"},
          {"in:cameras name:[Lobby", "in:cameras sort:id:asc name:[Lobby"}
        ] do
      input = %{name: "rule", entity: "cameras", query: query}
      opts = [runner: PagedSRQLRunner.serving([%{"payload" => %{}}]), camera_selection: true]

      assert {:ok, [_resolved]} = SRQLInputResolver.resolve([input], opts)
      assert PagedSRQLRunner.queries() == [paged]

      opts = Keyword.put(opts, :runner, PagedSRQLRunner.serving([%{"payload" => %{}}]))
      assert {:ok, 1} = SRQLInputResolver.reduce_pages(input, 0, &{:cont, &2 + length(&1)}, opts)
      assert PagedSRQLRunner.queries() == [paged]
    end
  end

  test "a camera selection is read whole in id order and returns the camera documents" do
    cameras = Enum.map(1..1_200, &%{"id" => "camera-#{&1}", "vendor" => "axis"})
    runner = PagedSRQLRunner.serving(Enum.map(cameras, &%{"payload" => &1}))
    defs = [%{name: "rule", entity: "cameras", query: "in:cameras vendor:axis"}]

    assert {:ok, [%{rows: ^cameras}]} =
             SRQLInputResolver.resolve(defs, runner: runner, camera_selection: true)

    assert Enum.uniq(PagedSRQLRunner.queries()) == ["in:cameras sort:id:asc vendor:axis"]
  end

  test "a plugin input cannot select cameras, whatever entity it declares" do
    for {entity, query, message} <- [
          {"cameras", "in:cameras vendor:axis", "unsupported input entity: cameras"},
          {"interfaces", "in:cameras vendor:axis", "must target interfaces"},
          {"devices", "in:devices vendor:axis in:cameras", "must target devices"}
        ] do
      input = %{name: "cams", entity: entity, query: query}
      runner = PagedSRQLRunner.serving([%{"payload" => %{"id" => "camera-1"}}])

      assert {:error, [resolve_error]} = SRQLInputResolver.resolve([input], runner: runner)
      assert resolve_error =~ message

      assert {:error, [reduce_error]} =
               SRQLInputResolver.reduce_pages(input, [], &{:cont, &1 ++ &2}, runner: runner)

      assert reduce_error =~ message
      assert PagedSRQLRunner.queries() == []
    end
  end

  test "resolve refuses a query that selects another entity than the one declared" do
    defs = [%{name: "interfaces", entity: "interfaces", query: "in:devices vendor:AXIS"}]

    assert SRQLInputResolver.resolve(defs, runner: PagedSRQLRunner.serving([@row])) ==
             {:error,
              [
                "must target interfaces (in:interfaces), not devices. " <>
                  "Add filters after in:interfaces to narrow the set."
              ]}

    assert PagedSRQLRunner.queries() == []
  end

  test "resolve rejects unsupported entities" do
    defs = [%{name: "flows", entity: "flows", query: "in:flows"}]

    assert {:error, errors} =
             SRQLInputResolver.resolve(defs, runner: PagedSRQLRunner.serving([@row]))

    assert Enum.any?(errors, &String.contains?(&1, "unsupported input entity"))
  end

  test "resolve returns formatted error when query fails" do
    defs = [%{name: "devices", entity: "devices", query: "in:devices"}]

    assert {:error, [message]} = SRQLInputResolver.resolve(defs, runner: ErrorRunnerStub)
    assert String.contains?(message, "failed to execute SRQL input query")
  end

  test "resolve carries validated projected fields for devices" do
    defs = [
      %{
        name: "targets",
        entity: "devices",
        query: "in:devices",
        fields: [
          "switch_port_attachment",
          "metadata.armis_access_switch",
          "switch_port_attachment"
        ]
      }
    ]

    assert {:ok, [%{fields: fields}]} =
             SRQLInputResolver.resolve(defs, runner: PagedSRQLRunner.serving([@row]))

    assert fields == ["switch_port_attachment", "metadata.armis_access_switch"]
  end

  test "resolve rejects invalid projected fields" do
    for fields <- [
          ["metadata"],
          ["Switch Port"],
          ["metadata.a.b"],
          ["uid; drop"],
          "switch_port_attachment"
        ] do
      defs = [%{name: "targets", entity: "devices", query: "in:devices", fields: fields}]

      assert {:error, [_message]} =
               SRQLInputResolver.resolve(defs, runner: PagedSRQLRunner.serving([@row]))
    end

    defs = [%{name: "ifs", entity: "interfaces", query: "in:interfaces", fields: ["if_name"]}]

    assert {:error, ["input fields are only supported for devices"]} =
             SRQLInputResolver.resolve(defs, runner: PagedSRQLRunner.serving([@row]))
  end
end

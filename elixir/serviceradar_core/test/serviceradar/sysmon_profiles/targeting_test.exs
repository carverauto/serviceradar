defmodule ServiceRadar.SysmonProfiles.TargetingTest do
  use ExUnit.Case, async: true

  alias Ash.Changeset
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.SRQLAst
  alias ServiceRadar.SRQLDeviceMatcher
  alias ServiceRadar.SysmonProfiles.SysmonProfile
  alias ServiceRadar.SysmonProfiles.Targeting

  test "preview and writes reject selectors that the compiler cannot enforce" do
    actor = SystemActor.system(:test)

    for query <- [
          "in:logs",
          "in:devices in:agents",
          "in:devices time:last_24h",
          "hostname:node time:last_1h",
          "hostname:node mode:raw",
          "hostname:node sort:hostname:asc,ip:desc mode:raw",
          ~s|hostname:node sort:"hostname:asc , ip:desc" mode:raw|,
          ~s|hostname:node sort:"hostname:asc\\,ip:desc" mode:raw|,
          "hostname:node order:",
          ~s|hostname:node sort:""|,
          ~s|hostname:node sort:"   "|,
          ~s|hostname:node sort:"hostname:asc,"|,
          ~s|hostname:node sort:"hostname:asc\\,"|,
          ~s|hostname:node order:",hostname:asc"|,
          "hostname:node sort:hostname:sideways",
          ~s|hostname:node sort:"hostname: asc"|,
          ~s|hostname:node sort:"hostname:\\ asc"|,
          ~s|hostname:node sort:hostname:asc\\,ip:desc|,
          ~s|hostname:node sort:"hostname:asc\\\\,ip:desc"|,
          ~s|hostname:node order:"hostname:asc , ip:sideways"|,
          ~s|hostname:node order:"hostname:asc\\,ip:sideways"|,
          ~s|hostname:node sort:"hostname:asc'|,
          "sort:hostname:asc include_retired:true",
          ~s|order:"hostname:asc , ip:desc" include_retired:true|,
          ~s|order:"hostname:asc\\,ip:desc" include_retired:true|,
          "in:devices order:ip:desc",
          ~s|in:devices sort:"hostname:asc , ip:desc"|,
          ~s|in:devices sort:"hostname:asc\\,ip:desc"|,
          "hostname:node limit:1",
          "hostname:node ignored_field:example",
          "!hostname:node",
          "hostname:node%",
          "hostname:node*",
          "hostname:%%",
          "hostname:(node,*)",
          ~s|hostname:"% %"|,
          "ip:192.0.2.%",
          "vendor_name:%Example",
          "!agent_id:example",
          "is_available:maybe",
          "is_trusted:(true,false)",
          "!is_compliant:false",
          "type_id:Server",
          "hostname:",
          ~s|hostname:"unfinished|,
          "type:Server",
          "status:online",
          "os:linux",
          "ip:192.0.2.0/24",
          "uid:%example%",
          "managed:maybe"
        ] do
      changeset = create(query)
      refute changeset.valid?, query
      assert Enum.any?(changeset.errors, &match?(%{field: :target_query}, &1)), query
      assert {:error, message} = Targeting.preview(query, actor), query
      assert is_binary(message), query
    end
  end

  test "inclusion controls cannot replace a filter or contradict one another" do
    for query <- [
          "include_retired:false",
          "include_inactive:true include_retired:true",
          "in:devices include_inactive:true",
          "hostname:node include_retired:true include_retired:false",
          "hostname:node include_inactive:maybe",
          "hostname:node include_deleted:true",
          "hostname:node !include_retired:true"
        ] do
      refute create(query).valid?, query
      assert {:error, _} = Targeting.preview(query, SystemActor.system(:test)), query
    end
  end

  test "selectors from Settings narrow the device matcher to the intended host" do
    selected = %Device{
      hostname: "example",
      ip: "192.0.2.7",
      mac: "02:00:00:00:00:07",
      gateway_id: "gateway-a",
      agent_id: "agent-a",
      availability_source_agent_id: "agent-b",
      vendor_name: "Example Devices",
      is_available: true,
      is_compliant: true,
      is_trusted: false,
      type_id: 3
    }

    other = %Device{
      ip: "198.51.100.7",
      is_available: false,
      is_compliant: false,
      is_trusted: true,
      type_id: 2
    }

    for selector <- [
          "in:devices hostname:example sort:hostname:asc",
          "order:ip:desc,uid:asc hostname:example",
          ~s|hostname:example sort:"hostname:asc , ip:desc"|,
          ~s|hostname:example sort:"hostname:asc\\,ip:desc"|,
          ~s|hostname:example order:" hostname:asc , ip:desc "|,
          "hostname:example order:' hostname:asc , ip:desc '",
          ~s|hostname:example order:'hostname:asc\\,ip:desc'|,
          ~s|hostname:example sort:"hostname :asc , ip:desc"|,
          ~s|hostname:example sort:"hostname\\:asc , ip\\:desc"|,
          "ip:%192.0.2.%",
          "mac:02:00:00:00:00:07",
          "gateway_id:gateway-a",
          "agent_id:agent-a include_inactive:true include_retired:true",
          "availability_source_agent_id:agent-b",
          "vendor_name:%Example%",
          ~s|vendor_name:"Example Devices"|,
          "is_available:true",
          "is_compliant:true",
          "is_trusted:false",
          "type_id:(3,4)"
        ] do
      changeset = create(selector)
      assert changeset.valid?, selector
      assert {:ok, ast} = SRQLAst.parse(Changeset.get_attribute(changeset, :target_query))

      query =
        SRQLDeviceMatcher.apply_filters(
          Ash.Query.new(Device),
          SRQLDeviceMatcher.extract_filters(ast)
        )

      assert query.valid?, selector

      assert {:ok, [^selected]} =
               Ash.Filter.Runtime.filter_matches(
                 ServiceRadar.Inventory,
                 [selected, other],
                 query.filter
               ),
             selector
    end

    assert create("type_id:3 is_managed:1").valid?
    assert create("managed:no is_available:Yes").valid?
  end

  test "legacy selectors cannot be activated until corrected, but can be disabled" do
    profile = %SysmonProfile{name: "Legacy", target_query: "in:logs", enabled: false}
    refute change(profile, %{enabled: true}).valid?
    refute change(profile, %{target_query: "time:last_1h"}).valid?
    assert change(%{profile | enabled: true}, %{enabled: false}).valid?
    assert change(profile, %{enabled: true, target_query: "tags.team:ops"}).valid?
  end

  test "empty selectors stay untargeted and only explicit in:devices selects the default fleet" do
    for blank <- [nil, "", "   "] do
      changeset = create(blank)
      assert changeset.valid?
      assert is_nil(Changeset.get_attribute(changeset, :target_query))
      assert {:error, _} = Targeting.preview(blank, SystemActor.system(:test))
    end

    assert create("in:devices").valid?
    refute create("sort:hostname").valid?
  end

  test "normalization preserves quoted filter values, escapes, and list boundaries" do
    query = ~S|tags.Label:"a \"quoted\" value in:devices" hostname:("node a",node-b)|
    changeset = create(query)
    assert changeset.valid?
    assert Changeset.get_attribute(changeset, :target_query) == "in:devices " <> query
    assert create("hostname:%edge% type:3").valid?
    assert create("in:devices tags.role:database").valid?
  end

  test "thresholds require non-empty string keys and string values compatible with protobuf" do
    valid = %{"cpu_warning" => "75", "memory_critical" => "95"}
    created = create_attrs(%{thresholds: valid})
    assert created.valid?
    assert is_binary(Monitoring.SysmonConfig.encode(%Monitoring.SysmonConfig{thresholds: valid}))

    profile = %SysmonProfile{name: "Test profile", thresholds: valid}
    assert change(profile, %{thresholds: %{}}).valid?
    assert change(profile, %{enabled: false}).valid?

    for bad <- [
          %{"cpu_warning" => 80},
          %{"cpu_warning" => %{"value" => "80"}},
          %{"cpu_warning" => nil},
          %{"cpu_warning" => ["80"]},
          %{"cpu_warning" => true},
          %{cpu_warning: "80"},
          %{"" => "80"},
          %{"  " => "80"}
        ] do
      for changeset <- [create_attrs(%{thresholds: bad}), change(profile, %{thresholds: bad})] do
        refute changeset.valid?, inspect(bad)
        assert Enum.any?(changeset.errors, &match?(%{field: :thresholds}, &1)), inspect(bad)
      end
    end
  end

  test "the process limit must fit the signed 32-bit configuration field before persistence" do
    profile = %SysmonProfile{name: "Test profile"}

    for value <- [0, 2_147_483_647] do
      assert create_attrs(%{process_limit: value}).valid?
      assert change(profile, %{process_limit: value}).valid?
    end

    for bad <- [-1, 2_147_483_648] do
      for changeset <- [
            create_attrs(%{process_limit: bad}),
            change(profile, %{process_limit: bad})
          ] do
        refute changeset.valid?
        assert Enum.any?(changeset.errors, &match?(%{field: :process_limit}, &1))
      end
    end
  end

  test "priority enforces the 0..100 range on create and update" do
    profile = %SysmonProfile{name: "Test profile", priority: 10}

    for valid <- [0, 50, 100] do
      assert create_attrs(%{priority: valid}).valid?, inspect(valid)
      assert change(profile, %{priority: valid}).valid?, inspect(valid)
    end

    for bad <- [-1, 101, 10_000] do
      for changeset <- [create_attrs(%{priority: bad}), change(profile, %{priority: bad})] do
        refute changeset.valid?, inspect(bad)
        assert Enum.any?(changeset.errors, &match?(%{field: :priority}, &1)), inspect(bad)
      end
    end
  end

  defp create(query) do
    create_attrs(%{target_query: query})
  end

  defp create_attrs(attrs) do
    Changeset.for_create(SysmonProfile, :create, Map.merge(%{name: "Test profile"}, attrs),
      actor: SystemActor.system(:test)
    )
  end

  defp change(profile, params) do
    Changeset.for_update(profile, :update, params, actor: SystemActor.system(:test))
  end
end

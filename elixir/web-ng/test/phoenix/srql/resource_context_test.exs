defmodule ServiceRadarWebNG.SRQL.ResourceContextTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.SRQL.FleetQuery
  alias ServiceRadarWebNG.SRQL.ResourceContext

  @moduletag :db_free
  @permissions ~w(devices.view observability.events.view observability.logs.view observability.alerts.view)
  @uid "sr:92ac758e-5866-41eb-a9e4-72a86f91f484"
  @other "sr:69eb496f-8e8e-44d5-adf5-95fa3e920bab"
  @id "63faecdf-caf7-43f1-b070-c95444235975"
  @second "b031413f-c549-4b98-ae30-3d731c1de2cd"
  @at "2025-05-12T05:10:31.005321Z"
  @device %{
    "uid" => @uid,
    "is_active" => true,
    "last_seen_time" => @at,
    "is_available" => true,
    "availability_state" => "unavailable",
    "availability_changed_at" => @at,
    "availability_conflict" => false
  }

  defp plan(entity, grants \\ @permissions) do
    assert {:ok, translation} =
             "in:#{entity} context:resource limit:20"
             |> ServiceRadarSRQL.Native.translate(nil, nil, nil, nil)
             |> SRQL.decode_translation()

    Map.merge(translation, %{
      "_scope" => %Scope{permissions: MapSet.new(grants)},
      "_deadline" => :infinity
    })
  end

  # Without a time limit of its own, so that a busy machine cannot turn a result into a deadline.
  defp execute(request, source, query, budget_ms \\ :infinity),
    do: ResourceContext.execute(request, source, query, &FleetQuery.assignments/2, budget_ms)

  defp source(rows) do
    fn translation ->
      refute Map.has_key?(translation, "read_model")
      assert byte_size(translation["sql"]) > 0

      {:ok,
       %{
         "results" => rows,
         "pagination" => %{"next_cursor" => "next"},
         "viz" => %{"kind" => "table"},
         "schema" => %{"columns" => ["id"]}
       }}
    end
  end

  defp reader(responses) do
    parent = self()

    fn statement, opts ->
      send(parent, {:read, statement, opts})
      {rows, cursor} = Map.fetch!(responses, hd(String.split(statement)))
      {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => cursor}}}
    end
  end

  test "one lookup per family preserves page order and links even without a subject" do
    rows = [
      %{"id" => @id, "time" => @at, "device" => %{"uid" => @uid}},
      %{"id" => @second, "resource_context" => %{"subject" => @uid}}
    ]

    alert = %{"id" => @id, "event_id" => @second, "triggered_at" => @at, "device_uid" => @other}

    query =
      reader(%{
        "in:devices" => {[@device], nil},
        "in:alerts" => {[alert], nil},
        "in:device_availability_history" => {[], nil},
        "in:anomaly_episodes" => {[], nil}
      })

    translation = plan("events")
    scope = translation["_scope"]
    assert {:ok, page} = execute(translation, source(rows), query)

    assert %{
             "pagination" => %{"next_cursor" => "next"},
             "schema" => %{"columns" => ["id", "resource_context"]},
             "viz" => %{"kind" => "table"},
             "results" => [%{"id" => @id, "resource_context" => first}, %{"id" => @second, "resource_context" => second}]
           } = page

    assert %{
             "basis" => "direct_device",
             "source_at" => @at,
             "subject" => %{"uid" => @uid, "available" => false, "observed_at" => @at}
           } = first

    assert %{"resolution" => "unresolved", "source_links" => %{"alerts" => %{"items" => [%{"id" => @id}]}}} = second
    refute Map.has_key?(second, "subject")
    refute Map.has_key?(second, "identity_observations")
    assert_received {:read, "in:devices " <> _, %{scope: ^scope}}
    assert_received {:read, "in:alerts event_id:" <> _, %{scope: ^scope}}
    assert_received {:read, "in:alerts device_uid:" <> _, %{scope: ^scope}}
    assert_received {:read, "in:device_availability_history " <> _, %{scope: ^scope}}
    assert_received {:read, "in:anomaly_episodes " <> _, %{scope: ^scope}}
    assert first["evidence"]["alerts"]["reasons"] == ["window_clipped"]
    refute Map.has_key?(second, "evidence")
    refute_received {:read, _, _}
  end

  test "availability is reported only for a decided canonical state" do
    rows = [%{"device_uid" => @uid}]

    for {state, conflict, expected} <- [
          {"available", false, true},
          {"unavailable", false, false},
          {"unknown", false, nil},
          {"available", true, nil}
        ] do
      device =
        Map.merge(@device, %{"availability_state" => state, "availability_conflict" => conflict, "is_available" => true})

      query = reader(%{"in:devices" => {[device], nil}})

      assert {:ok, %{"results" => [%{"resource_context" => %{"subject" => subject}}]}} =
               execute(plan("events"), source(rows), query)

      assert subject["uid"] == @uid
      assert subject["available"] == expected
      assert Map.has_key?(subject, "observed_at") == not is_nil(expected)
      assert_received {:read, "in:devices " <> _, _}
    end
  end

  test "rechecks both permissions before reading and propagates source errors" do
    for revoked <- ~w(devices.view observability.events.view) do
      request = Map.put(plan("events", @permissions -- [revoked]), "_query", "in:events context:resource")
      assert {:error, :forbidden} = execute(request, fn _ -> flunk() end, reader(%{}))
    end

    assert {:error, :source_failed} =
             execute(plan("logs"), fn _ -> {:error, :source_failed} end, reader(%{}))

    refute_received {:read, _, _}
  end

  test "conflicts and guest targets never resolve to a collector" do
    rows = [
      %{"device_uid" => @uid, "device" => %{"uid" => @other}},
      %{"device_uid" => @uid, "metadata" => %{"guest_id" => 12}}
    ]

    assert {:ok,
            %{
              "results" => [
                %{"resource_context" => %{"reason" => "conflicting_references"}},
                %{"resource_context" => %{"reason" => "unsupported_reference"}}
              ]
            }} = execute(plan("events"), source(rows), reader(%{}))

    refute_received {:read, _, _}
  end

  test "only authorized linked events can supply a missing alert subject" do
    rows = source([%{"event_id" => @id}])
    query = reader(%{"in:events" => {[%{"id" => @id, "device_uid" => @uid}], nil}, "in:devices" => {[@device], nil}})

    assert {:ok, %{"results" => [%{"resource_context" => %{"resolution" => "unresolved"}}]}} =
             execute(plan("alerts", @permissions -- ["observability.events.view"]), rows, query)

    refute_received {:read, _, _}

    assert {:ok, %{"results" => [%{"resource_context" => %{"subject" => %{"uid" => @uid}}}]}} =
             execute(plan("alerts"), rows, query)

    assert_received {:read, statement, _}
    assert [_, lower, upper] = Regex.run(~r/\Ain:events id:\(#{@id}\) time:\[(\S+),(\S+)\] limit:200\z/, statement)
    assert {:ok, lower, 0} = DateTime.from_iso8601(lower)
    assert {:ok, upper, 0} = DateTime.from_iso8601(upper)
    assert DateTime.diff(upper, lower) == 86_400
    assert upper.microsecond == {0, 0}
    assert DateTime.diff(DateTime.utc_now(), upper) in 0..5
    assert_received {:read, "in:devices " <> _, _}
    refute_received {:read, _, _}
  end

  test "deduplicates log references and declines partial or ambiguous inventory" do
    rows = source(List.duplicate(%{"resource_attributes" => Jason.encode!(%{"device_uid" => @uid})}, 20))

    for {response, reason} <- [
          {{[@device], "more"}, "truncated_inventory"},
          {{[@device, @device], nil}, "multiple_matches"},
          {{[@device], nil}, nil}
        ] do
      assert {:ok, %{"results" => results}} =
               execute(plan("logs"), rows, reader(%{"in:devices" => response}))

      assert length(results) == 20
      assert Enum.all?(results, &(&1["resource_context"]["reason"] == reason))
      assert byte_size(Jason.encode!(Enum.map(results, & &1["resource_context"]))) <= 65_536
      assert_received {:read, statement, _}
      assert statement == "in:devices uid:(#{@uid}) limit:200"
      refute_received {:read, _, _}
    end
  end

  test "established structured device keys resolve alone and conflict with each other" do
    standalone = %{
      "logs" => [
        %{"resource_attributes" => %{"serviceradar.device_uid" => @uid}},
        %{"resource_attributes" => Jason.encode!(%{"serviceradar" => %{"device" => %{"uid" => @uid}}})},
        %{"attributes" => %{"service_radar" => %{"device_uid" => @uid}}, "resource_attributes" => %{"id" => @id}}
      ],
      "events" => [
        %{"unmapped" => %{"device_uid" => @uid}},
        %{"metadata" => %{"serviceradar" => %{"device_uid" => @uid}}},
        %{"metadata" => %{"serviceradar" => %{"device" => %{"uid" => @uid}}}, "unmapped" => %{"uid" => @other}}
      ]
    }

    for {entity, rows} <- standalone do
      query = reader(%{"in:devices" => {[@device], nil}, "in:alerts" => {[], nil}})
      assert {:ok, %{"results" => results}} = execute(plan(entity), source(rows), query)
      assert Enum.map(results, & &1["resource_context"]["subject"]["uid"]) == [@uid, @uid, @uid]
      assert_received {:read, "in:devices uid:(" <> _ = statement, _}
      refute statement =~ @other
    end

    conflicts = %{
      "logs" => [
        %{"resource_attributes" => %{"serviceradar.device_uid" => @uid}, "attributes" => %{"device_uid" => @other}},
        %{"resource_attributes" => %{"serviceradar" => %{"device" => %{"uid" => @other}}, "device_id" => @uid}}
      ],
      "events" => [
        %{"unmapped" => %{"device_uid" => @other}, "device" => %{"uid" => @uid}},
        %{"metadata" => %{"serviceradar" => %{"device_uid" => @other}, "service_radar" => %{"device_uid" => @uid}}},
        %{"device" => %{"uid" => @uid}, "unmapped" => %{"device_id" => @other}}
      ]
    }

    for {entity, rows} <- conflicts do
      assert {:ok, %{"results" => results}} = execute(plan(entity), source(rows), reader(%{}))

      assert Enum.map(results, & &1["resource_context"]["reason"]) ==
               List.duplicate("conflicting_references", length(rows))

      refute_received {:read, "in:devices " <> _, _}
    end
  end

  test "serialized strings nested inside a typed document are not identity documents" do
    rows = [
      %{"attributes" => %{"serviceradar" => Jason.encode!(%{"device_uid" => @uid})}},
      %{"resource_attributes" => %{"service_radar" => Jason.encode!(%{"device" => %{"uid" => @uid}})}}
    ]

    assert {:ok, %{"results" => results}} = execute(plan("logs"), source(rows), reader(%{}))
    assert Enum.map(results, & &1["resource_context"]["reason"]) == ["missing_reference", "missing_reference"]
    refute_received {:read, _, _}
  end

  test "a guest marker beside a nested collector reference never resolves the collector" do
    guests = %{
      "logs" => [
        %{"resource_attributes" => %{"serviceradar" => %{"device_uid" => @uid, "guest_id" => 12}}},
        %{"attributes" => Jason.encode!(%{"serviceradar" => %{"device" => %{"uid" => @uid, "vmid" => 101}}})}
      ],
      "events" => [
        %{"metadata" => %{"serviceradar" => %{"device_uid" => @uid, "guest_id" => 12}}},
        %{"device" => %{"uid" => @uid, "virtual_machine_id" => "vm-01"}},
        %{"unmapped" => %{"service_radar" => %{"device" => %{"uid" => @uid, "guest_type" => "qemu"}}}}
      ]
    }

    for {entity, rows} <- guests do
      assert {:ok, %{"results" => results}} = execute(plan(entity), source(rows), reader(%{}))

      assert Enum.map(results, & &1["resource_context"]["reason"]) ==
               List.duplicate("unsupported_reference", length(rows))

      refute Enum.any?(results, &Map.has_key?(&1["resource_context"], "subject"))
      refute_received {:read, "in:devices " <> _, _}
    end

    linked = %{"id" => @id, "metadata" => %{"serviceradar" => %{"device_uid" => @uid, "guest_id" => 12}}}
    query = reader(%{"in:events" => {[linked], nil}})

    assert {:ok, %{"results" => [%{"resource_context" => context}]}} =
             execute(plan("alerts"), source([%{"event_id" => @id}]), query)

    assert context["reason"] == "unsupported_reference"
    refute Map.has_key?(context, "subject")
    assert_received {:read, "in:events " <> _, _}
    refute_received {:read, "in:devices " <> _, _}
  end

  test "internal inventory filter is executable and binds both identifiers" do
    assert {:ok, plan} =
             "in:devices uid:(#{@uid},#{@other}) limit:200"
             |> ServiceRadarSRQL.Native.translate(nil, nil, nil, nil)
             |> SRQL.decode_translation()

    assert plan["sql"] != ""
    for uid <- [@uid, @other], do: assert(Jason.encode!(plan["params"]) =~ uid)
  end

  test "unknown projection versions never reach the backend" do
    request = put_in(plan("logs"), ["read_model", "version"], 2)
    assert {:error, :unsupported_read_model} = execute(request, fn _ -> flunk() end, reader(%{}))
  end

  test "both families share the original deadline" do
    request = Map.put(plan("events"), "_deadline", System.monotonic_time(:millisecond) - 1)

    assert {:ok, %{"results" => [%{"resource_context" => ctx}]}} =
             execute(request, source([%{"id" => @id, "device_uid" => @uid}]), reader(%{}))

    assert ctx["reason"] == "deadline"
    assert ctx["source_links"]["alerts"]["reasons"] == ["deadline"]
    refute_received {:read, _, _}
  end

  test "supplemental reads carry the page deadline and an expired one never reaches the database" do
    query = reader(%{"in:devices" => {[@device], nil}, "in:alerts" => {[], nil}})
    source = source([%{"id" => @id, "device_uid" => @uid}])
    earlier = System.monotonic_time(:millisecond) + to_timeout(hour: 1)

    # The page ends with its query, or with its own budget when that is sooner.
    assert {:ok, _} = execute(Map.put(plan("events"), "_deadline", earlier), source, query, to_timeout(hour: 2))
    assert_received {:read, "in:devices " <> _, %{deadline: ^earlier}}
    assert_received {:read, "in:alerts " <> _, %{deadline: ^earlier}}

    assert {:ok, _} = execute(plan("events"), source, query, to_timeout(hour: 1))
    assert_received {:read, "in:devices " <> _, %{deadline: budget}}
    assert_received {:read, "in:alerts " <> _, %{deadline: ^budget}}
    assert budget in earlier..(System.monotonic_time(:millisecond) + to_timeout(hour: 1))

    scope = %Scope{permissions: MapSet.new(@permissions)}
    expired = System.monotonic_time(:millisecond) - 1

    assert {:error, :deadline} =
             SRQL.query("in:devices uid:(#{@uid}) limit:200", %{scope: scope, limit: 200, deadline: expired})
  end

  test "an alert grouped by a guest target never binds its collector or follows its event" do
    guest = %{"condition_key" => "proxmox:guest:101"}

    rows = [
      %{"device_uid" => @uid, "metadata" => %{"incident_group_values" => guest}},
      %{"event_id" => @id, "metadata" => %{"incident_diagnostics" => %{"group_values" => guest}}},
      %{"device_uid" => @uid, "event_id" => @id, "metadata" => Jason.encode!(%{"incident_group_values" => guest})}
    ]

    assert {:ok, %{"results" => results}} = execute(plan("alerts"), source(rows), reader(%{}))
    assert Enum.map(results, & &1["resource_context"]["reason"]) == List.duplicate("unsupported_reference", 3)
    refute Enum.any?(results, &Map.has_key?(&1["resource_context"], "subject"))
    refute_received {:read, _, _}
  end

  test "each backend keeps the source cursor and requires fresh grants on continuation" do
    for mode <- [nil, "starrocks"] do
      translate = fn query, cursor ->
        assert {:ok, plan} =
                 query
                 |> ServiceRadarSRQL.Native.translate(2, cursor, nil, mode)
                 |> SRQL.decode_translation()

        Map.merge(plan, %{
          "_scope" => %Scope{permissions: MapSet.new(@permissions)},
          "_deadline" => :infinity
        })
      end

      plain_query = "in:logs time:[2025-01-01T00:00:00Z,2025-01-02T00:00:00Z] limit:2"
      context_query = "in:logs context:resource time:[2025-01-01T00:00:00Z,2025-01-02T00:00:00Z] limit:2"

      plain_first = translate.(plain_query, nil)
      cursor = plain_first["pagination"]["next_cursor"]
      assert is_binary(cursor)
      plain_second = translate.(plain_query, cursor)
      refute Map.take(plain_first, ["sql", "params"]) == Map.take(plain_second, ["sql", "params"])

      first = translate.(context_query, nil)
      second = translate.(context_query, first["pagination"]["next_cursor"])

      for {plan, plain} <- [{first, plain_first}, {second, plain_second}] do
        pagination = plain["pagination"]
        assert plan["pagination"] == pagination

        read = fn raw ->
          assert raw["sql"] == plain["sql"]
          assert raw["params"] == plain["params"]
          assert raw["pagination"] == pagination
          {:ok, %{"results" => [%{}, %{}], "schema" => %{"columns" => []}, "pagination" => pagination}}
        end

        assert {:ok, %{"pagination" => ^pagination}} = execute(plan, read, reader(%{}))
      end

      for permission <- ~w(devices.view observability.logs.view) do
        revoked = put_in(second, ["_scope"], %Scope{permissions: MapSet.delete(MapSet.new(@permissions), permission)})

        assert {:error, :forbidden} =
                 execute(revoked, fn _ -> flunk("read source after revocation") end, reader(%{}))
      end

      refute_received {:read, _, _}
    end
  end
end

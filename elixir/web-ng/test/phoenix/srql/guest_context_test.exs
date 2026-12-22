defmodule ServiceRadarWebNG.SRQL.GuestContextTest do
  @behaviour ServiceRadarWebNG.SRQLBehaviour

  # The MCP acceptance test installs the SRQL module for the duration of the test.
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest

  alias Ash.Filter.Runtime
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Mcp.Runner
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.SRQL.FleetQuery
  alias ServiceRadarWebNG.SRQL.ResourceContext
  alias ServiceRadarWebNGWeb.Observability.ResourceDetail

  @moduletag :db_free
  @target "sr:51b61d9a-76fd-4723-8848-9c57d9a127d0"
  @peer "sr:5142199c-f097-4289-adcc-ed8adf8700e3"
  @guest "sr:4d8bc256-25bd-4706-8a34-78a890ac1758"
  @cluster "91895095-52f1-483a-9fc9-7ba1a19fae33"
  @host_id "1cba27d0-06c8-4623-bae5-f4cd48b7a4a6"
  @peer_id "31c387ac-6744-4227-b92e-fc967c4784ec"
  @key "proxmox:guest_disk:#{@target}:qemu:73"
  @event %{
    "metadata" => %{
      "service_radar" => %{
        "plugin_id" => "proxmox-inventory",
        "agent_id" => "agent-a",
        "partition_id" => "partition-a",
        "source_type" => "proxmox-inventory",
        "signal_schema" => %{"producer_id" => "proxmox-inventory"}
      }
    },
    "unmapped" => %{"condition_key" => @key}
  }
  @assignment "6a0f1c52-93d4-4d1e-8b77-2f5c0e9ab314"
  @owner %{id: @assignment, plugin_id: "proxmox-inventory", agent_uid: "agent-a", partition_id: "partition-a"}

  defp at(age), do: DateTime.utc_now() |> DateTime.shift(second: -age) |> SRQL.encode_result_value()

  setup do
    base = %{
      "provider" => "proxmox",
      "identity_state" => "authoritative",
      "controller_id" => Ecto.UUID.generate(),
      "integration_id" => Ecto.UUID.generate(),
      "observed_at" => at(10)
    }

    host = Map.merge(base, %{"id" => @host_id, "cluster_id" => @cluster, "device_uid" => @target})
    peer = %{host | "id" => @peer_id, "device_uid" => @peer}

    guest =
      Map.merge(base, %{
        "id" => Ecto.UUID.generate(),
        "host_id" => @peer_id,
        "guest_type" => "vm",
        "vmid" => 73,
        "device_uid" => @guest,
        "runtime_state" => "running",
        "observed_at" => at(20)
      })

    devices =
      for uid <- [@target, @guest],
          do: %{
            "uid" => uid,
            "last_seen_time" => at(2),
            "is_active" => true,
            "availability_state" => if(uid == @target, do: "available", else: "unavailable"),
            "availability_changed_at" => at(4),
            "availability_conflict" => false
          }

    {:ok, host: host, peer: peer, guest: guest, devices: devices}
  end

  defp stamped(event \\ @event, changes) do
    update_in(event, ["metadata", "service_radar"], &Map.merge(&1, changes))
  end

  defp project(data, events \\ [@event]) do
    permissions = Map.get(data, :permissions, ~w(devices.view observability.events.view))
    scope = %Scope{permissions: MapSet.new(permissions)}

    assert {:ok, response} = execute(data, events, "in:events context:resource limit:20", scope)
    Enum.map(response["results"], & &1["resource_context"])
  end

  defp execute(data, events, statement, scope) do
    parent = self()

    query = fn stmt, opts ->
      send(parent, {:query, stmt, opts})

      rows =
        cond do
          String.starts_with?(stmt, "in:alerts event_id:") ->
            data.links

          String.starts_with?(stmt, "in:alerts device_uid:") ->
            data.alerts

          String.starts_with?(stmt, "in:anomaly_episodes ") ->
            data.episodes

          String.starts_with?(stmt, "in:device_availability_history ") ->
            data.probes

          String.starts_with?(stmt, "in:devices ") ->
            data.devices

          String.starts_with?(stmt, "in:virtualization_hosts cluster_id") ->
            Map.get(data, :members, [data.host, data.peer])

          String.starts_with?(stmt, "in:virtualization_hosts device_uid:(#{@target}") ->
            Map.get(data, :anchors, [data.host])

          String.starts_with?(stmt, "in:virtualization_hosts device_uid:") ->
            Map.get(data, :aliases, [])

          String.starts_with?(stmt, "in:virtualization_guests vmid:") ->
            Map.get(data, :matches, [data.guest])

          String.starts_with?(stmt, "in:virtualization_guests host_id:") ->
            Map.get(data, :offline, [])

          String.starts_with?(stmt, "in:virtualization_guests device_uid:") ->
            Map.get(data, :owners, [data.guest])
        end

      cursor = if rows == :truncated, do: "more"
      {:ok, %{"results" => if(cursor, do: [], else: rows), "pagination" => %{"next_cursor" => cursor}}}
    end

    assignments = fn ids, opts ->
      send(parent, {:assignments, ids, opts})
      Map.get(data, :assignments, {:ok, [@owner]})
    end

    assert {:ok, plan} =
             statement
             |> ServiceRadarSRQL.Native.translate(nil, nil, nil, nil)
             |> SRQL.decode_translation()

    source = fn source_plan ->
      send(parent, {:source, source_plan["sql"], source_plan["params"]})
      {:ok, %{"results" => events, "schema" => %{"columns" => ["metadata", "unmapped"]}}}
    end

    if plan["read_model"] do
      request = Map.merge(plan, %{"_scope" => scope, "_deadline" => System.monotonic_time(:millisecond) + 3000})
      ResourceContext.execute(request, source, query, Map.get(data, :reader, assignments))
    else
      source.(plan)
    end
  end

  @impl true
  def query_request(%{"query" => statement, "scope" => scope}) do
    {data, event} = Process.get(__MODULE__)
    execute(data, [event], statement, scope)
  end

  test "detail and execute_srql agree on the guest across hosts without changing the source", data do
    previous = Application.fetch_env(:serviceradar_web_ng, :srql_module)

    on_exit(fn ->
      case previous do
        {:ok, module} -> Application.put_env(:serviceradar_web_ng, :srql_module, module)
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)

    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__)
    scope = %Scope{permissions: MapSet.new(~w(devices.view observability.events.view))}
    event = Map.merge(@event, %{"id" => Ecto.UUID.generate(), "time" => at(90)})
    Process.put(__MODULE__, {Map.merge(data, %{probes: [], episodes: []}), event})
    plain = ~s(in:events id:"#{event["id"]}" time:[#{at(180)},#{at(1)}] limit:1)
    mcp = fn q -> Runner.execute_srql(%{arguments: %{query: q}}, %{context: %{scope: scope}}) end

    assert {:ok, %{"results" => [^event]}} = mcp.(plain)
    assert_received {:source, sql, params}
    refute_received {:query, _, _}
    refute_received {:assignments, _, _}

    read = fn q, %{scope: ^scope} -> query_request(%{"query" => q, "scope" => scope}) end
    assert {{:ok, %{"results" => [^event]}}, ui} = ResourceDetail.read("events", plain, scope, read)
    assert_page_reads(sql, params, scope)

    assert {:ok, %{"results" => [row]}} = mcp.(plain <> " context:resource")
    assert_page_reads(sql, params, scope)
    {context, original} = Map.pop(row, "resource_context")
    assert original == event

    for result <- [context, ui] do
      assert %{
               "basis" => "cluster_guest",
               "collection_target" => %{"uid" => @target},
               "resident_host" => %{"uid" => @peer},
               "subject" => %{"uid" => @guest, "available" => false}
             } = result

      assert %{
               "transitions" => %{"coverage" => "complete", "items" => []},
               "anomaly_episodes" => %{"coverage" => "complete", "items" => []}
             } = result["evidence"]
    end

    html = render_component(&ResourceDetail.panel/1, context: ui, timezone: "UTC")

    for {label, uid} <- [{"Current guest", @guest}, {"Collection target", @target}, {"Current host", @peer}] do
      assert html =~ ~r/#{label}<\/span>\s*<a[^>]+href="\/devices\/#{Regex.escape(URI.encode_www_form(uid))}"/
    end

    other = %{
      data.guest
      | "host_id" => @host_id,
        "id" => Ecto.UUID.generate(),
        "device_uid" => "sr:" <> Ecto.UUID.generate()
    }

    Process.put(__MODULE__, {Map.put(data, :matches, [data.guest, other]), event})
    assert {{:ok, %{"results" => [^event]}}, ambiguous} = ResourceDetail.read("events", plain, scope, read)
    assert_guest_lookup(drain_queries(scope))
    assert {:ok, %{"results" => [%{"resource_context" => collision}]}} = mcp.(plain <> " context:resource")
    assert_guest_lookup(drain_queries(scope))

    for result <- [ambiguous, collision] do
      assert %{"resolution" => "ambiguous", "reason" => "multiple_matches"} = result
      refute Map.has_key?(result, "subject")
      refute Map.has_key?(result, "evidence")
    end

    assert render_component(&ResourceDetail.panel/1, context: ambiguous, timezone: "UTC") =~ "Conflicting matches"
  end

  defp assert_page_reads(sql, params, scope) do
    assert_received {:source, ^sql, ^params}

    queries =
      for _ <- 1..8 do
        assert_received {:query, "in:" <> _ = statement, %{scope: ^scope}}
        statement
      end

    assert_guest_lookup(queries)
    refute_received {:source, _, _}
    refute_received {:query, _, _}
    refute_received {:assignments, _, _}
  end

  defp assert_guest_lookup(queries) do
    assert [lookup] = Enum.filter(queries, &String.starts_with?(&1, "in:virtualization_guests vmid:"))
    assert [_, "73"] = Regex.run(~r/ vmid:\(([^)]*)\)/, lookup)
    assert [_, hosts] = Regex.run(~r/ host_id:\(([^)]*)\)/, lookup)
    assert Enum.sort(String.split(hosts, ",")) == Enum.sort([@host_id, @peer_id])
  end

  defp drain_queries(scope) do
    receive do
      {:query, statement, %{scope: ^scope}} -> [statement | drain_queries(scope)]
    after
      0 -> []
    end
  end

  test "one page of repeated signals resolves a peer and uses only guest availability", data do
    contexts = project(data, List.duplicate(@event, 20))
    assert length(contexts) == 20

    assert [
             %{
               "resolution" => "resolved",
               "basis" => "cluster_guest",
               "collection_target" => %{"uid" => @target},
               "resident_host" => %{"uid" => @peer},
               "subject" => %{"kind" => "vm", "uid" => @guest, "runtime" => "running", "available" => false}
             } = ctx
           ] = Enum.uniq(contexts)

    assert ctx["identity_observed_at"] == data.guest["observed_at"]

    for _ <- 1..6 do
      assert_received {:query, statement, %{limit: limit, scope: %Scope{}, deadline: _}}

      assert {:ok, %{"pagination" => %{"limit" => ^limit}, "sql" => sql}} =
               statement |> ServiceRadarSRQL.Native.translate(limit, nil, nil, nil) |> SRQL.decode_translation()

      assert sql != ""
    end

    refute_received {:query, _, _}
  end

  test "placement retains the oldest host observation and distinct contact times", d do
    old = at(90)
    recent = at(15)
    [target, guest] = d.devices
    devices = [%{target | "last_seen_time" => at(5)}, %{guest | "last_seen_time" => at(8)}]

    for {initial, refreshed, peer} <- [{old, recent, recent}, {recent, old, recent}, {recent, recent, old}] do
      host = %{d.host | "observed_at" => initial}
      members = [%{d.host | "observed_at" => refreshed}, %{d.peer | "observed_at" => peer}]
      assert [ctx] = project(Map.merge(d, %{host: host, members: members, devices: devices}))
      assert ctx["identity_observed_at"] == old

      assert ctx["identity_observations"] == %{
               "host_inventory_at" => old,
               "guest_inventory_at" => d.guest["observed_at"],
               "collection_target_last_seen_at" => hd(devices)["last_seen_time"],
               "subject_last_seen_at" => List.last(devices)["last_seen_time"]
             }
    end
  end

  test "standalone host uses only its own VM number", data do
    host = Map.put(data.host, "cluster_id", nil)
    guest = %{data.guest | "host_id" => @host_id, "runtime_state" => "unknown"}

    assert [%{"basis" => "host_guest", "resident_host" => %{"uid" => @target}} = ctx] =
             project(%{data | host: host, guest: guest})

    assert ctx["identity_observations"]["host_inventory_at"] == host["observed_at"]
    assert ctx["identity_observations"]["guest_inventory_at"] == guest["observed_at"]
    refute Map.has_key?(ctx["subject"], "runtime")
    refute_received {:query, "in:virtualization_hosts cluster_id:" <> _, _}
  end

  test "a repeated number in two clusters stays scoped and an incomplete cluster leaves standalone guests usable", d do
    second = "sr:" <> Ecto.UUID.generate()
    uid = "sr:" <> Ecto.UUID.generate()
    host = %{d.host | "id" => Ecto.UUID.generate(), "device_uid" => second, "cluster_id" => Ecto.UUID.generate()}

    guest = %{
      d.guest
      | "id" => Ecto.UUID.generate(),
        "device_uid" => uid,
        "host_id" => host["id"],
        "guest_type" => "container"
    }

    event = put_in(@event, ["unmapped", "condition_key"], "proxmox:guest_cpu:#{second}:lxc:73")
    devices = d.devices ++ Enum.map([second, uid], &%{"uid" => &1, "last_seen_time" => at(2), "is_active" => true})

    data =
      Map.merge(d, %{
        anchors: [d.host, host],
        members: [host, d.host, d.peer],
        matches: [d.guest, guest],
        owners: [d.guest, guest],
        devices: devices
      })

    assert [%{"subject" => %{"uid" => @guest}}, %{"subject" => %{"uid" => ^uid, "kind" => "container"}}] =
             project(data, [@event, event])

    standalone = %{host | "cluster_id" => nil}

    assert [%{"reason" => "truncated_inventory"}, %{"basis" => "host_guest", "subject" => %{"uid" => ^uid}}] =
             project(%{data | anchors: [d.host, standalone], members: :truncated, matches: [guest], owners: [guest]}, [
               @event,
               event
             ])
  end

  test "untrusted or conflicting guest references never select the named host", data do
    keyed = &put_in(@event, ["unmapped", "condition_key"], &1)

    for {event, resolution, reason} <- [
          {Map.delete(@event, "metadata"), "unresolved", "unsupported_reference"},
          {Map.put(@event, "device_uid", @peer), "ambiguous", "conflicting_references"},
          {put_in(@event, ["unmapped", "vmid"], 78), "ambiguous", "conflicting_references"},
          {put_in(@event, ["unmapped", "guest_type"], "lxc"), "ambiguous", "conflicting_references"},
          {keyed.("proxmox:guest_cpu:alias:qemu:73"), "unresolved", "invalid_reference"},
          {keyed.("proxmox:guest_cpu:sr:not-a-uuid:qemu:73"), "unresolved", "invalid_reference"},
          {keyed.("proxmox:guest_cpu:#{@target}:qemu:0"), "unresolved", "invalid_reference"}
        ] do
      assert [%{"resolution" => ^resolution, "reason" => ^reason} = context] = project(data, [event])
      refute Map.has_key?(context, "subject")
    end

    refute_received {:query, _, _}
  end

  test "a declared source without one matching host-stamped plugin never selects a guest", d do
    d = Map.put(d, :permissions, ~w(devices.view observability.events.view plugins.view))
    {_, undeclared} = pop_in(@event, ["metadata", "service_radar", "plugin_id"])

    events = [
      undeclared,
      stamped(undeclared, %{"addon_id" => "proxmox-inventory"}),
      stamped(%{"addon_id" => "proxmox-inventory"}),
      stamped(%{"plugin_id" => "example-check"}),
      stamped(%{"plugin_id" => String.upcase(@assignment)}),
      stamped(%{"plugin_id" => @assignment, "agent_id" => nil}),
      stamped(%{"plugin_id" => @assignment, "partition_id" => ""}),
      stamped(%{"source_type" => "example-check"}),
      stamped(%{"source_type" => nil, "signal_schema" => nil})
    ]

    for context <- project(d, events) do
      assert %{"resolution" => "unresolved", "reason" => "unsupported_reference"} = context
      refute Map.has_key?(context, "collection_target")
    end

    refute_received {:query, _, _}
    refute_received {:assignments, _, _}
  end

  test "one exact read confirms every assignment on the page", d do
    second = Ecto.UUID.generate()
    permissions = ~w(devices.view observability.events.view plugins.view)
    data = Map.merge(d, %{permissions: permissions, assignments: {:ok, [@owner, %{@owner | id: second}]}})
    events = for id <- [@assignment, second], _ <- 1..10, do: stamped(%{"plugin_id" => id})

    assert [%{"resolution" => "resolved", "subject" => %{"uid" => @guest}}] = data |> project(events) |> Enum.uniq()

    assert_received {:assignments, ids, %{scope: scope, deadline: deadline}}
    assert Enum.sort(ids) == Enum.sort([@assignment, second])
    assert scope.permissions == MapSet.new(permissions)
    assert_received {:query, "in:virtualization_hosts " <> _, %{deadline: ^deadline}}
    refute_received {:assignments, _, _}
    refute_received {:query, "in:plugin_fleet" <> _, _}
  end

  test "the assignment read filters exact IDs and selects only their identity" do
    records = for id <- [@assignment, Ecto.UUID.generate()], do: struct(PluginAssignment, %{@owner | id: id})
    query = FleetQuery.assignments_query([@assignment])

    assert {:ok, [%{id: @assignment}]} = Runtime.filter_matches(ServiceRadar.Plugins, records, query.filter)
    assert Enum.sort(query.select) == ~w(agent_uid id partition_id plugin_id)a
    assert_raise FunctionClauseError, fn -> FleetQuery.assignments_query(List.duplicate(@assignment, 21)) end
  end

  test "an assignment stays unresolved without plugin access and reads no inventory", d do
    assert [%{"resolution" => "unresolved", "reason" => "unsupported_reference"} = context] =
             project(Map.put(d, :reader, &FleetQuery.assignments/2), [stamped(%{"plugin_id" => @assignment})])

    refute Map.has_key?(context, "subject")
    refute Map.has_key?(context, "collection_target")
    refute_received {:query, _, _}
  end

  test "an assignment needs one row for the same plugin, agent and partition", d do
    for {result, reason} <- [
          {{:ok, [%{@owner | plugin_id: "example-check"}]}, "conflicting_references"},
          {{:ok, [%{@owner | agent_uid: "agent-b"}]}, "conflicting_references"},
          {{:ok, [%{@owner | partition_id: "partition-b"}]}, "conflicting_references"},
          {{:ok, [@owner, @owner]}, "multiple_matches"},
          {{:ok, [%{@owner | id: Ecto.UUID.generate()}]}, "no_match"},
          {{:ok, []}, "no_match"},
          {{:error, :forbidden}, "unsupported_reference"},
          {{:error, :deadline}, "deadline"},
          {{:error, :reader_error}, "inventory_unavailable"}
        ] do
      data = Map.put(d, :assignments, result)
      assert [%{"reason" => ^reason} = context] = project(data, [stamped(%{"plugin_id" => @assignment})])
      refute Map.has_key?(context, "subject")
      refute Map.has_key?(context, "collection_target")
      refute_received {:query, "in:virtualization" <> _, _}
    end
  end

  test "only unmapped, metadata and top-level condition keys select a guest", d do
    unkeyed = Map.put(@event, "unmapped", %{})

    for event <- [@event, put_in(unkeyed, ["metadata", "condition_key"], @key), Map.put(unkeyed, "condition_key", @key)] do
      assert [%{"resolution" => "resolved", "subject" => %{"uid" => @guest}}] = project(d, [event])
    end
  end

  test "nested condition keys never select a guest or its collector but still conflict", d do
    nested = fn event, key ->
      group = %{"device" => @target, "condition_key" => key}

      [
        Map.put(event, "device", %{"uid" => @target, "condition_key" => key}),
        Map.put(event, "observables", %{"device_uid" => @target, "condition_key" => key}),
        put_in(event, ["unmapped", "group_values"], group),
        put_in(event, ["metadata", "serviceradar"], %{"diagnostics" => %{"group_values" => group}}),
        put_in(event, ["metadata", "service_radar", "condition_key"], key)
      ]
    end

    only = nested.(Map.put(@event, "unmapped", %{}), @key)
    conflicts = nested.(@event, "proxmox:guest_disk:#{@target}:qemu:74")

    for {events, reason} <- [{only, "invalid_reference"}, {conflicts, "conflicting_references"}],
        context <- project(d, events) do
      assert context["reason"] == reason
      refute Map.has_key?(context, "subject")
      refute Map.has_key?(context, "collection_target")
    end

    refute_received {:query, _, _}
  end

  test "ownership, freshness, uniqueness and completeness precede subject binding", d do
    for {changes, reason} <- [
          {%{host: %{d.host | "observed_at" => at(301)}}, "expired_identity"},
          {%{peer: %{d.peer | "controller_id" => Ecto.UUID.generate()}}, "conflicting_references"},
          {%{guest: %{d.guest | "integration_id" => Ecto.UUID.generate()}}, "conflicting_references"},
          {%{guest: %{d.guest | "guest_type" => "container"}}, "conflicting_references"},
          {%{guest: %{d.guest | "device_uid" => @target}}, "shared_identity"},
          {%{aliases: [%{d.host | "device_uid" => @guest}]}, "shared_identity"},
          {%{owners: [d.guest, %{d.guest | "id" => Ecto.UUID.generate()}]}, "shared_identity"},
          {%{matches: [d.guest, %{d.guest | "host_id" => @host_id}]}, "multiple_matches"},
          {%{members: [d.peer]}, "truncated_inventory"},
          {%{members: :truncated}, "truncated_inventory"},
          {%{matches: :truncated}, "truncated_inventory"},
          {%{devices: [hd(d.devices)]}, "no_match"}
        ] do
      assert [%{"reason" => ^reason, "collection_target" => %{"uid" => @target}} = ctx] = project(Map.merge(d, changes))
      refute Map.has_key?(ctx, "subject")
      refute Map.has_key?(ctx, "identity_observations")
      refute Map.has_key?(ctx, "resident_host")
    end
  end

  test "a guest without a usable device is unresolved unless its ownership or type conflicts", d do
    for {changes, resolution, reason} <- [
          {%{"device_uid" => nil}, "unresolved", "no_match"},
          {%{"device_uid" => "sr:not-a-uuid"}, "unresolved", "invalid_reference"},
          {%{"device_uid" => nil, "guest_type" => "container"}, "ambiguous", "conflicting_references"},
          {%{"device_uid" => nil, "controller_id" => Ecto.UUID.generate()}, "ambiguous", "conflicting_references"}
        ] do
      assert [%{"resolution" => ^resolution, "reason" => ^reason, "collection_target" => %{"uid" => @target}} = context] =
               project(%{d | guest: Map.merge(d.guest, changes)})

      refute Map.has_key?(context, "subject")
      refute Map.has_key?(context, "resident_host")
    end
  end

  test "offline hosts need a complete empty guest read with or without a device", d do
    for uid <- [nil, "sr:" <> Ecto.UUID.generate()] do
      offline = Map.merge(d.peer, %{"id" => Ecto.UUID.generate(), "status" => "offline", "device_uid" => uid})
      assigned = %{d.guest | "host_id" => offline["id"]}
      data = Map.put(d, :members, [offline, d.host, d.peer])

      assert [%{"basis" => "cluster_guest", "resident_host" => %{"uid" => @peer}}] = project(data)
      assert [%{"reason" => "truncated_inventory"}] = project(Map.put(data, :offline, :truncated))
      assert [%{"reason" => "conflicting_references"}] = project(Map.put(data, :offline, [assigned]))
      assert [%{"reason" => "conflicting_references"}] = project(%{data | guest: assigned})
    end
  end

  test "an offline standalone collector cannot host its assigned guest", d do
    host = Map.merge(d.host, %{"cluster_id" => nil, "status" => "offline"})
    guest = %{d.guest | "host_id" => @host_id}

    assert [%{"reason" => "conflicting_references"} = ctx] =
             project(Map.merge(d, %{host: host, guest: guest, offline: [guest]}))

    refute Map.has_key?(ctx, "resident_host")
  end

  test "inventory timestamps without an offset are UTC and explicit offsets are preserved", d do
    naive = fn age -> age |> at() |> String.trim_trailing("Z") end
    offset = fn age -> String.trim_trailing(at(age - 7200), "Z") <> "+02:00" end

    for format <- [naive, offset] do
      observed = format.(20)

      data = %{
        d
        | host: %{d.host | "observed_at" => format.(10)},
          peer: %{d.peer | "observed_at" => format.(10)},
          guest: %{d.guest | "observed_at" => observed}
      }

      assert [%{"identity_observed_at" => identity, "subject" => %{"runtime_observed_at" => runtime}}] = project(data)
      assert identity == runtime
      assert {:ok, at, 0} = DateTime.from_iso8601(identity)
      assert DateTime.diff(DateTime.utc_now(), at) in 20..25

      for rejected <- [format.(301), format.(-60)] do
        assert [%{"reason" => "expired_identity"}] = project(%{data | guest: %{d.guest | "observed_at" => rejected}})
      end
    end

    for rejected <- ["2025-02-30T04:01:20", "invalid", nil] do
      assert [%{"reason" => "expired_identity"}] = project(%{d | guest: %{d.guest | "observed_at" => rejected}})
    end
  end

  test "known producer runtime states are reported and unknown states are omitted", d do
    for state <-
          ~w(running stopped paused io-error internal-error suspended guest-panicked watchdog inmigrate prelaunch) do
      assert [%{"subject" => %{"runtime" => ^state, "runtime_observed_at" => at}}] =
               project(%{d | guest: %{d.guest | "runtime_state" => state}})

      assert at == d.guest["observed_at"]
    end

    for state <- ["unknown", "unrecognized", nil] do
      assert [%{"resolution" => "resolved", "subject" => subject}] =
               project(%{d | guest: %{d.guest | "runtime_state" => state}})

      refute Map.has_key?(subject, "runtime")
      refute Map.has_key?(subject, "runtime_observed_at")
    end
  end

  test "identity time includes collector and guest devices without applying the inventory freshness bound", d do
    for uid <- [@target, @guest] do
      seen = at(600)
      devices = Enum.map(d.devices, &if(&1["uid"] == uid, do: %{&1 | "last_seen_time" => seen}, else: &1))

      assert [%{"resolution" => "resolved", "identity_observed_at" => ^seen}] = project(%{d | devices: devices})
    end
  end

  test "full pages shed references before identity and keep coverage for every family", data do
    now = DateTime.utc_now()
    time = fn seconds -> now |> DateTime.shift(second: seconds) |> SRQL.encode_result_value() end
    rows = for _ <- 1..20, do: Map.merge(@event, %{"id" => Ecto.UUID.generate(), "time" => time.(-4000)})

    alerts =
      for row <- rows,
          n <- 1..4,
          do: %{"id" => Ecto.UUID.generate(), "event_id" => row["id"], "triggered_at" => time.(-n)}

    episodes =
      for n <- 1..4, do: %{"episode_uid" => Ecto.UUID.generate(), "device_uid" => @guest, "last_seen_at" => time.(-n)}

    probes =
      for n <- 1..4,
          do: %{
            "device_uid" => @guest,
            "changed_at" => time.(-n),
            "to_state" => "available",
            "from_state" => "unknown",
            "authority_class" => "active_probe",
            "conflict" => false
          }

    options =
      Map.merge(data, %{
        permissions: ~w(devices.view observability.events.view observability.alerts.view),
        links: alerts,
        alerts:
          Enum.map(episodes, &%{"id" => &1["episode_uid"], "device_uid" => @guest, "triggered_at" => &1["last_seen_at"]}),
        episodes: episodes,
        probes: probes
      })

    contexts = project(options, rows)
    assert length(contexts) == 20
    assert byte_size(Jason.encode!(contexts)) <= 65_536

    for ctx <- contexts do
      assert ctx["subject"]["uid"] == @guest
      assert map_size(ctx["identity_observations"]) == 4
      families = Map.values(ctx["evidence"]) ++ [ctx["source_links"]["alerts"]]
      assert length(families) == 4
      assert Enum.any?(families, &("byte_limit" in &1["reasons"]))
      assert Enum.all?(families, &(&1["coverage"] in ~w(complete partial)))
    end
  end
end

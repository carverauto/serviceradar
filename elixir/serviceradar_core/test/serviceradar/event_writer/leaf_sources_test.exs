defmodule ServiceRadar.EventWriter.LeafSourcesTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerReconciler
  alias ServiceRadar.EventWriter.LeafSources
  alias ServiceRadar.EventWriter.StreamHealth

  @moduletag :db_free

  @site_a "00000000-0000-4000-8000-000000000a01"
  @site_b "00000000-0000-4000-8000-000000000b02"
  @api_a "$JS.edge_00000000000040008000000000000a01.API"
  @api_b "$JS.edge_00000000000040008000000000000b02.API"
  @mirror %{"name" => "events_archive", "external" => %{"api" => "$JS.archive.API"}}

  defmodule RecordingHealth do
    @moduledoc false
    @behaviour StreamHealth

    @impl true
    def consumer_setup_failed(_stream, _reason, _attempt), do: :ok

    @impl true
    def consumer_setup_recovered(_stream, _attempts), do: :ok

    @impl true
    def leaf_source_lag(stream, source, status, previous) do
      send(:leaf_sources_test, {:leaf_source_lag, stream, source, status, previous})
      :ok
    end
  end

  defmodule LeafSourceServer do
    @moduledoc false
    use GenServer

    def child_spec({test_pid, streams}) do
      %{
        id: __MODULE__,
        start: {__MODULE__, :start_link, [{test_pid, streams}]},
        restart: :temporary
      }
    end

    def start_link(args), do: GenServer.start_link(__MODULE__, args)
    def streams(pid), do: GenServer.call(pid, :streams)

    def put_sources_status(pid, name, statuses),
      do: GenServer.call(pid, {:put_status, name, statuses})

    @impl true
    def init({test_pid, streams}), do: {:ok, %{test_pid: test_pid, streams: streams}}

    @impl true
    def handle_call(:streams, _from, state), do: {:reply, state.streams, state}

    def handle_call({:put_status, name, statuses}, _from, state) do
      streams = Map.update!(state.streams, name, &Map.put(&1, :source_statuses, statuses))
      {:reply, :ok, %{state | streams: streams}}
    end

    def handle_call({:request, request}, _from, state) do
      {body, state} = respond(request.topic, request.body, state)
      inbox = "_INBOX.leaf-source-test.#{System.unique_integer([:positive])}"
      send(request.recipient, {:msg, %{topic: inbox, body: Jason.encode!(body)}})
      send(state.test_pid, {:jetstream_request, request.topic, request.body})
      {:reply, {:ok, inbox}, state}
    end

    def handle_call({:unsub, _sid, _opts}, _from, state), do: {:reply, :ok, state}

    defp respond("$JS.API.STREAM.INFO." <> name, _body, state) do
      case Map.fetch(state.streams, name) do
        {:ok, entry} ->
          {%{
             "config" => entry.config,
             "state" => %{"bytes" => entry.bytes},
             "sources" => Map.get(entry, :source_statuses, [])
           }, state}

        :error ->
          {%{"error" => %{"code" => 404, "description" => "stream not found"}}, state}
      end
    end

    defp respond("$JS.API.STREAM.UPDATE." <> name, body, state) do
      config = Jason.decode!(body)
      streams = Map.update!(state.streams, name, &%{&1 | config: config})
      {%{"config" => config}, %{state | streams: streams}}
    end
  end

  setup do
    Process.register(self(), :leaf_sources_test)
    %{config: %Config{consumer_name: "serviceradar-event-writer", streams: []}}
  end

  test "skips NATS while disconnected and reschedules leaf_source_reconcile", %{config: config} do
    state = %ConsumerReconciler{
      config: %{config | ownership_reconcile_interval_ms: 20},
      connected: false,
      leaf_site_loader: fn -> flunk("loader must not run while disconnected") end
    }

    assert {:noreply, ^state} = ConsumerReconciler.handle_info(:leaf_source_reconcile, state)
    assert_receive :leaf_source_reconcile, 1_000
    assert requests() == []
  end

  test "manages edge sources on every leaf-sourced stream and keeps other sources",
       %{config: config} do
    streams = %{
      "events" => %{
        config: %{"name" => "events", "subjects" => ["events.>"], "sources" => [@mirror]},
        bytes: 10
      },
      "ARANCINI_CAUSAL" => %{
        config: %{"name" => "ARANCINI_CAUSAL", "subjects" => ["arancini.>"]},
        bytes: 0
      }
    }

    conn = start_supervised!({LeafSourceServer, {self(), streams}})
    sites = fn -> {:ok, [%{edge_site_id: @site_b}, %{edge_site_id: @site_a}]} end
    state = %{connected(conn, config) | leaf_site_loader: sites}

    state = ConsumerReconciler.reconcile_leaf_sources(state)
    current = LeafSourceServer.streams(conn)

    assert current["events"].config["sources"] == [
             %{"name" => "events", "external" => %{"api" => @api_a}},
             %{"name" => "events", "external" => %{"api" => @api_b}},
             @mirror
           ]

    assert current["ARANCINI_CAUSAL"].config["sources"] == [
             %{"name" => "ARANCINI_CAUSAL", "external" => %{"api" => @api_a}},
             %{"name" => "ARANCINI_CAUSAL", "external" => %{"api" => @api_b}}
           ]

    assert Enum.sort(updated_streams()) == ["ARANCINI_CAUSAL", "events"]

    state = ConsumerReconciler.reconcile_leaf_sources(state)
    assert updated_streams() == []

    _state =
      ConsumerReconciler.reconcile_leaf_sources(%{state | leaf_site_loader: fn -> {:ok, []} end})

    cleared = LeafSourceServer.streams(conn)
    assert cleared["events"].config["sources"] == [@mirror]
    assert cleared["ARANCINI_CAUSAL"].config["sources"] == []
  end

  test "an unavailable repo skips the reconcile instead of clearing sources", %{config: config} do
    assert LeafSources.load_active_edge_sites(:leaf_sources_test_absent_repo) ==
             {:error, :repo_unavailable}

    leaf = %{"name" => "events", "external" => %{"api" => @api_a}}

    streams = %{
      "events" => %{config: %{"name" => "events", "sources" => [leaf, @mirror]}, bytes: 0}
    }

    conn = start_supervised!({LeafSourceServer, {self(), streams}})

    absent_repo = fn -> LeafSources.load_active_edge_sites(:leaf_sources_test_absent_repo) end

    state = %{
      connected(conn, config)
      | leaf_site_loader: absent_repo,
        leaf_source_lag_state: %{{"events", "events", @api_a} => %{lag: 3, status: :lagging}}
    }

    capture_log(fn ->
      send(self(), {:result, ConsumerReconciler.reconcile_leaf_sources(state)})
    end)

    assert_received {:result, after_state}
    assert requests() == []
    assert after_state.leaf_source_lag_state == state.leaf_source_lag_state
    assert LeafSourceServer.streams(conn)["events"].config["sources"] == [leaf, @mirror]
  end

  test "passes the previous status per edge source and prunes removed sources",
       %{config: config} do
    leaf_a = %{"name" => "events", "external" => %{"api" => @api_a}}
    leaf_b = %{"name" => "events", "external" => %{"api" => @api_b}}

    streams = %{
      "events" => %{
        config: %{"name" => "events", "sources" => [leaf_a, leaf_b]},
        bytes: 0,
        source_statuses: [Map.put(leaf_a, "lag", 0), Map.put(leaf_b, "lag", 0)]
      }
    }

    conn = start_supervised!({LeafSourceServer, {self(), streams}})
    sites = fn -> {:ok, [%{edge_site_id: @site_a}, %{edge_site_id: @site_b}]} end
    state = %{connected(conn, config) | leaf_site_loader: sites}

    state = ConsumerReconciler.reconcile_leaf_sources(state)
    assert_received {:leaf_source_lag, "events", %{external: %{"api" => @api_a}}, :healthy, nil}
    assert_received {:leaf_source_lag, "events", %{external: %{"api" => @api_b}}, :healthy, nil}

    LeafSourceServer.put_sources_status(conn, "events", [
      Map.put(leaf_a, "lag", 25),
      Map.put(leaf_b, "lag", 0)
    ])

    state = ConsumerReconciler.reconcile_leaf_sources(state)
    assert_received {:leaf_source_lag, "events", %{lag: 25}, :lagging, :healthy}

    for lag <- [25, 30] do
      LeafSourceServer.put_sources_status(conn, "events", [
        Map.merge(leaf_a, %{"lag" => lag, "active" => 1})
      ])

      active = ConsumerReconciler.reconcile_leaf_sources(state)
      assert_received {:leaf_source_lag, "events", %{lag: ^lag}, :lagging, :lagging}
      assert active.leaf_source_lag_state[{"events", "events", @api_a}].active == 1
    end

    LeafSourceServer.put_sources_status(conn, "events", [
      Map.merge(leaf_a, %{"lag" => 25, "active" => 600_000_000_000})
    ])

    state = ConsumerReconciler.reconcile_leaf_sources(state)
    assert_received {:leaf_source_lag, "events", %{lag: 25}, :stalled, :lagging}

    LeafSourceServer.put_sources_status(conn, "events", [Map.put(leaf_a, "lag", 20)])
    state = ConsumerReconciler.reconcile_leaf_sources(state)
    assert_received {:leaf_source_lag, "events", %{lag: 20}, :lagging, :stalled}

    state = ConsumerReconciler.reconcile_leaf_sources(state)
    assert_received {:leaf_source_lag, "events", %{lag: 20}, :stalled, :lagging}

    LeafSourceServer.put_sources_status(conn, "events", [
      Map.merge(leaf_a, %{"lag" => 0, "error" => %{"code" => 503}})
    ])

    state = ConsumerReconciler.reconcile_leaf_sources(state)
    assert_received {:leaf_source_lag, "events", %{error: %{"code" => 503}}, :error, :stalled}
    assert Map.keys(state.leaf_source_lag_state) == [{"events", "events", @api_a}]
  end

  test "only entering or leaving stalled/error is a health transition" do
    assert StreamHealth.leaf_transition(nil, :stalled) == :degraded
    assert StreamHealth.leaf_transition(:lagging, :error) == :degraded
    assert StreamHealth.leaf_transition(:stalled, :stalled) == :none
    assert StreamHealth.leaf_transition(:stalled, :error) == :none
    assert StreamHealth.leaf_transition(:error, :healthy) == :recovered
    assert StreamHealth.leaf_transition(:stalled, :lagging) == :recovered
    assert StreamHealth.leaf_transition(nil, :healthy) == :none
    assert StreamHealth.leaf_transition(:healthy, :lagging) == :none
  end

  test "health entities of the same stream from different edge sites are distinct" do
    domain_a = LeafSources.source_domain(%{external: %{"api" => @api_a}})
    domain_b = LeafSources.source_domain(%{external: %{"api" => @api_b}})

    assert domain_a == "edge_00000000000040008000000000000a01"

    assert StreamHealth.leaf_entity("events", domain_a, "events") !=
             StreamHealth.leaf_entity("events", domain_b, "events")
  end

  test "disconnected enrolled leaves stay in desired sources and retain lag state",
       %{config: config} do
    assert :disconnected in LeafSources.enrolled_statuses()
    assert :provisioned in LeafSources.enrolled_statuses()
    assert :connected in LeafSources.enrolled_statuses()
    refute :pending in LeafSources.enrolled_statuses()

    leaf_a = %{"name" => "events", "external" => %{"api" => @api_a}}

    streams = %{
      "events" => %{
        config: %{"name" => "events", "sources" => [leaf_a, @mirror]},
        bytes: 0,
        source_statuses: [Map.put(leaf_a, "lag", 15)]
      }
    }

    conn = start_supervised!({LeafSourceServer, {self(), streams}})

    sites = fn ->
      {:ok, [%{edge_site_id: @site_a, status: :disconnected}]}
    end

    initial_lag = %{{"events", "events", @api_a} => %{lag: 10, status: :lagging}}

    state = %{
      connected(conn, config)
      | leaf_site_loader: sites,
        leaf_source_lag_state: initial_lag
    }

    after_state = ConsumerReconciler.reconcile_leaf_sources(state)

    assert LeafSourceServer.streams(conn)["events"].config["sources"] == [leaf_a, @mirror]
    assert updated_streams() == []
    assert Map.has_key?(after_state.leaf_source_lag_state, {"events", "events", @api_a})
    assert after_state.leaf_source_lag_state[{"events", "events", @api_a}].lag == 15
  end

  test "leaf_managed? recognises only edge JetStream domains" do
    assert LeafSources.leaf_managed?(%{"external" => %{"api" => @api_a}})
    assert LeafSources.leaf_managed?(%{external: %{"api" => @api_b}})
    refute LeafSources.leaf_managed?(@mirror)
    refute LeafSources.leaf_managed?(%{"name" => "events"})
  end

  test "preserves complete non-leaf operator source options across leaf add and remove",
       %{config: config} do
    operator_source = %{
      "name" => "ops_events",
      "external" => %{"api" => "$JS.edge_archive.API", "deliver" => "ops.deliver"},
      "opt_start_time" => "2026-01-01T00:00:00Z",
      "subject_transforms" => [%{"src" => "ops.>", "dest" => "events.ops.>"}],
      "filter_subject" => "ops.>"
    }

    streams = %{
      "events" => %{
        config: %{"name" => "events", "subjects" => ["events.>"], "sources" => [operator_source]},
        bytes: 0
      }
    }

    conn = start_supervised!({LeafSourceServer, {self(), streams}})

    state = %{
      connected(conn, config)
      | leaf_site_loader: fn -> {:ok, [%{edge_site_id: @site_a}]} end
    }

    state = ConsumerReconciler.reconcile_leaf_sources(state)
    added = LeafSourceServer.streams(conn)["events"].config["sources"]

    assert added == [
             %{"name" => "events", "external" => %{"api" => @api_a}},
             operator_source
           ]

    _state =
      ConsumerReconciler.reconcile_leaf_sources(%{state | leaf_site_loader: fn -> {:ok, []} end})

    assert LeafSourceServer.streams(conn)["events"].config["sources"] == [operator_source]
  end

  defp connected(conn, config) do
    %ConsumerReconciler{
      config: config,
      conn: conn,
      monitor: make_ref(),
      connected: true,
      stream_health: RecordingHealth,
      owned_streams: %{}
    }
  end

  defp updated_streams, do: for({"$JS.API.STREAM.UPDATE." <> name, _} <- requests(), do: name)

  defp requests(acc \\ []) do
    receive do
      {:jetstream_request, topic, body} -> requests([{topic, body} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end

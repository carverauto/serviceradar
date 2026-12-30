defmodule ServiceRadar.DgraphTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Dgraph
  alias ServiceRadar.Dgraph.Call
  alias ServiceRadar.Dgraph.Native
  alias ServiceRadar.Dgraph.TransientError

  @dgraph_url System.get_env("DGRAPH_URL")

  setup do
    previous_url = Application.get_env(:serviceradar_core, :dgraph_url)
    previous_host = Application.get_env(:serviceradar_core, :dgraph_host)
    previous_port = Application.get_env(:serviceradar_core, :dgraph_port)
    previous_tls = Application.get_env(:serviceradar_core, :dgraph_tls_mode)

    on_exit(fn ->
      put_app(:dgraph_url, previous_url)
      put_app(:dgraph_host, previous_host)
      put_app(:dgraph_port, previous_port)
      put_app(:dgraph_tls_mode, previous_tls)
    end)

    :ok
  end

  test "url prefers DGRAPH_URL over application env" do
    Application.put_env(:serviceradar_core, :dgraph_url, "dgraph://app.example:9080")

    env_url = System.get_env("DGRAPH_URL")

    System.put_env(
      "DGRAPH_URL",
      "dgraph://groot:password@alpha.example:9080?sslmode=disable"
    )

    try do
      assert {:ok, "dgraph://groot:password@alpha.example:9080?sslmode=disable"} = Dgraph.url()
    after
      restore_env("DGRAPH_URL", env_url)
    end
  end

  test "url assembles host/port/tls when DGRAPH_URL is unset" do
    env_url = System.get_env("DGRAPH_URL")
    env_host = System.get_env("DGRAPH_HOST")
    env_port = System.get_env("DGRAPH_PORT")
    env_tls = System.get_env("DGRAPH_TLS_MODE")

    System.delete_env("DGRAPH_URL")
    System.delete_env("DGRAPH_HOST")
    System.delete_env("DGRAPH_PORT")
    System.delete_env("DGRAPH_TLS_MODE")
    Application.delete_env(:serviceradar_core, :dgraph_url)
    Application.put_env(:serviceradar_core, :dgraph_host, "alpha.example")
    Application.put_env(:serviceradar_core, :dgraph_port, 9080)
    Application.put_env(:serviceradar_core, :dgraph_tls_mode, "require")

    try do
      assert {:ok, "dgraph://alpha.example:9080?sslmode=require"} = Dgraph.url()
    after
      restore_env("DGRAPH_URL", env_url)
      restore_env("DGRAPH_HOST", env_host)
      restore_env("DGRAPH_PORT", env_port)
      restore_env("DGRAPH_TLS_MODE", env_tls)
    end
  end

  test "url errors when nothing is configured" do
    env_url = System.get_env("DGRAPH_URL")
    env_host = System.get_env("DGRAPH_HOST")

    System.delete_env("DGRAPH_URL")
    System.delete_env("DGRAPH_HOST")
    Application.delete_env(:serviceradar_core, :dgraph_url)
    Application.delete_env(:serviceradar_core, :dgraph_host)

    try do
      assert {:error, reason} = Dgraph.url()
      assert reason =~ "not configured"
    after
      restore_env("DGRAPH_URL", env_url)
      restore_env("DGRAPH_HOST", env_host)
    end
  end

  test "query refuses mutations without contacting dgraph" do
    env_url = System.get_env("DGRAPH_URL")
    System.delete_env("DGRAPH_URL")
    Application.delete_env(:serviceradar_core, :dgraph_url)
    Application.delete_env(:serviceradar_core, :dgraph_host)

    try do
      assert {:error, reason} = Dgraph.query("mutation { set { _:x <dgraph.type> \"Device\" } }")
      assert reason =~ "refuses mutations"

      assert {:error, _} = Dgraph.query("set { _:x <device.id> \"sr:host01.example.com\" }")
      assert {:error, _} = Dgraph.query("delete { uid(v) * * . }")
      assert {:error, _} = Dgraph.query("upsert { query { q(func: uid(0x1)) { uid } } }")
      assert {:error, "dql query is empty"} = Dgraph.query("   ")

      assert {:error, rows_reason} =
               Dgraph.query_graph_rows("mutation { set { _:x <dgraph.type> \"Device\" } }")

      assert rows_reason =~ "refuses mutations"
    after
      restore_env("DGRAPH_URL", env_url)
    end
  end

  test "mutation?/1 allows read-only DQL" do
    refute Dgraph.mutation?("{ q(func: eq(device.id, \"sr:host01.example.com\")) { uid } }")
    refute Dgraph.mutation?("{ q(func: eq(device.id, \"mutation-lab\")) { uid } }")
    assert Dgraph.mutation?("MUTATION{\n  set { _:x <dgraph.type> \"Device\" }\n}")
  end

  test "native reads reject mutations and unconfigured graph requests without connecting" do
    assert {:error, mutation_reason} =
             Native.query_dql(
               "dgraph://unused:9080",
               "mutation { set { _:x <dgraph.type> \"Device\" } }",
               1_000
             )

    assert mutation_reason =~ "refuses mutations"
    assert {:error, graph_reason} = Native.query_canonical_graph("", 1_000)
    assert graph_reason =~ "not configured"
    refute_received {:dgraph_nif_reply, _, _, _}
  end

  test "hosted replacement reaches its NIF binding for invalid hosted input" do
    env_url = System.get_env("DGRAPH_URL")
    System.put_env("DGRAPH_URL", "dgraph://unused.example.test:9080?sslmode=disable")

    edge = %{
      source: "synthetic-guest",
      target: "synthetic-host",
      kind: :hosted_on,
      protocol: "virtualization_inventory",
      evidence_class: "hosted-virtual",
      ingestor: "hypervisor_enrichment_v1",
      last_seen: "2030-02-03T04:05:06Z"
    }

    try do
      for invalid <- [
            %{kind: :attached_to},
            %{ingestor: "synthetic-other-projection"},
            %{target: edge.source},
            %{last_seen: ""}
          ] do
        assert {:error,
                "upsert @if skipped: hosted replacement empty for " <>
                  "hosted replacement requires virtualization projection, distinct endpoints, and an observation timestamp"} =
                 Dgraph.replace_hosted_edge(Map.merge(edge, invalid))

        assert {:error,
                "upsert @if skipped: hosted replacement empty for " <>
                  "hosted replacement requires virtualization projection, distinct endpoints, and an observation timestamp"} =
                 Dgraph.replace_hosted_containment_edges([Map.merge(edge, invalid)])
      end
    after
      restore_env("DGRAPH_URL", env_url)
    end
  end

  test "contained replacement reaches its NIF binding for invalid contained input" do
    env_url = System.get_env("DGRAPH_URL")
    System.put_env("DGRAPH_URL", "dgraph://unused.example.test:9080?sslmode=disable")

    edge = %{
      source: "synthetic-host",
      target: "synthetic-guest",
      kind: :contains,
      protocol: "virtualization_inventory",
      evidence_class: "hosted-virtual",
      ingestor: "hypervisor_enrichment_v1",
      last_seen: "2030-02-03T04:05:06Z"
    }

    try do
      for invalid <- [
            %{kind: :attached_to},
            %{ingestor: "synthetic-other-projection"},
            %{target: edge.source},
            %{last_seen: ""}
          ] do
        assert {:error,
                "upsert @if skipped: contained replacement empty for " <>
                  "contained replacement requires virtualization projection, distinct endpoints, and an observation timestamp"} =
                 Dgraph.replace_contained_edge(Map.merge(edge, invalid))
      end
    after
      restore_env("DGRAPH_URL", env_url)
    end
  end

  @tag :dgraph
  @tag skip: @dgraph_url in [nil, ""]
  test "upserts a synthetic device against the configured cluster" do
    id = "sr:host01.example.com"

    assert :ok =
             Dgraph.upsert_device(%{
               id: id,
               hostname: "host01.example.com",
               ip: "192.0.2.10"
             })

    assert {:ok, payload} =
             Dgraph.query("{ q(func: eq(device.id, \"#{id}\")) { device.id device.hostname } }")

    nodes = Map.get(payload, "q", [])
    assert Enum.any?(nodes, fn node -> node["device.id"] == id end)
  end

  describe "a stalled Dgraph" do
    setup do
      # Accepts TCP connections from its backlog and never answers: the shape of
      # a black-holed or wedged Dgraph alpha.
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, backlog: 1024])
      {:ok, port} = :inet.port(listener)
      env_url = System.get_env("DGRAPH_URL")
      previous_config = Application.get_env(:serviceradar_core, Dgraph)
      System.put_env("DGRAPH_URL", "dgraph://127.0.0.1:#{port}?sslmode=disable")

      on_exit(fn ->
        restore_env("DGRAPH_URL", env_url)
        put_app(Dgraph, previous_config)
        :gen_tcp.close(listener)
      end)

      :ok
    end

    test "stalled bulk calls cannot take the per-item call slots" do
      Application.put_env(:serviceradar_core, Dgraph,
        item_deadline_ms: 800,
        reply_margin_ms: 1_000
      )

      {:ok, url} = Dgraph.url()

      # More stalled whole-graph reads than there are in-flight slots.
      bulk =
        for _ <- 1..10 do
          assert {:ok, _ref, handle} = Native.query_canonical_graph(url, 5_000)
          handle
        end

      on_exit(fn -> Enum.each(bulk, &Native.cancel/1) end)

      assert {:error, %TransientError{reason: reason}} =
               Dgraph.query("{ q(func: uid(0x1)) { uid } }")

      # The item call got a slot and failed on its own stalled connect, rather
      # than waiting out its deadline behind the bulk calls.
      refute reason =~ "waiting for an in-flight slot", reason
      assert reason =~ "timed out"
    end

    test "replace_hosted_containment_edges uses the bulk deadline and bulk pool" do
      Application.put_env(:serviceradar_core, Dgraph,
        item_deadline_ms: 5_000,
        bulk_deadline_ms: 300,
        reply_margin_ms: 1_000
      )

      edge = %{
        source: "synthetic-guest",
        target: "synthetic-host",
        kind: :hosted_on,
        protocol: "virtualization_inventory",
        evidence_class: "hosted-virtual",
        ingestor: "hypervisor_enrichment_v1",
        last_seen: "2030-02-03T04:05:06Z"
      }

      started = System.monotonic_time(:millisecond)

      assert {:error,
              %TransientError{
                operation: :replace_hosted_containment_edges,
                kind: :timeout,
                reason: reason
              }} = Dgraph.replace_hosted_containment_edges([edge])

      elapsed_ms = System.monotonic_time(:millisecond) - started
      assert reason =~ "timed out"
      assert elapsed_ms < 2_500

      Application.put_env(:serviceradar_core, Dgraph,
        item_deadline_ms: 800,
        reply_margin_ms: 1_000
      )

      {:ok, url} = Dgraph.url()

      nif_edge = %{
        source: "synthetic-guest",
        target: "synthetic-host",
        kind: :hosted_on,
        protocol: "virtualization_inventory",
        evidence_class: "hosted-virtual",
        ingestor: "hypervisor_enrichment_v1",
        if_name_ab: nil,
        if_name_ba: nil,
        if_index_ab: nil,
        if_index_ba: nil,
        confidence_tier: nil,
        flow_pps_ab: nil,
        flow_pps_ba: nil,
        flow_bps_ab: nil,
        flow_bps_ba: nil,
        capacity_bps: nil,
        telemetry_eligible: false,
        last_seen: "2030-02-03T04:05:06Z",
        mutation_id: nil,
        agent_id: nil,
        pair_support_rank: 0,
        mtr: nil
      }

      bulk =
        for _ <- 1..10 do
          assert {:ok, _ref, handle} =
                   Native.replace_hosted_containment_edges(url, [nif_edge], 5_000)

          handle
        end

      on_exit(fn -> Enum.each(bulk, &Native.cancel/1) end)

      assert {:error, %TransientError{reason: item_reason}} =
               Dgraph.query("{ q(func: uid(0x1)) { uid } }")

      refute item_reason =~ "waiting for an in-flight slot", item_reason
      assert item_reason =~ "timed out"
    end

    test "a call whose caller dies releases its slot" do
      Application.put_env(:serviceradar_core, Dgraph,
        item_deadline_ms: 1_000,
        reply_margin_ms: 1_000
      )

      {:ok, url} = Dgraph.url()
      parent = self()

      callers =
        for _ <- 1..10 do
          spawn(fn ->
            {:ok, _ref, _handle} = Native.query_dql(url, "{ q(func: uid(0x1)) { uid } }", 10_000)
            send(parent, {:submitted, self()})

            receive do
              :never -> :ok
            end
          end)
        end

      for caller <- callers, do: assert_receive({:submitted, ^caller}, 1_000)

      for caller <- callers do
        ref = Process.monitor(caller)
        Process.exit(caller, :kill)
        assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
      end

      # Without cancellation the dead callers' calls would hold every slot for
      # their full 10s deadline.
      assert {:error, %TransientError{reason: reason}} =
               Dgraph.query("{ q(func: uid(0x1)) { uid } }")

      refute reason =~ "waiting for an in-flight slot", reason
      assert reason =~ "timed out"
    end

    test "holds no dirty-IO scheduler, however many calls are stalled" do
      Application.put_env(:serviceradar_core, Dgraph,
        item_deadline_ms: 3_000,
        reply_margin_ms: 1_000
      )

      stalled = :erlang.system_info(:dirty_io_schedulers) + 4

      calls =
        for _ <- 1..stalled do
          Task.async(fn -> Dgraph.query("{ q(func: uid(0x1)) { uid } }") end)
        end

      # File I/O runs on the dirty-IO schedulers. A Dgraph call that blocks one
      # of them leaves it unavailable here until the call returns. Probe for a
      # while rather than once, so the probe also runs after every call has
      # reached the native layer.
      path =
        Path.join(
          System.tmp_dir!(),
          "dgraph-scheduler-probe-#{System.unique_integer([:positive])}"
        )

      probe_until = System.monotonic_time(:millisecond) + 1_500
      probes = probe_file_io(path, probe_until, 0)
      assert probes > 0

      File.rm(path)

      for call <- calls do
        assert {:error, %TransientError{reason: reason}} =
                 Task.await(call, 10_000)

        assert reason =~ "timed out"
      end
    end

    test "a call abandoned at the caller's deadline is cancelled and never replies" do
      {:ok, url} = Dgraph.url()
      assert {:ok, ref, handle} = Native.query_dql(url, "{ q(func: uid(0x1)) { uid } }", 800)

      assert {{:error, reason}, :timeout} =
               Call.await(:query_dql, ref, handle, &Native.cancel/1, 50)

      assert reason =~ "cancelled"
      # Well past the native deadline: a late reply would have arrived by now.
      refute_receive {:dgraph_nif_reply, ^ref, _, _}, 2_000
    end

    test "reports queue wait and duration for every attempt" do
      Application.put_env(:serviceradar_core, Dgraph,
        item_deadline_ms: 300,
        reply_margin_ms: 1_000
      )

      attach_telemetry([[:serviceradar, :dgraph, :call, :stop]])

      assert {:error, %TransientError{reason: reason}} =
               Dgraph.query("{ q(func: uid(0x1)) { uid } }")

      assert reason =~ "timed out"

      assert_received {:telemetry, [:serviceradar, :dgraph, :call, :stop],
                       %{duration: duration, queue_wait: queue_wait},
                       %{operation: :query_dql, attempt: 1, kind: :timeout}}

      assert duration >= System.convert_time_unit(250, :millisecond, :native)
      assert queue_wait >= 0
    end
  end

  describe "an unreachable Dgraph" do
    setup do
      # Bind and close: nothing listens, so every connect is refused at once.
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      :gen_tcp.close(listener)
      env_url = System.get_env("DGRAPH_URL")
      previous_config = Application.get_env(:serviceradar_core, Dgraph)
      System.put_env("DGRAPH_URL", "dgraph://127.0.0.1:#{port}?sslmode=disable")

      Application.put_env(:serviceradar_core, Dgraph,
        item_deadline_ms: 2_000,
        bulk_deadline_ms: 2_000,
        max_attempts: 3,
        retry_base_ms: 1,
        retry_max_ms: 5
      )

      on_exit(fn ->
        restore_env("DGRAPH_URL", env_url)
        put_app(Dgraph, previous_config)
      end)

      attach_telemetry([[:serviceradar, :dgraph, :call, :retry]])
      :ok
    end

    test "retries an idempotent upsert, then returns the last error as transient" do
      assert {:error,
              %TransientError{operation: :upsert_device, kind: :transient, reason: reason}} =
               Dgraph.upsert_device(%{id: "sr:host01.example.com"})

      assert reason =~ "connect"

      assert_received {:telemetry, [:serviceradar, :dgraph, :call, :retry], %{backoff_ms: _},
                       %{operation: :upsert_device, attempt: 1, kind: :transient}}

      assert_received {:telemetry, [:serviceradar, :dgraph, :call, :retry], _,
                       %{operation: :upsert_device, attempt: 2}}

      refute_received {:telemetry, [:serviceradar, :dgraph, :call, :retry], _, _}
    end

    test "does not retry operations whose repeat is not safe" do
      assert :ok = Dgraph.replace_hosted_containment_edges([])
      assert {:error, _} = Dgraph.prune_stale("2030-01-01T00:00:00Z", ["MTR_PATH"])

      assert {:error, %TransientError{operation: :replace_hosted_containment_edges}} =
               Dgraph.replace_hosted_containment_edges([
                 %{
                   source: "synthetic-guest",
                   target: "synthetic-host",
                   kind: :hosted_on,
                   protocol: "virtualization_inventory",
                   evidence_class: "hosted-virtual",
                   ingestor: "hypervisor_enrichment_v1",
                   last_seen: "2030-02-03T04:05:06Z"
                 }
               ])

      assert {:error, _} =
               Dgraph.retire_hosted_edge(
                 "synthetic-guest",
                 "synthetic-host",
                 "2030-01-01T00:00:00Z"
               )

      assert {:error, %TransientError{reason: k8s_hosted_reason}} =
               Dgraph.replace_hosted_edge(%{
                 source: "synthetic-vip",
                 target: "synthetic-node",
                 kind: :hosted_on,
                 protocol: "k8s_inventory",
                 evidence_class: "hosted-virtual",
                 ingestor: "k8s_public_endpoints_v1",
                 last_seen: "2030-02-03T04:05:06Z"
               })

      assert k8s_hosted_reason =~ "connect"

      assert {:error, %TransientError{reason: k8s_retire_reason}} =
               Dgraph.retire_hosted_edge(
                 "synthetic-vip",
                 "synthetic-node",
                 "2030-02-03T04:05:06Z",
                 "k8s_public_endpoints_v1"
               )

      assert k8s_retire_reason =~ "connect"

      assert {:error, %TransientError{reason: k8s_contained_retire_reason}} =
               Dgraph.retire_contained_edge(
                 "synthetic-node",
                 "synthetic-vip",
                 "2030-02-03T04:05:06Z",
                 "k8s_public_endpoints_v1"
               )

      assert k8s_contained_retire_reason =~ "connect"

      assert {:error, invalid_ingestor_reason} =
               Dgraph.retire_hosted_edge(
                 "synthetic-vip",
                 "synthetic-node",
                 "2030-02-03T04:05:06Z",
                 "unsupported_ingestor_v1"
               )

      assert invalid_ingestor_reason =~ "unsupported hosted projection ingestor"

      assert {:error, _} = Dgraph.query("{ q(func: uid(0x1)) { uid } }")
      assert {:error, _} = Dgraph.query_mtr_paths(10)
      refute_received {:telemetry, [:serviceradar, :dgraph, :call, :retry], _, _}
    end

    test "device_graph and graph reads cross the NIF boundary and are not retried" do
      assert {:error, %TransientError{reason: neighborhood_reason}} =
               Dgraph.query_device_neighborhood("sr:host01.example.com", true)

      assert neighborhood_reason =~ "connect"

      assert {:error, %TransientError{reason: rows_reason}} =
               Dgraph.query_graph_rows(
                 ~s|{ q(func: eq(device.id, "sr:host01.example.com")) { device.id } }|
               )

      assert rows_reason =~ "connect"
      refute_received {:telemetry, [:serviceradar, :dgraph, :call, :retry], _, _}
    end

    test "management edge kinds decode at the NIF boundary" do
      for kind <- [:managed_by, :manages] do
        assert {:error, %TransientError{reason: reason}} =
                 Dgraph.upsert_edge(%{
                   source: "sr:host01.example.com",
                   target: "sr:host02.example.com",
                   kind: kind,
                   protocol: "management",
                   evidence_class: "managed-by",
                   ingestor: "management_device_v1",
                   telemetry_eligible: false,
                   last_seen: "2030-01-02T00:00:00Z"
                 })

        assert reason =~ "connect"
      end
    end

    test "edge writes without a valid RFC3339 last_seen are rejected before connecting" do
      for invalid_last_seen <- [nil, "", "not-an-rfc3339-timestamp"] do
        assert {:error, reason} =
                 Dgraph.upsert_edge(%{
                   source: "sr:host01.example.com",
                   target: "sr:host02.example.com",
                   kind: :attached_to,
                   protocol: "lldp",
                   evidence_class: "direct-physical",
                   ingestor: "mapper_topology_v1",
                   last_seen: invalid_last_seen
                 })

        assert reason =~ "topo.last_seen"
        refute_received {:telemetry, [:serviceradar, :dgraph, :call, :retry], _, _}
      end
    end

    test "MTR path measurements decode at the NIF boundary" do
      # A map the NIF cannot decode raises ArgumentError before any connect,
      # so a connect error proves the measurement shape crossed the ABI.
      assert {:error, %TransientError{reason: reason}} =
               Dgraph.upsert_mtr_path(%{
                 source: "sr:agent01.example.com",
                 target: "198.51.100.7",
                 kind: :mtr_path,
                 protocol: "mtr",
                 evidence_class: "path",
                 ingestor: "mtr_path_v1",
                 agent_id: "agent-lab-1",
                 last_seen: "2030-01-02T00:00:00Z",
                 mtr: %{avg_us: 4_250, loss_pct: 0, jitter_us: 310, from_hop: 1, to_hop: 2}
               })

      assert reason =~ "connect"
    end
  end

  defp attach_telemetry(events) do
    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler_id,
        events,
        fn event, measurements, metadata, _ ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp probe_file_io(path, until, count) do
    if System.monotonic_time(:millisecond) > until do
      count
    else
      probe =
        Task.async(fn ->
          File.write!(path, "probe #{count}")
          File.read!(path)
        end)

      result = Task.yield(probe, 1_000) || Task.shutdown(probe, :brutal_kill)

      assert result == {:ok, "probe #{count}"},
             "file I/O stalled behind stalled Dgraph calls (probe #{count})"

      probe_file_io(path, until, count + 1)
    end
  end

  defp restore_env(name, nil), do: System.delete_env(name)

  defp restore_env(name, value) when is_binary(value) do
    System.put_env(name, value)
  end

  defp put_app(key, nil), do: Application.delete_env(:serviceradar_core, key)
  defp put_app(key, value), do: Application.put_env(:serviceradar_core, key, value)
end

defmodule ServiceRadarAgentGateway.ConfigSyncForwarderTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ServiceRadarAgentGateway.ClusterProcessLocator
  alias ServiceRadarAgentGateway.ConfigSyncForwarder
  alias ServiceRadarAgentGateway.CoreNodeForwarder
  alias ServiceRadarAgentGateway.DistributionTestHelpers

  setup do
    test_pid = self()

    Application.put_env(:serviceradar_agent_gateway, :config_sync_rpc, fn function, args ->
      send(test_pid, {:config_sync, function, args})
      :ok
    end)

    on_exit(fn -> Application.delete_env(:serviceradar_agent_gateway, :config_sync_rpc) end)

    :ok
  end

  test "sectioned ack forwards normalized per-section statuses" do
    ack = %Monitoring.ConfigAck{
      config_version: "v2",
      timestamp: 1_782_000_000,
      section_statuses: [
        %Monitoring.ConfigSectionStatus{section: "bumblebee", disposition: "success"},
        %Monitoring.ConfigSectionStatus{
          section: "visibility",
          disposition: "permanent_failure",
          error: "merge netprobe add-on config: cannot unmarshal string",
          since: 1_781_900_000
        }
      ]
    }

    assert :ok = ConfigSyncForwarder.record_config_ack("agent-1", ack)

    assert_receive {:config_sync, :record_config_ack, ["agent-1", attrs]}
    assert attrs.config_version == "v2"
    assert %DateTime{} = attrs.acked_at

    assert [
             %{"section" => "bumblebee", "disposition" => "success"},
             %{"section" => "visibility", "disposition" => "permanent_failure"} = failing
           ] = attrs.section_statuses

    assert failing["error"] =~ "cannot unmarshal string"
    assert failing["since"] =~ "2026"
  end

  test "legacy ack (no section statuses) forwards nil section detail" do
    ack = %Monitoring.ConfigAck{config_version: "v1", timestamp: 1_782_000_000}

    assert :ok = ConfigSyncForwarder.record_config_ack("agent-legacy", ack)

    assert_receive {:config_sync, :record_config_ack, ["agent-legacy", attrs]}
    assert attrs.config_version == "v1"
    assert attrs.section_statuses == nil
  end

  test "reported committed version forwards as a whole-version ack" do
    assert :ok = ConfigSyncForwarder.record_reported_version("agent-2", "v3")

    assert_receive {:config_sync, :record_config_ack, ["agent-2", attrs]}
    assert attrs.config_version == "v3"
    assert attrs.section_statuses == nil
  end

  test "config push forwards version and timestamp" do
    assert :ok = ConfigSyncForwarder.record_config_push("agent-3", "v4")

    assert_receive {:config_sync, :record_config_push, ["agent-3", attrs]}
    assert attrs.config_version == "v4"
    assert %DateTime{} = attrs.pushed_at
  end

  test "rpc errors are surfaced, not raised" do
    Application.put_env(:serviceradar_agent_gateway, :config_sync_rpc, fn _function, _args ->
      {:error, :core_unavailable}
    end)

    ack = %Monitoring.ConfigAck{config_version: "v1", timestamp: 0}
    assert {:error, :core_unavailable} = ConfigSyncForwarder.record_config_ack("agent-4", ack)
  end

  test "refresh start carries digests, and falls back without them on an old core" do
    test_pid = self()

    Application.put_env(:serviceradar_agent_gateway, :config_sync_rpc, fn
      :start_sweep_lease_refresh, [_agent, _session, 0, digests] when digests != %{} ->
        send(test_pid, {:refresh_rpc, :with_digests})
        {:error, :peer_too_old}

      :start_sweep_lease_refresh, [_agent, _session, 0] ->
        send(test_pid, {:refresh_rpc, :without_digests})
        {:ok, spawn(fn -> :ok end)}

      function, args ->
        send(test_pid, {:config_sync, function, args})
        :ok
    end)

    digests = %{"group-a" => String.duplicate("ab", 32)}

    assert {:ok, refresh} =
             ConfigSyncForwarder.start_sweep_lease_refresh("agent-1", self(), 0, digests)

    assert is_pid(refresh)
    assert_received {:refresh_rpc, :with_digests}
    assert_received {:refresh_rpc, :without_digests}
  end

  test "caller facing an older core node neither crashes nor logs an error, and succeeds once a capable node exists" do
    Application.delete_env(:serviceradar_agent_gateway, :config_sync_rpc)
    DistributionTestHelpers.start!(:"config_sync_rpc_#{System.unique_integer([:positive])}")

    if !Process.whereis(ClusterProcessLocator) do
      start_supervised!(ClusterProcessLocator)
    end

    basename = "rolling_rpc_core_#{System.unique_integer([:positive])}"
    previous_basename = Application.get_env(:serviceradar_agent_gateway, :cluster_core_node_basename)
    previous_wait = Application.get_env(:serviceradar_core, :cluster_rpc_undef_wait_ms)
    previous_poll = Application.get_env(:serviceradar_core, :cluster_rpc_undef_poll_ms)

    Application.put_env(:serviceradar_agent_gateway, :cluster_core_node_basename, basename)
    Application.put_env(:serviceradar_core, :cluster_rpc_undef_wait_ms, 80)
    Application.put_env(:serviceradar_core, :cluster_rpc_undef_poll_ms, 20)

    on_exit(fn ->
      restore_env(:serviceradar_agent_gateway, :cluster_core_node_basename, previous_basename)
      restore_env(:serviceradar_core, :cluster_rpc_undef_wait_ms, previous_wait)
      restore_env(:serviceradar_core, :cluster_rpc_undef_poll_ms, previous_poll)
    end)

    old_node =
      start_core_peer!(:old_core_peer, "#{basename}_old", """
      {:ok, pid} = Agent.start(fn -> :ok end, name: ServiceRadar.ClusterHealth)
      :persistent_term.put(:cluster_health_pid, pid)

      defmodule ServiceRadar.Edge.AgentGatewaySync do
        def record_config_ack(_agent_id, _attrs), do: :ok

        # Fails a call to a missing function exactly as the VM's error handler does, after
        # telling the observer, if one is set, that a caller reached this too-old node.
        def unquote(:"$handle_undefined_function")(function, args) do
          case :persistent_term.get(:rolling_rpc_undef_observer, nil) do
            observer when is_pid(observer) -> send(observer, {:reached_old_core, function})
            nil -> :ok
          end

          :erlang.raise(:error, :undef, [{__MODULE__, function, args, []}])
        end
      end
      """)

    assert Node.connect(old_node) == true
    assert [_] = ClusterProcessLocator.nodes(ServiceRadar.ClusterHealth)

    unready_log =
      capture_log(fn ->
        assert {:error, _reason} =
                 ConfigSyncForwarder.start_sweep_lease_refresh("agent-rolling-old-only", self(), 0)
      end)

    assert unready_log == ""

    # Booting a peer VM can take longer than the wait window on a loaded host, so the capable
    # node boots before the call and only joins (connects) inside the window: once the old
    # node has refused the caller, so the call is already waiting for a capable peer.
    test_pid = self()

    capable_node =
      start_core_peer!(:capable_core_peer, basename, """
      defmodule ServiceRadar.Edge.AgentGatewaySync do
        def start_sweep_lease_refresh(agent_id, session, _attempt) do
          send(:persistent_term.get(:rolling_rpc_test_owner), {:refreshed_sweep_leases, node(), agent_id, session})
          {:ok, self()}
        end
      end
      """)

    refute capable_node in Node.list()

    joiner =
      Task.async(fn ->
        receive do
          {:reached_old_core, :start_sweep_lease_refresh} -> Node.connect(capable_node)
        end
      end)

    :ok = :erpc.call(old_node, :persistent_term, :put, [:rolling_rpc_undef_observer, joiner.pid])
    Application.put_env(:serviceradar_core, :cluster_rpc_undef_wait_ms, 1_500)

    capable_log =
      capture_log(fn ->
        assert {:ok, refresh} =
                 ConfigSyncForwarder.start_sweep_lease_refresh("agent-rolling-upgraded", self(), 0)

        assert is_pid(refresh)
      end)

    assert Task.await(joiner)
    assert capable_log == ""
    assert_receive {:refreshed_sweep_leases, ^capable_node, "agent-rolling-upgraded", ^test_pid}, 1_000
  end

  test "gateway RPCs distribute across all connected core replicas instead of pinning the coordinator" do
    DistributionTestHelpers.start!(:"core_lb_rpc_#{System.unique_integer([:positive])}")

    if !Process.whereis(ClusterProcessLocator) do
      start_supervised!(ClusterProcessLocator)
    end

    basename = "lb_core_#{System.unique_integer([:positive])}"
    previous_basename = Application.get_env(:serviceradar_agent_gateway, :cluster_core_node_basename)
    Application.put_env(:serviceradar_agent_gateway, :cluster_core_node_basename, basename)

    on_exit(fn ->
      restore_env(:serviceradar_agent_gateway, :cluster_core_node_basename, previous_basename)
    end)

    coordinator_node =
      start_core_peer!(:lb_coordinator_peer, "#{basename}_coord", """
      {:ok, pid} = Agent.start(fn -> :ok end, name: ServiceRadar.ClusterHealth)
      :persistent_term.put(:cluster_health_pid, pid)

      defmodule ServiceRadar.Edge.AgentGatewaySync do
        def lb_probe, do: node()
      end
      """)

    worker_node =
      start_core_peer!(:lb_worker_peer, basename, """
      defmodule ServiceRadar.Edge.AgentGatewaySync do
        def lb_probe, do: node()
      end
      """)

    assert Node.connect(coordinator_node) == true
    assert Node.connect(worker_node) == true
    assert coordinator_node in ClusterProcessLocator.nodes(ServiceRadar.ClusterHealth)

    handled_nodes =
      for _ <- 1..4 do
        assert {:ok, target} =
                 CoreNodeForwarder.call(ServiceRadar.Edge.AgentGatewaySync, :lb_probe, [], timeout: 2_000)

        target
      end

    assert MapSet.new(handled_nodes) == MapSet.new([coordinator_node, worker_node])
  end

  # Boots a peer VM running `code` without connecting it to this node.
  defp start_core_peer!(id, peer_name, code) do
    peer =
      start_supervised!(%{
        id: id,
        start:
          {:peer, :start_link,
           [
             %{
               name: String.to_atom(peer_name),
               connection: :standard_io,
               args: [~c"+S", ~c"2", ~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
             }
           ]},
        restart: :temporary
      })

    core_node = :peer.call(peer, :erlang, :node, [])
    :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:elixir])
    :ok = :peer.call(peer, Code, :put_compiler_option, [:ignore_module_conflict, true])
    :ok = :peer.call(peer, :persistent_term, :put, [:rolling_rpc_test_owner, self()])
    :peer.call(peer, Code, :compile_string, [code])
    core_node
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)
end

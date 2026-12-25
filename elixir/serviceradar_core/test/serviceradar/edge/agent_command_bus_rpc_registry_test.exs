defmodule ServiceRadar.Edge.AgentCommandBusRPCRegistryTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Edge.ManagedComponentCertificateIssuer
  alias ServiceRadar.ProcessRegistry

  @moduletag :cluster

  test "a web node without a local Horde registry discovers mapper sessions over registry RPC" do
    ensure_distribution!()

    suffix = System.unique_integer([:positive])
    core_name = String.to_atom("serviceradar_core_rpc_#{suffix}")
    web_name = String.to_atom("serviceradar_web_ng_rpc_#{suffix}")

    {:ok, core_peer, core_node} = start_peer(core_name)
    {:ok, web_peer, web_node} = start_peer(web_name)

    on_exit(fn ->
      stop_peer(web_peer)
      stop_peer(core_peer)
    end)

    sync_code_paths(core_node)
    sync_code_paths(web_node)
    start_registry(core_node)

    :ok =
      :erpc.call(web_node, Application, :put_env, [
        :serviceradar_core,
        :core_node_basename,
        Atom.to_string(core_name)
      ])

    assert true == :erpc.call(web_node, Node, :connect, [core_node])
    assert eventually(fn -> core_node in :erpc.call(web_node, Node, :list, [:visible]) end)
    refute :erpc.call(web_node, ProcessRegistry, :registry_present?, [])

    agent_id = "rpc-mapper-#{suffix}"

    metadata = %{
      agent_id: agent_id,
      partition_id: "default",
      gateway_node: Atom.to_string(core_node),
      capabilities: ["mapper"]
    }

    name =
      ProcessRegistry.via(
        {:agent_control, "default", agent_id, core_node},
        metadata
      )

    assert {:ok, session_pid} =
             :erpc.call(core_node, Agent, :start, [Map, :new, [], [name: name]])

    assert eventually(fn ->
             web_node
             |> :erpc.call(AgentCommandBus, :list_online_agents, [])
             |> Enum.any?(fn session ->
               session.agent_id == agent_id and session.partition_id == "default" and
                 session.pid == session_pid and "mapper" in session.capabilities and
                 session.canonical_principal?
             end)
           end)

    missing = "rpc-mapper-missing-#{suffix}"

    evidence = fn args ->
      :erpc.call(web_node, AgentCommandBus, :resolve_control_session_evidence, args)
    end

    assert {:ok, %{control_session_pid: ^session_pid}} = evidence.(["default", agent_id, nil])
    assert {:ok, %{control_session_pid: ^session_pid}} = evidence.([agent_id, nil])
    assert {:error, {:agent_offline, ^missing}} = evidence.(["default", missing, nil])
    assert {:error, {:agent_offline, ^missing}} = evidence.([missing, nil])

    assigned = fn partition, id, capability ->
      :erpc.call(web_node, AgentCommandBus, :lookup_online_agent, [partition, id, capability])
    end

    assert {:ok, ^agent_id, ^session_pid, ^metadata} = assigned.("default", agent_id, "mapper")
    assert {:error, {:agent_offline, ^missing}} = assigned.("default", missing, "mapper")
    assert {:error, {:agent_offline, ^agent_id}} = assigned.("site-b", agent_id, "mapper")

    assert {:error, {:agent_capability_missing, ^agent_id, "sweep"}} =
             assigned.("default", agent_id, "sweep")

    registry_supervisor = :"#{ProcessRegistry.registry_name()}.Supervisor"
    assert :ok = :erpc.call(core_node, Supervisor, :stop, [registry_supervisor])
    assert core_node in :erpc.call(web_node, ProcessRegistry, :registry_nodes, [])

    assert {:error, :registry_unavailable} = evidence.(["default", agent_id, nil])
    assert {:error, :registry_unavailable} = evidence.([agent_id, nil])
    assert {:error, :registry_unavailable} = assigned.("default", agent_id, "mapper")

    assert [] ==
             :erpc.call(web_node, AgentCommandBus, :lookup_control_session_entries, [
               "default",
               agent_id
             ])
  end

  test "a web node over registry RPC picks the newest session across two distributed gateways" do
    ensure_distribution!()

    suffix = System.unique_integer([:positive])
    abandoned_gw_name = String.to_atom("serviceradar_agent_gateway_old_#{suffix}")
    current_gw_name = String.to_atom("serviceradar_agent_gateway_new_#{suffix}")
    web_name = String.to_atom("serviceradar_web_ng_reconnect_#{suffix}")

    {:ok, old_peer, old_node} = start_peer(abandoned_gw_name)
    {:ok, new_peer, new_node} = start_peer(current_gw_name)
    {:ok, web_peer, web_node} = start_peer(web_name)

    on_exit(fn ->
      stop_peer(web_peer)
      stop_peer(new_peer)
      stop_peer(old_peer)
    end)

    for peer_node <- [old_node, new_node, web_node], do: sync_code_paths(peer_node)
    start_registry(old_node)
    start_registry(new_node)

    :ok =
      :erpc.call(web_node, Application, :put_env, [
        :serviceradar_core,
        :core_node_basename,
        Atom.to_string(abandoned_gw_name)
      ])

    :ok =
      :erpc.call(web_node, Application, :put_env, [
        :serviceradar_core,
        :gateway_node_basename,
        Atom.to_string(current_gw_name)
      ])

    assert true == :erpc.call(web_node, Node, :connect, [old_node])
    assert true == :erpc.call(web_node, Node, :connect, [new_node])

    assert eventually(fn ->
             visible = :erpc.call(web_node, Node, :list, [:visible])
             old_node in visible and new_node in visible
           end)

    old_gateway_str = Atom.to_string(old_node)
    new_gateway_str = Atom.to_string(new_node)

    for order <- [:abandoned_first, :current_first] do
      agent_id = "rpc-reconnect-#{order}-#{suffix}"

      sessions = [
        {:abandoned, old_node, old_gateway_str, ~U[2026-01-01 00:00:00.000000Z]},
        {:current, new_node, new_gateway_str, ~U[2026-01-01 00:04:00.000000Z]}
      ]

      ordered = if order == :abandoned_first, do: sessions, else: Enum.reverse(sessions)

      pids =
        for {role, target_node, gateway_str, connected_at} <- ordered, into: %{} do
          metadata = %{
            agent_id: agent_id,
            partition_id: "default",
            gateway_node: gateway_str,
            capabilities: ["mapper", agent_id],
            connected_at: connected_at
          }

          name = ProcessRegistry.via({:agent_control, "default", agent_id, target_node}, metadata)

          assert {:ok, pid} =
                   :erpc.call(target_node, Agent, :start, [Map, :new, [], [name: name]])

          {role, pid}
        end

      current_pid = pids.current
      abandoned_pid = pids.abandoned

      assert eventually(fn ->
               web_node
               |> :erpc.call(AgentCommandBus, :list_online_agents, [])
               |> Enum.filter(&(&1.agent_id == agent_id))
               |> Enum.map(& &1.pid) == [current_pid, abandoned_pid]
             end)

      assert {:ok, ^new_gateway_str} =
               :erpc.call(web_node, AgentCommandBus, :resolve_control_gateway_node, [
                 agent_id,
                 old_gateway_str
               ])

      assert {:ok, %{control_session_pid: ^current_pid, gateway_node: ^new_gateway_str}} =
               :erpc.call(web_node, AgentCommandBus, :resolve_control_session_evidence, [
                 "default",
                 agent_id,
                 old_gateway_str
               ])

      assert {:ok, ^agent_id, ^current_pid, %{gateway_node: ^new_gateway_str}} =
               :erpc.call(web_node, AgentCommandBus, :lookup_online_agent, [
                 "default",
                 agent_id,
                 "mapper"
               ])

      assert {:ok, ^agent_id, ^current_pid, %{gateway_node: ^new_gateway_str}} =
               :erpc.call(web_node, AgentCommandBus, :pick_online_agent, [
                 "default",
                 agent_id,
                 []
               ])

      assert [%{agent_id: ^agent_id, pid: ^current_pid}] =
               :erpc.call(web_node, AgentCommandBus, :list_online_agents_for_assignment, [
                 "default",
                 agent_id
               ])
    end
  end

  test "managed leaf issuance reaches the authenticated session when gateway metadata is text" do
    ensure_distribution!()

    suffix = System.unique_integer([:positive])
    {:ok, peer, gateway} = start_peer(String.to_atom("example_gateway_#{suffix}"))
    on_exit(fn -> stop_peer(peer) end)
    sync_code_paths(gateway)
    start_registry(gateway)

    # Only the remote signing endpoint is a fixture. Registry lookup and the
    # issuer's Erlang RPC execute normally, including the node argument type.
    :erpc.call(gateway, Code, :compile_string, [
      """
      defmodule ServiceRadarAgentGateway.CertIssuer do
        def issue_from_csr(csr, identity, partition, type, opts) do
          send(:persistent_term.get(:managed_issuer_test_owner),
            {:issued, csr, identity, partition, type, opts})
          {:ok, %{certificate_pem: "synthetic certificate"}}
        end
      end
      """
    ])

    :ok = :erpc.call(gateway, :persistent_term, :put, [:managed_issuer_test_owner, self()])
    agent_id = "example-agent-#{suffix}"
    partition = "example-partition"

    # Metadata stays text and is deliberately not the peer's node name. Turning
    # that string into an atom would RPC to a node that is not running and
    # could not return these bundles. Passing the binary itself raises badarg.
    name =
      ProcessRegistry.via(
        {:agent_control, partition, agent_id, gateway},
        %{
          agent_id: agent_id,
          partition_id: partition,
          gateway_node: "text-gateway-metadata"
        }
      )

    assert {:ok, _session} = :erpc.call(gateway, Agent, :start, [Map, :new, [], [name: name]])

    operation = %{
      service: "nats-leaf",
      component_id: "example-leaf",
      host_agent_id: agent_id,
      partition_id: partition,
      server_hosts: ["leaf.example.com"],
      requested_by: "example-operator",
      csrs: %{
        "local_server" => %{"csr_der" => Base.encode64("synthetic server CSR")},
        "upstream_client" => %{"csr_der" => Base.encode64("synthetic upstream CSR")}
      }
    }

    assert {:ok,
            %{
              "local_server" => %{certificate_pem: "synthetic certificate"},
              "upstream_client" => %{certificate_pem: "synthetic certificate"}
            }} = :erpc.call(gateway, ManagedComponentCertificateIssuer, :issue, [operation])

    assert_receive {:issued, "synthetic server CSR", "example-leaf-server", ^partition,
                    :nats_leaf_server, server_opts}

    assert server_opts[:authorized_component_id] == "example-leaf-server"
    assert server_opts[:authorized_partition_id] == partition
    assert server_opts[:server_hosts] == ["leaf.example.com"]

    assert_receive {:issued, "synthetic upstream CSR", "example-leaf", ^partition, :nats_leaf,
                    upstream_opts}

    assert upstream_opts[:authorized_component_id] == "example-leaf"
    assert upstream_opts[:audit_actor] == %{id: "example-operator"}

    missing_agent_id = "example-agent-missing-#{suffix}"
    missing = %{operation | host_agent_id: missing_agent_id}

    assert {:error, {:agent_offline, ^missing_agent_id}} =
             :erpc.call(gateway, ManagedComponentCertificateIssuer, :issue, [missing])

    refute_received {:issued, _, _, _, _, _}
  end

  defp ensure_distribution! do
    if !Node.alive?() do
      case System.cmd("epmd", ["-daemon"]) do
        {_output, 0} -> :ok
        {output, code} -> flunk("failed to start epmd (#{code}): #{output}")
      end

      assert {:ok, _pid} = :net_kernel.start([:agent_command_bus_rpc, :shortnames])
    end

    Node.set_cookie(:agent_command_bus_rpc_test)
  end

  defp start_peer(name) do
    :peer.start_link(%{
      name: name,
      args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
    })
  end

  defp sync_code_paths(node) do
    assert :ok = :erpc.call(node, :code, :add_paths, [:code.get_path()])
  end

  defp start_registry(node) do
    assert {:ok, _apps} = :erpc.call(node, Application, :ensure_all_started, [:horde])

    assert {:ok, _pid} =
             :erpc.call(
               node,
               ServiceRadar.RegistrySyncHelper,
               :start_registry_unlinked,
               [ProcessRegistry]
             )
  end

  defp stop_peer(peer) do
    if Process.alive?(peer), do: :peer.stop(peer)
  catch
    :exit, _reason -> :ok
  end

  defp eventually(fun, attempts \\ 40)
  defp eventually(_fun, 0), do: false

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(50)
      eventually(fun, attempts - 1)
    end
  end
end

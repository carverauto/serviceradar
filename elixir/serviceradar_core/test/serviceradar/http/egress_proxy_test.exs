defmodule ServiceRadar.HTTP.EgressProxyTest do
  # Not async: one test sets the :egress_proxy application env.
  use ExUnit.Case, async: false

  alias Req.Request
  alias ServiceRadar.Application.Children
  alias ServiceRadar.HTTP.EgressClient
  alias ServiceRadar.HTTP.EgressProxy
  alias ServiceRadar.Observability.OutboundFeedPolicy

  describe "parse/1" do
    test "blank is unset" do
      assert EgressProxy.parse(nil) == nil
      assert EgressProxy.parse("") == nil
    end

    test "http URL with an explicit port" do
      assert EgressProxy.parse("http://smokescreen.egress.svc.cluster.local:4750") == %{
               scheme: :http,
               host: "smokescreen.egress.svc.cluster.local",
               port: 4750
             }
    end

    test "http URL without a port defaults to 80" do
      assert EgressProxy.parse("http://proxy.internal") == %{
               scheme: :http,
               host: "proxy.internal",
               port: 80
             }
    end

    test "HTTPS is rejected" do
      assert_raise ArgumentError, ~r/not HTTPS/, fn ->
        EgressProxy.parse("https://smokescreen.egress.svc:4750")
      end
    end

    test "garbage is rejected" do
      assert_raise ArgumentError, ~r/HTTP CONNECT proxy URL/, fn ->
        EgressProxy.parse("not-a-url")
      end
    end
  end

  describe "from_env/1" do
    test "reads SERVICERADAR_EGRESS_PROXY" do
      env = %{"SERVICERADAR_EGRESS_PROXY" => "http://smokescreen.egress:4750"}

      assert EgressProxy.from_env(env) == %{
               scheme: :http,
               host: "smokescreen.egress",
               port: 4750
             }
    end

    test "missing variable is unset" do
      assert EgressProxy.from_env(%{}) == nil
    end
  end

  describe "finch_pools/0" do
    test "installs CAStore when it is available" do
      pools = EgressProxy.finch_pools()

      if Code.ensure_loaded?(CAStore) and function_exported?(CAStore, :file_path, 0) do
        assert %{default: [conn_opts: opts]} = pools
        assert opts[:transport_opts][:cacertfile] == CAStore.file_path()
        refute Keyword.has_key?(opts, :proxy)
      else
        assert pools == nil
      end
    end

    # The shared pool never receives the egress proxy. It serves in-cluster and
    # operator-configured targets that the proxy may deny
    # (`ServiceRadar.HTTP.EgressProxy`). External hosts go through EgressClient.
    test "a configured egress proxy is never installed on the shared pool" do
      previous = Application.fetch_env(:serviceradar_core, :egress_proxy)

      Application.put_env(:serviceradar_core, :egress_proxy, %{
        scheme: :http,
        host: "smokescreen.egress.svc.cluster.local",
        port: 4750
      })

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:serviceradar_core, :egress_proxy, value)
          :error -> Application.delete_env(:serviceradar_core, :egress_proxy)
        end
      end)

      conn_opts = get_in(EgressProxy.finch_pools() || %{}, [:default, :conn_opts]) || []

      refute Keyword.has_key?(conn_opts, :proxy)
    end
  end

  describe "req_opts/1" do
    test "uses the named Finch pool without connect_options" do
      opts = EgressProxy.req_opts(15_000)

      assert Keyword.get(opts, :finch) == [name: ServiceRadar.Finch]
      assert Keyword.get(opts, :receive_timeout) == 15_000
      assert Keyword.get(opts, :retry) == false
      refute Keyword.has_key?(opts, :connect_options)

      request = Req.new(opts ++ [url: "https://example.invalid/"])
      assert Request.get_option(request, :finch) == [name: ServiceRadar.Finch]
      refute Request.get_option(request, :connect_options)
    end

    test "Req raises when a named Finch is combined with connect_options" do
      request =
        Req.new(
          url: "https://example.invalid/",
          finch: [name: ServiceRadar.Finch],
          connect_options: [timeout: 1_000]
        )

      assert_raise ArgumentError, ~r/cannot set both :finch and :connect_options/, fn ->
        Request.run_request(request)
      end
    end
  end

  describe "shared pool child specification and outbound routing" do
    test "finch_child/0 builds the direct shared pool without installing an egress proxy" do
      put_app_env(:egress_proxy, %{
        scheme: :http,
        host: "smokescreen.egress.svc.cluster.local",
        port: 4750
      })

      put_app_env(:http_client_enabled, true)

      assert {Finch, opts} = Children.finch_child()
      assert Keyword.fetch!(opts, :name) == ServiceRadar.Finch
      assert Keyword.get(opts, :pools) == EgressProxy.finch_pools()

      conn_opts = get_in(opts, [:pools, :default, :conn_opts]) || []
      refute Keyword.has_key?(conn_opts, :proxy)

      put_app_env(:http_client_enabled, false)
      assert Children.finch_child() == nil
    end

    test "shared pool connects directly while EgressClient tunnels through the proxy" do
      proxy =
        start_recording_server(
          "HTTP/1.1 407 Proxy Refused\r\ncontent-length: 0\r\n\r\n",
          :proxy_hit
        )

      origin =
        start_recording_server(
          "HTTP/1.1 200 OK\r\ncontent-length: 6\r\n\r\ndirect",
          :direct_hit
        )

      closed_port = reserve_closed_port()
      profile = :"egress_proxy_test_#{System.unique_integer([:positive])}"
      pool_name = :"egress_proxy_test_finch_#{System.unique_integer([:positive])}"

      on_exit(fn ->
        proxy.stop.()
        origin.stop.()
        :inets.stop(:httpc, profile)
      end)

      put_app_env(:egress_proxy, %{scheme: :http, host: "127.0.0.1", port: proxy.port})
      put_app_env(:http_client_enabled, true)

      {Finch, child_opts} = Children.finch_child()
      start_supervised!({Finch, Keyword.put(child_opts, :name, pool_name)})

      assert OutboundFeedPolicy.req_opts(5_000) == EgressProxy.req_opts(5_000)

      direct_opts = Keyword.put(EgressProxy.req_opts(5_000), :finch, name: pool_name)

      assert {:ok, %Req.Response{status: 200, body: "direct"}} =
               Req.get("http://127.0.0.1:#{origin.port}/health", direct_opts)

      assert_receive {:direct_hit, direct_request}
      assert direct_request =~ "GET /health "
      refute_receive {:proxy_hit, _}

      assert {:error, _reason} =
               Req.get("https://127.0.0.1:#{closed_port}/artifact", direct_opts)

      refute_receive {:proxy_hit, _}

      _ =
        EgressClient.head(
          "https://127.0.0.1:#{closed_port}/artifact",
          profile: profile,
          receive_timeout: 5_000
        )

      assert_receive {:proxy_hit, connect_request}
      assert connect_request =~ "CONNECT 127.0.0.1:#{closed_port} "
      refute_receive {:direct_hit, _}
    end
  end

  defp put_app_env(key, value) do
    previous = Application.fetch_env(:serviceradar_core, key)
    Application.put_env(:serviceradar_core, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:serviceradar_core, key, old)
        :error -> Application.delete_env(:serviceradar_core, key)
      end
    end)
  end

  defp reserve_closed_port do
    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp start_recording_server(reply, tag) do
    parent = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :raw,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listener)
    pid = spawn_link(fn -> accept_loop(listener, parent, tag, reply) end)

    %{
      port: port,
      stop: fn ->
        :gen_tcp.close(listener)
        Process.unlink(pid)
        Process.exit(pid, :shutdown)
      end
    }
  end

  defp accept_loop(listener, parent, tag, reply) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        case :gen_tcp.recv(socket, 0, 5_000) do
          {:ok, data} ->
            send(parent, {tag, data})
            _ = :gen_tcp.send(socket, reply)

          {:error, _} ->
            :ok
        end

        :gen_tcp.close(socket)
        accept_loop(listener, parent, tag, reply)

      {:error, :closed} ->
        :ok

      {:error, _} ->
        accept_loop(listener, parent, tag, reply)
    end
  end
end

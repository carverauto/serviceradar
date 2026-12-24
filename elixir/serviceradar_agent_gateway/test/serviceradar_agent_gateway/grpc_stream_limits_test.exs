defmodule ServiceRadarAgentGateway.GrpcStreamLimitsTest do
  @moduledoc """
  Runs the edge listener's real gRPC options, with a small limit, against a live server.
  """
  use ExUnit.Case, async: false

  alias Monitoring.AgentGatewayService.Stub
  alias ServiceRadarAgentGateway.Application, as: GatewayApplication
  alias ServiceRadarAgentGateway.CameraMediaServer
  alias ServiceRadarAgentGateway.TestSupport.CameraMediaAdapterStub
  alias ServiceRadarAgentGateway.TestSupport.CameraMediaForwarderStub
  alias ServiceRadarAgentGateway.TestSupport.CameraMediaIdentityResolverStub
  alias ServiceRadarAgentGateway.TestSupport.CameraMediaSessionTrackerStub
  alias ServiceRadarAgentGateway.TestSupport.StreamLimitsTestEndpoint

  @max_bytes 4_096
  @resource_exhausted GRPC.Status.resource_exhausted()

  setup do
    previous_env = System.get_env("GATEWAY_GRPC_MAX_BODY_SIZE_BYTES")
    previous_message_limit = Application.fetch_env(:grpc, :max_message_length)
    System.put_env("GATEWAY_GRPC_MAX_BODY_SIZE_BYTES", Integer.to_string(@max_bytes))

    on_exit(fn ->
      if previous_env,
        do: System.put_env("GATEWAY_GRPC_MAX_BODY_SIZE_BYTES", previous_env),
        else: System.delete_env("GATEWAY_GRPC_MAX_BODY_SIZE_BYTES")

      case previous_message_limit do
        {:ok, limit} -> Application.put_env(:grpc, :max_message_length, limit)
        :error -> Application.delete_env(:grpc, :max_message_length)
      end
    end)
  end

  describe "the edge listener" do
    setup do
      {:ok, _} = Application.ensure_all_started(:grpc)
      {:ok, _} = Application.ensure_all_started(:cowboy)
      {:ok, _} = Application.ensure_all_started(:gun)

      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :ok = :gen_tcp.close(socket)

      opts =
        port
        |> GatewayApplication.edge_grpc_server_opts(nil)
        |> Keyword.put(:endpoint, StreamLimitsTestEndpoint)
        |> Keyword.update!(:adapter_opts, &(&1 |> Keyword.delete(:cred) |> Keyword.put(:ip, {127, 0, 0, 1})))

      start_supervised!({GRPC.Server.Supervisor, opts})

      %{port: port}
    end

    test "keeps a stream open after its messages add up to more than the limit", %{port: port} do
      {:ok, channel} = GRPC.Stub.connect("127.0.0.1:#{port}")
      on_exit(fn -> GRPC.Stub.disconnect(channel) end)
      stream = Stub.control_stream(channel)

      for index <- 1..12 do
        ack = %Monitoring.CommandAck{command_id: "command-#{index}", message: String.duplicate("m", 1_000)}
        request = %Monitoring.ControlStreamRequest{payload: {:command_ack, ack}}
        GRPC.Stub.send_request(stream, request, end_stream: index == 12)
      end

      {:ok, replies} = GRPC.Stub.recv(stream)
      replies = Enum.to_list(replies)

      assert length(replies) == 12
      assert Enum.all?(replies, &match?({:ok, %Monitoring.ControlStreamResponse{}}, &1))
    end

    test "refuses one streamed message over the limit when its length arrives", %{port: port} do
      assert {"8", message} = raw_call(port, "ControlStream", :nofin, <<0, @max_bytes + 1::32>>)
      assert message =~ "message is too large"
    end

    test "refuses a unary body over the limit, whatever its message length says", %{port: port} do
      hello = Monitoring.AgentHelloRequest.encode(%Monitoring.AgentHelloRequest{agent_id: "agent-1"})
      framed = <<0, byte_size(hello)::32, hello::binary>>

      assert {"0", _message} = raw_call(port, "Hello", :fin, framed)
      assert {"8", message} = raw_call(port, "Hello", :fin, framed <> :binary.copy(<<0>>, @max_bytes))
      assert message =~ "body too large"
    end
  end

  test "a camera upload, which is collected before it is forwarded, keeps a total limit" do
    put_gateway_env(:camera_media_forwarder, CameraMediaForwarderStub)
    put_gateway_env(:camera_media_session_tracker_module, CameraMediaSessionTrackerStub)
    put_gateway_env(:camera_media_identity_resolver, CameraMediaIdentityResolverStub)
    put_gateway_env(:camera_media_server_test_pid, self())
    put_gateway_env(:camera_media_session_tracker_record_result, {:ok, %{ingress_pid: self()}})
    put_gateway_env(:camera_media_forwarder_upload_result, {:ok, %Camera.UploadMediaResponse{received: true}})

    chunk = %Camera.MediaChunk{
      relay_session_id: "relay-upload-limit-1",
      media_ingest_id: "media-upload-limit-1",
      agent_id: "agent-1",
      sequence: 1,
      payload: :binary.copy(<<0>>, 1_000)
    }

    upload = &CameraMediaServer.upload_media(&1, %{adapter: CameraMediaAdapterStub, payload: :test})

    assert %Camera.UploadMediaResponse{received: true} = upload.([chunk])
    assert_received {:upload_media, [^chunk]}

    error = assert_raise GRPC.RPCError, fn -> upload.(List.duplicate(chunk, 5)) end
    assert error.status == @resource_exhausted
    refute_received {:upload_media, _chunks}
  end

  # GRPC.Stub applies the same limit setting to what it sends, so a request the server has to
  # refuse is written without it. Returns the call's gRPC status and message.
  defp raw_call(port, method, fin, body) do
    {:ok, connection} = :gun.open(~c"127.0.0.1", port, %{protocols: [:http2]})
    {:ok, :http2} = :gun.await_up(connection)

    headers = [{"content-type", "application/grpc"}, {"te", "trailers"}]
    request = :gun.post(connection, "/monitoring.AgentGatewayService/#{method}", headers)
    :ok = :gun.data(connection, request, fin, body)
    result = grpc_status(connection, request)
    :gun.close(connection)

    result
  end

  defp grpc_status(connection, request) do
    case :gun.await(connection, request) do
      {:response, :fin, 200, headers} -> status_and_message(headers)
      {:trailers, trailers} -> status_and_message(trailers)
      {:response, :nofin, 200, _headers} -> grpc_status(connection, request)
      {:data, _fin, _data} -> grpc_status(connection, request)
    end
  end

  defp status_and_message(headers) do
    {_, status} = List.keyfind(headers, "grpc-status", 0)
    {_, message} = List.keyfind(headers, "grpc-message", 0, {"grpc-message", ""})
    {status, URI.decode(message)}
  end

  defp put_gateway_env(key, value) do
    previous = Application.fetch_env(:serviceradar_agent_gateway, key)
    Application.put_env(:serviceradar_agent_gateway, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:serviceradar_agent_gateway, key, previous)
        :error -> Application.delete_env(:serviceradar_agent_gateway, key)
      end
    end)
  end
end

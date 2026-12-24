defmodule UplinkBench.StreamMediaServer do
  @moduledoc """
  Phase 0 prototype of the gateway's `StreamMedia` handler: one process per
  camera reads a message, calls the relay's ingress on core and waits, so a slow
  core is felt by the agent through HTTP/2 flow control.

  It has no admission, settings, session tracker or certificate expiry check.
  """

  use GRPC.Server, service: Camera.Prototype.V1.CameraMediaPrototypeService.Service

  alias Camera.Prototype.V1.MediaAck
  alias Camera.Prototype.V1.MediaClientMessage
  alias Camera.Prototype.V1.MediaClose
  alias Camera.Prototype.V1.MediaServerMessage
  alias ServiceRadarAgentGateway.CameraMediaForwarder
  alias ServiceRadarAgentGateway.ComponentIdentityResolver
  alias ServiceRadarAgentGateway.MediaIdentity

  @max_chunk_bytes 1_048_576
  @ack_interval_ms 1_000

  def stream_media(request_stream, stream) do
    Enum.reduce_while(request_stream, :opening, fn %MediaClientMessage{message: message}, session ->
      handle_message(message, session, stream)
    end)

    stream
  end

  defp handle_message({:open, request}, :opening, stream) do
    identity = MediaIdentity.extract_identity_from_stream(stream, ComponentIdentityResolver, "uplink prototype")
    agent_id = MediaIdentity.required_agent_id(request.agent_id)
    MediaIdentity.enforce_component_identity!(identity, agent_id, [:agent])

    request = %{request | agent_id: agent_id, gateway_id: MediaIdentity.gateway_id()}
    {response, %{ingress_pid: ingress_pid}} = opened!(CameraMediaForwarder.open_relay_session(request))
    reply(stream, {:opened, response})

    {:cont,
     %{
       relay_session_id: request.relay_session_id,
       media_ingest_id: response.media_ingest_id,
       agent_id: agent_id,
       ingress_pid: ingress_pid,
       sent_bytes: 0,
       acked_at_ms: now_ms()
     }}
  end

  defp handle_message({:chunk, chunk}, %{ingress_pid: ingress_pid} = session, stream) do
    if byte_size(chunk.payload) > @max_chunk_bytes do
      raise GRPC.RPCError, status: :resource_exhausted, message: "media chunk exceeded max size #{@max_chunk_bytes}"
    end

    chunk = %{
      chunk
      | relay_session_id: session.relay_session_id,
        media_ingest_id: session.media_ingest_id,
        agent_id: session.agent_id
    }

    case CameraMediaForwarder.upload_media([chunk], ingress_pid: ingress_pid, timeout: :infinity) do
      {:ok, %Camera.UploadMediaResponse{received: true}} ->
        session = %{session | sent_bytes: session.sent_bytes + byte_size(chunk.payload)}
        {:cont, ack_when_due(session, chunk.sequence, stream)}

      other ->
        raise GRPC.RPCError, status: :aborted, message: "core stopped the relay: #{failure(other)}"
    end
  end

  defp handle_message({:close, %MediaClose{reason: reason}}, %{ingress_pid: ingress_pid} = session, stream) do
    request = %Camera.CloseRelaySessionRequest{
      relay_session_id: session.relay_session_id,
      media_ingest_id: session.media_ingest_id,
      agent_id: session.agent_id,
      reason: reason
    }

    _ = CameraMediaForwarder.close_relay_session(request, ingress_pid: ingress_pid)
    reply(stream, {:close, %MediaClose{reason: reason}})
    {:halt, :closed}
  end

  defp handle_message(_message, _session, _stream) do
    raise GRPC.RPCError, status: :invalid_argument, message: "unexpected message on the media stream"
  end

  defp opened!({:ok, response, metadata}), do: {response, metadata}

  defp opened!({:error, reason}) do
    raise GRPC.RPCError, status: :aborted, message: "core refused the relay: #{inspect(reason)}"
  end

  # The heartbeat renews the relay's lease on core, which the acknowledgement reports.
  defp ack_when_due(session, sequence, stream) do
    now_ms = now_ms()

    if now_ms - session.acked_at_ms < @ack_interval_ms do
      session
    else
      heartbeat = %Camera.RelayHeartbeat{
        relay_session_id: session.relay_session_id,
        media_ingest_id: session.media_ingest_id,
        agent_id: session.agent_id,
        last_sequence: sequence,
        sent_bytes: session.sent_bytes
      }

      case CameraMediaForwarder.heartbeat(heartbeat, ingress_pid: session.ingress_pid) do
        {:ok, %Camera.RelayHeartbeatAck{accepted: true, lease_expires_at_unix: lease_expires_at_unix}} ->
          reply(stream, {:ack, %MediaAck{last_sequence: sequence, lease_expires_at_unix: lease_expires_at_unix}})
          %{session | acked_at_ms: now_ms}

        other ->
          raise GRPC.RPCError, status: :aborted, message: "core ended the lease: #{failure(other)}"
      end
    end
  end

  # Never the whole term: it can hold media.
  defp failure({:ok, %{message: message}}), do: message
  defp failure({:error, reason}) when is_atom(reason), do: Atom.to_string(reason)
  defp failure(_other), do: "unknown"

  defp reply(stream, message), do: GRPC.Server.send_reply(stream, %MediaServerMessage{message: message})

  defp now_ms, do: System.monotonic_time(:millisecond)
end

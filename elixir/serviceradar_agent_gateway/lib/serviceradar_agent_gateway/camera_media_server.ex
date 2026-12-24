defmodule ServiceRadarAgentGateway.CameraMediaServer do
  @moduledoc """
  gRPC service that accepts camera media relay traffic from edge agents.

  This service is separate from monitoring status/results transport. The gateway
  authenticates the edge session, tracks relay lifecycle, and prepares media for
  forwarding to core-elx.
  """

  use GRPC.Server, service: Camera.CameraMediaService.Service

  import ServiceRadarAgentGateway.MediaIdentity,
    only: [
      enforce_component_identity!: 3,
      gateway_id: 0,
      required_agent_id: 1,
      required_string: 2,
      resolve_partition: 1
    ]

  alias ServiceRadarAgentGateway.CameraMediaForwarder
  alias ServiceRadarAgentGateway.CameraMediaSessionTracker
  alias ServiceRadarAgentGateway.ComponentIdentityResolver
  alias ServiceRadarAgentGateway.MediaIdentity

  require Logger

  # UniFi Protect high-profile keyframes can exceed 256 KiB when relayed as a
  # single Annex B access unit. Keep the per-frame limit comfortably below the
  # default gRPC message ceiling while allowing intact frames through.
  @max_chunk_bytes 1_048_576
  @agent_gateway_component_types [:agent]

  # Relay-level failures use :aborted, never :unavailable. Agents treat
  # :unavailable as loss of the gateway connection and tear it down; a relay
  # whose core side closed or failed must not cost the agent its connection.
  @relay_closed_message "relay session closed; drain"

  @typep open_relay_session_request :: %Camera.OpenRelaySessionRequest{}
  @typep open_relay_session_response :: %Camera.OpenRelaySessionResponse{}
  @typep upload_media_response :: %Camera.UploadMediaResponse{}
  @typep relay_heartbeat :: %Camera.RelayHeartbeat{}
  @typep relay_heartbeat_ack :: %Camera.RelayHeartbeatAck{}
  @typep close_relay_session_request :: %Camera.CloseRelaySessionRequest{}
  @typep close_relay_session_response :: %Camera.CloseRelaySessionResponse{}

  @spec open_relay_session(open_relay_session_request(), GRPC.Server.Stream.t()) ::
          open_relay_session_response()
  def open_relay_session(%Camera.OpenRelaySessionRequest{} = request, stream) do
    agent_id = required_agent_id(request.agent_id)
    identity = extract_identity_from_stream(stream)
    enforce_component_identity!(identity, agent_id, @agent_gateway_component_types)
    partition_id = resolve_partition(identity)

    if String.trim(request.lease_token || "") == "" do
      raise GRPC.RPCError, status: :invalid_argument, message: "lease_token is required"
    end

    upstream_request = %{
      request
      | agent_id: agent_id,
        gateway_id: gateway_id()
    }

    relay_session_id = required_string(request.relay_session_id, "relay_session_id")
    camera_source_id = required_string(request.camera_source_id, "camera_source_id")
    stream_profile_id = required_string(request.stream_profile_id, "stream_profile_id")

    {:ok, upstream_response, forward_metadata} = forward_open_relay_session(upstream_request)

    session_attrs = %{
      relay_session_id: relay_session_id,
      media_ingest_id: upstream_response.media_ingest_id,
      ingress_pid: Map.get(forward_metadata, :ingress_pid),
      core_node: Map.get(forward_metadata, :core_node),
      agent_id: agent_id,
      gateway_id: gateway_id(),
      partition_id: partition_id,
      camera_source_id: camera_source_id,
      stream_profile_id: stream_profile_id,
      lease_token: request.lease_token,
      codec_hint: request.codec_hint,
      container_hint: request.container_hint,
      lease_expires_at_unix: upstream_response.lease_expires_at_unix
    }

    session =
      case session_tracker().open_session(session_attrs) do
        {:ok, session} ->
          session

        {:error, :already_exists} ->
          best_effort_close_upstream(
            relay_session_id,
            upstream_response.media_ingest_id,
            agent_id,
            "duplicate relay session",
            ingress_pid: Map.get(forward_metadata, :ingress_pid)
          )

          raise GRPC.RPCError, status: :already_exists, message: "relay session already exists"

        {:error, {:limit_exceeded, limit_kind, limit}} ->
          best_effort_close_upstream(
            relay_session_id,
            upstream_response.media_ingest_id,
            agent_id,
            "gateway relay capacity exceeded",
            ingress_pid: Map.get(forward_metadata, :ingress_pid)
          )

          raise GRPC.RPCError,
            status: :resource_exhausted,
            message: capacity_error_message(limit_kind, limit)
      end

    Logger.info(
      "Opened camera relay session #{session.relay_session_id} for agent #{agent_id} camera=#{session.camera_source_id} profile=#{session.stream_profile_id}"
    )

    %Camera.OpenRelaySessionResponse{
      accepted: true,
      message: upstream_response.message,
      media_ingest_id: session.media_ingest_id,
      max_chunk_bytes: upstream_response.max_chunk_bytes || @max_chunk_bytes,
      lease_expires_at_unix: session.lease_expires_at_unix
    }
  rescue
    error in ArgumentError ->
      reraise GRPC.RPCError.exception(status: :invalid_argument, message: Exception.message(error)),
              __STACKTRACE__
  end

  @spec upload_media(Enumerable.t(), GRPC.Server.Stream.t()) :: upload_media_response()
  def upload_media(request_stream, stream) do
    identity = extract_identity_from_stream(stream)

    {:ok, session_ref} =
      Agent.start_link(fn -> %{relay_session_id: nil, media_ingest_id: nil, agent_id: nil} end)

    try do
      request_stream
      |> Stream.transform(0, &within_upload_budget!/2)
      |> Enum.map(fn
        %Camera.MediaChunk{} = chunk ->
          {chunk, ingress_pid, agent_id} = handle_media_chunk(chunk, identity)

          Agent.update(session_ref, fn _state ->
            %{
              relay_session_id: chunk.relay_session_id,
              media_ingest_id: chunk.media_ingest_id,
              ingress_pid: ingress_pid,
              agent_id: agent_id
            }
          end)

          chunk

        other ->
          other
      end)
      |> forwarder().upload_media(ingress_pid: ingress_pid(session_ref))
      |> case do
        {:ok, %Camera.UploadMediaResponse{} = response} ->
          maybe_mark_upload_closing(session_ref, response.message)
          response

        {:error, :relay_closed} ->
          %Camera.UploadMediaResponse{received: false, message: @relay_closed_message}

        {:error, %GRPC.RPCError{} = error} ->
          raise relay_rpc_error(error)

        {:error, reason} ->
          raise GRPC.RPCError,
            status: :aborted,
            message: "failed to forward media stream: #{inspect(reason)}"
      end
    after
      Agent.stop(session_ref, :normal)
    end
  end

  @spec heartbeat(relay_heartbeat(), GRPC.Server.Stream.t()) :: relay_heartbeat_ack()
  def heartbeat(request, stream) do
    agent_id = required_agent_id(request.agent_id)
    identity = extract_identity_from_stream(stream)
    enforce_component_identity!(identity, agent_id, @agent_gateway_component_types)

    relay_session_id = required_string(request.relay_session_id, "relay_session_id")
    media_ingest_id = required_string(request.media_ingest_id, "media_ingest_id")

    with {:ok, forwarding_session} <- forwarding_session(relay_session_id, media_ingest_id, agent_id),
         {:ok, upstream_ack} <-
           heartbeat_upstream(request, Map.get(forwarding_session, :ingress_pid)),
         {:ok, _session} <-
           maybe_mark_closing(relay_session_id, media_ingest_id, agent_id, %{
             close_reason: gateway_drain_reason(upstream_ack.message)
           }),
         {:ok, session} <-
           session_tracker().heartbeat(relay_session_id, media_ingest_id, agent_id, %{
             last_sequence: request.last_sequence,
             sent_bytes: request.sent_bytes,
             lease_expires_at_unix: upstream_ack.lease_expires_at_unix
           }) do
      %Camera.RelayHeartbeatAck{
        accepted: true,
        lease_expires_at_unix: session.lease_expires_at_unix || upstream_ack.lease_expires_at_unix,
        message: upstream_ack.message
      }
    else
      {:error, %GRPC.RPCError{} = error} ->
        raise relay_rpc_error(error)

      {:error, :not_found} ->
        raise GRPC.RPCError, status: :not_found, message: "relay session not found"

      {:error, :media_ingest_mismatch} ->
        raise GRPC.RPCError, status: :permission_denied, message: "media_ingest_id mismatch"

      {:error, :agent_id_mismatch} ->
        raise GRPC.RPCError, status: :permission_denied, message: "relay session owner mismatch"

      {:error, :relay_closed} ->
        %Camera.RelayHeartbeatAck{accepted: false, message: @relay_closed_message}

      {:error, reason} ->
        raise GRPC.RPCError, status: :aborted, message: "failed to heartbeat upstream relay session: #{inspect(reason)}"
    end
  end

  @spec close_relay_session(close_relay_session_request(), GRPC.Server.Stream.t()) ::
          close_relay_session_response()
  def close_relay_session(request, stream) do
    agent_id = required_agent_id(request.agent_id)
    identity = extract_identity_from_stream(stream)
    enforce_component_identity!(identity, agent_id, @agent_gateway_component_types)

    relay_session_id = required_string(request.relay_session_id, "relay_session_id")
    media_ingest_id = required_string(request.media_ingest_id, "media_ingest_id")

    with {:ok, forwarding_session} <- forwarding_session(relay_session_id, media_ingest_id, agent_id),
         {:ok, %Camera.CloseRelaySessionResponse{} = upstream_response} <-
           close_upstream(request, Map.get(forwarding_session, :ingress_pid)) do
      case session_tracker().close_session(relay_session_id, media_ingest_id, agent_id, %{reason: request.reason}) do
        :ok ->
          %Camera.CloseRelaySessionResponse{closed: true, message: upstream_response.message}

        {:error, :not_found} ->
          raise GRPC.RPCError, status: :not_found, message: "relay session not found"

        {:error, :media_ingest_mismatch} ->
          raise GRPC.RPCError, status: :permission_denied, message: "media_ingest_id mismatch"

        {:error, :agent_id_mismatch} ->
          raise GRPC.RPCError, status: :permission_denied, message: "relay session owner mismatch"
      end
    else
      {:error, %GRPC.RPCError{} = error} ->
        raise relay_rpc_error(error)

      {:error, :not_found} ->
        raise GRPC.RPCError, status: :not_found, message: "relay session not found"

      {:error, :media_ingest_mismatch} ->
        raise GRPC.RPCError, status: :permission_denied, message: "media_ingest_id mismatch"

      {:error, :agent_id_mismatch} ->
        raise GRPC.RPCError, status: :permission_denied, message: "relay session owner mismatch"

      {:error, reason} ->
        raise GRPC.RPCError, status: :aborted, message: "failed to close upstream relay session: #{inspect(reason)}"
    end
  end

  # One upload is collected before it is forwarded, so it needs a limit of its own:
  # the gRPC server bounds a message, not a stream.
  defp within_upload_budget!(chunk, uploaded_bytes) do
    uploaded_bytes = uploaded_bytes + :erlang.external_size(chunk)
    max_bytes = ServiceRadarAgentGateway.Application.edge_grpc_max_body_size()

    if uploaded_bytes > max_bytes do
      raise GRPC.RPCError,
        status: :resource_exhausted,
        message: "media upload exceeded max size #{max_bytes}"
    end

    {[chunk], uploaded_bytes}
  end

  defp handle_media_chunk(chunk, identity) do
    agent_id = required_agent_id(chunk.agent_id)
    enforce_component_identity!(identity, agent_id, @agent_gateway_component_types)

    relay_session_id = required_string(chunk.relay_session_id, "relay_session_id")
    media_ingest_id = required_string(chunk.media_ingest_id, "media_ingest_id")

    if byte_size(chunk.payload || <<>>) > @max_chunk_bytes do
      raise GRPC.RPCError,
        status: :resource_exhausted,
        message: "media chunk exceeded max size #{@max_chunk_bytes}"
    end

    case session_tracker().record_chunk(relay_session_id, media_ingest_id, agent_id, %{
           sequence: chunk.sequence,
           payload: chunk.payload || <<>>
         }) do
      {:ok, session} ->
        {chunk, Map.get(session, :ingress_pid), agent_id}

      {:error, :not_found} ->
        raise GRPC.RPCError, status: :not_found, message: "relay session not found"

      {:error, :media_ingest_mismatch} ->
        raise GRPC.RPCError, status: :permission_denied, message: "media_ingest_id mismatch"

      {:error, :agent_id_mismatch} ->
        raise GRPC.RPCError, status: :permission_denied, message: "relay session owner mismatch"
    end
  end

  # The core side may already have ended the relay (a lapsed lease or a lost
  # media pipeline); the close still has to release the gateway session.
  defp close_upstream(request, ingress_pid) do
    case forwarder().close_relay_session(request, ingress_pid: ingress_pid) do
      {:error, :relay_closed} ->
        {:ok, %Camera.CloseRelaySessionResponse{closed: true, message: "core relay session already closed"}}

      other ->
        other
    end
  end

  defp heartbeat_upstream(request, ingress_pid) do
    case forwarder().heartbeat(request, ingress_pid: ingress_pid) do
      {:error, {:invalid_status, status}} when status in [:closing, "closing"] ->
        {:ok,
         %Camera.RelayHeartbeatAck{
           accepted: true,
           message: "core heartbeat accepted during relay drain"
         }}

      {:error, {:invalid_status, status}} when status in [:closed, "closed"] ->
        {:error, :relay_closed}

      other ->
        other
    end
  end

  defp forwarder do
    Application.get_env(:serviceradar_agent_gateway, :camera_media_forwarder, CameraMediaForwarder)
  end

  defp forward_open_relay_session(request) do
    case forwarder().open_relay_session(request) do
      {:ok, %Camera.OpenRelaySessionResponse{} = response, metadata} ->
        {:ok, response, metadata}

      {:ok, %Camera.OpenRelaySessionResponse{} = response} ->
        {:ok, response, %{}}

      {:error, %GRPC.RPCError{} = error} ->
        raise relay_rpc_error(error)

      {:error, reason} ->
        raise GRPC.RPCError, status: :aborted, message: "failed to open upstream relay session: #{inspect(reason)}"
    end
  end

  defp best_effort_close_upstream(relay_session_id, media_ingest_id, agent_id, reason, opts) do
    case forwarder().close_relay_session(
           %Camera.CloseRelaySessionRequest{
             relay_session_id: relay_session_id,
             media_ingest_id: media_ingest_id,
             agent_id: agent_id,
             reason: reason
           },
           opts
         ) do
      {:ok, _response} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to clean up upstream relay session after gateway admission denial: #{inspect(reason)}")

        :ok
    end
  end

  defp session_tracker do
    Application.get_env(
      :serviceradar_agent_gateway,
      :camera_media_session_tracker_module,
      CameraMediaSessionTracker
    )
  end

  defp identity_resolver do
    Application.get_env(
      :serviceradar_agent_gateway,
      :camera_media_identity_resolver,
      ComponentIdentityResolver
    )
  end

  defp maybe_mark_closing(relay_session_id, media_ingest_id, agent_id, attrs) do
    if draining_message?(Map.get(attrs, :close_reason)) do
      session_tracker().mark_closing(relay_session_id, media_ingest_id, agent_id, attrs)
    else
      session_tracker().fetch_session(relay_session_id, agent_id)
    end
  end

  defp maybe_mark_upload_closing(session_ref, message) do
    if draining_message?(message) do
      %{relay_session_id: relay_session_id, media_ingest_id: media_ingest_id, agent_id: agent_id} =
        Agent.get(session_ref, & &1)

      if is_binary(relay_session_id) and relay_session_id != "" and is_binary(media_ingest_id) and
           media_ingest_id != "" do
        _ =
          session_tracker().mark_closing(relay_session_id, media_ingest_id, agent_id, %{
            close_reason: gateway_drain_reason(message)
          })

        :ok
      else
        :ok
      end
    else
      :ok
    end
  end

  defp draining_message?(message) when is_binary(message) do
    String.contains?(String.downcase(message), "drain")
  end

  defp draining_message?(_message), do: false

  defp gateway_drain_reason(message) when is_binary(message) do
    if draining_message?(message), do: "upstream relay drain"
  end

  defp gateway_drain_reason(_message), do: nil

  defp forwarding_session(relay_session_id, media_ingest_id, agent_id) do
    case session_tracker().fetch_session(relay_session_id, agent_id) do
      {:ok, %{media_ingest_id: ^media_ingest_id} = session} ->
        {:ok, session}

      {:ok, _other} ->
        {:error, :media_ingest_mismatch}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ingress_pid(session_ref) do
    session_ref
    |> Agent.get(&Map.get(&1, :ingress_pid))
    |> case do
      pid when is_pid(pid) -> pid
      _other -> nil
    end
  end

  defp capacity_error_message(:agent, limit) do
    "per-agent relay session limit exceeded (limit=#{limit})"
  end

  defp capacity_error_message(:gateway, limit) do
    "per-gateway relay session limit exceeded (limit=#{limit})"
  end

  defp extract_identity_from_stream(stream) do
    MediaIdentity.extract_identity_from_stream(stream, identity_resolver(), "Camera media")
  end

  # GRPC.RPCError stores the numeric status code. UNAVAILABLE on the wire is
  # what agents read as a lost gateway connection, so a relay-level failure
  # carrying it is rewritten to ABORTED. Every other upstream status and its
  # message pass through. Open, upload, heartbeat, and close all use this.
  defp relay_rpc_error(%GRPC.RPCError{status: status} = error) do
    if status == GRPC.Status.unavailable() do
      GRPC.RPCError.exception(status: :aborted, message: error.message)
    else
      error
    end
  end
end

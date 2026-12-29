defmodule ServiceRadarCoreElx.CameraRelay.WebRTCViewerSession do
  @moduledoc """
  One browser's WebRTC signaling session on a relay.

  Binds the viewer's signaling channel to its Membrane sink: both end with this
  process, whichever of them ends first.

  Browser ICE candidates can arrive before the SDP answer. The WebRTC sink
  cannot apply a candidate without a remote description, so candidates are
  held and forwarded, in order, right after the answer.

  The sink trickles its own candidates after the offer has been returned.
  Every one is kept and returned as `remote_ice_candidates` in each signaling
  response, and `get_session` lets the browser poll for late ones. The
  browser must add them: a relay candidate behind TURN is unreachable until
  the browser has installed a TURN permission for it, and it can only do that
  for a candidate it knows.

  The media goes from the sink straight to the browser, so no socket of the user
  that closes would end it. The session therefore ends itself when the user's
  sign-ins have ended.
  """

  use GenServer, restart: :temporary

  alias Membrane.WebRTC.Signaling
  alias ServiceRadar.Telemetry
  alias ServiceRadar.WebRTC.IceCredentials
  alias ServiceRadarCoreElx.CameraRelay.MediaPorts
  alias ServiceRadarCoreElx.CameraRelay.ViewerStartTiming

  require Logger

  @max_pending_candidates 64
  @max_remote_candidates 64

  def start_link(viewer), do: GenServer.start_link(__MODULE__, viewer, name: viewer.name)

  @impl true
  def init(viewer) do
    {:ok,
     Map.merge(viewer, %{
       signaling_state: "viewer_authorized",
       ice_gathering_state: "gathering",
       answer_sdp: nil,
       offer_sdp: nil,
       remote_candidates: [],
       pending_candidates: [],
       pending_reply_to: nil,
       signaling: nil,
       signaling_monitor_ref: nil,
       expires_at: nil,
       timer_ref: nil,
       offer_timeout_ref: nil,
       timing: ViewerStartTiming.new(viewer)
     })}
  end

  @impl true
  def handle_call({:create_offer, opts}, from, state) do
    :ok = follow_user(opts[:scope], state)

    case MediaPorts.checkout(state.config.media_ports) do
      {:ok, media_options} ->
        create_offer(Keyword.merge(opts, media_options), from, state)

      {:error, reason} ->
        :ok = Telemetry.emit_camera_viewer_refused(%{reason: reason, transport: "membrane_webrtc"})
        ViewerStartTiming.failed(state.timing, reason)
        {:stop, :normal, {:error, reason}, state}
    end
  end

  def handle_call(request, _from, %{relay_session_id: relay_session_id} = state)
      when elem(request, 1) != relay_session_id do
    {:reply, {:error, :viewer_session_not_found}, state}
  end

  def handle_call({:submit_answer, _relay_session_id, answer_sdp}, _from, state) do
    state = refresh(%{state | signaling_state: "answer_applied", answer_sdp: answer_sdp})
    answer = %{"type" => "sdp_answer", "data" => %{"type" => "answer", "sdp" => answer_sdp}}
    :ok = Signaling.signal(state.signaling, answer)
    Enum.each(state.pending_candidates, &signal_candidate(state, &1))
    state = mark(%{state | pending_candidates: []}, :answered)

    {:reply, {:ok, response(state)}, state}
  end

  def handle_call({:add_ice_candidate, _relay_session_id, candidate}, _from, state) do
    state = state |> refresh() |> apply_or_hold_candidate(candidate)
    {:reply, {:ok, response(state)}, state}
  end

  def handle_call({:get_session, _relay_session_id}, _from, state), do: {:reply, {:ok, response(state)}, state}

  def handle_call({:close_session, _relay_session_id, opts}, _from, state) do
    close_reason = close_reason(opts)
    ViewerStartTiming.failed(state.timing, "closed_before_connected")
    release(state, close_reason)

    {:stop, :normal,
     {:ok, %{viewer_session_id: state.viewer_session_id, signaling_state: "closed", close_reason: close_reason}}, state}
  end

  # A connected browser makes no further signaling calls, so idle signaling is
  # not a reason to end a viewer whose media is still flowing. The session
  # follows its sink instead: kept while the pipeline still holds it, closed
  # once it is gone. A browser that vanishes stops answering ICE, the sink's
  # connection fails, and the sink is dropped (ex_ice times a silent pair out
  # after 8 s), so an abandoned viewer still ends. Before the answer no ICE
  # runs and nothing would fail, so an unanswered session still expires idle.
  @impl true
  def handle_info(:expire_session, state) do
    if is_binary(state.answer_sdp) and
         state.config.pipeline_manager.webrtc_viewer_alive?(state.relay_session_id, state.viewer_session_id) do
      {:noreply, refresh(state)}
    else
      ViewerStartTiming.failed(state.timing, "expired")
      stop(state, "webrtc signaling session expired")
    end
  end

  def handle_info(:offer_timeout, %{pending_reply_to: nil} = state), do: {:noreply, state}

  def handle_info(:offer_timeout, %{pending_reply_to: from} = state) do
    ViewerStartTiming.failed(state.timing, "offer_timeout")
    release(state, "webrtc offer timeout")
    GenServer.reply(from, {:error, "camera relay webrtc offer timed out"})
    {:stop, :normal, state}
  end

  def handle_info({:camera_relay_webrtc_connected, viewer_session_id}, %{viewer_session_id: viewer_session_id} = state) do
    state = mark(state, :connected)
    ViewerStartTiming.finished(state.timing)
    {:noreply, state}
  end

  # The viewer's sink crashed inside the relay pipeline (its own crash group);
  # the pipeline already dropped it, so release the signaling side too.
  def handle_info({:camera_relay_member_crashed, :webrtc_viewer, _relay_session_id, _viewer_session_id, reason}, state) do
    connection_failed("Camera relay WebRTC viewer", reason, state)
  end

  def handle_info({:camera_relay_user_ended, _user_id}, state) do
    ViewerStartTiming.failed(state.timing, "sign_in_ended")
    if state.pending_reply_to, do: GenServer.reply(state.pending_reply_to, {:error, "sign-in ended"})
    stop(state, "sign-in ended")
  end

  # The Signaling process stopped on its own, normally because the sink crashed.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{signaling_monitor_ref: ref} = state) do
    connection_failed("Camera relay WebRTC signaling", reason, state)
  end

  def handle_info({:membrane_webrtc_signaling, _pid, %{"type" => type, "data" => data}, _metadata}, state) do
    {:noreply, handle_signal(type, data, state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp follow_user(%{user: %{id: user_id}}, state) when not is_nil(user_id),
    do: state.config.relay_pubsub.subscribe_user(user_id)

  defp follow_user(_scope, _state), do: :ok

  defp create_offer(opts, from, %{config: config} = state) do
    signaling = Signaling.start()
    # Monitored, not linked: a Signaling process stops with its sink's crash
    # reason, and this session has to outlive that to tell the browser.
    monitor_ref = Process.monitor(signaling.pid)
    :ok = Signaling.register_peer(signaling, message_format: :json_data, pid: self())
    offer_timeout_ref = Process.send_after(self(), :offer_timeout, config.offer_timeout_ms)

    state =
      refresh(%{
        state
        | signaling: signaling,
          signaling_monitor_ref: monitor_ref,
          offer_timeout_ref: offer_timeout_ref,
          pending_reply_to: from
      })

    case add_viewer(state, signaling, opts) do
      :ok ->
        :ok =
          config.relay_pubsub.viewer_join(state.relay_session_id, state.viewer_session_id, %{
            transport: "membrane_webrtc",
            signaling_state: state.signaling_state
          })

        {:noreply, mark(state, :sink_added)}

      {:error, reason} ->
        ViewerStartTiming.failed(state.timing, "add_failed")
        close_signaling(state)
        {:stop, :normal, {:error, reason}, state}

      {:exit, _reason} ->
        ViewerStartTiming.failed(state.timing, "add_timeout")
        remove_viewer(state)
        close_signaling(state)
        {:stop, :normal, {:error, :pipeline_unavailable}, state}
    end
  end

  defp handle_signal("sdp_offer", offer, state) do
    _ = Process.cancel_timer(state.offer_timeout_ref)
    state = mark(refresh(%{state | signaling_state: "offer_created", offer_sdp: extract_sdp(offer)}), :offered)
    if state.pending_reply_to, do: GenServer.reply(state.pending_reply_to, {:ok, response(state)})
    %{state | pending_reply_to: nil}
  end

  defp handle_signal("ice_candidate", candidate, state) do
    if end_of_candidates?(candidate) do
      state |> refresh() |> Map.put(:ice_gathering_state, "complete") |> broadcast_candidate(nil)
    else
      state |> refresh() |> keep_remote_candidate(candidate) |> broadcast_candidate(candidate)
    end
  end

  defp handle_signal("ice_gathering_state", gathering_state, state) do
    gathering_state = normalize_ice_gathering_state(gathering_state, state.ice_gathering_state)
    state |> refresh() |> Map.put(:ice_gathering_state, gathering_state) |> broadcast_candidate(nil)
  end

  defp handle_signal(_type, _data, state), do: state

  defp broadcast_candidate(state, candidate) do
    :ok =
      state.config.relay_pubsub.broadcast_webrtc_candidate(state.relay_session_id, %{
        relay_session_id: state.relay_session_id,
        viewer_session_id: state.viewer_session_id,
        candidate: candidate,
        ice_gathering_state: state.ice_gathering_state
      })

    state
  end

  defp connection_failed(prefix, reason, state) do
    log_viewer_termination(prefix, state.relay_session_id, state.viewer_session_id, reason)
    ViewerStartTiming.failed(state.timing, "connection_failed")
    release(state, "webrtc viewer connection failed")
    if state.pending_reply_to, do: GenServer.reply(state.pending_reply_to, {:error, "camera relay webrtc viewer failed"})
    {:stop, :normal, state}
  end

  defp stop(state, close_reason) do
    release(state, close_reason)
    {:stop, :normal, state}
  end

  # Unregistered first, so whoever hears that the viewer left no longer finds it.
  defp release(%{config: config} = state, close_reason) do
    {:via, Registry, {registry, key}} = state.name
    :ok = Registry.unregister(registry, key)
    remove_viewer(state)
    close_signaling(state)

    :ok =
      config.relay_pubsub.viewer_leave(state.relay_session_id, state.viewer_session_id, %{
        transport: "membrane_webrtc",
        reason: close_reason
      })
  end

  defp add_viewer(%{config: config} = state, signaling, opts) do
    config.pipeline_manager.add_webrtc_viewer(
      state.relay_session_id,
      state.viewer_session_id,
      signaling,
      [ice_servers: peer_ice_servers(state, opts), timeout: config.offer_timeout_ms, notify: self()] ++
        Keyword.take(opts, [:ice_port_range, :ice_ip_filter])
    )
  catch
    :exit, reason -> {:exit, reason}
  end

  defp remove_viewer(%{config: config} = state) do
    _ = config.pipeline_manager.remove_webrtc_viewer(state.relay_session_id, state.viewer_session_id)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defp mark(state, stage), do: %{state | timing: ViewerStartTiming.mark(state.timing, stage)}

  defp refresh(%{config: config} = state) do
    if state.timer_ref, do: Process.cancel_timer(state.timer_ref)
    expires_at = DateTime.shift(DateTime.utc_now(), second: div(config.session_ttl_ms, 1_000))
    %{state | expires_at: expires_at, timer_ref: Process.send_after(self(), :expire_session, config.session_ttl_ms)}
  end

  defp response(state) do
    %{
      viewer_session_id: state.viewer_session_id,
      signaling_state: state.signaling_state,
      ice_gathering_state: state.ice_gathering_state,
      offer_sdp: state.offer_sdp,
      remote_ice_candidates: state.remote_candidates,
      expires_at: DateTime.to_iso8601(state.expires_at)
    }
  end

  # The browser's ICE list arrives without TURN credentials (web-ng mints
  # those for the browser only). This peer mints its own for the TURN servers
  # it is configured with. Those are external relays, which cannot reach its host
  # address, so a relay candidate has to exist on both sides. With a single-hop
  # chart TURN relay (`:webrtc_single_hop_turn_host`), core-elx's media ports
  # only accept UDP from that relay and pair via core-elx's host candidate:
  # external STUN lookups would both produce unreachable srflx candidates and
  # block ExICE.ICEAgent in synchronous `:inet.gethostbyname/1` calls, which can
  # time out `PeerConnection.set_remote_description/2` (5s default) and crash
  # `ExWebRTCSink`.
  defp peer_ice_servers(state, opts) do
    %{ice_servers: ice_servers} =
      IceCredentials.peer_ice_servers(
        {"camera_relay_peer", state.relay_session_id, state.viewer_session_id},
        Keyword.get(opts, :ice_servers, []),
        actor_id: "core-elx",
        session_id: state.viewer_session_id
      )

    filter_single_hop_ice_servers(ice_servers, single_hop_turn_host(opts))
  end

  defp single_hop_turn_host(opts) do
    Keyword.get(
      opts,
      :single_hop_turn_host,
      Application.get_env(:serviceradar_core_elx, :webrtc_single_hop_turn_host)
    )
  end

  defp filter_single_hop_ice_servers(ice_servers, host) when host in [nil, ""], do: ice_servers

  defp filter_single_hop_ice_servers(ice_servers, host) do
    host = String.downcase(host)

    Enum.flat_map(ice_servers, fn server ->
      urls = Map.get(server, :urls) || Map.get(server, "urls") || []

      case Enum.reject(List.wrap(urls), &drop_single_hop_url?(&1, host)) do
        [] -> []
        kept -> [put_urls(server, kept)]
      end
    end)
  end

  defp put_urls(%{urls: _} = server, urls), do: %{server | urls: urls}
  defp put_urls(%{"urls" => _} = server, urls), do: %{server | "urls" => urls}
  defp put_urls(server, urls), do: Map.put(server, :urls, urls)

  defp drop_single_hop_url?(url, host) when is_binary(url) do
    case url |> String.downcase() |> String.split([":", "?"]) do
      [scheme | _rest] when scheme in ["stun", "stuns"] -> true
      [scheme, url_host | _rest] when scheme in ["turn", "turns"] -> url_host == host
      _other -> false
    end
  end

  defp drop_single_hop_url?(_url, _host), do: false

  # The process may already be gone (its sink crashed).
  defp close_signaling(state) do
    _ = Process.demonitor(state.signaling_monitor_ref, [:flush])
    _ = Signaling.close(state.signaling)
    :ok
  rescue
    _error -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp apply_or_hold_candidate(state, candidate) do
    if mdns_candidate?(candidate) do
      state
    else
      do_apply_or_hold_candidate(state, candidate)
    end
  end

  defp do_apply_or_hold_candidate(%{answer_sdp: answer_sdp} = state, candidate) when is_binary(answer_sdp) do
    signal_candidate(state, candidate)
    state
  end

  # Bounded: a browser gathers a handful of candidates per offer, and an
  # unanswered viewer expires with its session TTL anyway.
  defp do_apply_or_hold_candidate(%{pending_candidates: pending} = state, candidate) do
    if length(pending) < @max_pending_candidates do
      %{state | signaling_state: "candidate_buffered", pending_candidates: pending ++ [candidate]}
    else
      state
    end
  end

  # Browsers obfuscate LAN host candidates as `<uuid>.local` mDNS names.
  # Forwarding them into ExICE triggers synchronous 3s multicast lookups on
  # 224.0.0.251:5353 inside the cluster pod, stalling ExICE.ICEAgent and
  # timing out PeerConnection calls.
  defp mdns_candidate?(candidate) do
    line =
      case candidate do
        %{"candidate" => value} when is_binary(value) -> value
        %{candidate: value} when is_binary(value) -> value
        value when is_binary(value) -> value
        _other -> nil
      end

    case is_binary(line) && String.split(String.trim(line)) do
      [_foundation, _component, _transport, _priority, address | _rest] ->
        address |> String.downcase() |> String.ends_with?(".local")

      _other ->
        false
    end
  end

  defp signal_candidate(state, candidate) do
    :ok = Signaling.signal(state.signaling, %{"type" => "ice_candidate", "data" => candidate})
  end

  # Bounded like the browser's pending list: the sink gathers a handful per
  # viewer (host, server-reflexive, relay).
  defp keep_remote_candidate(%{remote_candidates: remote} = state, candidate) do
    if length(remote) < @max_remote_candidates,
      do: %{state | remote_candidates: remote ++ [candidate]},
      else: state
  end

  defp end_of_candidates?(nil), do: true
  defp end_of_candidates?(""), do: true
  defp end_of_candidates?(%{"candidate" => ""}), do: true
  defp end_of_candidates?(%{candidate: ""}), do: true
  defp end_of_candidates?(_candidate), do: false

  defp normalize_ice_gathering_state(%{"state" => state}, fallback), do: normalize_ice_gathering_state(state, fallback)
  defp normalize_ice_gathering_state(%{state: state}, fallback), do: normalize_ice_gathering_state(state, fallback)
  defp normalize_ice_gathering_state(state, _fallback) when is_binary(state) and state != "", do: state

  defp normalize_ice_gathering_state(state, _fallback) when is_atom(state) and not is_nil(state),
    do: Atom.to_string(state)

  defp normalize_ice_gathering_state(_state, fallback), do: fallback

  defp extract_sdp(%{"sdp" => sdp}) when is_binary(sdp), do: sdp
  defp extract_sdp(%{sdp: sdp}) when is_binary(sdp), do: sdp
  defp extract_sdp(_other), do: nil

  defp close_reason(opts) do
    opts
    |> Keyword.get(:reason, "viewer closed webrtc signaling session")
    |> to_string()
    |> String.trim()
    |> case do
      "" -> "viewer closed webrtc signaling session"
      trimmed -> trimmed
    end
  end

  defp log_viewer_termination(prefix, relay_session_id, viewer_session_id, reason) do
    if expected_viewer_disconnect?(reason) do
      Logger.info(
        "#{prefix} disconnected: relay_session_id=#{relay_session_id} " <>
          "viewer_session_id=#{viewer_session_id} reason=#{inspect(reason)}"
      )
    else
      Logger.warning(
        "#{prefix} failed: relay_session_id=#{relay_session_id} " <>
          "viewer_session_id=#{viewer_session_id} reason=#{inspect(reason)}"
      )
    end
  end

  defp expected_viewer_disconnect?({:shutdown, :connection_failed}), do: true
  defp expected_viewer_disconnect?({:membrane_child_crash, :webrtc, {:shutdown, :connection_failed}}), do: true
  defp expected_viewer_disconnect?(_reason), do: false
end

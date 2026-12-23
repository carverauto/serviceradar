defmodule ServiceRadarCoreElx.CameraRelay.SingleHopTest do
  # A browser that can only use its TURN relay, connected to a real viewer
  # pipeline through the signaling manager.
  use ExUnit.Case, async: false

  alias ServiceRadar.WebRTC.IceCredentials
  alias ServiceRadar.WebRTC.IceCredentials.MintLimiter
  alias ServiceRadarCoreElx.CameraRelay.MediaPorts
  alias ServiceRadarCoreElx.CameraRelay.PipelineManager
  alias ServiceRadarCoreElx.CameraRelay.WebRTCSignalingManager
  alias ServiceRadarCoreElx.Test.RelayOnlyBrowser
  alias ServiceRadarCoreElx.Test.TurnServerFixture

  # Below the ephemeral range, so nothing takes one of these ports by chance.
  @media_ports 21_100..21_199
  @secret "synthetic-turn-secret"

  defmodule RelaySessionLookup do
    @moduledoc false
    def fetch_session(relay_session_id), do: {:ok, %{relay_session_id: relay_session_id}}
  end

  setup do
    previous = Application.get_env(:serviceradar_core, IceCredentials)
    Application.delete_env(:serviceradar_core, IceCredentials)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_core, IceCredentials, previous),
        else: Application.delete_env(:serviceradar_core, IceCredentials)
    end)

    address = RelayOnlyBrowser.local_ipv4()
    turn = start_supervised!({TurnServerFixture, ip: address, secret: @secret, peer_allowed?: &(&1 == address)})
    relay_session_id = "relay-single-hop-#{System.unique_integer([:positive])}"
    {:ok, _pipeline} = PipelineManager.open_session(%{relay_session_id: relay_session_id})
    on_exit(fn -> PipelineManager.close_session(relay_session_id) end)

    %{address: address, turn: turn, relay_session_id: relay_session_id}
  end

  test "a relay-only browser connects straight to a media port, and core-elx allocates nothing", context do
    manager = start_manager(port_range: "21100-21199", cidrs: "#{:inet.ntoa(context.address)}/32")
    {session, viewer} = create_viewer(manager, context)
    browser = RelayOnlyBrowser.start(context.turn, @secret, context.address, session.offer_sdp)
    answer = RelayOnlyBrowser.answer(browser)
    {:ok, _} = WebRTCSignalingManager.submit_answer(relay_id(session), viewer_id(session), answer, server: manager)
    connect(manager, session, viewer, browser)

    assert [_browser_only] = TurnServerFixture.allocations(context.turn)
    assert RelayOnlyBrowser.local_candidate_types(browser) == [:relay]
    assert [_ | _] = remote = RelayOnlyBrowser.reached(browser)
    assert Enum.all?(remote, &(&1.address == context.address and &1.port in @media_ports))

    assert {:ok, %{remote_ice_candidates: candidates}} =
             WebRTCSignalingManager.get_session(context.relay_session_id, session.viewer_session_id, server: manager)

    assert [_ | _] = core = Enum.reject(candidates, &(&1["candidate"] == ""))
    assert Enum.all?(core, &(&1["candidate"] =~ " typ host"))
  end

  # An external relay cannot reach the media port, so core-elx still needs its
  # own allocation there.
  test "core-elx allocates on a relay it is configured with", context do
    # serviceradar_core, whose tree owns the limiter, can be down here.
    if is_nil(Process.whereis(MintLimiter)), do: start_supervised!(MintLimiter)

    Application.put_env(:serviceradar_core, IceCredentials,
      backend: :static_secret,
      turn_urls: [TurnServerFixture.url(context.turn)],
      static_secret: [secret: @secret]
    )

    manager = start_manager(port_range: "21100-21199", cidrs: "#{:inet.ntoa(context.address)}/32")
    {_session, viewer} = create_viewer(manager, context)

    await_core_candidate(viewer, " typ relay")
    assert [{address, port}] = TurnServerFixture.allocations(context.turn)
    assert address == context.address
    assert port in @media_ports
  end

  test "a viewer that finds no free media port is refused and counted", context do
    # Below, the only port of the range is one this test holds.
    {:ok, options} = MediaPorts.checkout(start_ports(port_range: "21100-21199"))
    [port] = options[:ice_port_range]
    {:ok, _socket} = :gen_udp.open(port, ip: context.address)
    manager = start_manager(port_range: "#{port}-#{port}", cidrs: "#{:inet.ntoa(context.address)}/32")
    handler = "single-hop-refused-#{port}"
    event = [:serviceradar, :camera_relay, :viewer, :refused]
    :ok = :telemetry.attach(handler, event, &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :webrtc_capacity} =
                 WebRTCSignalingManager.create_session(context.relay_session_id, server: manager, ice_servers: [])
      end)

    assert log =~ "reason=webrtc_capacity"
    assert_received {:refused, %{count: 1}, %{reason: :webrtc_capacity}}
  end

  def forward(_event, measurements, metadata, pid), do: send(pid, {:refused, measurements, metadata})

  defp start_ports(config) do
    name = :"single_hop_ports_#{System.unique_integer([:positive])}"
    start_supervised!({MediaPorts, [name: name] ++ config}, id: name)
  end

  defp start_manager(config) do
    name = :"single_hop_manager_#{System.unique_integer([:positive])}"

    start_supervised!(
      {WebRTCSignalingManager,
       name: name,
       session_tracker: RelaySessionLookup,
       pipeline_manager: PipelineManager,
       media_ports: start_ports(config)}
    )

    name
  end

  # Signals the viewer session receives from its sink are traced to the test,
  # which passes core-elx's candidates on as they appear.
  defp create_viewer(manager, context) do
    {:ok, session} = WebRTCSignalingManager.create_session(context.relay_session_id, server: manager, ice_servers: [])
    [{viewer, _}] = Registry.lookup(WebRTCSignalingManager.registry(manager), session.viewer_session_id)
    :erlang.trace(viewer, true, [:receive])
    {Map.put(session, :relay_session_id, context.relay_session_id), viewer}
  end

  defp connect(manager, session, viewer, browser) do
    core_candidates = fn ->
      {:ok, response} = WebRTCSignalingManager.get_session(relay_id(session), viewer_id(session), server: manager)
      response.remote_ice_candidates
    end

    send_candidate = fn candidate ->
      {:ok, _} =
        WebRTCSignalingManager.add_ice_candidate(relay_id(session), viewer_id(session), candidate, server: manager)
    end

    :ok = RelayOnlyBrowser.connect(browser, viewer, core_candidates, send_candidate)
  end

  defp relay_id(session), do: session.relay_session_id
  defp viewer_id(session), do: session.viewer_session_id

  defp await_core_candidate(viewer, type) do
    %{remote_candidates: gathered} = :sys.get_state(viewer)

    if !Enum.any?(gathered, &(&1["candidate"] =~ type)) do
      receive do
        {:trace, ^viewer, :receive, {:membrane_webrtc_signaling, _pid, %{"type" => "ice_candidate"}, _metadata}} ->
          await_core_candidate(viewer, type)
      after
        30_000 -> flunk("core-elx gathered no candidate matching #{inspect(type)}")
      end
    end
  end
end

defmodule ServiceRadarCoreElx.RemoteDesktop.SingleHopTest do
  # A browser that can only use its TURN relay, connected to a remote desktop peer
  # through the signaling manager.
  use ExUnit.Case, async: false

  alias ExWebRTC.DataChannel
  alias ExWebRTC.PeerConnection
  alias ServiceRadar.WebRTC.IceCredentials.StaticSecret
  alias ServiceRadarCoreElx.CameraRelay.MediaPorts
  alias ServiceRadarCoreElx.RemoteDesktop.WebRTCSignalingManager
  alias ServiceRadarCoreElx.Test.RelayOnlyBrowser
  alias ServiceRadarCoreElx.Test.TurnServerFixture

  # Below the ephemeral range, and not the camera test's ports.
  @media_ports 21_200..21_299
  @secret "synthetic-turn-secret"
  @actor "actor-1"

  defmodule DesktopSessionLookup do
    @moduledoc false
    def fetch_session(session_id), do: {:ok, %{id: session_id, protocol: :rdp, requested_by: "actor-1"}}
  end

  # ex_webrtc is built here without ex_sctp, so a peer cannot open a DataChannel.
  # This one negotiates a video section in their place. ICE, which these tests are
  # about, is the real one.
  defmodule IcePeer do
    @moduledoc false
    def start_link(opts), do: PeerConnection.start_link([video_codecs: [:vp8]] ++ opts)

    def create_data_channel(pc, label, _opts) do
      if label == "desktop-media", do: {:ok, _transceiver} = PeerConnection.add_transceiver(pc, :video)

      {:ok,
       %DataChannel{ref: make_ref(), id: nil, label: label, ordered: true, protocol: "srdp", ready_state: :connecting}}
    end

    defdelegate create_offer(pc), to: PeerConnection
    defdelegate set_local_description(pc, offer), to: PeerConnection
    defdelegate set_remote_description(pc, answer), to: PeerConnection
    defdelegate add_ice_candidate(pc, candidate), to: PeerConnection
    defdelegate close(pc), to: PeerConnection
  end

  setup do
    address = RelayOnlyBrowser.local_ipv4()
    %{address: address, turn: start_turn(address), session_id: "desktop-#{System.unique_integer([:positive])}"}
  end

  test "a relay-only browser connects straight to a media port, and core-elx allocates nothing", context do
    manager = start_manager(context, "21200-21299")
    :erlang.trace(Process.whereis(manager), true, [:receive])

    {:ok, session} =
      create_session(manager, context,
        ice_servers: [peer_server([TurnServerFixture.url(context.turn)])],
        single_hop_turn_host: "#{:inet.ntoa(context.address)}"
      )

    opts = [server: manager, actor_id: @actor]
    viewer_id = session.viewer_session_id
    browser = RelayOnlyBrowser.start(context.turn, @secret, context.address, session.offer_sdp)
    answer = RelayOnlyBrowser.answer(browser)
    {:ok, _} = WebRTCSignalingManager.submit_answer(context.session_id, viewer_id, answer, opts)

    core_candidates = fn ->
      {:ok, response} = WebRTCSignalingManager.get_session(context.session_id, viewer_id, opts)
      response.remote_ice_candidates
    end

    # The page drops a relay candidate with a private address, so core-elx has
    # to learn it from the browser's checks.
    :ok = RelayOnlyBrowser.connect(browser, Process.whereis(manager), core_candidates, fn _candidate -> :ok end)

    assert [_browser_only] = TurnServerFixture.allocations(context.turn)
    assert RelayOnlyBrowser.local_candidate_types(browser) == [:relay]
    assert [_ | _] = remote = RelayOnlyBrowser.reached(browser)
    assert Enum.all?(remote, &(&1.address == context.address and &1.port in @media_ports))
    close_session(manager, context, session)
  end

  # An external relay cannot reach the media port. The chart-managed server in
  # the same list is left to the browser.
  test "core-elx keeps its allocation on an external relay", context do
    manager = start_manager(context, "21200-21299")
    %{turn: external} = context

    {:ok, session} =
      create_session(manager, context,
        ice_servers: [
          peer_server(["turn:turn.example.com:3478?transport=udp", TurnServerFixture.url(external)])
        ],
        single_hop_turn_host: "turn.example.com"
      )

    assert_receive {:turn_allocated, ^external, {address, port}}, 30_000
    assert address == context.address
    assert port in @media_ports
    close_session(manager, context, session)
  end

  test "a session that finds no free media port is refused and counted", context do
    # Below, the only port of the range is one this test holds.
    {:ok, options} = MediaPorts.checkout(start_ports(context, "21200-21299"))
    [port] = options[:ice_port_range]
    {:ok, _socket} = :gen_udp.open(port, ip: context.address)
    manager = start_manager(context, "#{port}-#{port}")
    handler = "desktop-single-hop-refused-#{port}"
    :ok = :telemetry.attach(handler, [:serviceradar, :camera_relay, :viewer, :refused], &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:error, :webrtc_capacity} = create_session(manager, context, ice_servers: [])
    assert_received {:refused, %{count: 1}, %{reason: :webrtc_capacity, transport: "webrtc_desktop_media"}}
  end

  def forward(_event, measurements, metadata, pid), do: send(pid, {:refused, measurements, metadata})

  defp create_session(manager, context, opts) do
    opts = [server: manager, actor_id: @actor, peer_connection: IcePeer] ++ opts
    WebRTCSignalingManager.create_session(context.session_id, opts)
  end

  # While its port server still runs.
  defp close_session(manager, context, session) do
    {:ok, _} =
      WebRTCSignalingManager.close_session(context.session_id, session.viewer_session_id,
        server: manager,
        actor_id: @actor
      )
  end

  defp peer_server(urls) do
    username = "1900000000:core"
    %{urls: urls, username: username, credential: StaticSecret.turn_credential(@secret, username)}
  end

  defp start_turn(address) do
    opts = [ip: address, secret: @secret, peer_allowed?: &(&1 == address), notify: self()]
    start_supervised!({TurnServerFixture, opts})
  end

  defp start_ports(context, range) do
    name = :"desktop_ports_#{System.unique_integer([:positive])}"
    cidrs = "#{:inet.ntoa(context.address)}/32"
    start_supervised!({MediaPorts, name: name, port_range: range, cidrs: cidrs}, id: name)
  end

  defp start_manager(context, range) do
    name = :"desktop_manager_#{System.unique_integer([:positive])}"
    ports = start_ports(context, range)
    start_supervised!({WebRTCSignalingManager, name: name, session_tracker: DesktopSessionLookup, media_ports: ports})
    name
  end
end

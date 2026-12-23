defmodule ServiceRadarCoreElx.Test.RelayOnlyBrowser do
  @moduledoc false

  # The browser side of a WebRTC viewer that can only use its TURN relay.
  alias ExWebRTC.ICECandidate
  alias ExWebRTC.PeerConnection
  alias ExWebRTC.SessionDescription
  alias ServiceRadar.WebRTC.IceCredentials.StaticSecret
  alias ServiceRadarCoreElx.Test.TurnServerFixture

  # Linked to the caller, so it ends with the test.
  def start(turn, secret, address, offer_sdp) do
    username = "1900000000:browser"

    {:ok, browser} =
      PeerConnection.start_link(
        ice_transport_policy: :relay,
        ice_ip_filter: &(&1 == address),
        ice_servers: [
          %{
            urls: TurnServerFixture.url(turn),
            username: username,
            credential: StaticSecret.turn_credential(secret, username)
          }
        ]
      )

    :ok = PeerConnection.set_remote_description(browser, %SessionDescription{type: :offer, sdp: offer_sdp})
    browser
  end

  def answer(browser) do
    {:ok, answer} = PeerConnection.create_answer(browser)
    :ok = PeerConnection.set_local_description(browser, answer)
    answer.sdp
  end

  # Returns once the browser is connected. `signaled` is the core-elx process
  # that receives the peer's candidates, traced by the caller; `core_candidates`
  # returns what signaling offers the browser so far, and `send_candidate` hands
  # core-elx a candidate of the browser.
  def connect(browser, signaled, core_candidates, send_candidate, added \\ []) do
    candidates = core_candidates.()

    for candidate <- candidates -- added do
      :ok = PeerConnection.add_ice_candidate(browser, ICECandidate.from_json(candidate))
    end

    receive do
      {:ex_webrtc, ^browser, {:connection_state_change, :connected}} ->
        :ok

      {:ex_webrtc, ^browser, {:ice_candidate, candidate}} ->
        send_candidate.(ICECandidate.to_json(candidate))
        connect(browser, signaled, core_candidates, send_candidate, candidates)

      {:trace, ^signaled, :receive, {:membrane_webrtc_signaling, _pid, %{"type" => "ice_candidate"}, _metadata}} ->
        connect(browser, signaled, core_candidates, send_candidate, candidates)
    after
      30_000 -> raise "the browser did not connect through its relay"
    end
  end

  # The remote ends of the pairs that work. Nomination may still be pending when
  # the connection opens.
  def reached(browser) do
    stats = PeerConnection.get_stats(browser)
    for {_id, %{type: :candidate_pair, state: :succeeded} = pair} <- stats, do: stats[pair.remote_candidate_id]
  end

  def local_candidate_types(browser) do
    stats = PeerConnection.get_stats(browser)
    Enum.uniq(for {_id, %{type: :local_candidate} = candidate} <- stats, do: candidate.candidate_type)
  end

  def local_ipv4 do
    {:ok, interfaces} = :inet.getifaddrs()

    hd(
      for {_name, options} <- interfaces,
          :loopback not in options[:flags],
          {_, _, _, _} = address <- Keyword.get_values(options, :addr),
          do: address
    )
  end
end

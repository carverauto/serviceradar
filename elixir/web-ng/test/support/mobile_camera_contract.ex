defmodule ServiceRadarWebNGWeb.MobileCameraContract do
  @moduledoc """
  The camera answers of `MobileContract`, about the first camera of `query_cameras.json`.

  The timeline and the playlist are of the same minute: two blocks that follow each
  other, 16 seconds without a recording, and a third block.
  """

  alias ServiceRadar.Camera.RecordingTimeline
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Camera.Source
  alias ServiceRadarWebNG.CameraTimelinePlaylist
  alias ServiceRadarWebNGWeb.Api.CameraRelaySessionController
  alias ServiceRadarWebNGWeb.Api.CameraRelayWebRTCController
  alias ServiceRadarWebNGWeb.Api.CameraSnapshotController
  alias ServiceRadarWebNGWeb.Api.CameraTimelineController
  alias ServiceRadarWebNGWeb.Api.MobileCameraPlaybackController

  @camera_id "00000000-0000-4000-8000-0000000000c1"
  @profile_id "00000000-0000-4000-8000-0000000000c9"
  @relay_id "00000000-0000-4000-8000-0000000000f1"
  @viewer_id "00000000-0000-4000-8000-0000000000f2"
  @storage_id "00000000-0000-4000-8000-0000000000f3"
  @run_id "00000000-0000-4000-8000-0000000000f5"
  @clock_epoch "epoch-site01"
  @ticket "example-header.example-claims.example-signature"

  @from ~U[2026-06-12 10:00:00.000000Z]
  @from_us DateTime.to_unix(@from, :microsecond)
  @to_us @from_us + 60_000_000

  @relay_session %RelaySession{
    id: @relay_id,
    camera_source_id: @camera_id,
    stream_profile_id: @profile_id,
    agent_id: "agent-site01",
    gateway_id: "gateway-site01",
    status: :opening,
    viewer_count: 0,
    termination_kind: nil,
    lease_expires_at: ~U[2026-06-12 12:01:00.000000Z],
    inserted_at: ~U[2026-06-12 12:00:00.000000Z],
    updated_at: ~U[2026-06-12 12:00:00.000000Z]
  }

  @offer """
  v=0\r
  o=- 1000000000000000001 0 IN IP4 127.0.0.1\r
  s=-\r
  t=0 0\r
  a=group:BUNDLE 0\r
  m=video 9 UDP/TLS/RTP/SAVPF 96\r
  c=IN IP4 0.0.0.0\r
  a=mid:0\r
  a=sendonly\r
  a=rtcp-mux\r
  a=setup:actpass\r
  a=ice-ufrag:exmp\r
  a=ice-pwd:example-ice-password-000\r
  a=rtpmap:96 H264/90000\r
  a=fmtp:96 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f\r
  """

  def document("camera_relay_pending.json"), do: relay_session(@relay_session)

  def document("camera_relay_ready.json") do
    relay_session(%{
      @relay_session
      | status: :active,
        media_ingest_id: "00000000-0000-4000-8000-0000000000f4",
        updated_at: ~U[2026-06-12 12:00:02.000000Z]
    })
  end

  def document("camera_webrtc_session.json") do
    signal_session = %{
      viewer_session_id: @viewer_id,
      signaling_state: "offer_created",
      ice_gathering_state: "gathering",
      offer_sdp: @offer,
      remote_ice_candidates: [
        %{"candidate" => "candidate:1 1 UDP 2122252543 192.0.2.20 40000 typ host", "sdpMid" => "0", "sdpMLineIndex" => 0}
      ],
      expires_at: "2026-06-12T12:01:02Z",
      ice_servers: [
        %{urls: ["stun:stun.example.com:3478"]},
        %{urls: ["turn:turn.example.com:3478?transport=udp"], username: "example-user", credential: "example-credential"}
      ],
      ice_credentials: "minted"
    }

    %{data: CameraRelayWebRTCController.create_session_json(@relay_id, signal_session)}
  end

  def document("camera_snapshot_not_available.json"),
    do: CameraSnapshotController.not_available_json("pending", %Source{availability_status: "available"})

  def document("camera_timeline.json") do
    {:ok, coverage} =
      RecordingTimeline.coverage(@camera_id, %{from_us: @from_us, to_us: @to_us, bucket_count: 6}, loaders: loaders())

    %{data: CameraTimelineController.serialize_coverage(coverage)}
  end

  def document("camera_playback.json") do
    window = %{camera_source_id: @camera_id, from_us: @from_us, to_us: @to_us}
    MobileCameraPlaybackController.playback_json(window, @ticket, ~U[2026-06-12 12:15:00Z])
  end

  def file("camera_playlist.m3u8") do
    {:ok, window} =
      RecordingTimeline.issue_playlist_window(@camera_id, %{from_us: @from_us, to_us: @to_us},
        record_audit?: false,
        loaders: loaders()
      )

    {:ok, playlist} = CameraTimelinePlaylist.render(window, source_mode: window.source_mode)
    CameraTimelinePlaylist.put_media_token(playlist, @ticket)
  end

  defp relay_session(session), do: %{data: CameraRelaySessionController.relay_session_json(session, nil)}

  defp loaders do
    %{
      catalog_loader: fn -> {:ok, [block(1, 0), block(2, 12), block(3, 40)]} end,
      gaps_loader: fn -> {:ok, [gap(24, 40)]} end,
      registered_storage_ids: [@storage_id]
    }
  end

  # Three fragments of four seconds.
  defp block(number, start_s) do
    start_ns = start_s * 1_000_000_000

    %{
      id: "00000000-0000-4000-8000-00000000010#{number}",
      recording_block_id: "00000000-0000-4000-8000-00000000020#{number}",
      camera_source_id: @camera_id,
      stream_profile_id: @profile_id,
      storage_id: @storage_id,
      block_key: String.duplicate(to_string(number), 64),
      clock_epoch: @clock_epoch,
      run_id: @run_id,
      timeline_start_us: at(start_s),
      timeline_end_us: at(start_s + 12),
      media_start_ns: start_ns,
      media_end_ns: start_ns + 12_000_000_000,
      fragment_count: 3,
      media_bytes: 3_000_000,
      contiguous_with_previous: number == 2,
      init_sha256: String.duplicate("a", 64),
      local_state: :present,
      archive_state: :not_required,
      time_basis: :received,
      frozen_descriptor: %{
        "init" => %{"length" => 800, "sha256" => String.duplicate("a", 64)},
        "fragments" =>
          for sequence <- 0..2 do
            %{
              "sequence" => sequence,
              "length" => 1_000_000,
              "start_ns" => start_ns + sequence * 4_000_000_000,
              "duration_ns" => 4_000_000_000
            }
          end
      }
    }
  end

  defp gap(start_s, end_s) do
    %{
      id: "00000000-0000-4000-8000-000000000301",
      camera_source_id: @camera_id,
      stream_profile_id: @profile_id,
      storage_id: @storage_id,
      clock_epoch: @clock_epoch,
      run_id: @run_id,
      start_us: at(start_s),
      end_us: at(end_s),
      reason: :source_unavailable,
      time_basis: :received
    }
  end

  defp at(seconds), do: @from_us + seconds * 1_000_000
end

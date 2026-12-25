defmodule ServiceRadarWebNGWeb.CameraRelayRetryTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub
  alias ServiceRadarWebNGWeb.CameraMultiview
  alias ServiceRadarWebNGWeb.CameraRelayRetry

  @moduletag :db_free

  @activated_at ~U[2026-01-01 00:00:00.000000Z]

  describe "retryable?/1" do
    test "a relay that ended for a passing reason is retried" do
      for session <- [
            %{status: :closed, close_reason: "relay lease expired"},
            %{status: :closed, close_reason: "camera relay upload failed"},
            %{status: "closed", close_reason: "camera relay source EOF"},
            %{status: :failed, close_reason: "source_start_failed", failure_reason: "connect_timeout: dial tcp"},
            %{status: "failed", close_reason: nil, failure_reason: "relay dispatch failed"}
          ] do
        assert CameraRelayRetry.retryable?(session), inspect(session)
      end
    end

    test "a relay that is live, was closed on purpose or cannot work is not" do
      for session <- [
            %{status: :active},
            %{status: :closing, close_reason: "relay lease expired"},
            %{status: :closed, close_reason: "viewer disconnected"},
            %{status: :closed, close_reason: "viewer idle timeout"},
            %{status: :closed, close_reason: "camera retired"},
            %{status: :closed, close_reason: "operator stop"},
            %{status: :closed, close_reason: nil},
            %{status: :failed, close_reason: "source_start_failed", failure_reason: "authentication_failed: 401"},
            %{status: "failed", close_reason: "source_start_failed", failure_reason: "unsupported_codec"}
          ] do
        refute CameraRelayRetry.retryable?(session), inspect(session)
      end
    end
  end

  describe "next/3" do
    test "attempts are spaced further apart, then stop" do
      times = attempt_times(ended("relay-1"), 0, 3_600)

      assert Enum.take(times, 6) == [0, 10, 25, 55, 115, 175]
      assert length(times) == 20
    end

    test "a relay that ends again at once is the same outage; one that lasted is not" do
      {:open, retry} = CameraRelayRetry.next(nil, ended("relay-1"), 0)

      assert {:wait, retry} = CameraRelayRetry.next(retry, ended("relay-2", 5), 3)
      assert {:open, %{attempts: 2} = retry} = CameraRelayRetry.next(retry, ended("relay-2", 5), 10)

      assert {:open, %{attempts: 1}} = CameraRelayRetry.next(retry, ended("relay-3", 600), 11)
    end

    test "a tile that used up its attempts stays stopped until its agent comes back" do
      assert CameraRelayRetry.next(CameraRelayRetry.stopped(), nil, 0) == :give_up
      assert CameraRelayRetry.next(CameraRelayRetry.stopped(), nil, 1_000_000) == :give_up
    end
  end

  describe "a live tile" do
    setup do
      keys = [
        :camera_relay_session_fetcher,
        :camera_relay_session_manager,
        :camera_relay_session_manager_open_result,
        :camera_relay_session_manager_test_pid
      ]

      previous = Map.new(keys, &{&1, Application.fetch_env(:serviceradar_web_ng, &1)})

      on_exit(fn ->
        Enum.each(previous, fn
          {key, {:ok, value}} -> Application.put_env(:serviceradar_web_ng, key, value)
          {key, :error} -> Application.delete_env(:serviceradar_web_ng, key)
        end)
      end)

      Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager, CameraRelaySessionManagerStub)
      Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_test_pid, self())

      :ok
    end

    test "asks for a new relay when its relay's lease expired" do
      ended = put_ended_session("relay lease expired")
      replacement = %RelaySession{id: Ecto.UUID.generate(), status: :opening}
      put_open_result({:ok, replacement})
      %{camera_source_id: camera_source_id, stream_profile_id: profile_id} = tile = tile(ended)

      assert %{session: ^replacement, error: nil} = CameraMultiview.refresh_tile_session(nil, tile)
      assert_received {:open_session, ^camera_source_id, ^profile_id, _opts}
    end

    test "keeps its ended session, and so its picture, until a relay opens" do
      ended = put_ended_session("camera relay upload failed")
      put_open_result({:error, {:agent_offline, "agent-1"}})

      tile = CameraMultiview.refresh_tile_session(nil, tile(ended))
      assert %{session: ^ended, error: nil} = tile
      assert_received {:open_session, _camera, _profile, _opts}

      # Broadcasts and timers refresh a tile far more often than it may ask.
      assert %{session: ^ended} = CameraMultiview.refresh_tile_session(nil, tile)
      refute_received {:open_session, _camera, _profile, _opts}
    end

    test "stops when the new relay is refused for good" do
      ended = put_ended_session("relay lease expired")
      put_open_result({:error, :camera_retired})

      assert %{session: nil, relay_retry: nil, error: "This camera was removed" <> _} =
               CameraMultiview.refresh_tile_session(nil, tile(ended))
    end

    test "stops without retrying when the camera is unavailable" do
      ended = put_ended_session("relay lease expired")
      put_open_result({:error, {:camera_unavailable, "offline"}})

      assert %{session: nil, relay_retry: nil, error: "This camera is offline" <> _} =
               CameraMultiview.refresh_tile_session(nil, tile(ended))
    end

    test "leaves a relay somebody closed closed" do
      ended = put_ended_session("viewer disconnected")
      put_open_result({:ok, %RelaySession{id: Ecto.UUID.generate(), status: :opening}})

      assert %{session: ^ended} = CameraMultiview.refresh_tile_session(nil, tile(ended))
      refute_received {:open_session, _camera, _profile, _opts}
    end
  end

  defp ended(id, lasted_seconds \\ 0) do
    %{
      id: id,
      status: :closed,
      close_reason: "relay lease expired",
      activated_at: @activated_at,
      closed_at: DateTime.shift(@activated_at, second: lasted_seconds)
    }
  end

  # The seconds at which a tile refreshed every second asks for a relay.
  defp attempt_times(session, from, to) do
    {times, _retry} =
      Enum.reduce_while(from..to, {[], nil}, fn now, {times, retry} ->
        case CameraRelayRetry.next(retry, session, now) do
          {:open, retry} -> {:cont, {[now | times], retry}}
          {:wait, retry} -> {:cont, {times, retry}}
          :give_up -> {:halt, {times, retry}}
        end
      end)

    Enum.reverse(times)
  end

  defp put_ended_session(close_reason) do
    session = %RelaySession{id: Ecto.UUID.generate(), status: :closed, close_reason: close_reason}
    Application.put_env(:serviceradar_web_ng, :camera_relay_session_fetcher, fn _id, _opts -> {:ok, session} end)
    session
  end

  defp put_open_result(result),
    do: Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result, result)

  defp tile(session) do
    %{
      camera_source_id: Ecto.UUID.generate(),
      stream_profile_id: Ecto.UUID.generate(),
      label: "Camera",
      session: %{session | status: :active}
    }
  end
end

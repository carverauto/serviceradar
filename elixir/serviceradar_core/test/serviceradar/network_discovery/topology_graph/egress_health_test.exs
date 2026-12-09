defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.EgressHealthTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkDiscovery.TopologyGraph.EgressHealth

  @moduletag :db_free

  defp session(state, confidence, transition_iso \\ "2026-11-27T12:00:00Z") do
    %{
      state: state,
      confidence: confidence,
      last_transition_at: transition_iso
    }
  end

  describe "compute/2 decision table" do
    for {label, session_specs, horizon, expected_health, expected_bmp_state, expected_has_bmp} <-
          [
            {"live up + nil Horizon -> healthy", [{"up", "live"}], nil, "healthy", "up", true},
            {"live up + up Horizon -> healthy", [{"up", "live"}, {"up", "live"}],
             %{outage_state: "up", rtbh_active: false, rpki_state: "valid"}, "healthy", "up",
             true},
            {"live up + uncertain Horizon -> healthy", [{"up", "live"}],
             %{outage_state: "uncertain", rtbh_active: false, rpki_state: "valid"}, "healthy",
             "up", true},
            {"live up + confirmed Horizon outage -> degraded", [{"up", "live"}],
             %{outage_state: "confirmed_outage"}, "degraded", "up", true},
            {"live up + RTBH on egress prefix -> degraded", [{"up", "live"}],
             %{
               outage_state: "up",
               prefixes: [%{cidr: "198.51.100.0/24", rtbh_active: true, rpki_state: "valid"}]
             }, "degraded", "up", true},
            {"live up + RPKI-invalid on egress prefix -> degraded", [{"up", "live"}],
             %{
               outage_state: "up",
               prefixes: [%{cidr: "198.51.100.0/24", rtbh_active: false, rpki_state: "invalid"}]
             }, "degraded", "up", true},
            {"partial live sessions (1 up, 1 down) + up Horizon -> degraded",
             [{"up", "live"}, {"down", "live"}], %{outage_state: "up"}, "degraded", "partial",
             true},
            {"partial live sessions + confirmed outage -> degraded",
             [{"up", "live"}, {"down", "live"}], %{outage_state: "confirmed_outage"}, "degraded",
             "partial", true},
            {"all live sessions down + up Horizon -> down", [{"down", "live"}],
             %{outage_state: "up"}, "down", "down", true},
            {"all live sessions down + nil Horizon -> down", [{"down", "live"}, {"down", "live"}],
             nil, "down", "down", true},
            {"all live sessions down + confirmed outage -> down", [{"down", "live"}],
             %{outage_state: "confirmed_outage"}, "down", "down", true},
            {"no known sessions + confirmed outage -> degraded", [],
             %{outage_state: "confirmed_outage"}, "degraded", "none", false},
            {"no known sessions + up Horizon -> unknown", [], %{outage_state: "up"}, "unknown",
             "none", false},
            {"no known sessions + uncertain Horizon -> unknown", [], %{outage_state: "uncertain"},
             "unknown", "none", false},
            {"no known sessions + nil Horizon -> unknown", [], nil, "unknown", "none", false},
            {"no known sessions + adverse prefix without outage -> unknown", [],
             %{outage_state: "up", rtbh_active: true, rpki_state: "invalid"}, "unknown", "none",
             false},
            {"router disconnected (confidence unknown) + up Horizon -> unknown, not healthy",
             [{"up", "unknown"}], %{outage_state: "up"}, "unknown", "none", false},
            {"reconnect without replay (confidence unknown) + confirmed outage -> degraded",
             [{"up", "unknown"}], %{outage_state: "confirmed_outage"}, "degraded", "none", false},
            {"mix of live down and stale unknown up -> down (only live sessions count)",
             [{"down", "live"}, {"up", "unknown"}], nil, "down", "down", true}
          ] do
      test label do
        sessions =
          Enum.map(unquote(Macro.escape(session_specs)), fn {st, conf} -> session(st, conf) end)

        result = EgressHealth.compute(sessions, unquote(Macro.escape(horizon)))

        assert result.health == unquote(expected_health)
        assert result.bmp_state == unquote(expected_bmp_state)
        assert result.has_bmp_session_data == unquote(expected_has_bmp)
      end
    end
  end

  describe "health sources and transition metadata" do
    test "carries BMP source with latest live transition time and Horizon prefix/outage sources" do
      sessions = [
        session("up", "live", "2026-11-27T11:00:00Z"),
        session("up", "live", "2026-11-27T12:30:00Z"),
        session("up", "unknown", "2026-11-27T13:00:00Z")
      ]

      horizon = %{
        "outage_state" => "confirmed_outage",
        "prefixes" => [
          %{"id" => "198.51.100.0/24", "rtbh_active" => true, "rpki_state" => "valid"},
          %{"id" => "203.0.113.0/24", "rtbh_active" => false, "rpki_state" => "invalid"}
        ]
      }

      result = EgressHealth.compute(sessions, horizon)

      assert result.health == "degraded"
      assert result.live_session_count == 2
      assert result.total_session_count == 3
      assert result.up_session_count == 2
      assert result.down_session_count == 0
      assert result.last_transition_at == "2026-11-27T12:30:00Z"

      assert result.health_sources == [
               %{
                 kind: "bmp",
                 state: "up",
                 live_count: 2,
                 up_count: 2,
                 down_count: 0,
                 total_count: 3,
                 last_transition_at: "2026-11-27T12:30:00Z"
               },
               %{kind: "horizon_outage", state: "confirmed_outage"},
               %{
                 kind: "horizon_prefix",
                 rtbh_active: true,
                 rpki_invalid: true,
                 prefixes: ["198.51.100.0/24", "203.0.113.0/24"]
               }
             ]
    end

    test "falls back to known session transition timestamp when router BMP connection is lost" do
      result =
        EgressHealth.compute(
          [session("up", "unknown", ~U[2026-11-27 10:15:00Z])],
          %{outage_state: "up"}
        )

      assert result.health == "unknown"
      assert result.has_bmp_session_data == false
      assert result.last_transition_at == "2026-11-27T10:15:00Z"

      assert [%{kind: "bmp", state: "unknown", live_count: 0, total_count: 1}] =
               result.health_sources
    end

    test "aggregate_health prioritizes down > degraded > healthy > unknown" do
      assert EgressHealth.aggregate_health([]) == "unknown"
      assert EgressHealth.aggregate_health(["unknown", "healthy"]) == "healthy"
      assert EgressHealth.aggregate_health(["healthy", "degraded", "unknown"]) == "degraded"
      assert EgressHealth.aggregate_health(["healthy", "degraded", "down"]) == "down"
    end
  end
end

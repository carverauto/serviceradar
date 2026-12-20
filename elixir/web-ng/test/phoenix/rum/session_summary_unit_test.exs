defmodule ServiceRadarWebNG.Rum.SessionSummaryUnitTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 3]
  import Plug.Conn

  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Rum.SessionSummary
  alias ServiceRadarWebNGWeb.Plugs.RateLimit

  @moduletag :db_free

  defmodule FakeSRQL do
    @moduledoc false
    def query_request(request) do
      if pid = Process.get(:rum_session_summary_spy) do
        send(pid, {:srql_request, request})
      end

      case Process.get(:rum_session_summary_response) do
        nil -> {:ok, %{"results" => []}}
        response -> response
      end
    end
  end

  describe "valid_session_id?/1" do
    test "accepts Boomerang UUID-base36 session IDs" do
      assert SessionSummary.valid_session_id?("550e8400-e29b-41d4-a716-446655440000-s9x1ab")
      assert SessionSummary.valid_session_id?("A1B2C3D4-E5F6-4789-ABCD-0123456789EF-1234567890abcdef")
      assert SessionSummary.valid_session_id?("00000000-0000-0000-0000-000000000000-0")
    end

    test "rejects malformed, empty, non-string, and injection-shaped values" do
      for invalid <- [
            nil,
            "",
            123,
            "not-a-uuid-s9x1ab",
            "550e8400-e29b-41d4-a716-446655440000",
            "550e8400-e29b-41d4-a716-446655440000-",
            "550e8400-e29b-41d4-a716-446655440000-abc_def",
            "550e8400-e29b-41d4-a716-446655440000-12345678901234567",
            "550e8400-e29b-41d4-a716-446655440000-s9x1ab host:other.example.com",
            " 550e8400-e29b-41d4-a716-446655440000-s9x1ab"
          ] do
        refute SessionSummary.valid_session_id?(invalid),
               "expected #{inspect(invalid)} to be rejected"
      end
    end
  end

  describe "referrer_origin/1" do
    test "reduces http and https URLs to origin only" do
      assert SessionSummary.referrer_origin("https://Search.Example.COM/results?q=secret#top") ==
               "https://search.example.com"

      assert SessionSummary.referrer_origin("https://user:pass@ref.example.com:443/a/b?k=v") ==
               "https://ref.example.com"

      assert SessionSummary.referrer_origin("http://ref.example.com:80/page") ==
               "http://ref.example.com"

      assert SessionSummary.referrer_origin("https://ref.example.com:8443/landing?utm=1") ==
               "https://ref.example.com:8443"
    end

    test "returns nil for empty, relative, or non-http(s) referrers" do
      for bad <- [nil, "", "   ", "/relative/path", "javascript:alert(1)", "data:text/html,hi", "ftp://example.com"] do
        assert SessionSummary.referrer_origin(bad) == nil
      end
    end
  end

  describe "summarize/1" do
    test "deduplicates multi-beacon page views, caps dwell, preserves revisits, and scrubs forbidden fields" do
      t0 = "2026-12-20T05:00:00Z"
      t1 = "2026-12-20T05:00:45Z"
      t2 = "2026-12-20T06:00:45Z"

      rows = [
        # Three beacons for the first page view (document, spa_hard, late unload)
        %{
          "observed_at" => t0,
          "path" => "/docs/horizon?token=secret#intro",
          "url" => "https://site.example.com/docs/horizon?token=secret",
          "initiator" => "document",
          "device_type" => "desktop",
          "referrer" => "https://search.example.com/query?q=private",
          "client_ip" => "203.0.113.42",
          "country" => "US",
          "region" => "TX",
          "city" => "Austin",
          "asn" => 64_512,
          "as_org" => "Example Telecom",
          "user_agent" => "Mozilla/5.0 Synthetic",
          "trace_id" => "0123456789abcdef0123456789abcdef",
          "span_id" => "0123456789abcdef",
          "lcp_ms" => 1234.5,
          "inp_ms" => 95.0,
          "cls" => 0.02,
          "ttfb_ms" => 180.0,
          "page_load_ms" => 2100.0,
          "server_timing_raw" => "cdn;dur=12",
          "beacon_id" => "b-1",
          "session_id" => "550e8400-e29b-41d4-a716-446655440000-s9x1ab"
        },
        %{
          "observed_at" => t0,
          "path" => "/docs/horizon",
          "initiator" => "spa_hard",
          "device_type" => "desktop",
          "referrer" => ""
        },
        %{
          "observed_at" => t0,
          "path" => "/docs/horizon",
          "initiator" => "unload",
          "device_type" => "desktop"
        },
        # Second page view 45 seconds later
        %{
          "observed_at" => t1,
          "path" => "/docs/edge-agent",
          "initiator" => "spa",
          "device_type" => "desktop",
          "referrer" => "https://site.example.com/docs/horizon"
        },
        # Revisit to first page 1 hour later -> dwell for /docs/edge-agent must be capped at 1800s
        %{
          "observed_at" => t2,
          "path" => "/docs/horizon",
          "initiator" => "spa",
          "device_type" => "desktop"
        }
      ]

      summary = SessionSummary.summarize(rows)

      assert summary |> Map.keys() |> Enum.sort() == [
               "device_type",
               "entry_referrer_origin",
               "page_count",
               "pages",
               "session_started_at"
             ]

      assert summary["session_started_at"] == "2026-12-20T05:00:00Z"
      assert summary["page_count"] == 3
      assert summary["device_type"] == "desktop"
      assert summary["entry_referrer_origin"] == "https://search.example.com"

      assert summary["pages"] == [
               %{"path" => "/docs/horizon", "first_seen_at" => "2026-12-20T05:00:00Z", "dwell_seconds" => 45},
               %{
                 "path" => "/docs/edge-agent",
                 "first_seen_at" => "2026-12-20T05:00:45Z",
                 "dwell_seconds" => SessionSummary.max_dwell_seconds()
               },
               %{"path" => "/docs/horizon", "first_seen_at" => "2026-12-20T06:00:45Z", "dwell_seconds" => nil}
             ]

      encoded = Jason.encode!(summary)

      for forbidden <- [
            "203.0.113.42",
            "Austin",
            "Example Telecom",
            "64512",
            "Mozilla/5.0",
            "token=secret",
            "q=private",
            "0123456789abcdef",
            "1234.5",
            "cdn;dur=12",
            "b-1",
            "550e8400-e29b-41d4-a716-446655440000-s9x1ab"
          ] do
        refute String.contains?(encoded, forbidden),
               "forbidden field/value #{inspect(forbidden)} leaked into summary"
      end
    end

    test "caps output to at most 50 distinct page views in ascending time order" do
      base = ~U[2026-12-20 04:00:00Z]

      rows =
        for i <- 65..1//-1 do
          %{
            "observed_at" => DateTime.shift(base, second: i * 10),
            "path" => "/page-#{i}",
            "device_type" => "mobile"
          }
        end

      summary = SessionSummary.summarize(rows)

      assert summary["page_count"] == 50
      assert length(summary["pages"]) == 50
      assert hd(summary["pages"])["path"] == "/page-1"
      assert List.last(summary["pages"])["path"] == "/page-50"
      assert List.last(summary["pages"])["dwell_seconds"] == nil
    end

    test "does not borrow a later page's internal referrer when entry view had no referrer" do
      rows = [
        %{"observed_at" => "2026-12-20T05:00:00Z", "path" => "/", "referrer" => ""},
        %{
          "observed_at" => "2026-12-20T05:00:20Z",
          "path" => "/pricing",
          "referrer" => "https://site.example.com/"
        }
      ]

      summary = SessionSummary.summarize(rows)
      assert summary["entry_referrer_origin"] == nil
    end
  end

  describe "fetch/3" do
    test "executes the same fixed query path for unknown and malformed session IDs without logging session IDs" do
      wp_id = Ecto.UUID.generate()
      valid_unknown = "#{Ecto.UUID.generate()}-s9x1ab"
      malformed = "not-valid-session-id host:other.example.com"

      Process.put(:rum_session_summary_spy, self())
      Process.put(:rum_session_summary_response, {:ok, %{"results" => []}})

      on_exit(fn ->
        Process.delete(:rum_session_summary_spy)
        Process.delete(:rum_session_summary_response)
      end)

      log =
        capture_log([level: :info], fn ->
          assert {:ok, unknown_summary} =
                   SessionSummary.fetch(%{id: wp_id}, valid_unknown, srql_module: FakeSRQL)

          assert {:ok, malformed_summary} =
                   SessionSummary.fetch(%{id: wp_id}, malformed, srql_module: FakeSRQL)

          assert unknown_summary == SessionSummary.empty_summary()
          assert malformed_summary == SessionSummary.empty_summary()
        end)

      assert_received {:srql_request, %{"query" => valid_query, "limit" => 250}}

      assert valid_query ==
               "in:rum web_property_id:#{wp_id} session_id:#{valid_unknown} time:last_24h sort:observed_at:asc"

      assert_received {:srql_request, %{"query" => sentinel_query, "limit" => 250}}

      assert sentinel_query ==
               "in:rum web_property_id:#{wp_id} session_id:00000000-0000-0000-0000-000000000000-0 time:last_24h sort:observed_at:asc"

      refute String.contains?(log, valid_unknown)
      refute String.contains?(log, malformed)
    end
  end

  describe "RateLimit plug with :oauth_client subject" do
    test "isolates rate-limit budgets per OAuth client even from the same IP" do
      if Process.whereis(RateLimiter) == nil do
        start_supervised!(RateLimiter)
      end

      client_a = Ecto.UUID.generate()
      client_b = Ecto.UUID.generate()
      bucket = :rum_session_summary_unit_test

      on_exit(fn ->
        if Process.whereis(RateLimiter) do
          RateLimiter.clear(bucket, client_a)
          RateLimiter.clear(bucket, client_b)
        end
      end)

      opts =
        RateLimit.init(
          bucket: bucket,
          subject: :oauth_client,
          limit: 2,
          window_seconds: 60,
          response_mode: :json
        )

      req = fn client_id ->
        "POST"
        |> build_conn("/api/v1/rum/session-summary", nil)
        |> Map.put(:remote_ip, {198, 51, 100, 10})
        |> assign(:oauth_client_id, client_id)
        |> RateLimit.call(opts)
      end

      refute req.(client_a).halted
      refute req.(client_a).halted

      denied = req.(client_a)
      assert denied.halted
      assert denied.status == 429
      assert Jason.decode!(denied.resp_body)["error"] == "rate_limited"

      # Different client from the same IP is unaffected.
      refute req.(client_b).halted
    end
  end
end

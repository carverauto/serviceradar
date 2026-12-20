defmodule ServiceRadarWebNG.Rum.SessionSummaryUnitTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 3]
  import Plug.Conn

  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Rum.SessionSummary
  alias ServiceRadarWebNGWeb.OAuthController
  alias ServiceRadarWebNGWeb.Plugs.RateLimit

  @moduletag :db_free

  @empty_summary %{
    "session_started_at" => nil,
    "page_count" => 0,
    "device_type" => nil,
    "entry_referrer_origin" => nil,
    "pages" => []
  }

  defmodule FakeSRQL do
    @moduledoc false
    def query_request(request) do
      if pid = Process.get(:rum_session_summary_spy) do
        send(pid, {:srql_request, request})
      end

      case Process.get(:rum_session_summary_response) do
        nil -> {:ok, %{"results" => []}}
        respond when is_function(respond, 1) -> respond.(request)
        response -> response
      end
    end
  end

  describe "valid_session_id?/1" do
    test "accepts Boomerang UUID-base36 session IDs" do
      assert SessionSummary.valid_session_id?("550e8400-e29b-41d4-a716-446655440000-s9x1ab")
      assert SessionSummary.valid_session_id?("A1B2C3D4-E5F6-4789-ABCD-0123456789EF-1234567890abcdef")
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
            " 550e8400-e29b-41d4-a716-446655440000-s9x1ab",
            "550e8400-e29b-41d4-a716-446655440000-s9x1ab\n",
            "00000000-0000-0000-0000-000000000000-0"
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

  describe "referrer_origin/1 with IP hosts" do
    test "never returns an IPv4 or IPv6 address" do
      for referrer <- [
            "https://192.0.2.10/docs",
            "http://192.0.2.10:8080/docs",
            "https://user@192.0.2.10/",
            "https://[2001:db8::10]/docs",
            "http://[2001:DB8::10]:8080/docs",
            "https://[::ffff:192.0.2.10]/"
          ] do
        assert SessionSummary.referrer_origin(referrer) == nil, "leaked #{referrer}"
      end

      assert SessionSummary.referrer_origin("https://192-0-2-10.example.com/") ==
               "https://192-0-2-10.example.com"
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
                 "dwell_seconds" => 1800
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

    test "counts reloads of the same path as separate views and folds late beacons into their own view" do
      rows = [
        %{"observed_at" => "2026-12-20T05:00:00.250Z", "path" => "/pricing", "initiator" => "document"},
        %{"observed_at" => "2026-12-20T05:00:00.250Z", "path" => "/pricing", "initiator" => "spa_hard"},
        %{"observed_at" => "2026-12-20T05:00:30Z", "path" => "/pricing", "initiator" => "interaction"},
        %{"observed_at" => "2026-12-20T05:04:59Z", "path" => "/pricing", "initiator" => "unload"},
        %{"observed_at" => "2026-12-20T05:05:00.250Z", "path" => "/pricing", "initiator" => "document"},
        %{"observed_at" => "2026-12-20T05:05:10.250Z", "path" => "/contact", "initiator" => "document"}
      ]

      assert SessionSummary.summarize(rows)["pages"] == [
               %{"path" => "/pricing", "first_seen_at" => "2026-12-20T05:00:00Z", "dwell_seconds" => 300},
               %{"path" => "/pricing", "first_seen_at" => "2026-12-20T05:05:00Z", "dwell_seconds" => 10},
               %{"path" => "/contact", "first_seen_at" => "2026-12-20T05:05:10Z", "dwell_seconds" => nil}
             ]
    end

    test "does not report XHR targets or an unload beacon's later path as visited pages" do
      rows = [
        %{"observed_at" => "2026-12-20T05:00:00Z", "path" => "/docs", "initiator" => "spa_hard"},
        %{"observed_at" => "2026-12-20T05:00:00Z", "path" => "/about", "initiator" => "document"},
        %{"observed_at" => "2026-12-20T05:00:02Z", "path" => "/api/search", "initiator" => "xhr"},
        %{"observed_at" => "2026-12-20T05:00:20Z", "path" => "/about", "initiator" => "spa"}
      ]

      assert SessionSummary.summarize(rows)["pages"] == [
               %{"path" => "/docs", "first_seen_at" => "2026-12-20T05:00:00Z", "dwell_seconds" => 20},
               %{"path" => "/about", "first_seen_at" => "2026-12-20T05:00:20Z", "dwell_seconds" => nil}
             ]
    end

    test "keeps distinct paths that share a stored start and folds their duplicate beacons" do
      start = "2026-12-20T05:00:00Z"

      rows = [
        %{"observed_at" => start, "path" => "/pricing", "initiator" => "spa"},
        %{"observed_at" => start, "path" => "/docs", "initiator" => "document"},
        %{"observed_at" => start, "path" => "/about", "initiator" => "spa"},
        %{"observed_at" => start, "path" => "/docs", "initiator" => "unload"},
        %{"observed_at" => start, "path" => "/docs", "initiator" => "spa_hard"},
        %{"observed_at" => "2026-12-20T05:00:09Z", "path" => "/pricing", "initiator" => "spa"}
      ]

      assert SessionSummary.summarize(rows)["pages"] == [
               %{"path" => "/docs", "first_seen_at" => start, "dwell_seconds" => 0},
               %{"path" => "/about", "first_seen_at" => start, "dwell_seconds" => 0},
               %{"path" => "/pricing", "first_seen_at" => start, "dwell_seconds" => 9},
               %{"path" => "/pricing", "first_seen_at" => "2026-12-20T05:00:09Z", "dwell_seconds" => nil}
             ]
    end

    test "never returns a URL embedded in a path" do
      for {path, expected} <- [
            {"/redirect/https://other.example.com/private", "/redirect"},
            {"https://site.example.com/redirect/https://other.example.com/private", "/redirect"},
            {"/redirect/HTTPS%3A%2F%2Fother.example.com%2Fprivate", "/redirect"},
            {"/redirect/https%253a%252f%252fother.example.com%252fprivate", "/redirect"},
            {"/redirect/https:%2F%2Fother.example.com/private", "/redirect"},
            {"/redirect/https:/other.example.com/private", "/redirect"},
            {"/redirect/ftp://other.example.com/private", "/redirect"},
            {"/out/next=https://user@other.example.com/private", "/out"},
            {"/https://other.example.com/private", "/"},
            {"https%3A%2F%2Fother.example.com%2Fprivate", "/"},
            {"/docs?next=https://other.example.com/private", "/docs"},
            {"/docs/https/setup", "/docs/https/setup"},
            {"/wiki/Talk:Setup", "/wiki/Talk:Setup"}
          ] do
        rows = [%{"observed_at" => "2026-12-20T05:00:00Z", "path" => path, "initiator" => "document"}]

        assert [%{"path" => ^expected}] = SessionSummary.summarize(rows)["pages"]
      end
    end

    test "redacts IP addresses and trace or span IDs held in a path" do
      trace_id = "0123456789abcdef0123456789abcdef"

      for {path, expected} <- [
            {"/observability/traces/#{trace_id}", "/observability/traces/:id"},
            {"/observability/traces/#{String.upcase(trace_id)}/spans/0123456789abcdef",
             "/observability/traces/:id/spans/:id"},
            {"/traces/00-#{trace_id}-0123456789abcdef-01", "/traces/:id"},
            {"/lookup/192.0.2.10", "/lookup/:ip"},
            {"/lookup/192.0.2.10:8443/ports", "/lookup/:ip/ports"},
            {"/lookup/192%2E0%2E2%2E10", "/lookup/:ip"},
            {"/lookup/192%252E0%252E2%252E10", "/lookup/:ip"},
            {"/lookup/192.0.2.0%2F24", "/lookup/:ip"},
            {"/lookup/2001:db8::10", "/lookup/:ip"},
            {"/lookup/2001%3Adb8%3A%3A10", "/lookup/:ip"},
            {"/lookup/[2001:DB8:0:0:0:0:0:10]", "/lookup/:ip"},
            {"/lookup/::ffff:192.0.2.10", "/lookup/:ip"},
            {"/docs/edge-agent", "/docs/edge-agent"},
            {"/docs/v1.2.3", "/docs/v1.2.3"},
            {"/docs/oid/1.3.6.1.2.1", "/docs/oid/1.3.6.1.2.1"},
            {"/blog/2026/12/20/feedface", "/blog/2026/12/20/feedface"},
            {"/events/12:30:45", "/events/12:30:45"},
            {"/docs/100%25-uptime%zz", "/docs/100%25-uptime%zz"}
          ] do
        rows = [%{"observed_at" => "2026-12-20T05:00:00Z", "path" => path, "initiator" => "document"}]

        assert [%{"path" => ^expected}] = SessionSummary.summarize(rows)["pages"]
      end
    end

    test "counts views of different traces in the same second separately" do
      rows =
        for trace_id <- [String.duplicate("0a", 16), String.duplicate("0b", 16)] do
          %{"observed_at" => "2026-12-20T05:00:00Z", "path" => "/traces/#{trace_id}", "initiator" => "spa"}
        end

      assert %{"page_count" => 2, "pages" => [%{"path" => "/traces/:id"}, %{"path" => "/traces/:id"}]} =
               SessionSummary.summarize(rows)
    end

    test "counts views of different embedded URLs in the same second separately" do
      start = "2026-12-20T05:00:00Z"

      rows =
        for host <- ["a.example.com", "b.example.com"] do
          %{"observed_at" => start, "path" => "/redirect/https://#{host}/docs", "initiator" => "spa"}
        end

      summary =
        SessionSummary.summarize(
          rows ++ [%{"observed_at" => "2026-12-20T05:00:09Z", "path" => "/docs", "initiator" => "spa"}]
        )

      assert summary["page_count"] == 3

      assert summary["pages"] == [
               %{"path" => "/redirect", "first_seen_at" => start, "dwell_seconds" => 0},
               %{"path" => "/redirect", "first_seen_at" => start, "dwell_seconds" => 9},
               %{"path" => "/docs", "first_seen_at" => "2026-12-20T05:00:09Z", "dwell_seconds" => nil}
             ]
    end

    test "counts paths that differ only beyond the display cap as separate views" do
      start = "2026-12-20T05:00:00Z"
      shared = "/" <> String.duplicate("a", 511)

      rows =
        for suffix <- ["/first", "/second"] do
          %{"observed_at" => start, "path" => shared <> suffix, "initiator" => "spa"}
        end

      assert %{"page_count" => 2, "pages" => [%{"path" => ^shared}, %{"path" => ^shared}]} =
               SessionSummary.summarize(rows)
    end

    test "orders views within the same second by their sub-second start" do
      for {first, second} <- [
            {"2026-12-20T10:00:00.100Z", "2026-12-20T10:00:00.900Z"},
            {"2026-12-20T10:00:00.100", "2026-12-20T10:00:00.900"},
            {~U[2026-12-20 10:00:00.100Z], ~U[2026-12-20 10:00:00.900Z]},
            {~N[2026-12-20 10:00:00.100], ~N[2026-12-20 10:00:00.900]}
          ] do
        summary =
          SessionSummary.summarize([
            %{
              "observed_at" => second,
              "path" => "/a",
              "device_type" => "mobile",
              "referrer" => "https://site.example.com/z"
            },
            %{
              "observed_at" => first,
              "path" => "/z",
              "device_type" => "desktop",
              "referrer" => "https://search.example.com/"
            }
          ])

        assert Enum.map(summary["pages"], & &1["path"]) == ["/z", "/a"]
        assert summary["entry_referrer_origin"] == "https://search.example.com"
        assert summary["device_type"] == "desktop"
        assert summary["session_started_at"] == "2026-12-20T10:00:00Z"
      end
    end

    test "reports only coarse device categories" do
      for {reported, expected} <- [
            {"desktop", "desktop"},
            {" Mobile ", "mobile"},
            {"TABLET", "tablet"},
            {"tv", "tv"},
            {"console", "console"},
            {"bot", "bot"},
            {"4g", nil},
            {"3g", nil},
            {"slow-2g", nil},
            {"wifi", nil},
            {"https://site.example.com/?token=secret", nil},
            {"", nil},
            {nil, nil}
          ] do
        summary =
          SessionSummary.summarize([
            %{"observed_at" => "2026-12-20T05:00:00Z", "path" => "/", "device_type" => reported}
          ])

        assert summary["page_count"] == 1
        assert summary["device_type"] == expected, "unexpected category for #{inspect(reported)}"
      end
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

          assert unknown_summary == @empty_summary
          assert malformed_summary == @empty_summary
        end)

      assert_received {:srql_request, %{"query" => valid_query, "limit" => 250}}

      assert valid_query ==
               "in:rum web_property_id:#{wp_id} session_id:#{valid_unknown} time:last_24h sort:observed_at:asc"

      assert_received {:srql_request, %{"query" => sentinel_query, "limit" => 250}}

      assert ["in:rum", "web_property_id:" <> ^wp_id, "session_id:" <> sentinel, "time:last_24h", "sort:observed_at:asc"] =
               String.split(sentinel_query, " ")

      # The collector truncates session IDs to 128 bytes, so a longer value never matches a row.
      assert byte_size(sentinel) > 128
      assert sentinel =~ ~r/\A[0-9-]+\z/

      refute String.contains?(log, valid_unknown)
      refute String.contains?(log, malformed)
    end
  end

  describe "fetch/3 pagination" do
    setup do
      Process.put(:rum_session_summary_spy, self())
      :ok
    end

    test "reads past pages of supplementary beacons to reach later page views" do
      first = [beacon(0, "/page-0", "document") | for(i <- 1..249, do: beacon(i, "/page-0", "interaction"))]
      second = for i <- 1..10, do: beacon(300 + i, "/page-#{i}", "document")

      Process.put(:rum_session_summary_response, fn
        %{"cursor" => "next"} -> {:ok, %{"results" => second, "pagination" => %{"next_cursor" => nil}}}
        _request -> {:ok, %{"results" => first, "pagination" => %{"next_cursor" => "next"}}}
      end)

      assert {:ok, summary} = fetch_session()
      assert Enum.map(summary["pages"], & &1["path"]) == for(i <- 0..10, do: "/page-#{i}")
    end

    test "stops reading once a later beacon closes the 50th page view" do
      rows = for(i <- 1..50, do: beacon(i, "/page-#{i}", "document")) ++ [beacon(51, "/page-50", "interaction")]

      Process.put(
        :rum_session_summary_response,
        {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => "more"}}}
      )

      assert {:ok, %{"page_count" => 50}} = fetch_session()
      assert_received {:srql_request, _}
      refute_received {:srql_request, _}
    end

    test "reads on when the 50th page view's beacons straddle the cursor" do
      first = for(i <- 1..49, do: beacon(i, "/page-#{i}", "document")) ++ [beacon(50, "/left-to", "document")]
      second = [beacon(50, "/page-50", "spa_hard"), beacon(51, "/page-51", "spa")]

      Process.put(:rum_session_summary_response, fn
        %{"cursor" => "next"} -> {:ok, %{"results" => second, "pagination" => %{"next_cursor" => "more"}}}
        _request -> {:ok, %{"results" => first, "pagination" => %{"next_cursor" => "next"}}}
      end)

      assert {:ok, summary} = fetch_session()
      assert Enum.map(summary["pages"], & &1["path"]) == for(i <- 1..50, do: "/page-#{i}")
      assert_received {:srql_request, _}
      assert_received {:srql_request, %{"cursor" => "next"}}
      refute_received {:srql_request, _}
    end

    test "runs one query for a malformed session ID even when rows and a cursor come back" do
      Process.put(
        :rum_session_summary_response,
        {:ok, %{"results" => [beacon(0, "/", "interaction")], "pagination" => %{"next_cursor" => "more"}}}
      )

      assert {:ok, @empty_summary} =
               SessionSummary.fetch(%{id: Ecto.UUID.generate()}, "malformed", srql_module: FakeSRQL)

      assert_received {:srql_request, _}
      refute_received {:srql_request, _}
    end

    test "reports an error instead of a partial journey when the page budget runs out" do
      Process.put(
        :rum_session_summary_response,
        {:ok, %{"results" => [beacon(0, "/", "document")], "pagination" => %{"next_cursor" => "more"}}}
      )

      capture_log(fn -> assert {:error, :pagination_limit_exceeded} = fetch_session() end)
    end

    test "reports an error instead of a partial journey when a page has no rows list" do
      Process.put(:rum_session_summary_response, fn
        %{"cursor" => "next"} ->
          {:ok, %{}}

        _request ->
          {:ok, %{"results" => [beacon(0, "/", "document")], "pagination" => %{"next_cursor" => "next"}}}
      end)

      capture_log(fn -> assert {:error, :unexpected_response} = fetch_session() end)
    end

    test "returns the error when a later page fails" do
      Process.put(:rum_session_summary_response, fn
        %{"cursor" => "next"} ->
          {:error, :timeout}

        _request ->
          {:ok, %{"results" => [beacon(0, "/", "document")], "pagination" => %{"next_cursor" => "next"}}}
      end)

      capture_log(fn -> assert {:error, :timeout} = fetch_session() end)
    end

    defp fetch_session do
      SessionSummary.fetch(%{id: Ecto.UUID.generate()}, "#{Ecto.UUID.generate()}-s9x1ab", srql_module: FakeSRQL)
    end

    defp beacon(offset, path, initiator) do
      %{
        "observed_at" => DateTime.shift(~U[2026-12-20 05:00:00Z], second: offset),
        "path" => path,
        "initiator" => initiator
      }
    end
  end

  describe "POST /oauth/token scope type" do
    test "rejects a client_credentials scope that is not a string" do
      for scope <- [["read"], %{"read" => true}, 1, false] do
        conn =
          "POST"
          |> build_conn("/oauth/token", nil)
          |> OAuthController.token(%{"grant_type" => "client_credentials", "scope" => scope})

        assert conn.status == 400
        assert Jason.decode!(conn.resp_body)["error"] == "invalid_scope"
      end
    end
  end

  describe "RateLimit plug with :oauth_client subject" do
    test "refuses a request without an authenticated client instead of limiting by IP" do
      opts = RateLimit.init(bucket: :rum_session_summary_unit_test, subject: :oauth_client, limit: 2, window_seconds: 60)
      conn = build_conn("POST", "/api/v1/rum/session-summary", nil)

      for unauthenticated <- [conn, assign(conn, :oauth_client_id, nil), assign(conn, :oauth_client_id, "")] do
        assert_raise FunctionClauseError, fn -> RateLimit.call(unauthenticated, opts) end
      end
    end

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

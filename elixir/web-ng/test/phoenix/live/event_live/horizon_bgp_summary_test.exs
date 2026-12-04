defmodule ServiceRadarWebNGWeb.EventLive.HorizonBgpSummaryTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.EventLive.Show

  @moduletag :db_free

  describe "horizon_bgp_event?/1" do
    test "returns true for horizon bgp log names even without PathSense fields" do
      assert Show.horizon_bgp_event?(%{"log_name" => "horizon.bgp_anomaly"}) == true
      assert Show.horizon_bgp_event?(%{"log_name" => "horizon.bgp_watchlist"}) == true
    end

    test "returns true for zero and non-empty PathSense payloads" do
      assert Show.horizon_bgp_event?(%{"unmapped" => %{"pathsense_score" => 0.0}}) == true
      assert Show.horizon_bgp_event?(%{"unmapped" => %{"pathsense_score" => 0}}) == true
      assert Show.horizon_bgp_event?(%{"raw_data" => ~s({"pathsense_score":"0.0"})}) == true
      assert Show.horizon_bgp_event?(%{"unmapped" => %{"pathsense_band" => "unusual"}}) == true
    end

    test "rejects whitespace, NaN, and non-map inputs" do
      assert Show.horizon_bgp_event?(%{
               "log_name" => "syslog.auth",
               "unmapped" => %{"pathsense_band" => "   "}
             }) == false

      assert Show.horizon_bgp_event?(%{
               "log_name" => "syslog.auth",
               "unmapped" => %{"pathsense_score" => "   "}
             }) == false

      assert Show.horizon_bgp_event?(%{
               "log_name" => "syslog.auth",
               "raw_data" => ~s({"pathsense_score":"NaN"})
             }) == false

      assert Show.horizon_bgp_event?(nil) == false
      assert Show.horizon_bgp_event?("horizon.bgp_anomaly") == false
    end
  end

  describe "horizon_bgp_facts/1" do
    test "prefers unmapped over raw_data JSON fallback and preserves zero scores" do
      event = %{
        "unmapped" => %{
          "pathsense_band" => "   ",
          "pathsense_score" => 0.0,
          "covering_prefix" => "198.51.100.0/24",
          "origin_asn" => 64_512
        },
        "raw_data" => ~s({"pathsense_band":"reference","pathsense_model_date":"20261203"})
      }

      facts = Show.horizon_bgp_facts(event)

      assert facts.has_pathsense? == true
      assert facts.pathsense_band == "reference"
      assert facts.pathsense_score == "0"
      assert facts.pathsense_model_date == "20261203"
      assert facts.origin_asn == "AS64512"
    end

    test "falls back cleanly when raw_data contains invalid JSON" do
      facts =
        Show.horizon_bgp_facts(%{
          "log_name" => "horizon.bgp_watchlist",
          "raw_data" => "{not valid json",
          "unmapped" => %{"observed_prefix" => "203.0.113.0/24", "observed_origin_asn" => "as64555"}
        })

      assert facts.has_pathsense? == false
      assert facts.prefix == "203.0.113.0/24"
      assert facts.origin_asn == "AS64555"
      assert facts.pathsense_score == nil
    end

    test "formats map, nested, and blank as_path entries without raising" do
      map_hops =
        Show.horizon_bgp_facts(%{
          "unmapped" => %{"as_path" => [%{"asn" => 64_512}, %{"as" => "64500"}]}
        })

      mixed_hops =
        Show.horizon_bgp_facts(%{
          "unmapped" => %{"as_path" => [%{asn: 3356}, [64_500, 64_501], %{"org" => "peer"}]}
        })

      blank_hops = Show.horizon_bgp_facts(%{"unmapped" => %{"as_path" => [nil, "   "]}})

      assert map_hops.as_path == "64512 → 64500"
      assert mixed_hops.as_path == ~s(3356 → [64500, 64501] → %{"org" => "peer"})
      assert blank_hops.as_path == nil
    end
  end

  describe "horizon_bgp_summary/1" do
    test "renders Horizon PathSense eyebrow, zero score, non-scalar as_path, and escapes HTML" do
      html =
        render_component(&Show.horizon_bgp_summary/1,
          event: %{
            "log_name" => "horizon.bgp_anomaly",
            "severity" => "High",
            "unmapped" => %{
              "prefix" => "198.51.100.0/24",
              "as_path" => [%{"asn" => 64_512}, %{"as" => "64500"}],
              "pathsense_score" => 0,
              "pathsense_band" => "<img src=x onerror=alert(1)>",
              "pathsense_model_date" => "20261203"
            }
          }
        )

      assert html =~ "Horizon PathSense"
      assert html =~ "64512 → 64500"
      assert html =~ "&lt;img src=x onerror=alert(1)&gt;"
      refute html =~ "<img src=x onerror=alert(1)>"
      assert html =~ "0"
    end

    test "renders Horizon BGP eyebrow when PathSense fields are absent" do
      html =
        render_component(&Show.horizon_bgp_summary/1,
          event: %{
            "log_name" => "horizon.bgp_watchlist",
            "severity" => "Medium",
            "unmapped" => %{
              "observed_prefix" => "203.0.113.0/24",
              "watchlist_id" => "wl-42"
            }
          }
        )

      assert html =~ "Horizon BGP"
      refute html =~ "Horizon PathSense"
      assert html =~ "203.0.113.0/24"
      assert html =~ "wl-42"
    end

    test "renders semantic badge classes for each PathSense band" do
      expected = [
        {"unusual", "sr-ui-badge-warning"},
        {"typical", "sr-ui-badge-info"},
        {"reference", "sr-ui-badge-success"},
        {"uncalibrated", "sr-ui-badge-outline"},
        {"unscored", "sr-ui-badge-ghost"}
      ]

      for {band, css_class} <- expected do
        html =
          render_component(&Show.horizon_bgp_summary/1,
            event: %{
              "log_name" => "horizon.bgp_anomaly",
              "unmapped" => %{"pathsense_band" => band}
            }
          )

        assert html =~ css_class
      end
    end
  end
end

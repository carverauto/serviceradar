defmodule ServiceRadarWebNGWeb.SecurityLive.FindingSummaryTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.SecurityLive.FindingSummary

  @moduletag :db_free

  test "decodes JSON-string StarRocks columns for interface-scoped anomalies" do
    row = %{
      "id" => "evt-if-1",
      "severity" => "High",
      "source" => "serviceradar",
      "log_provider" => "anomaly_detection",
      "message" => "anomaly updated: still open",
      "finding_title" => "anomaly updated: still open",
      "time" => "2026-12-27T21:17:00Z",
      "device" => Jason.encode!(%{"name" => "example-node-01", "ip" => "192.0.2.20", "uid" => "dev-01"}),
      "metadata" => Jason.encode!(%{"service_radar" => %{"source_type" => "anomaly"}}),
      "unmapped" =>
        Jason.encode!(%{
          "provider" => "anomaly_detection",
          "finding_info" => %{"title" => "Interface outbound drop spike"},
          "source_identity" => %{
            "host_id" => "example-node-01",
            "metric_name" => "if_out_discards",
            "if_index" => 11,
            "tags" => %{"interface" => "eth0"}
          },
          "anomaly" => %{
            "reason" => "Sustained packet discards above baseline",
            "z_score" => 8.912,
            "metric_class" => "interface_errors"
          }
        })
    }

    finding = FindingSummary.finding_row(row)

    assert finding.title == "Interface outbound drop spike"
    assert finding.detail == "Sustained packet discards above baseline · z-score 8.91"
    assert finding.device == "example-node-01"
    assert finding.device_ip == "192.0.2.20"
    assert finding.interface == "eth0 (ifIndex 11)"
    assert finding.metric == "if_out_discards"
    assert finding.source == "anomaly_detection"
    assert finding.severity == "High"

    html = render_component(&FindingSummary.finding_card/1, finding: finding, timezone: "Etc/UTC")
    assert html =~ "Interface outbound drop spike"
    assert html =~ "example-node-01 (192.0.2.20)"
    assert html =~ "eth0 (ifIndex 11)"
    assert html =~ "if_out_discards"
    assert html =~ "z-score 8.91"
    assert html =~ "anomaly_detection"
  end

  test "supports decoded maps for device-scoped anomalies and K8s Trivy findings" do
    device_row = %{
      "id" => "evt-dev-1",
      "severity" => "Critical",
      "log_provider" => "serviceradar",
      "message" => "anomaly updated: still open",
      "device" => %{"hostname" => "example-router-02", "ip" => "198.51.100.14"},
      "metadata" => %{
        "finding_info" => %{
          "title" => "CPU utilization anomaly",
          "dimensions" => %{"score" => 0.94}
        }
      },
      "unmapped" => %{
        "collector" => "sysmon_anomaly",
        "anomaly" => %{"metric_class" => "cpu"}
      }
    }

    trivy_row = %{
      "id" => "evt-trivy-1",
      "severity" => "High",
      "source" => "serviceradar",
      "log_provider" => "trivy",
      "finding_title" => "ClusterRole grants wildcard permissions",
      "metadata" => %{
        "service_radar" => %{
          "resource_name" => "ClusterRole/example-role",
          "namespace" => "security-system"
        }
      }
    }

    overview = FindingSummary.build_overview([device_row, trivy_row], "in:security_findings")

    assert overview.total == 2
    assert overview.critical_high == 2
    assert [first, second] = overview.recent

    assert first.title == "CPU utilization anomaly"
    assert first.device == "example-router-02"
    assert first.device_ip == "198.51.100.14"
    assert first.interface == nil
    assert first.metric == "cpu"
    assert first.detail == "anomaly updated: still open · score 0.94"
    assert first.source == "sysmon_anomaly"

    assert second.title == "ClusterRole grants wildcard permissions"
    assert second.resource == "ClusterRole/example-role"
    assert second.source == "trivy"
  end

  test "tolerates malformed JSON strings without crashing" do
    row = %{
      "id" => "evt-bad-json",
      "severity" => "High",
      "device" => "{not valid json",
      "metadata" => "[]",
      "unmapped" => "{truncated",
      "message" => "Fallback message"
    }

    finding = FindingSummary.finding_row(row)
    assert finding.title == "Fallback message"
    assert finding.device == nil
    assert finding.interface == nil
    assert finding.source == "unknown"
  end
end

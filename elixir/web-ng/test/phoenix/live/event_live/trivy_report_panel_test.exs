defmodule ServiceRadarWebNGWeb.EventLive.TrivyReportPanelTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.EventLive.TrivyReportPanel

  @moduletag :db_free

  test "renders ClusterRbacAssessmentReport checks with failed checks prioritized" do
    event = %{
      "log_provider" => "trivy",
      "raw_data" =>
        Jason.encode!(%{
          "cluster_id" => "example-cluster",
          "owner_ref" => %{"kind" => "ClusterRole", "name" => "example-role", "uid" => "uid-1"},
          "report_kind" => "ClusterRbacAssessmentReport",
          "summary" => %{"criticalCount" => 0, "highCount" => 1, "mediumCount" => 0, "lowCount" => 1},
          "report" => %{
            "kind" => "ClusterRbacAssessmentReport",
            "report" => %{
              "scanner" => %{"name" => "Trivy", "version" => "0.30.0"},
              "checks" => [
                %{
                  "checkID" => "AVD-KSV-0001",
                  "severity" => "CRITICAL",
                  "success" => true,
                  "title" => "Passed control"
                },
                %{
                  "checkID" => "AVD-KSV-9999",
                  "severity" => "HIGH",
                  "success" => false,
                  "title" => "Avoid wildcard verbs",
                  "description" => "Wildcard verbs expand RBAC blast radius.",
                  "remediation" => "Restrict verbs to the minimum required set.",
                  "messages" => ["ClusterRole 'example-role' allows '*' verbs"]
                }
              ]
            }
          }
        })
    }

    assert TrivyReportPanel.trivy_report?(event)
    report = TrivyReportPanel.extract_report(event)
    assert Enum.map(report.checks, & &1.check_id) == ["AVD-KSV-9999", "AVD-KSV-0001"]

    html = render_component(&TrivyReportPanel.panel/1, event: event)
    assert html =~ "ClusterRole/example-role"
    assert html =~ "example-cluster"
    assert html =~ "Trivy 0.30.0"
    assert html =~ "High: 1"
    assert html =~ "AVD-KSV-9999"
    assert html =~ "Avoid wildcard verbs"
    assert html =~ "Wildcard verbs expand RBAC blast radius."
    assert html =~ "Restrict verbs to the minimum required set."
    assert html =~ "Failed"
  end

  test "renders VulnerabilityReport rows and drops unsafe links" do
    event = %{
      "log_provider" => "trivy",
      "raw_data" => %{
        "report_kind" => "VulnerabilityReport",
        "owner_ref" => %{"kind" => "Deployment", "name" => "example-api", "namespace" => "app-ns"},
        "report" => %{
          "report" => %{
            "vulnerabilities" => [
              %{
                "vulnerabilityID" => "CVE-2099-0001",
                "severity" => "CRITICAL",
                "resource" => "example-lib",
                "installedVersion" => "1.0.0",
                "fixedVersion" => "1.0.2",
                "title" => "Synthetic buffer overflow",
                "primaryLink" => "https://avd.example.test/CVE-2099-0001"
              },
              %{
                "vulnerabilityID" => "CVE-2099-0002",
                "severity" => "HIGH",
                "resource" => "other-lib",
                "installedVersion" => "2.0.0",
                "primaryLink" => "javascript:alert(1)"
              }
            ]
          }
        }
      }
    }

    html = render_component(&TrivyReportPanel.panel/1, event: event)
    assert html =~ "CVE-2099-0001"
    assert html =~ "example-lib"
    assert html =~ "1.0.0"
    assert html =~ "1.0.2"
    assert html =~ "https://avd.example.test/CVE-2099-0001"
    refute html =~ "javascript:alert(1)"
  end

  test "renders ExposedSecretReport without leaking raw match text" do
    event = %{
      "log_provider" => "trivy",
      "raw_data" => %{
        "report_kind" => "ExposedSecretReport",
        "report" => %{
          "report" => %{
            "secrets" => [
              %{
                "ruleID" => "synthetic-token",
                "severity" => "HIGH",
                "category" => "API Key",
                "title" => "Embedded synthetic token",
                "target" => "etc/app/config.yaml",
                "match" => "DO_NOT_RENDER_THIS_SECRET"
              }
            ]
          }
        }
      }
    }

    html = render_component(&TrivyReportPanel.panel/1, event: event)
    assert html =~ "synthetic-token"
    assert html =~ "API Key"
    assert html =~ "etc/app/config.yaml"
    refute html =~ "DO_NOT_RENDER_THIS_SECRET"
  end

  test "returns false for non-Trivy events" do
    refute TrivyReportPanel.trivy_report?(%{"log_provider" => "falco", "message" => "Shell spawned"})
    refute TrivyReportPanel.trivy_report?(nil)
  end
end

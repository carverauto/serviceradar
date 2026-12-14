defmodule ServiceRadarWebNGWeb.DeviceLive.OcsfComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DeviceLive.OcsfComponents

  @moduletag :db_free

  test "Risk & Compliance falls back to the score of the known vulnerabilities" do
    device_row = %{"risk_score" => 0, "risk_level" => "Info", "is_active" => true, "is_managed" => true}

    html = render_component(&OcsfComponents.ocsf_info_section/1, device_row: device_row, vulnerability_score: 90)
    assert html =~ "Risk score 90 out of 100"
    assert html =~ "Critical"
    refute html =~ ~r/>\s*Info\s*</

    html = render_component(&OcsfComponents.ocsf_info_section/1, device_row: device_row)
    assert html =~ "Risk score 0 out of 10"
    assert html =~ ~r/>\s*Info\s*</
  end

  test "Risk & Compliance shows one radial score and spans the full width" do
    html =
      render_component(&OcsfComponents.ocsf_info_section/1,
        device_row: %{
          "risk_score" => 6,
          "risk_level" => "low",
          "is_active" => true,
          "is_managed" => true,
          "is_trusted" => true
        }
      )

    assert html =~ ~s(data-role="risk-compliance-card")
    assert html =~ ~s(data-role="risk-score-radial")
    assert html =~ "radial-progress"
    assert html =~ "6"
    assert html =~ "/10"
    refute html =~ "Risk Score"
    assert html =~ ~s(data-role="risk-level-badge")
    assert html =~ "Low"
    assert html =~ "sr-ui-badge-success"
  end
end

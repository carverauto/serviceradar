defmodule ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [to_form: 2]
  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryComponents

  @moduletag :db_free

  test "renders confirmed, candidate, and history in separate assessment sections" do
    pages = %{
      confirmed: page([assessment()], 1),
      candidates:
        page(
          [
            assessment(%{
              id: "candidate-1",
              cve_id: "CVE-2099-424202",
              assessment: "candidate",
              disposition: "unknown",
              freshness: "stale",
              authority: nil,
              applicability_reason: "unknown NVD environment terms"
            })
          ],
          1
        ),
      history:
        page(
          [
            assessment(%{
              id: "history-1",
              cve_id: "CVE-2099-424203",
              status: "resolved",
              disposition: "fixed",
              transition_reason: "package upgraded"
            })
          ],
          1
        )
    }

    html = render_inventory(pages)

    assert html =~ "Confirmed vulnerabilities"
    assert html =~ "Unverified candidates"
    assert html =~ "History"
    assert html =~ "fixture:SYNTH-2099-1"
    assert html =~ "ubuntu / noble"
    assert html =~ "3.2.1-1ubuntu7.4"
    assert html =~ "3.2.1-1ubuntu7.6"
    assert html =~ "Fresh"
    assert html =~ "unknown NVD environment terms"
    assert html =~ "Resolved · fixed"
    assert html =~ "package upgraded"
    assert html =~ ~s(data-assessment-id="assessment-1")
    assert html =~ ~s(data-assessment-id="candidate-1")
    assert html =~ ~s(data-assessment-id="history-1")
  end

  test "candidate totals remain neutral and are not included in the confirmed count" do
    pages = %{
      confirmed: page([], 0),
      candidates:
        page(
          [
            assessment(%{
              id: "candidate-1",
              assessment: "candidate",
              disposition: "unknown",
              freshness: "stale"
            })
          ],
          73
        ),
      history: page([], 0)
    }

    html = render_inventory(pages)

    assert html =~ "0 confirmed"
    assert html =~ "73 candidates"
    refute html =~ "73 actionable"
    assert html =~ ~s(data-section="candidates")
  end

  test "a stale candidate negative is not presented as currently patched or not affected" do
    pages = %{
      confirmed: page([], 0),
      candidates:
        page(
          [
            assessment(%{
              id: "candidate-negative",
              assessment: "candidate",
              disposition: "not_affected",
              freshness: "stale",
              applicability_reason: "negative assertion is stale; refresh required"
            })
          ],
          1
        ),
      history: page([], 0)
    }

    html = render_inventory(pages)

    assert html =~ "Unverified candidate"
    assert html =~ "negative assertion is stale; refresh required"
    refute html =~ "Patched"
    refute html =~ "Currently not affected"
  end

  test "vulnerability assessments show a loading row instead of confirmed-empty copy" do
    html = render_inventory(%{confirmed: page([], 0), candidates: page([], 0), history: page([], 0)}, true)

    assert html =~ "Loading vulnerability assessments"
    refute html =~ "No confirmed vulnerabilities"
  end

  test "the package modal shows the title and link of a vulnerability" do
    assessment =
      assessment(%{
        kev: true,
        epss_score: 0.12345,
        evidence: %{
          "title" => "Synthetic vulnerability title",
          "url" => "https://security.example.invalid/advisories/CVE-2099-424201",
          "origin_unknown" => true,
          "exploited_sources" => [%{"source" => "vulncheck-kev", "added_on" => "2099-01-01"}]
        }
      })

    html =
      render_component(&EndpointInventoryComponents.endpoint_inventory_package_modal/1,
        show: true,
        package: %{
          id: "package-1",
          name: "libstarling-fetch3",
          version: "3.2.1-1ubuntu7.4"
        },
        assessment_details: %{assessments: [assessment]},
        vulnerability_check: check(:available)
      )

    assert html =~ "Confirmed vulnerabilities"
    assert html =~ "fixture:SYNTH-2099-1"
    assert html =~ "Synthetic vulnerability title"
    assert html =~ "https://security.example.invalid/advisories/CVE-2099-424201"
    assert html =~ "Origin unknown"
    assert html =~ ~s(data-source="vulncheck-kev")
    assert html =~ "/images/vendors/vulncheck.svg"
    assert html =~ "12.3%"
  end

  test "the agent package points to the reporting agent for its binary version" do
    html =
      render_component(&EndpointInventoryComponents.endpoint_inventory_package_modal/1,
        show: true,
        package: %{
          id: "package-2",
          name: "serviceradar-agent",
          version: "0.5.6-1",
          package_manager: "dpkg",
          agent_id: "agent-blue"
        },
        assessment_details: %{},
        vulnerability_check: check(:available)
      )

    assert html =~ "0.5.6-1"
    assert html =~ "OS package"
    assert html =~ ~s(href="/agents/agent-blue")
  end

  test "hides the assessment modal when it is not shown" do
    html =
      render_component(&EndpointInventoryComponents.endpoint_inventory_match_modal/1,
        show: false,
        match: assessment()
      )

    refute html =~ "CVE-2099-424201"
    refute html =~ "endpoint-match-modal"
  end

  test "an empty list says so only when the packages were checked" do
    empty = %{confirmed: page([], 0), candidates: page([], 0), history: page([], 0)}
    render = &render_inventory(empty, false, &1)

    assert render.(check(:available)) =~ "No confirmed vulnerabilities."
    refute render.(check(:available)) =~ "vulnerability-check-notice"

    for {check, text} <- [
          {check(:not_configured), "Vulnerabilities are not checked."},
          {check(:available, state: :waiting), "The installed packages have not been checked yet."},
          {check(:available, state: :failed), "The installed packages could not be checked."},
          {check(:unreachable), "The vulnerability service is not reachable since"},
          {check(:key_rejected), "does not accept the key since"},
          {check(:subscription_ended), "The subscription of the vulnerability service ended."},
          {check(:available, not_judged: %{"no_data" => 3}), "3 packages were not checked"},
          {check(:available, incomplete: [%{"ecosystem" => "brew", "state" => "partial"}]),
           "The vulnerability data for brew packages is incomplete."},
          {check(:available, not_judged: %{"not_covered" => 1}),
           "built outside their distribution and no product data covers them"},
          {check(:available,
             incomplete: [%{"ecosystem" => "deb", "origin_source" => "products", "state" => "partial"}]
           ), "The product data for deb packages built outside their distribution is incomplete."},
          {check_with_data(:expired, :expired, "The vulnerability data has not been renewed since 2099-01-02."),
           "The vulnerability data has expired."},
          {check_with_data(:available, :outdated, "Import a newer bundle by 2099-01-09."),
           "Import a newer bundle by 2099-01-09."},
          {check_with_data(:available, :old, "The vulnerability data was generated on 2099-01-02."),
           "The vulnerability data is old."}
        ] do
      html = render.(check)
      assert html =~ text
      assert html =~ ~s(data-testid="vulnerability-check-notice")
      refute html =~ "No confirmed vulnerabilities."
    end
  end

  test "a remark about complete data is shown with the results" do
    empty = %{confirmed: page([], 0), candidates: page([], 0), history: page([], 0)}
    reason = "the publisher lists only vulnerabilities that have a fix"
    remarks = for release <- ["8", "9"], do: %{"ecosystem" => "rpm", "release" => release, "reason" => reason}
    note = "For rpm packages: the publisher lists only vulnerabilities that have a fix."

    for service_state <- [:available, :unreachable, :key_rejected, :subscription_ended, :expired] do
      html = render_inventory(empty, false, check(service_state, remarks: remarks))
      assert [_before, _after] = String.split(html, note)
    end

    html = render_inventory(empty, false, check(:available, remarks: remarks))
    assert html =~ "No confirmed vulnerabilities."
    refute html =~ "is incomplete"
  end

  defp check_with_data(service_state, freshness, message) do
    check = check(service_state)
    data = %{freshness: freshness, valid_until: ~U[2099-01-09 00:00:00Z]}
    %{check | service: %{check.service | data: data, message: message}}
  end

  defp check(service_state, device \\ []) do
    %{
      service: %{
        state: service_state,
        since: ~U[2099-01-01 01:00:00Z],
        last_contact_at: ~U[2099-01-01 01:00:00Z],
        import_only: false,
        data: nil,
        message: nil
      },
      device:
        Map.merge(%{state: :checked, checked_at: nil, not_judged: %{}, incomplete: [], remarks: []}, Map.new(device))
    }
  end

  defp render_inventory(pages, loading \\ false, check \\ check(:available)) do
    render_component(&EndpointInventoryComponents.endpoint_inventory_section/1,
      query_form: to_form(%{}, as: :endpoint_inventory_query),
      cohort_form: to_form(%{}, as: :endpoint_inventory_cohort_query),
      package_filter_form: to_form(%{}, as: :endpoint_inventory_filter),
      vulnerability_assessments: pages,
      vulnerability_check: check,
      loading: loading,
      has_inventory: true,
      show_controls: false
    )
  end

  defp page(rows, total) do
    %{rows: rows, total: total, limit: 50, truncated?: total > length(rows)}
  end

  defp assessment(overrides \\ %{}) do
    Map.merge(
      %{
        id: "assessment-1",
        endpoint_package_ref: "package-1",
        cve_id: "CVE-2099-424201",
        advisory_id: "SYNTH-2099-1",
        status: "active",
        assessment: "confirmed",
        disposition: "affected",
        authority: "fixture:SYNTH-2099-1",
        applicability_reason: "exact Ubuntu Noble package range",
        authority_as_of: ~U[2099-01-02 01:00:00Z],
        freshness: "fresh",
        provider: "fixture-ubuntu",
        feed_key: "fixture-ubuntu-advisory",
        package_namespace: "ubuntu",
        package_release: "noble",
        package_name: "libstarling-fetch3",
        package_manager: "dpkg",
        installed_version: "3.2.1-1ubuntu7.4",
        fixed_version: "3.2.1-1ubuntu7.6",
        severity: "high",
        cvss_score: 7.5,
        kev: false,
        exploit_available: false,
        first_seen_at: ~U[2099-01-01 01:00:00Z],
        last_seen_at: ~U[2099-01-02 01:00:00Z],
        resolved_at: nil,
        transition_reason: nil,
        evidence: %{},
        metadata: %{}
      },
      overrides
    )
  end
end

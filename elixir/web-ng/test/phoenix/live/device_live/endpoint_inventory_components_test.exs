defmodule ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [to_form: 2]
  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryComponents
  alias ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryData
  alias ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryFindings

  @moduletag :db_free

  test "shows one list at a time and how many CVEs the others have" do
    document =
      :candidates
      |> vulnerabilities(
        [
          assessment(%{
            id: "candidate-1",
            assessment: "candidate",
            disposition: "unknown",
            freshness: "stale",
            fixed_version: nil,
            applicability_reason: "unknown NVD environment terms"
          })
        ],
        %{fixable: {57, 0}, unfixed: {995, 2}, candidates: {1, 0}, history: {177, 3}}
      )
      |> render_inventory()

    tabs = LazyHTML.query(document, ~s([role="tab"]))

    assert Enum.map(tabs, &(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" "))) == [
             "Fix available 57",
             "No fix yet 995 2 exploited",
             "Unverified 1",
             "History 177"
           ]

    assert LazyHTML.attribute(tabs, "aria-selected") == ["false", "false", "true", "false"]
    assert [row] = Enum.to_list(LazyHTML.query(document, ~s([data-testid="cve-finding"])))
    assert LazyHTML.text(row) =~ "unknown NVD environment terms"

    # Whether a candidate is vulnerable at all is not known, so neither is a fix.
    refute LazyHTML.text(row) =~ "No fix yet"
  end

  test "lists a CVE once, with its packages and the version that fixes it" do
    document =
      :fixable
      |> vulnerabilities([
        assessment(%{id: "fixable-cli", fixed_version: nil, package_name: "starling-cli"}),
        assessment(%{id: "fixable-lib"}),
        assessment(%{id: "other", cve_id: "CVE-2099-424299", cvss_score: 5.0})
      ])
      |> render_inventory()

    rows = LazyHTML.query(document, ~s([data-testid="cve-finding"]))
    assert LazyHTML.attribute(rows, "data-cve") == ["CVE-2099-424201", "CVE-2099-424299"]

    text = rows |> Enum.at(0) |> LazyHTML.text()
    assert text =~ "libstarling-fetch3, starling-cli"
    assert text =~ "3.2.1-1ubuntu7.6"
  end

  test "marks a confirmed CVE without a fixed version" do
    document =
      :unfixed
      |> vulnerabilities([assessment(%{fixed_version: nil})])
      |> render_inventory()

    assert document |> LazyHTML.query(~s([data-testid="cve-finding"])) |> LazyHTML.text() =~ "No fix yet"
  end

  test "pages through the list that is shown" do
    page = vulnerabilities(:unfixed, [assessment(%{fixed_version: nil})], %{unfixed: {41, 0}})
    document = render_inventory(%{page | page: 3, total: 41})

    assert LazyHTML.text(document) =~ "Page 3 of 3"

    controls = LazyHTML.query(document, ~s(button[phx-click="endpoint_inventory_vulnerability_page"]))
    assert LazyHTML.attribute(controls, "phx-value-page") == ["2", "4"]
    assert controls |> Enum.at(1) |> LazyHTML.attribute("disabled") == [""]
  end

  test "the CVE detail states the fix of every affected package and what any of them says of the CVE" do
    cli =
      assessment(%{
        id: "assessment-2",
        endpoint_package_ref: "package-2",
        package_name: "starling-cli",
        fixed_version: nil,
        severity: "critical",
        cvss_score: 9.8,
        kev: true,
        exploit_available: true
      })

    [cve] =
      EndpointInventoryFindings.by_cve([assessment(), cli], [
        %{
          id: "raw-nvd",
          endpoint_package_ref: "package-1",
          cve_id: cli.cve_id,
          provider: "nvd",
          advisory: %{title: cli.cve_id, references: ["https://nvd.example.com/starling"]}
        },
        %{
          id: "raw-kev",
          endpoint_package_ref: "package-2",
          cve_id: cli.cve_id,
          provider: "cisa",
          advisory: %{
            title: "Starling command injection",
            description: "Synthetic exploited vulnerability",
            references: ["https://kev.example.com/starling"],
            metadata: %{"cwes" => ["CWE-78"]},
            raw: %{"requiredAction" => "Apply the synthetic update"}
          }
        }
      ])

    assert %{id: "assessment-1", package_name: "libstarling-fetch3", fixed_version: "3.2.1-1ubuntu7.6"} = cve.primary
    assert %{kev: true, exploit_available: true, severity: "critical", cvss_score: 9.8} = cve.primary

    html =
      render_component(&EndpointInventoryComponents.endpoint_inventory_match_modal/1,
        show: true,
        cve: cve
      )

    rows =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-testid="cve-packages"] tbody tr))
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.split()))

    assert html =~ "CVE-2099-424201"

    for text <- [
          "Starling command injection",
          "Synthetic exploited vulnerability",
          "Apply the synthetic update",
          "CWE-78",
          "https://nvd.example.com/starling",
          "https://kev.example.com/starling"
        ],
        do: assert(html =~ text)

    assert rows == [
             ["libstarling-fetch3", "3.2.1-1ubuntu7.4", "3.2.1-1ubuntu7.6"],
             ["starling-cli", "3.2.1-1ubuntu7.4", "No", "fix", "yet"]
           ]
  end

  test "a stale candidate negative is not presented as currently patched or not affected" do
    text =
      :candidates
      |> vulnerabilities([
        assessment(%{
          assessment: "candidate",
          disposition: "not_affected",
          freshness: "stale",
          applicability_reason: "negative assertion is stale; refresh required"
        })
      ])
      |> render_inventory()
      |> LazyHTML.text()

    assert text =~ "negative assertion is stale; refresh required"
    refute text =~ "Patched"
    refute text =~ "Currently not affected"
  end

  test "an empty list says so only once it is loaded" do
    empty = vulnerabilities(:fixable, [])

    assert empty |> render_inventory(true) |> LazyHTML.text() =~ "Loading vulnerabilities"
    refute empty |> render_inventory(true) |> LazyHTML.text() =~ "No confirmed vulnerability"
    assert empty |> render_inventory() |> LazyHTML.text() =~ "No confirmed vulnerability that an update fixes"
  end

  test "a host without findings is only called clean when there is security data for it" do
    text = fn view, coverage, counts ->
      view
      |> vulnerabilities([], counts)
      |> Map.put(:coverage, coverage)
      |> render_inventory()
      |> LazyHTML.text()
    end

    ready = %{system: "Debian", state: :ready}

    gaps = [
      %{system: "Fedora Linux", state: :none},
      %{system: "Homebrew packages (NVD feed)", state: :off},
      %{system: "macOS", state: :loading}
    ]

    assert text.(:unfixed, [ready], %{}) =~ "No confirmed vulnerabilities."

    for view <- [:fixable, :candidates] do
      shown = text.(view, [ready | gaps], %{})
      assert shown =~ "ServiceRadar has no security data for Fedora Linux."
      assert shown =~ "Security data for Homebrew packages (NVD feed) is turned off."
      assert shown =~ "Security data for macOS has not finished loading."
      refute shown =~ "Debian"
      refute shown =~ "No confirmed vulnerabilities"
    end

    # The other list has confirmed ones.
    refute text.(:fixable, [], %{unfixed: {3, 0}}) =~ "No confirmed vulnerabilities."
  end

  test "a finding that a restart fixes says so in the list and in its details" do
    waiting =
      assessment(%{installed_version: "9.1.0-5", fixed_version: "9.1.0-7", evidence: %{"restart_required" => "9.1.0-9"}})

    shown = fn finding -> :fixable |> vulnerabilities([finding]) |> render_inventory() |> LazyHTML.text() end
    assert shown.(waiting) =~ "Restart needed"
    refute shown.(assessment()) =~ "Restart needed"
    refute shown.(%{waiting | status: "resolved", disposition: "fixed"}) =~ "Restart needed"

    details = [
      render_component(&EndpointInventoryComponents.endpoint_inventory_match_modal/1,
        show: true,
        cve: hd(EndpointInventoryFindings.by_cve([waiting]))
      ),
      render_component(&EndpointInventoryComponents.endpoint_inventory_package_modal/1,
        show: true,
        package: %{id: "package-1", name: "linux-image", version: "9.1.0-5"},
        assessment_details: %{assessments: [waiting], supporting_matches: []}
      )
    ]

    for html <- details, do: assert(html =~ "9.1.0-9 has the fix and is installed. Restart the host")
  end

  test "package modal uses assessments for decisions and raw advisories for detail enrichment" do
    assessment = assessment()

    details = %{
      assessments: [assessment],
      supporting_matches: [
        %{
          id: "raw-1",
          endpoint_package_ref: assessment.endpoint_package_ref,
          cve_id: assessment.cve_id,
          provider: "nvd",
          feed_key: "nist-nvd2",
          advisory: %{
            title: "Synthetic package advisory detail",
            description: "Synthetic supporting description",
            references: ["https://security.example.invalid/advisories/CVE-2099-424201"]
          },
          metadata: %{}
        }
      ],
      supporting_matches_total: 1,
      supporting_matches_truncated?: false
    }

    html =
      render_component(&EndpointInventoryComponents.endpoint_inventory_package_modal/1,
        show: true,
        package: %{
          id: "package-1",
          name: "libstarling-fetch3",
          version: "3.2.1-1ubuntu7.4"
        },
        assessment_details: details
      )

    assert html =~ "Confirmed vulnerabilities"
    assert html =~ "fixture:SYNTH-2099-1"
    assert html =~ "Synthetic supporting description"
    assert html =~ "https://security.example.invalid/advisories/CVE-2099-424201"

    refute html =~
             "nvd / nist-nvd2</span>\n          </div>\n          <div>\n            <span class=\"text-sr-muted\">Authority"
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
        assessment_details: %{}
      )

    assert html =~ "0.5.6-1"
    assert html =~ "OS package"
    assert html =~ ~s(href="/agents/agent-blue")
  end

  test "hides the assessment modal when it is not shown" do
    html =
      render_component(&EndpointInventoryComponents.endpoint_inventory_match_modal/1,
        show: false,
        cve: hd(EndpointInventoryFindings.by_cve([assessment()]))
      )

    refute html =~ "CVE-2099-424201"
    refute html =~ "endpoint-match-modal"
  end

  defp render_inventory(vulnerabilities, loading \\ false) do
    (&EndpointInventoryComponents.endpoint_inventory_section/1)
    |> render_component(
      query_form: to_form(%{}, as: :endpoint_inventory_query),
      cohort_form: to_form(%{}, as: :endpoint_inventory_cohort_query),
      package_filter_form: to_form(%{}, as: :endpoint_inventory_filter),
      vulnerabilities: vulnerabilities,
      loading: loading,
      has_inventory: true,
      show_controls: false
    )
    |> LazyHTML.from_fragment()
  end

  # `counts` gives the total and the exploited CVEs of a list.
  defp vulnerabilities(view, rows, counts \\ %{}) do
    empty = EndpointInventoryData.empty_vulnerabilities()
    counts = Map.new(counts, fn {view, {total, exploited}} -> {view, %{total: total, exploited: exploited}} end)

    %{empty | view: view, rows: rows, total: length(rows), summary: Map.merge(empty.summary, counts)}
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
        supporting_match_ids: [],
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

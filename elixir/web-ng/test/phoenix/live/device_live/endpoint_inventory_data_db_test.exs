defmodule ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryDataDbTest do
  use ServiceRadarWebNG.DataCase, async: false

  alias ServiceRadar.Inventory.EndpointPackage
  alias ServiceRadar.Inventory.EndpointVulnerabilityAssessment
  alias ServiceRadar.Inventory.EndpointVulnerabilityMatch
  alias ServiceRadar.Inventory.VulnerabilityAdvisory
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AccountsFixtures
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryData

  @moduletag :web_ng_shared_fixture_db

  setup do
    user = AshTestHelpers.admin_user_fixture()
    %{scope: Scope.for_user(user)}
  end

  test "counts and limits assessment partitions independently and keeps modal evidence separate", %{
    scope: scope
  } do
    unique = System.unique_integer([:positive])
    device_uid = "sr:assessment-ui-#{unique}"
    now = DateTime.utc_now()

    endpoint_package =
      EndpointPackage
      |> Ash.Changeset.for_create(:create, %{
        coordinate_key: "pkg:deb/ubuntu/libstarling-fetch3@3.2.1-1ubuntu7.#{unique}?distro=noble",
        purl_canonical: "pkg:deb/ubuntu/libstarling-fetch3@3.2.1-1ubuntu7.#{unique}?distro=noble",
        package_manager: "dpkg",
        name: "libstarling-fetch3",
        version: "3.2.1-1ubuntu7.#{unique}",
        architecture: "amd64",
        ecosystem: "deb",
        source_scope: "host",
        metadata: %{}
      })
      |> Ash.create!(scope: scope)

    advisory =
      VulnerabilityAdvisory
      |> Ash.Changeset.for_create(:upsert, %{
        provider: "fixture-nvd",
        feed_key: "fixture-nvd-feed",
        source_object_id: "CVE-2099-1001-#{unique}",
        advisory_id: "CVE-2099-1001",
        cve_id: "CVE-2099-1001",
        title: "Supporting raw advisory",
        description: "Raw detail enrichment only",
        references: ["https://security.example.invalid/advisories/CVE-2099-1001"],
        severity: "high",
        cvss_score: 7.5,
        metadata: %{}
      })
      |> Ash.create!(scope: scope)

    match_attrs = %{
      device_uid: device_uid,
      endpoint_package_ref: endpoint_package.id,
      advisory_ref: advisory.id,
      provider: "fixture-nvd",
      feed_key: "fixture-nvd-feed",
      advisory_id: "CVE-2099-1001",
      cve_id: "CVE-2099-1001",
      coordinate_type: "cpe",
      coordinate_value: "cpe:2.3:a:example:starling_fetch:*:*:*:*:*:*:*:*",
      confidence: "medium",
      status: "active",
      severity: "high",
      cvss_score: 7.5,
      evidence: %{},
      first_seen_at: now,
      last_seen_at: now,
      metadata: %{}
    }

    create_match! = fn overrides ->
      EndpointVulnerabilityMatch
      |> Ash.Changeset.for_create(:upsert, Map.merge(match_attrs, overrides))
      |> Ash.create!(scope: scope)
    end

    raw_match = create_match!.(%{})

    Enum.each(1..55, fn index ->
      create_assessment!(scope, endpoint_package.id, device_uid, now,
        id_suffix: "candidate-#{index}",
        cve_id: "CVE-2099-#{2000 + index}",
        assessment: "candidate",
        disposition: "unknown",
        freshness: "stale",
        applicability_reason: "candidate #{index}"
      )
    end)

    Enum.each(1..3, fn index ->
      create_assessment!(scope, endpoint_package.id, device_uid, now,
        id_suffix: "confirmed-#{index}",
        cve_id: "CVE-2099-#{1000 + index}",
        assessment: "confirmed",
        disposition: "affected",
        freshness: "fresh",
        authority: "fixture:SYNTH-2099-#{index}",
        applicability_reason: "exact Ubuntu range",
        supporting_match_ids: if(index == 1, do: [raw_match.id], else: [])
      )
    end)

    Enum.each(1..2, fn index ->
      create_assessment!(scope, endpoint_package.id, device_uid, now,
        id_suffix: "history-#{index}",
        cve_id: "CVE-2099-#{3000 + index}",
        status: "resolved",
        assessment: "confirmed",
        disposition: "fixed",
        freshness: "fresh",
        authority: "fixture:SYNTH-2099-history-#{index}",
        applicability_reason: "fixed Ubuntu range",
        transition_reason: "package upgraded",
        resolved_at: now
      )
    end)

    inventory = EndpointInventoryData.load(scope, device_uid)

    assert %{
             fixable: %{total: 3},
             unfixed: %{total: 0},
             candidates: %{total: 55},
             history: %{total: 2}
           } = inventory.vulnerabilities.summary

    assert inventory.vulnerabilities.view == :fixable
    assert length(inventory.vulnerabilities.rows) == 3
    assert length(inventory.priority_assessments) == 3

    last = EndpointInventoryData.load_vulnerabilities(scope, device_uid, view: :candidates, page: 3)
    assert last.total == 55
    assert length(last.rows) == 15
    assert Enum.all?(last.rows, &(&1.assessment == "candidate"))

    details =
      EndpointInventoryData.load_package_vulnerabilities(
        scope,
        device_uid,
        to_string(endpoint_package.id)
      )

    assert length(details.assessments) == 60
    assert Enum.count(details.assessments, &(&1.assessment == "candidate")) == 55
    assert Enum.count(details.assessments, &(&1.status == "resolved")) == 2
    assert details.supporting_matches_total == 1
    assert [support] = details.supporting_matches
    assert support.id == raw_match.id
    assert support.advisory.description == "Raw detail enrichment only"

    # A CVE in the history is explained by matches that are resolved as well.
    resolved_match =
      create_match!.(%{
        cve_id: "CVE-2099-3001",
        coordinate_value: "cpe:2.3:a:example:starling_fetch:3.2.0:*:*:*:*:*:*:*",
        status: "resolved",
        resolved_at: now
      })

    history = EndpointInventoryData.load_vulnerabilities(scope, device_uid, view: :history, search: "CVE-2099-3001")
    assert [support] = EndpointInventoryData.load_supporting_matches(scope, history.rows)
    assert support.id == resolved_match.id
    assert support.advisory.description == "Raw detail enrichment only"
  end

  test "counts and lists the CVEs of a device only for a user who may read them", %{scope: scope} do
    unique = System.unique_integer([:positive])
    device_uid = "sr:cve-access-#{unique}"
    package = create_package!(scope, "starling-access", unique)

    create_assessment!(scope, package.id, device_uid, DateTime.utc_now(),
      id_suffix: "access",
      cve_id: "CVE-2099-7001",
      assessment: "confirmed",
      disposition: "affected",
      freshness: "fresh",
      applicability_reason: "exact range",
      kev: true
    )

    scope_of = fn role ->
      Scope.for_user(AccountsFixtures.user_fixture(%{role: role}))
    end

    seen = EndpointInventoryData.load(scope_of.(:viewer), device_uid)
    assert seen.has_inventory
    assert seen.vulnerabilities.summary.fixable == %{total: 1, exploited: 1}
    assert Enum.map(seen.vulnerabilities.rows, & &1.cve_id) == ["CVE-2099-7001"]

    helpdesk = scope_of.(:helpdesk)
    hidden = EndpointInventoryData.load(helpdesk, device_uid)
    refute hidden.has_inventory
    assert hidden.vulnerabilities == EndpointInventoryData.empty_vulnerabilities()

    assert %{total: 0, rows: []} =
             EndpointInventoryData.load_vulnerabilities(helpdesk, device_uid, view: :fixable, search: "CVE-2099-7001")
  end

  test "a viewer learns whether there is security data for a device, and nothing else of the feed", %{scope: scope} do
    unique = System.unique_integer([:positive])
    device_uid = "sr:cve-coverage-#{unique}"
    package = create_package!(scope, "starling-coverage", unique)
    create_inventory!(device_uid, package, "pkg:deb/example/starling@3.2.1?distro=tern", "Example Linux")

    coverage = fn scope -> EndpointInventoryData.load(scope, device_uid).vulnerabilities.coverage end
    scope_of = fn role -> Scope.for_user(AccountsFixtures.user_fixture(%{role: role})) end

    assert coverage.(scope) == [%{system: "Example Linux", state: :none}]
    assert coverage.(scope_of.(:viewer)) == coverage.(scope)
    assert coverage.(scope_of.(:helpdesk)) == []

    create_assessment!(scope, package.id, device_uid, DateTime.utc_now(),
      id_suffix: "coverage",
      cve_id: "CVE-2099-7101",
      assessment: "confirmed",
      disposition: "affected",
      freshness: "fresh",
      applicability_reason: "exact range"
    )

    assert coverage.(scope) == []
  end

  test "a page counts CVEs, so one with many packages cannot push the others off it", %{scope: scope} do
    unique = System.unique_integer([:positive])
    device_uid = "sr:cve-page-#{unique}"
    now = DateTime.utc_now()
    packages = Map.new(~w(cli daemon), &{&1, create_package!(scope, "starling-#{&1}", unique)})

    confirmed = fn package, cve, opts ->
      create_assessment!(
        scope,
        packages[package].id,
        device_uid,
        now,
        Keyword.merge(
          [
            id_suffix: package,
            cve_id: cve,
            assessment: "confirmed",
            disposition: "affected",
            freshness: "fresh",
            applicability_reason: "exact range",
            fixed_version: nil,
            package_name: "starling-#{package}"
          ],
          opts
        )
      )
    end

    # 21 CVEs without a fix, the first of them in both packages.
    for index <- 1..21, do: confirmed.("cli", "CVE-2099-#{5000 + index}", cvss_score: 9.0)
    confirmed.("daemon", "CVE-2099-5001", cvss_score: 9.0, kev: true)

    # A fix for one of its two packages makes a CVE fixable.
    confirmed.("cli", "CVE-2099-6001", cvss_score: 2.0)
    confirmed.("daemon", "CVE-2099-6001", cvss_score: 2.0, fixed_version: "3.2.2")

    # That it was exploited is only said by a finding that is history now.
    confirmed.("cli", "CVE-2099-6001", id_suffix: "cli-before", status: "resolved", resolved_at: now, kev: true)

    shown = EndpointInventoryData.load(scope, device_uid).vulnerabilities
    assert shown.summary.fixable == %{total: 1, exploited: 0}
    assert shown.summary.unfixed == %{total: 21, exploited: 1}
    assert shown.summary.history == %{total: 1, exploited: 1}
    assert shown.view == :fixable
    assert Enum.map(shown.rows, & &1.cve_id) == ["CVE-2099-6001", "CVE-2099-6001"]

    list = &EndpointInventoryData.load_vulnerabilities(scope, device_uid, [view: :unfixed] ++ &1)

    first = list.([])
    assert first.total == 21
    by_cve = Enum.group_by(first.rows, & &1.cve_id)
    assert map_size(by_cve) == 20
    assert length(by_cve["CVE-2099-5001"]) == 2

    # The exploited one first, then by id, as the scores are the same.
    assert first.rows |> Enum.map(& &1.cve_id) |> Enum.uniq() ==
             for(index <- 1..20, do: "CVE-2099-#{5000 + index}")

    assert Enum.map(list.(page: 2).rows, & &1.cve_id) == ["CVE-2099-5021"]

    # The list got shorter than the page that was shown.
    assert %{page: 2, rows: [%{cve_id: "CVE-2099-5021"}]} = list.(page: 7)

    # Found by the name of one of its packages, a CVE still lists the others.
    found = list.(search: "Starling-Daemon")
    assert found.total == 1
    assert Enum.map(found.rows, & &1.cve_id) == ["CVE-2099-5001", "CVE-2099-5001"]
    assert list.(search: "cve-2099-502").total == 2
  end

  test "overlays device evaluation timestamp onto active unmarked assessments while keeping unconfirmed and resolved confirmation times",
       %{scope: scope} do
    unique = System.unique_integer([:positive])
    device_uid = "sr:endpoint-eval-device-#{unique}"
    row_seen_at = ~U[2099-01-02 01:00:00.000000Z]
    prior_confirmed_at = ~U[2099-01-04 01:00:00.000000Z]
    evaluated_at = ~U[2099-01-06 01:00:00.000000Z]

    endpoint_package =
      EndpointPackage
      |> Ash.Changeset.for_create(:create, %{
        coordinate_key: "pkg:deb/ubuntu/libstarling-fetch3@3.2.1-1ubuntu7.#{unique}?distro=noble",
        purl_canonical: "pkg:deb/ubuntu/libstarling-fetch3@3.2.1-1ubuntu7.#{unique}?distro=noble",
        package_manager: "dpkg",
        name: "libstarling-fetch3",
        version: "3.2.1-1ubuntu7.#{unique}",
        architecture: "amd64",
        ecosystem: "deb",
        source_scope: "host",
        metadata: %{}
      })
      |> Ash.create!(scope: scope)

    _active_confirmed =
      create_assessment!(scope, endpoint_package.id, device_uid, row_seen_at,
        id_suffix: "eval-active-confirmed",
        cve_id: "CVE-2099-#{unique}-0001",
        assessment: "confirmed",
        disposition: "affected",
        authority: "fixture:SYNTH-EVAL-1",
        applicability_reason: "confirmed and still active",
        freshness: "fresh"
      )

    _active_unconfirmed =
      create_assessment!(scope, endpoint_package.id, device_uid, row_seen_at,
        id_suffix: "eval-active-unconfirmed",
        cve_id: "CVE-2099-#{unique}-0002",
        assessment: "confirmed",
        disposition: "affected",
        authority: "fixture:SYNTH-EVAL-2",
        applicability_reason: "awaiting complete scan",
        freshness: "fresh",
        metadata: %{
          "unconfirmed_since" => DateTime.to_iso8601(evaluated_at),
          "last_confirmed_at" => NaiveDateTime.to_iso8601(DateTime.to_naive(prior_confirmed_at))
        }
      )

    _resolved =
      create_assessment!(scope, endpoint_package.id, device_uid, row_seen_at,
        id_suffix: "eval-resolved",
        cve_id: "CVE-2099-#{unique}-0003",
        status: "resolved",
        assessment: "confirmed",
        disposition: "fixed",
        authority: "fixture:SYNTH-EVAL-3",
        applicability_reason: "fixed in scan",
        freshness: "fresh",
        resolved_at: evaluated_at
      )

    ServiceRadar.Repo.insert_all(
      "endpoint_vulnerability_device_evaluations",
      [%{device_uid: device_uid, evaluated_at: DateTime.to_naive(evaluated_at)}],
      prefix: "platform"
    )

    inventory = EndpointInventoryData.load(scope, device_uid)
    confirmed_by_cve = Map.new(inventory.vulnerabilities.rows, &{&1.cve_id, &1})
    [resolved_row] = EndpointInventoryData.load_vulnerabilities(scope, device_uid, view: :history).rows

    assert confirmed_by_cve["CVE-2099-#{unique}-0001"].last_seen_at == evaluated_at
    assert confirmed_by_cve["CVE-2099-#{unique}-0002"].last_seen_at == prior_confirmed_at
    assert resolved_row.last_seen_at == row_seen_at

    details =
      EndpointInventoryData.load_package_vulnerabilities(
        scope,
        device_uid,
        to_string(endpoint_package.id)
      )

    details_by_cve = Map.new(details.assessments, &{&1.cve_id, &1})
    assert details_by_cve["CVE-2099-#{unique}-0001"].last_seen_at == evaluated_at
    assert details_by_cve["CVE-2099-#{unique}-0002"].last_seen_at == prior_confirmed_at
    assert details_by_cve["CVE-2099-#{unique}-0003"].last_seen_at == row_seen_at
  end

  defp create_package!(scope, name, unique) do
    purl = "pkg:deb/ubuntu/#{name}@3.2.1-1ubuntu7.#{unique}?distro=noble"

    EndpointPackage
    |> Ash.Changeset.for_create(:create, %{
      coordinate_key: purl,
      purl_canonical: purl,
      package_manager: "dpkg",
      name: name,
      version: "3.2.1-1ubuntu7.#{unique}",
      architecture: "amd64",
      ecosystem: "deb",
      source_scope: "host",
      metadata: %{}
    })
    |> Ash.create!(scope: scope)
  end

  defp create_inventory!(device_uid, package, purl, os_name) do
    now = DateTime.utc_now()
    scan_ref = Ecto.UUID.bingenerate()
    agent_id = "agent-#{device_uid}"
    stamps = %{inserted_at: now, updated_at: now}

    scan = %{
      id: scan_ref,
      device_uid: device_uid,
      agent_id: agent_id,
      scan_id: "scan-#{device_uid}",
      collector_name: "osv-scalibr",
      state: "scanned",
      coverage_state: "complete",
      package_count: 1,
      current: true,
      last_scan_at: now,
      ingested_at: now,
      metadata: %{"os" => %{"name" => os_name}}
    }

    row = %{
      id: Ecto.UUID.bingenerate(),
      scan_ref: scan_ref,
      endpoint_package_ref: Ecto.UUID.dump!(package.id),
      device_uid: device_uid,
      agent_id: agent_id,
      name: "starling",
      version: "3.2.1",
      package_manager: "dpkg",
      purl: purl,
      purl_canonical: purl,
      evidence: %{},
      metadata: %{},
      current: true
    }

    for {table, attrs} <- [{"endpoint_inventory_scans", scan}, {"endpoint_inventory_packages", row}] do
      {1, _} = ServiceRadar.Repo.insert_all(table, [Map.merge(attrs, stamps)], prefix: "platform")
    end
  end

  defp create_assessment!(scope, endpoint_package_ref, device_uid, now, opts) do
    attrs = %{
      device_uid: device_uid,
      package_identity_key: "pkgid:v1:#{Keyword.fetch!(opts, :id_suffix)}",
      endpoint_package_ref: endpoint_package_ref,
      cve_id: Keyword.fetch!(opts, :cve_id),
      status: Keyword.get(opts, :status, "active"),
      assessment: Keyword.fetch!(opts, :assessment),
      disposition: Keyword.fetch!(opts, :disposition),
      authority: Keyword.get(opts, :authority),
      applicability_reason: Keyword.fetch!(opts, :applicability_reason),
      freshness: Keyword.fetch!(opts, :freshness),
      provider: "fixture-ubuntu",
      feed_key: "fixture-ubuntu-advisory",
      package_type: "deb",
      package_manager: "dpkg",
      package_namespace: "ubuntu",
      package_release: "noble",
      package_name: Keyword.get(opts, :package_name, "libstarling-fetch3"),
      package_purl:
        "pkg:deb/ubuntu/libstarling-fetch3@3.2.1-1ubuntu7.4?distro=noble&source=starling-fetch&sourceversion=3.2.1-1ubuntu7.4",
      installed_version: "3.2.1-1ubuntu7.4",
      fixed_version: Keyword.get(opts, :fixed_version, "3.2.1-1ubuntu7.6"),
      severity: "high",
      cvss_score: Keyword.get(opts, :cvss_score, 7.5),
      kev: Keyword.get(opts, :kev, false),
      supporting_match_ids: Keyword.get(opts, :supporting_match_ids, []),
      evidence: %{},
      metadata: Keyword.get(opts, :metadata, %{}),
      transition_reason: Keyword.get(opts, :transition_reason),
      first_seen_at: now,
      last_seen_at: now,
      resolved_at: Keyword.get(opts, :resolved_at)
    }

    EndpointVulnerabilityAssessment
    |> Ash.Changeset.for_create(:upsert, attrs)
    |> Ash.create!(scope: scope)
  end
end

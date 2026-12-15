defmodule ServiceRadarWebNGWeb.DeviceLive.SoftwareTabDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.AshTestHelpers

  @moduletag :web_ng_shared_fixture_db

  @complete [%{"ecosystem" => "deb", "state" => "complete"}]

  defmodule CommandBus do
    @moduledoc false
    def dispatch_endpoint_inventory_force_fresh_scan(agent_id, _payload, _opts), do: answer({:scan, agent_id})

    def dispatch_endpoint_inventory_cache_query(agent_id, query, _opts), do: answer({:ask, agent_id, query.predicate})

    def dispatch_endpoint_inventory_cohort_cache_query(query, opts) do
      answer({:ask_hosts, opts[:agent_ids], query.predicate, opts})

      hosts = for number <- 1..25, do: result(opts, "agent-#{number}", true, %{"matched" => true, "count" => 1})
      failed = result(opts, "agent-failed", false, nil)

      {:ok,
       %{
         coverage: %{targeted: 30, answered: 27},
         results: [result(opts, "agent-0", true, %{"matched" => false, "count" => 0}), failed | hosts]
       }}
    end

    # What the gateway returns for each agent: the context of the request, the
    # agent, and the answer of the agent as payload.
    defp result(opts, agent_id, success, payload) do
      Map.merge(opts[:context], %{
        agent_id: agent_id,
        command_type: "endpoint_inventory.cache_query",
        success: success,
        payload: payload
      })
    end

    defp answer(call) do
      :serviceradar_web_ng |> Application.fetch_env!(:software_tab_test_pid) |> send(call)
      {:ok, "command-1"}
    end
  end

  setup %{conn: conn} do
    Application.put_env(:serviceradar_web_ng, :endpoint_inventory_command_bus, CommandBus)
    Application.put_env(:serviceradar_web_ng, :software_tab_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:serviceradar_web_ng, :endpoint_inventory_command_bus)
      Application.delete_env(:serviceradar_web_ng, :software_tab_test_pid)
    end)

    %{conn: log_in_user(conn, AshTestHelpers.admin_user_fixture()), host: insert_host!()}
  end

  test "names the packages to update, most urgent first, and lists each vulnerability once", ctx do
    scan = insert_scan!(ctx.host)
    minor = insert_package!(scan, "meadow", "1.0-1")
    urgent = insert_package!(scan, "quartz", "2.0-1")
    unfixed = insert_package!(scan, "tundra", "3.0-1")
    unsure = insert_package!(scan, "cedar", "4.0-1")

    insert_finding!(minor, "CVE-2099-0001", severity: "critical", fixed_version: "1.0-2")
    # The highest of the fixed versions fixes all of them.
    insert_finding!(urgent, "CVE-2099-0002", severity: "low", fixed_version: "2.0-9", kev: true)
    insert_finding!(urgent, "CVE-2099-0003", severity: "medium", fixed_version: "2.0-10")
    insert_finding!(urgent, "CVE-2099-0004", severity: "high")
    insert_finding!(urgent, "CVE-2099-0005", status: "resolved", severity: "critical", fixed_version: "2.0-99")
    insert_finding!(unfixed, "CVE-2099-0006", severity: "high")
    insert_finding!(unsure, "CVE-2099-0007", assessment: "candidate", disposition: "unknown", fixed_version: "4.0-2")
    # The update of meadow does not fix this one.
    insert_finding!(minor, "CVE-2099-0008", severity: "low", kev: true)

    view = open_tab(ctx)

    assert headline(view) == "2 packages need an update, 1 of them for actively exploited vulnerabilities"
    assert has_element?(view, "#software-summary", "1 actively exploited vulnerability has no fix yet.")
    assert row_names(view, "updates") == ["quartz", "meadow"]
    refute view |> element(row(:updates, minor)) |> render() =~ "Actively exploited"

    # Those with a fix first, then actively exploited and severe ones.
    assert vulnerability_ids(view) ==
             ~w(CVE-2099-0002 CVE-2099-0001 CVE-2099-0003 CVE-2099-0008 CVE-2099-0004 CVE-2099-0006 CVE-2099-0007)

    unfixed_row = view |> element("#software-vulnerabilities-CVE-2099-0006") |> render()
    assert unfixed_row =~ "tundra"
    assert unfixed_row =~ "No fix yet."
    assert view |> element("#software-vulnerabilities-CVE-2099-0007") |> render() =~ "Not certain"

    row = view |> element(row(:updates, urgent)) |> render()
    assert row =~ "2.0-1"
    assert row =~ "2.0-10"
    assert row =~ "Medium"
    assert row =~ "2 vulnerabilities"
    assert row =~ "Actively exploited"

    details = open_row(view, :updates, urgent)
    assert details =~ "The update fixes 2 vulnerabilities. 1 vulnerability has no fix yet."
    assert details =~ "Title of CVE-2099-0002"
    assert details =~ "https://advisories.example.com/CVE-2099-0002"
    assert details =~ "CVE-2099-0004"
    refute details =~ "CVE-2099-0005"

    open_row(view, :packages, unfixed)
    refute has_element?(view, "#software-updates-#{urgent.ref}-details")
  end

  test "names where a vulnerability is known from, its EPSS and packages of unknown origin", ctx do
    scan = insert_scan!(ctx.host)
    package = insert_package!(scan, "quartz", "2.0-1")
    id = "CVE-2099-0900"

    insert_finding!(package, id,
      severity: "high",
      fixed_version: "2.0-2",
      kev: true,
      feed_key: "vulncheck-cpe",
      evidence: %{
        "title" => "Title of #{id}",
        "origin_unknown" => true,
        "exploited_sources" => [%{"source" => "vulncheck-kev", "added_on" => "2099-01-01"}]
      }
    )

    insert!("vulnerability_data_vulnerabilities", %{id: id, severity: "high", epss: 0.12345})

    view = open_tab(ctx)

    for html <- [view |> element("#software-vulnerabilities-#{id}") |> render(), open_row(view, :updates, package)] do
      assert html =~ ~s(data-source="vulncheck-kev")
      assert html =~ ~s(data-source="vulncheck-cpe")
      assert html =~ "/images/vendors/vulncheck.svg"
      assert html =~ "EPSS 12.3%"
      assert html =~ "Origin unknown"
    end
  end

  test "attributes a CVSS score from VulnCheck NVD++ and every catalog of an exploited vulnerability", ctx do
    scan = insert_scan!(ctx.host)
    quartz = insert_package!(scan, "quartz", "2.0-1")
    libquartz = insert_package!(scan, "libquartz", "2.0-1")
    {id, other} = {"CVE-2099-0910", "CVE-2099-0911"}
    cisa = %{"source" => "cisa-kev", "added_on" => "2099-01-01"}
    vulncheck = %{"source" => "vulncheck-kev", "added_on" => "2099-01-02"}

    insert_finding!(quartz, id,
      severity: "critical",
      cvss_score: 9.8,
      fixed_version: "2.0-2",
      kev: true,
      evidence: %{"exploited_sources" => [cisa]}
    )

    insert_finding!(libquartz, id,
      severity: "critical",
      cvss_score: 9.8,
      fixed_version: "2.0-2",
      kev: true,
      evidence: %{"exploited_sources" => [cisa, vulncheck]}
    )

    insert_finding!(quartz, other, severity: "high", cvss_score: 7.5, fixed_version: "2.0-2")
    insert!("vulnerability_data_vulnerabilities", %{id: id, severity: "critical", score: 9.8, cvss_source: 2})
    insert!("vulnerability_data_vulnerabilities", %{id: other, severity: "high", score: 7.5, cvss_source: 1})

    view = open_tab(ctx)
    listed = view |> element("#software-vulnerabilities-#{id}") |> render()
    assert listed =~ ~s(data-source="cisa-kev")
    assert listed =~ ~s(data-source="vulncheck-kev")

    opened = open_row(view, :updates, quartz)

    for html <- [listed, detail_row(opened, id)] do
      assert html =~ ~s(data-source="vulncheck-nvd")
      assert html =~ "/images/vendors/vulncheck.svg"
    end

    for html <- [view |> element("#software-vulnerabilities-#{other}") |> render(), detail_row(opened, other)] do
      assert html =~ other
      refute html =~ "vulncheck"
    end
  end

  test "shows a vulnerability of several packages once, with each package under it", ctx do
    scan = insert_scan!(ctx.host)
    curl = insert_package!(scan, "curl", "7.88.1-10")
    libcurl = insert_package!(scan, "libcurl4", "7.88.1-10")
    gnutls = insert_package!(scan, "libcurl3-gnutls", "7.88.1-10")

    insert_finding!(curl, "CVE-2099-0100", severity: "high", fixed_version: "7.88.1-11")
    insert_finding!(libcurl, "CVE-2099-0100", severity: "high", fixed_version: "7.88.1-11")
    insert_finding!(gnutls, "CVE-2099-0100", severity: "high")

    view = open_tab(ctx)

    assert vulnerability_ids(view) == ["CVE-2099-0100"]

    rows =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#software-vulnerabilities-CVE-2099-0100 > ul > li")

    packages =
      Enum.map(rows, fn row ->
        {
          child_text(row, ~s([data-testid="package-name"])),
          child_text(row, ~s([data-testid="package-version"])),
          child_text(row, ~s([data-testid="package-fix"]))
        }
      end)

    assert packages == [
             {"curl", "7.88.1-10", "Fixed in 7.88.1-11."},
             {"libcurl4", "7.88.1-10", "Fixed in 7.88.1-11."},
             {"libcurl3-gnutls", "7.88.1-10", "No fix yet."}
           ]

    assert Enum.map(rows, &normalize_text/1) == [
             "curl — 7.88.1-10 — Fixed in 7.88.1-11.",
             "libcurl4 — 7.88.1-10 — Fixed in 7.88.1-11.",
             "libcurl3-gnutls — 7.88.1-10 — No fix yet."
           ]
  end

  test "no list renders more than 20 rows", ctx do
    scan = insert_scan!(ctx.host)

    for number <- 1..45 do
      name = "package-#{String.pad_leading("#{number}", 2, "0")}"
      package = insert_package!(scan, name, "1.0-1")
      if number <= 21, do: insert_finding!(package, "CVE-2099-#{1000 + number}", fixed_version: "1.0-2")
    end

    many = insert_package!(scan, "a-package", "1.0-1")
    for number <- 1..25, do: insert_finding!(many, "CVE-2099-#{2000 + number}", severity: "critical")

    view = open_tab(ctx)
    assert length(row_names(view, "updates")) == 20
    assert length(row_names(view, "packages")) == 20
    assert length(vulnerability_ids(view)) == 20

    next_page(view, "software-updates-pager")
    assert row_names(view, "updates") == ["package-21"]

    open_row(view, :packages, many)
    assert vulnerability_count(view) == 20
    next_page(view, "software-vulnerabilities-pager")
    assert vulnerability_count(view) == 5

    # Reading the software again leaves the user where they are.
    send(view.pid, :refresh_software)
    assert vulnerability_count(view) == 5
    assert row_names(view, "updates") == ["package-21"]

    # Fewer vulnerabilities than the shown page needs: the last page is shown.
    resolve!(ctx.host, for(number <- 1..20, do: "CVE-2099-#{2000 + number}"))
    send(view.pid, :refresh_software)
    assert vulnerability_count(view) == 5
    refute has_element?(view, "#software-vulnerabilities-pager")

    next_page(view, "software-packages-pager")
    next_page(view, "software-packages-pager")
    assert length(row_names(view, "packages")) == 6
    assert has_element?(view, "#software-packages-pager button[aria-disabled='true']", "Next")

    next_page(view, "software-vulnerabilities-list-pager")
    assert length(vulnerability_ids(view)) == 6

    send(view.pid, :refresh_software)
    assert length(row_names(view, "packages")) == 6
    assert length(vulnerability_ids(view)) == 6
    assert row_names(view, "updates") == ["package-21"]

    # Paging after a package stopped needing an update counts the list again.
    resolve!(ctx.host, ["CVE-2099-1021"])
    render_click(view, "software_page", %{"list" => "updates", "page" => "2"})
    assert length(row_names(view, "updates")) == 20
    refute has_element?(view, "#software-updates-pager")
  end

  test "finds packages by name, source and vulnerabilities", ctx do
    scan = insert_scan!(ctx.host)
    quartz = insert_package!(scan, "libQuartz", "1.0-1")
    insert_package!(scan, "quartz-tools", "1.0", "pip")
    insert_package!(scan, "meadow", "1.0-1")
    insert_finding!(quartz, "CVE-2099-0001", severity: "high", fixed_version: "1.0-2")

    view = open_tab(ctx)
    assert row_names(view, "packages") == ["libQuartz", "meadow", "quartz-tools"]

    filter(view, %{"name" => "QUARTZ"})
    assert row_names(view, "packages") == ["libQuartz", "quartz-tools"]
    assert view |> element("#software-packages-count") |> render() =~ "2 of 3"

    filter(view, %{"name" => "quartz", "source" => "pip"})
    assert row_names(view, "packages") == ["quartz-tools"]

    filter(view, %{"name" => "", "source" => "", "vulnerable" => "true"})
    assert row_names(view, "packages") == ["libQuartz"]

    filter(view, %{"name" => "nothing", "source" => "", "vulnerable" => "false"})
    assert has_element?(view, "#software-packages-empty")

    filter(view, %{"name" => "", "source" => "", "vulnerable" => "false"})
    assert open_row(view, :packages, quartz) =~ "CVE-2099-0001"
  end

  test "never shows a package that was not checked like one without vulnerabilities", ctx do
    scan = insert_scan!(ctx.host)
    quartz = insert_package!(scan, "quartz", "1.0-1")
    meadow = insert_package!(scan, "meadow", "1.0-1")
    not_checked = &has_element?(&1, row(:packages, &2), "Not checked")

    view = open_tab(ctx)
    assert headline(view) == "Not checked: no vulnerability service is configured"
    refute has_element?(view, "#software-packages", "ulnerabilities")
    assert has_element?(view, ~s(#software-summary a[href="/settings/security/vulnerability-service"]))
    refute has_element?(view, "#software-updates")

    insert_check!(scan, checked_at: ago(10))

    view = open_tab(ctx)
    assert headline(view) == "Not checked any more: no vulnerability service is configured"
    refute has_element?(view, "#software-packages", "ulnerabilities")

    configure_service!()

    view = open_tab(ctx)
    assert headline(view) == "No known vulnerabilities in 2 packages, checked 10 minutes ago"
    assert has_element?(view, ~s(#software-summary[data-tone="good"]))
    assert has_element?(view, "#software-packages", "Has vulnerabilities")
    refute not_checked.(view, quartz) or not_checked.(view, meadow)

    # Another place the software was read from, whose packages were never sent.
    other_scan = insert_scan!(ctx.host, "agent-other-#{ctx.host}")
    cedar = insert_package!(other_scan, "cedar", "1.0-1")

    view = open_tab(ctx)
    assert headline(view) == "No known vulnerabilities in 2 of 3 packages, checked 10 minutes ago"
    refute has_element?(view, ~s(#software-summary[data-tone="good"]))
    assert not_checked.(view, cedar)

    change_check!(scan, not_judged: %{"no_data" => [ordinal(meadow)]})

    view = open_tab(ctx)
    assert headline(view) == "No known vulnerabilities in 1 of 3 packages, checked 10 minutes ago"
    assert not_checked.(view, meadow)
    refute not_checked.(view, quartz)

    # The packages changed, and only an earlier result is known.
    insert_finding!(quartz, "CVE-2099-0001", severity: "high")
    change_check!(scan, checked_at: nil, not_judged: %{})

    view = open_tab(ctx)
    assert has_element?(view, row(:packages, quartz), "No fix yet")
    assert not_checked.(view, meadow)
  end

  test "starts a scan, and asks this and other hosts only through the agents that may be asked", ctx do
    scan = insert_scan!(ctx.host)
    insert_package!(scan, "quartz", "1.0-1")
    agent_id = scan.agent_id
    view = open_tab(ctx)

    view |> element("#software-scan") |> render_click()
    assert_receive {:scan, ^agent_id}
    assert has_element?(view, "#software-scan[disabled]")
    send(view.pid, {:command_result, result("command-1", false, "The scanner is busy")})
    assert view |> element("#software-scan-state") |> render() =~ "The scanner is busy"

    render_submit(view, "software_ask_host", %{
      "software_ask_host" => %{"name" => "quartz", "agent_id" => "agent-other"}
    })

    assert_receive {:ask, ^agent_id, %{name: "quartz"}}

    packages = for number <- 1..25, do: %{"name" => "quartz", "version" => "#{number}.0"}
    answer = %{"matched" => true, "count" => 25, "packages" => packages, "freshness" => %{"verdict" => "stale"}}
    send(view.pid, {:command_result, "command-1" |> result(true, nil) |> Map.put(:payload, answer)})

    html = view |> element("#software-host-answer") |> render()
    assert html =~ "25 packages match, the first 20 are shown."
    refute html =~ "21.0"
    assert html =~ "out of date"

    view
    |> form("#software-ask-hosts", %{
      "software_ask_hosts" => %{"name" => "quartz", "hosts" => "selected", "agent_ids" => "agent-1, agent-2"}
    })
    |> render_submit()

    assert_receive {:ask_hosts, ["agent-1", "agent-2"], %{name: "quartz"}, opts}
    assert opts[:timeout_ms] == 5_000
    refute Map.has_key?(opts[:context], :device_uid)
    render_async(view)

    html = view |> element("#software-hosts-answer") |> render()
    assert html =~ "Installed on 25 of 27 hosts that answered. 30 were asked."
    assert html =~ "agent-20"
    refute html =~ "agent-21"
    refute html =~ "agent-failed"
    refute has_element?(view, ~s(#software-hosts-answer a[href*="#{ctx.host}"]))
  end

  test "a viewer reads the tab but cannot ask or scan", ctx do
    scan = insert_scan!(ctx.host)
    insert_package!(scan, "quartz", "1.0-1")
    view = open_tab(%{ctx | conn: log_in_user(build_conn(), AshTestHelpers.user_fixture())})

    assert row_names(view, "packages") == ["quartz"]
    for id <- ~w(software-scan software-ask-host software-ask-hosts), do: refute(has_element?(view, "##{id}"))

    render_click(view, "software_scan", %{})
    render_submit(view, "software_ask_host", %{"software_ask_host" => %{"name" => "quartz"}})
    render_submit(view, "software_ask_hosts", %{"software_ask_hosts" => %{"name" => "quartz"}})
    refute_received {:scan, _agent_id}
    refute_received {:ask, _agent_id, _predicate}
    refute_received {:ask_hosts, _agent_ids, _predicate, _opts}
  end

  defp open_tab(%{conn: conn, host: host}) do
    {:ok, view, _html} = live(conn, ~p"/devices/#{host}?tab=software")
    view
  end

  defp headline(view), do: view |> text("#software-headline") |> hd()

  defp row_names(view, list), do: text(view, "#software-#{list} > ul > li > button > span > span:first-child")

  defp vulnerability_ids(view), do: text(view, "#software-vulnerabilities > ul > li > div > :first-child")

  defp text(view, selector) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> Enum.map(&String.trim(LazyHTML.text(&1)))
  end

  defp child_text(node, selector), do: node |> LazyHTML.query(selector) |> normalize_text()

  defp normalize_text(node), do: node |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()

  defp row(:packages, package), do: "#software-packages-#{package.id}"
  defp row(list, package), do: "#software-#{list}-#{package.ref}"

  defp open_row(view, list, package) do
    view |> element(row(list, package) <> " > button") |> render_click()
    view |> element(row(list, package) <> "-details") |> render()
  end

  defp detail_row(details, id),
    do: details |> LazyHTML.from_fragment() |> LazyHTML.query("#software-vulnerability-#{id}") |> LazyHTML.to_html()

  defp next_page(view, pager), do: view |> element("##{pager} button", "Next") |> render_click()

  defp vulnerability_count(view), do: view |> text(~s([data-testid="software-vulnerabilities"] > ul > li)) |> length()

  defp filter(view, params), do: view |> form("#software-filter", %{"software_filter" => params}) |> render_change()

  defp result(command_id, success, message) do
    %{
      command_type: "endpoint_inventory.cache_query",
      command_id: command_id,
      success: success,
      message: message
    }
  end

  defp ago(minutes), do: NaiveDateTime.add(NaiveDateTime.utc_now(), -minutes, :minute)

  defp insert_host! do
    uid = "sr:software-tab-#{System.unique_integer([:positive])}"
    agent_id = "agent-#{uid}"
    now = DateTime.truncate(DateTime.utc_now(), :second)

    insert!("ocsf_devices", %{
      uid: uid,
      type_id: 0,
      hostname: "host01.example.com",
      agent_id: agent_id,
      is_available: true,
      first_seen_time: now,
      last_seen_time: now
    })

    insert!("ocsf_agents", %{
      uid: agent_id,
      name: agent_id,
      type_id: 0,
      device_uid: uid,
      capabilities: ["endpoint_inventory"],
      status: "connected",
      is_healthy: true,
      first_seen_time: now,
      last_seen_time: now,
      created_time: now,
      modified_time: now
    })

    uid
  end

  defp insert_scan!(host, agent_id \\ nil) do
    scan = %{id: Ecto.UUID.generate(), device_uid: host, agent_id: agent_id || "agent-#{host}"}

    insert!("endpoint_inventory_scans", %{
      id: Ecto.UUID.dump!(scan.id),
      device_uid: host,
      agent_id: scan.agent_id,
      scan_id: Ecto.UUID.generate(),
      collector_name: "fixture-scanner",
      state: "scanned",
      coverage_state: "complete",
      package_count: 0,
      current: true,
      last_successful_scan_at: ago(5),
      last_scan_at: ago(5)
    })

    scan
  end

  defp insert_package!(scan, name, version, source \\ "dpkg") do
    package = %{
      id: Ecto.UUID.generate(),
      ref: Ecto.UUID.generate(),
      host: scan.device_uid,
      name: name,
      version: version
    }

    purl = "pkg:deb/debian/#{name}@#{version}"
    shared = %{name: name, version: version, package_manager: source, purl_canonical: purl}

    insert!(
      "endpoint_packages",
      Map.merge(shared, %{id: Ecto.UUID.dump!(package.ref), coordinate_key: "#{purl}:#{package.ref}"})
    )

    insert!(
      "endpoint_inventory_packages",
      Map.merge(shared, %{
        id: Ecto.UUID.dump!(package.id),
        scan_ref: Ecto.UUID.dump!(scan.id),
        endpoint_package_ref: Ecto.UUID.dump!(package.ref),
        device_uid: scan.device_uid,
        agent_id: scan.agent_id,
        current: true
      })
    )

    package
  end

  defp insert_finding!(package, id, fields) do
    now = NaiveDateTime.utc_now()

    insert!(
      "endpoint_vulnerability_assessments",
      Map.merge(
        %{
          device_uid: package.host,
          package_identity_key: package.ref,
          endpoint_package_ref: Ecto.UUID.dump!(package.ref),
          cve_id: id,
          status: "active",
          assessment: "confirmed",
          disposition: "affected",
          applicability_reason: "fixture",
          package_name: package.name,
          installed_version: package.version,
          evidence: %{"title" => "Title of #{id}", "url" => "https://advisories.example.com/#{id}"},
          first_seen_at: now,
          last_seen_at: now
        },
        Map.new(fields)
      )
    )
  end

  defp resolve!(host, ids) do
    Repo.update_all(
      from(row in "endpoint_vulnerability_assessments", where: row.device_uid == ^host and row.cve_id in ^ids),
      [set: [status: "resolved"]],
      prefix: "platform"
    )
  end

  defp configure_service! do
    secret = Ecto.UUID.bingenerate()

    insert!("network_credential_secrets", %{
      id: secret,
      name: "Fixture #{Ecto.UUID.generate()}",
      provider: "vulnerability-service",
      credential_kind: "api_token"
    })

    Repo.update_all(
      "vulnerability_service_settings",
      [
        set: [address: "https://vulnerabilities.example.com", api_key_secret_id: secret, last_contact_at: ago(1)]
      ],
      prefix: "platform"
    )
  end

  defp insert_check!(scan, fields) do
    set =
      "endpoint_package_sets"
      |> Repo.insert_all([%{hash: :crypto.strong_rand_bytes(32), ordinals: [1]}], prefix: "platform", returning: [:id])
      |> elem(1)
      |> hd()

    # The check is of the package set of the scan.
    {1, _rows} =
      Repo.update_all(
        from(row in "endpoint_inventory_scans", where: row.id == type(^scan.id, :binary_id)),
        [set: [package_set_ref: set.id]],
        prefix: "platform"
      )

    check = Ecto.UUID.bingenerate()

    insert!(
      "vulnerability_package_checks",
      Map.merge(
        %{
          id: check,
          package_set_ref: set.id,
          platform_hash: :crypto.strong_rand_bytes(32),
          platform: %{},
          coverage: @complete
        },
        Map.new(fields)
      )
    )

    insert!("vulnerability_scan_checks", %{
      scan_ref: Ecto.UUID.dump!(scan.id),
      device_uid: scan.device_uid,
      check_ref: check
    })
  end

  defp change_check!(scan, changes) do
    Repo.update_all(
      from(check in "vulnerability_package_checks",
        join: link in "vulnerability_scan_checks",
        on: link.check_ref == check.id and link.scan_ref == type(^scan.id, :binary_id)
      ),
      [set: changes],
      prefix: "platform"
    )
  end

  defp ordinal(package) do
    Repo.one!(
      from(catalog in "endpoint_packages", where: catalog.id == type(^package.ref, :binary_id), select: catalog.ordinal),
      prefix: "platform"
    )
  end

  defp insert!(table, row), do: {1, _rows} = Repo.insert_all(table, [row], prefix: "platform")
end

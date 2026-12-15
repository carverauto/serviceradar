defmodule ServiceRadarWebNGWeb.DeviceLive.SoftwareSummaryTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareSummary

  @moduletag :db_free

  @now ~U[2099-01-10 12:00:00Z]

  test "only a complete and recent check of everything is good" do
    assert %{tone: :good, text: "No known vulnerabilities in 1,500 packages, checked 10 minutes ago", notes: []} =
             summarize()

    remark = %{
      "ecosystem" => "rpm",
      "state" => "complete",
      "reason" => "the publisher lists only vulnerabilities that have a fix"
    }

    assert %{tone: :good, notes: ["For rpm packages: the publisher lists only vulnerabilities that have a fix."]} =
             summarize(%{check: %{remarks: [remark]}})

    for {changes, note} <- [
          {%{service: %{state: :unreachable, since: ~U[2099-01-10 09:00:00Z]}}, "has not answered for 3 hours"},
          {%{service: %{state: :key_rejected}}, "does not accept the key"},
          {%{service: %{state: :subscription_ended}}, "subscription"},
          {%{unchecked: 3, check: %{not_judged: %{"no_data" => 3}}},
           "3 packages could not be checked: there is no vulnerability data"},
          {%{check: %{incomplete: [%{"ecosystem" => "apk", "state" => "partial"}]}},
           "data for apk packages is incomplete"},
          {%{unchecked: 1, check: %{not_judged: %{"not_covered" => 1}}},
           "built outside their distribution and no product data covers them"},
          {%{check: %{incomplete: [%{"ecosystem" => "deb", "origin_source" => "products", "state" => "partial"}]}},
           "The product data for deb packages built outside their distribution is incomplete"},
          {%{service: %{state: :expired, message: "The vulnerability data has not been renewed since 2099-01-02."}},
           "The vulnerability data has expired"},
          {%{service: %{state: :expired, message: "The vulnerability data has not been renewed since 2099-01-02."}},
           "has not been renewed since 2099-01-02"},
          {%{service: %{data: %{freshness: :old}, message: "The vulnerability data was generated on 2099-01-07."}},
           "The vulnerability data is old"},
          {%{service: %{data: %{freshness: :outdated}, message: "Import a newer bundle by 2099-01-12."}},
           "Import a newer bundle by 2099-01-12."},
          {%{counts: %{possible: %{packages: 2, exploited: 0}}}, "2 packages may be vulnerable"},
          {%{scan: %{last_successful_scan_at: ~U[2099-01-07 12:00:00Z]}}, "The last scan is old"},
          {%{check: %{state: :waiting, checked_at: nil}}, "first check starts within a few minutes"},
          {%{check: %{state: :failed, checked_at: nil}}, "repeated automatically"}
        ] do
      summary = summarize(changes)
      refute summary.tone == :good, "#{inspect(changes)} looks fully checked"
      assert Enum.any?(summary.notes, &(&1 =~ note)), "#{inspect(summary.notes)} does not say #{note}"
    end
  end

  test "names the installed packages when the headline counts only those to update" do
    summary =
      summarize(%{
        package_count: 2,
        scan: %{package_count: 2},
        counts: %{updates: %{packages: 2, exploited: 0}}
      })

    assert summary.text == "2 packages need an update"
    assert "2 packages installed" in summary.facts
    assert "Last vulnerability check 10 minutes ago" in summary.facts

    refute "1,500 packages installed" in summarize().facts
  end

  test "counts only the checked packages when some could not be checked" do
    assert summarize(%{unchecked: 300, check: %{not_judged: %{"no_data" => 300}}}).text ==
             "No known vulnerabilities in 1,200 of 1,500 packages, checked 10 minutes ago"

    assert summarize(%{unchecked: 1500, check: %{not_judged: %{"no_data" => 1500}}}).text ==
             "None of the 1,500 packages could be checked"
  end

  test "is not good while packages of another scan of the host were not checked" do
    # A second scan whose packages were never sent to the service: the check of
    # the first scan names no reason for them.
    failed = %{
      state: "scan_failed",
      coverage_state: "complete",
      package_count: nil,
      source_summaries: [],
      last_successful_scan_at: ~U[2099-01-10 10:00:00Z],
      last_scan_at: ~U[2099-01-10 10:00:00Z]
    }

    software = merge(software(), %{unchecked: 500})
    summary = SoftwareSummary.summarize(%{software | scans: [software.scan, failed]}, true, @now)

    assert summary.tone == :neutral
    assert summary.text == "No known vulnerabilities in 1,000 of 1,500 packages, checked 10 minutes ago"
    assert "The last scan failed." in summary.notes
  end

  test "an update is not said to fix an actively exploited vulnerability it leaves open" do
    summary =
      summarize(%{
        counts: %{updates: %{packages: 1, exploited: 0}},
        vulnerability_counts: %{total: 2, exploited: 1, exploited_without_fix: 1}
      })

    assert summary.text == "1 package needs an update"
    assert summary.tone == :urgent
    assert "1 actively exploited vulnerability has no fix yet." in summary.notes
  end

  test "counts the actively exploited vulnerabilities without a fix, not their packages" do
    no_fix = %{
      counts: %{no_fix: %{packages: 1, exploited: 1}},
      vulnerability_counts: %{total: 3, exploited: 3, exploited_without_fix: 3}
    }

    assert %{tone: :urgent, text: text} = summarize(no_fix)

    assert text ==
             "1 package has known vulnerabilities without a fix; 3 actively exploited vulnerabilities have no fix yet"

    assert %{tone: :attention, text: "2 packages have known vulnerabilities without a fix"} =
             summarize(%{counts: %{no_fix: %{packages: 2, exploited: 0}}})
  end

  test "keeps showing earlier results when the service is gone" do
    changes = %{
      service: %{state: :not_configured},
      counts: %{updates: %{packages: 1, exploited: 0}}
    }

    assert %{tone: :attention, text: "1 package needs an update", settings: :service, notes: [note]} = summarize(changes)
    assert note =~ "result of the last check"
  end

  test "does not call a host checked without a service" do
    gone = %{service: %{state: :not_configured}}

    assert %{tone: :neutral, text: "Not checked any more: no vulnerability service is configured", facts: facts} =
             summarize(gone)

    assert "Last vulnerability check 10 minutes ago" in facts

    assert %{tone: :neutral, text: "Not checked: no vulnerability service is configured", facts: facts} =
             gone |> Map.put(:check, %{state: :waiting, checked_at: nil}) |> summarize()

    assert facts == ["1,500 packages installed", "Last scan 2 hours ago"]
  end

  test "says why there are no packages" do
    for {scan, text, note} <- [
          {%{state: "disabled"}, "Reading the software of this host is turned off", nil},
          {%{state: "scan_failed", source_summaries: [%{"state" => "failed", "reason" => "dpkg exited 2"}]},
           "The software of this host could not be read", "The last scan failed: dpkg exited 2."},
          {%{coverage_state: "no_supported_package_source"}, "No supported package manager was found on this host", nil},
          {%{coverage_state: "partial"}, "No packages were found on this host", "The last scan did not read everything"},
          {%{package_count: 12}, "No packages were found on this host",
           "The scan found 12 packages, but only 0 are stored"}
        ] do
      summary = summarize(%{package_count: 0, scan: Map.merge(%{package_count: 0}, scan)})
      assert summary.text == text
      if note, do: assert(Enum.any?(summary.notes, &(&1 =~ note))), else: assert(summary.notes == [])
    end

    without_scan = %{software() | scan: nil, scans: [], package_count: 0}
    assert SoftwareSummary.summarize(without_scan, true, @now).text =~ "has not been read yet"
    assert SoftwareSummary.summarize(without_scan, false, @now).text =~ "no agent runs on it"
  end

  defp summarize(changes \\ %{}), do: SoftwareSummary.summarize(merge(software(), changes), true, @now)

  # The one scan of the host is the scan the changes give.
  defp merge(map, changes) do
    merged = deep_merge(map, changes)
    if Map.has_key?(merged, :scans), do: %{merged | scans: List.wrap(merged.scan)}, else: merged
  end

  defp deep_merge(map, changes) do
    Map.merge(map, changes, fn
      _key, %{} = old, %{} = new when not is_struct(old) -> deep_merge(old, new)
      _key, _old, new -> new
    end)
  end

  defp software do
    none = %{packages: 0, exploited: 0}

    scan = %{
      state: "scanned",
      coverage_state: "complete",
      package_count: 1500,
      source_summaries: [],
      last_successful_scan_at: ~U[2099-01-10 10:00:00Z],
      last_scan_at: ~U[2099-01-10 10:00:00Z]
    }

    %{
      error: nil,
      package_count: 1500,
      unchecked: 0,
      scan: scan,
      scans: [scan],
      counts: %{updates: none, no_fix: none, possible: none},
      vulnerability_counts: %{total: 0, exploited: 0, exploited_without_fix: 0},
      service: %{state: :available, since: nil},
      check: %{state: :checked, checked_at: ~U[2099-01-10 11:50:00Z], not_judged: %{}, incomplete: [], remarks: []}
    }
  end
end

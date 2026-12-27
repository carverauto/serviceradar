defmodule ServiceRadarWebNG.Plugins.FirstPartySyncWorkerTest do
  @moduledoc """
  Guards how per-repository sync outcomes fold into the Oban job result.

  The rule is easy to break by accident and fails silently when broken: a
  retryable failure (expired token, HTTP 5xx, invalid settings) that folds to
  `:ok` never retries, while a failure describing the published release itself
  that folds to an error re-reports the same thing on all three Oban attempts.
  """

  use ExUnit.Case, async: false

  alias Oban.Job
  alias ServiceRadarWebNG.Plugins.BulkImport
  alias ServiceRadarWebNG.Plugins.FirstPartySyncWorker
  alias ServiceRadarWebNG.Plugins.ImportFailureMessages
  alias ServiceRadarWebNG.Plugins.NativeAddonSyncWorker

  @moduletag :db_free

  # The shape the release client returns once it knows which host the egress
  # proxy refused.
  defp refused_407(host) do
    ImportFailureMessages.with_refused_host(
      {:could_not_establish_ssl_tunnel, {~c"HTTP/1.1", 407, ~c"Request rejected by proxy"}},
      host
    )
  end

  test "all successful repositories succeed the job" do
    assert :ok = FirstPartySyncWorker.aggregate_results([:ok, :ok])
  end

  test "an empty repository list succeeds the job" do
    assert :ok = FirstPartySyncWorker.aggregate_results([])
  end

  test "a missing release catalog alone does not fail the job" do
    results = [
      :ok,
      {:error, "Release tag v1.4.51 was not found"},
      {:error, "Repository or releases not found"}
    ]

    assert :ok = FirstPartySyncWorker.aggregate_results(results)
  end

  test "a retryable string failure fails the job even beside a missing catalog" do
    results = [
      {:error, "Release tag v1.4.51 was not found"},
      {:error, "Release import failed with HTTP 502"}
    ]

    assert {:error, :partial_plugin_sync_failure} =
             FirstPartySyncWorker.aggregate_results(results)
  end

  test "an atom failure reason fails the job" do
    assert {:error, :partial_plugin_sync_failure} =
             FirstPartySyncWorker.aggregate_results([:ok, {:error, :invalid_attributes}])
  end

  describe "sync_summary/3" do
    test "a clean run records counts and the release tag" do
      summary = %{
        discovered: 16,
        import_ready: 16,
        imported: 16,
        skipped: 0,
        failed: []
      }

      result =
        FirstPartySyncWorker.sync_summary(summary, "v9.9.9", %{repo_url: "https://github.com/example/serviceradar"})

      assert result["status"] == "success"
      assert result["release_tag"] == "v9.9.9"
      assert result["imported"] == 16
      assert result["failed_count"] == 0
      refute Map.has_key?(result, "first_error")
    end

    test "a run with import failures records the first failure as operator text" do
      summary = %{
        discovered: 2,
        import_ready: 2,
        imported: 0,
        skipped: 0,
        failed: [
          %{
            plugin_id: "example-plugin",
            version: "1.2.3",
            release_tag: "v9.9.9",
            error: refused_407("github-releases.githubusercontent.com")
          },
          %{plugin_id: "other-plugin", version: "0.1.0", release_tag: "v9.9.9", error: :timeout}
        ]
      }

      result =
        FirstPartySyncWorker.sync_summary(summary, "v9.9.9", %{repo_url: "https://github.com/example/serviceradar"})

      assert result["status"] == "partial"
      assert result["failed_count"] == 2
      assert result["first_error"]["plugin_id"] == "example-plugin"

      assert result["first_error"]["reason"] =~
               "egress proxy rejected the connection to github-releases.githubusercontent.com"
    end
  end

  describe "error_summary/3" do
    test "maps the failure reason for a run that never imported" do
      result =
        FirstPartySyncWorker.error_summary(
          refused_407("registry.carverauto.dev"),
          "v9.9.9",
          %{repo_url: "https://github.com/example/serviceradar"}
        )

      assert result["status"] == "failed"
      assert result["error"] =~ "egress proxy rejected the connection to registry.carverauto.dev"
    end
  end

  describe "sync_event_attrs/2" do
    test "carries the alerting key and the mapped first failure" do
      summary = %{
        "release_tag" => "v9.9.9",
        "imported" => 0,
        "skipped" => 0,
        "failed_count" => 1,
        "first_error" => %{
          "plugin_id" => "example-plugin",
          "version" => "1.2.3",
          "reason" => "egress proxy rejected the connection to registry.carverauto.dev (HTTP 407)"
        }
      }

      attrs = FirstPartySyncWorker.sync_event_attrs(%{repo_url: "https://github.com/example/serviceradar"}, summary)

      assert attrs[:status_code] == "first_party_plugin_sync_failed"
      assert attrs[:message] =~ "example-plugin"
      assert attrs[:message] =~ "egress proxy rejected"
      assert attrs[:severity_id] >= 3
    end
  end

  describe "repository_version_stale?/2" do
    test "a repository synced for the current version is not stale" do
      refute FirstPartySyncWorker.repository_version_stale?(
               %{last_sync_summary: %{"release_tag" => "v9.9.9"}},
               "v9.9.9"
             )
    end

    test "a repository synced for another version, or never, is stale" do
      assert FirstPartySyncWorker.repository_version_stale?(
               %{last_sync_summary: %{"release_tag" => "v9.9.8"}},
               "v9.9.9"
             )

      assert FirstPartySyncWorker.repository_version_stale?(%{}, "v9.9.9")
      assert FirstPartySyncWorker.repository_version_stale?(nil, "v9.9.9")
    end
  end

  test "catalog actions distinguish reviewed, staged and foreign bundles" do
    entry = %{
      plugin_id: "example",
      version: "1",
      repo_url: "https://example.com/a",
      release_tag: "v2",
      bundle_digest: "abc"
    }

    stored = %{
      source_repo_url: entry.repo_url,
      source_release_tag: "v1",
      source_bundle_digest: "sha256:abc",
      verification_status: nil
    }

    foreign = "https://example.com/b"

    assert BulkImport.action(%{}, entry) == :import

    for {status, repo, digest, expected} <- [
          {:approved, entry.repo_url, "abc", :import},
          {:approved, entry.repo_url, "def", :kept_reviewed},
          {:denied, foreign, "def", :kept_reviewed},
          {:revoked, entry.repo_url, "def", :kept_reviewed},
          {:approved, foreign, "abc", :skipped_other_repository},
          {:staged, foreign, "def", :kept_other_repository},
          {:staged, entry.repo_url, "def", :import}
        ] do
      package = Map.put(stored, :status, status)
      index = %{{"example", "1"} => package}
      assert BulkImport.action(index, %{entry | repo_url: repo, bundle_digest: digest}) == expected
    end
  end

  describe "repository_already_synced?/3" do
    setup do
      repo_url = "https://example.com/plugins"

      entries = [
        %{
          "plugin_id" => "example-a",
          "version" => "1.0.0",
          "release_tag" => "v9.9.9",
          "repo_url" => repo_url,
          "bundle_digest" => "sha256:aa"
        },
        %{
          "plugin_id" => "example-b",
          "version" => "2.0.0",
          "release_tag" => "v9.9.9",
          "repo_url" => repo_url,
          "bundle_digest" => "sha256:bb"
        }
      ]

      summary = %{
        "status" => "success",
        "release_tag" => "v9.9.9",
        "exact_release" => true,
        "complete_release" => true,
        "discovered" => 2,
        "imported" => 1,
        "skipped" => 1,
        "failed_count" => 0,
        "expected_packages" => entries
      }

      stored = %{
        source_repo_url: repo_url,
        source_release_tag: "v9.9.9",
        verification_status: nil,
        status: :staged
      }

      %{
        repository: %{builtin: true, last_sync_error: nil, last_sync_summary: summary},
        index: %{
          {"example-a", "1.0.0"} => Map.put(stored, :source_bundle_digest, "sha256:aa"),
          {"example-b", "2.0.0"} =>
            Map.merge(stored, %{source_bundle_digest: "sha256:cc", source_release_tag: "v9.9.8", status: :approved})
        }
      }
    end

    test "a sync summary records its entries and whether they came from the exact release" do
      expected = [%{"plugin_id" => "example-a", "version" => "1.0.0", "bundle_digest" => "sha256:aa"}]

      for {exact, recorded} <- [{true, true}, {false, false}, {nil, false}] do
        run = %{discovered: 1, imported: 1, skipped: 0, failed: [], expected_packages: expected, exact_release: exact}
        summary = FirstPartySyncWorker.sync_summary(run, "v9.9.9", %{repo_url: "https://example.com/plugins"})
        assert summary["expected_packages"] == expected
        assert summary["exact_release"] == recorded
      end
    end

    test "is true only while no recorded entry would be imported", ctx do
      repository = ctx.repository
      index = ctx.index
      assert FirstPartySyncWorker.repository_already_synced?(repository, "v9.9.9", index)

      refute FirstPartySyncWorker.repository_already_synced?(
               repository,
               "v9.9.9",
               Map.delete(index, {"example-b", "2.0.0"})
             )

      refute FirstPartySyncWorker.repository_already_synced?(
               repository,
               "v9.9.9",
               put_in(index[{"example-a", "1.0.0"}][:source_bundle_digest], "sha256:dd")
             )
    end

    test "is false for a summary without entries, with an empty list, or with an entry lacking a digest", ctx do
      synced = ctx.repository
      index = ctx.index
      assert FirstPartySyncWorker.repository_already_synced?(synced, "v9.9.9", index)

      repository = update_in(synced.last_sync_summary, &Map.delete(&1, "expected_packages"))
      refute FirstPartySyncWorker.repository_already_synced?(repository, "v9.9.9", index)

      repository = put_in(synced.last_sync_summary["expected_packages"], [])
      refute FirstPartySyncWorker.repository_already_synced?(repository, "v9.9.9", index)

      repository =
        update_in(synced.last_sync_summary["expected_packages"], fn [first, second] ->
          [first, Map.put(second, "bundle_digest", nil)]
        end)

      refute FirstPartySyncWorker.repository_already_synced?(repository, "v9.9.9", index)

      repository = put_in(synced.last_sync_summary["expected_packages"], [["example-a", "1.0.0", "sha256:aa"]])
      refute FirstPartySyncWorker.repository_already_synced?(repository, "v9.9.9", index)
    end

    test "a sync summary records whether the release was complete and which entries were left out" do
      left_out = %{
        "plugin_id" => "example-c",
        "version" => "3.0.0",
        "reason" => "the release index lists no bundle digest"
      }

      run = %{discovered: 3, imported: 1, skipped: 0, complete_release: false, left_out: [left_out], failed: []}
      repository = %{repo_url: "https://example.com/plugins"}

      summary = FirstPartySyncWorker.sync_summary(run, "v9.9.9", repository)
      assert summary["complete_release"] == false
      assert summary["left_out_entries"] == [left_out]

      complete = FirstPartySyncWorker.sync_summary(%{run | complete_release: true, left_out: []}, "v9.9.9", repository)
      assert complete["complete_release"] == true
      assert complete["left_out_entries"] == []

      unknown = FirstPartySyncWorker.sync_summary(Map.drop(run, [:complete_release, :left_out]), "v9.9.9", repository)
      assert unknown["complete_release"] == false
    end

    test "is false unless the summary says the release was complete", ctx do
      synced = ctx.repository
      assert FirstPartySyncWorker.repository_already_synced?(synced, "v9.9.9", ctx.index)

      for complete <- [false, nil] do
        repository = put_in(synced.last_sync_summary["complete_release"], complete)
        refute FirstPartySyncWorker.repository_already_synced?(repository, "v9.9.9", ctx.index)
      end
    end

    test "is false for entries from the recent-release fallback", ctx do
      synced = ctx.repository
      assert FirstPartySyncWorker.repository_already_synced?(synced, "v9.9.9", ctx.index)

      for exact <- [false, nil] do
        repository = put_in(synced.last_sync_summary["exact_release"], exact)
        refute FirstPartySyncWorker.repository_already_synced?(repository, "v9.9.9", ctx.index)
      end
    end

    test "is false after a recorded error, for a different tag, or for a custom repository", ctx do
      refute FirstPartySyncWorker.repository_already_synced?(
               %{ctx.repository | last_sync_error: ":rate_limited"},
               "v9.9.9",
               ctx.index
             )

      refute FirstPartySyncWorker.repository_already_synced?(ctx.repository, "v9.9.10", ctx.index)
      refute FirstPartySyncWorker.repository_already_synced?(%{ctx.repository | builtin: false}, "v9.9.9", ctx.index)
    end
  end

  describe "backoff/1 and terminal_attempt?/2" do
    test "spaces retry attempts across minutes so rate-limit windows can reset" do
      assert FirstPartySyncWorker.backoff(%Job{attempt: 1}) == 120
      assert FirstPartySyncWorker.backoff(%Job{attempt: 2}) == 600
      assert FirstPartySyncWorker.backoff(%Job{attempt: 3}) == 1_800

      assert NativeAddonSyncWorker.backoff(%Job{attempt: 1}) == 120
      assert NativeAddonSyncWorker.backoff(%Job{attempt: 2}) == 600
      assert NativeAddonSyncWorker.backoff(%Job{attempt: 3}) == 1_800
    end

    test "identifies only the final failed Oban attempt as terminal for successor scheduling" do
      refute FirstPartySyncWorker.terminal_attempt?(
               %Job{attempt: 1, max_attempts: 3},
               {:error, :partial_plugin_sync_failure}
             )

      refute FirstPartySyncWorker.terminal_attempt?(
               %Job{attempt: 2, max_attempts: 3},
               {:error, :partial_plugin_sync_failure}
             )

      assert FirstPartySyncWorker.terminal_attempt?(
               %Job{attempt: 3, max_attempts: 3},
               {:error, :partial_plugin_sync_failure}
             )

      refute FirstPartySyncWorker.terminal_attempt?(%Job{attempt: 3, max_attempts: 3}, :ok)

      refute NativeAddonSyncWorker.terminal_attempt?(
               %Job{attempt: 1, max_attempts: 3},
               {:error, :rate_limited}
             )

      assert NativeAddonSyncWorker.terminal_attempt?(
               %Job{attempt: 3, max_attempts: 3},
               {:error, :rate_limited}
             )
    end
  end

  describe "NativeAddonSyncWorker.release_already_synced?/4 and release_version_stale?/2" do
    test "returns true when the target release was cleanly synced and all expected verified packages remain" do
      status = %{
        status: "success",
        repo_url: "https://github.com/example/serviceradar",
        release_tag: "v9.9.9",
        discovered: 2,
        import_ready: 2,
        addon_ids: ["anomaly-addon", "powerdns"],
        imported: 1,
        skipped: 1,
        failed: 0
      }

      packages = [
        %{
          addon_id: "anomaly-addon",
          version: "0.3.1",
          source_type: :first_party,
          source_release_tag: "v9.9.9",
          verification_status: "verified",
          verification_error: nil,
          status: :approved
        },
        %{
          addon_id: "powerdns",
          version: "0.1.3",
          source_type: :first_party,
          source_release_tag: "v9.9.9",
          verification_status: "verified",
          verification_error: nil,
          status: :staged
        }
      ]

      assert NativeAddonSyncWorker.release_already_synced?(
               status,
               "https://github.com/example/serviceradar",
               "v9.9.9",
               packages
             )

      refute NativeAddonSyncWorker.release_version_stale?(status, "v9.9.9")
      assert NativeAddonSyncWorker.release_version_stale?(status, "v9.9.10")
      assert NativeAddonSyncWorker.release_version_stale?(nil, "v9.9.9")
    end

    test "returns false when a package the last sync imported is missing" do
      status = %{
        status: "success",
        repo_url: "https://github.com/example/serviceradar",
        release_tag: "v9.9.9",
        discovered: 2,
        import_ready: 2,
        addon_ids: ["anomaly-addon", "powerdns"],
        imported: 2,
        skipped: 0,
        failed: 0
      }

      packages = [
        %{
          addon_id: "anomaly-addon",
          version: "0.3.1",
          source_type: :first_party,
          source_release_tag: "v9.9.9",
          verification_status: "verified",
          verification_error: nil,
          status: :staged
        },
        %{
          addon_id: "powerdns",
          version: "0.1.3",
          source_type: :first_party,
          source_release_tag: "v9.9.9",
          verification_status: "verified",
          verification_error: nil,
          status: :staged
        }
      ]

      # Missing one of the two expected packages
      refute NativeAddonSyncWorker.release_already_synced?(
               status,
               "https://github.com/example/serviceradar",
               "v9.9.9",
               Enum.take(packages, 1)
             )

      # A leftover verified row for another add-on does not stand in for a
      # deleted package the last sync imported
      leftover = %{hd(packages) | addon_id: "other-addon", status: :approved}

      refute NativeAddonSyncWorker.release_already_synced?(
               status,
               "https://github.com/example/serviceradar",
               "v9.9.9",
               [hd(packages), leftover]
             )
    end
  end
end

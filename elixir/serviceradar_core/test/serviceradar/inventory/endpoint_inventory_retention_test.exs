defmodule ServiceRadar.Inventory.EndpointInventoryRetentionTest do
  use ServiceRadar.DataCase, async: true

  import Ecto.Query

  alias ServiceRadar.Inventory.EndpointInventoryRetention
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    Repo.delete_all("endpoint_inventory_packages", prefix: "platform")
    Repo.delete_all("endpoint_inventory_artifacts", prefix: "platform")
    Repo.delete_all("endpoint_inventory_scans", prefix: "platform")
    Repo.delete_all("endpoint_inventory_artifact_contents", prefix: "platform")

    :ok
  end

  test "deletes old non-current scans and SBOM objects while preserving current inventory" do
    unique = System.unique_integer([:positive])
    agent_id = "endpoint-retention-agent-#{unique}"
    old_scan_ref = insert_scan!(agent_id, "old-#{unique}", false, -45)
    current_scan_ref = insert_scan!(agent_id, "current-#{unique}", true, -45)
    failed_scan_ref = insert_scan!(agent_id, "blocked-#{unique}", false, -45)
    fresh_scan_ref = insert_scan!(agent_id, "fresh-#{unique}", false, -5)

    old_key = "endpoint-inventory/#{agent_id}/old/sbom.cdx.json"
    failed_key = "endpoint-inventory/#{agent_id}/blocked/sbom.cdx.json"

    insert_artifact!(old_scan_ref, agent_id, old_key)
    insert_package!(old_scan_ref, agent_id, "old-nginx", false)

    insert_artifact!(
      current_scan_ref,
      agent_id,
      "endpoint-inventory/#{agent_id}/current/sbom.cdx.json"
    )

    insert_package!(current_scan_ref, agent_id, "current-nginx", true)
    insert_artifact!(failed_scan_ref, agent_id, failed_key)
    insert_package!(failed_scan_ref, agent_id, "blocked-nginx", false)
    insert_package!(fresh_scan_ref, agent_id, "fresh-nginx", false)

    test = self()

    delete_object = fn
      ^old_key, opts ->
        send(test, {:delete_object, old_key, opts})
        {:ok, true}

      ^failed_key, opts ->
        send(test, {:delete_object, failed_key, opts})
        {:error, :datasvc_unavailable}
    end

    assert {:ok, summary} =
             EndpointInventoryRetention.prune(
               retention_days: 30,
               batch_size: 10,
               timeout: 123,
               delete_object: delete_object
             )

    assert summary.scanned == 2
    assert summary.eligible_scans == 1
    assert summary.deleted_scans == 1
    assert summary.deleted_objects == 1
    assert summary.failed_objects == 1
    assert_receive {:delete_object, ^old_key, [timeout: 123]}
    assert_receive {:delete_object, ^failed_key, [timeout: 123]}

    refute scan_exists?(old_scan_ref)
    refute package_exists?("old-nginx")
    refute artifact_exists?(old_key)

    assert scan_exists?(current_scan_ref)
    assert package_exists?("current-nginx")
    assert scan_exists?(failed_scan_ref)
    assert package_exists?("blocked-nginx")
    assert artifact_exists?(failed_key)
    assert scan_exists?(fresh_scan_ref)
    assert package_exists?("fresh-nginx")
  end

  test "does not delete content-addressed object while another scan references it" do
    unique = System.unique_integer([:positive])
    agent_id = "endpoint-retention-shared-agent-#{unique}"
    old_scan_ref = insert_scan!(agent_id, "shared-old-#{unique}", false, -45)
    current_scan_ref = insert_scan!(agent_id, "shared-current-#{unique}", true, -45)
    artifact_hash = String.duplicate("c", 64)
    object_key = "endpoint-inventory/by-hash/#{artifact_hash}.cdx.json"
    content_ref = insert_artifact_content!(artifact_hash, object_key)

    insert_artifact!(old_scan_ref, agent_id, object_key,
      artifact_hash: artifact_hash,
      artifact_content_ref: content_ref
    )

    insert_artifact!(current_scan_ref, agent_id, object_key,
      artifact_hash: artifact_hash,
      artifact_content_ref: content_ref
    )

    test = self()

    delete_object = fn deleted_object_key, _opts ->
      send(test, {:delete_object, deleted_object_key})
      {:ok, true}
    end

    assert {:ok, summary} =
             EndpointInventoryRetention.prune(
               retention_days: 30,
               batch_size: 10,
               delete_object: delete_object
             )

    assert summary.scanned == 1
    assert summary.deleted_scans == 1
    assert summary.deleted_objects == 0
    refute_receive {:delete_object, _}, 50

    refute scan_exists?(old_scan_ref)
    assert scan_exists?(current_scan_ref)
    assert artifact_exists?(object_key)
    assert artifact_content_exists?(artifact_hash)
  end

  test "deletes in pages up to the run cap, without re-offering a scan kept back by a failure" do
    unique = System.unique_integer([:positive])
    agent_id = "endpoint-retention-paged-agent-#{unique}"

    # Oldest first: blocked, then a, b, c, and d, which the run cap leaves alone.
    scans =
      for {label, age_days} <- [blocked: -50, a: -49, b: -48, c: -47, d: -46], into: %{} do
        scan_ref = insert_scan!(agent_id, "paged-#{label}-#{unique}", false, age_days)

        for index <- 1..3 do
          insert_package!(scan_ref, agent_id, "paged-#{label}-#{index}-#{unique}", false)
        end

        {label, scan_ref}
      end

    blocked_key = "endpoint-inventory/#{agent_id}/blocked/sbom.cdx.json"
    insert_artifact!(scans.blocked, agent_id, blocked_key)

    delete_object = fn ^blocked_key, _opts -> {:error, :datasvc_unavailable} end

    assert {:ok, summary} =
             EndpointInventoryRetention.prune(
               retention_days: 30,
               batch_size: 4,
               scan_batch_size: 2,
               package_batch_size: 2,
               delete_object: delete_object
             )

    # Two pages of two. Re-selecting the oldest scans would put the blocked scan
    # back at the head of the second page and delete only a and b.
    assert summary.scanned == 4
    assert summary.failed_objects == 1
    assert summary.deleted_scans == 3
    assert summary.deleted_packages == 9

    for label <- [:a, :b, :c], do: refute(scan_exists?(scans[label]))
    assert scan_exists?(scans.blocked)
    assert package_exists?("paged-blocked-1-#{unique}")
    assert scan_exists?(scans.d)
    assert package_exists?("paged-d-1-#{unique}")
  end

  test "deletes vulnerability records resolved before the retention period" do
    device_uid = "sr:vulnerability-retention-#{System.unique_integer([:positive])}"

    _old_match = insert_match!(device_uid, "resolved", -45)
    cited_match = insert_match!(device_uid, "resolved", -45)
    recent_match = insert_match!(device_uid, "resolved", -5)
    active_match = insert_match!(device_uid, "active", nil)

    _old = insert_assessment!(device_uid, "resolved", -45)
    recent = insert_assessment!(device_uid, "resolved", -5)
    active = insert_assessment!(device_uid, "active", nil, supporting_match_ids: [cited_match])

    unpublished = insert_assessment!(device_uid, "resolved", -45, queued: true)

    assert {:ok, %{assessments: _, matches: _}} =
             EndpointInventoryRetention.prune_resolved_vulnerabilities(retention_days: 30)

    assert remaining("endpoint_vulnerability_matches", device_uid) ==
             Enum.sort([cited_match, recent_match, active_match])

    assert remaining("endpoint_vulnerability_assessments", device_uid) ==
             Enum.sort([recent, active, unpublished])
  end

  test "deletes resolved vulnerability records in batches up to the run cap" do
    device_uid = "sr:vulnerability-retention-cap-#{System.unique_integer([:positive])}"

    Repo.delete_all(from(m in "endpoint_vulnerability_matches", where: m.status == "resolved"),
      prefix: "platform"
    )

    for _ <- 1..5, do: insert_match!(device_uid, "resolved", -45)

    opts = [retention_days: 30, batch_size: 2, max_rows: 3]

    assert {:ok, %{matches: 3}} = EndpointInventoryRetention.prune_resolved_vulnerabilities(opts)
    assert {:ok, %{matches: 2}} = EndpointInventoryRetention.prune_resolved_vulnerabilities(opts)
    assert remaining("endpoint_vulnerability_matches", device_uid) == []
  end

  defp insert_match!(device_uid, status, resolved_days) do
    id = Ecto.UUID.bingenerate()
    seen_at = DateTime.shift(DateTime.utc_now(), day: -60)

    Repo.insert_all(
      "endpoint_vulnerability_matches",
      [
        %{
          id: id,
          device_uid: device_uid,
          endpoint_package_ref: insert_catalog_package!(id),
          advisory_ref: insert_advisory!(id),
          provider: "nvd",
          feed_key: "retention-fixture",
          advisory_id: "CVE-2099-0001",
          cve_id: "CVE-2099-0001",
          coordinate_type: "cpe",
          coordinate_value: "cpe:2.3:a:fixture:fixture:1:*:*:*:*:*:*:*",
          status: status,
          first_seen_at: seen_at,
          last_seen_at: seen_at,
          resolved_at: resolved_at(resolved_days)
        }
      ],
      prefix: "platform"
    )

    id
  end

  # Writing an assessment queues its finding; unless `queued:` is set, the
  # finding counts as sent.
  defp insert_assessment!(device_uid, status, resolved_days, attrs \\ []) do
    {queued?, attrs} = Keyword.pop(attrs, :queued, false)
    id = Ecto.UUID.bingenerate()
    seen_at = DateTime.shift(DateTime.utc_now(), day: -60)

    Repo.insert_all(
      "endpoint_vulnerability_assessments",
      [
        Map.merge(
          %{
            id: id,
            device_uid: device_uid,
            package_identity_key: "retention:#{Ecto.UUID.load!(id)}",
            source_scope: "host",
            endpoint_package_ref: insert_catalog_package!(id),
            cve_id: "CVE-2099-0001",
            status: status,
            assessment: "candidate",
            disposition: "unknown",
            applicability_reason: "fixture",
            freshness: "fresh",
            metadata: %{},
            first_seen_at: seen_at,
            last_seen_at: seen_at,
            resolved_at: resolved_at(resolved_days),
            inserted_at: seen_at,
            updated_at: seen_at
          },
          Map.new(attrs)
        )
      ],
      prefix: "platform"
    )

    if !queued? do
      Repo.query!(
        "DELETE FROM platform.endpoint_vulnerability_finding_sync_queue WHERE assessment_id = $1",
        [id]
      )
    end

    id
  end

  defp insert_catalog_package!(id) do
    now = DateTime.utc_now()

    Repo.insert_all(
      "endpoint_packages",
      [
        %{
          id: id,
          coordinate_key: "retention:#{Ecto.UUID.load!(id)}",
          package_manager: "dpkg",
          name: "fixture",
          source_scope: "host",
          metadata: %{},
          inserted_at: now,
          updated_at: now
        }
      ],
      prefix: "platform"
    )

    id
  end

  defp insert_advisory!(id) do
    now = DateTime.utc_now()

    Repo.insert_all(
      "vulnerability_advisories",
      [
        %{
          id: id,
          provider: "nvd",
          feed_key: "retention-fixture",
          source_object_id: Ecto.UUID.load!(id),
          advisory_id: Ecto.UUID.load!(id),
          inserted_at: now,
          updated_at: now
        }
      ],
      prefix: "platform"
    )

    id
  end

  defp resolved_at(nil), do: nil
  defp resolved_at(days), do: DateTime.shift(DateTime.utc_now(), day: days)

  defp remaining(table, device_uid) do
    from(row in table, where: row.device_uid == ^device_uid, select: row.id)
    |> Repo.all(prefix: "platform")
    |> Enum.sort()
  end

  defp insert_scan!(agent_id, scan_id, current?, age_days) do
    timestamp = DateTime.shift(DateTime.utc_now(), day: age_days)

    {1, [%{id: id}]} =
      Repo.insert_all(
        "endpoint_inventory_scans",
        [
          %{
            agent_id: agent_id,
            scan_id: scan_id,
            state: "scanned",
            coverage_state: "complete",
            current: current?,
            last_scan_at: timestamp,
            ingested_at: timestamp,
            inserted_at: timestamp,
            updated_at: timestamp
          }
        ],
        prefix: "platform",
        returning: [:id]
      )

    id
  end

  defp insert_artifact!(scan_ref, agent_id, object_key, opts \\ []) do
    now = DateTime.utc_now()
    artifact_hash = Keyword.get(opts, :artifact_hash)
    artifact_content_ref = Keyword.get(opts, :artifact_content_ref)

    Repo.insert_all(
      "endpoint_inventory_artifacts",
      [
        %{
          scan_ref: scan_ref,
          artifact_content_ref: artifact_content_ref,
          agent_id: agent_id,
          artifact_hash: artifact_hash,
          object_key: object_key,
          sha256: String.duplicate("a", 64),
          size_bytes: 12,
          reused_content: Keyword.get(opts, :reused_content, false),
          uploaded_at: now,
          inserted_at: now
        }
      ],
      prefix: "platform"
    )
  end

  defp insert_artifact_content!(artifact_hash, object_key) do
    now = DateTime.utc_now()

    {1, [%{id: id}]} =
      Repo.insert_all(
        "endpoint_inventory_artifact_contents",
        [
          %{
            artifact_hash: artifact_hash,
            object_key: object_key,
            sha256: String.duplicate("a", 64),
            size_bytes: 12,
            first_uploaded_at: now,
            last_referenced_at: now,
            reference_count: 2,
            inserted_at: now,
            updated_at: now
          }
        ],
        prefix: "platform",
        returning: [:id]
      )

    id
  end

  defp insert_package!(scan_ref, agent_id, name, current?) do
    now = DateTime.utc_now()
    endpoint_package_ref = Ecto.UUID.dump!(Ecto.UUID.generate())
    purl = "pkg:deb/#{name}"

    Repo.insert_all(
      "endpoint_packages",
      [
        %{
          id: endpoint_package_ref,
          coordinate_key: "purl:#{purl}",
          purl_canonical: purl,
          package_manager: "dpkg",
          name: name,
          source_scope: "host",
          metadata: %{},
          inserted_at: now,
          updated_at: now
        }
      ],
      prefix: "platform"
    )

    Repo.insert_all(
      "endpoint_inventory_packages",
      [
        %{
          scan_ref: scan_ref,
          endpoint_package_ref: endpoint_package_ref,
          agent_id: agent_id,
          name: name,
          package_manager: "dpkg",
          purl_canonical: purl,
          current: current?,
          inserted_at: now,
          updated_at: now
        }
      ],
      prefix: "platform"
    )
  end

  defp scan_exists?(scan_ref) do
    Repo.exists?(
      from(s in "endpoint_inventory_scans", where: s.id == ^scan_ref),
      prefix: "platform"
    )
  end

  defp artifact_exists?(object_key) do
    Repo.exists?(
      from(a in "endpoint_inventory_artifacts", where: a.object_key == ^object_key),
      prefix: "platform"
    )
  end

  defp artifact_content_exists?(artifact_hash) do
    Repo.exists?(
      from(c in "endpoint_inventory_artifact_contents", where: c.artifact_hash == ^artifact_hash),
      prefix: "platform"
    )
  end

  defp package_exists?(name) do
    Repo.exists?(
      from(p in "endpoint_inventory_packages", where: p.name == ^name),
      prefix: "platform"
    )
  end
end

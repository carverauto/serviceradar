defmodule ServiceRadar.Catalog.BuiltinPacksTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Catalog.BuiltinPacks
  alias ServiceRadar.Catalog.PackArchive
  alias ServiceRadar.Catalog.PackManifest
  alias ServiceRadar.Catalog.Reconciler
  alias ServiceRadar.Catalog.SecretFreeValidator
  alias ServiceRadar.Catalog.SvgSanitizer
  alias ServiceRadar.Dashboards.Manifest, as: DashboardManifest
  alias ServiceRadar.DeclarativeChecks.SchemaValidator
  alias ServiceRadar.Observability.StatefulAlertEngine.Record
  alias ServiceRadar.Observability.StatefulAlertEngine.RuleMatcher
  alias ServiceRadar.Webhooks.GitHub

  @moduletag :db_free

  @expected_pack_slugs [
    "asterisk-pbx-monitoring",
    "github-alerts",
    "http-api-and-tls-posture",
    "network-segmentation-and-wan",
    "proxmox-monitoring",
    "storage-and-nvr-health",
    "tryfi-pet-tracking"
  ]

  @expected_pack_ids [
    "io.serviceradar.asterisk-pbx-monitoring",
    "io.serviceradar.github-alerts",
    "io.serviceradar.http-api-and-tls-posture",
    "io.serviceradar.network-segmentation-and-wan",
    "io.serviceradar.proxmox-monitoring",
    "io.serviceradar.storage-and-nvr-health",
    "io.serviceradar.tryfi-pet-tracking"
  ]

  defp operator_actor do
    %{
      id: "00000000-0000-4000-8000-000000000001",
      email: "operator@example.com",
      role: :operator,
      permissions:
        MapSet.new([
          "catalog.view",
          "catalog.packs.install",
          "catalog.packs.export",
          "catalog.gitops.sync"
        ])
    }
  end

  defp start_mem_store do
    {:ok, pid} =
      Agent.start_link(fn ->
        %{packs: %{}, checks: %{}, check_bindings: %{}, rules: %{}, dashboards: %{}}
      end)

    pid
  end

  test "only the original signed bytes verify" do
    key = "synthetic-signing-key"
    body = ~s({"action": "completed"})
    signature = "sha256=" <> Base.encode16(:crypto.mac(:hmac, :sha256, key, body), case: :lower)
    assert GitHub.valid_signature?(body, signature, key)
    refute GitHub.valid_signature?(String.replace(body, " ", ""), signature, key)
    refute GitHub.valid_signature?(body, signature, "another-key")
    refute GitHub.valid_signature?(body, nil, key)
  end

  test "GitHub event projections match the installed failure and recovery templates in separate groups" do
    {:ok, pack} = BuiltinPacks.get_pack("github-alerts")
    assert length(pack.rules) == 2

    endpoint = %{
      id: Ecto.UUID.generate(),
      subscriptions: GitHub.events(),
      organizations: ["example"],
      repositories: ["example/widget"]
    }

    repo = %{"id" => 42, "full_name" => "example/widget"}

    for {kind, failing, passing, unrelated} <- [
          {"workflow_run", workflow("failure", "main"), workflow("success", "main"),
           workflow("success", "next")},
          {"deployment_status", deployment("error", "blue"), deployment("success", "blue"),
           deployment("success", "green")}
        ] do
      row = fn payload ->
        payload = Map.put(payload, "repository", repo)

        assert :forbidden =
                 GitHub.normalize(
                   %{endpoint | organizations: ["other"]},
                   Ecto.UUID.generate(),
                   kind,
                   payload,
                   DateTime.utc_now()
                 )

        assert {:ok, event} =
                 GitHub.normalize(
                   endpoint,
                   Ecto.UUID.generate(),
                   kind,
                   payload,
                   DateTime.utc_now()
                 )

        event
      end

      failure = row.(failing)
      success = row.(passing)

      [template] =
        Enum.filter(
          pack.rules,
          &RuleMatcher.rule_matches_event?(failure, %{match: &1.normalized["match"]})
        )

      assert %{"install_state" => "paused", "group_by" => keys, "match" => match} =
               template.normalized

      assert RuleMatcher.rule_recovers_event?(success, %{match: match})
      refute RuleMatcher.rule_matches_event?(success, %{match: match})
      assert {:ok, group, _} = Record.build_group(keys, failure)
      assert {:ok, ^group, _} = Record.build_group(keys, success)
      refute match?({:ok, ^group, _}, Record.build_group(keys, row.(unrelated)))
    end
  end

  defp workflow(result, branch),
    do: %{
      "action" => "completed",
      "workflow_run" => %{
        "workflow_id" => 5,
        "head_branch" => branch,
        "head_sha" => "abc123",
        "conclusion" => result,
        "updated_at" => "2026-01-02T03:04:05Z"
      }
    }

  defp deployment(state, env),
    do: %{
      "deployment" => %{"environment" => env, "sha" => "def456"},
      "deployment_status" => %{"state" => state, "created_at" => "2026-01-02T03:04:05Z"}
    }

  describe "built-in gallery" do
    test "list_builtin_packs/0 and load_builtin_pack/1 discover and return every built-in pack cleanly" do
      assert {:ok, packs} = BuiltinPacks.list_builtin_packs()
      assert length(packs) == length(@expected_pack_slugs)

      slugs = Enum.map(packs, & &1.manifest["slug"])
      ids = Enum.map(packs, & &1.manifest["id"])

      assert slugs == @expected_pack_slugs
      assert ids == @expected_pack_ids

      for {slug, id} <- Enum.zip(@expected_pack_slugs, @expected_pack_ids) do
        assert {:ok, by_slug} = BuiltinPacks.load_builtin_pack(slug)
        assert {:ok, by_id} = BuiltinPacks.load_builtin_pack(id)
        assert by_slug.manifest["id"] == id
        assert by_id.manifest["slug"] == slug
      end
    end

    test "every built-in pack passes PackManifest, SecretFreeValidator, SvgSanitizer, and SchemaValidator" do
      assert {:ok, packs} = BuiltinPacks.list_builtin_packs()

      for pack <- packs do
        raw_manifest = Jason.decode!(pack.files["manifest.json"])

        assert {:ok, normalized_manifest} = PackManifest.validate_manifest(raw_manifest)
        assert normalized_manifest["pack_format_version"] == 1

        assert {:ok, _validated} =
                 PackManifest.validate_pack_tree(pack.files, skip_srql_nif?: true)

        assert :ok = SecretFreeValidator.validate_pack_tree(pack.files)

        assert {:ok, _clean_icon} = SvgSanitizer.validate_svg(raw_manifest["icon"])

        assert {:ok, _clean_arch} =
                 SvgSanitizer.validate_svg(pack.files["assets/architecture.svg"])

        for {path, bytes} <- pack.files do
          assert String.valid?(bytes), "expected valid UTF-8 in #{pack.manifest["slug"]}/#{path}"

          assert Enum.all?(:binary.bin_to_list(bytes), &(&1 < 128)),
                 "expected 7-bit ASCII in #{pack.manifest["slug"]}/#{path}"
        end

        for check <- pack.checks do
          assert {:ok, _normalized_check} =
                   SchemaValidator.validate_document(check.normalized, skip_srql_nif?: true)
        end

        for bundled <- Map.get(pack, :dashboard_packages, []) do
          manifest_json = Map.fetch!(pack.files, bundled.manifest_file)
          assert {:ok, dash_manifest} = DashboardManifest.from_json(manifest_json)
          assert dash_manifest.id == bundled.entry["dashboard_id"]
          assert dash_manifest.version == bundled.entry["version"]
          renderer_bytes = Map.fetch!(pack.files, bundled.renderer_file)
          assert PackManifest.sha256_hex(renderer_bytes) == dash_manifest.renderer["sha256"]
          assert bundled.renderer_sha256 == dash_manifest.renderer["sha256"]
        end
      end
    end

    test "verifies expected check topologies, rule install states, and dashboard titles for the new packs" do
      {:ok, asterisk_pack} = BuiltinPacks.load_builtin_pack("asterisk-pbx-monitoring")

      assert asterisk_pack.manifest["categories"] == ["Telephony", "Voice", "Infrastructure"]

      assert Enum.map(asterisk_pack.checks, & &1.normalized["slug"]) == [
               "asterisk-sip-signaling-health",
               "asterisk-ari-endpoint-availability"
             ]

      assert Enum.all?(asterisk_pack.checks, fn c ->
               SchemaValidator.classify_topology(c.normalized["nodes"]) == :core_only
             end)

      assert Enum.map(asterisk_pack.rules, & &1.normalized["install_state"]) == [
               "enabled",
               "paused",
               "paused"
             ]

      assert hd(asterisk_pack.dashboards).normalized["title"] == "Asterisk PBX Overview"

      assert [bundled_dash] = asterisk_pack.dashboard_packages
      assert bundled_dash.entry["dashboard_id"] == "io.serviceradar.asterisk-pbx-dashboard"
      assert bundled_dash.entry["required"] == true
      assert bundled_dash.entry["route_slug"] == "asterisk-pbx"
      assert bundled_dash.entry["placement"] == "dashboard"

      {:ok, http_pack} = BuiltinPacks.load_builtin_pack("http-api-and-tls-posture")

      assert http_pack.manifest["categories"] == ["Synthetic HTTP", "Security & Posture"]

      assert Enum.map(http_pack.checks, & &1.normalized["slug"]) == [
               "http-api-journey-health",
               "tls-certificate-expiry-posture"
             ]

      assert Enum.all?(http_pack.checks, fn c ->
               SchemaValidator.classify_topology(c.normalized["nodes"]) == :edge_only
             end)

      assert Enum.map(http_pack.rules, & &1.normalized["install_state"]) == ["enabled", "paused"]
      assert hd(http_pack.dashboards).normalized["title"] == "Synthetic HTTP & TLS Posture"

      {:ok, net_pack} = BuiltinPacks.load_builtin_pack("network-segmentation-and-wan")

      assert net_pack.manifest["categories"] == ["Network & WAN", "Security & Posture"]

      assert Enum.map(net_pack.checks, & &1.normalized["slug"]) == [
               "multi-vantage-segmentation-isolation",
               "wan-dns-resolution-posture"
             ]

      assert Enum.map(net_pack.checks, fn c ->
               SchemaValidator.classify_topology(c.normalized["nodes"])
             end) == [:hybrid, :edge_only]

      assert length(net_pack.rules) == 2

      assert hd(net_pack.dashboards).normalized["title"] ==
               "Network Segmentation & WAN Resilience"

      {:ok, tryfi_pack} = BuiltinPacks.load_builtin_pack("tryfi-pet-tracking")
      assert tryfi_pack.manifest["categories"] == ["IoT", "Location", "Alerting"]

      assert [%{"package_id" => "tryfi", "version_constraint" => ">= 0.1.0"}] =
               tryfi_pack.manifest["plugin_dependencies"]

      assert [%{"slot" => "tryfi_account", "provider" => "tryfi", "required" => true}] =
               tryfi_pack.manifest["credential_slots"]

      assert Enum.map(tryfi_pack.checks, & &1.normalized["slug"]) == [
               "tryfi-geofence-posture",
               "tryfi-collar-battery-posture"
             ]

      assert Enum.map(tryfi_pack.rules, & &1.normalized["install_state"]) == [
               "enabled",
               "enabled",
               "paused"
             ]

      low_battery_rule =
        Enum.find(tryfi_pack.rules, &(&1.normalized["name"] == "tryfi_collar_low_battery"))

      assert low_battery_rule
      low_battery_match = %{match: low_battery_rule.normalized["match"]}

      for status <- ["degraded", "down"] do
        event = %{
          log_name: "declarative_check.health.state_change",
          unmapped: %{"check_slug" => "tryfi-collar-battery-posture", "to_status" => status}
        }

        assert RuleMatcher.rule_matches_event?(event, low_battery_match)
        refute RuleMatcher.rule_recovers_event?(event, low_battery_match)
      end

      healthy_event = %{
        log_name: "declarative_check.health.state_change",
        unmapped: %{"check_slug" => "tryfi-collar-battery-posture", "to_status" => "healthy"}
      }

      refute RuleMatcher.rule_matches_event?(healthy_event, low_battery_match)
      assert RuleMatcher.rule_recovers_event?(healthy_event, low_battery_match)

      assert [bundled_map] = tryfi_pack.dashboard_packages
      assert bundled_map.entry["dashboard_id"] == "io.serviceradar.tryfi-pet-map"
      assert bundled_map.entry["placement"] == "map"
      assert bundled_map.entry["route_slug"] == "tryfi-map"
      assert bundled_map.resolved_name == "TryFi Pet Map & Geofences"
      assert bundled_map.manifest.renderer["artifact"] == "renderer.js"
      assert bundled_map.manifest.renderer["trust"] == "trusted"
    end

    test "every built-in pack round-trips deterministically through PackArchive" do
      assert {:ok, packs} = BuiltinPacks.list_builtin_packs()

      for pack <- packs do
        assert {:ok, srpack_a} = PackArchive.build(pack.files)
        assert {:ok, srpack_b} = PackArchive.build(pack.files)
        assert PackManifest.sha256_hex(srpack_a) == PackManifest.sha256_hex(srpack_b)

        assert {:ok, extracted} = PackArchive.extract(srpack_a)
        assert extracted.files == pack.files
        assert extracted.manifest["id"] == pack.manifest["id"]
      end
    end

    test "every built-in pack passes Reconciler dry-run preview" do
      assert {:ok, packs} = BuiltinPacks.list_builtin_packs()
      actor = operator_actor()

      for pack <- packs do
        store = start_mem_store()

        assert {:ok, plan} =
                 Reconciler.preview(pack, %{},
                   actor: actor,
                   state_store: store,
                   skip_srql_nif?: true
                 )

        assert plan.dry_run == true
        assert length(plan.checks) == length(pack.checks)
        assert length(plan.rules) == length(pack.rules)
        assert length(plan.dashboards) == length(pack.dashboards)
        assert Enum.all?(plan.checks, &(&1.action == :create))
        assert Enum.all?(plan.rules, &(&1.action == :create))
        assert Enum.all?(plan.dashboards, &(&1.action == :create))
      end
    end
  end
end

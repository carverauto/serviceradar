defmodule ServiceRadar.Integrations.ArmisDireE2ETest do
  @moduledoc """
  Closed-loop Armis/DIRE regression coverage.

  The shell harness starts a local faker and runs the real Go Armis driver to
  produce the JSONL input consumed here. This test then uses the same Core
  ResultsRouter, sweep ingestor, and Oban worker paths used in production.
  """

  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Ingestion.ResultIngestor
  alias ServiceRadar.Integrations.ArmisNorthboundPopulation
  alias ServiceRadar.Integrations.ArmisNorthboundRunner
  alias ServiceRadar.Integrations.ArmisNorthboundRunWorker
  alias ServiceRadar.Integrations.IntegrationSource
  alias ServiceRadar.Integrations.IntegrationUpdateRun
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupSettings
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.Identity.SourceCorroboration
  alias ServiceRadar.Inventory.Identity.SourceRetirementWorker
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.IntegrationIdentity
  alias ServiceRadar.Inventory.Remediation.DireRemediation
  alias ServiceRadar.Inventory.SourceIdentityDrift
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Inventory.SyncIngestorQueue
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.TestSupport

  @moduletag :integration
  @moduletag :armis_dire_e2e

  # This suite needs a faker endpoint and a fixture file that only
  # scripts/test-armis-dire-e2e.sh provides; no workflow sets them for the plain
  # `mix test --include integration` run. It previously tried to opt out by returning
  # {:skip, reason} from setup_all, which ExUnit does not accept -- setup must return :ok, a
  # keyword list, or a map -- so it raised RuntimeError and failed both tests on every CI run.
  #
  # Excluding the :armis_dire_e2e tag would not help either: ExUnit runs a test matching an
  # `include` filter even when it also matches an `exclude` one, and this module is tagged
  # :integration, so --include integration re-includes it whatever else is excluded. A
  # compile-time `@moduletag skip:` is the one gate include/exclude cannot override.
  #
  # Three states, so a deleted secret can never masquerade as "no fixture" (same form as
  # ServiceRadar.Scans.AdhocScanNatsE2ETest):
  #   none configured      -> SKIP (local dev, untrusted fork, ordinary CI run)
  #   PARTIALLY configured -> FAIL in setup_all, naming what is missing
  #   fully configured     -> RUN
  @armis_vars ["ARMIS_E2E_FAKER_URL", "ARMIS_E2E_FIXTURE_FILE"]
  @armis_present Enum.filter(@armis_vars, &(System.get_env(&1) not in [nil, ""]))
  @armis_missing @armis_vars -- @armis_present
  @armis_configured @armis_missing == []
  @armis_partial @armis_present != [] and @armis_missing != []

  @moduletag skip: not @armis_configured and not @armis_partial

  @tag timeout: 1_800_000

  setup_all do
    previous_log_level = Logger.level()
    Logger.configure(level: :warning)

    on_exit(fn -> Logger.configure(level: previous_log_level) end)
    TestSupport.start_core!()
    :ok
  end

  setup do
    previous_async = Application.get_env(:serviceradar_core, :sync_ingestor_async)

    previous_concurrency =
      Application.get_env(:serviceradar_core, :sync_ingestor_batch_concurrency)

    Application.put_env(:serviceradar_core, :sync_ingestor_async, false)
    Application.put_env(:serviceradar_core, :sync_ingestor_batch_concurrency, 1)

    on_exit(fn ->
      restore_env(:sync_ingestor_async, previous_async)
      restore_env(:sync_ingestor_batch_concurrency, previous_concurrency)
    end)

    case {System.get_env("ARMIS_E2E_FAKER_URL"), System.get_env("ARMIS_E2E_FIXTURE_FILE")} do
      {endpoint, fixture}
      when is_binary(endpoint) and endpoint != "" and is_binary(fixture) and fixture != "" ->
        actor = SystemActor.system(:armis_dire_e2e)
        agent = create_connected_agent!(actor)
        source = create_source!(actor, endpoint, agent.uid)

        {:ok, actor: actor, agent: agent, endpoint: endpoint, fixture: fixture, source: source}

      _ ->
        # Unreachable when nothing is configured -- @moduletag skip: above handles that. This
        # is the PARTIAL case, and it must be loud: a renamed or deleted secret should not be
        # able to quietly disable this coverage. Raising (rather than returning {:skip, ...},
        # which ExUnit rejects from a setup callback) names exactly what is missing.
        raise """
        #{inspect(__MODULE__)} is partially configured: #{Enum.join(@armis_missing, ", ")} \
        #{if length(@armis_missing) == 1, do: "is", else: "are"} missing.

        Set all of #{Enum.join(@armis_vars, " and ")}, or none of them. This suite is driven by
        scripts/test-armis-dire-e2e.sh, which sets both:

            ./scripts/test-armis-dire-e2e.sh --profile fast
        """
    end
  end

  test "preserves typed Armis identity through churn, sweep availability, and northbound", %{
    actor: actor,
    endpoint: endpoint,
    fixture: fixture,
    source: source
  } do
    pages = fixture_pages!(fixture)
    expected_devices = pages |> Enum.filter(&(&1["run"] == 0)) |> page_update_count()
    latest_run = pages |> Enum.map(& &1["run"]) |> Enum.max()

    assert expected_devices > 0
    assert Enum.sum(Enum.map(pages, & &1["count"])) >= expected_devices

    pages = Enum.map(pages, &rebind_page(&1, source.id))
    initial_pages = Enum.filter(pages, &(&1["run"] == 0))

    ingest_sync_pages!(initial_pages)

    initial_typed_devices = typed_device_map!()

    actual_device_count =
      scalar!("SELECT COUNT(*) FROM platform.ocsf_devices WHERE deleted_at IS NULL")

    if actual_device_count != expected_devices do
      actual_id_set =
        MapSet.new(
          Repo.query!("""
          SELECT identifier_value
          FROM platform.device_identifiers
          WHERE identifier_type = 'armis_device_id'
          """).rows,
          fn [value] -> value end
        )

      expected_id_set = expected_id_set(expected_devices)

      IO.puts(
        "Armis/DIRE cardinality diagnostic: " <>
          "devices=#{actual_device_count}/#{expected_devices} " <>
          "typed_ids=#{MapSet.size(actual_id_set)}/#{MapSet.size(expected_id_set)} " <>
          "missing=#{expected_id_set |> MapSet.difference(actual_id_set) |> MapSet.to_list() |> inspect()} " <>
          "extra=#{actual_id_set |> MapSet.difference(expected_id_set) |> MapSet.to_list() |> inspect()}"
      )
    end

    assert actual_device_count == expected_devices

    latest_pages = Enum.filter(pages, &(&1["run"] == latest_run))

    [latest_collection_id] =
      latest_pages
      |> Enum.flat_map(& &1["updates"])
      |> Enum.map(& &1["sync_meta"]["sync_run_id"])
      |> Enum.uniq()

    if latest_run != 0 do
      ingest_sync_pages!(latest_pages)
      assert typed_device_map!() == initial_typed_devices
    end

    assert scalar!(
             "SELECT COUNT(*) FROM platform.device_identifiers WHERE identifier_type = 'armis_device_id'"
           ) ==
             expected_devices

    # Driver-scoped Armis identity flows through the generic integration_id
    # contract: one scoped row per device, never a bare numeric value.
    assert scalar!("""
           SELECT COUNT(*)
           FROM platform.device_identifiers
           WHERE identifier_type = 'integration_id'
             AND COALESCE(metadata->>'integration_type', '') = 'armis'
           """) == expected_devices

    assert scalar!("""
           SELECT COUNT(*)
           FROM platform.device_identifiers
           WHERE identifier_type = 'integration_id'
             AND COALESCE(metadata->>'integration_type', '') = 'armis'
             AND identifier_value LIKE 'armis:%'
           """) == expected_devices

    assert {:ok, candidates} = ArmisNorthboundRunner.load_candidates(source)
    assert length(candidates) == expected_devices
    assert MapSet.new(candidates, & &1.armis_device_id) == expected_id_set(expected_devices)

    sweep_group = create_sweep_group!(actor)

    latest_updates = Enum.flat_map(latest_pages, & &1["updates"])

    ingest_sweep!({sweep_group, latest_updates})

    assert scalar!(
             "SELECT COUNT(*) FROM platform.ocsf_devices WHERE deleted_at IS NULL AND is_available = true"
           ) ==
             expected_devices

    Req.delete!(endpoint <> "/debug/armis/northbound/updates")

    job = %Oban.Job{
      id: 4_707_001,
      args: %{"integration_source_id" => source.id, "manual" => true}
    }

    assert :ok = ArmisNorthboundRunWorker.perform(job)

    capture = Req.get!(endpoint <> "/debug/armis/northbound/updates").body
    assert capture["success"]
    assert capture["data"]["total"] == expected_devices
    assert capture["data"]["updated"] == expected_devices
    assert capture["data"]["missing"] == 0

    captured_device_ids =
      capture["data"]["results"]
      |> Enum.map(& &1["device_id"])
      |> Enum.sort()

    expected_sorted_ids = expected_devices |> expected_id_set() |> Enum.sort()
    assert length(captured_device_ids) == expected_devices
    assert captured_device_ids == expected_sorted_ids

    assert {:ok, finished_source} = IntegrationSource.get_by_id(source.id, actor: actor)
    assert finished_source.northbound_status == :success
    assert finished_source.northbound_last_device_count == expected_devices
    assert finished_source.northbound_last_updated_count == expected_devices
    assert finished_source.northbound_last_skipped_count == 0

    assert {:ok, run} = IntegrationUpdateRun.get_by_oban_job_id(4_707_001, actor: actor)
    assert run.status == :success
    assert run.device_count == expected_devices
    assert run.updated_count == expected_devices
    assert run.skipped_count == 0
    assert run.error_count == 0
    assert run.collection_id == latest_collection_id
    assert run.reconciliation_status == :reconciled
    assert run.distinct_source_ids == run.eligible_count + run.withheld_count
    assert run.eligible_count == run.accepted_count + run.failed_count + run.unattempted_count

    ledger_rows = run_target_rows!(run.id)
    assert length(ledger_rows) == run.distinct_source_ids
    assert Enum.all?(ledger_rows, &(&1.collection_id == latest_collection_id))

    {accepted_rows, other_rows} =
      Enum.split_with(ledger_rows, &(&1.eligibility == "eligible" and &1.outcome == "accepted"))

    assert other_rows == []
    assert length(accepted_rows) == run.accepted_count
    assert Enum.all?(accepted_rows, &is_nil(&1.reason))
    assert accepted_rows |> Enum.map(& &1.source_object_id) |> Enum.sort() == captured_device_ids

    identity_conflicts = Map.get(run.metadata, "identity_conflicts", %{})
    categories = Map.get(identity_conflicts, "categories", %{})

    # Only the sync-side review signals, and neither withholds a device. The faker generates
    # each device's MAC history from that device's own seed, so a few MACs land on two devices:
    # the Armis id decides each such device's identity, and the decision stays open for review
    # as a source_authoritative_override. Every MAC an override refused is one of those.
    assert Map.keys(categories) -- ["active_ip_conflict", "source_authoritative_override"] == []

    overrides = open_override_matches!(source.id)
    assert length(overrides) == Map.get(categories, "source_authoritative_override", 0)

    contested = contested_mac_stations(pages)

    unexplained =
      overrides
      |> List.flatten()
      |> Enum.reject(fn {type, value} -> type == "mac" and mac_station(value) in contested end)

    assert unexplained == []

    write_debug_artifact!("clean-run.json", %{
      "source_id" => source.id,
      "device_count" => run.device_count,
      "updated_count" => run.updated_count,
      "skipped_count" => run.skipped_count,
      "error_count" => run.error_count,
      "status" => to_string(run.status),
      "identity_conflicts" => identity_conflicts
    })
  end

  test "scopes identical IDs and withholds only ambiguous conflict categories", %{
    actor: actor,
    endpoint: endpoint,
    source: source
  } do
    source_b = create_source!(actor, endpoint, source.agent_id)

    collection_id =
      ingest_collection!(actor, source.id, [
        {"192.0.2.101", "91001"},
        {"192.0.2.102", "91002"},
        {"192.0.2.103", "91004"},
        {"192.0.2.104", "91005"},
        {"192.0.2.105", "91006"}
      ])

    ingest_collection!(actor, source_b.id, [{"192.0.2.201", "91001"}])

    {:ok, stale_device_page} = Device.get_by_ip("192.0.2.102", false, actor: actor)
    stale_device = single_result(stale_device_page)

    update_device_metadata!(actor, stale_device, %{
      "armis_device_id" => "stale-91002",
      "integration_id" => "stale-91002",
      "integration_type" => "armis",
      "sync_service_id" => source.id
    })

    generic_only =
      create_device!(actor, %{
        uid: "sr:" <> Ecto.UUID.generate(),
        hostname: "armis-generic-only",
        ip: "192.0.2.108",
        is_available: true,
        discovery_sources: ["armis"],
        metadata: %{
          "integration_type" => "armis",
          "integration_id" => "91003",
          "sync_service_id" => source.id
        }
      })

    register_identifier!(actor, generic_only.uid, :integration_id, "91003", %{
      "integration_type" => "armis",
      "sync_service_id" => source.id
    })

    split_generic =
      create_device!(actor, %{
        uid: "sr:" <> Ecto.UUID.generate(),
        hostname: "armis-split-generic",
        ip: "192.0.2.106",
        is_available: false,
        discovery_sources: ["armis"],
        metadata: %{
          "integration_type" => "armis",
          "integration_id" => "91004",
          "sync_service_id" => source.id
        }
      })

    register_identifier!(actor, split_generic.uid, :integration_id, "91004", %{
      "integration_type" => "armis",
      "sync_service_id" => source.id
    })

    duplicate_device =
      create_device!(actor, %{
        uid: "sr:" <> Ecto.UUID.generate(),
        hostname: "armis-duplicate-typed",
        ip: "192.0.2.107",
        is_available: true,
        discovery_sources: ["armis"],
        metadata: %{
          "integration_type" => "armis",
          "armis_device_id" => "91005",
          "sync_service_id" => source.id
        }
      })

    Repo.query!("DROP INDEX platform.device_identifiers_unique_identifier_index")

    register_identifier!(
      actor,
      duplicate_device.uid,
      :armis_device_id,
      "91005",
      %{
        "integration_type" => "armis",
        "sync_service_id" => source.id
      },
      "default:armis:#{source.id}"
    )

    {:ok, multiple_id_device_page} = Device.get_by_ip("192.0.2.105", false, actor: actor)
    multiple_id_device = single_result(multiple_id_device_page)

    register_identifier!(
      actor,
      multiple_id_device.uid,
      :armis_device_id,
      "91006-other",
      %{
        "integration_type" => "armis",
        "sync_service_id" => source.id
      },
      "default:armis:#{source.id}"
    )

    assert %{audited_count: audited_count} = SourceIdentityDrift.audit_and_persist()
    assert audited_count >= 5

    report = SourceIdentityDrift.source_conflict_report(source)
    assert report["categories"]["metadata_identifier_disagreement"] >= 1
    assert report["categories"]["split_typed_generic_identifier"] >= 1
    assert report["categories"]["multiple_typed_ids_per_device"] >= 1
    assert report["categories"]["typed_id_on_multiple_devices"] >= 1
    assert report["skipped_count"] >= 3

    assert {:ok, candidates} = ArmisNorthboundRunner.load_candidates(source)

    assert MapSet.new(candidates, & &1.armis_device_id) ==
             MapSet.new(["91001", "91005"])

    assert {:ok, source_b_candidates} = ArmisNorthboundRunner.load_candidates(source_b)
    assert MapSet.new(source_b_candidates, & &1.armis_device_id) == MapSet.new(["91001"])

    # A northbound run reads its source's activated collection, not the candidate query above.
    # Each id the collection reported is classified once, against the record that holds it
    # now. The records created above outside a sync run belong to no collection, so the run
    # never considers them, and 91004's typed owner stays eligible beside its generic bridge.
    assert {:ok, population} = ArmisNorthboundPopulation.load(source)
    assert eligible_ids(population) == MapSet.new(["91001", "91004", "91005"])

    assert withheld_reasons(population) == %{
             "91002" => "metadata_identifier_disagreement",
             "91006" => "multiple_typed_ids_per_device"
           }

    legacy_records = MapSet.new([generic_only.uid, split_generic.uid, duplicate_device.uid])
    assert population.candidates |> MapSet.new(& &1.device_id) |> MapSet.disjoint?(legacy_records)

    # The other source's 91001 is its own device.
    assert {:ok, source_b_population} = ArmisNorthboundPopulation.load(source_b)
    assert eligible_ids(source_b_population) == MapSet.new(["91001"])
    assert source_b_population.withheld == []
    assert [%{device_id: source_b_device}] = source_b_population.candidates
    refute source_b_device == candidate_device(population, "91001")

    repair =
      SourceIdentityDrift.repair_armis(apply: true, source_id: source.id, actor: "armis-e2e")

    assert repair.summary["applied_repair_count"] >= 1

    assert {:ok, repaired_candidates} = ArmisNorthboundRunner.load_candidates(source)
    assert Enum.any?(repaired_candidates, &(&1.armis_device_id == "91002"))
    refute Enum.any?(repaired_candidates, &(&1.armis_device_id == "91004"))
    refute Enum.any?(repaired_candidates, &(&1.armis_device_id == "91006"))

    # The repair makes 91002 eligible; the device holding two typed ids stays withheld.
    assert {:ok, repaired_population} = ArmisNorthboundPopulation.load(source)

    assert eligible_ids(repaired_population) ==
             MapSet.new(["91001", "91002", "91004", "91005"])

    assert withheld_reasons(repaired_population) == %{
             "91006" => "multiple_typed_ids_per_device"
           }

    test_pid = self()

    assert {:ok, %{run: run, result: result}} =
             ArmisNorthboundRunner.run_for_source(source,
               actor: actor,
               execute_batches: fn _source, candidates, _opts ->
                 send(test_pid, {:northbound_ids, Enum.map(candidates, & &1.armis_device_id)})

                 {:ok,
                  %{
                    device_count: length(candidates),
                    updated_count: length(candidates),
                    skipped_count: 0,
                    error_count: 0,
                    batch_count: 1,
                    errors: []
                  }}
               end
             )

    # One update for each eligible id, and none for a withheld one.
    assert_received {:northbound_ids, sent_ids}
    assert length(sent_ids) == repaired_population.eligible_count
    assert MapSet.new(sent_ids) == eligible_ids(repaired_population)

    assert result.updated_count == repaired_population.eligible_count
    assert result.skipped_count == repaired_population.withheld_count
    assert result.withheld_reason_counts == %{"multiple_typed_ids_per_device" => 1}
    assert result.error_count == 0
    assert result.device_count == result.updated_count + result.skipped_count
    assert repaired_population.snapshot.collection_id == collection_id
    assert run.collection_id == collection_id
    assert run.distinct_source_ids == run.eligible_count + run.withheld_count
    assert run.eligible_count == run.accepted_count + run.failed_count + run.unattempted_count

    ledger_rows = run_target_rows!(run.id)
    assert length(ledger_rows) == run.distinct_source_ids
    assert Enum.all?(ledger_rows, &(&1.collection_id == collection_id))

    expected_accepted_ids = Enum.sort(sent_ids)
    expected_withheld = withheld_reasons(repaired_population)

    accepted_rows =
      Enum.filter(ledger_rows, &(&1.eligibility == "eligible" and &1.outcome == "accepted"))

    withheld_rows =
      Enum.filter(ledger_rows, &(&1.eligibility == "withheld" and &1.outcome == "withheld"))

    assert length(accepted_rows) + length(withheld_rows) == length(ledger_rows)
    assert Enum.all?(accepted_rows, &is_nil(&1.reason))

    assert accepted_rows |> Enum.map(& &1.source_object_id) |> Enum.sort() ==
             expected_accepted_ids

    assert Map.new(withheld_rows, &{&1.source_object_id, &1.reason}) == expected_withheld

    assert MapSet.disjoint?(
             MapSet.new(expected_accepted_ids),
             MapSet.new(Map.keys(expected_withheld))
           )

    write_debug_artifact!("identity-conflict-matrix.json", %{
      "source_id" => source.id,
      "audit" => report,
      "repair" => repair.summary,
      "candidate_count_after_repair" => length(repaired_candidates),
      "updated_count" => result.updated_count,
      "skipped_count" => result.skipped_count,
      "error_count" => result.error_count,
      "withheld_reason_counts" => result.withheld_reason_counts
    })
  end

  test "blocks a transitive three-device Armis component and preserves all three eligible IDs", %{
    actor: actor,
    source: source
  } do
    ingest_collection!(actor, source.id, [
      {"192.0.2.211", "92001"},
      {"192.0.2.212", "92002"},
      {"192.0.2.213", "92003"}
    ])

    device_uids = typed_device_map!()
    d1 = Map.fetch!(device_uids, "92001")
    d2 = Map.fetch!(device_uids, "92002")
    d3 = Map.fetch!(device_uids, "92003")
    component_uids = Enum.sort([d1, d2, d3])

    assert length(Enum.uniq(component_uids)) == 3

    # Connect D1--D2 and D2--D3 with two universal/local MAC sibling pairs (no direct D1--D3
    # edge) while keeping the unique identifier index intact.
    register_identifier!(actor, d1, :mac, "00005E005311", %{})
    register_identifier!(actor, d2, :mac, "02005E005311", %{})
    register_identifier!(actor, d2, :mac, "00005E005312", %{})
    register_identifier!(actor, d3, :mac, "02005E005312", %{})

    reconciler = SystemActor.system(:identity_reconciliation)
    assert {:ok, stats} = IdentityReconciler.reconcile_duplicates(actor: reconciler)
    assert stats.merges == 0
    assert stats.errors == 0
    assert stats.blocked_components >= 1

    assert scalar!(
             """
             SELECT COUNT(*)
             FROM platform.merge_audit
             WHERE from_device_id = ANY($1) OR to_device_id = ANY($1)
             """,
             [component_uids]
           ) == 0

    assert typed_device_map!() == %{"92001" => d1, "92002" => d2, "92003" => d3}

    block_rows =
      Repo.query!(
        """
        SELECT decision_kind, reason, device_uids, evidence
        FROM platform.identity_decisions
        WHERE decision_kind = 'component_block'
          AND reason = 'ambiguous_transitive_component'
          AND device_uids = $1
        """,
        [component_uids]
      ).rows

    assert [["component_block", "ambiguous_transitive_component", ^component_uids, evidence]] =
             block_rows

    assert evidence["component_size"] == 3

    assert {:ok, population} = ArmisNorthboundPopulation.load(source)
    assert population.withheld == []
    assert eligible_ids(population) == MapSet.new(["92001", "92002", "92003"])

    assert Map.new(population.eligible, &{&1.source_object_id, &1.canonical_device_uid}) == %{
             "92001" => d1,
             "92002" => d2,
             "92003" => d3
           }
  end

  test "deduplicates overlapping query occurrences into one ledger row per Armis ID", %{
    actor: actor,
    source: source
  } do
    collection_id =
      ingest_collection!(
        actor,
        source.id,
        [
          {"192.0.2.221", "93001"},
          {"192.0.2.222", "93002"},
          {"192.0.2.223", "93003"}
        ],
        ["93001", "93002"]
      )

    expected_ids = ["93001", "93002", "93003"]

    assert {:ok, population} = ArmisNorthboundPopulation.load(source)
    assert population.snapshot.collection_id == collection_id
    assert population.accounting.valid_occurrences == 5
    assert population.accounting.duplicate_occurrences == 2
    assert population.accounting.distinct_source_ids == 3
    assert population.withheld == []
    assert population.eligible |> Enum.map(& &1.source_object_id) |> Enum.sort() == expected_ids

    test_pid = self()

    assert {:ok, %{run: run}} =
             ArmisNorthboundRunner.run_for_source(source,
               actor: actor,
               execute_batches: fn _source, candidates, _opts ->
                 send(test_pid, {:northbound_ids, Enum.map(candidates, & &1.armis_device_id)})

                 {:ok,
                  %{
                    device_count: length(candidates),
                    updated_count: length(candidates),
                    skipped_count: 0,
                    error_count: 0,
                    batch_count: 1,
                    errors: []
                  }}
               end
             )

    assert_received {:northbound_ids, sent_ids}
    assert Enum.sort(sent_ids) == expected_ids

    assert run.collection_id == collection_id
    assert run.valid_occurrences == 5
    assert run.duplicate_occurrences == 2
    assert run.distinct_source_ids == 3
    assert run.eligible_count == 3
    assert run.accepted_count == 3
    assert run.reconciliation_status == :reconciled

    ledger_rows = run_target_rows!(run.id)
    assert Enum.map(ledger_rows, & &1.source_object_id) == expected_ids

    assert Enum.all?(ledger_rows, fn row ->
             row.collection_id == collection_id and row.eligibility == "eligible" and
               row.outcome == "accepted" and is_nil(row.reason)
           end)
  end

  # Design D11 and task 14.11, end to end. The faker re-keys nothing, so the test re-keys a
  # slice of the fixture's run-0 devices itself. Each of seven devices is the predecessor of a
  # scenario: in three later collections its id is gone, and a successor under a new id reports
  # its MAC and, by scenario, its hostname and first-seen time. The remediation retires the
  # stale ids, merges the corroborated successions, sends the others to review and leaves the
  # orphan marked; a second pass over the settled state changes nothing.
  @rekey_devices 100
  # A documentation MAC and address the fixture does not report, for the successors that must
  # not share the predecessor's.
  @rekey_mac "00:00:5e:00:53:01"
  @rekey_ip "198.51.100.5"

  @tag timeout: 1_800_000
  test "retires re-keyed ids and merges only corroborated successions", %{
    actor: actor,
    fixture: fixture,
    source: source
  } do
    put_cleanup_settings!(actor)
    pages = fixture_pages!(fixture)
    rekey_mac = Mac.normalize_mac(@rekey_mac)

    refute Enum.any?(Enum.flat_map(pages, & &1["updates"]), fn update ->
             update["ip"] == @rekey_ip or rekey_mac in update_macs(update)
           end)

    now = DateTime.truncate(DateTime.utc_now(), :second)
    devices = rekey_devices(pages, source.id, now)
    [p1, p2, p3, p4, p5, p6, p7] = picks = rekey_picks!(devices, pages)
    first_seen = &seen(&1, "first_seen_time", 0)

    scenarios = [
      # Class 2: the MAC, the hostname and the same first-seen time.
      %{predecessor: p1, outcome: :merged, successors: [rekeyed(p1, source.id, first_seen.(p1))]},
      # Class 3: the MAC, and the same first-seen time under another hostname.
      %{
        predecessor: p2,
        outcome: :merged,
        successors: [rekeyed(p2, source.id, first_seen.(p2), renamed: true)]
      },
      # The MAC alone.
      %{
        predecessor: p3,
        outcome: "mac_only",
        successors: [rekeyed(p3, source.id, seen(p3, "last_seen_time", 3_600), renamed: true)]
      },
      # The MAC and the hostname without first-seen agreement: a hostname never corroborates.
      %{
        predecessor: p4,
        outcome: "overlapping_hostname",
        successors: [rekeyed(p4, source.id, seen(p4, "last_seen_time", -86_400))]
      },
      # Two successors report the MAC.
      %{
        predecessor: p5,
        outcome: "shared_mac",
        successors: [
          rekeyed(p5, source.id, seen(p5, "last_seen_time", 7_200), renamed: true),
          rekeyed(p5, source.id, seen(p5, "last_seen_time", 10_800),
            offset: 2_000_000,
            renamed: true,
            ip: @rekey_ip
          )
        ]
      },
      # The hostname and the first-seen time under another MAC.
      %{
        predecessor: p6,
        outcome: "corroborated_without_mac",
        successors: [rekeyed(p6, source.id, first_seen.(p6), mac: @rekey_mac)]
      },
      # No successor.
      %{predecessor: p7, outcome: :retired, successors: []}
    ]

    old_ids = Enum.map(picks, &armis_id/1)
    successors = Enum.flat_map(scenarios, & &1.successors)
    later = Enum.reject(devices, &(armis_id(&1) in old_ids)) ++ successors

    ingest_run!(devices, source.id, days_ago(now, 4))

    predecessors = typed_device_map!()
    assert map_size(predecessors) == @rekey_devices
    assert live_devices!() == @rekey_devices
    uid = &Map.fetch!(predecessors, armis_id(&1))

    # A record's created_time has whole seconds, and the record created first survives a
    # succession merge: the successors are created in a later second than their predecessors.
    Process.sleep(1_100)

    for days <- [3, 2, 1], do: ingest_run!(later, source.id, days_ago(now, days))

    # Each successor is on a record of its own, apart from its predecessor's.
    records = typed_device_map!()
    successor_uid = &Map.fetch!(records, armis_id(&1))
    successor_uids = Enum.map(successors, successor_uid)
    assert live_devices!() == @rekey_devices + length(successors)
    assert length(Enum.uniq(successor_uids)) == length(successors)
    refute Enum.any?(successor_uids, &(&1 in Map.values(predecessors)))

    # An identifier's last_seen is the clock time of its ingest. The collections stand for four
    # days, so the stale ids are dated to the first of them.
    assert %{num_rows: 7} =
             Repo.query!(
               """
               UPDATE platform.device_identifiers
               SET last_seen = timezone('utc', now()) - interval '4 days'
               WHERE identifier_type = 'armis_device_id' AND identifier_value = ANY($1)
               """,
               [old_ids]
             )

    # Each activation enqueued the instance's retirement pass; one job stands for them all.
    worker = Oban.Worker.to_string(SourceRetirementWorker)
    assert [job] = Repo.all(from(job in Oban.Job, where: job.worker == ^worker))
    assert job.args["source_instance"] == to_string(source.id)

    assert {:ok, %{reports: %{"source-id-retire" => retire}}} =
             DireRemediation.run(steps: ["source-id-retire"], actor: actor)

    assert %{
             would_retire_ids: 7,
             would_retire_records: 7,
             class_1_records: 0,
             would_leave_retired_only: 7,
             guard_would_refuse: 0,
             class_5_records: 0
           } = retire

    assert Enum.sort(Enum.map(retire.retire_sample, & &1.value)) == Enum.sort(old_ids)

    assert :ok = SourceRetirementWorker.perform(%Oban.Job{args: job.args})

    assert Map.new(
             rows!("""
             SELECT identifier_value, device_id
             FROM platform.device_identifier_archive
             WHERE identifier_type = 'armis_device_id' AND archive_reason = 'source_absent'
             """),
             &List.to_tuple/1
           ) == Map.new(picks, &{armis_id(&1), uid.(&1)})

    assert retired_marks!() == Enum.sort(Enum.map(picks, uid))
    assert Map.take(typed_device_map!(), old_ids) == %{}

    assert {:ok, %{reports: %{"source-succession" => succession}}} =
             DireRemediation.run(steps: ["source-succession"], actor: actor)

    assert %{
             class_2_pairs: 1,
             class_3_pairs: 1,
             class_4_reviews: 3,
             class_6_reviews: 1,
             class_8_groups: 0
           } = succession

    assert succession.review_reasons == %{
             mac_only: 1,
             overlapping_hostname: 1,
             shared_mac: 1,
             corroborated_without_mac: 1
           }

    reconciler = SystemActor.system(:identity_reconciliation)
    assert {:ok, stats} = IdentityReconciler.reconcile_duplicates(actor: reconciler)
    assert %{merges: 0, errors: 0, succession_merges: 2, succession_reviews: 4} = stats

    merged = Enum.filter(scenarios, &(&1.outcome == :merged))

    assert rows!("SELECT from_device_id, to_device_id, reason FROM platform.merge_audit") ==
             Enum.sort(
               for %{predecessor: p, successors: [s]} <- merged,
                   do: [successor_uid.(s), uid.(p), "source_succession"]
             )

    assert succession_reviews!() ==
             Enum.sort(
               for %{predecessor: p, successors: s, outcome: reason} <- scenarios,
                   is_binary(reason),
                   do: [reason, Enum.sort([uid.(p) | Enum.map(s, successor_uid)])]
             )

    # The survivor holds the new id and is no longer marked; the successor's record is gone.
    held = typed_device_map!()

    for %{predecessor: p, successors: [s]} <- merged do
      assert Map.fetch!(held, armis_id(s)) == uid.(p)
    end

    assert rows!("SELECT uid FROM platform.ocsf_devices WHERE deleted_reason = 'merged'") ==
             Enum.sort(for %{successors: [s]} <- merged, do: [successor_uid.(s)])

    unmerged = Enum.reject(scenarios, &(&1.outcome == :merged))
    assert retired_marks!() == Enum.sort(Enum.map(unmerged, &uid.(&1.predecessor)))
    assert live_devices!() == @rekey_devices + length(successors) - length(merged)

    assert scalar!("""
           SELECT count(*) FROM platform.ocsf_devices
           WHERE deleted_at IS NULL AND source_retired_at IS NULL
           """) == @rekey_devices

    # A second pass over the settled state: another collection, the retirement pass and the
    # reconciler change nothing.
    settled = settled_state!()
    ingest_run!(later, source.id, now)
    assert :ok = SourceRetirementWorker.perform(%Oban.Job{args: job.args})
    assert {:ok, again} = IdentityReconciler.reconcile_duplicates(actor: reconciler)
    assert %{merges: 0, errors: 0, succession_merges: 0} = again
    assert settled_state!() == settled

    assert {:ok, %{reports: %{"source-id-verify" => verify}}} =
             DireRemediation.run(steps: ["source-id-verify"], actor: actor)

    checks = Map.new(verify.checks, &{&1.check, &1.result})

    assert checks == %{
             "V1" => :pass,
             "V2" => :pass,
             "V3" => :pass,
             "V4" => :pass,
             "V5" => :not_run,
             "V6" => :not_run,
             "V7" => :pass,
             "V8" => :pass
           }

    assert %{merges: 2, joined_present: 0} = Enum.find(verify.checks, &(&1.check == "V8")).details

    write_debug_artifact!("source-rekey.json", %{
      "devices" => @rekey_devices,
      "successors" => length(successors),
      "retire" =>
        Map.take(retire, [
          :would_retire_ids,
          :would_retire_records,
          :class_1_records,
          :would_leave_retired_only,
          :class_5_records
        ]),
      "succession" =>
        Map.take(succession, [
          :class_2_pairs,
          :class_3_pairs,
          :class_4_reviews,
          :class_6_reviews,
          :class_8_groups
        ]),
      "reconcile" => Map.take(stats, [:merges, :errors, :succession_merges, :succession_reviews]),
      "checks" => checks
    })
  end

  defp create_source!(actor, endpoint, agent_id) do
    IntegrationSource
    |> Ash.Changeset.new()
    |> Ash.Changeset.set_argument(:credentials, %{
      secret_key: "armis-e2e-secret",
      page_size: "997"
    })
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "armis-dire-e2e-#{System.unique_integer([:positive])}",
        source_type: :armis,
        endpoint: endpoint,
        agent_id: agent_id,
        northbound_enabled: true,
        custom_fields: ["availability"],
        settings: %{"batch_size" => 137},
        page_size: 997
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
    |> Ash.load!([:credentials_encrypted, :credentials], actor: actor)
    |> keep_legacy_semantics!()
  end

  # This suite exercises legacy sweep/sync `is_available` writers rather than
  # Availability.Resolution's merged `availability_state` column.
  defp keep_legacy_semantics!(source) do
    Repo.query!(
      "UPDATE platform.integration_sources SET northbound_availability_semantics = 'legacy' WHERE id = $1",
      [Ecto.UUID.dump!(source.id)]
    )

    %{source | northbound_availability_semantics: :legacy}
  end

  defp create_connected_agent!(actor) do
    uid = "armis-e2e-agent"

    Agent
    |> Ash.Changeset.for_create(:register_connected, %{uid: uid, name: uid}, actor: actor)
    |> Ash.create!(actor: actor)
  end

  # One sync run of the source that reports each `{ip, armis_id}` in `devices`. The updates are
  # ingested one at a time, and then the run's collection activates with exact accounting, as
  # SyncIngestorQueue activates a run after its final chunk. `duplicate_ids` are ids a second,
  # overlapping query returned again: the driver emits each id once and only counts the repeat
  # in the population block. Returns the run's collection id.
  defp ingest_collection!(_actor, source_id, devices, duplicate_ids \\ []) do
    sync_meta = collection_meta(source_id, length(devices), duplicate_ids)

    updates =
      Enum.map(devices, fn {ip, armis_id} ->
        update = %{
          "ip" => ip,
          "mac" => unique_mac!(armis_id),
          "hostname" => "armis-#{armis_id}",
          "source" => "armis",
          "is_available" => true,
          "metadata" => %{
            "armis_device_id" => armis_id,
            "integration_id" => armis_id,
            "integration_type" => "armis"
          },
          "sync_meta" => sync_meta
        }

        update
      end)

    updates =
      if updates == [],
        do: [%{"_sync_control" => "collection_final", "sync_meta" => sync_meta}],
        else: updates

    :ok = SyncIngestorQueue.ingest_sync_results(Jason.encode!(updates))
    sync_meta["sync_run_id"]
  end

  # The sync_meta of a one-chunk sync run of the source reporting `count` distinct ids, with
  # the exact accounting a collection needs to activate.
  defp collection_meta(source_id, count, duplicate_ids) do
    duplicates = length(duplicate_ids)

    %{
      "sync_service_id" => source_id,
      "sync_run_id" => Ash.UUID.generate(),
      "chunk_index" => 0,
      "total_chunks" => 1,
      "total_devices" => count,
      "is_final" => true,
      "population" => %{
        "raw_rows" => count + duplicates,
        "excluded_rows" => 0,
        "invalid_rows" => 0,
        "valid_occurrences" => count + duplicates,
        "distinct_source_ids" => count,
        "duplicate_occurrences" => duplicates,
        "duplicate_source_id_examples" => duplicate_ids,
        "conflicting_duplicate_ids" => 0
      }
    }
  end

  defp eligible_ids(population), do: MapSet.new(population.eligible, & &1.source_object_id)

  defp withheld_reasons(population),
    do: Map.new(population.withheld, &{&1.source_object_id, &1.reason})

  defp candidate_device(population, armis_id) do
    Enum.find_value(population.candidates, fn candidate ->
      if candidate.armis_device_id == armis_id, do: candidate.device_id
    end)
  end

  defp create_device!(actor, attrs) do
    Device
    |> Ash.Changeset.for_create(:create, attrs, actor: actor)
    |> Ash.create!(actor: actor)
  end

  defp register_identifier!(actor, device_uid, type, value, metadata, partition \\ "default") do
    DeviceIdentifier
    |> Ash.Changeset.for_create(
      :register,
      %{
        device_id: device_uid,
        identifier_type: type,
        identifier_value: value,
        partition: partition,
        confidence: :strong,
        metadata: metadata
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp update_device_metadata!(actor, device, metadata) do
    device
    |> Ash.Changeset.for_update(:update, %{metadata: metadata}, actor: actor)
    |> Ash.update!(actor: actor)
  end

  defp unique_mac!(seed) do
    seed
    |> :erlang.phash2(16_777_215)
    |> Integer.to_string(16)
    |> String.pad_leading(6, "0")
    |> String.graphemes()
    |> Enum.chunk_every(2)
    |> Enum.map_join(":", &Enum.join/1)
    |> then(&("02:" <> &1))
  end

  defp single_result([result]), do: result
  defp single_result(result), do: result

  defp fixture_pages!(path) do
    path
    |> File.stream!(:line, [])
    |> Stream.reject(&(String.trim(&1) == ""))
    |> Enum.map(&Jason.decode!/1)
  end

  defp page_update_count(pages), do: Enum.sum(Enum.map(pages, & &1["count"]))

  defp rebind_page(page, source_id) do
    updates =
      Enum.map(page["updates"], fn update ->
        metadata = Map.fetch!(update, "metadata")
        native_id = Map.fetch!(metadata, "armis_device_id")
        original_source_id = Map.fetch!(update["sync_meta"], "sync_service_id")

        assert metadata["integration_id"] ==
                 IntegrationIdentity.scoped_device_id("armis", original_source_id, native_id)

        integration_id = IntegrationIdentity.scoped_device_id("armis", source_id, native_id)
        sync_meta = Map.put(update["sync_meta"], "sync_service_id", source_id)

        update
        |> Map.put("sync_meta", sync_meta)
        |> Map.put("metadata", Map.put(metadata, "integration_id", integration_id))
      end)

    Map.put(page, "updates", updates)
  end

  defp ingest_sync_pages!(pages) do
    Enum.each(pages, fn page ->
      assert :ok =
               SyncIngestorQueue.ingest_sync_results(Jason.encode!(page["updates"]))
    end)
  end

  defp create_sweep_group!(actor) do
    SweepGroup
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "armis-dire-e2e-sweep-#{System.unique_integer([:positive])}",
        partition: "default",
        agent_id: "armis-e2e-agent",
        enabled: false,
        static_targets: [],
        ports: [443],
        sweep_modes: ["icmp", "tcp"]
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp ingest_sweep!({sweep_group, updates}) do
    execution_id = Ash.UUID.generate()
    hosts = Enum.map(updates, &sweep_host/1)
    chunk_size = 500
    chunks = Enum.chunk_every(hosts, chunk_size)
    total_chunks = max(length(chunks), 1)
    last_sweep = DateTime.to_iso8601(DateTime.utc_now())

    chunks
    |> Enum.with_index()
    |> Enum.each(fn {chunk, chunk_index} ->
      payload = %{
        "execution_id" => execution_id,
        "sweep_group_id" => sweep_group.id,
        "last_sweep" => last_sweep,
        "total_hosts" => length(hosts),
        "hosts" => chunk
      }

      status = %{
        source: "results",
        service_type: "sweep",
        agent_id: "armis-e2e-agent",
        gateway_id: "armis-e2e-gateway",
        partition: "default",
        chunk_index: chunk_index,
        total_chunks: total_chunks,
        is_final: chunk_index == total_chunks - 1,
        message: Jason.encode!(payload)
      }

      assert :ok = ResultIngestor.process_and_publish(status)
    end)
  end

  defp sweep_host(update) do
    %{
      "host" => update["ip"],
      "hostname" => update["hostname"],
      "icmp_status" => %{
        "available" => true,
        "round_trip" => "1ms",
        "packet_loss" => 0
      },
      "port_results" => [
        %{"port" => 443, "available" => true, "response_time" => "2ms"}
      ]
    }
  end

  defp expected_id_set(count), do: MapSet.new(1..count, &to_string/1)

  defp scalar!(sql, params \\ []) do
    %{rows: [[value]]} = Repo.query!(sql, params)
    value
  end

  defp run_target_rows!(run_id) do
    """
    SELECT collection_id, source_object_id, eligibility, outcome, reason
    FROM platform.integration_update_run_targets
    WHERE integration_update_run_id = ($1::text)::uuid
    ORDER BY source_object_id
    """
    |> Repo.query!([to_string(run_id)])
    |> Map.fetch!(:rows)
    |> Enum.map(fn [collection_id, source_object_id, eligibility, outcome, reason] ->
      %{
        collection_id: collection_id,
        source_object_id: source_object_id,
        eligibility: eligibility,
        outcome: outcome,
        reason: reason
      }
    end)
  end

  # The identifiers each open source_authoritative_override row of the source refused, as
  # `{identifier_type, identifier_value}` pairs.
  defp open_override_matches!(source_id) do
    Enum.map(
      Repo.query!(
        """
        SELECT conflicting_identifiers->'matched_identifiers'
        FROM platform.source_identity_conflicts
        WHERE status = 'open'
          AND source_type = 'armis'
          AND source_id = $1
          AND conflict_category = 'source_authoritative_override'
        """,
        [source_id]
      ).rows,
      fn [matches] ->
        Enum.map(matches, &{&1["identifier_type"], &1["identifier_value"]})
      end
    )
  end

  # The MAC stations two or more of the fixture's Armis devices report. A station is a MAC
  # together with its universal/local sibling, which identity resolution also matches on.
  defp contested_mac_stations(pages) do
    pages
    |> Enum.flat_map(& &1["updates"])
    |> Enum.flat_map(fn update ->
      Enum.map(update_macs(update), &{mac_station(&1), update["metadata"]["armis_device_id"]})
    end)
    |> Enum.uniq()
    |> Enum.frequencies_by(&elem(&1, 0))
    |> Enum.filter(fn {_station, devices} -> devices > 1 end)
    |> MapSet.new(&elem(&1, 0))
  end

  defp mac_station(mac), do: Enum.min([Mac.normalize_mac(mac), Mac.hardware_mac_sibling(mac)])

  defp typed_device_map! do
    Map.new(
      Repo.query!("""
      SELECT identifier_value, device_id
      FROM platform.device_identifiers
      WHERE identifier_type = 'armis_device_id'
      """).rows,
      fn [identifier, device_id] -> {identifier, device_id} end
    )
  end

  defp write_debug_artifact!(name, payload) do
    case System.get_env("ARMIS_E2E_ARTIFACT_DIR") do
      dir when is_binary(dir) and dir != "" ->
        path = Path.join(dir, name)

        case File.write(path, Jason.encode!(payload, pretty: true)) do
          :ok ->
            :ok

          {:error, reason} ->
            IO.warn("failed to write Armis/DIRE artifact #{path}: #{inspect(reason)}")
        end

      _ ->
        :ok
    end
  end

  # Retirement on with N = 3 collections and T = 24 hours, a mass guard the re-key does not
  # trip, and the succession pass free to merge.
  defp put_cleanup_settings!(actor) do
    attrs = %{
      source_retirement_enabled: true,
      source_retirement_absent_collections: 3,
      source_retirement_min_absence_hours: 24,
      source_retirement_max_fraction: 0.5,
      source_retirement_guard_override: false,
      source_retired_grace_days: 7,
      max_successions_per_run: 200
    }

    case DeviceCleanupSettings.get_settings(actor: actor) do
      {:ok, %DeviceCleanupSettings{} = settings} ->
        {:ok, _settings} = DeviceCleanupSettings.update_settings(settings, attrs, actor: actor)

      _missing ->
        {:ok, _settings} = DeviceCleanupSettings.create_settings(attrs, actor: actor)
    end
  end

  # The first @rekey_devices updates of the fixture's run 0 by id, rebound to the source. Their
  # first- and last-seen times are a minute apart, so no two devices share either.
  defp rekey_devices(pages, source_id, now) do
    devices =
      pages
      |> Enum.filter(&(&1["run"] == 0))
      |> Enum.flat_map(&rebind_page(&1, source_id)["updates"])
      |> Enum.uniq_by(&armis_id/1)
      |> Enum.sort_by(&String.to_integer(armis_id(&1)))
      |> Enum.take(@rekey_devices)
      |> Enum.with_index(fn update, index ->
        Map.merge(update, %{
          "first_seen_time" => iso(DateTime.shift(days_ago(now, 60), minute: index)),
          "last_seen_time" => iso(DateTime.shift(days_ago(now, 5), minute: index))
        })
      end)

    assert length(devices) == @rekey_devices

    hostnames = Enum.map(devices, &SourceCorroboration.normalize_hostname(&1["hostname"]))
    assert length(Enum.uniq(hostnames)) == @rekey_devices
    devices
  end

  # Seven devices to re-key, each reporting a hostname and one hardware MAC that no other
  # fixture device reports.
  defp rekey_picks!(devices, pages) do
    contested = contested_mac_stations(pages)

    picks =
      devices
      |> Enum.filter(fn update ->
        macs = update_macs(update)

        match?([_], macs) and MapSet.size(SourceCorroboration.hardware_macs(macs)) == 1 and
          not MapSet.member?(contested, mac_station(hd(macs))) and
          SourceCorroboration.normalize_hostname(update["hostname"]) != nil
      end)
      |> Enum.take(7)

    assert length(picks) == 7
    picks
  end

  defp update_macs(update) do
    Enum.uniq(
      Mac.normalize_mac_list(update["mac"]) ++
        Mac.normalize_mac_list(update["metadata"]["mac_addresses"])
    )
  end

  defp armis_id(update), do: update["metadata"]["armis_device_id"]

  # A successor of `update` under an id `:offset` (1,000,000 unless given) higher, first seen at
  # `first_seen` and last seen an hour after that or the predecessor's last-seen time, whichever
  # is later. `renamed: true` gives it a hostname of its own, `mac:` and `ip:` a MAC and an
  # address of their own.
  defp rekeyed(update, source_id, first_seen, opts \\ []) do
    {offset, opts} = Keyword.pop(opts, :offset, 1_000_000)
    id = to_string(String.to_integer(armis_id(update)) + offset)
    last_seen = Enum.max([first_seen, seen(update, "last_seen_time", 0)], DateTime)

    metadata =
      Map.merge(update["metadata"], %{
        "armis_device_id" => id,
        "source_device_id" => id,
        "integration_id" => IntegrationIdentity.scoped_device_id("armis", source_id, id)
      })

    successor =
      Map.merge(update, %{
        "metadata" => metadata,
        "first_seen_time" => iso(first_seen),
        "last_seen_time" => iso(DateTime.shift(last_seen, hour: 1))
      })

    Enum.reduce(opts, successor, fn
      {:renamed, true}, successor ->
        Map.put(successor, "hostname", "rekeyed-#{id}")

      {:mac, mac}, successor ->
        successor
        |> Map.put("mac", mac)
        |> put_in(["metadata", "mac_addresses"], Mac.normalize_mac(mac))

      {:ip, ip}, successor ->
        Map.merge(successor, %{"ip" => ip, "device_id" => "#{successor["partition"]}:#{ip}"})
    end)
  end

  defp seen(update, key, seconds) do
    {:ok, at, 0} = DateTime.from_iso8601(Map.fetch!(update, key))
    DateTime.shift(at, second: seconds)
  end

  defp days_ago(now, days), do: DateTime.shift(now, day: -days)

  defp iso(at), do: DateTime.to_iso8601(at)

  # One sync run of the source reporting `updates`, observed at `at`, in a single chunk.
  defp ingest_run!(updates, source_id, at) do
    sync_meta = collection_meta(source_id, length(updates), [])

    ingest_sync_pages!([
      %{
        "updates" =>
          Enum.map(updates, &Map.merge(&1, %{"sync_meta" => sync_meta, "timestamp" => iso(at)}))
      }
    ])
  end

  defp live_devices! do
    scalar!("SELECT count(*) FROM platform.ocsf_devices WHERE deleted_at IS NULL")
  end

  defp retired_marks! do
    "SELECT uid FROM platform.ocsf_devices WHERE source_retired_at IS NOT NULL"
    |> rows!()
    |> Enum.map(&hd/1)
  end

  defp succession_reviews! do
    """
    SELECT reason, device_uids FROM platform.identity_decisions
    WHERE decision_kind = 'succession_review'
    """
    |> rows!()
    |> Enum.map(fn [reason, uids] -> [reason, Enum.sort(uids)] end)
    |> Enum.sort()
  end

  # The records, identifiers, archive, merges and reviews a second pass must leave as they are.
  defp settled_state! do
    %{
      records:
        rows!("""
        SELECT uid, deleted_at IS NOT NULL, deleted_reason, source_retired_at IS NOT NULL
        FROM platform.ocsf_devices
        """),
      held:
        rows!("""
        SELECT identifier_value, device_id FROM platform.device_identifiers
        WHERE identifier_type = 'armis_device_id'
        """),
      archived:
        rows!("""
        SELECT identifier_type, identifier_value, device_id, archive_reason
        FROM platform.device_identifier_archive
        """),
      merges: rows!("SELECT from_device_id, to_device_id, reason FROM platform.merge_audit"),
      reviews: succession_reviews!()
    }
  end

  defp rows!(sql), do: sql |> Repo.query!() |> Map.fetch!(:rows) |> Enum.sort()

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_core, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_core, key, value)
end

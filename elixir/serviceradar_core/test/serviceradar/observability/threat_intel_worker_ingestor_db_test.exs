defmodule ServiceRadar.Observability.ThreatIntelWorkerIngestorDBTest do
  use ServiceRadar.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Observability.NetflowSecurityRefreshWorker
  alias ServiceRadar.Observability.NetflowSettings
  alias ServiceRadar.Observability.ThreatIntel.Page
  alias ServiceRadar.Observability.ThreatIntelPluginIngestor
  alias ServiceRadar.Observability.ThreatIntelRetrohuntWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @cursor_plugin_id "alienvault-otx-cursor-test"

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    reset_threat_intel_tables()
    :ok
  end

  test "plugin ingest upserts OTX indicators and preserves unsupported counts" do
    actor = SystemActor.system(:otx_plugin_ingestor_db_test)
    observed_at = ~U[2026-04-28 00:00:00Z]

    payload = %{
      "status" => "ok",
      "summary" => "OTX pulses imported",
      "threat_intel" => %{
        "provider" => "alienvault_otx",
        "source" => "alienvault_otx",
        "collection_id" => "otx:pulses:subscribed",
        "counts" => %{
          "objects" => 1,
          "indicators" => 1,
          "skipped" => 2,
          "skipped_by_type" => %{"domain" => 1, "url" => 1},
          "total" => 3
        },
        "indicators" => [
          %{
            "indicator" => "192.0.2.45",
            "label" => "Known C2",
            "severity_id" => 4,
            "confidence" => 88,
            "source_object_id" => "pulse-otx-1",
            "source_context" => "otx-user"
          },
          %{"indicator" => "example.invalid", "type" => "domain"},
          %{"indicator" => "https://example.invalid/path", "type" => "url"}
        ]
      }
    }

    status = %{"plugin_id" => "alienvault-otx-threat-intel", "agent_id" => "edge-1"}

    :ok =
      ThreatIntelPluginIngestor.ingest(payload, status, actor: actor, observed_at: observed_at)

    :ok =
      ThreatIntelPluginIngestor.ingest(payload, status, actor: actor, observed_at: observed_at)

    assert [[1]] =
             query!(
               "SELECT COUNT(*)::int FROM platform.threat_intel_indicators WHERE source = $1",
               ["alienvault_otx"]
             ).rows

    assert [[1]] =
             query!(
               "SELECT COUNT(*)::int FROM platform.threat_intel_source_objects WHERE source = $1",
               ["alienvault_otx"]
             ).rows

    assert [[2, %{"skipped_by_type" => %{"domain" => 1, "url" => 1}}]] =
             query!(
               """
               SELECT skipped_count, metadata
               FROM platform.threat_intel_sync_statuses
               WHERE source = $1 AND collection_id = $2
               """,
               ["alienvault_otx", "otx:pulses:subscribed"]
             ).rows
  end

  test "plugin ingest persists every valid row beyond the legacy 5000 row cap" do
    actor = SystemActor.system(:otx_plugin_uncapped_db_test)
    observed_at = ~U[2026-04-28 00:00:00Z]

    indicators =
      Enum.map(0..5_000, fn suffix ->
        %{"indicator" => "2001:db8::#{Integer.to_string(suffix, 16)}"}
      end)

    page = %Page{
      provider: "alienvault_otx",
      source: "alienvault_otx",
      collection_id: "otx:uncapped-regression",
      cursor: %{"complete" => "true", "start_page" => "1"},
      counts: %{"indicators" => length(indicators), "skipped" => 0},
      indicators: indicators
    }

    assert :ok =
             ThreatIntelPluginIngestor.ingest_page(
               page,
               %{"status" => "ok", "summary" => "large OTX page imported"},
               %{"plugin_id" => "alienvault-otx-threat-intel", "agent_id" => "edge-1"},
               actor: actor,
               observed_at: observed_at
             )

    assert [[5_001]] =
             query!(
               "SELECT COUNT(*)::int FROM platform.threat_intel_indicators WHERE source = $1",
               ["alienvault_otx"]
             ).rows
  end

  test "edge plugin ingest persists cursor from assignment id in status labels" do
    actor = SystemActor.system(:otx_plugin_cursor_test)
    observed_at = ~U[2026-04-28 00:00:00Z]
    assignment_id = seed_plugin_assignment(%{"page" => 20, "limit" => 100})

    page = %Page{
      provider: "alienvault_otx",
      source: "alienvault_otx",
      collection_id: "otx:export",
      cursor: %{
        "start_page" => "20",
        "next" => "https://otx.alienvault.com/api/v1/indicators/export?limit=100&page=25",
        "next_page" => "25",
        "complete" => "false"
      },
      counts: %{"total" => 494_254, "indicators" => 1, "skipped" => 0},
      indicators: [
        %{
          "indicator" => "192.0.2.46",
          "label" => "OTX cursor regression",
          "source_object_id" => "otx-export-cursor-1"
        }
      ]
    }

    payload = %{"status" => "ok", "summary" => "OTX export page imported"}

    status = %{
      "plugin_id" => @cursor_plugin_id,
      "agent_id" => "edge-1",
      "labels" => %{"assignment_id" => assignment_id}
    }

    :ok =
      ThreatIntelPluginIngestor.ingest_page(page, payload, status,
        actor: actor,
        observed_at: observed_at
      )

    assert [[25, false, "https://otx.alienvault.com/api/v1/indicators/export?limit=100&page=25"]] =
             query!(
               """
               SELECT
                 (params->>'page')::int,
                 (params->>'cursor_complete')::boolean,
                 params->>'cursor_next'
               FROM platform.plugin_assignments
               WHERE id = ($1::text)::uuid
               """,
               [assignment_id]
             ).rows
  end

  test "edge cursor refuses to advance across a failed or missing page" do
    actor = SystemActor.system(:otx_plugin_cursor_gap_test)
    observed_at = ~U[2026-04-28 00:00:00Z]
    assignment_id = seed_plugin_assignment(%{"page" => 20, "limit" => 100})

    page = %Page{
      provider: "alienvault_otx",
      source: "alienvault_otx",
      collection_id: "otx:export",
      cursor: %{
        "start_page" => "21",
        "next_page" => "22",
        "complete" => "false"
      },
      counts: %{"indicators" => 1, "skipped" => 0},
      indicators: [%{"indicator" => "192.0.2.47"}]
    }

    status = %{
      "plugin_id" => @cursor_plugin_id,
      "agent_id" => "edge-1",
      "labels" => %{"assignment_id" => assignment_id}
    }

    assert {:error, {:cursor_gap, 20, 21}} =
             ThreatIntelPluginIngestor.ingest_page(page, %{"status" => "ok"}, status,
               actor: actor,
               observed_at: observed_at
             )

    assert [[20]] =
             query!(
               "SELECT (params->>'page')::int FROM platform.plugin_assignments WHERE id = ($1::text)::uuid",
               [assignment_id]
             ).rows
  end

  # Flows are warehouse-only, so candidate discovery must read StarRocks once
  # the dataset is cut over rather than the CNPG table the deployment may no
  # longer write. The warehouse transport is stubbed; everything downstream of
  # discovery is the real worker against the real cache table.
  test "netflow security refresh caches OTX CIDR matches for flow IPs read from the warehouse" do
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)

    enable_threat_intel_settings()
    seed_indicator("alienvault_otx", "198.51.100.0/24", 5, now)

    cut_flows_over(fn sql ->
      assert sql =~ "serviceradar.ocsf_network_activity"
      refute sql =~ "platform.ocsf_network_activity"

      column = if sql =~ "dst_endpoint_ip", do: "dst_endpoint_ip", else: "src_endpoint_ip"

      {:ok,
       %Postgrex.Result{
         command: :select,
         columns: [column, "total_bytes"],
         rows: [["198.51.100.23", 2048]],
         num_rows: 1,
         connection_id: nil
       }}
    end)

    assert :ok = NetflowSecurityRefreshWorker.perform(%Oban.Job{args: %{}})

    assert [["scheduled", %{"self_scheduled_in" => 86_400}]] =
             query!(
               "SELECT state::text, meta FROM platform.oban_jobs WHERE worker = $1",
               [Oban.Worker.to_string(NetflowSecurityRefreshWorker)]
             ).rows

    assert [[true, 1, 5, ["alienvault_otx"]]] =
             query!(
               """
               SELECT matched, match_count, max_severity, sources
               FROM platform.ip_threat_intel_cache
               WHERE ip = $1
               """,
               ["198.51.100.23"]
             ).rows
  end

  # Without the cutover there is no flow history to retrohunt, and the routing
  # error is surfaced rather than answered from CNPG.
  test "manual OTX retrohunt refuses to run while flows are not cut over" do
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)

    seed_indicator("alienvault_otx", "203.0.113.0/24", 4, now)

    args = %{
      "source" => "alienvault_otx",
      "window_seconds" => 3_600,
      "max_indicators" => 1,
      "max_iocs" => 1,
      "otx_max_indicators" => 1,
      "triggered_by" => "manual-test"
    }

    assert {:error, :starrocks_required} =
             ThreatIntelRetrohuntWorker.perform(%Oban.Job{args: args})

    assert [[0]] =
             query!(
               "SELECT COUNT(*)::int FROM platform.otx_retrohunt_findings WHERE source = $1",
               ["alienvault_otx"]
             ).rows
  end

  # The finding key is (source, indicator, observed_ip, direction, first_seen_at,
  # last_seen_at) and the upsert is DO UPDATE, so re-running a hunt over the same
  # window must refresh one row rather than accumulate duplicates -- an operator
  # can trigger a retrohunt repeatedly, and every one of them replays the whole
  # window. Only the warehouse read is stubbed: the matching statement, the
  # upsert, and the run-state writes are the shipped SQL against CNPG.
  test "a repeated OTX retrohunt upserts its netflow findings instead of duplicating them" do
    limit_batches_to_one_indicator()

    now = DateTime.truncate(DateTime.utc_now(), :microsecond)
    observed_at = DateTime.shift(now, minute: -1)

    indicator_id = seed_indicator("alienvault_otx", "203.0.113.0/24", 4, now)
    _second_indicator_id = seed_indicator("alienvault_otx", "198.51.100.0/24", 3, now)
    seed_sync_status_with_unsupported_count(now, %{"domain" => 2, "url" => 1})

    cut_flows_over(warehouse_aggregates(observed_at))

    assert :ok = ThreatIntelRetrohuntWorker.perform(%Oban.Job{args: retrohunt_args()})
    assert :ok = ThreatIntelRetrohuntWorker.perform(%Oban.Job{args: retrohunt_args()})

    # Two runs, two matches of the same aggregate: one row, still carrying the
    # evidence count the warehouse reported rather than a doubled one.
    assert [[1, ^indicator_id, 2]] =
             query!(
               """
               SELECT COUNT(*)::int, MIN(indicator_id::text), MAX(evidence_count)::int
               FROM platform.otx_retrohunt_findings
               WHERE source = $1 AND observed_ip = ($2::text)::inet
               """,
               ["alienvault_otx", "203.0.113.77"]
             ).rows

    # Both indicators matched, each in its own batch, so the whole window is
    # covered exactly once per run.
    assert [[2]] =
             query!(
               "SELECT COUNT(*)::int FROM platform.otx_retrohunt_findings WHERE source = $1",
               ["alienvault_otx"]
             ).rows
  end

  # One indicator per batch with two indicators seeded, so the run has to take a
  # second batch before it may report itself complete. A cursor that reported
  # `cursor_complete` on the first batch would silently leave indicators
  # unhunted while the run still finished "ok".
  test "an OTX retrohunt walks its indicator cursor to completion across batches" do
    limit_batches_to_one_indicator()

    now = DateTime.truncate(DateTime.utc_now(), :microsecond)

    seed_indicator("alienvault_otx", "203.0.113.0/24", 4, now)
    seed_indicator("alienvault_otx", "198.51.100.0/24", 3, now)
    seed_sync_status_with_unsupported_count(now, %{"domain" => 2, "url" => 1})

    cut_flows_over(warehouse_aggregates(DateTime.shift(now, minute: -1)))

    assert :ok = ThreatIntelRetrohuntWorker.perform(%Oban.Job{args: retrohunt_args()})

    assert [
             [
               "ok",
               2,
               2,
               3,
               %{"batch_size" => 1, "batches_completed" => 2, "cursor_complete" => true}
             ]
           ] =
             query!(
               """
               SELECT
                 status,
                 indicators_evaluated,
                 findings_count,
                 unsupported_count,
                 metadata - 'indicator_cursor' - 'last_batch_indicators' - 'last_batch_findings'
               FROM platform.otx_retrohunt_runs
               WHERE source = $1
               ORDER BY started_at DESC
               LIMIT 1
               """,
               ["alienvault_otx"]
             ).rows
  end

  # Retrohunt used to have no scheduler at all: runs happened only when an
  # operator pressed "Retrohunt now", so a deployment that never pressed it again
  # never hunted again. A configured interval now keeps exactly one run queued.
  test "a configured retrohunt interval queues one scheduled run per interval" do
    delete_retrohunt_jobs()

    set_retrohunt_interval!(nil)
    assert {:ok, :disabled} = ThreatIntelRetrohuntWorker.ensure_scheduled()
    assert retrohunt_jobs() == []

    set_retrohunt_interval!(86_400)

    assert {:ok, %Oban.Job{args: %{"triggered_by" => "scheduled"}} = first} =
             ThreatIntelRetrohuntWorker.ensure_scheduled()

    assert DateTime.diff(first.scheduled_at, DateTime.utc_now(), :second) <= 5
    assert {:ok, :already_scheduled} = ThreatIntelRetrohuntWorker.ensure_scheduled()
    assert length(retrohunt_jobs()) == 1

    # The next run is due one interval after the latest run started.
    delete_retrohunt_jobs()

    query!(
      """
      INSERT INTO platform.otx_retrohunt_runs
        (source, triggered_by, status, window_start, window_end, started_at, inserted_at, updated_at)
      VALUES ('alienvault_otx', 'manual', 'ok', now(), now(), now() - interval '1 hour', now(), now())
      """,
      []
    )

    assert {:ok, %Oban.Job{} = next} = ThreatIntelRetrohuntWorker.ensure_scheduled()
    assert_in_delta DateTime.diff(next.scheduled_at, DateTime.utc_now(), :second), 23 * 3_600, 60
  end

  defp set_retrohunt_interval!(seconds) do
    actor = SystemActor.system(:retrohunt_schedule_test)

    case NetflowSettings.get_settings(actor: actor) do
      {:ok, %NetflowSettings{} = settings} ->
        settings
        |> Ash.Changeset.for_update(:update, %{otx_retrohunt_interval_seconds: seconds})
        |> Ash.update!(actor: actor)

      {:ok, nil} ->
        NetflowSettings
        |> Ash.Changeset.for_create(:create, %{otx_retrohunt_interval_seconds: seconds})
        |> Ash.create!(actor: actor)
    end
  end

  defp retrohunt_jobs do
    worker = Oban.Worker.to_string(ThreatIntelRetrohuntWorker)

    query!(
      """
      SELECT id FROM platform.oban_jobs
      WHERE worker = $1 AND state IN ('available', 'scheduled', 'executing', 'retryable')
      """,
      [worker]
    ).rows
  end

  defp delete_retrohunt_jobs do
    query!("DELETE FROM platform.oban_jobs WHERE worker = $1", [
      Oban.Worker.to_string(ThreatIntelRetrohuntWorker)
    ])
  end

  defp retrohunt_args do
    %{
      "source" => "alienvault_otx",
      "window_seconds" => 3_600,
      "triggered_by" => "manual-test"
    }
  end

  defp limit_batches_to_one_indicator do
    previous = Application.get_env(:serviceradar_core, ThreatIntelRetrohuntWorker)

    Application.put_env(:serviceradar_core, ThreatIntelRetrohuntWorker,
      batch_size: 1,
      max_batches_per_job: 10
    )

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:serviceradar_core, ThreatIntelRetrohuntWorker)
      else
        Application.put_env(:serviceradar_core, ThreatIntelRetrohuntWorker, previous)
      end
    end)
  end

  # The per-(ip, direction) aggregate the warehouse returns for the run window.
  # `203.0.113.77` was seen twice, so its evidence count is the value the upsert
  # has to preserve across runs; the 192.0.2.0/24 sources match no indicator.
  defp warehouse_aggregates(observed_at) do
    fn sql ->
      assert sql =~ "serviceradar.ocsf_network_activity"
      refute sql =~ "platform.ocsf_network_activity"

      {:ok,
       %Postgrex.Result{
         command: :select,
         columns:
           ~w(observed_ip direction first_seen_at last_seen_at evidence_count bytes_total packets_total),
         rows: [
           ["192.0.2.8", "source", observed_at, observed_at, 1, 2048, 8],
           ["192.0.2.9", "source", observed_at, observed_at, 1, 2048, 8],
           ["192.0.2.10", "source", observed_at, observed_at, 1, 2048, 8],
           ["203.0.113.77", "destination", observed_at, observed_at, 2, 4096, 16],
           ["198.51.100.42", "destination", observed_at, observed_at, 1, 2048, 8]
         ],
         num_rows: 5,
         connection_id: nil
       }}
    end
  end

  defp cut_flows_over(mysql) do
    previous = Application.get_env(:serviceradar_core, StarRocks, [])

    Application.put_env(
      :serviceradar_core,
      StarRocks,
      previous |> Keyword.put(:cutover_datasets, [:flows]) |> Keyword.put(:mysql, mysql)
    )

    on_exit(fn -> Application.put_env(:serviceradar_core, StarRocks, previous) end)
  end

  defp reset_threat_intel_tables do
    Enum.each(
      [
        "platform.otx_retrohunt_findings",
        "platform.otx_retrohunt_runs",
        "platform.ip_threat_intel_cache",
        "platform.threat_intel_sync_statuses",
        "platform.threat_intel_source_objects",
        "platform.threat_intel_indicators"
      ],
      fn table -> query!("DELETE FROM #{table}", []) end
    )

    query!(
      """
      UPDATE platform.netflow_settings
      SET threat_intel_enabled = false,
          anomaly_enabled = false,
          port_scan_enabled = false,
          updated_at = now()
      """,
      []
    )

    query!(
      """
      DELETE FROM platform.plugin_assignments
      WHERE plugin_package_id IN (
        SELECT id FROM platform.plugin_packages WHERE plugin_id = $1
      )
      """,
      [@cursor_plugin_id]
    )

    query!("DELETE FROM platform.plugin_packages WHERE plugin_id = $1", [@cursor_plugin_id])
    query!("DELETE FROM platform.plugins WHERE plugin_id = $1", [@cursor_plugin_id])
  end

  defp enable_threat_intel_settings do
    query!(
      """
      UPDATE platform.netflow_settings
      SET threat_intel_enabled = true,
          threat_intel_match_window_seconds = 3600,
          anomaly_enabled = false,
          port_scan_enabled = false,
          updated_at = now()
      """,
      []
    )
  end

  defp seed_indicator(source, cidr, severity, now) do
    %Postgrex.Result{rows: [[id]]} =
      query!(
        """
        INSERT INTO platform.threat_intel_indicators (
          indicator,
          indicator_type,
          source,
          label,
          severity,
          confidence,
          first_seen_at,
          last_seen_at,
          inserted_at,
          updated_at
        )
        VALUES (($1::text)::cidr, 'cidr', $2, 'OTX test indicator', $3, 90, $4, $4, $4, $4)
        RETURNING id::text
        """,
        [cidr, source, severity, now]
      )

    id
  end

  defp seed_sync_status_with_unsupported_count(now, skipped_by_type) do
    query!(
      """
      INSERT INTO platform.threat_intel_sync_statuses (
        provider,
        source,
        collection_id,
        execution_mode,
        last_status,
        last_attempt_at,
        last_success_at,
        skipped_count,
        metadata,
        inserted_at,
        updated_at
      )
      VALUES (
        'alienvault_otx',
        'alienvault_otx',
        'otx:pulses:subscribed',
        'core_worker',
        'ok',
        $1,
        $1,
        3,
        jsonb_build_object('skipped_by_type', ($2::text)::jsonb),
        $1,
        $1
      )
      """,
      [now, Jason.encode!(skipped_by_type)]
    )
  end

  defp seed_plugin_assignment(params) do
    package_id = Ecto.UUID.generate()
    assignment_id = Ecto.UUID.generate()
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)

    query!(
      """
      INSERT INTO platform.plugins (
        plugin_id,
        name,
        description,
        inserted_at,
        updated_at
      )
      VALUES ($1, 'AlienVault OTX cursor test', 'OTX cursor persistence test plugin', $2, $2)
      """,
      [@cursor_plugin_id, now]
    )

    query!(
      """
      INSERT INTO platform.plugin_packages (
        id,
        plugin_id,
        name,
        version,
        description,
        entrypoint,
        runtime,
        outputs,
        manifest,
        config_schema,
        display_contract,
        signature,
        source_type,
        status,
        approved_capabilities,
        approved_permissions,
        approved_resources,
        approved_by,
        approved_at,
        inserted_at,
        updated_at
      )
      VALUES (
        ($1::text)::uuid,
        $2,
        'AlienVault OTX cursor test',
        '0.1.0',
        'OTX cursor persistence test plugin',
        'main.wasm',
        'wasi-preview1',
        'serviceradar.plugin_result.v1',
        '{}'::jsonb,
        '{}'::jsonb,
        '{}'::jsonb,
        '{}'::jsonb,
        'upload',
        'approved',
        '{}',
        '{}'::jsonb,
        '{}'::jsonb,
        'test',
        $3,
        $3,
        $3
      )
      """,
      [package_id, @cursor_plugin_id, now]
    )

    query!(
      """
      INSERT INTO platform.plugin_assignments (
        id,
        agent_uid,
        plugin_package_id,
        plugin_id,
        partition_id,
        source,
        enabled,
        interval_seconds,
        timeout_seconds,
        params,
        permissions_override,
        resources_override,
        inserted_at,
        updated_at
      )
      VALUES (
        ($1::text)::uuid,
        'edge-1',
        ($2::text)::uuid,
        $3,
        'test-partition',
        'manual',
        true,
        21600,
        7200,
        ($4::text)::jsonb,
        '{}'::jsonb,
        '{}'::jsonb,
        $5,
        $5
      )
      """,
      [assignment_id, package_id, @cursor_plugin_id, Jason.encode!(params), now]
    )

    assignment_id
  end

  defp query!(sql, params) do
    SQL.query!(Repo, sql, params, timeout: 120_000)
  end
end

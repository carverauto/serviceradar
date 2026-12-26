defmodule ServiceRadar.EventWriter.Processors.AnomalyEpisodeRegistryDbTest do
  # Regression coverage for the real-Postgres upsert path: the registry's
  # $n::jsonb placeholder makes Postgrex encode the bound value, so passing a
  # pre-encoded binary stored `last_payload` as a JSONB string scalar that Ash
  # could not load as :map (crashing every AnomalyEpisode read). The pure
  # registry test stubs the repo and cannot catch parameter-encoding bugs.
  # Serial: the registry owns VM-wide named ETS tables
  # (`:serviceradar_anomaly_episode_rate_guard` and
  # `:serviceradar_anomaly_episode_tripwire`) and `setup_all` starts core.
  # Under `integration_tests_async` that collides with other cases and the
  # sandbox owner disappears (`DBConnection.OwnershipError` on `Repo.query!`).
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.DeviceCorrelationCache
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
  alias ServiceRadar.EventWriter.Processors.AnomalyEpisodeRegistry
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Observability.AnomalyEpisode
  alias ServiceRadar.Repo

  require Ash.Query

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  test "upsert stores last_payload as a jsonb object that Ash can read back" do
    series = "sysmon:cpu:sr:episode-db-#{System.unique_integer([:positive])}"
    row = anomaly_row(series, "anomaly_open")

    assert [_emitted] = AnomalyEpisodeRegistry.transition_rows([row], Repo)

    %{rows: [[typeof]]} =
      Repo.query!(
        "SELECT jsonb_typeof(last_payload) FROM platform.anomaly_episodes WHERE series_key = $1",
        [series]
      )

    assert typeof == "object"

    episode =
      AnomalyEpisode
      |> Ash.Query.filter(series_key == ^series)
      |> Ash.read_one!(actor: SystemActor.system(:anomaly_episode_registry_db_test))

    assert is_map(episode.last_payload)
    assert episode.last_payload["anomaly"]["series_key"] == series
    assert is_map(episode.last_payload["episode_registry"]["producer_states"])
    assert episode.status == "open"

    # Re-delivery updates in place without corrupting the payload shape.
    assert AnomalyEpisodeRegistry.transition_rows([anomaly_row(series, "anomaly_open")], Repo)

    %{rows: [[typeof_after]]} =
      Repo.query!(
        "SELECT jsonb_typeof(last_payload) FROM platform.anomaly_episodes WHERE series_key = $1",
        [series]
      )

    assert typeof_after == "object"
  end

  test "spike recovery cannot close a concurrent drift and suppressed updates retain evidence" do
    series = "sysmon:cpu:sr:parallel-#{System.unique_integer([:positive])}"
    start = ~U[2025-03-03 03:00:00Z]

    for {source, state, offset} <- [
          {"edge-spike", "anomaly_open", 0},
          {"edge-drift", "anomaly_open", 1},
          {"edge-drift", "anomaly_update", 2},
          {"edge-spike", "anomaly_clear", 3}
        ] do
      row =
        anomaly_row(series, state,
          verdict_source: source,
          agent_id: "sensor",
          at: DateTime.shift(start, second: offset)
        )

      AnomalyEpisodeRegistry.transition_rows([row], Repo)
    end

    assert %{
             rows: [
               ["drift", "open", ["open", "update"]],
               ["spike", "cleared", ["open", "clear"]]
             ]
           } =
             Repo.query!(
               """
               SELECT e.detector, e.status, array_agg(t.transition ORDER BY t.observed_at)
               FROM platform.anomaly_episodes e JOIN platform.anomaly_transitions t USING (episode_uid)
               WHERE e.series_key = $1 GROUP BY e.detector, e.status ORDER BY e.detector
               """,
               [series]
             )
  end

  test "a folded producer clear preserves another producer's open episode state" do
    series = "sysmon:cpu:sr:episode-fold-#{System.unique_integer([:positive])}"

    assert AnomalyEpisodeRegistry.transition_rows(
             [anomaly_row(series, "anomaly_open", agent_id: "agent-a", severity_id: 4)],
             Repo
           )

    assert AnomalyEpisodeRegistry.transition_rows(
             [anomaly_row(series, "anomaly_open", agent_id: "agent-b", severity_id: 3)],
             Repo
           )

    assert AnomalyEpisodeRegistry.transition_rows(
             [
               anomaly_row(series, "anomaly_clear",
                 agent_id: "agent-a",
                 severity_id: 2,
                 verdict_source: "edge-drift"
               )
             ],
             Repo
           )

    %{rows: [[status, severity_id, detector, payload]]} =
      Repo.query!(
        """
        SELECT status, severity_id, detector, last_payload
        FROM platform.anomaly_episodes
        WHERE series_key = $1
        """,
        [series]
      )

    assert status == "open"
    assert severity_id == 3
    assert detector == "drift"

    assert get_in(payload, ["episode_registry", "producer_states", "agent-a", "status"]) ==
             "cleared"

    assert get_in(payload, ["episode_registry", "producer_states", "agent-b", "status"]) == "open"
  end

  test "an exact flap reopen folds into an already-open producer episode" do
    series = "sysmon:cpu:sr:episode-flap-#{System.unique_integer([:positive])}"
    finding_uid = "finding-flap-#{System.unique_integer([:positive])}"
    started_at = ~U[2026-07-13 05:00:00Z]
    episode_a = Ecto.UUID.generate()
    episode_b = Ecto.UUID.generate()

    assert AnomalyEpisodeRegistry.transition_rows(
             [
               anomaly_row(series, "anomaly_open",
                 agent_id: "agent-a",
                 finding_uid: finding_uid,
                 episode_uid: episode_a,
                 at: started_at
               )
             ],
             Repo
           )

    assert AnomalyEpisodeRegistry.transition_rows(
             [
               anomaly_row(series, "anomaly_clear",
                 agent_id: "agent-a",
                 finding_uid: finding_uid,
                 episode_uid: episode_a,
                 at: DateTime.shift(started_at, second: 1)
               )
             ],
             Repo
           )

    # The registry's 300s fold window has elapsed, so a second producer opens
    # a separate canonical row. The edge's 600s reopen window still reuses A's
    # episode uid for its flap update.
    assert AnomalyEpisodeRegistry.transition_rows(
             [
               anomaly_row(series, "anomaly_open",
                 agent_id: "agent-b",
                 finding_uid: finding_uid,
                 episode_uid: episode_b,
                 at: DateTime.shift(started_at, second: 302)
               )
             ],
             Repo
           )

    assert AnomalyEpisodeRegistry.transition_rows(
             [
               anomaly_row(series, "anomaly_update",
                 agent_id: "agent-a",
                 finding_uid: finding_uid,
                 episode_uid: episode_a,
                 at: DateTime.shift(started_at, second: 500)
               )
             ],
             Repo
           )

    %{rows: [[open_count, episode_states]]} =
      Repo.query!(
        """
        SELECT
          count(*) FILTER (WHERE status = 'open'),
          array_agg(episode_uid || ':' || status ORDER BY episode_uid)
        FROM platform.anomaly_episodes
        WHERE series_key = $1
        """,
        [series]
      )

    assert open_count == 1, "expected one open canonical episode, got #{inspect(episode_states)}"

    %{rows: [[open_episode_uid]]} =
      Repo.query!(
        "SELECT episode_uid FROM platform.anomaly_episodes WHERE series_key = $1 AND status = 'open'",
        [series]
      )

    assert open_episode_uid == episode_b
  end

  test "a merge-changed finding_uid is adopted by the existing episode row" do
    series = "sysmon:cpu:sr:episode-fuid-#{System.unique_integer([:positive])}"
    finding_before = "finding-fuid-a-#{System.unique_integer([:positive])}"
    finding_after = "finding-fuid-b-#{System.unique_integer([:positive])}"
    episode_uid = Ecto.UUID.generate()
    started_at = ~U[2026-07-13 05:00:00Z]

    # parse_message recomputes finding_uid from device/series, so the
    # post-merge identity is injected the way core would publish it: in the
    # service_radar metadata block, which the registry prefers over the payload.
    open_row =
      put_in(
        anomaly_row(series, "anomaly_open", episode_uid: episode_uid, at: started_at),
        [:metadata, "service_radar", "finding_uid"],
        finding_before
      )

    assert AnomalyEpisodeRegistry.transition_rows([open_row], Repo)

    # After a device merge, core recomputes the finding hash from the canonical
    # device while the edge keeps reporting the same stable episode id. The
    # existing row must adopt the new finding_uid; keeping the pre-merge hash
    # left it outside both fold arms of the `existing` CTE (they match on
    # finding_uid), so the next episode restart minted a duplicate.
    update_row =
      put_in(
        anomaly_row(series, "anomaly_update",
          episode_uid: episode_uid,
          at: DateTime.shift(started_at, second: 30)
        ),
        [:metadata, "service_radar", "finding_uid"],
        finding_after
      )

    assert AnomalyEpisodeRegistry.transition_rows([update_row], Repo)

    %{rows: [[row_count, finding_uid]]} =
      Repo.query!(
        "SELECT count(*), min(finding_uid) FROM platform.anomaly_episodes WHERE series_key = $1",
        [series]
      )

    assert row_count == 1
    assert finding_uid == finding_after
  end

  test "finding lineage records observed re-keys idempotently across multi-hop merges" do
    series = "sysmon:cpu:sr:episode-lineage-#{System.unique_integer([:positive])}"
    episode_uid = Ecto.UUID.generate()
    dev_a = "sr:lineage-dev-a-#{Ecto.UUID.generate()}"
    dev_b = "sr:lineage-dev-b-#{Ecto.UUID.generate()}"
    dev_c = "sr:lineage-dev-c-#{Ecto.UUID.generate()}"
    f_a = "finding-lineage-a-#{Ecto.UUID.generate()}"
    f_b = "finding-lineage-b-#{Ecto.UUID.generate()}"
    f_c = "finding-lineage-c-#{Ecto.UUID.generate()}"
    t0 = ~U[2026-07-13 05:00:00Z]
    t1 = DateTime.shift(t0, second: 30)
    t2 = DateTime.shift(t0, minute: 1)
    t_stale = DateTime.shift(t0, second: 15)

    # Fresh insert records no lineage.
    assert [_] =
             AnomalyEpisodeRegistry.transition_rows(
               [
                 lineage_row(series, "anomaly_open",
                   episode_uid: episode_uid,
                   device_uid: dev_a,
                   finding_uid: f_a,
                   at: t0
                 )
               ],
               Repo
             )

    assert [] == lineage_rows_for(episode_uid)

    # Same finding_uid heartbeat records no lineage.
    assert [] ==
             AnomalyEpisodeRegistry.transition_rows(
               [
                 lineage_row(series, "anomaly_update",
                   episode_uid: episode_uid,
                   device_uid: dev_a,
                   finding_uid: f_a,
                   at: DateTime.shift(t0, second: 10)
                 )
               ],
               Repo
             )

    assert [] == lineage_rows_for(episode_uid)

    # Changed finding_uid (merge A -> B) records (f_a, f_b).
    assert [] ==
             AnomalyEpisodeRegistry.transition_rows(
               [
                 lineage_row(series, "anomaly_update",
                   episode_uid: episode_uid,
                   device_uid: dev_b,
                   finding_uid: f_b,
                   at: t1
                 )
               ],
               Repo
             )

    assert [[^f_a, ^f_b, ^episode_uid, ^dev_a, ^dev_b, observed_at]] =
             lineage_rows_for(episode_uid)

    assert NaiveDateTime.compare(observed_at, DateTime.to_naive(t1)) == :eq

    # Repeat observation of f_b is a no-op.
    assert [] ==
             AnomalyEpisodeRegistry.transition_rows(
               [
                 lineage_row(series, "anomaly_update",
                   episode_uid: episode_uid,
                   device_uid: dev_b,
                   finding_uid: f_b,
                   at: DateTime.shift(t1, second: 5)
                 )
               ],
               Repo
             )

    assert length(lineage_rows_for(episode_uid)) == 1

    # Out-of-order stale replay with a different finding_uid is dropped and records no lineage.
    assert [] ==
             AnomalyEpisodeRegistry.transition_rows(
               [
                 lineage_row(series, "anomaly_update",
                   episode_uid: episode_uid,
                   device_uid: dev_c,
                   finding_uid: f_c,
                   at: t_stale
                 )
               ],
               Repo
             )

    assert length(lineage_rows_for(episode_uid)) == 1

    # Multi-hop merge (B -> C) records (f_b, f_c) alongside (f_a, f_b).
    assert [] ==
             AnomalyEpisodeRegistry.transition_rows(
               [
                 lineage_row(series, "anomaly_update",
                   episode_uid: episode_uid,
                   device_uid: dev_c,
                   finding_uid: f_c,
                   at: t2
                 )
               ],
               Repo
             )

    assert [
             [^f_a, ^f_b, ^episode_uid, ^dev_a, ^dev_b, _],
             [^f_b, ^f_c, ^episode_uid, ^dev_b, ^dev_c, observed_c]
           ] = lineage_rows_for(episode_uid)

    assert NaiveDateTime.compare(observed_c, DateTime.to_naive(t2)) == :eq

    # Orphan clear inserts neither an episode nor a lineage row.
    orphan_episode = Ecto.UUID.generate()
    orphan_series = "sysmon:cpu:sr:episode-orphan-lineage-#{System.unique_integer([:positive])}"
    orphan_finding = "finding-orphan-#{Ecto.UUID.generate()}"

    assert [] ==
             AnomalyEpisodeRegistry.transition_rows(
               [
                 lineage_row(orphan_series, "anomaly_clear",
                   episode_uid: orphan_episode,
                   device_uid: dev_c,
                   finding_uid: orphan_finding,
                   at: t2
                 )
               ],
               Repo
             )

    assert [] == lineage_rows_for(orphan_episode)
    assert [] == episode_counts(orphan_series)
  end

  test "merging device A into B continues the same episode row and records lineage" do
    actor = SystemActor.system(:anomaly_episode_registry_db_test)
    seed = System.unique_integer([:positive, :monotonic])
    host_a = "merge-a-#{seed}.example.com"
    host_b = "merge-b-#{seed}.example.com"
    uid_a = "sr:" <> Ecto.UUID.generate()
    uid_b = "sr:" <> Ecto.UUID.generate()
    agent_uid = "merge-cont-agent-#{seed}"
    episode_uid = Ecto.UUID.generate()
    series = "sysmon:cpu:#{host_a}:#{seed}"
    started_at = ~U[2026-07-13 05:00:00Z]
    expected_opened_at = DateTime.to_naive(started_at)

    DeviceCorrelationCache.clear()
    on_exit(fn -> DeviceCorrelationCache.clear() end)

    direct_finding_uid = fn canonical_uid ->
      edge_anomaly_row(series, "anomaly_update",
        device_uid: canonical_uid,
        agent_id: "unlinked-agent-#{seed}",
        episode_uid: Ecto.UUID.generate(),
        started_at: started_at,
        at: started_at
      ).metadata["service_radar"]["finding_uid"]
    end

    {:ok, _device_a} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: uid_a,
        hostname: host_a,
        ip: "192.0.2.#{rem(seed, 250) + 1}"
      })
      |> Ash.create(actor: actor)

    {:ok, _device_b} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: uid_b,
        hostname: host_b,
        ip: "198.51.100.#{rem(seed, 250) + 1}"
      })
      |> Ash.create(actor: actor)

    {:ok, _agent} =
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_uid,
          name: "Merge Continuation Agent #{seed}",
          host: "192.0.2.#{rem(seed, 250) + 1}",
          port: 50_051,
          device_uid: uid_a
        },
        actor: actor
      )
      |> Ash.create()

    open_row =
      edge_anomaly_row(series, "anomaly_open",
        device_uid: host_a,
        agent_id: agent_uid,
        episode_uid: episode_uid,
        started_at: started_at,
        at: started_at
      )

    assert open_row.metadata["service_radar"]["device_uid"] == uid_a
    finding_a = open_row.metadata["service_radar"]["finding_uid"]
    assert finding_a == direct_finding_uid.(uid_a)

    assert [_] = AnomalyEpisodeRegistry.transition_rows([open_row], Repo)

    assert :ok =
             IdentityReconciler.merge_devices(uid_a, uid_b,
               actor: actor,
               reason: "manual_merge"
             )

    # Mirror merge-time Reassignments.reassign_anomaly_episodes/2 (task 7.2),
    # which moves anomaly_episodes.device_uid to the survivor while leaving
    # finding_uid and last_payload untouched until the next report arrives.
    Repo.query!(
      "UPDATE platform.anomaly_episodes SET device_uid = $2 WHERE episode_uid = $1",
      [episode_uid, uid_b]
    )

    # Task 9.2 tracks automatic correlation cache invalidation on merge.
    DeviceCorrelationCache.clear()

    update_row =
      edge_anomaly_row(series, "anomaly_update",
        device_uid: host_a,
        agent_id: agent_uid,
        episode_uid: episode_uid,
        started_at: started_at,
        at: DateTime.shift(started_at, second: 30)
      )

    assert update_row.metadata["service_radar"]["device_uid"] == uid_b
    finding_b = update_row.metadata["service_radar"]["finding_uid"]
    assert finding_b != finding_a
    assert finding_b == direct_finding_uid.(uid_b)

    assert [] == AnomalyEpisodeRegistry.transition_rows([update_row], Repo)

    assert [[^episode_uid, ^uid_b, ^finding_b, opened_at, 2]] =
             Repo.query!(
               """
               SELECT episode_uid, device_uid, finding_uid, opened_at, occurrence_count
               FROM platform.anomaly_episodes
               WHERE series_key = $1
               """,
               [series]
             ).rows

    assert NaiveDateTime.compare(opened_at, expected_opened_at) == :eq

    assert [[^finding_a, ^finding_b, ^episode_uid, ^uid_a, ^uid_b, _observed_at]] =
             lineage_rows_for(episode_uid)
  end

  test "stale producer states are pruned even when the canonical episode remains open" do
    series = "sysmon:cpu:sr:episode-prune-#{System.unique_integer([:positive])}"
    started_at = ~U[2026-07-13 05:00:00Z]

    assert AnomalyEpisodeRegistry.transition_rows(
             [anomaly_row(series, "anomaly_open", agent_id: "agent-a", at: started_at)],
             Repo
           )

    # An open canonical row is intentionally reused, but its stale producer
    # contributor must not keep the aggregate artificially open forever.
    assert AnomalyEpisodeRegistry.transition_rows(
             [
               anomaly_row(series, "anomaly_open",
                 agent_id: "agent-b",
                 at: DateTime.shift(started_at, second: 901)
               )
             ],
             Repo
           )

    %{rows: [[payload]]} =
      Repo.query!(
        "SELECT last_payload FROM platform.anomaly_episodes WHERE series_key = $1",
        [series]
      )

    producer_states = get_in(payload, ["episode_registry", "producer_states"])
    assert Map.keys(producer_states) == ["agent-b"]
    assert get_in(producer_states, ["agent-b", "status"]) == "open"
  end

  test "a legacy scalar payload is repaired before the producer-state merge" do
    series = "sysmon:cpu:sr:episode-scalar-#{System.unique_integer([:positive])}"

    assert AnomalyEpisodeRegistry.transition_rows([anomaly_row(series, "anomaly_open")], Repo)

    Repo.query!(
      "UPDATE platform.anomaly_episodes SET last_payload = '\"legacy scalar\"'::jsonb WHERE series_key = $1",
      [series]
    )

    assert AnomalyEpisodeRegistry.transition_rows([anomaly_row(series, "anomaly_update")], Repo)

    %{rows: [[typeof]]} =
      Repo.query!(
        "SELECT jsonb_typeof(last_payload) FROM platform.anomaly_episodes WHERE series_key = $1",
        [series]
      )

    assert typeof == "object"
  end

  test "replay after a restart cannot undo a clear or close a newer alert" do
    for source <- ["edge-spike", "edge-drift"] do
      series = "sysmon:cpu:sr:replay-#{Ecto.UUID.generate()}"
      episode = Ecto.UUID.generate()

      report = fn state, offset ->
        anomaly_row(series, state,
          episode_uid: episode,
          agent_id: "sensor",
          verdict_source: source,
          at: DateTime.shift(~U[2025-02-01 00:00:00Z], second: offset)
        )
      end

      opened = report.("anomaly_open", 1)
      update = report.("anomaly_update", 2)
      cleared = report.("anomaly_clear", 3)
      reopened = report.("anomaly_open", 4)

      for row <- [opened, update, cleared],
          do: AnomalyEpisodeRegistry.transition_rows([row], Repo)

      for replay <- [update, opened, cleared] do
        assert [] == AnomalyEpisodeRegistry.transition_rows([replay], Repo)
        assert [["cleared", 3, 0]] == episode_counts(series)
      end

      assert [_] = AnomalyEpisodeRegistry.transition_rows([reopened], Repo)

      for replay <- [cleared, update, reopened] do
        assert [] == AnomalyEpisodeRegistry.transition_rows([replay], Repo)
        assert [["open", 4, 1]] == episode_counts(series)
      end
    end
  end

  test "a timeout survives delayed updates until the producer reports a fresh reading" do
    series = "sysmon:cpu:sr:timeout-#{Ecto.UUID.generate()}"
    episode = Ecto.UUID.generate()
    start = ~U[2025-01-02 10:00:00Z]

    report = fn offset ->
      anomaly_row(series, "anomaly_open",
        episode_uid: episode,
        agent_id: "sensor",
        at: DateTime.shift(start, second: offset)
      )
    end

    assert [_] = AnomalyEpisodeRegistry.transition_rows([report.(0)], Repo)

    Repo.query!(
      """
      UPDATE platform.anomaly_episodes SET status = 'stale_closed',
        cleared_at = last_seen_at + interval '1 hour' WHERE series_key = $1
      """,
      [series]
    )

    for offset <- [0, 1800, 3600] do
      assert [] == AnomalyEpisodeRegistry.transition_rows([report.(offset)], Repo)
      assert [["stale_closed", 1, 0]] == episode_counts(series)
    end

    assert [_] = AnomalyEpisodeRegistry.transition_rows([report.(3601)], Repo)
    assert [["open", 2, 1]] == episode_counts(series)
  end

  test "reports sharing one sample time keep escalations and clears but drop repeats" do
    series = "sysmon:cpu:sr:tie-#{Ecto.UUID.generate()}"
    episode = Ecto.UUID.generate()

    report = fn state, severity_id ->
      anomaly_row(series, state,
        episode_uid: episode,
        agent_id: "sensor",
        severity_id: severity_id,
        at: ~U[2025-03-01 00:00:00Z]
      )
    end

    steps = [
      {report.("anomaly_open", 2), ["open", 1, 2]},
      {report.("anomaly_open", 2), ["open", 1, 2]},
      {report.("anomaly_open", 4), ["open", 2, 4]},
      {report.("anomaly_open", 3), ["open", 2, 4]},
      {report.("anomaly_clear", 4), ["cleared", 3, 4]},
      {report.("anomaly_open", 5), ["cleared", 3, 4]}
    ]

    for {row, expected} <- steps do
      AnomalyEpisodeRegistry.transition_rows([row], Repo)

      assert [expected] ==
               Repo.query!(
                 """
                 SELECT status, occurrence_count, peak_severity_id
                 FROM platform.anomaly_episodes WHERE series_key = $1
                 """,
                 [series]
               ).rows
    end
  end

  test "a replay addressed to an older episode cannot hold another poller's episode open" do
    series = "sysmon:cpu:sr:cross-#{Ecto.UUID.generate()}"
    finding_uid = "finding-cross-#{Ecto.UUID.generate()}"
    older = Ecto.UUID.generate()
    newer = Ecto.UUID.generate()

    report = fn state, agent_id, episode_uid, offset ->
      anomaly_row(series, state,
        agent_id: agent_id,
        episode_uid: episode_uid,
        finding_uid: finding_uid,
        at: DateTime.shift(~U[2025-04-01 00:00:00Z], second: offset)
      )
    end

    assert [_] =
             AnomalyEpisodeRegistry.transition_rows(
               [report.("anomaly_open", "a", older, 0)],
               Repo
             )

    assert [_] =
             AnomalyEpisodeRegistry.transition_rows(
               [report.("anomaly_clear", "a", older, 10)],
               Repo
             )

    assert [_] =
             AnomalyEpisodeRegistry.transition_rows(
               [report.("anomaly_open", "b", newer, 350)],
               Repo
             )

    assert [] ==
             AnomalyEpisodeRegistry.transition_rows(
               [report.("anomaly_open", "a", older, 5)],
               Repo
             )

    assert [_] =
             AnomalyEpisodeRegistry.transition_rows(
               [report.("anomaly_clear", "b", newer, 360)],
               Repo
             )

    assert [[^older, "cleared"], [^newer, "cleared"]] =
             Repo.query!(
               """
               SELECT episode_uid, status FROM platform.anomaly_episodes
               WHERE series_key = $1 ORDER BY opened_at
               """,
               [series]
             ).rows
  end

  defp episode_counts(series) do
    Repo.query!(
      "SELECT status, occurrence_count, reopen_count FROM platform.anomaly_episodes WHERE series_key = $1",
      [series]
    ).rows
  end

  defp lineage_rows_for(episode_uid) do
    Repo.query!(
      """
      SELECT previous_finding_uid, new_finding_uid, episode_uid,
             previous_device_uid, new_device_uid, observed_at
      FROM platform.anomaly_finding_lineage
      WHERE episode_uid = $1
      ORDER BY observed_at, previous_finding_uid, new_finding_uid
      """,
      [episode_uid]
    ).rows
  end

  defp lineage_row(series, state, opts) do
    finding_uid = Keyword.fetch!(opts, :finding_uid)
    device_uid = Keyword.fetch!(opts, :device_uid)

    series
    |> anomaly_row(state, Keyword.put(opts, :device_uid, device_uid))
    |> put_in([:metadata, "service_radar", "finding_uid"], finding_uid)
    |> put_in([:metadata, "service_radar", "device_uid"], device_uid)
  end

  defp edge_anomaly_row(series, state, opts) do
    device_uid = Keyword.fetch!(opts, :device_uid)
    agent_id = Keyword.fetch!(opts, :agent_id)
    episode_uid = Keyword.fetch!(opts, :episode_uid)
    started_at = Keyword.fetch!(opts, :started_at)
    at = Keyword.fetch!(opts, :at)

    payload = %{
      "event_id" => "episode-db-edge-#{state}-#{System.unique_integer([:positive])}",
      "signal_type" => "prediction",
      "event_type" => "anomaly",
      "class_uid" => 2004,
      "timestamp" => DateTime.to_iso8601(at),
      "severity_id" => 4,
      "device_uid" => device_uid,
      "agent_id" => agent_id,
      "episode_uid" => episode_uid,
      "verdict_source" => "edge-drift",
      "producer_version" => "0.2.0",
      "anomaly" => %{
        "series_key" => series,
        "metric_class" => "sysmon.cpu",
        "metric_name" => "cpu.usage_percent",
        "state" => state,
        "score" => 4.5,
        "episode_started_at_unix_nano" => DateTime.to_unix(started_at, :nanosecond)
      }
    }

    AnalyticsSignals.parse_message(%{
      data: Jason.encode!(payload),
      metadata: %{
        subject: "signals.analytics.predictions.#{series}",
        received_at: at
      }
    })
  end

  defp anomaly_row(series, state, opts \\ []) do
    agent_id = Keyword.get(opts, :agent_id)
    severity_id = Keyword.get(opts, :severity_id, 4)
    verdict_source = Keyword.get(opts, :verdict_source, "edge-drift")
    finding_uid = Keyword.get(opts, :finding_uid, "finding:#{series}")
    episode_uid = Keyword.get(opts, :episode_uid)
    device_uid = Keyword.get(opts, :device_uid, "sr:episode-db-device")
    at = Keyword.get(opts, :at, ~U[2026-07-13 05:00:00Z])

    payload = %{
      "event_id" => "episode-db-#{state}-#{System.unique_integer([:positive])}",
      "signal_type" => "prediction",
      "event_type" => "anomaly",
      "class_uid" => 2004,
      "timestamp" => DateTime.to_iso8601(at),
      "finding_uid" => finding_uid,
      "severity_id" => severity_id,
      "device_uid" => device_uid,
      "verdict_source" => verdict_source,
      "producer_version" => "0.2.0",
      "anomaly" => %{
        "series_key" => series,
        "metric_class" => "sysmon.cpu",
        "metric_name" => "cpu.usage_percent",
        "state" => state,
        "score" => 4.5,
        "episode_started_at_unix_nano" => DateTime.to_unix(at, :nanosecond)
      }
    }

    payload =
      if is_binary(episode_uid), do: Map.put(payload, "episode_uid", episode_uid), else: payload

    payload =
      if is_binary(agent_id) do
        Map.put(payload, "source_identity", %{"agent_id" => agent_id})
      else
        payload
      end

    AnalyticsSignals.parse_message(%{
      data: Jason.encode!(payload),
      metadata: %{
        subject: "signals.analytics.predictions.#{series}",
        received_at: ~U[2026-07-13 05:00:00Z]
      }
    })
  end
end

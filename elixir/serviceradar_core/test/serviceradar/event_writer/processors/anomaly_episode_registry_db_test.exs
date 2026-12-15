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
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
  alias ServiceRadar.EventWriter.Processors.AnomalyEpisodeRegistry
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
      {report.("anomaly_open", 3), ["open", 1, 3]},
      {report.("anomaly_open", 3), ["open", 1, 3]},
      {report.("anomaly_open", 5), ["open", 2, 5]},
      {report.("anomaly_open", 4), ["open", 2, 5]},
      {report.("anomaly_clear", 5), ["cleared", 3, 5]},
      {report.("anomaly_open", 6), ["cleared", 3, 5]}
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

  defp anomaly_row(series, state, opts \\ []) do
    agent_id = Keyword.get(opts, :agent_id)
    severity_id = Keyword.get(opts, :severity_id, 4)
    verdict_source = Keyword.get(opts, :verdict_source, "edge-drift")
    finding_uid = Keyword.get(opts, :finding_uid, "finding:#{series}")
    episode_uid = Keyword.get(opts, :episode_uid)
    at = Keyword.get(opts, :at, ~U[2026-07-13 05:00:00Z])

    payload = %{
      "event_id" => "episode-db-#{state}-#{System.unique_integer([:positive])}",
      "signal_type" => "prediction",
      "event_type" => "anomaly",
      "class_uid" => 2004,
      "timestamp" => DateTime.to_iso8601(at),
      "finding_uid" => finding_uid,
      "severity_id" => severity_id,
      "device_uid" => "sr:episode-db-device",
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

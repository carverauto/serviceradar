defmodule ServiceRadar.Jobs.RefreshTraceSummariesWorkerDbTest do
  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.TraceLayout
  alias ServiceRadar.Jobs.ReapStalePeriodicJobsWorker
  alias ServiceRadar.Jobs.RefreshTraceSummariesWorker
  alias ServiceRadar.Repo

  @moduletag :integration

  @worker inspect(RefreshTraceSummariesWorker)

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  setup do
    # Drain only this test's jobs: the sandbox rolls these deletes back.
    Repo.delete_all(from(job in Oban.Job, where: job.queue == "maintenance"))
    set_watermark!(DateTime.shift(DateTime.utc_now(), minute: -5))
    # No run has committed recently, which is what an orphan looks like.
    age_watermark_write!(3600)
    :ok
  end

  test "continuous warehouse enqueues and completion races cannot bypass the persisted interval" do
    starrocks = StarRocks
    previous = Application.get_env(:serviceradar_core, starrocks, [])
    Application.put_env(:serviceradar_core, starrocks, Keyword.put(previous, :enabled, true))
    on_exit(fn -> Application.put_env(:serviceradar_core, starrocks, previous) end)
    age_watermark_write!(0)

    assert {:ok, %Oban.Job{id: id, state: "scheduled", scheduled_at: due}} = request_refresh()
    assert DateTime.diff(due, DateTime.utc_now()) in 59..60

    for _ <- 1..20 do
      assert {:ok, %Oban.Job{conflict?: true, id: ^id}} = request_refresh()
    end

    # Direct execution represents cron/operator jobs and a completion-racing
    # enqueue: they must snooze without issuing warehouse queries or advancing
    # the ingest watermark. No warehouse transport is running in this fixture.
    before =
      SQL.query!(
        Repo,
        "SELECT watermark, updated_at FROM observability_watermarks WHERE key = $1",
        [
          RefreshTraceSummariesWorker.watermark_key()
        ]
      ).rows

    for _ <- 1..3 do
      assert {:snooze, seconds} = RefreshTraceSummariesWorker.perform(%Oban.Job{})
      assert seconds in 50..60
    end

    assert SQL.query!(
             Repo,
             "SELECT watermark, updated_at FROM observability_watermarks WHERE key = $1",
             [
               RefreshTraceSummariesWorker.watermark_key()
             ]
           ).rows == before

    assert [%Oban.Job{id: ^id}] = incomplete_jobs()
  end

  describe "a run on the partitioned warehouse layout" do
    # The run's end is the settle margin behind its clock, so a span batch
    # stamped just before the run and still committing is left to the next
    # run instead of landing in this one's write.
    test "with nothing ingested commits the run's end, the settle margin behind its clock" do
      partitioned_warehouse!(fn _sql -> {:ok, %{num_rows: 0, rows: []}} end)
      watermark = stored_watermark()
      started = DateTime.shift(DateTime.utc_now(), second: -30)

      assert :ok = RefreshTraceSummariesWorker.perform(%Oban.Job{})

      committed = stored_watermark()
      assert DateTime.after?(committed, watermark)
      assert DateTime.compare(committed, started) != :lt
      assert DateTime.compare(committed, DateTime.shift(DateTime.utc_now(), second: -30)) != :gt
    end

    test "that fails leaves the watermark as it was" do
      partitioned_warehouse!(fn _sql -> {:error, :down} end)
      watermark = stored_watermark()

      assert {:error, :down} = RefreshTraceSummariesWorker.perform(%Oban.Job{})
      assert stored_watermark() == watermark
    end

    test "that fails its check after writing leaves the watermark, and its retry writes the span" do
      test = self()
      watermark = stored_watermark()
      # One span, ingested a minute before the watermark (inside the replay
      # overlap), that becomes visible only after the first run's write.
      missed = watermark |> DateTime.shift(minute: -1) |> DateTime.to_naive()
      day = missed |> NaiveDateTime.to_date() |> NaiveDateTime.new!(~T[00:00:00])
      {:ok, span} = Agent.start_link(fn -> :unseen end)

      partitioned_warehouse!(fn sql ->
        in_window? = ingest_window_holds?(sql, missed)

        cond do
          sql =~ ~r/^\s*INSERT/i ->
            if in_window? and Agent.get(span, & &1) == :visible do
              Agent.update(span, fn _ -> :written end)
              send(test, {:written, stored_watermark()})
            else
              Agent.update(span, &if(&1 == :unseen, do: :visible, else: &1))
            end

            {:ok, %{num_rows: 1, rows: []}}

          sql =~ "MIN(`timestamp`), MAX(`timestamp`)" ->
            {:ok, %{num_rows: 1, rows: [[day, missed, missed]]}}

          sql =~ "WHERE NOT (" ->
            missed? = in_window? and Agent.get(span, & &1) == :visible
            {:ok, %{num_rows: 0, rows: if(missed?, do: [[1]], else: [])}}

          sql =~ "created_at <=" ->
            {:ok, %{num_rows: 0, rows: if(in_window?, do: [[1]], else: [])}}

          true ->
            {:ok, %{num_rows: 0, rows: []}}
        end
      end)

      assert {:error, :trace_summaries_bounds_missed} =
               RefreshTraceSummariesWorker.perform(%Oban.Job{})

      refute_received {:written, _watermark}
      assert stored_watermark() == watermark

      # The retry's windows hold the span's ingest time again: it is written
      # while the old watermark still stands, and only then does it advance.
      assert :ok = RefreshTraceSummariesWorker.perform(%Oban.Job{})
      assert_received {:written, ^watermark}
      assert DateTime.after?(stored_watermark(), watermark)
    end

    test "with no watermark stored stores the initial one and ends without a warehouse read" do
      test = self()

      partitioned_warehouse!(fn sql ->
        send(test, {:sql, sql})
        {:ok, %{num_rows: 0, rows: []}}
      end)

      SQL.query!(Repo, "DELETE FROM observability_watermarks WHERE key = $1", [
        RefreshTraceSummariesWorker.watermark_key()
      ])

      started = DateTime.utc_now()
      assert {:snooze, 1} = RefreshTraceSummariesWorker.perform(%Oban.Job{})

      initial = stored_watermark()
      assert DateTime.diff(started, initial) in 3599..3601
      refute_received {:sql, _statement}

      # The next run is not deferred and starts from that watermark.
      assert :ok = RefreshTraceSummariesWorker.perform(%Oban.Job{})
      assert_received {:sql, _statement}
      assert DateTime.after?(stored_watermark(), initial)
    end
  end

  test "ingest enqueues during an executing refresh coalesce into the running job" do
    executing =
      %{}
      |> RefreshTraceSummariesWorker.new()
      |> Ecto.Changeset.change(state: "executing", attempted_at: DateTime.utc_now(), attempt: 1)
      |> Repo.insert!()

    for _burst <- 1..3 do
      assert {:ok, %Oban.Job{conflict?: true, id: id}} = request_refresh()
      assert id == executing.id
    end

    assert [%Oban.Job{id: id, state: "executing"}] = incomplete_jobs()
    assert id == executing.id
  end

  test "a run that ends with spans past its watermark schedules one follow-up that summarizes them" do
    now = DateTime.utc_now()
    early_trace = insert_span!(DateTime.shift(now, second: -10))

    # A batch the run cannot cover: stamped after the run's upper bound, the way a span committed
    # while the refresh is executing is. The margin keeps a slow runner from reaching it.
    late_trace = insert_span!(DateTime.shift(now, hour: 1))

    assert {:ok, %Oban.Job{id: job_id, conflict?: false}} = request_refresh()

    assert %{snoozed: 1, success: 0} = Oban.drain_queue(queue: :maintenance)

    assert summarized?(early_trace)
    refute summarized?(late_trace)

    # The follow-up is the same row, rescheduled: exactly one pending refresh, and a burst of
    # ingest enqueues coalesces into it instead of piling up.
    assert [%Oban.Job{id: ^job_id, state: "scheduled"}] = incomplete_jobs()

    for _burst <- 1..3 do
      assert {:ok, %Oban.Job{conflict?: true, id: ^job_id}} = request_refresh()
    end

    # Time passes: the batch's ingest stamp falls inside the follow-up's window.
    restamp_span!(late_trace, DateTime.utc_now())

    assert %{success: 1, snoozed: 0} =
             Oban.drain_queue(queue: :maintenance, with_scheduled: true)

    assert summarized?(late_trace)

    # Nothing was ingested past the follow-up's watermark, so it does not schedule another.
    assert incomplete_jobs() == []
  end

  describe "orphaned executing refresh" do
    # A node stopped mid-run: Oban's row is still `executing`, but Postgres rolled the run's
    # transaction back and released its lock. Every enqueue coalesces into the dead row, so
    # without a rescue nothing refreshes until the 240-minute age-based rescuers fire.
    test "is rescued when the refresh lock is free, and the refresh then runs" do
      trace = insert_span!(DateTime.shift(DateTime.utc_now(), second: -10))
      orphan = insert_executing!(attempted_seconds_ago: 300, attempt: 1)

      assert {:ok, [%{id: id}]} = RefreshTraceSummariesWorker.rescue_orphaned()
      assert id == orphan.id

      rescued = Repo.reload!(orphan)
      assert rescued.state == "available"
      # The killed attempt is not charged: max_attempts rises like a snooze does.
      assert rescued.max_attempts == orphan.max_attempts + 1
      assert [%{"attempt" => 1, "error" => "orphaned: " <> _}] = rescued.errors

      # Still the one incomplete row, so enqueues keep coalescing into it.
      assert [%Oban.Job{id: ^id}] = incomplete_jobs()
      assert {:ok, %Oban.Job{conflict?: true, id: ^id}} = request_refresh()

      assert %{success: 1} = Oban.drain_queue(queue: :maintenance)
      assert summarized?(trace)
      assert incomplete_jobs() == []
    end

    test "is not rescued while another connection holds the refresh lock" do
      orphan = insert_executing!(attempted_seconds_ago: 300, attempt: 1)
      release = hold_refresh_lock_elsewhere!()

      assert {:ok, []} = RefreshTraceSummariesWorker.rescue_orphaned()
      assert {:ok, %{rescued_jobs: []}} = ReapStalePeriodicJobsWorker.reap_stale_jobs()
      assert %Oban.Job{state: "executing"} = Repo.reload!(orphan)

      release.()
    end

    test "is not rescued within the grace after it was attempted" do
      orphan = insert_executing!(attempted_seconds_ago: 5, attempt: 1)

      assert {:ok, []} = RefreshTraceSummariesWorker.rescue_orphaned()
      assert %Oban.Job{state: "executing"} = Repo.reload!(orphan)
    end

    # A live run releases the lock at commit and then runs its trailing-refresh probe before
    # Oban records the outcome; the watermark it just wrote is what marks that window.
    test "is not rescued while the watermark was written within the grace" do
      orphan = insert_executing!(attempted_seconds_ago: 300, attempt: 1)
      age_watermark_write!(0)

      assert {:ok, []} = RefreshTraceSummariesWorker.rescue_orphaned()
      assert %Oban.Job{state: "executing"} = Repo.reload!(orphan)
    end

    test "on its last attempt is rescued without stranding it unfetchable" do
      orphan = insert_executing!(attempted_seconds_ago: 300, attempt: 3)

      assert {:ok, [_rescued]} = RefreshTraceSummariesWorker.rescue_orphaned()

      rescued = Repo.reload!(orphan)
      assert rescued.state == "available"
      assert rescued.attempt < rescued.max_attempts
    end

    test "is rescued from the ingest enqueue path when the insert collides with it" do
      put_worker_env(:orphan_probe_interval_ms, 1)
      orphan = insert_executing!(attempted_seconds_ago: 300, attempt: 1)
      Process.sleep(2)

      assert {:ok, %Oban.Job{conflict?: true, id: id}} = request_refresh()
      assert id == orphan.id
      assert %Oban.Job{state: "available"} = Repo.reload!(orphan)
    end

    test "is probed from the ingest path at most once per interval on a node" do
      put_worker_env(:orphan_probe_interval_ms, 1)
      first = insert_executing!(attempted_seconds_ago: 300, attempt: 1)
      Process.sleep(2)
      assert {:ok, %Oban.Job{id: first_id}} = request_refresh()
      assert first_id == first.id
      assert %Oban.Job{state: "available"} = Repo.reload!(first)

      # The probe above started the interval; a second orphan inside it is left for later.
      put_worker_env(:orphan_probe_interval_ms, to_timeout(hour: 1))
      Repo.delete!(Repo.reload!(first))
      second = insert_executing!(attempted_seconds_ago: 300, attempt: 1)

      assert {:ok, %Oban.Job{conflict?: true, id: second_id}} = request_refresh()
      assert second_id == second.id
      assert %Oban.Job{state: "executing"} = Repo.reload!(second)
    end

    test "is rescued by the periodic reaper long before its age threshold" do
      orphan = insert_executing!(attempted_seconds_ago: 300, attempt: 1)
      assert ReapStalePeriodicJobsWorker.stale_threshold_minutes() * 60 > 300

      # The sweep derives worker names from every AshOban resource inside its
      # transaction; a cold test VM loads those modules lazily, which can outlast the
      # connection's checkout timeout. A release preloads them.
      _names = ReapStalePeriodicJobsWorker.periodic_worker_names()

      assert {:ok, %{rescued_jobs: rescued, discarded_jobs: []}} =
               ReapStalePeriodicJobsWorker.reap_stale_jobs()

      assert Enum.map(rescued, & &1.id) == [orphan.id]
      assert %Oban.Job{state: "available"} = Repo.reload!(orphan)
    end
  end

  defp request_refresh, do: RefreshTraceSummariesWorker.enqueue()

  # StarRocks enabled with a partitioned warehouse: the layout read answers
  # with the partitioned keys and every other statement goes to `statement`.
  defp partitioned_warehouse!(statement) do
    starrocks = StarRocks
    previous = Application.get_env(:serviceradar_core, starrocks, [])

    on_exit(fn ->
      Application.put_env(:serviceradar_core, starrocks, previous)
      TraceLayout.forget()
    end)

    mysql = fn
      "SELECT TABLE_NAME, SORT_KEY, PRIMARY_KEY FROM information_schema.tables_config" <> _ ->
        {:ok,
         %{
           rows: [
             ["otel_traces", "timestamp, trace_id", "trace_id, span_id, timestamp"],
             ["otel_trace_summaries", "timestamp", "trace_id, day"]
           ]
         }}

      sql ->
        statement.(sql)
    end

    config = previous |> Keyword.put(:enabled, true) |> Keyword.put(:mysql, mysql)
    Application.put_env(:serviceradar_core, starrocks, config)
    TraceLayout.forget()
  end

  # Whether the statement's ingest window, `created_at > from AND
  # created_at <= to`, holds `instant`.
  defp ingest_window_holds?(sql, instant) do
    case Regex.run(~r/created_at > '([^']+)' AND created_at <= '([^']+)'/, sql,
           capture: :all_but_first
         ) do
      [from, to] ->
        NaiveDateTime.after?(instant, NaiveDateTime.from_iso8601!(from)) and
          not NaiveDateTime.after?(instant, NaiveDateTime.from_iso8601!(to))

      nil ->
        false
    end
  end

  defp stored_watermark do
    %{rows: [[watermark]]} =
      SQL.query!(Repo, "SELECT watermark FROM observability_watermarks WHERE key = $1", [
        RefreshTraceSummariesWorker.watermark_key()
      ])

    case watermark do
      %DateTime{} -> watermark
      %NaiveDateTime{} -> DateTime.from_naive!(watermark, "Etc/UTC")
    end
  end

  defp insert_executing!(opts) do
    attempted_at =
      DateTime.shift(DateTime.utc_now(), second: -Keyword.fetch!(opts, :attempted_seconds_ago))

    %{}
    |> RefreshTraceSummariesWorker.new()
    |> Ecto.Changeset.change(
      state: "executing",
      attempted_at: attempted_at,
      attempted_by: ["core@node01.example.com", Ecto.UUID.generate()],
      attempt: Keyword.fetch!(opts, :attempt)
    )
    |> Repo.insert!()
  end

  # Holds the refresh lock the way a live run's transaction does, on a second sandbox owner
  # checked out from Repo's warm pool so it is a different backend from the test's shared owner
  # without opening a cold TCP/TLS connection mid-test. Returns the function that releases it.
  defp hold_refresh_lock_elsewhere! do
    %{rows: [[test_backend]]} = SQL.query!(Repo, "SELECT pg_backend_pid()", [])
    parent = self()

    {holder, holder_ref} =
      spawn_monitor(fn ->
        :ok = Sandbox.checkout(Repo)

        try do
          %{rows: [[holder_backend]]} = SQL.query!(Repo, "SELECT pg_backend_pid()", [])

          SQL.query!(Repo, "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
            RefreshTraceSummariesWorker.watermark_key()
          ])

          send(parent, {:refresh_lock_held, self(), holder_backend})

          receive do
            :release -> :ok
          after
            30_000 -> :ok
          end
        after
          :ok = Sandbox.checkin(Repo)
        end

        send(parent, :refresh_lock_released)
      end)

    receive do
      {:refresh_lock_held, ^holder, holder_backend} ->
        assert holder_backend != test_backend

      {:DOWN, ^holder_ref, :process, ^holder, reason} ->
        flunk("refresh lock holder exited before acquiring lock: #{inspect(reason)}")
    after
      10_000 ->
        flunk("timed out waiting for refresh lock holder")
    end

    release = fn ->
      send(holder, :release)
      assert_receive :refresh_lock_released, 10_000
      assert_receive {:DOWN, ^holder_ref, :process, ^holder, :normal}, 10_000
    end

    on_exit(fn ->
      if Process.alive?(holder) do
        send(holder, :release)
      end
    end)

    release
  end

  defp put_worker_env(key, value) do
    previous = Application.get_env(:serviceradar_core, RefreshTraceSummariesWorker)
    config = Keyword.put(previous || [], key, value)
    Application.put_env(:serviceradar_core, RefreshTraceSummariesWorker, config)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_core, RefreshTraceSummariesWorker, previous),
        else: Application.delete_env(:serviceradar_core, RefreshTraceSummariesWorker)
    end)
  end

  defp age_watermark_write!(seconds) do
    SQL.query!(
      Repo,
      "UPDATE observability_watermarks SET updated_at = NOW() - ($2::int * INTERVAL '1 second') WHERE key = $1",
      [RefreshTraceSummariesWorker.watermark_key(), seconds]
    )
  end

  defp incomplete_jobs do
    Repo.all(
      from(job in Oban.Job,
        where:
          job.worker == ^@worker and
            job.state in ["available", "scheduled", "executing", "retryable", "suspended"]
      )
    )
  end

  defp set_watermark!(watermark) do
    SQL.query!(
      Repo,
      """
      INSERT INTO observability_watermarks (key, watermark, updated_at)
      VALUES ($1, $2, NOW())
      ON CONFLICT (key) DO UPDATE SET watermark = EXCLUDED.watermark, updated_at = NOW()
      """,
      [RefreshTraceSummariesWorker.watermark_key(), watermark]
    )
  end

  defp insert_span!(created_at) do
    trace_id = random_hex(16)
    start_ns = System.os_time(:nanosecond)

    SQL.query!(
      Repo,
      """
      INSERT INTO otel_traces (
        timestamp, trace_id, span_id, parent_span_id, name, kind, service_name,
        start_time_unix_nano, end_time_unix_nano, status_code, created_at
      )
      VALUES (NOW(), $1, $2, NULL, 'GET /synthetic', 2, 'synthetic-service', $3, $4, 1, $5)
      """,
      [trace_id, random_hex(8), start_ns, start_ns + 5_000_000, created_at]
    )

    trace_id
  end

  defp summarized?(trace_id) do
    %{rows: [[count]]} =
      SQL.query!(Repo, "SELECT count(*) FROM otel_trace_summaries WHERE trace_id = $1", [
        trace_id
      ])

    count == 1
  end

  defp restamp_span!(trace_id, created_at) do
    SQL.query!(Repo, "UPDATE otel_traces SET created_at = $2 WHERE trace_id = $1", [
      trace_id,
      created_at
    ])
  end

  defp random_hex(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
end

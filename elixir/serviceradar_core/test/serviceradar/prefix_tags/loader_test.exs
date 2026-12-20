defmodule ServiceRadar.PrefixTags.LoaderTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.PrefixTags.ExternalSources
  alias ServiceRadar.PrefixTags.Loader
  alias ServiceRadar.PrefixTags.Preview
  alias ServiceRadar.PrefixTags.Store

  @pubsub ServiceRadar.PubSub
  @active_columns [
    "prefix",
    "tags",
    "vrf",
    "site",
    "role",
    "tenant",
    "status",
    "source",
    "snapshot_id",
    "promoted_at"
  ]

  setup do
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)

    case Process.whereis(@pubsub) do
      nil ->
        start_supervised!({Phoenix.PubSub, name: @pubsub})

      _pid ->
        :ok
    end

    task_sup = ServiceRadar.Reload.TaskSupervisor

    case Process.whereis(task_sup) do
      nil ->
        start_supervised!({Task.Supervisor, name: task_sup})

      _pid ->
        :ok
    end

    on_exit(fn ->
      Store.clear()
      Loader.clear_status_for_test()
    end)

    Store.clear()
    Loader.clear_status_for_test()
    :ok
  end

  test "core previews return the ingestion snapshot only after boot completes" do
    pid = start_supervised!({Loader, load_on_init: false})

    Store.put_rows("manual", [%{prefix: "192.0.2.0/24", tags: ["role:example"], source: "manual"}])

    assert {:error, _} = Preview.local_lookup("192.0.2.1")
    :sys.replace_state(pid, &Map.put(&1, :initial_boot_complete?, true))
    Loader.put_status_for_test(:sys.get_state(pid))
    assert {:ok, [%{tags: ["role:example"]}]} = Preview.local_lookup("192.0.2.1")
    assert {:ok, []} = Preview.local_lookup("198.51.100.1")
  end

  test "broadcast invalidation is delivered to subscribers" do
    Phoenix.PubSub.subscribe(@pubsub, Loader.pubsub_topic())

    assert :ok = Loader.broadcast_invalidation(%{source: "test"})
    assert_receive {:prefix_tags_snapshot_changed, %{source: "test"}}, 1_000
  end

  test "self-origin invalidation skips a duplicate local reload" do
    loader_name = :prefix_tags_self_origin_test

    pid =
      start_supervised!(
        {Loader, load_on_init: false, name: loader_name},
        id: loader_name
      )

    initial_state = :sys.get_state(pid)

    for metadata <- [
          %{source: "manual", reloaded_on: node()},
          %{"source" => "manual", "reloaded_on" => node()}
        ] do
      send(pid, {:prefix_tags_snapshot_changed, metadata})
      assert :sys.get_state(pid) == initial_state
    end
  end

  test "loader restart retains the last good snapshot when DB is unavailable" do
    Store.put_rows("manual", [%{prefix: "192.0.2.0/24", tags: ["retained"]}])
    previous = Store.active_trie("manual")

    pid =
      start_supervised!(
        {Loader, load_on_init: true, name: :prefix_tags_loader_test},
        id: :prefix_tags_loader_test
      )

    assert is_pid(pid)

    # Wait for handle_continue to finish
    _ = GenServer.call(pid, :status)

    assert Store.active_trie("manual") == previous
    assert [%{tags: ["retained"]}] = Store.lookup("192.0.2.1", "manual")
    status = GenServer.call(pid, :status)
    assert is_binary(status.last_error)
  end

  test "manual Store rows remain queryable independent of loader" do
    Store.put_rows([%{prefix: "10.0.0.0/8", tags: ["internal"], source: "manual"}])
    assert [%{tags: ["internal"]}] = Store.lookup("10.1.2.3")
  end

  test "nodeup reloads snapshots without reloading external materializers" do
    loader_name = :prefix_tags_nodeup_test

    pid =
      start_supervised!(
        {Loader, load_on_init: false, name: loader_name},
        id: loader_name
      )

    :erlang.trace(pid, true, [:call])

    Enum.each(ExternalSources.modules(), fn module ->
      :erlang.trace_pattern({module, :reload, 1}, true, [])
    end)

    on_exit(fn ->
      if Process.alive?(pid), do: :erlang.trace(pid, false, [:call])

      Enum.each(ExternalSources.modules(), fn module ->
        :erlang.trace_pattern({module, :reload, 1}, false, [])
      end)
    end)

    send(pid, {:nodeup, node(), %{}})
    _ = GenServer.call(pid, :status, 15_000)

    Enum.each(ExternalSources.modules(), fn module ->
      refute_receive {:trace, ^pid, :call, {^module, :reload, [_opts]}}, 250
    end)
  end

  test "web boot, retries, and invalidations do not build external sources" do
    previous = Application.get_env(:serviceradar_core, :prefix_tags_external_sources)
    Application.put_env(:serviceradar_core, :prefix_tags_external_sources, false)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:serviceradar_core, :prefix_tags_external_sources),
        else: Application.put_env(:serviceradar_core, :prefix_tags_external_sources, previous)
    end)

    pid = start_supervised!({Loader, name: :prefix_tags_web_loader_test})
    assert %{external_errors: errors, last_error: error} = GenServer.call(pid, :status)
    assert errors == %{}
    assert is_binary(error)

    for message <- [
          {:retry_initial_load, 60_000},
          {:prefix_tags_snapshot_changed, %{source: "provider"}},
          {:prefix_tags_snapshot_changed, %{source: "ti"}},
          {:prefix_tags_snapshot_changed, %{}},
          {:nodeup, node(), %{}}
        ] do
      send(pid, message)
      assert %{external_errors: errors} = GenServer.call(pid, :status)
      assert errors == %{}
    end

    for module <- ExternalSources.modules() do
      assert {:error, :external_sources_disabled} = module.reload(broadcast?: false)
      assert :ok = GenServer.call(pid, {:reload, module.source_name()})
    end

    assert {:error, message} = Preview.lookup("192.0.2.1")
    assert message =~ "unavailable"
  end

  test "single-query parser keeps populated and zero-row active snapshots consistent" do
    populated_at = ~N[2026-07-18 12:00:00]
    empty_at = ~U[2026-07-18 13:00:00Z]

    result = %{
      columns: @active_columns,
      rows: [
        [
          "10.0.0.0/8",
          ["site:lab"],
          nil,
          "lab",
          nil,
          nil,
          "active",
          "netbox",
          "snapshot-populated",
          populated_at
        ],
        [
          nil,
          nil,
          nil,
          nil,
          nil,
          nil,
          nil,
          "manual",
          "snapshot-empty",
          empty_at
        ]
      ]
    }

    assert {:ok, by_source, metadata} = Loader.parse_active_rows(result)

    assert [%{prefix: "10.0.0.0/8", source: "netbox", tags: ["site:lab"]}] =
             by_source["netbox"]

    assert by_source["manual"] == []
    assert metadata["netbox"] == ["snapshot-populated"]
    assert metadata["manual"] == ["snapshot-empty"]
    assert metadata[{:promoted_at, "netbox"}] == ~U[2026-07-18 12:00:00Z]
    assert metadata[{:promoted_at, "manual"}] == empty_at
  end

  test "single-query parser handles no active snapshots" do
    assert {:ok, %{}, %{}} =
             Loader.parse_active_rows(%{columns: @active_columns, rows: []})
  end

  test "snapshot telemetry reports unknown freshness without inventing an age" do
    handler_id = "prefix-tags-snapshot-freshness-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach_many(
      handler_id,
      [
        [:serviceradar, :prefix_tags, :snapshot_age],
        [:serviceradar, :prefix_tags, :snapshot_freshness]
      ],
      fn event, measurements, metadata, _config ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    loader_name = :prefix_tags_snapshot_freshness_test

    pid =
      start_supervised!(
        {Loader, load_on_init: false, name: loader_name},
        id: loader_name
      )

    known_at = DateTime.shift(DateTime.utc_now(), second: -90)

    :sys.replace_state(pid, fn state ->
      %{
        state
        | sources: %{
            "manual" => %{snapshot_at: known_at},
            "provider" => %{snapshot_at: nil}
          }
      }
    end)

    send(pid, :emit_snapshot_ages)

    assert_receive {:telemetry, [:serviceradar, :prefix_tags, :snapshot_freshness], %{known: 1},
                    %{source: "manual"}}

    assert_receive {:telemetry, [:serviceradar, :prefix_tags, :snapshot_freshness], %{known: 0},
                    %{source: "provider"}}

    assert_receive {:telemetry, [:serviceradar, :prefix_tags, :snapshot_age],
                    %{age_seconds: age_seconds}, %{source: "manual"}}

    assert age_seconds >= 90

    refute_receive {:telemetry, [:serviceradar, :prefix_tags, :snapshot_age], _,
                    %{source: "provider"}}
  end

  test "status and preview lookup never wait on a slow reload" do
    test_pid = self()

    # The reload stays in flight until the test releases it, so a status or
    # lookup that waited on it could not finish at all.
    release = make_ref()

    slow_runner = fn state, target ->
      test_ref = Process.monitor(test_pid)
      send(test_pid, {:reload_started, target, self()})

      receive do
        ^release -> {state, :ok}
        {:DOWN, ^test_ref, :process, _pid, _reason} -> exit(:shutdown)
      end
    end

    loader_name = :prefix_tags_slow_reload_test

    pid =
      start_supervised!(
        {Loader, load_on_init: false, name: loader_name, reload_runner: slow_runner},
        id: loader_name
      )

    :sys.replace_state(pid, &Map.put(&1, :initial_boot_complete?, true))
    Loader.put_status_for_test(:sys.get_state(pid))
    Store.put_rows("manual", [%{prefix: "192.0.2.0/24", tags: ["role:fast"], source: "manual"}])

    # Trigger slow reload in background
    reload_task = Task.async(fn -> GenServer.call(pid, {:reload, "manual"}) end)

    assert_receive {:reload_started, "manual", runner}, 1_000

    # While the reload is held in flight, status and Preview.local_lookup answer.
    reader =
      Task.async(fn ->
        {Loader.status(pid).initial_boot_complete?, Preview.local_lookup("192.0.2.1")}
      end)

    assert {:ok, {true, {:ok, [%{tags: ["role:fast"]}]}}} =
             Task.yield(reader, 5_000) || Task.shutdown(reader)

    # Reload completes successfully
    send(runner, release)
    assert :ok = Task.await(reload_task, 2_000)
  end

  test "when reload raises, server stays up, readers keep previous snapshot, and callers get error reply" do
    test_pid = self()

    exploding_runner = fn _state, _target ->
      send(test_pid, :runner_called)
      raise RuntimeError, "prefix tags reload exploded"
    end

    loader_name = :prefix_tags_crash_recovery_test

    pid =
      start_supervised!(
        {Loader, load_on_init: false, name: loader_name, reload_runner: exploding_runner},
        id: loader_name
      )

    :sys.replace_state(pid, &Map.put(&1, :initial_boot_complete?, true))
    Loader.put_status_for_test(:sys.get_state(pid))
    Store.put_rows("manual", [%{prefix: "192.0.2.0/24", tags: ["role:stable"], source: "manual"}])

    assert {:ok, [%{tags: ["role:stable"]}]} = Preview.local_lookup("192.0.2.1")

    reload_task = Task.async(fn -> GenServer.call(pid, {:reload, "manual"}) end)

    assert_receive :runner_called, 1_000

    assert {:error, reason} = Task.await(reload_task, 2_000)
    assert inspect(reason) =~ "prefix tags reload exploded"

    assert Process.alive?(pid)

    assert {:ok, [%{tags: ["role:stable"]}]} = Preview.local_lookup("192.0.2.1")
    assert [%{tags: ["role:stable"]}] = Store.lookup("192.0.2.1", "manual")

    status = Loader.status(pid)
    assert status.initial_boot_complete? == true
    assert status.last_error =~ "prefix tags reload exploded"
  end

  test "a queued reload still runs after the in-flight reload crashes" do
    test_pid = self()

    runner = fn input_state, target ->
      send(test_pid, {:runner_called, target, self()})

      if target == "a" do
        receive do
          :release_a -> :ok
        after
          10_000 -> raise RuntimeError, "timed out waiting for :release_a"
        end

        raise RuntimeError, "target a exploded"
      else
        {input_state, :ok}
      end
    end

    loader_name = :prefix_tags_crash_chain_test

    pid =
      start_supervised!(
        {Loader, load_on_init: false, name: loader_name, reload_runner: runner},
        id: loader_name
      )

    :sys.replace_state(pid, &Map.put(&1, :initial_boot_complete?, true))

    task_a = Task.async(fn -> GenServer.call(pid, {:reload, "a"}) end)
    assert_receive {:runner_called, "a", runner_a_pid}, 1_000

    task_b = Task.async(fn -> GenServer.call(pid, {:reload, "b"}) end)

    queued? =
      Enum.any?(1..200, fn _ ->
        if Enum.any?(:sys.get_state(pid).waiters, fn {_from, t} -> t == "b" end) do
          true
        else
          Process.sleep(10)
          false
        end
      end)

    assert queued?, "reload B was never queued behind in-flight reload A"

    send(runner_a_pid, :release_a)

    assert {:error, reason} = Task.await(task_a, 5_000)
    assert inspect(reason) =~ "target a exploded"

    assert_receive {:runner_called, "b", _runner_b_pid}, 5_000
    assert :ok = Task.await(task_b, 5_000)

    assert Process.alive?(pid)
  end

  test "reload with a dead task supervisor replies error and keeps the server alive" do
    loader_name = :prefix_tags_dead_supervisor_test

    pid =
      start_supervised!(
        {Loader,
         load_on_init: false, name: loader_name, task_supervisor: :prefix_tags_dead_supervisor_xyz},
        id: loader_name
      )

    :sys.replace_state(pid, &Map.put(&1, :initial_boot_complete?, true))

    assert {:error, _reason} = GenServer.call(pid, {:reload, "manual"})
    assert Process.alive?(pid)
    assert {:error, _reason} = GenServer.call(pid, {:reload, "manual"})
    assert Process.alive?(pid)
  end
end

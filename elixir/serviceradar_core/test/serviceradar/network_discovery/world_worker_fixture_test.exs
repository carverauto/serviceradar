defmodule ServiceRadar.NetworkDiscovery.WorldWorkerFixtureTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Dgraph
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.HypervisorEnrichmentIngestor
  alias ServiceRadar.Inventory.MergeAudit
  alias ServiceRadar.Inventory.VirtualizationGuest
  alias ServiceRadar.Inventory.VirtualizationHost
  alias ServiceRadar.NetworkDiscovery.World
  alias ServiceRadar.NetworkDiscovery.WorldLayout
  alias ServiceRadar.NetworkDiscovery.WorldWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.TopologyAtlas

  require Ash.Query

  @moduletag :external
  @moduletag :world_worker_fixture

  test "real source pages publish atomically and a rebuild during execution schedules the missing snapshot" do
    prefix = "sr:world-fixture-#{Ash.UUID.generate()}"
    ids = Enum.map(1..504, &"#{prefix}-#{&1}")
    assert {:error, :not_ready} = World.active_manifest(scope())

    Enum.each(Enum.take(ids, 503), fn id ->
      assert :ok = Dgraph.upsert_device(%{id: id, hostname: "node.example.com"})
    end)

    inventory =
      Enum.map(Enum.take(ids, 503), &%{uid: &1, hostname: "inventory.example.com", type_id: 12})

    assert %Ash.BulkResult{status: :success} =
             Ash.bulk_create(inventory, Device, :create,
               actor: actor(),
               batch_size: 500,
               return_errors?: true
             )

    edges =
      Enum.map(0..501, fn index ->
        edge(Enum.at(ids, index), Enum.at(ids, rem(index + 1, 502)))
      end)

    parallel =
      Map.merge(edge(hd(ids), Enum.at(ids, 1)), %{
        if_name_ab: "eth7",
        if_name_ba: "eth9",
        if_index_ab: 7,
        if_index_ba: 9
      })

    edges = [parallel | edges]
    assert {:ok, timer} = WorldWorker.enqueue_reconcile(schedule_in: 900)
    assert DateTime.diff(timer.scheduled_at, DateTime.utc_now(), :second) > 800
    assert :ok = Dgraph.rebuild_canonical(edges)
    advanced = reconcile_job!()
    assert advanced.id == timer.id
    assert DateTime.compare(advanced.scheduled_at, DateTime.utc_now()) != :gt
    guest = saved_hosted_inventory!(hd(ids), Enum.at(ids, 1))

    guest
    |> Ash.Changeset.for_update(:update, %{observed_at: nil}, actor: actor())
    |> Ash.update!(actor: actor())

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    assert [] = hosted_projection(hd(ids))

    guest
    |> Ash.Changeset.for_update(:update, %{observed_at: ~U[2030-02-03 04:05:06Z]}, actor: actor())
    |> Ash.update!(actor: actor())

    assert {:ok, %{"guests_done" => true, "edges_done" => true}} =
             HypervisorEnrichmentIngestor.reconcile_hosted_topology()

    assert [%{"observed_at" => "2030-02-03T04:05:06Z", "target" => [%{"id" => host_uid}]}] =
             hosted_projection(hd(ids))

    assert host_uid == Enum.at(ids, 1)

    job = reconcile_job!()
    version = job.args["layout_version"]

    try do
      WorldLayout
      |> Ash.Changeset.for_create(:initialize_stage, %{
        layout_version: version,
        source_digest: "synthetic-pending",
        node_count: 0,
        relation_count: 0
      })
      |> Ash.create!(actor: actor())

      publish_while_source_changes(job, version, List.last(ids), edges)

      assert {:ok,
              %{
                generation: 1,
                node_count: 503,
                relation_count: 504,
                algorithm_version: "hierarchical-elk-radial-v3"
              }} =
               World.active_manifest(scope())

      assert {:ok, nil} = World.lookup_device(scope(), version, List.last(ids))
      before = placements()
      assert map_size(before) == 503
      assert Enum.all?(Map.values(before), &(&1.label == "inventory.example.com"))

      completed = Repo.get!(Oban.Job, job.id, prefix: "platform")
      assert completed.state == "completed"
      refute completed.args["observed_request"] == completed.meta["request_id"]
      assert {:ok, followup} = WorldWorker.ensure_scheduled()
      assert followup.id != job.id
      assert DateTime.diff(followup.scheduled_at, DateTime.utc_now(), :second) <= 1
      assert_drain_success(2)

      assert {:ok,
              %{generation: 2, layout_version: ^version, node_count: 504, relation_count: 504} =
                manifest} =
               World.active_manifest(scope())

      after_positions = placements()
      assert Map.take(after_positions, Map.keys(before)) == before

      {world, relations} = reload_world([500, 4], [500, 4])
      assert {:ok, %{node_count: 504, relation_count: 504}} = TopologyAtlas.world_info(world)
      assert {:ok, %{device_id: isolated}} = TopologyAtlas.search(world, Enum.at(ids, 502))
      assert isolated == Enum.at(ids, 502)

      assert Enum.count(relations, &(&1.source_id == hd(ids) and &1.target_id == Enum.at(ids, 1))) ==
               3

      assert %{last_seen: "2030-02-03T04:05:06Z"} =
               hosted_relation =
               Enum.find(relations, fn relation ->
                 relation.source_id == hd(ids) and relation.target_id == Enum.at(ids, 1) and
                   relation.evidence_class == "hosted-virtual"
               end)

      hosted_fields = [
        :relation_id,
        :source_id,
        :target_id,
        :evidence_class,
        :kind,
        :stale,
        :last_seen
      ]

      hosted_relation = Map.take(hosted_relation, hosted_fields)

      assert %{source_if_index: 7, target_if_index: 9} =
               Enum.find(relations, &(&1.source_if_name == "eth7"))

      assert {:ok, tile} = TopologyAtlas.tile(world, 0, 0, 0)

      # Interface identity is persisted across a cold cache reload, while an
      # index-only binding change must not alter the tile's geometry identity.
      assert :ok = Dgraph.rebuild_canonical([%{parallel | if_index_ab: 23} | tl(edges)])
      assert_drain_success()
      assert {:ok, %{generation: 3, source_digest: digest}} = World.active_manifest(scope())
      refute digest == manifest.source_digest
      {updated_world, updated_relations} = reload_world([500, 4], [500, 4])

      assert {:ok, %{node_count: 504, relation_count: 504}} =
               TopologyAtlas.world_info(updated_world)

      reloaded_hosted =
        Enum.find(updated_relations, &(&1.relation_id == hosted_relation.relation_id))

      assert Map.take(reloaded_hosted, hosted_fields) == hosted_relation

      assert %{source_if_index: 23, target_if_index: 9} =
               Enum.find(updated_relations, &(&1.source_if_name == "eth7"))

      assert {:ok, updated_tile} = TopologyAtlas.tile(updated_world, 0, 0, 0)
      assert updated_tile.revision == tile.revision
      verify_hosted_owner_lifecycle(guest, ids)
      verify_parent_relayout(ids)
    after
      cleanup(version, ids, job.id)
    end

    verify_million_device_persistence()
  end

  defp verify_parent_relayout(ids) do
    assert {:ok, previous} = World.active_manifest(scope())
    source = hd(ids)
    target = List.last(ids)
    assert :ok = Dgraph.rebuild_canonical([edge(source, target)])
    job = reconcile_job!()
    replacement = job.args["layout_version"]

    try do
      # Publish without queue acknowledgement, as when an executor exits after
      # activation but before Oban records completion.
      assert :ok = WorldWorker.perform(job)
      assert {:ok, current} = World.active_manifest(scope())
      assert current.layout_version == replacement
      refute current.layout_version == previous.layout_version
      assert current.generation == previous.generation + 1
      positions = placements()

      assert positions[source].parent_id == target or positions[target].parent_id == source

      assert %{rows: [["retired"]]} =
               Repo.query!(
                 "SELECT status FROM platform.topology_world_layouts WHERE layout_version = $1::uuid",
                 [Ecto.UUID.dump!(previous.layout_version)]
               )

      persisted = Repo.get!(Oban.Job, job.id, prefix: "platform")
      assert :ok = WorldWorker.perform(persisted)
      assert {:ok, ^current} = World.active_manifest(scope())

      next_target = Enum.at(ids, 20)
      assert :ok = Dgraph.rebuild_canonical([edge(source, next_target)])
      retry = Repo.get!(Oban.Job, job.id, prefix: "platform")
      assert {:snooze, 5} = WorldWorker.perform(retry)

      rotated = Repo.get!(Oban.Job, job.id, prefix: "platform")
      next_version = rotated.args["layout_version"]
      refute next_version == replacement
      assert rotated.args["mode"] == "reconcile"
      assert rotated.args["observed_request"] == retry.meta["request_id"]
      assert {:ok, ^current} = World.active_manifest(scope())
      assert placements() == positions

      assert_drain_success()
      drained = Repo.get!(Oban.Job, job.id, prefix: "platform")
      assert drained.state == "completed"
      assert drained.args["layout_version"] == next_version
      assert {:ok, latest} = World.active_manifest(scope())
      assert latest.layout_version == next_version
      assert latest.generation == current.generation + 1
      latest_positions = placements()

      assert latest_positions[source].parent_id == next_target or
               latest_positions[next_target].parent_id == source

      assert %{rows: [["retired"]]} =
               Repo.query!(
                 "SELECT status FROM platform.topology_world_layouts WHERE layout_version = $1::uuid",
                 [Ecto.UUID.dump!(replacement)]
               )
    after
      persisted = Repo.get!(Oban.Job, job.id, prefix: "platform")
      delete_layout(persisted.args["layout_version"])
      cleanup(replacement, ids, job.id)
    end
  end

  # The native hierarchy is a declared Bazel input, shared with the browser
  # acceptance. Persist and reload it through the production publication API;
  # counting generated rows alone would not prove the database path at scale.
  defp verify_million_device_persistence do
    path = Path.join(System.fetch_env!("TEST_TMPDIR"), "rust/topology-atlas/million_world.tsv")
    version = Ash.UUID.generate()

    metadata = %{
      source_digest: "invented-million-hierarchy",
      node_count: 1_000_000,
      relation_count: 2_000_000
    }

    positions = fixture_rows(path, "p", &fixture_position/1)
    relations = fixture_rows(path, "r", &fixture_relation/1)
    samples = positions |> Enum.take(3) |> Map.new(&{&1.device_id, {&1.x, &1.y}})

    IO.puts("WORLD_SCALE_PHASE persist")

    {persist_us, result, stage_transactions} =
      measure_transactions(fn ->
        World.stage_candidate(version, metadata, positions, relations)
      end)

    assert :ok = result
    # Staging commits bounded batches; one transaction holding the whole world
    # took minutes here and ran into the staging deadline under load.
    max_stage_transaction_ms = stage_transactions |> Enum.max() |> div(1000)
    assert length(stage_transactions) > 1_000
    assert max_stage_transaction_ms < 60_000
    {publish_us, result} = :timer.tc(fn -> World.activate_relayout(0, version) end)
    assert {:ok, %{node_count: 1_000_000, relation_count: 2_000_000}} = result

    for {table, expected} <- [
          {"topology_world_positions", 1_000_000},
          {"topology_world_relations", 2_000_000}
        ] do
      assert %{rows: [[^expected]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.#{table} WHERE layout_version = $1::uuid AND active",
                 [Ecto.UUID.dump!(version)]
               )
    end

    IO.puts("WORLD_SCALE_PHASE reload persist_ms=#{div(persist_us, 1000)}")

    handler = {__MODULE__, :reload_queries, make_ref()}
    event = Repo.config() |> Keyword.fetch!(:telemetry_prefix) |> Kernel.++([:query])

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _event, timings, metadata, owner ->
          query = metadata.query

          if String.contains?(query, "topology_world_") do
            rows =
              case metadata.result do
                {:ok, %{num_rows: count}} -> count
                _ -> 0
              end

            send(owner, {:reload_query, query, rows, timings})
          end
        end,
        self()
      )

    {reload_us, result} =
      try do
        :timer.tc(fn ->
          World.stream_active(nil, fn
            {:manifest, manifest}, nil ->
              TopologyAtlas.new_builder(manifest.layout_version, manifest.zmax)

            {:positions, rows}, builder ->
              :ok = TopologyAtlas.add_positions(builder, rows)
              {:ok, builder}

            {:relations, rows}, builder ->
              :ok = TopologyAtlas.add_relations(builder, rows)
              {:ok, builder}
          end)
        end)
      after
        :telemetry.detach(handler)
      end

    IO.puts("WORLD_RELOAD_QUERIES " <> Jason.encode!(reload_query_timings(%{})))
    assert {:ok, builder} = result
    {index_us, result} = :timer.tc(fn -> TopologyAtlas.finish_world(builder) end)
    assert {:ok, world} = result

    assert {:ok, %{node_count: 1_000_000, relation_count: 2_000_000}} =
             TopologyAtlas.world_info(world)

    for {id, {x, y}} <- samples do
      assert {:ok, %{x: ^x, y: ^y}} = TopologyAtlas.search(world, id)
    end

    {_id, {x, y}} = Enum.at(samples, 0)

    {query_us, result} =
      :timer.tc(fn -> TopologyAtlas.tile(world, 16, div(x, 256), div(y, 256)) end)

    assert {:ok, _tile} = result
    [_, peak_kib] = Regex.run(~r/^VmHWM:\s+(\d+) kB$/m, File.read!("/proc/self/status"))

    IO.puts(
      "WORLD_SCALE_MEASUREMENTS " <>
        Jason.encode!(%{
          persist_ms: div(persist_us, 1000),
          stage_transactions: length(stage_transactions),
          max_stage_transaction_ms: max_stage_transaction_ms,
          publish_ms: div(publish_us, 1000),
          reload_ms: div(reload_us, 1000),
          index_ms: div(index_us, 1000),
          high_zoom_query_us: query_us,
          beam_peak_resident_kib: String.to_integer(peak_kib)
        })
    )

    # The guarded lifecycle owns and drops this entire scratch database after
    # this final case. Do not spend another full write pass deleting its rows.
  end

  # Durations, in microseconds, of every transaction the calling process commits
  # or rolls back while `fun` runs.
  defp measure_transactions(fun) do
    owner = self()
    handler = {__MODULE__, :stage_transactions, make_ref()}
    event = Repo.config() |> Keyword.fetch!(:telemetry_prefix) |> Kernel.++([:query])

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _event, _timings, metadata, owner ->
          if self() == owner do
            case metadata.query |> to_string() |> String.downcase() do
              "begin" ->
                send(owner, {:stage_transaction, :begin, System.monotonic_time()})

              done when done in ["commit", "rollback"] ->
                send(owner, {:stage_transaction, :end, System.monotonic_time()})

              _query ->
                :ok
            end
          end
        end,
        owner
      )

    {elapsed_us, result} =
      try do
        :timer.tc(fun)
      after
        :telemetry.detach(handler)
      end

    {elapsed_us, result, transaction_durations([], nil)}
  end

  defp transaction_durations(durations, started) do
    receive do
      {:stage_transaction, :begin, at} ->
        transaction_durations(durations, at)

      {:stage_transaction, :end, at} when is_integer(started) ->
        duration = System.convert_time_unit(at - started, :native, :microsecond)
        transaction_durations([duration | durations], nil)
    after
      0 -> durations
    end
  end

  # Ecto query shapes contain placeholders; never include parameter or row values.
  defp reload_query_timings(totals) do
    receive do
      {:reload_query, query, rows, timings} ->
        sample =
          Map.get(totals, query, %{
            queries: 0,
            rows: 0,
            query_us: 0,
            decode_us: 0,
            queue_us: 0,
            max_query_us: 0
          })

        query_us =
          System.convert_time_unit(Map.get(timings, :query_time, 0), :native, :microsecond)

        decode_us =
          System.convert_time_unit(Map.get(timings, :decode_time, 0), :native, :microsecond)

        queue_us =
          System.convert_time_unit(Map.get(timings, :queue_time, 0), :native, :microsecond)

        sample = %{
          sample
          | queries: sample.queries + 1,
            rows: sample.rows + rows,
            query_us: sample.query_us + query_us,
            decode_us: sample.decode_us + decode_us,
            queue_us: sample.queue_us + queue_us,
            max_query_us: max(sample.max_query_us, query_us)
        }

        reload_query_timings(Map.put(totals, query, sample))
    after
      0 -> totals
    end
  end

  defp fixture_rows(path, kind, decoder) do
    path
    |> File.stream!()
    |> Stream.filter(&String.starts_with?(&1, kind <> "\t"))
    |> Stream.map(&(&1 |> String.trim_trailing("\n") |> String.split("\t") |> decoder.()))
  end

  defp fixture_position(["p", id, label, x, y, zoom, parent, component, z, cx, cy, depth]) do
    %{
      device_id: id,
      label: label,
      x: String.to_integer(x),
      y: String.to_integer(y),
      min_zoom: String.to_integer(zoom),
      parent_id: if(parent == "", do: nil, else: parent),
      component_id: component,
      component_z: String.to_integer(z),
      component_x: String.to_integer(cx),
      component_y: String.to_integer(cy),
      placement_depth: String.to_integer(depth),
      active: true
    }
  end

  defp fixture_relation(["r", id, source, target]) do
    %{
      relation_id: id,
      source_id: source,
      target_id: target,
      evidence_class: "direct-physical",
      active: true
    }
  end

  defp publish_while_source_changes(job, version, new_id, edges) do
    owner = self()

    locker =
      Task.async(fn ->
        Repo.transaction(
          fn ->
            %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")

            Repo.query!(
              "SELECT layout_version FROM platform.topology_world_layouts WHERE layout_version = $1::uuid FOR UPDATE",
              [Ecto.UUID.dump!(version)]
            )

            send(owner, {:stage_locked, backend})

            receive do
              :release -> :ok
            after
              120_000 -> raise "fixture stage lock was not released"
            end
          end,
          timeout: 150_000
        )
      end)

    try do
      assert_receive {:stage_locked, locker_backend}, 10_000

      worker =
        Task.async(fn ->
          Repo.checkout(
            fn ->
              %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
              send(owner, {:worker_backend, backend})

              Oban.drain_queue(
                queue: :topology_world,
                with_limit: 1,
                with_scheduled: DateTime.utc_now()
              )
            end,
            timeout: 180_000
          )
        end)

      try do
        assert_receive {:worker_backend, worker_backend}, 10_000

        assert_blocked(
          worker_backend,
          locker_backend,
          System.monotonic_time(:millisecond) + 60_000
        )

        executing = Repo.get!(Oban.Job, job.id, prefix: "platform")
        assert executing.state == "executing"
        assert executing.args["observed_request"] == job.meta["request_id"]
        assert :ok = Dgraph.upsert_device(%{id: new_id, hostname: "added.example.com"})
        assert :ok = Dgraph.rebuild_canonical(edges)
        assert reconcile_job!().id == job.id
        send(locker.pid, :release)
        assert {:ok, :ok} = Task.await(locker, 10_000)

        assert %{success: 1, failure: 0, snoozed: 0, discard: 0, cancelled: 0} =
                 Task.await(worker, 120_000)
      after
        send(locker.pid, :release)
        Task.shutdown(worker, :brutal_kill)
      end
    after
      send(locker.pid, :release)
      Task.shutdown(locker, :brutal_kill)
    end
  end

  defp assert_blocked(worker, locker, deadline) do
    %{rows: [[blocked]]} =
      Repo.query!(
        "SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = $1 AND wait_event_type = 'Lock' AND $2 = ANY(pg_blocking_pids(pid)))",
        [worker, locker]
      )

    cond do
      blocked ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("actual worker did not reach the owned stage lock after reading its source")

      true ->
        Process.sleep(20)
        assert_blocked(worker, locker, deadline)
    end
  end

  defp assert_drain_success(expected \\ 1) do
    assert %{success: ^expected, failure: 0, snoozed: 0, discard: 0, cancelled: 0} =
             Oban.drain_queue(
               queue: :topology_world,
               with_limit: expected,
               with_scheduled: DateTime.utc_now()
             )
  end

  defp reconcile_job! do
    Repo.one!(
      from(job in Oban.Job,
        where:
          job.worker == ^Oban.Worker.to_string(WorldWorker) and
            fragment("? ->> 'mode'", job.args) == "reconcile" and
            job.state in ["available", "scheduled", "executing", "retryable"]
      ),
      prefix: "platform"
    )
  end

  defp placements do
    assert {:ok, placements} =
             World.stream_active(%{}, fn
               {:positions, rows}, acc ->
                 {:ok,
                  Enum.reduce(
                    rows,
                    acc,
                    &Map.put(
                      &2,
                      &1.device_id,
                      Map.take(&1, [
                        :x,
                        :y,
                        :label,
                        :min_zoom,
                        :parent_id,
                        :component_id,
                        :component_z,
                        :component_x,
                        :component_y,
                        :placement_depth
                      ])
                    )
                  )}

               _event, acc ->
                 {:ok, acc}
             end)

    placements
  end

  defp reload_world(position_sizes, relation_sizes) do
    assert {:ok, state} =
             World.stream_active(%{position_sizes: [], relation_sizes: [], relations: []}, fn
               {:manifest, manifest}, acc ->
                 assert {:ok, builder} =
                          TopologyAtlas.new_builder(manifest.layout_version, manifest.zmax)

                 {:ok, Map.put(acc, :builder, builder)}

               {:positions, rows}, acc ->
                 assert :ok = TopologyAtlas.add_positions(acc.builder, rows)
                 {:ok, %{acc | position_sizes: acc.position_sizes ++ [length(rows)]}}

               {:relations, rows}, acc ->
                 assert :ok = TopologyAtlas.add_relations(acc.builder, rows)

                 {:ok,
                  %{
                    acc
                    | relation_sizes: acc.relation_sizes ++ [length(rows)],
                      relations: acc.relations ++ rows
                  }}
             end)

    assert state.position_sizes == position_sizes
    assert state.relation_sizes == relation_sizes
    assert {:ok, world} = TopologyAtlas.finish_world(state.builder)
    {world, state.relations}
  end

  defp edge(source, target) do
    %{
      source: source,
      target: target,
      kind: :canonical_topology,
      protocol: "lldp",
      evidence_class: "direct-physical",
      if_name_ab: "eth1",
      if_name_ba: "eth2",
      if_index_ab: 1,
      if_index_ba: 2,
      last_seen: "2030-01-02T00:00:00Z"
    }
  end

  defp verify_hosted_owner_lifecycle(guest, ids) do
    source = hd(ids)
    original_host = Enum.at(ids, 1)
    assert [%{"observed_at" => "2030-02-03T04:05:06Z"}] = hosted_projection(source)

    verify_hosted_audit_ancestry(source, original_host, Enum.slice(ids, 4, 2))

    # Aging is retained by an unchanged owner; repair must not manufacture a
    # fresh observation. This is the production NIF/Dgraph boundary.
    assert {:ok, _} = Dgraph.prune_stale("2031-01-01T00:00:00Z", ["HOSTED_ON"])
    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()

    assert [%{"stale" => true, "observed_at" => "2030-02-03T04:05:06Z"}] =
             hosted_projection(source)

    guest
    |> Ash.Changeset.for_update(:update, %{observed_at: nil}, actor: actor())
    |> Ash.update!(actor: actor())

    original_host
    |> guest_host!()
    |> Ash.Changeset.for_update(:update, %{observed_at: ~U[2032-02-03 04:05:06Z]}, actor: actor())
    |> Ash.update!(actor: actor())

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()

    assert [%{"stale" => true, "observed_at" => "2030-02-03T04:05:06Z"}] =
             hosted_projection(source)

    guest
    |> Ash.Changeset.for_update(:update, %{observed_at: ~U[2030-02-03 04:05:06Z]}, actor: actor())
    |> Ash.update!(actor: actor())

    # A sibling ingestor's relationship survives every inventory retirement.
    assert :ok =
             Dgraph.upsert_edge(%{
               source: source,
               target: original_host,
               kind: :hosted_on,
               protocol: "virtualization_inventory",
               evidence_class: "hosted-virtual",
               ingestor: "synthetic-independent-owner",
               last_seen: "2030-02-03T04:05:06Z"
             })

    guest =
      guest
      |> Ash.Changeset.for_update(:update, %{host_id: nil}, actor: actor())
      |> Ash.update!(actor: actor())

    # Failed projection reads do not infer deletion, even after owner removal.
    dgraph_url = System.fetch_env!("DGRAPH_URL")

    try do
      System.put_env("DGRAPH_URL", "invalid://synthetic-unavailable")
      assert {:error, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    after
      System.put_env("DGRAPH_URL", dgraph_url)
    end

    assert [_] = hosted_projection(source)
    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    assert [] = hosted_projection(source)

    assert {:ok, %{"edges" => [_]}} =
             Dgraph.query(
               "{ edges(func: eq(topo.ingestor, \"synthetic-independent-owner\")) { uid } }"
             )

    guest =
      guest
      |> Ash.Changeset.for_update(:update, %{host_id: guest_host!(original_host).id},
        actor: actor()
      )
      |> Ash.update!(actor: actor())

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    assert [_] = hosted_projection(source)

    Repo.query!(
      "UPDATE platform.virtualization_guests SET identity_state = 'quarantined' WHERE id = $1::uuid",
      [
        Ecto.UUID.dump!(guest.id)
      ]
    )

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    assert [] = hosted_projection(source)

    Repo.query!(
      "UPDATE platform.virtualization_guests SET identity_state = 'legacy' WHERE id = $1::uuid",
      [
        Ecto.UUID.dump!(guest.id)
      ]
    )

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    assert [_] = hosted_projection(source)
    other_guest = saved_hosted_inventory!(Enum.at(ids, 2), Enum.at(ids, 3))

    guest =
      guest
      |> Ash.Changeset.for_update(
        :update,
        %{host_id: other_guest.host_id, observed_at: ~U[2032-02-03 04:05:06Z]},
        actor: actor()
      )
      |> Ash.update!(actor: actor())

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()

    assert [%{"target" => [%{"id" => new_host}], "observed_at" => "2032-02-03T04:05:06Z"}] =
             hosted_projection(source)

    assert new_host == Enum.at(ids, 3)

    guest =
      guest
      |> Ash.Changeset.for_update(
        :update,
        %{host_id: guest_host!(original_host).id, observed_at: ~U[2030-02-03 04:05:06Z]},
        actor: actor()
      )
      |> Ash.update!(actor: actor())

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()

    assert [%{"target" => [%{"id" => ^new_host}], "observed_at" => "2032-02-03T04:05:06Z"}] =
             hosted_projection(source)

    guest =
      guest
      |> Ash.Changeset.for_update(
        :update,
        %{host_id: other_guest.host_id, observed_at: ~U[2032-02-03 04:05:06Z]},
        actor: actor()
      )
      |> Ash.update!(actor: actor())

    # Retirement from an older scan cannot delete the newly reparented row.
    assert :ok = Dgraph.retire_hosted_edge(source, original_host, "2030-02-03T04:05:06Z")
    assert [_] = hosted_projection(source)

    device =
      Device
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(uid == ^new_host)
      |> Ash.read_one!(actor: actor())

    device
    |> Ash.Changeset.for_update(:soft_delete, %{deleted_reason: "synthetic-fixture"},
      actor: actor()
    )
    |> Ash.update!(actor: actor())

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    assert [] = hosted_projection(source)

    # Keep the tombstone-inclusive query through the atomic write; a record
    # update rebuilds its query from the primary read, which excludes deleted rows.
    assert %Ash.BulkResult{
             status: :success,
             records: [%Device{uid: ^new_host, deleted_at: nil}]
           } =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(uid == ^new_host)
             |> Ash.bulk_update(:restore, %{},
               actor: actor(),
               return_records?: true,
               return_errors?: true,
               strategy: [:atomic, :stream]
             )

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    assert [_] = hosted_projection(source)
    host = guest_host!(new_host)

    Repo.query!(
      "UPDATE platform.virtualization_hosts SET identity_state = 'quarantined' WHERE id = $1::uuid",
      [
        Ecto.UUID.dump!(host.id)
      ]
    )

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    assert [] = hosted_projection(source)

    Repo.query!(
      "UPDATE platform.virtualization_hosts SET identity_state = 'legacy' WHERE id = $1::uuid",
      [
        Ecto.UUID.dump!(host.id)
      ]
    )

    # An unbound host is a valid inventory record but not a valid topology
    # owner; a nonexistent device UID would violate the foreign key first.
    host
    |> Ash.Changeset.for_update(:update, %{device_uid: nil}, actor: actor())
    |> Ash.update!(actor: actor())

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    assert [] = hosted_projection(source)
    host = Ash.get!(VirtualizationHost, host.id, actor: actor())

    host
    |> Ash.Changeset.for_update(:update, %{device_uid: new_host}, actor: actor())
    |> Ash.update!(actor: actor())

    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    assert [_] = hosted_projection(source)
    Ash.destroy!(Ash.get!(VirtualizationGuest, guest.id, actor: actor()), actor: actor())
    assert {:ok, _} = HypervisorEnrichmentIngestor.reconcile_hosted_topology()
    assert [] = hosted_projection(source)

    Ash.destroy!(other_guest, actor: actor())

    # A full page resumes at its checkpoint, without recursively reading the
    # second page. Retry of the first page is idempotent at the graph boundary.
    host = guest_host!(original_host)

    rows =
      ids
      |> Enum.reject(&(&1 == original_host))
      |> Enum.take(501)
      |> Enum.map(
        &%{
          provider: "topology-world-fixture",
          provider_ref: "synthetic-bounded-#{&1}",
          host_id: host.id,
          device_uid: &1,
          guest_type: "vm"
        }
      )

    assert %Ash.BulkResult{status: :success} =
             Ash.bulk_create(rows, VirtualizationGuest, :create,
               actor: actor(),
               batch_size: 500,
               return_errors?: true
             )

    omitted_guest =
      VirtualizationGuest
      |> Ash.Query.for_read(:read)
      |> Ash.Query.sort(id: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(actor: actor())

    assert :ok =
             Dgraph.replace_hosted_edge(%{
               source: omitted_guest.device_uid,
               target: original_host,
               kind: :hosted_on,
               protocol: "virtualization_inventory",
               evidence_class: "hosted-virtual",
               ingestor: "hypervisor_enrichment_v1",
               last_seen: "2030-02-03T04:05:06Z"
             })

    repair = %{"mode" => "hosted_repair"} |> WorldWorker.new() |> Oban.insert!()
    assert {:snooze, 1} = WorldWorker.perform(repair)
    assert [_] = hosted_projection(omitted_guest.device_uid)
    persisted = Repo.get!(Oban.Job, repair.id, prefix: "platform")
    assert %{"guests_done" => false} = checkpoint = persisted.args["checkpoint"]
    assert {:snooze, 1} = WorldWorker.perform(repair)
    retry_job = Repo.get!(Oban.Job, repair.id, prefix: "platform")
    assert retry_job.args["checkpoint"]["guests_cursor"] == checkpoint["guests_cursor"]
    assert :ok = WorldWorker.perform(persisted)
    resumed = Repo.get!(Oban.Job, repair.id, prefix: "platform")
    assert resumed.args["checkpoint"]["guests_done"]
    assert resumed.args["checkpoint"]["edges_done"]
    # Direct perform/1 writes the checkpoint and leaves the row available.
    # The queue drains the oldest available job, and the parent-tree case
    # that follows has one slot, so the engine must complete this repair first.
    assert resumed.state == "available"
    assert_drain_success()
    assert Repo.get!(Oban.Job, repair.id, prefix: "platform").state == "completed"
    assert reconcile_job!().id != repair.id
  end

  defp verify_hosted_audit_ancestry(source, host, [first, second]) do
    # Repeated historical events must neither consume the unique-identity cap
    # nor keep a previously visited identity in the next ancestry frontier.
    # An owner set too wide for one read is owned by
    # ContainedDgraphProjectionTest, which runs on every pull request.
    histories = [
      List.duplicate({first, source}, 501),
      List.duplicate({first, source}, 2) ++
        List.duplicate({second, first}, 2) ++ List.duplicate({source, second}, 2)
    ]

    for history <- histories do
      try do
        rows =
          Enum.map(history, fn {from, to} ->
            %{
              from_device_id: from,
              to_device_id: to,
              reason: "manual_merge",
              source: "synthetic-hosted-ancestry"
            }
          end)

        assert %Ash.BulkResult{status: :success} =
                 Ash.bulk_create(rows, MergeAudit, :record, actor: actor(), return_errors?: true)

        assert {:ok, %{"guests_done" => true, "edges_done" => true, "edges_unresolved" => 0}} =
                 HypervisorEnrichmentIngestor.reconcile_hosted_topology()

        assert [%{"target" => [%{"id" => ^host}], "observed_at" => "2030-02-03T04:05:06Z"}] =
                 hosted_projection(source)
      after
        # MergeAudit is an Ash resource, not an Ecto schema. Remove only this
        # case's invented events; leave every other audit row in the clone.
        Repo.query!(
          "DELETE FROM platform.merge_audit WHERE source = $1",
          ["synthetic-hosted-ancestry"]
        )
      end
    end
  end

  defp guest_host!(uid) do
    VirtualizationHost
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(device_uid == ^uid)
    |> Ash.read_one!(actor: actor())
  end

  defp hosted_projection(source) do
    assert {:ok, %{"edges" => edges}} =
             Dgraph.query(
               "{ source(func: eq(device.id, #{Jason.encode!(source)})) { s as uid } edges(func: eq(topo.ingestor, \"hypervisor_enrichment_v1\")) @filter(uid_in(topo.src, uid(s))) { uid stale: topo.stale observed_at: topo.last_seen target: topo.dst { id: device.id } } }"
             )

    edges
  end

  defp saved_hosted_inventory!(guest_uid, host_uid) do
    observed_at = ~U[2030-02-03 04:05:06Z]
    suffix = Ash.UUID.generate()
    provider = "topology-world-fixture"
    host_ref = "synthetic-host-#{suffix}"

    host =
      VirtualizationHost
      |> Ash.Changeset.for_create(
        :create,
        %{
          provider: provider,
          provider_ref: host_ref,
          device_uid: host_uid,
          name: "synthetic-host",
          observed_at: observed_at
        },
        actor: actor()
      )
      |> Ash.create!(actor: actor())

    VirtualizationGuest
    |> Ash.Changeset.for_create(
      :create,
      %{
        provider: provider,
        provider_ref: "synthetic-guest-#{suffix}",
        host_id: host.id,
        device_uid: guest_uid,
        name: "synthetic-guest",
        guest_type: "vm",
        observed_at: observed_at
      },
      actor: actor()
    )
    |> Ash.create!(actor: actor())
  end

  defp delete_layout(version) do
    Repo.query!(
      "DELETE FROM platform.topology_world_head WHERE active_layout_version = $1::uuid",
      [
        Ecto.UUID.dump!(version)
      ]
    )

    Repo.query!("DELETE FROM platform.topology_world_relations WHERE layout_version = $1::uuid", [
      Ecto.UUID.dump!(version)
    ])

    Repo.query!("DELETE FROM platform.topology_world_positions WHERE layout_version = $1::uuid", [
      Ecto.UUID.dump!(version)
    ])

    Repo.query!("DELETE FROM platform.topology_world_layouts WHERE layout_version = $1::uuid", [
      Ecto.UUID.dump!(version)
    ])
  end

  defp cleanup(version, ids, first_job_id) do
    delete_layout(version)

    Repo.delete_all(
      from(job in Oban.Job,
        where: job.worker == ^Oban.Worker.to_string(WorldWorker) and job.id >= ^first_job_id
      ),
      prefix: "platform"
    )

    Repo.query!("DELETE FROM platform.virtualization_guests WHERE device_uid = ANY($1::text[])", [
      ids
    ])

    Repo.query!("DELETE FROM platform.virtualization_hosts WHERE device_uid = ANY($1::text[])", [
      ids
    ])

    ServiceRadar.TestSupport.delete_device_fixtures!(ids)

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM platform.topology_world_layouts WHERE layout_version = $1::uuid",
               [
                 Ecto.UUID.dump!(version)
               ]
             )

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM platform.ocsf_devices WHERE uid = ANY($1::text[])",
               [ids]
             )

    refute Repo.exists?(
             from(job in Oban.Job,
               where:
                 job.worker == ^Oban.Worker.to_string(WorldWorker) and job.id >= ^first_job_id
             ),
             prefix: "platform"
           )

    assert {:error, :not_ready} = World.active_manifest(scope())
  end

  defp actor, do: SystemActor.system(:topology_world_fixture)
  defp scope, do: %{actor: actor()}
end

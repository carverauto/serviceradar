defmodule ServiceRadar.Inventory.Identity.SourceRetirementQueryWorkTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ServiceRadar.TestSupport.SourceRetirementFixtures

  alias ServiceRadar.Inventory.Remediation.SourceIdentityRepair
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  @prefix "platform"

  @unguarded unguarded_settings()

  # The most rows a step may read per record of the instance, from the tables below. The steps
  # read 4 to 14 here, and a statement that reads a table once per row of another reads in
  # proportion to n: about 100 or more per record at the test's n of 400, even where it stops at
  # the first match.
  @reads_per_record 75

  @counted_tables ~w(
    ocsf_devices
    device_identifiers
    device_source_observations
    source_identifier_absences
  )

  @doc false
  def record_step_query(
        _event,
        _measurements,
        %{query: query, params: params, result: {:ok, _}},
        {parent, ref}
      ) do
    if self() == parent and step_query?(query) do
      send(parent, {ref, query, params})
    end
  end

  def record_step_query(_event, _measurements, _metadata, _config), do: :ok

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, new_instance()}
  end

  describe "query work" do
    # A join that reads one table once per row of another goes unseen while the planner's
    # estimates are right, and is chosen when they are wrong, as they are for the rows an
    # activation has just written. With every join a nested loop and no inner side kept in
    # memory, such a join reads its inner table again for each outer row, and linear_reads/3
    # sees it.
    @tag timeout: 300_000
    test "counting, the dry run and a pass read rows in proportion to the instance", ctx do
      own_transaction!(ctx)
      n = 400
      records = bulk_armis_records(ctx, n)
      {present, absent} = Enum.split(records, div(n, 2))
      nested_loops_only()

      linear_reads(n, "collection 1", fn -> collect(ctx, 1, records, hours: 0) end)

      for k <- 2..4 do
        linear_reads(n, "collection #{k}", fn -> collect(ctx, k, present, hours: k) end)
      end

      assert {:ok, %{retirable_count: retirable}} =
               linear_reads(n, "dry run", fn ->
                 SourceIdentityRepair.dry_run("armis", ctx.inst,
                   settings: @unguarded,
                   now: DateTime.shift(ctx.t0, hour: 30)
                 )
               end)

      assert retirable == length(absent)

      # A pass retires an id only after T of absence, by which time a deployment's inventory has
      # been analyzed. The table sizes ANALYZE records outlive the test's transaction; its column
      # statistics do not.
      Repo.query!("ANALYZE platform.ocsf_devices, platform.device_identifiers")

      assert {:ok, %{retired: retired, failed: 0}} =
               linear_reads(n, "retirement pass", fn -> retire(ctx, 30, @unguarded) end)

      assert retired == length(absent)

      expected = Enum.map(present, &{&1.source_id, &1.uid})
      assert Enum.sort(holders(ctx, records)) == Enum.sort(expected)
    end
  end

  # Query all fixture IDs so a reassigned absent ID also fails. Keep duplicate rows visible.
  defp holders(ctx, records) do
    ids = Enum.map(records, & &1.source_id)

    Repo.all(
      from(di in "device_identifiers",
        where:
          di.partition == ^ctx.id_partition and di.identifier_type == "armis_device_id" and
            di.identifier_value in ^ids,
        select: {di.identifier_value, di.device_id}
      ),
      prefix: @prefix
    )
  end

  # n records holding one Armis id each, written in two statements rather than through the
  # actions, which would take most of the test's time.
  defp bulk_armis_records(ctx, n) do
    t0 = DateTime.to_naive(ctx.t0)

    records =
      Enum.map(1..n, &%{uid: "sr:" <> Ecto.UUID.generate(), source_id: "#{ctx.n}0#{&1}"})

    {^n, _} = Repo.insert_all("ocsf_devices", Enum.map(records, &%{uid: &1.uid}), prefix: @prefix)

    identifiers =
      Enum.map(records, fn record ->
        %{
          device_id: record.uid,
          identifier_type: "armis_device_id",
          identifier_value: record.source_id,
          partition: ctx.id_partition,
          confidence: "strong",
          source: "test",
          first_seen: t0,
          last_seen: t0
        }
      end)

    {^n, _} = Repo.insert_all("device_identifiers", identifiers, prefix: @prefix)
    records
  end

  # A serial test shares its transaction with every application process (`ServiceRadar.DataCase`).
  # The test therefore checks out a sandboxed connection of its own, held as long as the test's
  # tag allows, so no other process runs under nested_loops_only/0.
  defp own_transaction!(ctx) do
    opts =
      case TestSupport.sandbox_ownership_timeout(ctx) do
        nil -> []
        timeout -> [ownership_timeout: timeout]
      end

    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo, opts)
  end

  # For the rest of the test's transaction, every join is a nested loop and no inner side is
  # materialized. A lookup an index can serve also goes through it: the test's tables are a few
  # pages each, small enough that reading one in full looks cheaper than a single index lookup,
  # which is not true of a deployment's tables. Every statement is planned under these settings,
  # the foreign key checks included, rather than from a plan cached earlier in the session.
  defp nested_loops_only do
    for setting <- ~w(enable_hashjoin enable_mergejoin enable_material enable_seqscan) do
      Repo.query!("SET LOCAL #{setting} = off")
    end

    Repo.query!("SET LOCAL plan_cache_mode = force_custom_plan")
  end

  # Runs `fun`, measuring the rows its own statements read from @counted_tables by replaying
  # them under EXPLAIN (ANALYZE, FORMAT JSON) from a savepoint taken before `fun`. Each scan
  # node on a counted table contributes its Actual Rows plus any Rows Removed by Filter or Index
  # Recheck across all Actual Loops, including index-only scans on all-visible pages while
  # ignoring dead index entries from rolled-back transactions and queries from other processes.
  defp linear_reads(n, step, fun) do
    parent = self()
    ref = make_ref()
    handler_id = "source-retirement-step-reads-#{System.unique_integer([:positive])}"
    Repo.query!("SAVEPOINT measured_step", [], sandbox_subtransaction: false)

    :ok =
      :telemetry.attach(
        handler_id,
        [:service_radar, :repo, :query],
        &__MODULE__.record_step_query/4,
        {parent, ref}
      )

    result =
      try do
        fun.()
      after
        :telemetry.detach(handler_id)
      end

    queries = collect_step_queries(ref, [])
    Repo.query!("ROLLBACK TO SAVEPOINT measured_step", [], sandbox_subtransaction: false)

    # Replay every statement with its own parameters. Reuse the parse of
    # repeated SQL, keeping force_custom_plan and EXPLAIN ANALYZE on each call.
    # The step already owns a savepoint and any replay error fails the test.
    read =
      Enum.reduce(queries, 0, fn {query, params}, acc ->
        %{rows: [[[plan]]]} =
          Repo.query!(
            "EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF, FORMAT JSON) " <> query,
            params,
            cache_statement: "retirement_explain_" <> sha(query),
            sandbox_subtransaction: false
          )

        acc + plan_rows_read(Map.fetch!(plan, "Plan"))
      end)

    Repo.query!("RELEASE SAVEPOINT measured_step", [], sandbox_subtransaction: false)
    assert read >= n, "#{step} read #{read} rows for #{n} records: the counters are not counting"

    assert read <= @reads_per_record * n,
           "#{step} read #{read} rows for #{n} records, over #{@reads_per_record} per record"

    result
  end

  defp step_query?(query) do
    trimmed = String.trim_leading(query)

    cond do
      String.starts_with?(trimmed, "EXPLAIN") ->
        false

      String.starts_with?(trimmed, "SELECT") ->
        String.contains?(query, @counted_tables)

      Enum.any?(~w(INSERT UPDATE DELETE WITH), &String.starts_with?(trimmed, &1)) ->
        true

      true ->
        false
    end
  end

  defp collect_step_queries(ref, acc) do
    receive do
      {^ref, query, params} -> collect_step_queries(ref, [{query, params} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp plan_rows_read(plan_node) do
    child_reads =
      plan_node
      |> Map.get("Plans", [])
      |> Enum.map(&plan_rows_read/1)
      |> Enum.sum()

    own_reads =
      if Map.get(plan_node, "Node Type") != "ModifyTable" and
           Map.get(plan_node, "Relation Name") in @counted_tables do
        loops = Map.get(plan_node, "Actual Loops", 1)

        rows =
          Map.get(plan_node, "Actual Rows", 0) +
            Map.get(plan_node, "Rows Removed by Filter", 0) +
            Map.get(plan_node, "Rows Removed by Index Recheck", 0)

        round(loops * rows)
      else
        0
      end

    own_reads + child_reads
  end
end

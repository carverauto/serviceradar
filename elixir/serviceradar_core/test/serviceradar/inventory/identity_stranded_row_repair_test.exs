defmodule ServiceRadar.Inventory.IdentityStrandedRowRepairTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.Identity.StrandedRowInventory
  alias ServiceRadar.Inventory.IdentityStrandedRowRepair
  alias ServiceRadar.Jobs.TimeLimit

  @moduletag :db_free

  describe "validate_args/1 safety rails" do
    test "defaults to dry_run across all 24 reassignable tables in canonical order" do
      assert {:ok, config} = IdentityStrandedRowRepair.validate_args(%{})
      assert config.mode == :dry_run
      assert config.confirm_apply == false
      assert config.batch_size == 500
      assert config.pause_ms == 250
      assert config.max_batches_per_job == 50
      assert config.cursor == %{}
      assert config.completed_tables == []

      table_names = Enum.map(config.tables, & &1.table)
      assert table_names == Enum.map(StrandedRowInventory.reassignable_entries(), & &1.table)
      assert length(table_names) == 24
      assert "platform.declarative_check_instances" in table_names
      assert "platform.declarative_check_edge_observations" in table_names

      state_idx = Enum.find_index(table_names, &(&1 == "platform.stateful_alert_rule_states"))
      alerts_idx = Enum.find_index(table_names, &(&1 == "platform.alerts"))
      assert state_idx < alerts_idx
    end

    test "refuses apply unless confirm_apply is strict boolean true" do
      for missing_or_falsy <- [
            %{},
            %{"confirm_apply" => false},
            %{"confirm_apply" => nil},
            %{"confirm_apply" => "true"},
            %{"confirm_apply" => 1}
          ] do
        args = Map.put(missing_or_falsy, "mode", "apply")

        assert {:error, :apply_confirmation_required} =
                 IdentityStrandedRowRepair.validate_args(args)
      end

      assert {:ok, %{mode: :apply, confirm_apply: true}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "mode" => "apply",
                 "confirm_apply" => true
               })
    end

    test "enforces JSON-compatible string keys, string modes, and rejects removed tables arg" do
      assert {:error, {:invalid_arg_key, :mode}} =
               IdentityStrandedRowRepair.validate_args(%{mode: "dry_run"})

      assert {:error, {:invalid_arg_key, :confirm_apply}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "mode" => "apply",
                 confirm_apply: true
               })

      assert {:error, {:invalid_arg_key, "tables"}} =
               IdentityStrandedRowRepair.validate_args(%{"tables" => ["platform.alerts"]})

      assert {:error, {:invalid_mode, :apply}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "mode" => :apply,
                 "confirm_apply" => true
               })

      assert {:error, {:invalid_mode, "force"}} =
               IdentityStrandedRowRepair.validate_args(%{"mode" => "force"})

      assert {:error, {:invalid_args, :nope}} = IdentityStrandedRowRepair.validate_args(:nope)
    end

    test "enforces bounds on batch_size, pause_ms, and max_batches_per_job" do
      assert {:ok, %{batch_size: 1}} =
               IdentityStrandedRowRepair.validate_args(%{"batch_size" => 1})

      assert {:ok, %{batch_size: 2_000}} =
               IdentityStrandedRowRepair.validate_args(%{"batch_size" => 2_000})

      assert {:error, {:invalid_batch_size, 0}} =
               IdentityStrandedRowRepair.validate_args(%{"batch_size" => 0})

      assert {:error, {:invalid_batch_size, 2_001}} =
               IdentityStrandedRowRepair.validate_args(%{"batch_size" => 2_001})

      assert {:error, {:invalid_batch_size, "100"}} =
               IdentityStrandedRowRepair.validate_args(%{"batch_size" => "100"})

      assert {:ok, %{pause_ms: 0}} =
               IdentityStrandedRowRepair.validate_args(%{"pause_ms" => 0})

      assert {:ok, %{pause_ms: 60_000}} =
               IdentityStrandedRowRepair.validate_args(%{"pause_ms" => 60_000})

      assert {:error, {:invalid_pause_ms, -1}} =
               IdentityStrandedRowRepair.validate_args(%{"pause_ms" => -1})

      assert {:error, {:invalid_pause_ms, 60_001}} =
               IdentityStrandedRowRepair.validate_args(%{"pause_ms" => 60_001})

      assert {:ok, %{max_batches_per_job: 500}} =
               IdentityStrandedRowRepair.validate_args(%{"max_batches_per_job" => 500})

      assert {:error, {:invalid_max_batches_per_job, 0}} =
               IdentityStrandedRowRepair.validate_args(%{"max_batches_per_job" => 0})

      assert {:error, {:invalid_max_batches_per_job, 501}} =
               IdentityStrandedRowRepair.validate_args(%{"max_batches_per_job" => 501})
    end

    test "requires completed_tables to be a strict canonical prefix and cursor to target only the next pending table" do
      canonical = Enum.map(StrandedRowInventory.reassignable_entries(), & &1.table)
      prefix_to_alerts = Enum.take_while(canonical, &(&1 != "platform.alerts"))
      prefix_to_interfaces = Enum.take_while(canonical, &(&1 != "platform.discovered_interfaces"))

      assert {:ok, _} =
               IdentityStrandedRowRepair.validate_args(%{
                 "cursor" => %{"platform.device_identifiers" => 42}
               })

      assert {:ok, _} =
               IdentityStrandedRowRepair.validate_args(%{
                 "completed_tables" => prefix_to_alerts,
                 "cursor" => %{"platform.alerts" => "01950000-0000-7000-8000-000000000001"}
               })

      assert {:ok, _} =
               IdentityStrandedRowRepair.validate_args(%{
                 "completed_tables" => prefix_to_interfaces,
                 "cursor" => %{"platform.discovered_interfaces" => ["sr:repair-a", "eth0"]}
               })

      # Reject non-prefix completed_tables (skipping earlier canonical tables or out of order).
      assert {:error, {:invalid_completed_tables, ["platform.stateful_alert_rule_states"]}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "completed_tables" => ["platform.stateful_alert_rule_states"]
               })

      assert {:error, {:invalid_completed_tables, _}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "completed_tables" => [
                   "platform.device_identifiers",
                   "platform.device_identifiers"
                 ]
               })

      # Reject multi-table cursors, future tables, and completed tables.
      assert {:error, {:invalid_cursor, :multiple_cursor_entries}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "cursor" => %{
                   "platform.device_identifiers" => 42,
                   "platform.device_identifier_archive" => 9
                 }
               })

      assert {:error, {:invalid_cursor_table, "platform.alerts"}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "cursor" => %{"platform.alerts" => "01950000-0000-7000-8000-000000000001"}
               })

      assert {:error, {:invalid_cursor_table, "platform.device_identifiers"}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "completed_tables" => ["platform.device_identifiers"],
                 "cursor" => %{"platform.device_identifiers" => 42}
               })

      assert {:error, {:invalid_cursor_table, "platform.nonexistent_table"}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "cursor" => %{
                   "platform.nonexistent_table" => "01950000-0000-7000-8000-000000000001"
                 }
               })

      # Validate keyset value formats for the active next table.
      assert {:error, {:invalid_cursor_value, "platform.alerts", "not-a-uuid"}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "completed_tables" => prefix_to_alerts,
                 "cursor" => %{"platform.alerts" => "not-a-uuid"}
               })

      assert {:error, {:invalid_cursor_value, "platform.alerts", "abcdefghijklmnop"}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "completed_tables" => prefix_to_alerts,
                 "cursor" => %{"platform.alerts" => "abcdefghijklmnop"}
               })

      assert {:error,
              {:invalid_cursor_value, "platform.device_identifiers", 9_223_372_036_854_775_808}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "cursor" => %{"platform.device_identifiers" => 9_223_372_036_854_775_808}
               })

      assert {:error,
              {:invalid_cursor_value, "platform.device_identifiers", -9_223_372_036_854_775_809}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "cursor" => %{"platform.device_identifiers" => -9_223_372_036_854_775_809}
               })

      assert {:error, {:invalid_cursor_value, "platform.discovered_interfaces", ["only-one"]}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "completed_tables" => prefix_to_interfaces,
                 "cursor" => %{"platform.discovered_interfaces" => ["only-one"]}
               })
    end
  end

  describe "rate limiting and continuation helpers" do
    test "time budget yields before sleeping past the deadline" do
      deadline = 100_000
      refute IdentityStrandedRowRepair.time_budget_exhausted?(deadline, 90_000, 5_000)
      assert IdentityStrandedRowRepair.time_budget_exhausted?(deadline, 95_000, 5_000)
      assert IdentityStrandedRowRepair.time_budget_exhausted?(deadline, 100_000, 0)
    end

    test "continuation delay rounds pause_ms up to whole seconds" do
      assert IdentityStrandedRowRepair.continuation_schedule_in_seconds(0) == 0
      assert IdentityStrandedRowRepair.continuation_schedule_in_seconds(250) == 1
      assert IdentityStrandedRowRepair.continuation_schedule_in_seconds(1_000) == 1
      assert IdentityStrandedRowRepair.continuation_schedule_in_seconds(1_001) == 2
      assert IdentityStrandedRowRepair.continuation_schedule_in_seconds(60_000) == 60
    end

    test "next_cursor_after_batch preserves the cursor when no row finished" do
      table = "platform.alerts"
      prev_cursor = %{table => "01950000-0000-7000-8000-000000000001"}
      rows = [{"01950000-0000-7000-8000-000000000002", "sr:repair-a", nil}]

      assert IdentityStrandedRowRepair.next_cursor_after_batch(
               prev_cursor,
               table,
               rows,
               {:budget_exhausted, nil}
             ) == prev_cursor

      assert IdentityStrandedRowRepair.next_cursor_after_batch(
               prev_cursor,
               table,
               rows,
               :continue
             ) ==
               %{table => "01950000-0000-7000-8000-000000000002"}

      assert IdentityStrandedRowRepair.next_cursor_after_batch(
               prev_cursor,
               table,
               rows,
               :table_done
             ) == %{}
    end

    test "validates simulated_live_agent_ids strictly for dry_run continuations" do
      assert {:error, {:invalid_simulated_live_agent_ids, _}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "simulated_live_agent_ids" => %{"sr:repair-dst" => ["agent-a"]}
               })

      assert {:ok, %{simulated_live_agent_ids: %{"sr:repair-dst" => ["agent-a", "agent-b"]}}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "mode" => "dry_run",
                 "cursor" => %{"platform.device_identifiers" => 10},
                 "simulated_live_agent_ids" => %{
                   "sr:repair-dst" => ["agent-b", "agent-a", "agent-a"]
                 }
               })

      assert {:error, :simulated_live_agent_ids_not_allowed_in_apply} =
               IdentityStrandedRowRepair.validate_args(%{
                 "mode" => "apply",
                 "confirm_apply" => true,
                 "simulated_live_agent_ids" => %{"sr:repair-dst" => ["agent-a"]}
               })

      assert {:ok, _} =
               IdentityStrandedRowRepair.validate_args(%{
                 "mode" => "dry_run",
                 "completed_tables" => ["platform.device_identifiers"],
                 "simulated_live_agent_ids" => %{"sr:repair-dst" => ["agent-a"]}
               })

      completed = Enum.map(StrandedRowInventory.reassignable_entries(), & &1.table)

      assert {:error, {:invalid_simulated_live_agent_ids, _}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "completed_tables" => completed,
                 "simulated_live_agent_ids" => %{"sr:repair-dst" => ["agent-a"]}
               })

      assert {:error, {:invalid_simulated_live_agent_ids, _}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "mode" => "dry_run",
                 "cursor" => %{"platform.device_identifiers" => 10},
                 "simulated_live_agent_ids" => %{"sr:repair-dst" => [123]}
               })
    end

    test "reduce_batch_groups excludes unprocessed groups on mid-batch budget exhaustion" do
      a = "sr:repair-a"
      b = "sr:repair-b"
      dst = "sr:repair-dst"

      resolutions =
        Map.new([a, b], fn uid -> {uid, {:ok, dst, %{status: :live, path: [uid, dst]}}} end)

      {:ok, counter} = Agent.start_link(fn -> 0 end)
      on_exit(fn -> if Process.alive?(counter), do: Agent.stop(counter) end)

      budget_fn = fn ->
        Agent.get_and_update(counter, fn n -> {n >= 1, n + 1} end)
      end

      run_fn = fn {_from, _to, _path, keys} ->
        {:ok,
         %{
           repaired: length(keys),
           skipped_non_live_terminal: 0,
           skipped_anchor_blocked: 0,
           skipped_chain_changed: 0,
           cycles: 0,
           depth_exceeded: 0,
           candidate_adjustment: 0
         }}
      end

      simulation = %{by_agent: %{}, by_device: %{}}
      rows = [{"row-1", b, nil}, {"row-2", a, nil}]
      entry = %{table: "platform.alerts"}

      assert {:ok, {:budget_exhausted, "row-1"}, %{candidates: 1, repaired: 1}, ^simulation} =
               IdentityStrandedRowRepair.reduce_batch_groups(
                 entry,
                 rows,
                 resolutions,
                 budget_fn,
                 {:apply, run_fn},
                 simulation
               )

      blocked = fn group ->
        {:ok, outcome} = run_fn.(group)
        {:ok, %{outcome | repaired: 0, skipped_anchor_blocked: 1, candidate_adjustment: 1}}
      end

      meta = %{identifier_type: "agent_id", identifier_value: "agent-a"}

      for {table, first, second, data} <- [
            {"platform.device_identifiers", 10, 11, meta},
            {"platform.device_identifier_archive", 10, 11, meta},
            {"platform.ocsf_agents", "agent-a", "agent-b", nil}
          ] do
        Agent.update(counter, fn _ -> 0 end)
        pending = [{first, a, data}, {second, a, data}]

        assert {:ok, {:budget_exhausted, key}, %{skipped_anchor_blocked: 1, candidates: 0}, _} =
                 IdentityStrandedRowRepair.reduce_batch_groups(
                   %{table: table},
                   pending,
                   resolutions,
                   budget_fn,
                   {:apply, blocked},
                   simulation
                 )

        assert IdentityStrandedRowRepair.next_cursor_after_batch(
                 %{},
                 table,
                 pending,
                 {:budget_exhausted, key}
               ) == %{table => first}
      end

      Agent.update(counter, fn _ -> 0 end)

      shared = [
        {"row-1", nil, %{candidate_uids: [a, b]}},
        {"row-2", nil, %{candidate_uids: [b]}}
      ]

      record_run = fn {from, _, _, keys} = group ->
        send(self(), {:redirect, from, keys})
        run_fn.(group)
      end

      assert {:ok, {:budget_exhausted, "row-1"}, %{candidates: 1, repaired: 1}, ^simulation} =
               IdentityStrandedRowRepair.reduce_batch_groups(
                 %{table: "platform.stateful_alert_rule_states"},
                 shared,
                 resolutions,
                 budget_fn,
                 {:apply, record_run},
                 simulation
               )

      assert_received {:redirect, "sr:repair-a", ["row-1"]}
      assert_received {:redirect, "sr:repair-b", ["row-1"]}
      refute_received {:redirect, _, _}

      Agent.update(counter, fn _ -> 0 end)
      same_source = [{"row-1", a, nil}, {"row-2", a, nil}]

      assert {:ok, {:budget_exhausted, "row-1"}, %{candidates: 1, repaired: 1}, ^simulation} =
               IdentityStrandedRowRepair.reduce_batch_groups(
                 %{table: "platform.device_alias_states"},
                 same_source,
                 resolutions,
                 budget_fn,
                 {:apply, run_fn},
                 simulation
               )

      Agent.update(counter, fn _ -> 0 end)

      assert {:ok, {:budget_exhausted, "row-1"}, %{candidates: 1, repaired: 0}, ^simulation} =
               IdentityStrandedRowRepair.reduce_batch_groups(
                 entry,
                 same_source,
                 resolutions,
                 budget_fn,
                 {:dry_run, nil},
                 simulation
               )
    end

    test "each guard counts a physical row once across classification and locked redirects" do
      a = "sr:repair-a"
      b = "sr:repair-b"
      dst = "sr:repair-dst"
      live = {:ok, dst, %{status: :live, path: [a, dst]}}
      gone = {:ok, dst, %{status: :deleted}}

      rows = [
        {"row-1", nil, %{candidate_uids: [a, b]}},
        {"row-2", nil, %{candidate_uids: [a]}}
      ]

      skip = fn _ ->
        {:ok,
         %{
           repaired: 0,
           skipped_non_live_terminal: 1,
           skipped_anchor_blocked: 0,
           skipped_chain_changed: 0,
           cycles: 0,
           depth_exceeded: 0,
           candidate_adjustment: 1
         }}
      end

      for table <- [
            "platform.stateful_alert_rule_states",
            "platform.declarative_check_instances",
            "platform.declarative_check_edge_observations"
          ],
          second <- [gone, {:ok, dst, %{status: :live, path: [b, dst]}}] do
        assert {:ok, :done, %{skipped_non_live_terminal: 2, candidates: 0, repaired: 0}, _} =
                 IdentityStrandedRowRepair.reduce_batch_groups(
                   %{table: table},
                   rows,
                   %{a => live, b => second},
                   fn -> false end,
                   {:apply, skip},
                   %{}
                 )
      end
    end
  end

  describe "perform/1 and job registration" do
    test "discards unconfirmed apply and invalid modes before touching the DB" do
      assert {:discard, :apply_confirmation_required} =
               IdentityStrandedRowRepair.perform(%Oban.Job{args: %{"mode" => "apply"}})

      assert {:discard, {:invalid_mode, "boom"}} =
               IdentityStrandedRowRepair.perform(%Oban.Job{args: %{"mode" => "boom"}})
    end

    test "is registered in TimeLimit" do
      assert Map.has_key?(
               TimeLimit.longer(),
               "ServiceRadar.Inventory.IdentityStrandedRowRepair"
             )
    end

    test "unique config excludes :executing so continuation jobs can be enqueued" do
      opts = IdentityStrandedRowRepair.__opts__()
      states = opts |> Keyword.fetch!(:unique) |> Keyword.fetch!(:states)
      refute :executing in states
      assert :available in states
      assert :scheduled in states
    end
  end
end

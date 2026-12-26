defmodule ServiceRadar.Inventory.IdentityStrandedRowRepairTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.Identity.StrandedRowInventory
  alias ServiceRadar.Inventory.IdentityStrandedRowRepair
  alias ServiceRadar.Jobs.TimeLimit

  @moduletag :db_free

  describe "validate_args/1 safety rails" do
    test "defaults to dry_run across all reassignable tables in canonical order" do
      assert {:ok, config} = IdentityStrandedRowRepair.validate_args(%{})
      assert config.mode == :dry_run
      assert config.confirm_apply == false
      assert config.batch_size == 500
      assert config.pause_ms == 250
      assert config.max_batches_per_job == 50
      assert config.cursor == %{}
      assert config.completed_tables == []

      assert Enum.map(config.tables, & &1.table) ==
               Enum.map(StrandedRowInventory.reassignable_entries(), & &1.table)

      assert length(config.tables) == 24
      assert "platform.declarative_check_instances" in Enum.map(config.tables, & &1.table)
      assert "platform.declarative_check_edge_observations" in Enum.map(config.tables, & &1.table)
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

    test "enforces JSON-compatible string keys and string modes" do
      assert {:error, {:invalid_arg_key, :mode}} =
               IdentityStrandedRowRepair.validate_args(%{mode: "dry_run"})

      assert {:error, {:invalid_arg_key, :confirm_apply}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "mode" => "apply",
                 confirm_apply: true
               })

      assert {:error, {:invalid_mode, :apply}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "mode" => :apply,
                 "confirm_apply" => true
               })

      assert {:error, {:invalid_mode, "force"}} =
               IdentityStrandedRowRepair.validate_args(%{"mode" => "force"})

      assert {:error, {:invalid_args, :nope}} = IdentityStrandedRowRepair.validate_args(:nope)
    end

    test "validates table allowlist and preserves canonical order" do
      assert {:ok, %{tables: tables}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "tables" => ["platform.alerts", "platform.stateful_alert_rule_states"]
               })

      assert Enum.map(tables, & &1.table) == [
               "platform.stateful_alert_rule_states",
               "platform.alerts"
             ]

      assert {:error, {:not_reassignable, "platform.timeseries_metrics", :leave, _}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "tables" => ["platform.timeseries_metrics"]
               })

      assert {:error,
              {:not_reassignable, "platform.ansible_automation_target_holds", :cannot_reassign, _}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "tables" => ["platform.ansible_automation_target_holds"]
               })

      assert {:error, {:unknown_table, "platform.nonexistent_table"}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "tables" => ["platform.nonexistent_table"]
               })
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

    test "validates cursor shapes against each table keyset declaration" do
      assert {:ok, _} =
               IdentityStrandedRowRepair.validate_args(%{
                 "cursor" => %{
                   "platform.device_identifiers" => 42,
                   "platform.alerts" => "01950000-0000-7000-8000-000000000001",
                   "platform.anomaly_episodes" => "ep-1",
                   "platform.discovered_interfaces" => ["sr:repair-a", "eth0"]
                 }
               })

      assert {:error, {:invalid_cursor_value, "platform.alerts", "not-a-uuid"}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "cursor" => %{"platform.alerts" => "not-a-uuid"}
               })

      assert {:error, {:invalid_cursor_value, "platform.alerts", "abcdefghijklmnop"}} =
               IdentityStrandedRowRepair.validate_args(%{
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
                 "cursor" => %{"platform.discovered_interfaces" => ["only-one"]}
               })

      assert {:error, {:invalid_cursor_table, "platform.alerts"}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "tables" => ["platform.anomaly_episodes"],
                 "cursor" => %{"platform.alerts" => "01950000-0000-7000-8000-000000000001"}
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

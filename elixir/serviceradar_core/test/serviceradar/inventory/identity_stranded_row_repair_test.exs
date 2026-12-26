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
      assert config.batch_size == IdentityStrandedRowRepair.default_batch_size()
      assert config.pause_ms == IdentityStrandedRowRepair.default_pause_ms()
      assert config.max_batches_per_job == IdentityStrandedRowRepair.default_max_batches_per_job()
      assert config.cursor == %{}
      assert config.completed_tables == []

      assert Enum.map(config.tables, & &1.table) ==
               Enum.map(StrandedRowInventory.reassignable_entries(), & &1.table)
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

      assert {:error, :apply_confirmation_required} =
               IdentityStrandedRowRepair.validate_args(%{mode: :apply, confirm_apply: "true"})

      assert {:ok, %{mode: :apply, confirm_apply: true}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "mode" => "apply",
                 "confirm_apply" => true
               })
    end

    test "rejects unknown modes and non-map args" do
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

    test "enforces bounds on batch_size, pause_ms, max_batches_per_job, and max_depth" do
      assert {:error, {:invalid_batch_size, 0}} =
               IdentityStrandedRowRepair.validate_args(%{"batch_size" => 0})

      assert {:error, {:invalid_batch_size, over}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "batch_size" => IdentityStrandedRowRepair.max_batch_size() + 1
               })

      assert over == IdentityStrandedRowRepair.max_batch_size() + 1

      assert {:error, {:invalid_batch_size, "100"}} =
               IdentityStrandedRowRepair.validate_args(%{"batch_size" => "100"})

      assert {:error, {:invalid_pause_ms, -1}} =
               IdentityStrandedRowRepair.validate_args(%{"pause_ms" => -1})

      assert {:error, {:invalid_pause_ms, _}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "pause_ms" => IdentityStrandedRowRepair.max_pause_ms() + 1
               })

      assert {:error, {:invalid_max_batches_per_job, 0}} =
               IdentityStrandedRowRepair.validate_args(%{"max_batches_per_job" => 0})

      assert {:error, {:invalid_max_batches_per_job, _}} =
               IdentityStrandedRowRepair.validate_args(%{
                 "max_batches_per_job" => IdentityStrandedRowRepair.max_batches_per_job() + 1
               })

      assert {:error, {:invalid_max_depth, 0}} =
               IdentityStrandedRowRepair.validate_args(%{"max_depth" => 0})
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

  describe "perform/1 and job registration" do
    test "discards unconfirmed apply and invalid modes before touching the DB" do
      assert {:discard, :apply_confirmation_required} =
               IdentityStrandedRowRepair.perform(%Oban.Job{args: %{"mode" => "apply"}})

      assert {:discard, {:invalid_mode, "boom"}} =
               IdentityStrandedRowRepair.perform(%Oban.Job{args: %{"mode" => "boom"}})
    end

    test "is registered in TimeLimit and excluded from IdentityMaintenanceScheduler" do
      assert Map.has_key?(
               TimeLimit.longer(),
               "ServiceRadar.Inventory.IdentityStrandedRowRepair"
             )

      refute function_exported?(IdentityStrandedRowRepair, :ensure_scheduled, 0)

      scheduler_src =
        "../../../lib/serviceradar/inventory/identity_maintenance_scheduler.ex"
        |> Path.expand(__DIR__)
        |> File.read!()

      refute scheduler_src =~ "IdentityStrandedRowRepair"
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

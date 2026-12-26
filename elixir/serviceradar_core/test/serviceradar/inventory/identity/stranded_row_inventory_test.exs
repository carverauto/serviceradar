defmodule ServiceRadar.Inventory.Identity.StrandedRowInventoryTest do
  @moduledoc """
  Pure unit tests for `ServiceRadar.Inventory.Identity.StrandedRowInventory`.
  """

  use ExUnit.Case, async: true

  alias AshPostgres.DataLayer.Info
  alias ServiceRadar.Automation.Ansible.AutomationExecutionTarget
  alias ServiceRadar.Automation.Ansible.AutomationTargetHold
  alias ServiceRadar.Inventory.DeviceFleetOrdinal
  alias ServiceRadar.Inventory.Identity.Reassignments
  alias ServiceRadar.Inventory.Identity.StrandedRowInventory

  @valid_dispositions [:reassign, :leave, :cannot_reassign]

  describe "entries/0" do
    test "every entry is well-formed with unique table names and disposition-appropriate metadata" do
      entries = StrandedRowInventory.entries()
      strategies = StrandedRowInventory.conflict_strategies()

      assert entries != []

      tables = Enum.map(entries, & &1.table)
      assert length(tables) == length(Enum.uniq(tables))

      Enum.each(entries, fn %StrandedRowInventory{} = entry ->
        assert entry.table =~ ~r/^platform\.[a-z0-9_]+$/
        assert is_list(entry.device_columns) and entry.device_columns != []
        assert Enum.all?(entry.device_columns, &(is_binary(&1) and &1 != ""))
        assert length(entry.device_columns) == length(Enum.uniq(entry.device_columns))
        assert entry.disposition in @valid_dispositions
        assert is_binary(entry.reason) and String.trim(entry.reason) != ""

        if entry.disposition == :reassign do
          assert valid_keyset_column?(entry.keyset_column)
          assert entry.conflict_strategy in strategies
        else
          assert is_nil(entry.keyset_column)
          assert is_nil(entry.conflict_strategy)
        end
      end)
    end

    test "partitions tables cleanly across dispositions" do
      all_tables = MapSet.new(StrandedRowInventory.entries(), & &1.table)
      reassign = MapSet.new(StrandedRowInventory.tables_by_disposition(:reassign))
      leave = MapSet.new(StrandedRowInventory.tables_by_disposition(:leave))
      cannot = MapSet.new(StrandedRowInventory.tables_by_disposition(:cannot_reassign))

      assert MapSet.disjoint?(reassign, leave)
      assert MapSet.disjoint?(reassign, cannot)
      assert MapSet.disjoint?(leave, cannot)
      assert MapSet.union(MapSet.union(reassign, leave), cannot) == all_tables
    end
  end

  describe "alignment with Reassignments.reassigned_tables/0" do
    test "declares every reassigned table as :reassign with matching columns and repair ordering" do
      reassigned = Reassignments.reassigned_tables()
      reassignable = StrandedRowInventory.reassignable_entries()

      assert Enum.map(reassignable, & &1.table) == Enum.map(reassigned, & &1.table)

      Enum.each(reassigned, fn %{table: table, columns: columns} ->
        assert {:ok, %StrandedRowInventory{} = entry} = StrandedRowInventory.fetch(table)
        assert entry.disposition == :reassign
        assert entry.device_columns == columns
      end)

      assert {:ok, episode_entry} = StrandedRowInventory.fetch("platform.anomaly_episodes")
      assert episode_entry.disposition == :reassign
      assert episode_entry.device_columns == ["device_uid"]
      assert episode_entry.keyset_column == "episode_uid"

      tables = Enum.map(reassignable, & &1.table)
      state_idx = Enum.find_index(tables, &(&1 == "platform.stateful_alert_rule_states"))
      alerts_idx = Enum.find_index(tables, &(&1 == "platform.alerts"))
      assert state_idx < alerts_idx
    end
  end

  describe "key :leave and :cannot_reassign declarations" do
    test "marks append-only telemetry, audit ledgers, and immutable records non-reassignable" do
      for table <- [
            "platform.timeseries_metrics",
            "platform.cpu_metrics",
            "platform.memory_metrics",
            "platform.disk_metrics",
            "platform.process_metrics",
            "platform.ocsf_events",
            "platform.merge_audit",
            "platform.device_revival_audit",
            "platform.anomaly_transitions",
            "platform.anomaly_finding_lineage",
            "platform.availability_invalidations"
          ] do
        assert {:ok, %StrandedRowInventory{disposition: :leave}} =
                 StrandedRowInventory.fetch(table)
      end

      for table <- [
            "platform.ansible_automation_execution_targets",
            "platform.ansible_automation_target_holds",
            "platform.device_fleet_ordinals"
          ] do
        assert {:ok, %StrandedRowInventory{disposition: :cannot_reassign}} =
                 StrandedRowInventory.fetch(table)
      end

      assert {:ok,
              %StrandedRowInventory{
                disposition: :cannot_reassign,
                device_columns: ["management_device_id"]
              }} = StrandedRowInventory.fetch("platform.ocsf_devices")

      assert {:ok,
              %StrandedRowInventory{
                disposition: :cannot_reassign,
                device_columns: ["device_uids", "merged_into"]
              }} = StrandedRowInventory.fetch("platform.identity_deduplication_tasks")

      for table <- [
            "platform.device_source_facts",
            "platform.vulnerability_scan_checks",
            "platform.web_property_bindings"
          ] do
        assert {:ok, %StrandedRowInventory{disposition: :leave, device_columns: ["device_uid"]}} =
                 StrandedRowInventory.fetch(table)
      end

      assert {:ok,
              %StrandedRowInventory{
                disposition: :leave,
                device_columns: ["source_id", "target_id"]
              }} = StrandedRowInventory.fetch("platform.topology_world_relations")

      assert :error = StrandedRowInventory.fetch("platform.endpoint_vulnerability_matches")
      assert :error = StrandedRowInventory.fetch("platform.runtime_topology_links")
      assert :error = StrandedRowInventory.fetch("platform.does_not_exist")
    end

    test "matches compiled AshPostgres metadata for retained RESTRICT-FK resources" do
      for resource <- [
            AutomationExecutionTarget,
            AutomationTargetHold,
            DeviceFleetOrdinal
          ] do
        assert Code.ensure_loaded?(resource)
        table = "#{Info.schema(resource)}.#{Info.table(resource)}"

        assert {:ok, %StrandedRowInventory{disposition: :cannot_reassign}} =
                 StrandedRowInventory.fetch(table)
      end
    end
  end

  describe "validate_table_selection/1" do
    test "returns deduplicated :reassign entries in canonical repair order" do
      assert {:ok, entries} =
               StrandedRowInventory.validate_table_selection([
                 "platform.alerts",
                 "platform.stateful_alert_rule_states",
                 "platform.alerts"
               ])

      assert Enum.map(entries, & &1.table) == [
               "platform.stateful_alert_rule_states",
               "platform.alerts"
             ]
    end

    test "rejects empty, unknown, :leave, :cannot_reassign, and non-binary selections" do
      assert {:error, :empty_selection} = StrandedRowInventory.validate_table_selection([])

      assert {:error, {:unknown_table, "platform.unknown_table"}} =
               StrandedRowInventory.validate_table_selection(["platform.unknown_table"])

      assert {:error, {:not_reassignable, "platform.timeseries_metrics", :leave, reason}} =
               StrandedRowInventory.validate_table_selection(["platform.timeseries_metrics"])

      assert is_binary(reason) and reason != ""

      assert {:error, {:not_reassignable, "platform.merge_audit", :leave, _reason}} =
               StrandedRowInventory.validate_table_selection(["platform.merge_audit"])

      assert {:error,
              {:not_reassignable, "platform.ansible_automation_target_holds", :cannot_reassign,
               _reason}} =
               StrandedRowInventory.validate_table_selection([
                 "platform.ansible_automation_target_holds"
               ])

      assert {:error, {:invalid_table_name, :alerts}} =
               StrandedRowInventory.validate_table_selection([:alerts])
    end
  end

  defp valid_keyset_column?(col) when is_binary(col), do: col != ""

  defp valid_keyset_column?(cols) when is_list(cols) and cols != [] do
    Enum.all?(cols, &(is_binary(&1) and &1 != "")) and length(cols) == length(Enum.uniq(cols))
  end

  defp valid_keyset_column?(_other), do: false
end

defmodule ServiceRadar.Inventory.Identity.ReassignmentsTest do
  @moduledoc """
  Contract and metadata tests for `Reassignments.reassigned_tables/0`, plus
  guard checks for `Reassignments.reassign_stateful_alert_rule_states/2`.
  """

  use ExUnit.Case, async: true

  alias AshPostgres.DataLayer.Info
  alias ServiceRadar.Automation.Ansible.AwxHostMembership
  alias ServiceRadar.CompositeChecks.DeviceCompositeCheckResult
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheckEdgeObservation
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheckInstance
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Availability
  alias ServiceRadar.Inventory.Availability.DeviceEvidence
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DeviceSourceObservation
  alias ServiceRadar.Inventory.EndpointInventoryArtifact
  alias ServiceRadar.Inventory.EndpointInventoryPackage
  alias ServiceRadar.Inventory.EndpointInventoryScan
  alias ServiceRadar.Inventory.Identity.EndpointInventoryMoves
  alias ServiceRadar.Inventory.Identity.Reassignments
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.Inventory.VirtualizationGuest
  alias ServiceRadar.Inventory.VirtualizationHost
  alias ServiceRadar.Inventory.VirtualizationHostDisk
  alias ServiceRadar.Inventory.VirtualizationNetworkInterface
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Monitoring.ServiceCheck
  alias ServiceRadar.Observability.AnomalyEpisode
  alias ServiceRadar.Observability.StatefulAlertRuleState

  @expected_entries [
    %{
      table: "platform.device_identifiers",
      columns: ["device_id"],
      handler: {Reassignments, :reassign_device_identifiers, 3}
    },
    %{
      table: "platform.device_identifier_archive",
      columns: ["device_id"],
      handler: {Reassignments, :reassign_archived_identifiers, 2}
    },
    %{
      table: "platform.device_source_observations",
      columns: ["device_id"],
      handler: {Reassignments, :reassign_source_observations, 3}
    },
    %{
      table: "platform.service_checks",
      columns: ["device_uid"],
      handler: {Reassignments, :reassign_service_checks, 3}
    },
    %{
      table: "platform.stateful_alert_rule_states",
      columns: ["group_key", "group_values"],
      handler: {Reassignments, :reassign_stateful_alert_rule_states, 2}
    },
    %{
      table: "platform.alerts",
      columns: ["device_uid"],
      handler: {Reassignments, :reassign_alerts, 3}
    },
    %{
      table: "platform.ocsf_agents",
      columns: ["device_uid"],
      handler: {Reassignments, :reassign_agents, 3}
    },
    %{
      table: "platform.device_agent_availability",
      columns: ["device_uid"],
      handler: {Reassignments, :reassign_availability, 3}
    },
    %{
      table: "platform.device_availability_evidence",
      columns: ["device_uid"],
      handler: {Availability, :move_evidence, 2}
    },
    %{
      table: "platform.device_composite_check_results",
      columns: ["device_uid"],
      handler: {Reassignments, :reassign_composite_results, 3}
    },
    %{
      table: "platform.declarative_check_instances",
      columns: ["device_uid", "target_key"],
      handler: {Reassignments, :reassign_declarative_check_results, 3}
    },
    %{
      table: "platform.declarative_check_edge_observations",
      columns: ["device_uid", "target_key"],
      handler: {Reassignments, :reassign_declarative_check_results, 3}
    },
    %{
      table: "platform.device_alias_states",
      columns: ["device_id"],
      handler: {Reassignments, :reassign_alias_states, 3}
    },
    %{
      table: "platform.discovered_interfaces",
      columns: ["device_id"],
      handler: {Reassignments, :reassign_interfaces, 3}
    },
    %{
      table: "platform.interface_settings",
      columns: ["device_id"],
      handler: {Reassignments, :reassign_interface_settings, 2}
    },
    %{
      table: "platform.anomaly_episodes",
      columns: ["device_uid"],
      handler: {Reassignments, :reassign_anomaly_episodes, 2}
    },
    %{
      table: "platform.endpoint_inventory_scans",
      columns: ["device_uid"],
      handler: {EndpointInventoryMoves, :reconcile_endpoint_inventory_device_identity, 2}
    },
    %{
      table: "platform.endpoint_inventory_artifacts",
      columns: ["device_uid"],
      handler: {EndpointInventoryMoves, :reconcile_endpoint_inventory_device_identity, 2}
    },
    %{
      table: "platform.endpoint_inventory_packages",
      columns: ["device_uid"],
      handler: {EndpointInventoryMoves, :reconcile_endpoint_inventory_device_identity, 2}
    },
    %{
      table: "platform.virtualization_guests",
      columns: ["device_uid"],
      handler: {Reassignments, :reassign_virtualization_and_awx_references, 2}
    },
    %{
      table: "platform.virtualization_hosts",
      columns: ["device_uid"],
      handler: {Reassignments, :reassign_virtualization_and_awx_references, 2}
    },
    %{
      table: "platform.virtualization_network_interfaces",
      columns: ["device_uid"],
      handler: {Reassignments, :reassign_virtualization_and_awx_references, 2}
    },
    %{
      table: "platform.virtualization_host_disks",
      columns: ["device_uid"],
      handler: {Reassignments, :reassign_virtualization_and_awx_references, 2}
    },
    %{
      table: "platform.ansible_awx_host_memberships",
      columns: ["canonical_device_uid"],
      handler: {Reassignments, :reassign_virtualization_and_awx_references, 2}
    }
  ]

  @ash_resources [
    DeviceIdentifier,
    DeviceSourceObservation,
    ServiceCheck,
    StatefulAlertRuleState,
    Alert,
    Agent,
    DeviceAgentAvailability,
    DeviceEvidence,
    DeviceCompositeCheckResult,
    DeclarativeCheckInstance,
    DeclarativeCheckEdgeObservation,
    DeviceAliasState,
    Interface,
    InterfaceSettings,
    AnomalyEpisode,
    EndpointInventoryScan,
    EndpointInventoryArtifact,
    EndpointInventoryPackage,
    VirtualizationGuest,
    VirtualizationHost,
    VirtualizationNetworkInterface,
    VirtualizationHostDisk,
    AwxHostMembership
  ]

  @sql_only_tables MapSet.new(["platform.device_identifier_archive"])

  describe "reassigned_tables/0" do
    test "entries are well-formed, unique, and point to exported handlers" do
      entries = Reassignments.reassigned_tables()

      assert entries != []

      tables = Enum.map(entries, & &1.table)
      assert length(tables) == length(Enum.uniq(tables))

      Enum.each(entries, fn entry ->
        assert %{table: table, columns: columns, handler: {mod, fun, arity}} = entry
        assert table =~ ~r/^platform\.[a-z0-9_]+$/
        assert is_list(columns) and columns != []
        assert Enum.all?(columns, &(is_binary(&1) and &1 != ""))
        assert length(columns) == length(Enum.uniq(columns))
        assert Code.ensure_loaded?(mod)
        assert function_exported?(mod, fun, arity)
      end)
    end

    test "matches the declared contract and orders stateful_alert_rule_states before alerts" do
      entries = Reassignments.reassigned_tables()

      assert entries == @expected_entries

      tables = Enum.map(entries, & &1.table)
      state_idx = Enum.find_index(tables, &(&1 == "platform.stateful_alert_rule_states"))
      alerts_idx = Enum.find_index(tables, &(&1 == "platform.alerts"))

      assert state_idx < alerts_idx
    end

    test "Ash-backed entries match compiled AshPostgres schema and table metadata" do
      declared_tables = MapSet.new(Reassignments.reassigned_tables(), & &1.table)

      ash_tables =
        MapSet.new(@ash_resources, fn resource ->
          assert Code.ensure_loaded?(resource)
          "#{Info.schema(resource)}.#{Info.table(resource)}"
        end)

      assert MapSet.subset?(ash_tables, declared_tables)
      assert MapSet.difference(declared_tables, ash_tables) == @sql_only_tables
    end
  end

  describe "reassign_stateful_alert_rule_states/2 guards" do
    test "rejects identical, empty, and non-binary device IDs" do
      assert_raise FunctionClauseError, fn ->
        Reassignments.reassign_stateful_alert_rule_states("sr:same", "sr:same")
      end

      assert_raise FunctionClauseError, fn ->
        Reassignments.reassign_stateful_alert_rule_states("", "sr:to")
      end

      assert_raise FunctionClauseError, fn ->
        Reassignments.reassign_stateful_alert_rule_states("sr:from", "")
      end

      assert_raise FunctionClauseError, fn ->
        Reassignments.reassign_stateful_alert_rule_states(nil, "sr:to")
      end

      assert_raise FunctionClauseError, fn ->
        Reassignments.reassign_stateful_alert_rule_states("sr:from", :invalid)
      end
    end
  end
end

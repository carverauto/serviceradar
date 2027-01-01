defmodule ServiceRadar.Accounting.PowerService do
  @moduledoc """
  Shared API-first domain service for datacenter power topology chains
  (`utility_meter -> ups -> ats -> busway -> rpp -> pdu -> rack_outlet -> device`),
  3-phase UPS/PDU device power telemetry overviews, phase imbalance, and
  kWh energy / peak kW demand billing accounts & periods.
  """

  alias ServiceRadar.Accounting.PowerService.Aggregation
  alias ServiceRadar.Accounting.PowerService.DeviceOverview
  alias ServiceRadar.Accounting.PowerService.Periods
  alias ServiceRadar.Accounting.PowerService.TopologyAndAccounts

  defdelegate list_topology_edges(opts \\ []), to: TopologyAndAccounts
  defdelegate get_topology_edge(id, opts \\ []), to: TopologyAndAccounts
  defdelegate create_topology_edge(attrs, opts \\ []), to: TopologyAndAccounts
  defdelegate update_topology_edge(edge, attrs, opts \\ []), to: TopologyAndAccounts
  defdelegate delete_topology_edge(id, opts \\ []), to: TopologyAndAccounts
  defdelegate topology_graph(opts \\ []), to: TopologyAndAccounts
  defdelegate list_billing_accounts(opts \\ []), to: TopologyAndAccounts
  defdelegate get_billing_account(id, opts \\ []), to: TopologyAndAccounts
  defdelegate create_billing_account(attrs, opts \\ []), to: TopologyAndAccounts
  defdelegate update_billing_account(account, attrs, opts \\ []), to: TopologyAndAccounts
  defdelegate list_periods(account_id, opts \\ []), to: TopologyAndAccounts
  defdelegate list_prior_periods(account_id, before_start, opts \\ []), to: TopologyAndAccounts
  defdelegate twelve_period_comparison(account_id, opts \\ []), to: TopologyAndAccounts
  defdelegate get_period(id, opts \\ []), to: TopologyAndAccounts

  defdelegate device_power_overview(device_uid, opts \\ []), to: DeviceOverview

  defdelegate compute_power_period(samples, commitment_kw, opts \\ []), to: Aggregation

  defdelegate finalize_period(account, period_start, period_end, opts \\ []), to: Periods
end

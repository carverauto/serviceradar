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

  @doc "Lists all power topology edges."
  defdelegate list_topology_edges(opts \\ []), to: TopologyAndAccounts

  @doc "Fetches a power topology edge by ID."
  defdelegate get_topology_edge(id, opts \\ []), to: TopologyAndAccounts

  @doc "Creates a power topology edge."
  defdelegate create_topology_edge(attrs, opts \\ []), to: TopologyAndAccounts

  @doc "Updates a power topology edge."
  defdelegate update_topology_edge(edge, attrs, opts \\ []), to: TopologyAndAccounts

  @doc "Deletes a power topology edge by ID."
  defdelegate delete_topology_edge(id, opts \\ []), to: TopologyAndAccounts

  @doc "Builds a nodes + edges graph structure for the Datacentre Power NetMap."
  defdelegate topology_graph(opts \\ []), to: TopologyAndAccounts

  @doc "Lists all power billing accounts."
  defdelegate list_billing_accounts(opts \\ []), to: TopologyAndAccounts

  @doc "Fetches a power billing account by ID."
  defdelegate get_billing_account(id, opts \\ []), to: TopologyAndAccounts

  @doc "Creates a power billing account."
  defdelegate create_billing_account(attrs, opts \\ []), to: TopologyAndAccounts

  @doc "Updates a power billing account."
  defdelegate update_billing_account(account, attrs, opts \\ []), to: TopologyAndAccounts

  @doc "Lists power billing periods for an account."
  defdelegate list_periods(account_id, opts \\ []), to: TopologyAndAccounts

  @doc "Lists up to `limit` power periods strictly preceding `before_start`."
  defdelegate list_prior_periods(account_id, before_start, opts \\ []), to: TopologyAndAccounts

  @doc "Lists current + 12 prior power billing periods comparison payload."
  defdelegate twelve_period_comparison(account_id, opts \\ []), to: TopologyAndAccounts

  @doc "Fetches a power billing period by ID."
  defdelegate get_period(id, opts \\ []), to: TopologyAndAccounts

  @doc """
  Returns structured 3-phase UPS/PDU power overview for `device_uid` read from
  the active telemetry backend (StarRocks when enabled, CNPG otherwise).
  """
  defdelegate device_power_overview(device_uid, opts \\ []), to: DeviceOverview

  @doc """
  Aggregates kWh energy, peak kW demand, and phase imbalance from 5-minute
  power samples.

  Within each bucket, demand derived from cumulative energy readings is
  weighted by the seconds each interval covers. This keeps short intervals
  from skewing peak demand when polls are unevenly spaced. Direct kW polls
  use the arithmetic mean per meter. The bucket sums demand across meters
  and uses each meter's energy deltas when available, otherwise estimating
  energy from its mean demand over five minutes.
  """
  defdelegate compute_power_period(samples, commitment_kw, opts \\ []), to: Aggregation

  @doc """
  Finalizes a power billing period into an immutable `platform.power_billing_periods`
  snapshot and persists its deterministic vector-chart PDF statement atomically
  in one transaction. Idempotent for an already-closed window.
  """
  defdelegate finalize_period(account, period_start, period_end, opts \\ []), to: Periods
end

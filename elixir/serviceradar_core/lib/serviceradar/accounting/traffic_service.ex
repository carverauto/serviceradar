defmodule ServiceRadar.Accounting.TrafficService do
  @moduledoc """
  Shared API-first domain service for 95th-percentile traffic billing accounts,
  port memberships, period finalization, 12-period historical comparisons,
  aggregated multi-port backbone capacity, and dual-axis traffic + error/discard
  analytics.
  """

  alias ServiceRadar.Accounting.TrafficService.Accounts
  alias ServiceRadar.Accounting.TrafficService.PeriodFinalization
  alias ServiceRadar.Accounting.TrafficService.Support
  alias ServiceRadar.Accounting.TrafficService.Telemetry

  defdelegate list_accounts(opts \\ []), to: Accounts
  defdelegate get_account(id, opts \\ []), to: Accounts
  defdelegate create_account(attrs, opts \\ []), to: Accounts
  defdelegate update_account(account, attrs, opts \\ []), to: Accounts
  defdelegate delete_account(account, opts \\ []), to: Accounts
  defdelegate add_port_member(billing_account_id, attrs, opts \\ []), to: Accounts
  defdelegate remove_port_member(billing_account_id, port_member_id, opts \\ []), to: Accounts
  defdelegate list_periods(billing_account_id, opts \\ []), to: Accounts
  defdelegate list_prior_periods(billing_account_id, before_start, opts \\ []), to: Accounts
  defdelegate get_period(id, opts \\ []), to: Accounts
  defdelegate twelve_period_comparison(billing_account_id, opts \\ []), to: Accounts
  defdelegate list_backbone_groups(opts \\ []), to: Accounts
  defdelegate create_backbone_group(attrs, opts \\ []), to: Accounts

  defdelegate finalize_period(account, period_start, period_end, opts \\ []),
    to: PeriodFinalization

  defdelegate backbone_group_series(group_id, start_dt, end_dt, opts \\ []), to: Telemetry

  defdelegate dual_axis_interface_series(interface_uid, start_dt, end_dt, opts \\ []),
    to: Telemetry

  defdelegate validate_finalizable_window(start_dt, end_dt, now \\ DateTime.utc_now()),
    to: Support

  defdelegate validate_aligned_window(start_dt, end_dt), to: Support
end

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

  @doc "Lists all traffic billing accounts visible to `actor`."
  defdelegate list_accounts(opts \\ []), to: Accounts

  @doc "Fetches a single billing account by UUID."
  defdelegate get_account(id, opts \\ []), to: Accounts

  @doc "Creates a traffic billing account."
  defdelegate create_account(attrs, opts \\ []), to: Accounts

  @doc "Updates a traffic billing account."
  defdelegate update_account(account, attrs, opts \\ []), to: Accounts

  @doc "Deletes a traffic billing account."
  defdelegate delete_account(account, opts \\ []), to: Accounts

  @doc "Adds a member interface port to a billing account."
  defdelegate add_port_member(billing_account_id, attrs, opts \\ []), to: Accounts

  @doc "Removes a member port by ID."
  defdelegate remove_port_member(billing_account_id, port_member_id, opts \\ []), to: Accounts

  @doc "Lists up to `limit` most recent periods for a billing account."
  defdelegate list_periods(billing_account_id, opts \\ []), to: Accounts

  @doc "Lists up to `limit` periods strictly preceding `before_start`."
  defdelegate list_prior_periods(billing_account_id, before_start, opts \\ []), to: Accounts

  @doc "Fetches a single billing period by ID."
  defdelegate get_period(id, opts \\ []), to: Accounts

  @doc """
  Lists current + 12 prior periods comparison payload combining finalized snapshots.
  """
  defdelegate twelve_period_comparison(billing_account_id, opts \\ []), to: Accounts

  @doc "Lists backbone capacity groups."
  defdelegate list_backbone_groups(opts \\ []), to: Accounts

  @doc "Creates a backbone capacity group."
  defdelegate create_backbone_group(attrs, opts \\ []), to: Accounts

  @doc """
  Computes exact 95th-percentile billing stats on the active telemetry backend
  (CNPG `percentile_disc` or StarRocks `ROW_NUMBER + CEIL`), renders and
  persists the immutable vector-chart PDF statement artifact and closed
  `platform.billing_periods` row inside one database transaction.

  Idempotent for an already-closed `(billing_account_id, period_start, period_end)`
  window: returns the existing closed period unchanged.
  """
  defdelegate finalize_period(account, period_start, period_end, opts \\ []),
    to: PeriodFinalization

  @doc """
  Computes aggregated backbone capacity series (per-link and combined) and
  `Now/Avg/Max/95th/Total` summary table for a backbone group on the active backend.
  """
  defdelegate backbone_group_series(group_id, start_dt, end_dt, opts \\ []), to: Telemetry

  @doc """
  Returns dual-axis interface traffic (bps) paired with packet errors and
  discards (err/s) derived from cumulative SNMP counters for a single
  `(device_uid, interface_uid)` pair.
  """
  defdelegate dual_axis_interface_series(interface_uid, start_dt, end_dt, opts \\ []),
    to: Telemetry

  @doc "Validates that a billing period window is positive, aligned to 5-minute UTC boundaries, and completed (`period_end <= now`)."
  defdelegate validate_finalizable_window(start_dt, end_dt, now \\ DateTime.utc_now()),
    to: Support

  @doc "Validates that a billing period window is positive and aligned to 5-minute UTC boundaries."
  defdelegate validate_aligned_window(start_dt, end_dt), to: Support
end

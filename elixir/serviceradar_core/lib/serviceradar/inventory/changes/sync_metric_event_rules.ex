defmodule ServiceRadar.Inventory.Changes.SyncMetricEventRules do
  @moduledoc """
  Ash change that syncs metric-derived EventRules and StatefulAlertRules.

  Only an SNMP selection or threshold edit syncs them. Any other interface edit
  leaves the rules as operators last set them.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadar.Inventory.MetricRuleSync

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, settings ->
      if InterfaceMetrics.selection_changed?(changeset) or
           InterfaceMetrics.supplied?(changeset, :metric_thresholds) do
        MetricRuleSync.sync(settings)
      end

      {:ok, settings}
    end)
  end

  @impl true
  # An atomic update never calls change/3, so the hook is registered here too.
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end

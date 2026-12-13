defmodule ServiceRadar.Inventory.Changes.SyncMetricEventRules do
  @moduledoc """
  Ash change that syncs metric-derived EventRules and StatefulAlertRules.

  Only a save that changes the stored SNMP selection or thresholds syncs them. Any
  other save leaves the rules as operators last set them.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Inventory.MetricRuleSync

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, settings ->
      if changeset.context[:snmp_selection_changed?] or
           changeset.context[:metric_thresholds_changed?] do
        MetricRuleSync.sync(settings)
      end

      {:ok, settings}
    end)
  end

  @impl true
  # An atomic update never calls change/3, so the hook is registered here too.
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end

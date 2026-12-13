defmodule ServiceRadar.Inventory.Changes.SyncMetricEventRules do
  @moduledoc """
  Ash change that syncs metric-derived EventRules and StatefulAlertRules.

  Only a save that changes the stored SNMP selection or thresholds syncs them. Any
  other save leaves the rules as operators last set them. A failed sync rejects the
  save, so the same save can be retried.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Inventory.MetricRuleSync

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, settings ->
      with :ok <- sync_changed(changeset.context, settings), do: {:ok, settings}
    end)
  end

  @impl true
  # An atomic update never calls change/3, so the hook is registered here too.
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp sync_changed(%{snmp_selection_changed?: true} = context, settings),
    do: MetricRuleSync.sync(settings, context.stored_threshold_names)

  defp sync_changed(%{metric_thresholds_changed?: true} = context, settings),
    do: MetricRuleSync.sync(settings, context.stored_threshold_names)

  defp sync_changed(_context, _settings), do: :ok
end

defmodule ServiceRadar.Inventory.Changes.ScheduleThresholdEvaluator do
  @moduledoc """
  Ash change that schedules the interface threshold worker when thresholds are enabled.

  When an interface setting is saved with a per-metric threshold that the worker
  evaluates, or with `threshold_enabled: true`, this change ensures that the
  InterfaceThresholdWorker is scheduled to evaluate threshold conditions.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Changes.AfterAction
  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadar.Inventory.InterfaceThresholdWorker

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    AfterAction.after_action(changeset, &schedule_if_enabled/1)
  end

  @impl true
  # An atomic update never calls change/3, so the hook is registered here too.
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp schedule_if_enabled(record) do
    if thresholds_enabled?(record) do
      schedule_threshold_evaluator(record)
    end
  end

  defp thresholds_enabled?(record) do
    record.threshold_enabled ||
      record
      |> InterfaceMetrics.stored_thresholds()
      |> Enum.any?(fn {metric, config} ->
        InterfaceMetrics.evaluated_threshold?(record.metrics_selected, metric, config)
      end)
  end

  defp schedule_threshold_evaluator(record) do
    case InterfaceThresholdWorker.ensure_scheduled() do
      {:ok, :already_scheduled} ->
        Logger.debug("Interface threshold evaluator already scheduled")

      {:ok, _job} ->
        Logger.info("Scheduled interface threshold evaluator",
          device_id: record.device_id,
          interface_uid: record.interface_uid
        )

      {:error, :oban_unavailable} ->
        Logger.debug("Interface threshold evaluator scheduling deferred (Oban unavailable)",
          device_id: record.device_id,
          interface_uid: record.interface_uid
        )

      {:error, {:oban_unavailable, message}} ->
        Logger.debug("Interface threshold evaluator scheduling deferred (Oban unavailable)",
          device_id: record.device_id,
          interface_uid: record.interface_uid,
          reason: message
        )

      {:error, reason} ->
        Logger.error("Failed to schedule interface threshold evaluator",
          device_id: record.device_id,
          interface_uid: record.interface_uid,
          reason: inspect(reason)
        )
    end
  end
end

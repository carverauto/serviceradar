defmodule ServiceRadar.Inventory.Changes.NormalizeInterfaceMetricsConfig do
  @moduledoc """
  Normalizes interface metrics settings so disablement consistently clears selections
  and composite group configuration.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Inventory.InterfaceMetrics

  @impl true
  def change(%{action: %{name: :upsert}} = changeset, _opts, _context) do
    # An upsert for a favorite or a chart group has create defaults, not the
    # existing row. Forcing those defaults here would clear live selections.
    if Enum.any?([:metrics_enabled, :metrics_selected], fn key ->
         Ash.Changeset.changing_attribute?(changeset, key) and key not in changeset.defaults
       end) do
      normalize_changes(changeset)
    else
      changeset
    end
  end

  def change(changeset, _opts, _context), do: normalize_changes(changeset)

  defp normalize_changes(changeset) do
    metrics_enabled = Ash.Changeset.get_attribute(changeset, :metrics_enabled)
    metrics_selected = Ash.Changeset.get_attribute(changeset, :metrics_selected)

    {normalized_selected, normalized_enabled} = normalize(metrics_selected, metrics_enabled)

    changeset
    |> Ash.Changeset.force_change_attribute(:metrics_selected, normalized_selected)
    |> Ash.Changeset.force_change_attribute(:metrics_enabled, normalized_enabled)
    |> maybe_clear_metric_groups(normalized_selected)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @doc false
  def normalize(metrics_selected, metrics_enabled) do
    selected = normalize_selected(metrics_selected)

    enabled =
      case metrics_enabled do
        true -> true
        false -> false
        nil -> selected != []
      end

    cond do
      enabled and selected != [] ->
        {selected, true}

      enabled ->
        {InterfaceMetrics.default_selected(), true}

      true ->
        {[], false}
    end
  end

  defp normalize_selected(metrics) when is_list(metrics) do
    metrics
    |> Enum.map(&normalize_metric_name/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_selected(_), do: []

  defp normalize_metric_name(metric) when is_atom(metric), do: Atom.to_string(metric)
  defp normalize_metric_name(metric) when is_binary(metric), do: String.trim(metric)
  defp normalize_metric_name(metric), do: to_string(metric)

  defp maybe_clear_metric_groups(changeset, []),
    do: Ash.Changeset.force_change_attribute(changeset, :metric_groups, [])

  defp maybe_clear_metric_groups(changeset, _), do: changeset
end

defmodule ServiceRadar.Inventory.Changes.NormalizeInterfaceMetricsConfig do
  @moduledoc """
  Normalizes interface metrics settings so disablement consistently clears selections
  and the composite groups of the metric source being disabled. The source comes
  from `metric_source` in the changeset context and is SNMP when absent.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadar.Inventory.InterfaceSettings

  @impl true
  def change(%{action: %{name: :upsert}} = changeset, _opts, _context) do
    # An upsert for a favorite or a chart group has create defaults, not the
    # existing row. Forcing those defaults here would clear live selections.
    if InterfaceMetrics.selection_changed?(changeset) do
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

  defp maybe_clear_metric_groups(%{action: %{name: :upsert}} = changeset, []) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case upsert_groups(changeset) do
        {:ok, groups} -> clear_metric_groups(changeset, groups)
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
  end

  # An atomic update has no stored groups to separate by source.
  defp maybe_clear_metric_groups(
         %{data: %Ash.Changeset.OriginalDataNotAvailable{}} = changeset,
         []
       ),
       do: changeset

  defp maybe_clear_metric_groups(changeset, []),
    do: clear_metric_groups(changeset, Ash.Changeset.get_attribute(changeset, :metric_groups))

  defp maybe_clear_metric_groups(changeset, _), do: changeset

  defp clear_metric_groups(changeset, groups) do
    source = changeset.context[:metric_source] || :snmp

    Ash.Changeset.force_change_attribute(
      changeset,
      :metric_groups,
      other_source_groups(groups || [], source)
    )
  end

  @doc false
  def other_source_groups(groups, source) do
    Enum.filter(groups, fn group ->
      metrics = group["metrics"] || group[:metrics] || []
      Enum.any?(metrics, &(InterfaceMetrics.agent_counter?(&1) != (source == :sysmon)))
    end)
  end

  defp upsert_groups(changeset) do
    if Ash.Changeset.changing_attribute?(changeset, :metric_groups) and
         :metric_groups not in changeset.defaults do
      {:ok, Ash.Changeset.get_attribute(changeset, :metric_groups)}
    else
      key =
        Map.new([:device_id, :interface_uid], &{&1, Ash.Changeset.get_attribute(changeset, &1)})

      InterfaceSettings
      |> Ash.Query.for_read(:by_interface, key, actor: SystemActor.system(:interface_settings))
      |> Ash.read_one()
      |> case do
        {:ok, nil} -> {:ok, []}
        {:ok, settings} -> {:ok, settings.metric_groups}
        {:error, error} -> {:error, error}
      end
    end
  end
end

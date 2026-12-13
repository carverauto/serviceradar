defmodule ServiceRadar.Inventory.Changes.NormalizeInterfaceMetricsConfig do
  @moduledoc """
  Normalizes interface metrics settings so disablement consistently clears selections
  and the composite groups of the metric source being disabled. The SNMP selection
  and the Sysmon chart selection are separate fields and never change each other.

  A chart group save that names its `metric_source` in the context replaces only the
  groups of that source. The stored groups of the other source are kept.

  An upsert records `snmp_selection_changed?` and `metric_thresholds_changed?` in the
  context, so later changes act only when the stored SNMP settings really differ.

  A percentage threshold is accepted on octet counters only. One already stored on
  another counter is kept until the operator changes it.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadar.Inventory.InterfaceSettings

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> keep_other_source_groups()
    |> normalize_snmp_selection()
    |> clear_hidden_sysmon_groups()
    |> reject_new_percentages()
    |> record_snmp_changes()
  end

  defp reject_new_percentages(changeset) do
    cond do
      not InterfaceMetrics.supplied?(changeset, :metric_thresholds) ->
        changeset

      changeset.action_type == :update ->
        reject_new_percentages(changeset, changeset.data)

      true ->
        Ash.Changeset.before_action(changeset, fn changeset ->
          case stored_settings(changeset) do
            {:ok, stored} -> reject_new_percentages(changeset, stored)
            {:error, error} -> Ash.Changeset.add_error(changeset, error)
          end
        end)
    end
  end

  defp reject_new_percentages(changeset, stored) do
    proposed = %{metric_thresholds: Ash.Changeset.get_attribute(changeset, :metric_thresholds)}

    case InterfaceMetrics.invalid_percentages(proposed) --
           InterfaceMetrics.invalid_percentages(stored) do
      [] ->
        changeset

      names ->
        Ash.Changeset.add_error(changeset,
          field: :metric_thresholds,
          message: "percentage applies to octet counters only: #{Enum.join(names, ", ")}"
        )
    end
  end

  defp keep_other_source_groups(
         %{action: %{name: :upsert}, context: %{metric_source: source}} = changeset
       ) do
    if InterfaceMetrics.supplied?(changeset, :metric_groups) do
      Ash.Changeset.before_action(changeset, &merge_stored_groups(&1, source))
    else
      changeset
    end
  end

  defp keep_other_source_groups(changeset), do: changeset

  defp merge_stored_groups(changeset, source) do
    case stored_settings(changeset) do
      {:ok, stored} ->
        supplied = Ash.Changeset.get_attribute(changeset, :metric_groups) || []
        own = Enum.filter(supplied, &(InterfaceMetrics.group_source(&1) == source))
        groups = other_source_groups(metric_groups(stored), source) ++ own
        Ash.Changeset.force_change_attribute(changeset, :metric_groups, groups)

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  # A favorite, chart group or Sysmon edit leaves the SNMP selection unset. Forcing
  # the create defaults here would clear live selections.
  defp normalize_snmp_selection(changeset) do
    if InterfaceMetrics.selection_supplied?(changeset) do
      metrics_enabled = Ash.Changeset.get_attribute(changeset, :metrics_enabled)
      metrics_selected = Ash.Changeset.get_attribute(changeset, :metrics_selected)

      {normalized_selected, normalized_enabled} = normalize(metrics_selected, metrics_enabled)

      changeset
      |> Ash.Changeset.force_change_attribute(:metrics_selected, normalized_selected)
      |> Ash.Changeset.force_change_attribute(:metrics_enabled, normalized_enabled)
      |> maybe_clear_metric_groups(normalized_selected, :snmp)
    else
      changeset
    end
  end

  defp clear_hidden_sysmon_groups(changeset) do
    case Ash.Changeset.fetch_change(changeset, :sysmon_metrics_selected) do
      {:ok, []} -> maybe_clear_metric_groups(changeset, [], :sysmon)
      _ -> changeset
    end
  end

  defp record_snmp_changes(%{action: %{name: :upsert}} = changeset) do
    selection? = InterfaceMetrics.selection_supplied?(changeset)
    thresholds? = InterfaceMetrics.supplied?(changeset, :metric_thresholds)

    if selection? or thresholds? do
      Ash.Changeset.before_action(changeset, fn changeset ->
        case stored_settings(changeset) do
          {:ok, stored} ->
            proposed =
              Map.new(
                [:metrics_enabled, :metrics_selected, :metric_thresholds],
                &{&1, Ash.Changeset.get_attribute(changeset, &1)}
              )

            Ash.Changeset.set_context(changeset, %{
              snmp_selection_changed?:
                selection? and
                  (is_nil(stored) or not InterfaceMetrics.same_selection?(stored, proposed)),
              metric_thresholds_changed?:
                thresholds? and
                  (is_nil(stored) or not InterfaceMetrics.same_thresholds?(stored, proposed))
            })

          {:error, error} ->
            Ash.Changeset.add_error(changeset, error)
        end
      end)
    else
      changeset
    end
  end

  defp record_snmp_changes(changeset), do: changeset

  @impl true
  def atomic(changeset, opts, context) do
    if InterfaceMetrics.supplied?(changeset, :metric_thresholds),
      do: {:not_atomic, "thresholds are checked against the stored settings"},
      else: {:ok, change(changeset, opts, context)}
  end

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

  defp maybe_clear_metric_groups(%{action: %{name: :upsert}} = changeset, [], source) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case upsert_groups(changeset) do
        {:ok, groups} -> clear_metric_groups(changeset, groups, source)
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
  end

  # An atomic update has no stored groups to separate by source.
  defp maybe_clear_metric_groups(
         %{data: %Ash.Changeset.OriginalDataNotAvailable{}} = changeset,
         [],
         _source
       ),
       do: changeset

  defp maybe_clear_metric_groups(changeset, [], source),
    do:
      clear_metric_groups(
        changeset,
        Ash.Changeset.get_attribute(changeset, :metric_groups),
        source
      )

  defp maybe_clear_metric_groups(changeset, _, _source), do: changeset

  defp clear_metric_groups(changeset, groups, source) do
    Ash.Changeset.force_change_attribute(
      changeset,
      :metric_groups,
      other_source_groups(groups || [], source)
    )
  end

  @doc false
  def other_source_groups(groups, source),
    do: Enum.reject(groups, &(InterfaceMetrics.group_source(&1) == source))

  defp upsert_groups(changeset) do
    if InterfaceMetrics.supplied?(changeset, :metric_groups) do
      {:ok, Ash.Changeset.get_attribute(changeset, :metric_groups)}
    else
      with {:ok, stored} <- stored_settings(changeset), do: {:ok, metric_groups(stored)}
    end
  end

  defp metric_groups(nil), do: []
  defp metric_groups(settings), do: settings.metric_groups || []

  defp stored_settings(changeset) do
    key = Map.new([:device_id, :interface_uid], &{&1, Ash.Changeset.get_attribute(changeset, &1)})

    InterfaceSettings
    |> Ash.Query.for_read(:by_interface, key, actor: SystemActor.system(:interface_settings))
    |> Ash.read_one()
  end
end

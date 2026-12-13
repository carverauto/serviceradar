defmodule ServiceRadar.Inventory.Changes.NormalizeInterfaceMetricsConfig do
  @moduledoc """
  Normalizes interface metrics settings so disablement consistently clears selections
  and the composite groups of the metric source being disabled. The SNMP selection
  and the Sysmon chart selection are separate fields and never change each other.

  A chart group save that names its `metric_source` in the context replaces only the
  groups of that source. The stored groups of the other source are kept.

  A save records `snmp_selection_changed?` and `metric_thresholds_changed?` in the
  context, so later changes act only when the stored SNMP settings really differ. An
  interface without stored settings counts as off.

  Enabling SNMP collection without naming counters selects the discovered ones. A save
  that adds counters is rejected when none of its counters can be polled. Agent
  counters and interfaces charted from Sysmon are not checked.

  A percentage threshold is accepted on octet counters only. One already stored on
  another counter is kept until the operator changes it.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Changes.SyncSnmpInterfaceConfig
  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadar.Inventory.InterfaceSettings

  @stored_record_fields [
    :metrics_enabled,
    :metrics_selected,
    :sysmon_metrics_selected,
    :metric_thresholds
  ]

  @snmp_off %{metrics_enabled: false, metrics_selected: [], metric_thresholds: %{}}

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
      |> Ash.Changeset.set_context(%{
        default_snmp_selection?: normalized_enabled and normalize_selected(metrics_selected) == []
      })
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

  defp record_snmp_changes(changeset) do
    selection? = InterfaceMetrics.selection_supplied?(changeset)
    thresholds? = InterfaceMetrics.supplied?(changeset, :metric_thresholds)

    if selection? or thresholds? do
      Ash.Changeset.before_action(changeset, fn changeset ->
        with {:ok, stored} <- stored_settings(changeset),
             stored = stored || @snmp_off,
             {:ok, changeset} <- resolve_selection(changeset, stored, selection?) do
          proposed = proposed_settings(changeset)

          Ash.Changeset.set_context(changeset, %{
            snmp_selection_changed?:
              selection? and not InterfaceMetrics.same_selection?(stored, proposed),
            metric_thresholds_changed?:
              thresholds? and not InterfaceMetrics.same_thresholds?(stored, proposed)
          })
        else
          {:error, error} -> Ash.Changeset.add_error(changeset, error)
        end
      end)
    else
      changeset
    end
  end

  defp proposed_settings(changeset),
    do: Map.new(Map.keys(@snmp_off), &{&1, Ash.Changeset.get_attribute(changeset, &1)})

  defp resolve_selection(changeset, stored, selection?) do
    proposed = proposed_settings(changeset)

    if selection? and added_names(stored, proposed) != [] and
         not Enum.all?(proposed.metrics_selected, &InterfaceMetrics.agent_counter?/1) do
      case SyncSnmpInterfaceConfig.load_interface(settings_key(changeset),
             actor: SystemActor.system(:interface_settings)
           ) do
        {:ok, interface} ->
          changeset
          |> Ash.Changeset.set_context(%{checked_interface: interface})
          |> offered_selection(proposed, interface)

        {:error, :interface_not_found} ->
          {:error, unresolved_selection()}

        {:error, error} ->
          {:error, error}
      end
    else
      {:ok, changeset}
    end
  end

  defp offered_selection(changeset, proposed, interface) do
    offered =
      if is_integer(interface.if_index),
        do: InterfaceMetrics.pollable_names(interface.available_metrics),
        else: []

    selected =
      if changeset.context[:default_snmp_selection?],
        do: InterfaceMetrics.default_selected(offered),
        else: proposed.metrics_selected

    cond do
      InterfaceMetrics.sysmon?(interface) ->
        {:ok, changeset}

      Enum.any?(selected, &(&1 in offered)) ->
        {:ok, Ash.Changeset.force_change_attribute(changeset, :metrics_selected, selected)}

      true ->
        {:error, unresolved_selection()}
    end
  end

  defp added_names(stored, %{metrics_enabled: true, metrics_selected: names}) do
    if stored.metrics_enabled, do: names -- (stored.metrics_selected || []), else: names
  end

  defp added_names(_stored, _proposed), do: []

  defp unresolved_selection do
    Ash.Error.Changes.InvalidAttribute.exception(
      field: :metrics_selected,
      message:
        "None of the selected counters can be polled on this interface. Run interface discovery, then choose from the counters it lists."
    )
  end

  @impl true
  def atomic(changeset, opts, context) do
    if Enum.any?(@stored_record_fields, &InterfaceMetrics.supplied?(changeset, &1)),
      do: {:not_atomic, "selections and thresholds are saved against the stored settings"},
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

  defp stored_settings(%{action_type: :update, data: stored}), do: {:ok, stored}

  defp stored_settings(changeset) do
    InterfaceSettings
    |> Ash.Query.for_read(:by_interface, settings_key(changeset),
      actor: SystemActor.system(:interface_settings)
    )
    |> Ash.read_one()
  end

  defp settings_key(changeset),
    do: Map.new([:device_id, :interface_uid], &{&1, Ash.Changeset.get_attribute(changeset, &1)})
end

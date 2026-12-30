defmodule ServiceRadar.Inventory.Changes.NormalizeInterfaceMetricsConfig do
  @moduledoc """
  Normalizes interface metrics settings so disablement consistently clears selections
  and the composite groups of the metric source being disabled. The SNMP selection
  and the Sysmon chart selection are separate fields and never change each other.
  Each stores a counter once.

  A chart group save that names its `metric_source` in the context replaces only the
  groups of that source. The stored groups of the other source are kept.

  A save of the SNMP selection or thresholds records `snmp_selection_changed?` and the
  settings it replaces, `stored_snmp_settings`, in the context, so later changes act
  only on what really differs. An interface without stored settings counts as off.

  A save that names only the enabled flag or only the counters keeps the stored value of
  the other. Enabling SNMP collection with no stored counters, or with an empty list of
  them, selects the discovered ones, whatever is stored. A changed selection is rejected when
  none of its counters can be polled, unless the interface is charted from Sysmon. An
  agent counter belongs in the Sysmon chart selection, so adding one here is rejected
  even while collection is off. One already stored here is kept beside chosen defaults.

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
    |> unique_sysmon_selection()
    |> clear_hidden_sysmon_groups()
    |> reject_new_percentages()
    |> record_snmp_changes()
  end

  defp reject_new_percentages(changeset) do
    if InterfaceMetrics.supplied?(changeset, :metric_thresholds),
      do: with_stored(changeset, &reject_new_percentages/2),
      else: changeset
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
       )
       when source in [:sysmon, :snmp] do
    if InterfaceMetrics.supplied?(changeset, :metric_groups),
      do: with_stored(changeset, &merge_stored_groups(&1, &2, source)),
      else: changeset
  end

  defp keep_other_source_groups(changeset), do: changeset

  defp merge_stored_groups(changeset, stored, source) do
    supplied = Ash.Changeset.get_attribute(changeset, :metric_groups) || []
    own = Enum.filter(supplied, &(InterfaceMetrics.group_source(&1) == source))
    groups = other_source_groups(metric_groups(stored), source) ++ own
    Ash.Changeset.force_change_attribute(changeset, :metric_groups, groups)
  end

  # A favorite, chart group or Sysmon edit leaves the SNMP selection unset. Forcing
  # the create defaults here would clear live selections.
  defp normalize_snmp_selection(changeset) do
    if InterfaceMetrics.selection_supplied?(changeset),
      do: with_stored(changeset, &normalize_snmp_selection/2),
      else: changeset
  end

  defp normalize_snmp_selection(changeset, stored) do
    metrics_selected =
      normalize_selected(supplied_or_stored(changeset, stored, :metrics_selected))

    stored_selected = if stored, do: stored.metrics_selected || [], else: []

    case Enum.filter(metrics_selected -- stored_selected, &InterfaceMetrics.agent_counter?/1) do
      [] ->
        normalize_snmp_selection(changeset, stored, metrics_selected)

      names ->
        Ash.Changeset.add_error(changeset,
          field: :metrics_selected,
          message:
            "Sysmon counters are charted, not polled. Save them in sysmon_metrics_selected: #{Enum.join(names, ", ")}"
        )
    end
  end

  defp normalize_snmp_selection(changeset, stored, metrics_selected) do
    metrics_enabled = supplied_or_stored(changeset, stored, :metrics_enabled)
    {normalized_selected, normalized_enabled} = normalize(metrics_selected, metrics_enabled)

    changeset =
      changeset
      |> Ash.Changeset.set_context(%{
        default_snmp_selection?: normalized_enabled and metrics_selected == []
      })
      |> Ash.Changeset.force_change_attribute(:metrics_selected, normalized_selected)
      |> Ash.Changeset.force_change_attribute(:metrics_enabled, normalized_enabled)

    if normalized_selected == [] and changeset.context[:metric_source] != :gnmi,
      do: clear_metric_groups(changeset, stored, :snmp),
      else: changeset
  end

  defp unique_sysmon_selection(changeset) do
    case Ash.Changeset.fetch_change(changeset, :sysmon_metrics_selected) do
      {:ok, [_ | _] = names} ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :sysmon_metrics_selected,
          Enum.uniq(names)
        )

      _ ->
        changeset
    end
  end

  defp clear_hidden_sysmon_groups(changeset) do
    case Ash.Changeset.fetch_change(changeset, :sysmon_metrics_selected) do
      {:ok, []} -> with_stored(changeset, &clear_metric_groups(&1, &2, :sysmon))
      _ -> changeset
    end
  end

  defp record_snmp_changes(%{context: %{metric_source: :gnmi}} = changeset), do: changeset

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
            stored_snmp_settings: Map.take(stored, Map.keys(@snmp_off))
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

    if selection? and proposed.metrics_enabled and
         (changeset.context.default_snmp_selection? or
            not InterfaceMetrics.same_selection?(stored, proposed)) do
      case SyncSnmpInterfaceConfig.load_interface(settings_key(changeset),
             actor: SystemActor.system(:interface_settings)
           ) do
        {:ok, interface} ->
          changeset
          |> Ash.Changeset.set_context(%{checked_interface: interface})
          |> offered_selection(stored, proposed, interface)

        {:error, :interface_not_found} ->
          {:error, SyncSnmpInterfaceConfig.unresolved_selection()}

        {:error, error} ->
          {:error, error}
      end
    else
      {:ok, changeset}
    end
  end

  defp offered_selection(changeset, stored, proposed, interface) do
    offered =
      if is_integer(interface.if_index),
        do: InterfaceMetrics.pollable_names(interface.available_metrics),
        else: []

    defaults? = changeset.context.default_snmp_selection?

    selected =
      if defaults?,
        do:
          InterfaceMetrics.default_selected(offered) ++
            Enum.filter(stored.metrics_selected || [], &InterfaceMetrics.agent_counter?/1),
        else: proposed.metrics_selected

    cond do
      InterfaceMetrics.sysmon?(interface) ->
        {:ok, changeset}

      Enum.any?(selected, &(&1 in offered)) ->
        {:ok, Ash.Changeset.force_change_attribute(changeset, :metrics_selected, selected)}

      not defaults? and stored.metrics_enabled and
          proposed.metrics_selected -- (stored.metrics_selected || []) == [] ->
        {:ok, changeset}

      true ->
        {:error, SyncSnmpInterfaceConfig.unresolved_selection()}
    end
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

  defp clear_metric_groups(changeset, stored, source) do
    groups = supplied_or_stored(changeset, stored, :metric_groups) || []

    Ash.Changeset.force_change_attribute(
      changeset,
      :metric_groups,
      other_source_groups(groups, source)
    )
  end

  @doc false
  def other_source_groups(groups, source),
    do: Enum.reject(groups, &(InterfaceMetrics.group_source(&1) == source))

  defp supplied_or_stored(changeset, stored, key) do
    if is_nil(stored) or InterfaceMetrics.supplied?(changeset, key),
      do: Ash.Changeset.get_attribute(changeset, key),
      else: Map.get(stored, key)
  end

  defp metric_groups(nil), do: []
  defp metric_groups(settings), do: settings.metric_groups || []

  defp with_stored(%{action_type: :update, data: stored} = changeset, fun),
    do: fun.(changeset, stored)

  defp with_stored(changeset, fun) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case stored_settings(changeset) do
        {:ok, stored} -> fun.(changeset, stored)
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
  end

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

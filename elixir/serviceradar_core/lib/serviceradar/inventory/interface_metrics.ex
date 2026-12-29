defmodule ServiceRadar.Inventory.InterfaceMetrics do
  @moduledoc """
  Shared defaults and collection source for per-interface settings.
  """

  alias ServiceRadar.EventWriter.OCSF

  @default_selected ["ifInOctets", "ifOutOctets"]
  @octet_counters ~w(ifInOctets ifOutOctets ifHCInOctets ifHCOutOctets)
  @agent_counters ~w(network.bytes_recv network.bytes_sent network.packets_recv network.packets_sent)

  @counter_names for {legacy, high_capacity} <- [
                       {"ifInOctets", "ifHCInOctets"},
                       {"ifOutOctets", "ifHCOutOctets"},
                       {"ifInUcastPkts", "ifHCInUcastPkts"},
                       {"ifOutUcastPkts", "ifHCOutUcastPkts"},
                       {"ifInMulticastPkts", "ifHCInMulticastPkts"},
                       {"ifOutMulticastPkts", "ifHCOutMulticastPkts"},
                       {"ifInBroadcastPkts", "ifHCInBroadcastPkts"},
                       {"ifOutBroadcastPkts", "ifHCOutBroadcastPkts"}
                     ],
                     name <- [legacy, high_capacity],
                     into: %{},
                     do: {name, [high_capacity, legacy]}

  @severity_ids %{
    "emergency" => OCSF.severity_fatal(),
    "critical" => OCSF.severity_critical(),
    "high" => OCSF.severity_high(),
    "warning" => OCSF.severity_medium(),
    "warn" => OCSF.severity_medium(),
    "info" => OCSF.severity_informational(),
    "informational" => OCSF.severity_informational(),
    "low" => OCSF.severity_low()
  }

  @severity_names Map.new(~w(emergency critical high warning info low), &{@severity_ids[&1], &1})

  @spec default_selected() :: [String.t()]
  def default_selected, do: @default_selected

  # A host can also be polled. Keep its discovered SNMP catalog authoritative.
  # Both the Ash resource and the SRQL interface row use string keys in metadata.
  @spec sysmon?(map() | nil) :: boolean()
  def sysmon?(%{if_index: index, metadata: metadata, available_metrics: metrics}),
    do: agent_port?(index, metadata, metrics)

  def sysmon?(%{"if_index" => index, "metadata" => metadata} = row),
    do: agent_port?(index, metadata, Map.get(row, "available_metrics"))

  def sysmon?(_), do: false

  @doc """
  The metrics discovered for an interface. The `available_metrics` jsonb[] column has
  been observed holding JSON-encoded strings instead of objects, so both are read.
  """
  @spec catalog(term()) :: [map()]
  def catalog(metrics), do: metrics |> List.wrap() |> Enum.flat_map(&catalog_entry/1)

  @doc "The base OID a catalog metric is polled at, its 64-bit one when supported."
  @spec metric_oid(map()) :: term()
  def metric_oid(metric) do
    oid_64bit = Map.get(metric, "oid_64bit") || Map.get(metric, :oid_64bit)
    oid = Map.get(metric, "oid") || Map.get(metric, :oid)

    if Map.get(metric, "supports_64bit") || Map.get(metric, :supports_64bit),
      do: oid_64bit || oid,
      else: oid
  end

  @doc "The catalog counters that can be polled, because discovery named their OID."
  @spec pollable_names(term()) :: [String.t()]
  def pollable_names(metrics) do
    for metric <- catalog(metrics),
        name = Map.get(metric, "name") || Map.get(metric, :name),
        oid = metric_oid(metric),
        is_binary(oid) and oid != "",
        uniq: true,
        do: to_string(name)
  end

  @doc """
  The counters a first SNMP selection collects: the octet counters on offer under
  either IF-MIB name, or every counter on offer when there is no octet counter.
  """
  @spec default_selected([String.t()]) :: [String.t()]
  def default_selected(offered) do
    octets =
      for name <- @default_selected,
          found = Enum.find([name | counter_names(name)], &(&1 in offered)),
          do: found

    if octets == [], do: offered, else: octets
  end

  @spec agent_counters() :: [String.t()]
  def agent_counters, do: @agent_counters

  @doc "Whether a selected name is an agent counter rather than an SNMP catalog metric."
  @spec agent_counter?(String.t() | atom()) :: boolean()
  def agent_counter?(name), do: to_string(name) in @agent_counters

  @doc "The IF-MIB names one SNMP interface counter is stored under, the 64-bit name first."
  @spec counter_names(String.t()) :: [String.t()]
  def counter_names(name), do: Map.get(@counter_names, name, [name])

  @doc "Whether a counter measures octets, the only SNMP rate a link speed percentage applies to."
  @spec octet_counter?(String.t()) :: boolean()
  def octet_counter?(name) do
    [base | _] = String.split(name, "::", parts: 2)
    String.trim(base) in @octet_counters
  end

  @doc "The counters that hold a percentage threshold although they do not measure octets."
  @spec invalid_percentages(map() | nil) :: [String.t()]
  def invalid_percentages(nil), do: []

  def invalid_percentages(settings) do
    for {name, %{"threshold_type" => "percentage"}} <- stored_thresholds(settings),
        not octet_counter?(name),
        do: name
  end

  @doc """
  Whether a threshold is evaluated: its own counter is among the collected ones, it is
  turned on with a comparison and a number, and a percentage measures octets. A
  percentage also needs a link speed, which is not part of the settings.
  """
  @spec evaluated_threshold?([String.t() | atom()] | nil, String.t(), term()) :: boolean()
  def evaluated_threshold?(selected, name, config) when is_map(config) do
    config = config |> Jason.encode!() |> Jason.decode!()

    name in Enum.map(selected || [], &to_string/1) and not agent_counter?(name) and
      enabled_flag?(config["enabled"], true) and
      is_binary(config["comparison"]) and
      String.downcase(config["comparison"]) in ~w(gt gte lt lte eq) and
      is_number(threshold_number(config["value"])) and
      (config["threshold_type"] != "percentage" or octet_counter?(name))
  end

  def evaluated_threshold?(_selected, _name, _config), do: false

  @doc "Whether a stored flag is on. A missing one takes the default, an unsupported one is off."
  @spec enabled_flag?(term(), boolean()) :: boolean()
  def enabled_flag?(nil, default), do: default

  def enabled_flag?(value, _default) when is_binary(value),
    do: String.downcase(value) in ~w(true 1 yes on)

  def enabled_flag?(value, _default), do: value == true

  @doc "The number a stored threshold holds, or nil unless all of the value is one."
  @spec threshold_number(term()) :: number() | nil
  def threshold_number(value) when is_number(value), do: value

  def threshold_number(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {number, ""} -> number
      _ -> nil
    end
  end

  def threshold_number(_value), do: nil

  @doc "The whole seconds a violation must last, from the leading integer of a stored duration."
  @spec duration_seconds(term()) :: non_neg_integer()
  def duration_seconds(value) when is_integer(value), do: max(value, 0)

  def duration_seconds(value) when is_binary(value) do
    case Integer.parse(value) do
      {seconds, _} -> max(seconds, 0)
      :error -> 0
    end
  end

  def duration_seconds(_value), do: 0

  @doc "The link speed percentages are measured against, the first positive one reported."
  @spec link_speed_bps(map() | nil) :: number() | nil
  def link_speed_bps(nil), do: nil

  def link_speed_bps(interface) do
    ["speed_bps", :speed_bps, "if_speed", :if_speed]
    |> Enum.map(&Map.get(interface, &1))
    |> Enum.find(&(is_number(&1) and &1 > 0))
  end

  @doc """
  The OCSF severity a threshold raises its events with: the numeric override of its
  event settings, else their severity name, else the name on the threshold itself.
  """
  @spec event_severity_id(map()) :: number()
  def event_severity_id(config) do
    config = config |> Jason.encode!() |> Jason.decode!()
    event = if is_map(config["event"]), do: config["event"], else: %{}

    if is_number(event["severity_id"]) do
      event["severity_id"]
    else
      name = Enum.find([event["severity"], config["severity"]], "warning", &is_binary/1)
      Map.get(@severity_ids, String.downcase(name), OCSF.severity_unknown())
    end
  end

  @doc "The name of the severity a threshold raises its events with, as settings spell it."
  @spec event_severity(map()) :: String.t()
  def event_severity(config), do: Map.get(@severity_names, event_severity_id(config), "unknown")

  @doc "The metric source that owns a chart group, by its stored counter names."
  @spec group_source(map()) :: :sysmon | :gnmi | :snmp
  def group_source(group) do
    metrics = group["metrics"] || group[:metrics] || []

    cond do
      metrics != [] and Enum.all?(metrics, &agent_counter?/1) -> :sysmon
      metrics != [] and Enum.all?(metrics, &String.starts_with?(to_string(&1), "gnmi.")) -> :gnmi
      true -> :snmp
    end
  end

  @doc "Whether the caller set the SNMP selection, as opposed to inheriting create defaults."
  @spec selection_supplied?(Ash.Changeset.t()) :: boolean()
  def selection_supplied?(changeset) do
    Enum.any?([:metrics_enabled, :metrics_selected], &supplied?(changeset, &1)) or
      is_map_key(changeset.arguments, :enabled)
  end

  @doc "Whether two settings collect the same SNMP metrics, in any order."
  @spec same_selection?(map(), map()) :: boolean()
  def same_selection?(left, right), do: collected(left) == collected(right)

  @doc "Whether two settings store the same thresholds, whatever their key types."
  @spec same_thresholds?(map(), map()) :: boolean()
  def same_thresholds?(left, right), do: stored_thresholds(left) == stored_thresholds(right)

  @doc """
  Whether the caller set the attribute, as opposed to inheriting its create default.
  An update drops a value equal to the stored one from its changes, so the submitted
  input counts as well.
  """
  @spec supplied?(Ash.Changeset.t(), atom()) :: boolean()
  def supplied?(changeset, key) do
    is_map_key(changeset.casted_attributes, key) or
      (Ash.Changeset.changing_attribute?(changeset, key) and key not in changeset.defaults)
  end

  defp collected(%{metrics_enabled: true, metrics_selected: names}),
    do: {true, (names || []) |> Enum.uniq() |> Enum.sort()}

  defp collected(_settings), do: {false, []}

  @doc "The thresholds of the settings by metric name, with the key types they are stored with."
  @spec stored_thresholds(map()) :: map()
  def stored_thresholds(%{metric_thresholds: thresholds}),
    do: (thresholds || %{}) |> Jason.encode!() |> Jason.decode!()

  defp agent_port?(index, %{"source" => source}, metrics),
    do:
      is_integer(index) and index > 0 and source in ["sysmon", "host_inventory"] and
        catalog(metrics) == []

  defp agent_port?(_, _, _), do: false

  defp catalog_entry(metric) when is_map(metric), do: [metric]

  defp catalog_entry(metric) when is_binary(metric) do
    case Jason.decode(metric) do
      {:ok, decoded} when is_map(decoded) -> [decoded]
      _ -> []
    end
  end

  defp catalog_entry(_metric), do: []
end

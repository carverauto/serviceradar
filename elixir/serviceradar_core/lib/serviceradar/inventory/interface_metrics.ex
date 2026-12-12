defmodule ServiceRadar.Inventory.InterfaceMetrics do
  @moduledoc """
  Shared defaults and collection source for per-interface settings.
  """

  @default_selected ["ifInOctets", "ifOutOctets"]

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

  defp agent_port?(index, %{"source" => source}, metrics),
    do:
      is_integer(index) and index > 0 and source in ["sysmon", "host_inventory"] and
        metrics in [nil, []]

  defp agent_port?(_, _, _), do: false
end

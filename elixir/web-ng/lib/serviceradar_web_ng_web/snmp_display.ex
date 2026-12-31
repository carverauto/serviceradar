defmodule ServiceRadarWebNGWeb.SnmpDisplay do
  @moduledoc """
  Display names for SNMP objects and traps promoted to events or alerts.

  The log promotion rule may override the message. Only a generated trap line is
  translated. The original event and alert still supply raw views, filter values,
  rule conditions, silences and notification routing.
  """

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.SNMP.MibCatalogLoader
  alias ServiceRadar.SNMP.MibTranslator

  @type lookup :: (String.t() -> {:ok, map() | nil} | {:error, term()})

  # An unresolved notification from trapd starts with the numeric OID and source.
  # Stored lines can also start with "SNMP trap ". Don't replace arbitrary numbers,
  # IP addresses, version strings or OIDs embedded in a rule's own text.
  @trap_line ~r/\A(?:SNMP trap )?(\.?\d+(?:\.\d+){4,})( from \S+.*)\z/s
  @messages ~w(message short_message finding_title)

  attr :value, :string, required: true
  attr :name, :string, default: nil
  attr :class, :string, default: nil

  @doc "A resolved object or prefix before the numeric value used for matching."
  def oid(assigns) do
    ~H"""
    <span class={["flex min-w-0 flex-col break-all", @class]}>
      <span :if={@name} data-role="snmp-name" class="text-sm font-medium text-sr-ink">{@name}</span>
      <code class="font-mono text-xs text-sr-muted">{@value}</code>
    </span>
    """
  end

  @doc "A qualified object name with the instance arcs returned by the active catalog."
  @spec object_name(term(), lookup()) :: String.t() | nil
  def object_name(oid, lookup \\ &MibCatalogLoader.lookup_oid/1)

  def object_name(oid, lookup) when is_binary(oid) do
    with value when value != "" <- oid |> String.trim() |> String.trim("."),
         {:ok, %{name: name} = entry} when is_binary(name) and name != "" <- lookup.(value) do
      case entry[:module] do
        mod when is_binary(mod) and mod != "" -> "#{mod}::#{with_instance(entry)}"
        _ -> with_instance(entry)
      end
    else
      _ -> nil
    end
  end

  def object_name(_, _), do: nil

  @doc "Renders the trap name when a title or a live summary has only a stored line."
  @spec line(term(), lookup()) :: term()
  def line(text, lookup \\ &MibCatalogLoader.lookup_oid/1)

  def line(text, lookup) when is_binary(text) do
    with [oid, rest] <- trap_line(text),
         {:ok, %{name: name} = entry} when is_binary(name) and name != "" <- lookup.(normalize(oid)) do
      with_instance(entry) <> rest
    else
      _ -> text
    end
  end

  def line(text, _), do: text

  @doc "A presentation copy of a promoted alert. Keep the stored values for rules and actions."
  @spec alert(map() | nil, lookup()) :: map() | nil
  def alert(row, lookup \\ &MibCatalogLoader.lookup_oid/1)

  def alert(%{} = row, lookup) do
    for field <- ~w(title description), is_binary(row[field]), reduce: row do
      shown -> Map.put(shown, field, line(row[field], lookup))
    end
  end

  def alert(other, _), do: other

  @doc """
  Builds a display copy. A promoted event retains the source log's attributes in
  unmapped.log_attributes. Reuse the trap viewer's value decoding and redaction
  when those are present. A custom title stays independent of the trap line.
  """
  @spec event(map() | nil, lookup()) :: map() | nil
  def event(row, lookup \\ &MibCatalogLoader.lookup_oid/1)

  def event(%{} = row, lookup) do
    original = row["message"] || row["short_message"]

    case trap_line(original) do
      [oid, _rest] ->
        shown = translated_body(row, oid, original, lookup) || line(original, lookup)

        for field <- @messages, row[field] == original, reduce: row do
          copy -> Map.put(copy, field, shown)
        end

      _ ->
        row
    end
  end

  def event(other, _), do: other

  defp translated_body(row, oid, original, lookup) do
    with %{} = unmapped <- document(row["unmapped"]),
         %{"snmp" => %{} = snmp} = attrs <- document(unmapped["log_attributes"]),
         true <- valid_trap?(snmp),
         source when is_binary(source) and source != "" <- attrs["source_ip"] || snmp["source_ip"],
         log = %{"attributes" => attrs, "body" => original, "source_ip" => source},
         %{resolved?: true, trap_oid: resolved, body: body} <- MibTranslator.trap_view_model(log, lookup: lookup),
         true <- normalize(oid) == resolved do
      body
    else
      _ -> nil
    end
  end

  defp valid_trap?(snmp) do
    trap = snmp["trap"]
    vars = snmp["varbinds"] || []
    (is_nil(trap) or is_map(trap)) and is_list(vars) and Enum.all?(vars, &(is_map(&1) and is_binary(&1["oid"])))
  end

  # SRQL may expose a stored document as a map or as a text column.
  defp document(%{} = doc), do: doc

  defp document(text) when is_binary(text) do
    with true <- String.contains?(text, "snmp"),
         {:ok, %{} = doc} <- Jason.decode(text) do
      doc
    else
      _ -> nil
    end
  end

  defp document(_), do: nil

  defp trap_line(text) when is_binary(text), do: Regex.run(@trap_line, text, capture: :all_but_first)
  defp trap_line(_), do: nil

  defp normalize(oid), do: String.trim_leading(oid, ".")
  defp with_instance(%{name: name} = entry), do: Enum.join([name | entry[:instance] || []], ".")
end

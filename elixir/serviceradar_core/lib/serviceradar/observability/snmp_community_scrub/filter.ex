defmodule ServiceRadar.Observability.SnmpCommunityScrub.Filter do
  @moduledoc """
  The conditions that find candidate rows, in SQL that CNPG and StarRocks share.

  `columns` are the SQL texts of a target's columns. A row that matches can still
  be clean, and a redacted row can still match: only the redaction decides
  whether a row changes. No condition holds a community.
  """

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpTrapRedaction
  alias ServiceRadar.Observability.StatefulAlertEngine.IncidentGroup

  @doc """
  Matches a row that can hold an SNMP community under its name, in any case of
  letters: one that names the `snmpTrapCommunity` object, one that holds both
  `community` and `snmp`, or one with the words behind which a device reports a
  refused name. A row that holds only `community`, as a BGP log does, is not read.
  """
  @spec marked([String.t()]) :: String.t()
  def marked(columns) do
    lower = Enum.map(columns, &"lower(#{&1})")

    "(#{any(lower, "%#{SnmpTrapRedaction.community_oid()}%")} OR " <>
      "#{any(lower, "%community name%")} OR #{any(lower, "%community string%")} OR " <>
      "(#{any(lower, "%community%")} AND #{any(lower, "%snmp%")}))"
  end

  @doc """
  Matches a row that holds the text of a trap or its `snmp.detail`.
  """
  @spec open_trap([String.t()]) :: String.t()
  def open_trap(columns) do
    unredacted = Enum.map(columns, &"replace(#{&1}, ': #{SecretRedaction.redacted()}', '')")

    trap_text(unredacted, columns)
  end

  @doc """
  Matches a row that can repeat a trap: its text, or a value of it in the group key
  or the group values of an alert rule. A redacted one is read as well: a part of
  another community can be left behind the marker.
  """
  @spec copy([String.t()]) :: String.t()
  def copy(columns), do: "(#{trap_text(columns, columns)} OR #{any(columns, "%snmp.community%")})"

  defp trap_text(texts, columns) do
    "(#{any(texts, "%SNMP trap %: %")} OR #{any(columns, "%snmp.detail%")})"
  end

  @doc "Matches a row that says it comes from a trap."
  @spec trap_origin([String.t()], String.t()) :: String.t()
  def trap_origin(columns, origin) do
    "(#{origin} LIKE '%snmp%' OR #{any(columns, ~s(%"logs.snmp%))})"
  end

  @doc "Matches a rule-state snapshot that retains masked group fields."
  @spec masked_group([String.t()]) :: String.t()
  def masked_group(columns), do: any(columns, ~s(%"#{IncidentGroup.fields_key()}"%))

  @doc """
  Search already-redacted words for a fragment that survives JSON escaping.
  Even a text column can hold a serialized document inside another document.
  The longest unchanged part narrows the scan. Only a full match in memory
  authorizes changing the value.
  """
  @spec stored_words(String.t(), atom()) :: [String.t()]
  def stored_words(words, type) do
    fragment =
      words
      |> String.split(~r|[\x00-\x1F"\\/]+|, trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.max_by(&byte_size/1, fn -> "" end)

    if fragment == "", do: escaped_words(words, type), else: [fragment]
  end

  # A slash survives even optional escaping. For a quote or control character,
  # look for the escape in documents and also the original in plain text.
  defp escaped_words(words, type) do
    cond do
      String.contains?(words, "/") -> ["/"]
      String.contains?(words, "\\") -> ["\\"]
      String.contains?(words, "\"") -> with_plain_text(words, type, "\\\"")
      true -> with_plain_text(words, type, "\\")
    end
  end

  defp with_plain_text(words, :text, escaped) do
    if words == "" or String.contains?(words, "\0"), do: [escaped], else: [words, escaped]
  end

  defp with_plain_text(_words, _type, escaped), do: [escaped]

  defp any(columns, pattern),
    do: "(" <> Enum.map_join(columns, " OR ", &"#{&1} LIKE '#{pattern}'") <> ")"
end

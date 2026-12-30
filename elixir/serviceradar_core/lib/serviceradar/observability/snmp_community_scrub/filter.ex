defmodule ServiceRadar.Observability.SnmpCommunityScrub.Filter do
  @moduledoc """
  The conditions that find candidate rows, in SQL that CNPG and StarRocks share.

  `columns` are the SQL texts of a target's columns. A row that matches can still
  be clean, and a redacted row can still match: only the redaction decides
  whether a row changes. No condition holds a community.
  """

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpTrapRedaction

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
  Matches a row that holds the text of a trap or its `snmp.detail`, but not the
  varbinds that tell what the text is.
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
    "((#{any(texts, "%SNMP trap %: %")} OR #{any(columns, "%snmp.detail%")}) AND " <>
      "#{without_varbinds(columns)})"
  end

  @doc "Matches a row that says it comes from a trap, but holds no varbinds."
  @spec trap_origin([String.t()], String.t()) :: String.t()
  def trap_origin(columns, origin) do
    "((#{origin} LIKE '%snmp%' OR #{any(columns, ~s(%"logs.snmp%))}) AND " <>
      "#{without_varbinds(columns)})"
  end

  @doc """
  Words of a trap's text in each form in which a column of `type` can hold them. In a
  JSON document a control character has upper-case digits when Elixir wrote it, and
  lower-case ones when PostgreSQL did.
  """
  @spec stored_words(String.t(), :text | atom()) :: [String.t()]
  def stored_words(words, :text), do: [words]

  def stored_words(words, _json) do
    encoded = words |> Jason.encode!() |> String.slice(1..-2//1)
    Enum.uniq([encoded, Regex.replace(~r/\\(?:u[0-9A-F]{4}|.)/s, encoded, &String.downcase/1)])
  end

  defp without_varbinds(columns) do
    "(" <>
      Enum.map_join(columns, " AND ", &~s[coalesce(#{&1}, '') NOT LIKE '%"varbinds"%']) <> ")"
  end

  defp any(columns, pattern),
    do: "(" <> Enum.map_join(columns, " OR ", &"#{&1} LIKE '#{pattern}'") <> ")"
end

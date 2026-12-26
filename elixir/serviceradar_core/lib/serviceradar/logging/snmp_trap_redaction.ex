defmodule ServiceRadar.Logging.SnmpTrapRedaction do
  @moduledoc """
  Removes the SNMP community, a device credential, from SNMP trap log records.

  A trap carries its community in the message header, and a trap forwarded by a
  proxy also carries it in the snmpTrapCommunity varbind (RFC 3584). An earlier
  trap rule stored the header value as `snmp.community` and copied the varbind's
  text into the trap's `snmp.detail` and the end of its body. The varbind text
  is matched in the form that rule extracted (the text after the value's type,
  with its trailing whitespace) and in the trimmed form the trap daemon used.

  A log body may also hold a trap as serialized JSON. `redact_serialized/1`
  decodes such a body, applies the decoded-value redaction once and re-encodes
  it only when that changed something. A string inside the decoded structure is
  redacted as text and is not decoded again.

  `ServiceRadar.Logging.SecretRedaction` is the public entry point; this module
  holds the parts that exist only for SNMP traps.
  """

  alias ServiceRadar.Logging.SecretRedaction

  # snmpTrapCommunity.0, in both spellings of a numeric OID.
  @snmp_trap_community_oids ["1.3.6.1.6.3.18.1.4.0", ".1.3.6.1.6.3.18.1.4.0"]

  # A serialized body is decoded only when it holds one of these; the second also finds the
  # dotted OID spelling.
  @serialized_markers ["community", "1.3.6.1.6.3.18.1.4.0"]

  @doc false
  @spec redact_serialized(String.t()) :: String.t()
  def redact_serialized(text) when is_binary(text) do
    with true <- serialized_candidate?(text),
         {:ok, decoded} when is_map(decoded) or is_list(decoded) <- Jason.decode(text),
         redacted when redacted != decoded <- SecretRedaction.redact_value(decoded) do
      Jason.encode!(redacted)
    else
      _unchanged -> text
    end
  end

  defp serialized_candidate?(text) do
    :binary.match(text, @serialized_markers) != :nomatch and
      String.starts_with?(String.trim_leading(text), ["{", "["])
  end

  @doc false
  @spec strip(map()) :: map()
  def strip(payload) when is_map(payload) do
    communities = communities(payload)

    payload
    |> Map.delete("community")
    |> reject_community_varbinds()
    |> redact_trap_text("body", communities)
  end

  @doc false
  @spec redact_record(map()) :: map()
  def redact_record(%{"attributes" => %{"snmp" => snmp} = attributes} = record)
      when is_map(snmp) do
    communities = communities(snmp)
    snmp = snmp |> redact_snmp_map() |> SecretRedaction.redact_value()

    redact_trap_text(
      %{record | "attributes" => %{attributes | "snmp" => snmp}},
      "body",
      communities
    )
  end

  def redact_record(record), do: record

  @doc false
  @spec redact_snmp_map(map()) :: map()
  def redact_snmp_map(snmp) when is_map(snmp) do
    communities = communities(snmp)

    snmp
    |> Map.replace("community", SecretRedaction.redacted())
    |> redact_trap_text("detail", communities)
  end

  @doc false
  @spec redact_varbind(term()) :: term()
  def redact_varbind(%{"oid" => oid, "value" => _} = varbind)
      when oid in @snmp_trap_community_oids,
      do: %{varbind | "value" => SecretRedaction.redacted()}

  def redact_varbind(value), do: value

  # The community values a trap carries, and each form of a forwarded varbind's text.
  defp communities(snmp) do
    community = if is_binary(snmp["community"]), do: [snmp["community"]], else: []
    varbinds = if is_list(snmp["varbinds"]), do: snmp["varbinds"], else: []

    forwarded =
      for %{"oid" => oid, "value" => value} <- varbinds,
          oid in @snmp_trap_community_oids and is_binary(value),
          extracted <- [extract_value_text(value)],
          text <- [value, String.trim(value), extracted, String.trim(extracted)],
          do: text

    (community ++ forwarded)
    |> Enum.reject(&(String.trim(&1) in ["", SecretRedaction.redacted()]))
    |> Enum.uniq()
  end

  # The text after a value's type (`OCTET STRING: text`), as the earlier trap rule extracted it.
  defp extract_value_text(value) do
    case String.split(value, ":", parts: 2) do
      [type, text] when type != "" -> String.trim_leading(text)
      _no_type -> value
    end
  end

  defp reject_community_varbinds(%{"varbinds" => varbinds} = payload) when is_list(varbinds) do
    %{payload | "varbinds" => Enum.reject(varbinds, &community_varbind?/1)}
  end

  defp reject_community_varbinds(payload), do: payload

  defp community_varbind?(%{"oid" => oid}), do: oid in @snmp_trap_community_oids
  defp community_varbind?(_varbind), do: false

  # A trap rule placed the community as the whole text or after the final ": ".
  defp redact_trap_text(map, key, communities) do
    case Map.get(map, key) do
      text when is_binary(text) ->
        %{map | key => redact_trap_suffix(text, communities)}

      _other ->
        map
    end
  end

  defp redact_trap_suffix(text, communities) do
    communities
    |> Enum.sort_by(&byte_size/1, :desc)
    |> Enum.find(&(text == &1 or String.ends_with?(text, ": " <> &1)))
    |> case do
      nil ->
        text

      community ->
        binary_part(text, 0, byte_size(text) - byte_size(community)) <>
          SecretRedaction.redacted()
    end
  end
end

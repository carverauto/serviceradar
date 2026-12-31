defmodule ServiceRadar.Logging.StoredTrapRedaction do
  @moduledoc """
  Applies the redaction of `ServiceRadar.Logging.SecretRedaction` to a stored row.

  A row is a map of column names to the text of each column, as the database
  returns it; `json` names the columns whose text is a JSON document. The result
  reads as the log detail page shows the row: `redact_body/1` for text,
  `redact_value/1` for documents, and `redact_snmp_trap/1` for a trap's text
  together with the attributes that carry its community. These are a log's `body`
  with its `attributes`, and an event's `message` with the `log_attributes` it
  kept of the log it was made from.

  For an accepted alert input, the scrub job compares a copy in memory to
  check for remaining communities. See `ServiceRadar.Observability.SnmpCommunityScrub.Target`
  for the rules governing evaluator-owned rows and active action inputs (`used`).

  A column that needs no redaction keeps its exact text.
  """

  alias ServiceRadar.Logging.ExactJson
  alias ServiceRadar.Logging.RenderedCopies
  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpGroupKey
  alias ServiceRadar.Logging.SnmpSerializedTrap
  alias ServiceRadar.Logging.SnmpTrapCopies
  alias ServiceRadar.Logging.SnmpTrapRedaction
  alias ServiceRadar.Observability.StatefulAlertEngine.IncidentGroup

  @type row :: %{String.t() => String.t() | nil}

  @doc """
  Returns the redacted row, and what identifies the community in copies of its
  trap's text, so that those can be redacted too. A row that holds no SNMP
  community or refused name is returned as it is, whatever other credential it
  holds, and so is a row with a document that cannot be read.
  """
  @spec redact(row(), [String.t()]) :: {row(), [SnmpTrapCopies.trap_text()]}
  def redact(row, json), do: redact(row, json, :all)

  @doc """
  Like `redact/2` for active values such as action inputs. See the `used` policy
  in `ServiceRadar.Observability.SnmpCommunityScrub.Target`.
  """
  @spec redact_traps(row(), [String.t()]) :: {row(), [SnmpTrapCopies.trap_text()]}
  def redact_traps(row, json), do: redact(row, json, :traps)

  defp redact(row, json, scope) do
    record = decode(row, json)

    if readable?(record, json) do
      evidence = evidence(record, scope)

      trap_texts =
        Enum.uniq(trap_texts(evidence) ++ SnmpSerializedTrap.trap_texts(evidence, scope))

      known = for {:trap, community, _name} <- trap_texts, do: community

      repeated =
        for community <- SnmpTrapRedaction.trap_communities(evidence) -- known,
            text = {:trap, community, nil},
            SnmpTrapCopies.redact_copies(record, [text], scope) != record,
            do: text

      trap_texts = trap_texts ++ repeated
      redacted = redact_rendered(record, &redact_by_traps(&1, evidence, trap_texts, scope))
      {if(redacted == record, do: row, else: encode(row, record, redacted)), trap_texts}
    else
      {row, []}
    end
  end

  # First what a trap explains: a redaction that does not know the trap can remove a part of a
  # community.
  defp redact_by_traps(record, evidence, trap_texts, :traps) do
    record
    |> redact_own_texts(evidence, :traps)
    |> SnmpSerializedTrap.redact_all(&SnmpTrapRedaction.redact_snmp_maps(&1, :serialized))
    |> SnmpTrapCopies.redact_copies(trap_texts, :traps)
    |> SnmpTrapRedaction.redact_traps()
  end

  defp redact_by_traps(record, evidence, trap_texts, :all) do
    record
    |> redact_own_texts(evidence)
    |> SnmpSerializedTrap.redact_all(&SecretRedaction.redact_snmp_body/1)
    |> SnmpTrapCopies.redact_copies(trap_texts, :all)
    |> redact_all(record)
  end

  # A template made the deduplication key from the alert in the same row.
  defp redact_rendered(%{"dedupe_key" => key} = record, redact) when is_binary(key) do
    redacted = redact.(record)

    rendered = RenderedCopies.redact(key, Map.delete(record, "dedupe_key"), redacted)

    if rendered in [key, redacted["dedupe_key"]],
      do: redacted,
      else: %{
        redacted
        | "dedupe_key" => redact.(%{record | "dedupe_key" => rendered})["dedupe_key"]
      }
  end

  defp redact_rendered(record, redact), do: redact.(record)

  # What shows the community of a trap. An operator can have entered a value that looks like it.
  defp evidence(record, :traps), do: SnmpTrapRedaction.only_traps(record)
  defp evidence(record, :all), do: record

  # Another credential is redacted only in a row that the redaction of the community changes.
  defp redact_all(known, record) do
    known = known |> SnmpGroupKey.redact(record) |> SnmpTrapRedaction.redact_snmp_maps()

    if redact_fields(known, &SecretRedaction.redact_snmp_body/1) == record,
      do: record,
      else: redact_fields(known, &SecretRedaction.redact_body/1)
  end

  # The text of a trap is redacted by what its own attributes show, at any depth.
  defp redact_own_texts(value, evidence, scope \\ :all)

  defp redact_own_texts(value, evidence, scope)
       when is_map(value) and not is_struct(value) and is_map(evidence) do
    nested =
      Map.new(value, fn {key, nested} -> {key, redact_own_texts(nested, evidence[key], scope)} end)

    for {key, attributes} <- SnmpTrapCopies.trap_places(evidence),
        nested[key] != nil,
        into: nested,
        do:
          {key,
           SnmpSerializedTrap.map_rendered_texts(
             nested[key],
             &redact_own_text(&1, attributes, scope)
           )}
  end

  defp redact_own_texts([_ | _] = value, [_ | _] = evidence, scope),
    do: Enum.zip_with(value, evidence, &redact_own_texts(&1, &2, scope))

  defp redact_own_texts(value, _evidence, _scope), do: value

  # Active inputs get their own scoped cleanup after matching cuts. The display
  # redactor would also mask operator settings embedded beside the trap.
  defp redact_own_text(text, attributes, :traps),
    do: SnmpTrapCopies.redact_copies(text, SnmpTrapCopies.trap_texts(text, attributes), :traps)

  # The text can be cut, or name a refused community.
  defp redact_own_text(text, attributes, :all) do
    text = SnmpTrapCopies.redact_copies(text, SnmpTrapCopies.trap_texts(text, attributes))

    %{"body" => text, "attributes" => attributes}
    |> SecretRedaction.redact_snmp_trap()
    |> Map.fetch!("body")
    |> SecretRedaction.redact_snmp_body()
  end

  @doc """
  Redacts the copies of `trap_texts` in a row. A row that this changes is then redacted
  as `redact/2` does it, unless its values are still used (`:traps`). A text that is too
  large for that is withheld (`withheld?/2`).

  The text of a trap in the row is no copy of another one. While the row shows the
  community of a trap that is not among `trap_texts`, only this row tells what the copies of
  it are, so nothing else in it is redacted: `redact/2` does that afterwards.
  """
  @spec redact_copies(row(), [String.t()], [SnmpTrapCopies.trap_text()], :all | :traps) :: row()
  def redact_copies(row, json, trap_texts, scope \\ :all) do
    redact_record(row, json, fn record ->
      redacted = SnmpTrapCopies.redact_copies(record, trap_texts, scope)

      if scope == :traps or redacted == record or
           not explained?(
             trap_texts(record) ++ SnmpSerializedTrap.trap_texts(record, scope),
             trap_texts
           ),
         do: redacted,
         else: redacted |> redact_own_texts(record) |> redact_all(record)
    end)
  end

  @doc "Redacts the copies of `trap_texts` in a row, and nothing else."
  @spec redact_only_copies(row(), [String.t()], [SnmpTrapCopies.trap_text()], :all | :traps) ::
          row()
  def redact_only_copies(row, json, trap_texts, scope),
    do: redact_record(row, json, &SnmpTrapCopies.redact_copies(&1, trap_texts, scope))

  defp redact_record(row, json, redact) do
    record = decode(row, json)
    encode(row, record, redact_rendered(record, redact))
  end

  defp explained?(own, trap_texts) do
    known = for {:trap, community, _name} <- trap_texts, do: community

    Enum.all?(own, fn
      {:trap, community, _name} -> community in known
      text -> text in trap_texts
    end)
  end

  @doc """
  Whether a text of `row` was withheld in `redacted`, because it is too large for a
  pattern. Such a row was not checked.
  """
  @spec withheld?(row(), row()) :: boolean()
  def withheld?(row, redacted) do
    Enum.any?(redacted, fn {column, text} ->
      text != row[column] and String.contains?(text, SecretRedaction.withheld_text())
    end)
  end

  @doc "Whether `row` holds a text that is too large for the redaction of every credential."
  @spec too_large?(row(), [String.t()]) :: boolean()
  def too_large?(row, json) do
    record = decode(row, json)
    withheld?(row, encode(row, record, redact_fields(record, &SecretRedaction.redact_body/1)))
  end

  @doc """
  Whether a redacted row shows that it holds no community.

  It does not when a document that may name one cannot be read, when a group key
  holds text behind a redaction that can belong to the community, or when the row
  holds the text of a trap but neither the varbinds that tell what the text is
  nor a redacted community. `origin` is what the row itself says about where it comes from.
  `group_names` are the names by which the alert rules group: in a group key, only one
  of them, or of those in the row's own group values, ends a community. Use the same
  scope as the cleanup so active action inputs keep operator-provided credentials.
  """
  @spec checked?(row(), [String.t()], String.t() | nil, [String.t()], :all | :traps) :: boolean()
  def checked?(row, json, origin, group_names \\ [], scope \\ :all) do
    record = decode(row, json)
    trap? = is_binary(origin) and String.contains?(origin, "snmp")
    verified = verified_trap_texts(record)
    names = SnmpGroupKey.names(record) ++ group_names

    cond do
      not readable?(record, json) ->
        false

      trap? and Enum.any?(json, &unreadable_community?(record[&1])) ->
        false

      SnmpGroupKey.open?(record, names) ->
        false

      open_masked_group?(record) ->
        false

      (trap? or trap_attributes?(record)) and not own_text_checked?(record, verified) ->
        false

      true ->
        not open_trap_text?(record, scope, verified)
    end
  end

  # A document that was decoded is no text any more.
  defp readable?(record, json) do
    Enum.all?(json, fn column ->
      text = record[column]
      not (is_binary(text) and SnmpTrapRedaction.names_snmp_community?(text))
    end)
  end

  defp unreadable_community?(text),
    do: is_binary(text) and text |> String.downcase() |> String.contains?("community")

  defp open_masked_group?(%{"diagnostics" => diagnostics}) when is_binary(diagnostics),
    do: String.contains?(diagnostics, IncidentGroup.fields_key())

  defp open_masked_group?(%{"diagnostics" => %{} = diagnostics} = record) do
    case Map.fetch(diagnostics, IncidentGroup.fields_key()) do
      :error -> false
      {:ok, fields} when is_map(fields) -> masked_group_mismatch?(record, fields)
      {:ok, _invalid} -> true
    end
  end

  defp open_masked_group?(_record), do: false

  defp masked_group_mismatch?(_record, fields) when map_size(fields) == 0, do: false

  defp masked_group_mismatch?(%{"group_values" => values} = record, fields) when is_map(values) do
    group_key = Map.get(record, "group_key")
    has_key? = is_map_key(record, "group_key")

    Enum.any?(fields, fn {field, masked} ->
      not is_binary(field) or not is_binary(masked) or
        Map.get(values, field) != masked or
        (has_key? and not group_key_masked?(group_key, field, masked))
    end)
  end

  defp masked_group_mismatch?(_record, _fields), do: true

  defp group_key_masked?(group_key, field, masked) when is_binary(group_key) do
    pair = field <> "=" <> masked
    size = byte_size(pair)
    total = byte_size(group_key)

    Enum.any?(:binary.matches(group_key, pair), fn {at, ^size} ->
      (at == 0 or :binary.at(group_key, at - 1) == ?|) and
        (at + size == total or :binary.at(group_key, at + size) == ?|)
    end)
  end

  defp group_key_masked?(_group_key, _field, _masked), do: false

  defp verified_trap_texts(value) do
    for {key, %{"snmp" => snmp}} <- SnmpTrapCopies.trap_places(value),
        SnmpTrapRedaction.trap?(snmp),
        do: key
  end

  defp own_text_checked?(record, verified) do
    Enum.all?(["body", "message"], fn key ->
      case SnmpSerializedTrap.rendered_texts(record[key]) do
        [] -> true
        texts -> key in verified or Enum.all?(texts, &closed_text?/1)
      end
    end)
  end

  # The historical record names the subject that a log arrived on.
  defp trap_attributes?(%{"attributes" => %{"serviceradar.ingest" => %{"subject" => subject}}})
       when is_binary(subject),
       do: String.starts_with?(subject, "logs.snmp")

  defp trap_attributes?(_record), do: false

  defp closed_text?(text) do
    SnmpTrapCopies.bare_trap_text?(text) or SecretRedaction.community_marker?(text)
  end

  defp open_trap_text?(value, scope, verified \\ nil)

  defp open_trap_text?(value, scope, _verified) when is_binary(value),
    do: SnmpTrapCopies.open_trap_text?(value) or SnmpSerializedTrap.open?(value, scope)

  defp open_trap_text?(value, scope, verified) when is_map(value) and not is_struct(value) do
    verified = verified || verified_trap_texts(value)
    Enum.any?(value, fn {key, nested} -> open_trap_entry?(key, nested, scope, verified) end)
  end

  defp open_trap_text?(value, scope, _verified) when is_list(value),
    do: Enum.any?(value, &open_trap_text?(&1, scope))

  defp open_trap_text?(_value, _scope, _verified), do: false

  defp open_trap_entry?("snmp", nested, scope, _verified) do
    if SnmpTrapRedaction.trap?(nested),
      do: open_serialized?(nested, scope),
      else: open_snmp_map?(nested, scope)
  end

  defp open_trap_entry?(key, nested, scope, verified) do
    cond do
      key in verified ->
        open_verified_text?(nested, scope)

      key == "snmp.detail" and is_binary(nested) ->
        open_trap_text?("snmp.detail=" <> nested, scope)

      true ->
        open_trap_text?(nested, scope)
    end
  end

  defp open_verified_text?(value, scope) when is_binary(value),
    do: SnmpSerializedTrap.open?(value, scope)

  defp open_verified_text?(value, scope) when is_list(value),
    do: Enum.any?(value, &open_verified_text?(&1, scope))

  defp open_verified_text?(value, scope) when is_map(value) and not is_struct(value) do
    Enum.any?(value, fn
      {key, nested} when key in ["body", "message"] -> open_verified_text?(nested, scope)
      {key, nested} -> open_trap_entry?(key, nested, scope, [])
    end)
  end

  defp open_verified_text?(_value, _scope), do: false

  defp open_serialized?(value, scope) when is_binary(value),
    do: SnmpSerializedTrap.open?(value, scope)

  defp open_serialized?(value, scope) when is_list(value),
    do: Enum.any?(value, &open_serialized?(&1, scope))

  defp open_serialized?(value, scope) when is_map(value) and not is_struct(value),
    do: Enum.any?(value, fn {_key, nested} -> open_serialized?(nested, scope) end)

  defp open_serialized?(_value, _scope), do: false

  defp open_snmp_map?(%{"detail" => detail} = snmp, scope) when is_binary(detail) do
    open_trap_text?("snmp.detail=" <> detail, scope) or
      open_trap_text?(Map.delete(snmp, "detail"), scope)
  end

  defp open_snmp_map?(snmp, scope), do: open_trap_text?(snmp, scope)

  # What identifies the copies of each trap in a value, at any depth.
  defp trap_texts(value) when is_map(value) and not is_struct(value) do
    own =
      Enum.flat_map(SnmpTrapCopies.trap_places(value), fn {key, attributes} ->
        SnmpTrapCopies.trap_texts(value[key], attributes)
      end)

    own ++ Enum.flat_map(value, fn {_key, nested} -> trap_texts(nested) end)
  end

  defp trap_texts(value) when is_list(value), do: Enum.flat_map(value, &trap_texts/1)
  defp trap_texts(_value), do: []

  defp redact_fields(record, clean),
    do: Map.new(record, fn {key, value} -> {key, redact_field(value, clean)} end)

  defp redact_field(%{"message" => _, "unmapped" => _} = record, clean),
    do: redact_fields(record, clean)

  defp redact_field(%{"body" => _, "attributes" => _} = record, clean),
    do: redact_fields(record, clean)

  # The alert of a delivery, and those that were grouped with it. Their texts are redacted as
  # the columns of the alert are.
  defp redact_field(%{"title" => _, "metadata" => _} = record, clean),
    do: redact_fields(record, clean)

  defp redact_field([%{"title" => _, "metadata" => _} | _] = records, clean),
    do: Enum.map(records, &redact_field(&1, clean))

  defp redact_field(value, clean) when is_map(value) or is_list(value),
    do: value |> SnmpSerializedTrap.redact_all(clean) |> clean.()

  defp redact_field(value, clean), do: clean.(value)

  defp decode(row, json) do
    Map.new(row, fn {column, text} ->
      with true <- column in json and is_binary(text),
           {:ok, document} when is_map(document) or is_list(document) <- ExactJson.decode(text) do
        {column, document}
      else
        _text -> {column, text}
      end
    end)
  end

  defp encode(row, record, redacted) do
    Map.new(row, fn {column, text} ->
      value = redacted[column]

      cond do
        value == record[column] -> {column, text}
        is_binary(value) -> {column, value}
        true -> {column, ExactJson.encode!(value)}
      end
    end)
  end
end

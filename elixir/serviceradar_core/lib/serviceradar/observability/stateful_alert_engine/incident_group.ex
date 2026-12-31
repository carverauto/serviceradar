defmodule ServiceRadar.Observability.StatefulAlertEngine.IncidentGroup do
  @moduledoc """
  Retains the masked fields of a group while the evaluator keeps matching on
  its original values. Only the changed fields travel with the durable
  snapshot, separate from the samples projected by Diagnostics.
  """

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpCopyForms
  alias ServiceRadar.Logging.SnmpSerializedJson
  alias ServiceRadar.Logging.TextMask
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Observability.StatefulAlertEngine.Diagnostics
  alias ServiceRadar.Observability.StatefulAlertEngine.Inbox
  alias ServiceRadar.Observability.StatefulAlertEngine.Record

  @fields "masked_group_fields"

  def fields_key, do: @fields

  def reset_samples(snapshot, record, now) do
    snapshot.diagnostics
    |> Map.take([@fields])
    |> Diagnostics.update_diagnostics(record, now)
  end

  def remember(%{group_values: values} = snapshot, copy, _rule, event) when values == %{},
    do: {snapshot, copy, event}

  def remember(snapshot, copy, rule, event) do
    original = snapshot.group_values
    prior = Map.get_lazy(snapshot.diagnostics, @fields, fn -> restored_fields(snapshot, rule) end)
    changed = masked_fields(original, copy.group_values)
    fields = Map.merge(prior, changed, &combine(&1, &2, &3, original))

    if map_size(fields) == 0 do
      # A sweep can mask the open alert between two inputs. Never cache a miss.
      {snapshot, copy, event}
    else
      snapshot = put_in(snapshot.diagnostics[@fields], fields)
      values = Map.merge(original, fields)
      {:ok, key, values} = Record.build_group(rule.group_by, %{attributes: values})

      copy =
        copy
        |> Map.merge(%{group_key: key, group_values: values})
        |> Map.replace_lazy(:diagnostics, &mask_diagnostics(&1, fields, original))

      {snapshot, copy, render(event, fields, original, changed)}
    end
  end

  # Two different partial masks of one value must never undo each other.
  defp combine(_key, same, same, _original), do: same

  defp combine(key, left, right, original) do
    raw = original[key]
    marker = SecretRedaction.redacted()

    with true <- is_binary(raw) and is_binary(left) and is_binary(right),
         false <- left == marker or right == marker,
         [_ | _] = left_ranges <- mask_ranges(raw, left),
         [_ | _] = right_ranges <- mask_ranges(raw, right) do
      TextMask.mask(raw, merge_adjacent(left_ranges ++ right_ranges), marker)
    else
      _ -> marker
    end
  end

  defp mask_ranges(raw, masked) do
    ranges = SnmpSerializedJson.relative_mask_ranges(raw, masked)

    if ranges != [] and TextMask.mask(raw, ranges, SecretRedaction.redacted()) == masked,
      do: ranges,
      else: []
  end

  defp merge_adjacent(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      {at, size}, [{from, length} | merged] when at <= from + length ->
        [{from, max(length, at + size - from)} | merged]

      range, merged ->
        [range | merged]
    end)
    |> Enum.reverse()
  end

  defp masked_fields(original, clean) do
    for {field, value} <- original,
        masked = Map.get(clean, field, SecretRedaction.redacted()),
        masked != value,
        into: %{},
        do: {field, masked}
  end

  # An upgrade can mask an open alert before its evaluator next runs.
  # Import only its own scoped projection once, without keeping the alert ID
  # in history or transferring it to the next incident on rollover.
  defp restored_fields(%{alert_id: id} = snapshot, %{signal: signal})
       when is_binary(id) and signal in [:log, :event] do
    prefix = "alert=#{id}|"

    alert =
      Alert
      |> Ash.Query.for_read(:by_id, %{id: id}, actor: Inbox.actor())
      |> Ash.Query.select([:metadata])
      |> Ash.read_one!()

    with %{metadata: metadata} <- alert,
         %{"incident_group_key" => key, "incident_group_values" => values} <- metadata,
         true <- is_binary(key) and String.starts_with?(key, prefix) and is_map(values),
         true <- metadata["incident_rule_id"] == to_string(snapshot.rule_id) do
      masked_fields(snapshot.group_values, values)
    else
      _ -> %{}
    end
  end

  defp restored_fields(_, _), do: %{}

  # Templates resolve attributes first. Default messages read the body or
  # message directly, including when a later input repeats a known group value.
  defp render(nil, _, _, _), do: nil

  defp render(event, fields, original, changed) do
    event = mask_copies(event, fields, original)
    event = Map.put(event, :attributes, Map.merge(event[:attributes] || %{}, fields))

    Enum.reduce([:body, :message, "body", "message"], event, fn key, out ->
      case Map.get(out, key) do
        text when is_binary(text) ->
          masked =
            Enum.find_value(fields, text, fn {k, v} ->
              if text in [original[k], changed[k]], do: v
            end)

          Map.put(out, key, masked)

        _ ->
          out
      end
    end)
  end

  defp mask_diagnostics(diagnostics, fields, original) when is_map(diagnostics) do
    case Map.pop(diagnostics, @fields) do
      {nil, rest} -> mask_copies(rest, fields, original)
      {retained, rest} -> Map.put(mask_copies(rest, fields, original), @fields, retained)
    end
  end

  defp mask_diagnostics(diagnostics, _fields, _original), do: diagnostics

  # One marker alone gives us no context. Two independently masked words
  # still identify the whole phrase, even if neither word remains visible.
  defp mask_copies(value, fields, original) do
    pairs =
      fields
      |> Enum.flat_map(fn {key, masked} ->
        raw = original[key]

        if is_binary(raw) and raw != "" and is_binary(masked) and
             String.contains?(masked, SecretRedaction.redacted()) and
             String.trim(masked) != SecretRedaction.redacted() do
          [{raw, masked}]
        else
          []
        end
      end)
      |> Enum.sort_by(fn {raw, _masked} -> -byte_size(raw) end)

    case pairs do
      [] -> value
      _ -> mask_value(value, pairs)
    end
  end

  defp mask_value(value, pairs) when is_binary(value) do
    if String.valid?(value), do: SnmpCopyForms.redact_text(value, [], pairs, :alert), else: value
  end

  defp mask_value(value, pairs) when is_map(value) and not is_struct(value),
    do: Map.new(value, fn {key, nested} -> {key, mask_value(nested, pairs)} end)

  defp mask_value(value, pairs) when is_list(value), do: Enum.map(value, &mask_value(&1, pairs))

  defp mask_value(value, _pairs), do: value
end

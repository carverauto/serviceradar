defmodule ServiceRadar.Observability.StatefulAlertEngine.IncidentGroup do
  @moduledoc """
  Retains the masked fields of a group while the evaluator keeps matching on
  its original values. The snapshot stores changed fields separately from
  the samples projected by Diagnostics. It also keeps byte ranges when the
  masked text alone cannot recover the boundaries of a combined mask.
  """

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpCopyForms
  alias ServiceRadar.Logging.TextMask
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Observability.StatefulAlertEngine.Diagnostics
  alias ServiceRadar.Observability.StatefulAlertEngine.Inbox
  alias ServiceRadar.Observability.StatefulAlertEngine.Record

  @fields "masked_group_fields"
  @ranges "masked_group_ranges"

  def fields_key, do: @fields

  def reset_samples(snapshot, record, now) do
    snapshot.diagnostics
    |> Map.take([@fields, @ranges])
    |> Diagnostics.update_diagnostics(record, now)
  end

  def remember(%{group_values: values} = snapshot, copy, _rule, event) when values == %{},
    do: {snapshot, copy, event}

  def remember(snapshot, copy, rule, event) do
    original = snapshot.group_values
    prior = Map.get_lazy(snapshot.diagnostics, @fields, fn -> restored_fields(snapshot, rule) end)
    prior_ranges = stored_ranges(snapshot.diagnostics, prior, original)
    changed = masked_fields(original, copy.group_values)
    {fields, ranges} = merge_fields(prior, prior_ranges, changed, original)

    if map_size(fields) == 0 do
      # A sweep can mask the open alert between two inputs. Never cache a miss.
      {snapshot, copy, event}
    else
      snapshot = put_retained(snapshot, fields, ranges, original)
      {forms, pairs} = alert_matchers(fields, ranges, original, changed)
      values = project_group_values(original, fields, ranges, forms, pairs)
      {:ok, key, values} = Record.build_group(rule.group_by, %{attributes: values})
      public_fields = masked_fields(original, values)

      copy =
        copy
        |> Map.merge(%{group_key: key, group_values: values})
        |> Map.replace_lazy(:diagnostics, &mask_diagnostics(&1, forms, pairs))

      {snapshot, copy, render(event, public_fields, original, changed, forms, pairs)}
    end
  end

  defp stored_ranges(diagnostics, prior, original) do
    case Map.get(diagnostics, @ranges) do
      saved when is_map(saved) ->
        for {key, entries} <- saved,
            state = decode_ranges(entries, original[key], prior[key]),
            state != nil,
            into: %{},
            do: {key, state}

      _ ->
        %{}
    end
  end

  defp decode_ranges([], raw, masked) when is_binary(raw) and raw != "" and is_binary(masked) do
    if masked == SecretRedaction.redacted(), do: :exact
  end

  defp decode_ranges(entries, raw, masked)
       when is_list(entries) and entries != [] and is_binary(raw) and is_binary(masked) do
    size = byte_size(raw)

    ranges =
      Enum.reduce_while(entries, [], fn
        [at, len], acc
        when is_integer(at) and is_integer(len) and at >= 0 and len > 0 and at + len <= size ->
          {:cont, [{at, len} | acc]}

        _, _acc ->
          {:halt, :invalid}
      end)

    with list when is_list(list) <- ranges,
         ordered = Enum.reverse(list),
         ^ordered <- merge_adjacent(ordered),
         true <- TextMask.mask(raw, ordered, SecretRedaction.redacted()) == masked do
      ordered
    else
      _ -> nil
    end
  end

  defp decode_ranges(_, _, _), do: nil

  defp merge_fields(prior, prior_ranges, changed, original) do
    keys = Enum.uniq(Map.keys(prior) ++ Map.keys(changed))

    Enum.reduce(keys, {%{}, %{}}, fn key, {fields, ranges} ->
      {masked, field_state} =
        merge_field(
          Map.fetch(prior, key),
          Map.get(prior_ranges, key),
          Map.fetch(changed, key),
          original[key]
        )

      fields = Map.put(fields, key, masked)
      ranges = if field_state == :none, do: ranges, else: Map.put(ranges, key, field_state)
      {fields, ranges}
    end)
  end

  defp merge_field({:ok, left}, left_state, :error, raw),
    do: {left, left_state || inferred_state(raw, left)}

  defp merge_field(:error, _left_state, {:ok, right}, raw),
    do: {right, inferred_state(raw, right)}

  defp merge_field({:ok, same}, left_state, {:ok, same}, raw),
    do: {same, left_state || inferred_state(raw, same)}

  defp merge_field({:ok, left}, left_state, {:ok, right}, raw) do
    combine(
      left,
      left_state || inferred_state(raw, left),
      right,
      inferred_state(raw, right),
      raw
    )
  end

  # Two different partial masks of one value must never undo each other.
  defp combine(left, left_state, right, right_state, raw)
       when is_binary(raw) and raw != "" and is_binary(left) and is_binary(right) do
    marker = SecretRedaction.redacted()

    cond do
      is_list(left_state) and is_list(right_state) ->
        merged = merge_adjacent(left_state ++ right_state)
        {TextMask.mask(raw, merged, marker), merged}

      left_state == [{0, byte_size(raw)}] ->
        {marker, left_state}

      left_state != :none or right_state != :none ->
        {marker, :exact}

      true ->
        {marker, :none}
    end
  end

  defp combine(_left, _left_state, _right, _right_state, _raw),
    do: {SecretRedaction.redacted(), :none}

  defp inferred_state(raw, masked) do
    case partial_ranges(raw, masked) do
      [_ | _] = ranges -> ranges
      [] -> if is_binary(masked) and partial_mask?(masked), do: :exact, else: :none
    end
  end

  # A single trap can repeat its community in the same note. The number of
  # hidden bytes determines the width only if every substitution restores
  # exactly the same text. Combined masks carry their own saved spans.
  defp partial_ranges(raw, masked) when is_binary(raw) and raw != "" and is_binary(masked) do
    marker = SecretRedaction.redacted()
    pieces = String.split(masked, marker)
    count = length(pieces) - 1
    hidden = byte_size(raw) - byte_size(masked) + count * byte_size(marker)

    with true <- count > 0 and String.trim(masked) != marker and hidden > 0,
         0 <- rem(hidden, count),
         size = div(hidden, count),
         value = binary_part(raw, byte_size(hd(pieces)), size),
         true <- value != marker and Enum.join(pieces, value) == raw do
      {ranges, _} =
        pieces
        |> Enum.take(count)
        |> Enum.map_reduce(0, fn piece, offset ->
          start = offset + byte_size(piece)
          {{start, size}, start + size}
        end)

      ranges
    else
      _ -> []
    end
  end

  defp partial_ranges(_, _), do: []

  defp partial_mask?(masked) do
    marker = SecretRedaction.redacted()
    String.contains?(masked, marker) and String.trim(masked) != marker
  end

  defp put_retained(snapshot, fields, states, original) do
    persisted =
      for {key, field_state} <- states,
          encoded = encode_state(original[key], fields[key], field_state),
          encoded != nil,
          into: %{} do
        {key, encoded}
      end

    diagnostics =
      snapshot.diagnostics
      |> Map.put(@fields, fields)
      |> then(fn diag ->
        if map_size(persisted) == 0,
          do: Map.delete(diag, @ranges),
          else: Map.put(diag, @ranges, persisted)
      end)

    %{snapshot | diagnostics: diagnostics}
  end

  defp encode_state(raw, masked, ranges) when is_list(ranges) and ranges != [] do
    if partial_ranges(raw, masked) != ranges do
      Enum.map(ranges, fn {at, size} -> [at, size] end)
    end
  end

  defp encode_state(_raw, masked, :exact) when is_binary(masked) do
    if not partial_mask?(masked), do: []
  end

  defp encode_state(_raw, _masked, _state), do: nil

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

  defp project_group_values(original, fields, ranges, forms, pairs) do
    Map.new(original, fn {key, raw} ->
      projected =
        case Map.fetch(fields, key) do
          {:ok, masked} ->
            if Map.has_key?(ranges, key) and is_binary(raw) and raw != "" and
                 String.valid?(raw) and is_binary(masked) do
              apply_matchers(raw, forms, pairs)
            else
              apply_matchers(masked, forms, pairs)
            end

          :error ->
            apply_matchers(raw, forms, pairs)
        end

      {key, projected}
    end)
  end

  # Templates resolve attributes first. Default messages read the body or
  # message directly, including when a later input repeats a known group value.
  defp render(nil, _, _, _, _, _), do: nil

  defp render(event, fields, original, changed, forms, pairs) do
    event = apply_matchers(event, forms, pairs)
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

  defp mask_diagnostics(diagnostics, forms, pairs) when is_map(diagnostics) do
    diagnostics
    |> Map.drop([@fields, @ranges])
    |> apply_matchers(forms, pairs)
  end

  defp mask_diagnostics(diagnostics, _forms, _pairs), do: diagnostics

  # One marker alone gives us no context. Retained ranges keep the exact
  # community boundaries even when combining partial masks hides the words.
  defp alert_matchers(fields, states, original, changed) do
    Enum.reduce(fields, {[], []}, fn {key, masked}, {forms, pairs} ->
      raw = original[key]

      cond do
        not (is_binary(raw) and raw != "" and is_binary(masked)) ->
          {forms, pairs}

        is_list(states[key]) and states[key] != [] ->
          {[SnmpCopyForms.new(raw, states[key], false) | forms], pairs}

        states[key] == :exact ->
          extra =
            case Map.get(changed, key) do
              current when is_binary(current) and current != masked ->
                if partial_mask?(current), do: [{current, masked}], else: []

              _ ->
                []
            end

          {forms, extra ++ [{raw, masked} | pairs]}

        true ->
          {forms, pairs}
      end
    end)
  end

  defp apply_matchers(value, [], []), do: value
  defp apply_matchers(value, forms, pairs), do: mask_value(value, forms, pairs)

  defp mask_value(value, forms, pairs) when is_binary(value) do
    if String.valid?(value),
      do: SnmpCopyForms.redact_text(value, forms, pairs, :alert),
      else: value
  end

  defp mask_value(value, forms, pairs) when is_map(value) and not is_struct(value),
    do: Map.new(value, fn {key, nested} -> {key, mask_value(nested, forms, pairs)} end)

  defp mask_value(value, forms, pairs) when is_list(value),
    do: Enum.map(value, &mask_value(&1, forms, pairs))

  defp mask_value(value, _forms, _pairs), do: value
end

defmodule ServiceRadar.Observability.StatefulAlertEngine.IncidentGroup do
  @moduledoc """
  Retains the masked fields of a group while the evaluator keeps matching on
  its original values. Only the changed fields travel with the durable
  snapshot, separate from the samples projected by Diagnostics.
  """

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpCopyForms
  alias ServiceRadar.Logging.SnmpTrapCopies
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
    fields = Map.merge(prior, changed, &combine/3)

    if map_size(fields) == 0 do
      # A sweep can mask the open alert between two inputs. Never cache a miss.
      {snapshot, copy, event}
    else
      snapshot = put_in(snapshot.diagnostics[@fields], fields)
      values = Map.merge(original, fields)
      {:ok, key, values} = Record.build_group(rule.group_by, %{attributes: values})
      {snapshot, %{copy | group_key: key, group_values: values}, render(event, fields, original)}
    end
  end

  # Two different partial masks of one value must never undo each other.
  defp combine(_, same, same), do: same
  defp combine(_, _, _), do: SecretRedaction.redacted()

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
  defp render(nil, _, _), do: nil

  defp render(event, fields, original) do
    event = mask_copies(event, fields, original)
    event = Map.put(event, :attributes, Map.merge(event[:attributes] || %{}, fields))

    Enum.reduce([:body, :message], event, fn key, out ->
      case Map.get(out, key) do
        text when is_binary(text) ->
          masked = Enum.find_value(fields, text, fn {k, v} -> if original[k] == text, do: v end)
          Map.put(out, key, masked)

        _ ->
          out
      end
    end)
  end

  # Only a complete phrase with its own context identifies a copy inside a
  # later message or template argument. A bare community can be a common word.
  defp mask_copies(event, fields, original) do
    pairs =
      for {key, masked} <- fields,
          raw = original[key],
          is_binary(raw) and raw != "",
          String.contains?(masked, SecretRedaction.redacted()),
          SnmpCopyForms.count_words(masked) > 0,
          do: {raw, masked}

    case pairs do
      [] -> event
      _ -> SnmpTrapCopies.redact_copies(event, [{:text, [], pairs}])
    end
  end
end

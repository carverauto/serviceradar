defmodule ServiceRadar.Observability.SnmpCommunityScrub.DeliveryKey do
  @moduledoc """
  Makes the deduplication key of a notification delivery again, from the redacted alert.

  A key is made from an alert, by the template of the delivery's route or without one, and the
  delivery holds that alert. When a template that the route has or had makes the stored key
  from the stored alert, it also makes the new key from the redacted alert. A repeated
  notification of the incident then gets the same key, whatever the template does: it can
  change the letters, encode them or cut the text.

  A key that was made that way stays when its row is read again, also where the redaction of
  its text would remove what the template put behind the community.

  A key that no template of the route makes keeps what the redaction of its text left
  (`ServiceRadar.Logging.RenderedCopies`).
  """

  alias ServiceRadar.Logging.ExactJson
  alias ServiceRadar.Logging.SnmpGroupKey
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Notifications.Dedupe

  @type columns :: %{String.t() => String.t() | nil}

  @doc """
  The columns in `redacted`, with per-alert incident group scoping when an
  incident's group key changed and the deduplication key that belongs to their
  alert. `nil` among the templates stands for the form of a key without a template.
  """
  @spec redact(columns(), columns(), [String.t() | nil], String.t() | nil) :: columns()
  def redact(columns, redacted, templates, alert_id \\ nil) do
    redacted
    |> scope_alert_metadata(columns, alert_id)
    |> scope_alert_snapshot(columns, alert_id)
    |> redact_dedupe_key(columns, templates, alert_id)
  end

  defp scope_alert_metadata(%{"metadata" => clean} = redacted, %{"metadata" => old}, alert_id)
       when is_binary(alert_id) and is_binary(old) and is_binary(clean) and clean != old do
    with {:ok, %{} = old_meta} <- ExactJson.decode(old),
         {:ok, %{} = clean_meta} <- ExactJson.decode(clean),
         scoped when scoped != clean_meta <-
           scope_metadata_group_key(%{"metadata" => old_meta}, clean_meta, alert_id) do
      %{redacted | "metadata" => ExactJson.encode!(scoped)}
    else
      _unchanged -> redacted
    end
  end

  defp scope_alert_metadata(redacted, _columns, _alert_id), do: redacted

  defp scope_alert_snapshot(
         %{"alert_snapshot" => clean} = redacted,
         %{"alert_snapshot" => old},
         alert_id
       )
       when is_binary(old) and is_binary(clean) and clean != old do
    with {:ok, %{} = old_snap} <- ExactJson.decode(old),
         {:ok, %{} = clean_snap} <- ExactJson.decode(clean),
         scoped when scoped != clean_snap <- scope_snapshot_map(old_snap, clean_snap, alert_id) do
      %{redacted | "alert_snapshot" => ExactJson.encode!(scoped)}
    else
      _unchanged -> redacted
    end
  end

  defp scope_alert_snapshot(redacted, _columns, _alert_id), do: redacted

  defp scope_snapshot_map(old, clean, fallback_alert_id) when is_map(old) and is_map(clean) do
    alert_id = snapshot_alert_id(old, fallback_alert_id)

    clean =
      case {old["metadata"], clean["metadata"]} do
        {%{} = old_meta, %{} = clean_meta} when is_binary(alert_id) ->
          scoped_meta = scope_metadata_group_key(old, clean_meta, alert_id)

          if scoped_meta == clean_meta do
            clean
          else
            clean
            |> Map.put("metadata", scoped_meta)
            |> maybe_sync_top_group_key(old, old_meta, scoped_meta["incident_group_key"])
          end

        _other ->
          clean
      end

    case {old["grouped_alerts"], clean["grouped_alerts"]} do
      {old_grouped, clean_grouped}
      when is_list(old_grouped) and is_list(clean_grouped) and
             length(old_grouped) == length(clean_grouped) ->
        scoped_grouped =
          Enum.zip_with(
            old_grouped,
            clean_grouped,
            &scope_snapshot_map(&1, &2, fallback_alert_id)
          )

        Map.put(clean, "grouped_alerts", scoped_grouped)

      _other ->
        clean
    end
  end

  defp scope_snapshot_map(_old, clean, _fallback_alert_id), do: clean

  defp maybe_sync_top_group_key(clean, old, old_meta, scoped_key) do
    if is_binary(old["group_key"]) and old["group_key"] == old_meta["incident_group_key"] and
         is_binary(clean["group_key"]) do
      Map.put(clean, "group_key", scoped_key)
    else
      clean
    end
  end

  # A copied group with no incident rule does not define a delivery identity.
  defp scope_metadata_group_key(alert, clean_meta, alert_id) do
    with old_key when is_binary(old_key) <- alert["metadata"]["incident_group_key"],
         clean_key when is_binary(clean_key) and clean_key != old_key <-
           clean_meta["incident_group_key"],
         {:ok, {:incident, _, _}} <- Dedupe.incident_identity(alert) do
      Map.put(clean_meta, "incident_group_key", scope_group_key(clean_key, alert_id))
    else
      _unchanged -> clean_meta
    end
  end

  @doc "Keeps distinct incidents distinct when their masked group keys coincide."
  @spec scope_group_key(String.t(), String.t()) :: String.t()
  def scope_group_key(group_key, alert_id) do
    prefix = "alert=#{alert_id}|"
    if String.starts_with?(group_key, prefix), do: group_key, else: prefix <> group_key
  end

  defp snapshot_alert_id(%{"id" => id}, _fallback) when is_binary(id) and id != "", do: id

  defp snapshot_alert_id(_snapshot, fallback) when is_binary(fallback) and fallback != "",
    do: fallback

  defp snapshot_alert_id(_snapshot, _fallback), do: nil

  defp redact_dedupe_key(
         %{"dedupe_key" => clean_key, "alert_snapshot" => clean} = redacted,
         %{"dedupe_key" => key, "alert_snapshot" => snapshot},
         templates,
         alert_id
       )
       when is_binary(key) and is_binary(snapshot) and is_binary(clean) do
    marked? = clean_key != key and clean_key == SnmpGroupKey.without_words_behind(key)

    # A delivery may carry the default empty snapshot. Its key can still
    # identify the alert by rule and group, including when only the key changed.
    computed = if clean != snapshot or marked?, do: new_key(key, snapshot, clean, templates)
    final_key = computed || scope_default_dedupe_key(key, clean_key, alert_id)
    %{redacted | "dedupe_key" => final_key}
  end

  defp redact_dedupe_key(
         %{"dedupe_key" => clean_key} = redacted,
         %{"dedupe_key" => key},
         _templates,
         alert_id
       )
       when is_binary(key) and is_binary(clean_key) and clean_key != key do
    %{redacted | "dedupe_key" => scope_default_dedupe_key(key, clean_key, alert_id)}
  end

  defp redact_dedupe_key(redacted, _columns, _templates, _alert_id), do: redacted

  defp scope_default_dedupe_key(key, clean_key, alert_id)
       when is_binary(alert_id) and alert_id != "" and clean_key != key do
    case Regex.run(~r/\Arule=([^|]+)\|group=(.+)\z/s, clean_key) do
      [_, rule_id, group_key] ->
        scoped = scope_group_key(group_key, alert_id)

        case Dedupe.dedupe_key(%{
               "metadata" => %{"incident_rule_id" => rule_id, "incident_group_key" => scoped}
             }) do
          {:ok, dedupe_key} -> dedupe_key
          {:error, _reason} -> clean_key
        end

      _other ->
        clean_key
    end
  end

  defp scope_default_dedupe_key(_key, clean_key, _alert_id), do: clean_key

  defp new_key(key, snapshot, clean, templates) do
    alerts = Enum.zip(alerts(snapshot), alerts(clean))

    Enum.find_value(templates, fn template ->
      Enum.find_value(alerts, fn {alert, clean} ->
        if key(alert, template) == key, do: key(clean, template)
      end)
    end)
  end

  defp key(alert, template) do
    case Dedupe.dedupe_key(alert, %{dedupe_key_template: template}) do
      {:ok, key} -> key
      {:error, _reason} -> nil
    end
  end

  # A key shows a number as the alert's own metadata gives it, which is a float.
  # The title of a grouped notification is not the one that made its key, but the alerts in it
  # keep theirs. A template sees the attributes of an alert and not what a snapshot adds.
  defp alerts(snapshot) do
    case Jason.decode(snapshot) do
      {:ok, alert} when is_map(alert) ->
        grouped = if is_list(alert["grouped_alerts"]), do: alert["grouped_alerts"], else: []
        names = Enum.map(Ash.Resource.Info.attributes(Alert), &Atom.to_string(&1.name))
        for alert <- [alert | grouped], is_map(alert), do: Map.take(alert, names)

      _no_alert ->
        []
    end
  end
end

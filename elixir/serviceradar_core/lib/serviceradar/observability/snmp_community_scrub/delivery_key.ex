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

  alias ServiceRadar.Logging.SnmpGroupKey
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Notifications.Dedupe

  @type columns :: %{String.t() => String.t() | nil}

  @doc """
  The columns in `redacted`, with the key that belongs to their alert. `nil` among the
  templates stands for the form of a key without a template.
  """
  @spec redact(columns(), columns(), [String.t() | nil]) :: columns()
  def redact(
        %{"dedupe_key" => key, "alert_snapshot" => snapshot},
        %{"dedupe_key" => clean_key, "alert_snapshot" => clean} = redacted,
        templates
      )
      when is_binary(key) and is_binary(snapshot) and is_binary(clean) do
    marked? = clean_key != key and clean_key == SnmpGroupKey.without_words_behind(key)

    if clean != snapshot or marked?,
      do: %{redacted | "dedupe_key" => new_key(key, snapshot, clean, templates) || clean_key},
      else: redacted
  end

  def redact(_columns, redacted, _templates), do: redacted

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

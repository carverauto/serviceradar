defmodule ServiceRadarWebNGWeb.AlertLive.Show.Presentation do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.AlertLive.Show.Diagnostics
  alias ServiceRadarWebNGWeb.AlertLive.Show.Groups

  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :mono, :boolean, default: false
  attr :title, :any, default: nil

  def fact_cell(assigns) do
    ~H"""
    <div :if={not blank?(@value)} class="min-w-0">
      <span class="mb-1 block font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
        {@label}
      </span>
      <span
        class={[
          "break-all text-sm text-sr-ink",
          @mono && "font-mono text-[13px] tracking-tight"
        ]}
        title={@title || if(is_binary(@value), do: @value)}
      >
        {display_value(@value)}
      </span>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :timezone, :string, required: true

  def time_fact_cell(assigns) do
    ~H"""
    <div :if={not blank?(@value)} class="min-w-0">
      <span class="mb-1 block font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
        {@label}
      </span>
      <.user_time
        id={@id}
        value={Groups.parsed_time_value(@value)}
        timezone={@timezone}
        style={:full}
        fallback="—"
        class="break-all font-mono text-[13px] tracking-tight text-sr-ink"
      />
    </div>
    """
  end

  attr :value, :any, default: nil

  def severity_badge(assigns) do
    assigns =
      assigns
      |> assign(:variant, severity_variant(assigns.value))
      |> assign(:label, severity_label(assigns.value))

    ~H"""
    <.ui_badge variant={@variant} size="sm">{@label}</.ui_badge>
    """
  end

  defp severity_variant(value) do
    case normalize_severity(value) do
      s when s in ["emergency", "critical", "error", "fatal"] -> "error"
      s when s in ["warning", "warn", "high"] -> "warning"
      s when s in ["info", "informational", "medium"] -> "info"
      _ -> "ghost"
    end
  end

  defp severity_label(nil), do: "—"
  defp severity_label(""), do: "—"
  defp severity_label(value) when is_binary(value), do: value
  defp severity_label(value), do: to_string(value)

  defp normalize_severity(nil), do: ""
  defp normalize_severity(v) when is_binary(v), do: v |> String.trim() |> String.downcase()
  defp normalize_severity(v), do: v |> to_string() |> normalize_severity()

  attr :value, :any, default: nil

  def status_badge(assigns) do
    assigns =
      assigns
      |> assign(:variant, status_variant(assigns.value))
      |> assign(:label, status_label(assigns.value))

    ~H"""
    <.ui_badge variant={@variant} size="sm">{@label}</.ui_badge>
    """
  end

  defp status_variant(value) do
    case normalize_status(value) do
      "pending" -> "warning"
      "acknowledged" -> "info"
      "resolved" -> "success"
      "escalated" -> "error"
      "suppressed" -> "ghost"
      _ -> "ghost"
    end
  end

  def status_label(nil), do: "—"
  def status_label(""), do: "—"
  def status_label(value) when is_binary(value), do: String.capitalize(value)
  def status_label(value), do: value |> to_string() |> String.capitalize()

  defp normalize_status(nil), do: ""
  defp normalize_status(v) when is_binary(v), do: String.downcase(v)
  defp normalize_status(v), do: v |> to_string() |> normalize_status()

  def alert_source_kind(%{} = alert) do
    cond do
      Groups.stateful_incident?(alert) ->
        "incident"

      is_binary(Map.get(alert, "source_type")) and Map.get(alert, "source_type") != "" ->
        Map.get(alert, "source_type")

      true ->
        "alert"
    end
  end

  def alert_source_kind(_), do: "alert"

  def entry_id(alert, idx) do
    case Map.get(alert, "id") || Map.get(alert, "alert_id") do
      id when is_binary(id) and id != "" -> id
      _ -> "row-#{idx}"
    end
  end

  def alert_timestamp_value(alert) when is_map(alert) do
    raw =
      Enum.find_value(
        [
          alert_map_get(alert, "triggered_at"),
          alert_map_get(alert, "timestamp"),
          alert_map_get(alert, "event_time"),
          alert_map_get(alert, "created_at"),
          alert_map_get(alert, "updated_at"),
          incident_seen_at(alert, "last_seen_at", "incident_last_seen_at"),
          incident_seen_at(alert, "first_seen_at", "incident_first_seen_at")
        ],
        &present_value/1
      )

    case parse_alert_datetime(raw) do
      {:ok, datetime} -> datetime
      _ -> raw
    end
  end

  def alert_timestamp_value(_), do: nil

  def incident_seen_at(alert, diagnostic_key, metadata_key) when is_map(alert) do
    metadata = alert_map_get(alert, "metadata")
    metadata = if is_map(metadata), do: metadata, else: %{}

    raw =
      present_value(Diagnostics.diagnostic_value(Groups.incident_diagnostics(alert), [diagnostic_key])) ||
        present_value(alert_map_get(metadata, metadata_key))

    case parse_alert_datetime(raw) do
      {:ok, datetime} -> datetime
      _ -> raw
    end
  end

  def incident_seen_at(_, _, _), do: nil

  defp present_value(value) when value in [nil, "", "—"], do: nil

  defp present_value(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp present_value(value), do: value

  defp alert_map_get(map, key) when is_map(map) and is_binary(key) do
    case present_value(Map.get(map, key)) do
      nil -> present_value(Map.get(map, alert_atom_key(key)))
      value -> value
    end
  end

  defp alert_map_get(_, _), do: nil

  defp alert_atom_key("triggered_at"), do: :triggered_at
  defp alert_atom_key("timestamp"), do: :timestamp
  defp alert_atom_key("event_time"), do: :event_time
  defp alert_atom_key("created_at"), do: :created_at
  defp alert_atom_key("updated_at"), do: :updated_at
  defp alert_atom_key("metadata"), do: :metadata
  defp alert_atom_key("incident_first_seen_at"), do: :incident_first_seen_at
  defp alert_atom_key("incident_last_seen_at"), do: :incident_last_seen_at
  defp alert_atom_key(_), do: :__unknown__

  def parse_alert_datetime(%DateTime{} = datetime), do: {:ok, datetime}

  def parse_alert_datetime(%NaiveDateTime{} = datetime) do
    {:ok, DateTime.from_naive!(datetime, "Etc/UTC")}
  end

  def parse_alert_datetime(value) when is_binary(value) do
    value = value |> String.trim() |> String.replace(" ", "T")

    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        {:ok, datetime}

      _ ->
        case NaiveDateTime.from_iso8601(value) do
          {:ok, datetime} -> {:ok, DateTime.from_naive!(datetime, "Etc/UTC")}
          _ -> :error
        end
    end
  end

  def parse_alert_datetime(_), do: :error

  def format_optional_number(nil), do: nil
  def format_optional_number(n) when is_number(n), do: to_string(n)
  def format_optional_number(n) when is_binary(n), do: n
  def format_optional_number(_), do: nil

  def short_device(nil), do: nil
  def short_device(""), do: nil

  def short_device(uid) when is_binary(uid) do
    if String.length(uid) > 28, do: String.slice(uid, 0, 24) <> "…", else: uid
  end

  def short_device(other), do: to_string(other)

  def event_href(id) when is_binary(id) and id != "", do: ~p"/events/#{id}"
  def event_href(_), do: nil

  def message_preview(body, max \\ 72)

  def message_preview(body, max) when is_binary(body) do
    body = body |> String.trim() |> String.replace(~r/\s+/, " ")

    cond do
      body == "" -> "—"
      String.length(body) <= max -> body
      true -> String.slice(body, 0, max - 1) <> "…"
    end
  end

  def message_preview(_, _), do: "—"

  def display_value(value) when value in [nil, ""], do: "—"
  def display_value(value) when is_binary(value), do: value
  def display_value(value) when is_list(value), do: Enum.map_join(value, ", ", &display_value/1)
  def display_value(value), do: to_string(value)

  def blank?(value), do: value in [nil, ""]
  def blank_value?(nil), do: true
  def blank_value?(""), do: true
  def blank_value?("—"), do: true
  def blank_value?(_), do: false

  def humanize_field(field) when is_binary(field) do
    field
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  def escape_value(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end

  def escape_value(other), do: escape_value(to_string(other))

  def format_error(%Jason.DecodeError{} = err), do: Exception.message(err)
  def format_error(%ArgumentError{} = err), do: Exception.message(err)
  def format_error(reason) when is_binary(reason), do: reason
  def format_error(reason), do: inspect(reason)
end

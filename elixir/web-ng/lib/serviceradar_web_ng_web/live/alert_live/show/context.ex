defmodule ServiceRadarWebNGWeb.AlertLive.Show.Context do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.AlertLive.Show.Diagnostics
  alias ServiceRadarWebNGWeb.AlertLive.Show.Groups
  alias ServiceRadarWebNGWeb.AlertLive.Show.Presentation

  # Skip keys already promoted or nested blob keys.
  @skip_metadata_keys MapSet.new([
                        "incident_diagnostics",
                        "incident_group_key",
                        "incident_group_values",
                        "incident_rule_name",
                        "incident_rule_id",
                        "incident_first_seen_at",
                        "incident_last_seen_at",
                        "incident_occurrence_count",
                        "incident_window_count",
                        "event_id",
                        "event_time",
                        "log_name",
                        "log_provider",
                        "severity"
                      ])

  attr :alert, :map, required: true
  attr :timezone, :string, required: true

  def alert_context_panel(assigns) do
    facts = alert_context_facts(assigns.alert)
    assigns = assign(assigns, :facts, facts)

    ~H"""
    <div
      :if={@facts != []}
      class="overflow-hidden rounded-sr-surface border border-sr-line bg-sr-surface shadow-sr-surface"
    >
      <div class="border-b border-sr-line bg-sr-subtle/30 px-4 py-2.5">
        <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
          Context
        </span>
      </div>
      <div class="grid grid-cols-1 divide-y divide-sr-line sm:grid-cols-2 sm:divide-x sm:divide-y-0 lg:grid-cols-3">
        <div
          :for={fact <- @facts}
          class="flex min-w-0 flex-col gap-1 px-4 py-3 even:bg-sr-subtle/15 sm:even:bg-transparent sm:[&:nth-child(2n)]:bg-sr-subtle/10 lg:[&:nth-child(2n)]:bg-transparent lg:[&:nth-child(3n+2)]:bg-sr-subtle/10"
        >
          <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
            {fact.label}
          </span>
          <.user_time
            :if={Map.get(fact, :time?, false)}
            id={fact.time_id}
            value={fact.value}
            timezone={@timezone}
            style={:full}
            fallback="—"
            class="break-all font-mono text-[13px] tracking-tight text-sr-ink"
          />
          <.link
            :if={not Map.get(fact, :time?, false) and is_binary(Map.get(fact, :href))}
            navigate={fact.href}
            class="break-all text-sm text-sr-brand hover:underline"
          >
            {fact.value}
          </.link>
          <span
            :if={not Map.get(fact, :time?, false) and is_nil(Map.get(fact, :href))}
            class={[
              "break-all text-sm text-sr-ink",
              fact.mono? && "font-mono text-[13px] tracking-tight"
            ]}
            title={Map.get(fact, :title)}
          >
            {fact.value}
          </span>
        </div>
      </div>
    </div>
    """
  end

  defp alert_context_facts(alert) when is_map(alert) do
    metadata = Map.get(alert, "metadata") || %{}
    diagnostics = Groups.incident_diagnostics(alert)

    base = [
      %{label: "Source type", value: Map.get(alert, "source_type"), mono?: false},
      %{label: "Source ID", value: Map.get(alert, "source_id"), mono?: true},
      %{
        label: "Event ID",
        value: Map.get(alert, "event_id"),
        mono?: true,
        href: Presentation.event_href(Map.get(alert, "event_id"))
      },
      %{
        label: "Event time",
        value: Map.get(alert, "event_time"),
        mono?: true,
        time?: true,
        time_id: "alert-context-event-time"
      },
      %{
        label: "Hostname",
        value: Map.get(Groups.incident_group_values(alert), "hostname"),
        mono?: true
      },
      %{
        label: "Metric",
        value: Groups.finding_series(alert).metric || Map.get(alert, "metric_name"),
        mono?: true
      },
      %{
        label: "Identity",
        value: Groups.finding_series(alert).identity,
        mono?: true
      },
      %{
        label: "Interface",
        value: Groups.finding_series(alert).interface,
        mono?: true
      },
      %{
        label: "Metric value",
        value: Presentation.format_optional_number(Map.get(alert, "metric_value")),
        mono?: true
      },
      %{
        label: "Threshold",
        value: Presentation.format_optional_number(Map.get(alert, "threshold_value")),
        mono?: true
      },
      %{label: "Comparison", value: Map.get(alert, "comparison"), mono?: false},
      %{
        label: "Rule",
        value:
          Groups.humanize_rule(Map.get(metadata, "incident_rule_name")) ||
            Groups.humanize_rule(Diagnostics.diagnostic_value(diagnostics, ["rule_name"])),
        mono?: false
      },
      %{
        label: "Log name",
        value: Map.get(metadata, "log_name"),
        mono?: true
      },
      %{
        label: "Provider",
        value: Map.get(metadata, "log_provider"),
        mono?: true
      },
      %{
        label: "Occurrence count",
        value: Map.get(metadata, "incident_occurrence_count") || Map.get(metadata, "incident_window_count"),
        mono?: true
      }
    ]

    (base ++ flatten_scalar_metadata(metadata))
    |> Enum.reject(fn fact -> Presentation.blank_value?(fact.value) end)
    |> Enum.uniq_by(fn fact -> {fact.label, to_string(fact.value)} end)
  end

  defp alert_context_facts(_), do: []

  defp flatten_scalar_metadata(%{} = metadata) do
    metadata
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.flat_map(fn {key, value} ->
      key = to_string(key)

      cond do
        MapSet.member?(@skip_metadata_keys, key) ->
          []

        value in [nil, "", []] ->
          []

        is_map(value) or is_list(value) ->
          []

        true ->
          [
            %{
              label: Presentation.humanize_field(key),
              value: to_string(value),
              mono?: is_binary(value) and String.length(value) > 20
            }
          ]
      end
    end)
  end

  attr :source_links?, :boolean, required: true
  attr :alert, :map, required: true

  def related_links(assigns) do
    event_id = Map.get(assigns.alert, "event_id")
    device_uid = if assigns.source_links?, do: Map.get(assigns.alert, "device_uid")

    assigns =
      assigns
      |> assign(:event_id, event_id)
      |> assign(:device_uid, device_uid)

    ~H"""
    <div
      :if={is_binary(@event_id) or is_binary(@device_uid)}
      class="overflow-hidden rounded-sr-surface border border-sr-line bg-sr-surface shadow-sr-surface"
    >
      <div class="border-b border-sr-line bg-sr-subtle/30 px-4 py-2.5">
        <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
          Related
        </span>
      </div>
      <div class="flex flex-wrap gap-2 p-4">
        <.ui_button :if={@event_id} href={~p"/events/#{@event_id}"} size="sm" variant="outline">
          View triggering event
        </.ui_button>
        <.ui_button
          :if={@device_uid}
          navigate={~p"/devices/#{@device_uid}"}
          size="sm"
          variant="outline"
        >
          View device
        </.ui_button>
      </div>
    </div>
    """
  end

  attr :alert, :map, required: true
  attr :open?, :boolean, default: false

  def alert_raw_toggle(assigns) do
    json =
      case assigns.alert do
        %{} = alert -> Jason.encode!(alert, pretty: true)
        _ -> ""
      end

    assigns = assign(assigns, :json, json)

    ~H"""
    <div class="overflow-hidden rounded-sr-surface border border-dashed border-sr-line/80 bg-sr-surface/60">
      <div class="flex flex-wrap items-center justify-between gap-2 px-4 py-2.5">
        <span class="font-sans text-xs font-medium text-sr-muted">Technical payload</span>
        <div class="flex items-center gap-1.5">
          <.ui_button :if={@open?} type="button" size="xs" variant="ghost" phx-click="copy_json">
            Copy JSON
          </.ui_button>
          <.ui_button type="button" size="xs" variant="outline" phx-click="toggle_raw_json">
            {if @open?, do: "Hide raw alert", else: "Show raw alert"}
          </.ui_button>
        </div>
      </div>
      <div :if={@open?} class="border-t border-sr-line px-4 py-3">
        <pre class="max-h-80 overflow-auto rounded-sr-control border border-sr-line bg-sr-subtle/30 p-3 font-mono text-[11px] leading-relaxed text-sr-ink/90">{@json}</pre>
      </div>
    </div>
    """
  end
end

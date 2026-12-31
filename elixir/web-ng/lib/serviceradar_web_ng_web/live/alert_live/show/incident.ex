defmodule ServiceRadarWebNGWeb.AlertLive.Show.Incident do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Observability.EventTitle
  alias ServiceRadarWebNGWeb.AlertLive.Show.Diagnostics
  alias ServiceRadarWebNGWeb.AlertLive.Show.Groups
  alias ServiceRadarWebNGWeb.AlertLive.Show.Presentation

  attr :alert, :map, required: true

  attr :stored, :string, default: nil

  def alert_message_hero(assigns) do
    description = Map.get(assigns.alert, "description")
    empty? = Presentation.blank?(description)

    assigns =
      assigns
      |> assign(:description, description)
      |> assign(:empty?, empty?)

    ~H"""
    <div :if={not @empty?} class="space-y-3">
      <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
        Description
      </span>
      <div class="rounded-sr-surface border border-sr-line bg-[color-mix(in_srgb,var(--color-sr-canvas)_78%,var(--color-sr-subtle))] p-4 shadow-sr-surface sm:p-5">
        <p class="whitespace-pre-wrap break-words font-sans text-[15px] leading-relaxed text-sr-ink">
          {@description}
        </p>
        <p
          :if={@stored not in [nil, "", @description]}
          id="alert-stored-description"
          class="mt-2 break-all font-mono text-xs text-sr-muted"
        >
          {@stored}
        </p>
      </div>
    </div>
    """
  end

  attr :source_links?, :boolean, required: true
  attr :alert, :map, required: true
  attr :timezone, :string, required: true

  def stateful_incident_summary(assigns) do
    diagnostics = Groups.incident_diagnostics(assigns.alert)
    group_parts = Groups.group_dimension_parts(assigns.alert)
    series = Groups.finding_series(assigns.alert)

    assigns =
      assigns
      |> assign(:diagnostics, diagnostics)
      |> assign(:group_parts, group_parts)
      |> assign(:group_display, Groups.group_key_display(Groups.raw_group_key(assigns.alert), group_parts))
      |> assign(:process, Diagnostics.first_sample(diagnostics, "processes"))
      |> assign(:container, Diagnostics.first_sample(diagnostics, "containers"))
      |> assign(:kubernetes, Diagnostics.first_sample(diagnostics, "kubernetes"))
      |> assign(:event_ids, Diagnostics.diagnostic_value(diagnostics, ["representative_event_ids"]))
      |> assign(:device_uid, Groups.group_part(group_parts, "device") || Map.get(assigns.alert, "device_uid"))
      |> assign(:series_display, series.display)
      |> assign(:series_metric, series.metric)
      |> assign(:series_identity, series.identity)
      |> assign(:series_interface, series.interface)
      |> assign(:first_seen_at, Presentation.incident_seen_at(assigns.alert, "first_seen_at", "incident_first_seen_at"))
      |> assign(:last_seen_at, Presentation.incident_seen_at(assigns.alert, "last_seen_at", "incident_last_seen_at"))

    ~H"""
    <div class="overflow-hidden rounded-sr-surface border border-amber-500/25 bg-amber-500/5 shadow-sr-surface">
      <div class="flex items-start justify-between gap-4 border-b border-amber-500/15 px-4 py-3 sm:px-5">
        <div class="min-w-0">
          <span class="mb-1 block font-sans text-xs font-medium uppercase tracking-wide text-amber-600 dark:text-amber-400">
            Stateful incident
          </span>
          <h2 class="text-base font-semibold leading-tight text-sr-ink sm:text-lg">
            {EventTitle.alert_title(@alert)}
          </h2>
        </div>
        <Presentation.severity_badge value={Map.get(@alert, "severity")} />
      </div>

      <div class="grid grid-cols-1 gap-4 p-4 sm:grid-cols-2 sm:p-5">
        <Presentation.fact_cell
          label="Group"
          value={@group_display}
          mono
          title={Groups.raw_group_key(@alert)}
        />
        <Presentation.fact_cell label="Metric" value={@series_metric} mono />
        <Presentation.fact_cell label="Identity" value={@series_identity} mono />
        <Presentation.fact_cell label="Interface" value={@series_interface} mono />
        <Presentation.fact_cell
          label="Series"
          value={@series_display}
          mono
          title={Groups.series_key(@alert)}
        />
        <Presentation.fact_cell
          label="Window count"
          value={Diagnostics.diagnostic_value(@diagnostics, ["window_count"])}
          mono
        />
        <Presentation.fact_cell
          label="Threshold"
          value={Diagnostics.diagnostic_value(@diagnostics, ["threshold"])}
          mono
        />
        <Presentation.fact_cell label="Window" value={Diagnostics.window_display(@diagnostics)} mono />
        <Presentation.time_fact_cell
          id="alert-incident-first-seen-time"
          label="First seen"
          value={@first_seen_at}
          timezone={@timezone}
        />
        <Presentation.time_fact_cell
          id="alert-incident-last-seen-time"
          label="Last seen"
          value={@last_seen_at}
          timezone={@timezone}
        />
        <Presentation.fact_cell label="Process" value={Diagnostics.process_display(@process)} mono />
        <Presentation.fact_cell
          label="Container"
          value={Diagnostics.container_display(@container)}
          mono
        />
        <Presentation.fact_cell label="Image" value={Diagnostics.image_display(@container)} mono />
        <Presentation.fact_cell
          label="Kubernetes"
          value={Diagnostics.kubernetes_display(@kubernetes)}
          mono
        />
        <Presentation.fact_cell
          label="Attribution"
          value={Diagnostics.attribution_display(@kubernetes)}
        />
      </div>

      <div
        :if={@group_parts != []}
        class="border-t border-amber-500/15 px-4 py-4 sm:px-5"
      >
        <span class="mb-3 block font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
          Group dimensions
        </span>
        <div class="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3">
          <div
            :for={part <- @group_parts}
            class="min-w-0 rounded-sr-control border border-sr-line/70 bg-sr-surface/70 px-3 py-2"
          >
            <div class="text-[10px] font-medium uppercase tracking-wide text-sr-muted">
              {part.label}
            </div>
            <.link
              :if={
                @source_links? and part.key == "device" and is_binary(part.value) and
                  String.starts_with?(part.value, "sr:")
              }
              navigate={~p"/devices/#{part.value}"}
              class="mt-0.5 block break-all font-mono text-[12px] leading-snug text-sr-brand hover:underline"
            >
              {part.display}
            </.link>
            <div
              :if={
                not (@source_links? and part.key == "device" and is_binary(part.value) and
                       String.starts_with?(part.value, "sr:"))
              }
              class="mt-0.5 break-all font-mono text-[12px] leading-snug text-sr-ink"
              title={part.value}
            >
              {part.display}
            </div>
          </div>
        </div>
      </div>

      <div
        :if={is_list(@event_ids) and @event_ids != []}
        class="border-t border-amber-500/15 px-4 py-3 sm:px-5"
      >
        <span class="mb-2 block font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
          Representative events
        </span>
        <div class="flex flex-wrap gap-1.5">
          <.ui_button
            :for={event_id <- Enum.take(@event_ids, 8)}
            href={~p"/events/#{event_id}"}
            size="xs"
            variant="outline"
            class="!font-mono"
          >
            {String.slice(to_string(event_id), 0, 8)}…
          </.ui_button>
        </div>
      </div>
    </div>
    """
  end
end

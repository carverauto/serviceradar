defmodule ServiceRadarWebNGWeb.AlertLive.Show.Header do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Observability.EventTitle
  alias ServiceRadarWebNGWeb.AlertLive.Show.Groups
  alias ServiceRadarWebNGWeb.AlertLive.Show.Presentation

  attr :alert, :map, required: true
  attr :alert_id, :string, required: true
  attr :stored, :map, required: true

  def alert_detail_header(assigns) do
    title = EventTitle.alert_title(assigns.alert)

    assigns =
      assigns
      |> assign(:title, title)
      |> assign(:source_kind, Presentation.alert_source_kind(assigns.alert))
      |> assign(:short_id, String.slice(assigns.alert_id, 0, 8))

    ~H"""
    <header class="space-y-3 border-b border-sr-line px-4 pb-4 pt-5 font-sans sm:px-6 sm:pt-6">
      <div class="flex flex-wrap items-center justify-between gap-x-3 gap-y-2">
        <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-sm text-sr-muted">
          <.link navigate={~p"/observability/alerts"} class="hover:text-sr-ink">
            alerts
          </.link>
          <span class="text-sr-line-strong">/</span>
          <span class="text-sr-ink/80">{@source_kind}</span>
          <span class="text-sr-line-strong">/</span>
          <span class="font-mono text-sr-ink">{@short_id}</span>
        </div>

        <div class="flex shrink-0 flex-wrap items-center gap-1.5">
          <.ui_button
            navigate={~p"/observability/alerts"}
            variant="outline"
            size="xs"
          >
            Back to alerts
          </.ui_button>
          <.ui_button type="button" variant="outline" size="xs" phx-click="copy_json">
            Copy JSON
          </.ui_button>
        </div>
      </div>

      <div class="min-w-0 space-y-2">
        <div class="flex min-w-0 flex-wrap items-start gap-2.5">
          <Presentation.severity_badge value={Map.get(@alert, "severity")} />
          <Presentation.status_badge value={Map.get(@alert, "status")} />
          <h1
            class="min-w-0 flex-1 font-sans text-lg font-semibold leading-snug tracking-tight text-sr-ink sm:text-xl line-clamp-2"
            title={EventTitle.alert_title(@stored)}
          >
            {@title}
          </h1>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <code class="break-all font-mono text-xs text-sr-muted">{@alert_id}</code>
          <.ui_button type="button" size="xs" variant="ghost" phx-click="copy_id">Copy ID</.ui_button>
        </div>
      </div>
    </header>
    """
  end

  attr :source_links?, :boolean, required: true
  attr :alert, :map, required: true
  attr :timezone, :string, required: true

  def alert_meta_strip(assigns) do
    device_uid = Map.get(assigns.alert, "device_uid")
    source_type = Map.get(assigns.alert, "source_type")
    agent = Map.get(assigns.alert, "agent_uid")

    facts =
      Enum.reject(
        [
          %{
            label: "Triggered",
            value: Presentation.alert_timestamp_value(assigns.alert),
            mono?: true,
            href: nil,
            time?: true
          },
          %{label: "Status", value: Presentation.status_label(Map.get(assigns.alert, "status")), mono?: false, href: nil},
          %{
            label: "Source",
            value: source_type,
            mono?: false,
            href: alerts_filter_href("source_type", source_type)
          },
          %{
            label: "Reported device",
            value: Presentation.short_device(device_uid),
            mono?: true,
            href:
              if(assigns.source_links? and is_binary(device_uid) and device_uid != "", do: ~p"/devices/#{device_uid}"),
            title: device_uid
          },
          %{label: "Agent", value: agent, mono?: true, href: nil},
          %{
            label: "Metric",
            value: Groups.finding_series(assigns.alert).metric || Map.get(assigns.alert, "metric_name"),
            mono?: true,
            href: nil
          }
        ],
        fn fact -> Presentation.blank_value?(fact.value) end
      )

    n = length(facts)

    col_class =
      cond do
        n <= 1 -> "grid-cols-1"
        n == 2 -> "grid-cols-2"
        n == 3 -> "grid-cols-2 sm:grid-cols-3"
        n == 4 -> "grid-cols-2 lg:grid-cols-4"
        true -> "grid-cols-2 sm:grid-cols-3 lg:grid-cols-5"
      end

    assigns =
      assigns
      |> assign(:facts, facts)
      |> assign(:col_class, col_class)

    ~H"""
    <div class={["grid gap-px border-b border-sr-line bg-sr-line", @col_class]}>
      <div :for={fact <- @facts} class="flex min-w-0 flex-col gap-1 bg-sr-surface px-4 py-3">
        <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
          {fact.label}
        </span>
        <.user_time
          :if={Map.get(fact, :time?, false)}
          id="alert-triggered-time"
          value={fact.value}
          timezone={@timezone}
          style={:full}
          fallback={to_string(fact.value)}
          class="font-mono text-[13px] tracking-tight"
        />
        <.link
          :if={not Map.get(fact, :time?, false) and is_binary(fact.href)}
          navigate={fact.href}
          class={[
            "group inline-flex min-w-0 max-w-full items-center gap-1 truncate text-sm text-sr-brand transition-colors hover:text-sr-brand-strong hover:underline",
            fact.mono? && "font-mono text-[13px] tracking-tight"
          ]}
          title={Map.get(fact, :title) || fact.value}
        >
          <span class="truncate">{fact.value}</span>
          <.icon
            name="hero-arrow-top-right-on-square"
            class="size-3.5 shrink-0 opacity-60 transition-opacity group-hover:opacity-100"
          />
        </.link>
        <span
          :if={not Map.get(fact, :time?, false) and is_nil(fact.href)}
          class={[
            "truncate font-sans text-sm text-sr-ink",
            fact.mono? && "font-mono text-[13px] tracking-tight"
          ]}
          title={Map.get(fact, :title) || fact.value}
        >
          {fact.value}
        </span>
      </div>
    </div>
    """
  end

  defp alerts_filter_href(_field, value) when not is_binary(value) or value == "", do: nil

  defp alerts_filter_href(field, value) when is_binary(field) and is_binary(value) do
    value = String.trim(value)

    if value == "" do
      nil
    else
      query = ~s|in:alerts #{field}:"#{Presentation.escape_value(value)}" time:last_7d sort:timestamp:desc|
      ~p"/observability/alerts?#{%{q: query}}"
    end
  end
end

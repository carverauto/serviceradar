defmodule ServiceRadarWebNGWeb.EventLive.Show.Header do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.EventLive.Show.Context
  alias ServiceRadarWebNGWeb.EventLive.Show.Presentation
  alias ServiceRadarWebNGWeb.EventLive.Show.SignalLinks

  attr :event, :map, required: true
  attr :event_id, :string, required: true
  attr :can_create_rules?, :boolean, default: false

  def event_detail_header(assigns) do
    title = Presentation.event_headline(assigns.event) || "Event"

    assigns =
      assigns
      |> assign(:title, title)
      |> assign(:source_kind, Presentation.event_source_kind(assigns.event))
      |> assign(:short_id, String.slice(assigns.event_id, 0, 8))

    ~H"""
    <header class="space-y-3 border-b border-sr-line px-4 pb-4 pt-5 font-sans sm:px-6 sm:pt-6">
      <div class="flex flex-wrap items-center justify-between gap-x-3 gap-y-2">
        <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-sm text-sr-muted">
          <.link navigate={~p"/observability/events"} class="hover:text-sr-ink">
            events
          </.link>
          <span class="text-sr-line-strong">/</span>
          <span class="text-sr-ink/80">{@source_kind}</span>
          <span class="text-sr-line-strong">/</span>
          <span class="font-mono text-sr-ink">{@short_id}</span>
        </div>

        <div class="flex shrink-0 flex-wrap items-center gap-1.5">
          <.ui_button href={~p"/observability/events"} variant="outline" size="xs">
            Back to events
          </.ui_button>
          <.ui_button type="button" variant="outline" size="xs" phx-click="copy_json">
            Copy JSON
          </.ui_button>
          <.ui_button
            :if={@can_create_rules?}
            type="button"
            phx-click="open_alert_rule_builder"
            variant="primary"
            size="xs"
          >
            <.icon name="hero-plus" class="size-3.5" /> Create alert rule
          </.ui_button>
        </div>
      </div>

      <div class="min-w-0 space-y-2">
        <div class="flex min-w-0 items-start gap-2.5">
          <Presentation.severity_badge value={Map.get(@event, "severity")} />
          <h1
            class="min-w-0 flex-1 font-sans text-lg font-semibold leading-snug tracking-tight text-sr-ink sm:text-xl line-clamp-2"
            title={@title}
          >
            {@title}
          </h1>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <code class="break-all font-mono text-xs text-sr-muted">{@event_id}</code>
          <.ui_button type="button" size="xs" variant="ghost" phx-click="copy_id">Copy ID</.ui_button>
        </div>
      </div>
    </header>
    """
  end

  attr :event, :map, required: true
  attr :timezone, :string, required: true

  def event_meta_strip(assigns) do
    event = assigns.event
    host = Map.get(event, "host")
    provider = Map.get(event, "log_provider")
    activity = Map.get(event, "activity_name")
    log_name = Map.get(event, "log_name")
    log_level = Map.get(event, "log_level") || Map.get(event, "level")
    actor_app = Context.actor_app_name(event)
    actor_process = Context.actor_process_name(event)

    facts =
      [
        %{label: "Time", value: SignalLinks.event_timestamp_value(event), mono?: true, href: nil, time?: true},
        %{
          label: "Provider",
          value: provider,
          mono?: false,
          href: events_filter_href("log_provider", provider)
        },
        %{
          label: "Log name",
          value: log_name,
          mono?: true,
          href: events_filter_href("log_name", log_name)
        },
        %{label: "Level", value: log_level, mono?: false, href: nil},
        %{
          label: "Host",
          value: host,
          mono?: true,
          href: events_filter_href("host", host)
        },
        %{
          label: "App",
          value: actor_app,
          mono?: true,
          href: nil
        },
        %{
          label: "Process",
          value: Presentation.shorten_module(actor_process),
          mono?: true,
          href: nil,
          title: actor_process
        },
        %{
          label: "Activity",
          value: activity,
          mono?: false,
          href: events_filter_href("activity_name", activity)
        }
      ]
      |> Enum.reject(fn fact -> Presentation.blank_value?(fact.value) end)
      |> Enum.uniq_by(fn fact -> {fact.label, fact.value} end)

    assigns = assign(assigns, :facts, facts)

    ~H"""
    <%!-- auto-fit so a short final row expands to fill width (no dead empty cells) --%>
    <div class="grid grid-cols-[repeat(auto-fit,minmax(9.5rem,1fr))] gap-px border-b border-sr-line bg-sr-line">
      <div
        :for={fact <- @facts}
        class="flex min-w-0 flex-col gap-1 bg-sr-surface px-4 py-3"
      >
        <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
          {fact.label}
        </span>
        <.user_time
          :if={Map.get(fact, :time?, false)}
          id="event-detail-time"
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
          title={"Filter events by #{fact.label}: #{fact.value}"}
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

  # Main events list with a single equality filter.
  defp events_filter_href(_field, value) when not is_binary(value) or value == "", do: nil

  defp events_filter_href(field, value) when is_binary(field) and is_binary(value) do
    value = String.trim(value)

    if value == "" do
      nil
    else
      query =
        ~s|in:events #{field}:"#{Presentation.escape_value(value)}" time:last_7d sort:time:desc|

      ~p"/observability/events?#{%{q: query}}"
    end
  end

  attr :event, :map, required: true

  attr :stored, :string, default: nil

  def event_message_hero(assigns) do
    short = Map.get(assigns.event, "short_message")
    full = Map.get(assigns.event, "message")
    body = Presentation.event_message(assigns.event)

    # Prefer the longer useful body once; avoid duplicate short/full cards.
    primary =
      cond do
        is_binary(full) and String.trim(full) != "" -> full
        is_binary(short) and String.trim(short) != "" -> short
        true -> body
      end

    assigns =
      assigns
      |> assign(:primary, primary)
      |> assign(:empty?, primary == "")

    ~H"""
    <div :if={not @empty?} class="space-y-3">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
          Message
        </span>
        <.ui_button type="button" size="xs" variant="ghost" phx-click="copy_message">Copy</.ui_button>
      </div>

      <div class="rounded-sr-surface border border-sr-line bg-[color-mix(in_srgb,var(--color-sr-canvas)_78%,var(--color-sr-subtle))] p-4 shadow-sr-surface sm:p-5">
        <p class="whitespace-pre-wrap break-words font-sans text-[15px] leading-relaxed text-sr-ink selection:bg-sr-brand/25">
          {@primary}
        </p>
        <p
          :if={@stored not in [nil, "", @primary]}
          id="event-stored-message"
          class="mt-2 break-all font-mono text-xs text-sr-muted"
        >
          {@stored}
        </p>
      </div>
    </div>
    """
  end
end

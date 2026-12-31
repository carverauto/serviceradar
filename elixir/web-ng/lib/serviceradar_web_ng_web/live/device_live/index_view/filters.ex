defmodule ServiceRadarWebNGWeb.DeviceLive.IndexView.Filters do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.DeviceLive.IndexView.Rows, only: [has_any_filter?: 1, has_filter?: 3]

  alias ServiceRadarWebNGWeb.CompositeChecks.Catalog, as: CompositeCatalog
  alias ServiceRadarWebNGWeb.SRQL.Builder

  @passive_chips [
    %{
      id: "passive-chip-netprobe",
      label: "Passive-only",
      icon: "hero-eye",
      predicate: "discovery_sources:(passive-netprobe)",
      active_variant: "info"
    },
    %{
      id: "passive-chip-classified",
      label: "Passive Classified",
      icon: "hero-tag",
      predicate: "classification_source:passive",
      active_variant: "primary"
    },
    %{
      id: "passive-chip-unclassified",
      label: "Unclassified",
      icon: "hero-question-mark-circle",
      predicate: "unclassified:true",
      active_variant: "warning"
    },
    %{
      id: "passive-chip-ja4",
      label: "Has JA4",
      icon: "hero-lock-closed",
      predicate: "ja4:%",
      active_variant: "info"
    },
    %{
      id: "passive-chip-hassh",
      label: "Has HASSH",
      icon: "hero-command-line",
      predicate: "hassh:%",
      active_variant: "info"
    },
    %{
      id: "passive-chip-ot",
      label: "OT / ICS Protocols",
      icon: "hero-cpu-chip",
      predicate: "dpi_protocol:(modbus_tcp,bacnet_ip)",
      active_variant: "danger"
    }
  ]

  def passive_chips, do: @passive_chips

  @doc """
  Returns true when `predicate` is present as a token in the current SRQL query.
  """
  def predicate_active?(srql, predicate) when is_binary(predicate) do
    query = current_query(srql)
    predicate in Builder.tokenize(query)
  end

  @doc """
  Toggles `predicate` inside the current SRQL query while preserving all other
  predicates and ensuring an `in:devices` target prefix.
  """
  def toggle_filter_query(srql, predicate) when is_binary(predicate) do
    tokens =
      srql
      |> current_query()
      |> Builder.tokenize()
      |> Enum.reject(&(&1 == ""))

    updated =
      if predicate in tokens do
        Enum.reject(tokens, &(&1 == predicate))
      else
        tokens = ensure_devices_entity(tokens)
        tokens ++ [predicate]
      end

    case updated do
      [] -> "in:devices"
      list -> Enum.join(list, " ")
    end
  end

  def render(assigns) do
    assigns = assign(assigns, :passive_chips, @passive_chips)

    ~H"""
    <!-- Quick Filters -->
    <div class="mb-3 flex flex-wrap items-center gap-2">
      <span class="mr-1 text-xs font-medium text-sr-muted">Quick filters:</span>
      <.ui_button
        navigate={~p"/devices?q=in:devices availability:available"}
        size="xs"
        variant={if has_filter?(@srql, "availability", "available"), do: "primary", else: "ghost"}
      >
        <.icon name="hero-check-circle" class="size-3" /> Available
      </.ui_button>
      <.ui_button
        navigate={~p"/devices?q=in:devices availability:unavailable"}
        size="xs"
        variant={if has_filter?(@srql, "availability", "unavailable"), do: "danger", else: "ghost"}
      >
        <.icon name="hero-x-circle" class="size-3" /> Unavailable
      </.ui_button>
      <.ui_button
        navigate={~p"/devices?q=in:devices availability:unknown"}
        size="xs"
        variant={if has_filter?(@srql, "availability", "unknown"), do: "soft", else: "ghost"}
      >
        <.icon name="hero-question-mark-circle" class="size-3" /> Unknown
      </.ui_button>
      <.ui_button
        navigate={~p"/devices?q=in:devices agent_reachability:partial"}
        size="xs"
        variant={if has_filter?(@srql, "agent_reachability", "partial"), do: "warning", else: "ghost"}
      >
        <.icon name="hero-exclamation-triangle" class="size-3" /> Partially reachable
      </.ui_button>
      <.ui_button
        navigate={~p"/devices?q=in:devices is_active:true"}
        size="xs"
        variant={if has_filter?(@srql, "is_active", "true"), do: "primary", else: "ghost"}
      >
        <.icon name="hero-play-circle" class="size-3" /> In service
      </.ui_button>
      <.ui_button
        navigate={~p"/devices?q=in:devices is_active:false"}
        size="xs"
        variant={if has_filter?(@srql, "is_active", "false"), do: "warning", else: "ghost"}
      >
        <.icon name="hero-pause-circle" class="size-3" /> Out of service
      </.ui_button>
      <.ui_button
        navigate={~p"/devices?q=in:devices discovery_sources:(sweep)"}
        size="xs"
        variant={if has_filter?(@srql, "discovery_sources", "sweep"), do: "info", else: "ghost"}
      >
        <.icon name="hero-signal" class="size-3" /> Swept
      </.ui_button>
      <.ui_button
        type="button"
        phx-click="toggle_include_deleted"
        size="xs"
        variant={if has_filter?(@srql, "include_deleted", "true"), do: "soft", else: "ghost"}
      >
        <.icon name="hero-archive-box" class="size-3" /> Include deleted
      </.ui_button>
      <.ui_button
        :if={has_any_filter?(@srql)}
        navigate={~p"/devices"}
        size="xs"
        variant="ghost"
      >
        <.icon name="hero-x-mark" class="size-3" /> Clear
      </.ui_button>
    </div>

    <div id="devices-passive-quick-filters" class="mb-4 flex flex-wrap items-center gap-2">
      <span class="mr-1 text-xs font-medium text-sr-muted">Passive visibility:</span>
      <.ui_button
        :for={chip <- @passive_chips}
        id={chip.id}
        navigate={~p"/devices?#{%{q: toggle_filter_query(@srql, chip.predicate)}}"}
        size="xs"
        variant={if predicate_active?(@srql, chip.predicate), do: chip.active_variant, else: "ghost"}
        aria-pressed={to_string(predicate_active?(@srql, chip.predicate))}
      >
        <.icon name={chip.icon} class="size-3" /> {chip.label}
      </.ui_button>
    </div>

    <.composite_filters checks={@composite_checks} srql={@srql} />
    """
  end

  defp current_query(srql) do
    case Map.get(srql || %{}, :query) do
      q when is_binary(q) -> q
      _ -> ""
    end
  end

  defp ensure_devices_entity([]), do: ["in:devices"]

  defp ensure_devices_entity(tokens) do
    if Enum.any?(tokens, &String.starts_with?(&1, "in:")) do
      tokens
    else
      ["in:devices" | tokens]
    end
  end

  attr(:checks, :list, default: [])
  attr(:srql, :map, default: %{})

  # One chip per (check, verdict) rather than a select: every other quick filter
  # here is a `navigate` link, and a select would need an event handler to do
  # the same job. A check with no rules yet contributes nothing, which is
  # correct — it can produce no verdict to filter for.
  defp composite_filters(assigns) do
    ~H"""
    <div :if={@checks != []} class="mb-4 flex flex-wrap items-center gap-2">
      <span class="mr-1 text-xs font-medium text-sr-muted">Composite verdict:</span>

      <div :for={check <- @checks} class="flex flex-wrap items-center gap-2">
        <span :if={check.verdicts != []} class="text-xs text-sr-muted">{check.name}</span>

        <.ui_button
          :for={verdict <- check.verdicts}
          navigate={~p"/devices?q=#{CompositeCatalog.filter_query(check.slug, verdict)}"}
          size="xs"
          variant={
            if has_filter?(@srql, "composite.#{check.slug}", verdict), do: "primary", else: "ghost"
          }
        >
          {verdict}
        </.ui_button>
      </div>
    </div>
    """
  end
end

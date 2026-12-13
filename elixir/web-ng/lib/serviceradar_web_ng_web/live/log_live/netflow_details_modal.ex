defmodule ServiceRadarWebNGWeb.LogLive.NetflowDetailsModal do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel
  alias ServiceRadarWebNGWeb.LogLive.NetflowDetailsEndpoints
  alias ServiceRadarWebNGWeb.LogLive.NetflowDetailsEnrichment

  attr(:flow, :map, required: true)
  attr(:context, :map, default: %{})
  attr(:base_path, :string, required: true)
  attr(:query, :string, required: true)
  attr(:limit, :integer, required: true)
  attr(:compact?, :boolean, default: false)
  attr(:talker_cidr, :integer, default: nil)
  attr(:compare_mode, :string, default: "off")
  attr(:geo_side, :string, default: "dst")
  attr(:sankey_prefix, :integer, default: 24)
  attr(:stack_mode, :string, default: "ports")
  attr(:graph_mode, :string, default: "stacked")
  attr(:view, :string, default: "overview")
  attr(:arin_lookup, :map, default: %{})
  attr(:timezone, :string, required: true)

  def netflow_details_modal(assigns) do
    src_provider = Panel.flow_get(assigns.flow, ["src_hosting_provider"])
    dst_provider = Panel.flow_get(assigns.flow, ["dst_hosting_provider"])

    src_prefix_tags = Panel.netflow_prefix_tags(assigns.flow, :src)
    dst_prefix_tags = Panel.netflow_prefix_tags(assigns.flow, :dst)

    direction_label = Panel.flow_get(assigns.flow, ["direction_label"])

    tcp_flags_labels = Panel.flow_get(assigns.flow, ["tcp_flags_labels"])

    tcp_flags_labels =
      if is_list(tcp_flags_labels), do: Enum.map(tcp_flags_labels, &to_string/1), else: []

    tcp_flags_raw = Panel.flow_get(assigns.flow, ["tcp_flags"])
    attribution = Panel.netflow_attribution(assigns.flow)

    assigns =
      assigns
      |> assign(:src_ip, Panel.netflow_addr(assigns.flow, :src))
      |> assign(:dst_ip, Panel.netflow_addr(assigns.flow, :dst))
      |> assign(:src_port, Panel.netflow_port(assigns.flow, :src))
      |> assign(:dst_port, Panel.netflow_port(assigns.flow, :dst))
      |> assign(:service_label, Panel.netflow_service_label(assigns.flow, Panel.netflow_port(assigns.flow, :dst)))
      |> assign(:src_cc, Panel.netflow_country_iso2(assigns.flow, :src))
      |> assign(:dst_cc, Panel.netflow_country_iso2(assigns.flow, :dst))
      |> assign(:mapbox, Map.get(assigns.context || %{}, :mapbox))
      |> assign(:map_markers, Panel.netflow_map_markers(assigns.context || %{}, assigns.flow))
      |> assign(:src_provider, src_provider)
      |> assign(:dst_provider, dst_provider)
      |> assign(:src_prefix_tags, src_prefix_tags)
      |> assign(:dst_prefix_tags, dst_prefix_tags)
      |> assign(:direction_label, direction_label)
      |> assign(:tcp_flags_labels, tcp_flags_labels)
      |> assign(:tcp_flags_raw, tcp_flags_raw)
      |> assign(:attribution, attribution)

    ~H"""
    <dialog
      id="observability-netflow-details-modal"
      class="sr-ui-modal sr-ui-modal-open"
      phx-hook="DialogTopLayer"
      data-cancel="netflow_close"
      phx-window-keydown="netflow_close"
      phx-key="escape"
    >
      <div class="sr-ui-modal-box sr-ui-modal-box-wide">
        <div class="flex shrink-0 items-start justify-between gap-4 border-b border-sr-line px-5 py-4">
          <div class="min-w-0">
            <div class="text-sm font-semibold tracking-tight text-sr-ink">Flow details</div>
            <div class="text-xs text-sr-muted font-mono">
              <% timestamp = Map.get(@flow, "time") || Map.get(@flow, "timestamp") %>
              <.user_time
                id="netflow-flow-detail-time"
                value={timestamp}
                timezone={@timezone}
                style={:full}
                fallback={timestamp || "—"}
              />
            </div>
          </div>
          <.ui_icon_button variant="ghost" size="sm" phx-click="netflow_close" aria-label="Close">
            <.icon name="hero-x-mark" class="size-5" />
          </.ui_icon_button>
        </div>

        <div class="grid min-h-0 flex-1 grid-cols-1 gap-3 overflow-hidden p-3 lg:grid-cols-3">
          {NetflowDetailsEndpoints.panel(assigns)}
          {NetflowDetailsEnrichment.panel(assigns)}
        </div>
      </div>

      <form method="dialog" class="sr-ui-modal-backdrop">
        <button phx-click="netflow_close">close</button>
      </form>
    </dialog>
    """
  end
end

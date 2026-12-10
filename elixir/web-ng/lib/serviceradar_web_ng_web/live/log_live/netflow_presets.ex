defmodule ServiceRadarWebNGWeb.LogLive.NetflowPresets do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel
  alias ServiceRadarWebNGWeb.Netflow.PrefixTagQuery
  alias ServiceRadarWebNGWeb.Observability.ThreatIntelLinks

  attr(:srql, :map, required: true)
  attr(:limit, :integer, required: true)
  attr(:compact?, :boolean, default: false)
  attr(:talker_cidr, :integer, default: nil)
  attr(:compare_mode, :string, default: "off")
  attr(:geo_side, :string, default: "dst")
  attr(:sankey_prefix, :integer, default: 24)
  attr(:stack_mode, :string, default: "ports")
  attr(:graph_mode, :string, default: "stacked")
  attr(:view, :string, default: "overview")
  attr(:live?, :boolean, default: false)

  def netflow_presets(assigns) do
    query = Map.get(assigns.srql, :query) || ""

    presets = [
      %{label: "Recent", query: "in:flows time:#{Panel.default_netflow_window()} sort:time:desc"},
      %{
        label: "Top Bytes",
        query: "in:flows time:#{Panel.default_netflow_window()} sort:bytes_total:desc"
      },
      %{
        label: "Top Packets",
        query: "in:flows time:#{Panel.default_netflow_window()} sort:packets_total:desc"
      },
      %{
        label: "TCP",
        query: "in:flows time:#{Panel.default_netflow_window()} proto:6 sort:bytes_total:desc"
      },
      %{
        label: "UDP",
        query: "in:flows time:#{Panel.default_netflow_window()} proto:17 sort:bytes_total:desc"
      }
    ]

    assigns =
      assigns
      |> assign(:query, query)
      |> assign(:presets, presets)
      |> assign(:base_path, Map.get(assigns.srql, :page_path) || "/observability")
      |> assign(:compact?, assigns.compact?)
      |> assign(:talker_cidr, assigns.talker_cidr)
      |> assign(:compare_mode, assigns.compare_mode)
      |> assign(:geo_side, assigns.geo_side)
      |> assign(:sankey_prefix, assigns.sankey_prefix)
      |> assign(:stack_mode, assigns.stack_mode)
      |> assign(:graph_mode, assigns.graph_mode)
      |> assign(:view, assigns.view)
      |> assign(:toggle_title, if(assigns.live?, do: "Pause live flow refresh", else: "Start live flow refresh"))
      |> assign(:toggle_badge_variant, if(assigns.live?, do: "success", else: "ghost"))
      |> assign(:toggle_variant, if(assigns.live?, do: "primary", else: "outline"))

    current_tag =
      PrefixTagQuery.tag_from_query(query) || ""

    assigns = assign(assigns, :current_tag, current_tag)

    ~H"""
    <div class="flex flex-col items-end gap-2">
      <div class="flex items-center justify-end gap-2">
        <% patch_opts =
          Panel.netflow_patch_opts(
            @compact?,
            @talker_cidr,
            @compare_mode,
            @geo_side,
            @sankey_prefix,
            @stack_mode,
            @graph_mode,
            @view
          ) %>
        <.ui_button
          id="netflows-live-toggle"
          phx-click="toggle_netflows_live"
          variant={@toggle_variant}
          size="xs"
          active={@live?}
          class="rounded-full gap-2"
          title={@toggle_title}
        >
          <span class="text-xs font-medium">Live</span>
          <.ui_badge id="netflows-live-status" size="xs" variant={@toggle_badge_variant}>
            {if @live?, do: "On", else: "Off"}
          </.ui_badge>
        </.ui_button>
        <span class="text-[10px] uppercase tracking-wider text-sr-muted">Presets</span>
        <div class="flex flex-wrap gap-1">
          <%= for preset <- @presets do %>
            <.ui_button
              size="xs"
              variant="ghost"
              active={preset_active?(@query, preset.query)}
              class="rounded-full"
              patch={Panel.netflow_talker_cidr_patch(@base_path, preset.query, @limit, patch_opts)}
            >
              {preset.label}
            </.ui_button>
          <% end %>

          <.ui_button
            size="xs"
            variant="ghost"
            active={@compact?}
            class="rounded-full"
            patch={
              Panel.netflow_talker_cidr_patch(
                @base_path,
                @query,
                @limit,
                Map.put(patch_opts, :compact?, not @compact?)
              )
            }
          >
            Compact
          </.ui_button>

          <.ui_button
            id="netflows-ioc-filter"
            size="xs"
            variant="ghost"
            active={ThreatIntelLinks.threat_matched?(@query)}
            class="rounded-full"
            title="Show only flows with a current threat-intel (IOC) match"
            patch={
              Panel.netflow_talker_cidr_patch(
                @base_path,
                ThreatIntelLinks.toggle_threat_matched(@query),
                @limit,
                patch_opts
              )
            }
          >
            IOC matches
          </.ui_button>
        </div>
      </div>

      <form phx-submit="netflow_prefix_tag_filter" class="flex items-center gap-2">
        <label class="text-[10px] uppercase tracking-wider text-sr-muted whitespace-nowrap">
          Prefix tag
        </label>
        <input
          type="text"
          name="tag"
          value={@current_tag}
          placeholder="site:austin"
          class={ui_field_class(size: "xs", mono: true, class: "w-40")}
          autocomplete="off"
        />
        <.ui_button type="submit" size="xs" variant="ghost">Filter</.ui_button>
      </form>
    </div>
    """
  end

  defp preset_active?(current, target) when is_binary(current) and is_binary(target) do
    String.trim(current) == target
  end

  defp preset_active?(_, _), do: false
end

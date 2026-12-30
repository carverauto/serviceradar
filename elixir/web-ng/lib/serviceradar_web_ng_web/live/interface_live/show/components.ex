defmodule ServiceRadarWebNGWeb.InterfaceLive.Show.Components do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.InterfaceLive.Show.Presentation

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :monospace, :boolean, default: false
  attr :value_title, :string, default: nil

  def property_row(assigns) do
    ~H"""
    <div class="py-3 flex justify-between gap-4">
      <span class="text-sm text-sr-muted shrink-0">{@label}</span>
      <span
        class={[
          "text-sm text-right",
          @monospace && "font-mono",
          is_nil(@value) || (@value == "" && "text-sr-muted")
        ]}
        title={@value_title}
      >
        {format_value(@value)}
      </span>
    </div>
    """
  end

  attr :enabled, :boolean, required: true
  attr :selected_counters, :list, required: true
  attr :scope_mode, :atom, default: :all
  attr :can_edit, :boolean, required: true
  attr :revoked, :boolean, default: false

  def gnmi_counters(assigns) do
    counters = ServiceRadarWebNG.Gnmi.DeviceCollection.supported_counters()
    assigns = assign(assigns, :counters, counters)

    ~H"""
    <div id="gnmi-interface-counters" class="space-y-3 py-3">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div class="flex flex-wrap items-center gap-2">
          <span class="text-sm font-medium">gNMI Collection Counters</span>
          <.ui_badge
            id="gnmi-detail-scope-badge"
            size="xs"
            variant={if(@scope_mode == :selected, do: "warning", else: "ghost")}
          >
            Scope: {if(@scope_mode == :selected, do: "Selected", else: "All")}
          </.ui_badge>
          <.ui_badge size="xs" variant={if(@enabled, do: "success", else: "ghost")}>
            {if @enabled, do: "Collecting", else: "Disabled"}
          </.ui_badge>
        </div>
        <.ui_button
          :if={@can_edit && not @revoked}
          id="gnmi-interface-toggle-enabled"
          type="button"
          size="xs"
          variant={if(@enabled, do: "outline", else: "primary")}
          phx-click="toggle_gnmi_interface_enabled"
        >
          {if @enabled, do: "Disable Interface", else: "Enable Interface"}
        </.ui_button>
      </div>
      <p :if={@can_edit} class="text-xs text-sr-muted">
        Select OpenConfig counters to collect for this interface. Narrowing counters switches the device to selected-interface scoping while preserving other ports.
      </p>
      <div class="grid grid-cols-1 gap-2 sm:grid-cols-3">
        <%= for counter <- @counters do %>
          <% selected = counter in @selected_counters and @enabled %>
          <button
            type="button"
            id={"gnmi-counter-toggle-#{counter}"}
            aria-pressed={to_string(selected)}
            disabled={not @can_edit or @revoked}
            phx-click="toggle_gnmi_counter"
            phx-value-counter={counter}
            class={[
              "flex min-w-0 items-center gap-2 rounded-lg border px-3 py-2 text-left text-xs transition disabled:cursor-not-allowed focus-visible:outline-2 focus-visible:outline-sr-brand",
              if(selected,
                do: "border-sr-brand bg-sr-brand/5 text-sr-ink",
                else: "border-sr-line bg-sr-subtle/50 text-sr-muted enabled:hover:border-sr-brand/50"
              )
            ]}
          >
            <.icon
              name={if selected, do: "hero-check-circle-solid", else: "hero-plus-circle"}
              class={["size-4 shrink-0", if(selected, do: "text-sr-brand", else: "text-sr-muted")]}
            />
            <span class="min-w-0 flex-1 font-medium">
              {ServiceRadarWebNG.Gnmi.DeviceCollection.counter_label(counter)}
            </span>
            <span class="shrink-0 font-mono text-[10px] text-sr-muted">{counter}</span>
          </button>
        <% end %>
      </div>
    </div>
    """
  end

  attr :metrics, :list, required: true
  attr :selected, :list, required: true
  attr :can_edit, :boolean, required: true
  attr :revoked, :boolean, required: true

  def sysmon_metrics(assigns) do
    ~H"""
    <div id="sysmon-interface-metrics" class="space-y-3 py-3">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <span class="text-sm font-medium">Sysmon agent</span>
        <.ui_badge size="sm" variant="ghost">
          {length(@selected)} of {length(@metrics)} selected
        </.ui_badge>
      </div>
      <p :if={@can_edit} class="text-sm text-sr-muted">
        Select the rates to chart. The agent keeps collecting when you hide a rate.
      </p>
      <div class="grid grid-cols-1 gap-2 sm:grid-cols-2">
        <%= for metric <- @metrics do %>
          <% selected = metric_selected?(metric, @selected) %>
          <div
            :if={@revoked}
            data-metric={metric_raw_name(metric)}
            class="flex items-center justify-between gap-3 text-sm"
          >
            <span>{metric_display_name(metric)}</span>
            <span class="text-sr-muted">{if selected, do: "Selected", else: "Hidden"}</span>
          </div>
          <button
            :if={not @revoked}
            type="button"
            aria-pressed={to_string(selected)}
            disabled={not @can_edit}
            phx-click="toggle_metric"
            phx-value-metric={metric_raw_name(metric)}
            class={[
              "flex min-w-0 items-center gap-3 rounded-lg border p-3 text-left text-sm transition disabled:cursor-not-allowed focus-visible:outline-2 focus-visible:outline-sr-brand",
              if(selected,
                do: "border-sr-brand bg-sr-brand/5",
                else: "border-sr-line bg-sr-subtle/50 enabled:hover:border-sr-brand/50"
              )
            ]}
          >
            <.icon
              name={if selected, do: "hero-check-circle-solid", else: "hero-plus-circle"}
              class={["size-5 shrink-0", if(selected, do: "text-sr-brand", else: "text-sr-muted")]}
            />
            <span class="min-w-0 flex-1 font-medium">{metric_display_name(metric)}</span>
            <span class="shrink-0 text-xs text-sr-muted">
              {if metric["category"] == "traffic", do: "B/s", else: "packets/s"}
            </span>
          </button>
        <% end %>
      </div>
    </div>
    """
  end

  attr :metric, :map, required: true
  attr :enabled, :boolean, default: false
  attr :can_edit, :boolean, required: true
  attr :event_enabled, :boolean, default: false
  attr :alert_enabled, :boolean, default: false
  attr :threshold_skipped, :boolean, default: false

  def available_metric_card(assigns) do
    ~H"""
    <div class={[
      "p-3 rounded-lg border transition",
      @enabled && "border-success bg-success/5",
      !@enabled && "bg-sr-subtle/50 border-sr-line",
      !@enabled && @can_edit && "hover:border-sr-brand/50"
    ]}>
      <div class="flex items-start justify-between gap-3">
        <div
          class={["flex items-center gap-2 flex-1", @can_edit && "cursor-pointer"]}
          role={if @can_edit, do: "button"}
          tabindex={if @can_edit, do: "0"}
          phx-click={if @can_edit, do: "open_metric_modal"}
          phx-value-metric={if @can_edit, do: metric_raw_name(@metric)}
        >
          <.icon name={metric_category_icon(@metric)} class="size-4 text-sr-brand" />
          <div>
            <span class="text-sm font-medium">{metric_display_name(@metric)}</span>
            <.ui_badge
              :if={metric_supports_64bit?(@metric)}
              size="xs"
              variant="success"
              class="ml-1"
              title="64-bit counter available"
            >
              64-bit
            </.ui_badge>
          </div>
        </div>
        <.ui_button
          :if={@can_edit}
          type="button"
          size="xs"
          variant={if @enabled, do: "primary", else: "ghost"}
          phx-click="toggle_metric"
          phx-value-metric={metric_raw_name(@metric)}
        >
          {if @enabled, do: "Collecting", else: "Enable"}
        </.ui_button>
        <.ui_badge :if={!@can_edit && @enabled} size="xs" variant="success">
          Collecting
        </.ui_badge>
      </div>
      <div
        class={["mt-2 flex items-center justify-between", @can_edit && "cursor-pointer"]}
        role={if @can_edit, do: "button"}
        tabindex={if @can_edit, do: "0"}
        phx-click={if @can_edit, do: "open_metric_modal"}
        phx-value-metric={if @can_edit, do: metric_raw_name(@metric)}
      >
        <div class="flex items-center gap-2 text-xs">
          <.ui_badge
            size="xs"
            variant={if(@event_enabled, do: "info", else: "ghost")}
            title={if(@event_enabled, do: "Events are on", else: "Events are off")}
          >
            <.icon name="hero-bolt" class="size-3" /> Event
          </.ui_badge>
          <.ui_badge
            size="xs"
            variant={if(@alert_enabled, do: "success", else: "ghost")}
            title={if(@alert_enabled, do: "Alerts are on", else: "Alerts are off")}
          >
            <.icon name="hero-bell-alert" class="size-3" /> Alert
          </.ui_badge>
          <.ui_badge
            :if={@threshold_skipped}
            size="xs"
            variant="warning"
            title="A percentage threshold applies to octet counters only"
          >
            Threshold skipped
          </.ui_badge>
        </div>
        <span class="text-xs text-sr-muted">
          {metric_category_label(@metric)}
        </span>
      </div>
    </div>
    """
  end

  attr :group, :map, required: true
  attr :available_metrics, :list, default: []

  attr :can_edit, :boolean, required: true

  def chart_group_card(assigns) do
    metrics = assigns.group["metrics"] || []
    metric_count = length(metrics)

    # Get display names for metrics
    metric_labels =
      metrics
      |> Enum.take(3)
      |> Enum.map(fn metric_name ->
        case Enum.find(assigns.available_metrics, &(metric_raw_name(&1) == metric_name)) do
          nil -> metric_name
          metric -> metric_display_name(metric)
        end
      end)

    remaining = max(0, metric_count - 3)

    assigns =
      assigns
      |> assign(:metric_count, metric_count)
      |> assign(:metric_labels, metric_labels)
      |> assign(:remaining, remaining)

    ~H"""
    <div class="flex items-center justify-between p-3 rounded-lg bg-sr-subtle/50 border border-sr-line">
      <div class="flex-1 min-w-0">
        <div class="flex items-center gap-2">
          <.icon name="hero-chart-bar-square" class="size-4 text-sr-brand" />
          <span class="text-sm font-medium">{@group["name"]}</span>
          <.ui_badge size="xs" variant="ghost">{@metric_count} metrics</.ui_badge>
        </div>
        <div :if={@metric_labels != []} class="text-xs text-sr-muted mt-1 truncate">
          {Enum.join(@metric_labels, ", ")}<span :if={@remaining > 0}> +{@remaining} more</span>
        </div>
        <div :if={@metric_labels == []} class="text-xs text-warning mt-1">
          No metrics selected
        </div>
      </div>
      <div :if={@can_edit} class="flex items-center gap-1">
        <.ui_icon_button
          type="button"
          size="xs"
          variant="ghost"
          phx-click="open_group_modal"
          phx-value-group_id={@group["id"]}
          title="Edit group"
          aria-label="Edit group"
        >
          <.icon name="hero-pencil" class="size-3" />
        </.ui_icon_button>
        <.ui_icon_button
          type="button"
          size="xs"
          variant="ghost"
          class="text-rose-600 dark:text-rose-300"
          phx-click="delete_group"
          phx-value-group_id={@group["id"]}
          data-confirm="Delete this chart group?"
          title="Delete group"
          aria-label="Delete group"
        >
          <.icon name="hero-trash" class="size-3" />
        </.ui_icon_button>
      </div>
    </div>
    """
  end

  attr :form, :any, required: true
  attr :group, :map, default: nil
  attr :available_metrics, :list, default: []
  attr :selected_metrics, :list, default: []

  def chart_group_modal(assigns) do
    catalog = Enum.filter(assigns.available_metrics, &is_map/1)
    stored = if assigns.group, do: assigns.group["metrics"] || [], else: []

    undiscovered =
      for name <- Enum.uniq(stored) -- Enum.map(catalog, &metric_raw_name/1),
          do: %{"name" => name, "category" => "not discovered"}

    available_metrics =
      (catalog ++ undiscovered)
      |> Enum.map(fn m ->
        name = metric_raw_name(m)
        display = metric_display_name(m)
        category = Map.get(m, "category") || Map.get(m, :category) || "unknown"
        %{name: name, display: display, category: category}
      end)
      |> Enum.sort_by(& &1.display)

    # Get currently selected metrics in the group
    group_metrics = assigns.form[:metrics].value || []

    group_metrics =
      cond do
        is_list(group_metrics) ->
          group_metrics

        is_map(group_metrics) ->
          Enum.filter(Map.keys(group_metrics), &(group_metrics[&1] == "true"))

        true ->
          []
      end

    is_editing = assigns.group != nil

    assigns =
      assigns
      |> assign(:available_metrics, available_metrics)
      |> assign(:group_metrics, group_metrics)
      |> assign(:is_editing, is_editing)

    ~H"""
    <dialog
      id="interface-group-modal"
      class="sr-ui-modal sr-ui-modal-open"
      phx-hook="DialogTopLayer"
      data-cancel="close_group_modal"
    >
      <div class="sr-ui-modal-box sr-ui-modal-box-form">
        <form method="dialog">
          <.ui_icon_button
            phx-click="close_group_modal"
            size="sm"
            variant="ghost"
            class="absolute right-2 top-2"
          >
            x
          </.ui_icon_button>
        </form>

        <h3 class="text-lg font-bold">
          {if @is_editing, do: "Edit Chart Group", else: "Create Chart Group"}
        </h3>
        <p class="text-sm text-sr-muted mt-1">
          Select metrics to group. Bytes and packets use separate charts.
        </p>

        <.form
          for={@form}
          id="chart-group-form"
          phx-submit="save_group"
          phx-change="update_group_form"
          class="space-y-4 mt-4"
        >
          <input type="hidden" name="group[id]" value={@form[:id].value} />

          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Group Name</span>
            </label>
            <input
              type="text"
              name="group[name]"
              value={@form[:name].value}
              placeholder="e.g., Traffic, Errors, etc."
              class={ui_field_class(class: "w-full")}
              required
            />
          </div>

          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Metrics</span>
              <span class="text-xs text-sr-muted">
                Select compatible metrics to combine
              </span>
            </label>
            <div class="border border-sr-line rounded-lg p-3 max-h-64 overflow-y-auto space-y-1">
              <div
                :if={@available_metrics == []}
                class="text-sm text-sr-muted py-2 text-center"
              >
                No metrics available. Enable metric discovery first.
              </div>
              <label
                :for={metric <- @available_metrics}
                class={[
                  "flex items-center gap-3 p-2 rounded-lg cursor-pointer hover:bg-sr-subtle transition",
                  metric.name in @group_metrics && "bg-sr-brand/10"
                ]}
              >
                <input
                  type="checkbox"
                  name={"group[metrics][#{metric.name}]"}
                  value="true"
                  checked={metric.name in @group_metrics}
                  class={ui_checkbox_class()}
                />
                <div class="flex-1 min-w-0">
                  <span class="text-sm font-medium">{metric.display}</span>
                  <span class="text-xs text-sr-muted ml-2">({metric.name})</span>
                </div>
                <.ui_badge size="xs" variant="ghost">{metric.category}</.ui_badge>
              </label>
            </div>
            <div class="flex items-center justify-between gap-2">
              <span class="text-xs text-sr-muted">
                Tip: Combine metrics with the same unit (e.g., inbound + outbound traffic)
              </span>
            </div>
          </div>

          <div class="sr-ui-modal-action">
            <.ui_button type="button" phx-click="close_group_modal" size="sm" variant="ghost">
              Cancel
            </.ui_button>
            <.ui_button type="submit" variant="primary">
              <.icon name="hero-check" class="size-4" />
              {if @is_editing, do: "Update Group", else: "Create Group"}
            </.ui_button>
          </div>
        </.form>
      </div>
      <form method="dialog" class="sr-ui-modal-backdrop">
        <button phx-click="close_group_modal">close</button>
      </form>
    </dialog>
    """
  end

  attr :oper_status, :any, required: true
  attr :admin_status, :any, required: true

  def interface_status_badge(assigns) do
    ~H"""
    <div class="flex gap-2">
      <.ui_badge
        size="sm"
        variant={oper_status_variant(@oper_status)}
        class="min-w-[4.5rem]"
      >
        <.icon name={oper_status_icon(@oper_status)} class="size-3" />
        {oper_status_text(@oper_status)}
      </.ui_badge>
      <.ui_badge
        :if={@admin_status}
        size="sm"
        variant={admin_status_variant(@admin_status)}
        class="min-w-[5rem]"
      >
        <.icon name={admin_status_icon(@admin_status)} class="size-3" />
        {admin_status_text(@admin_status)}
      </.ui_badge>
    </div>
    """
  end
end

defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Shared do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.Observability.SignalDisplayComponents, only: [signal_display_widget: 1]

  attr :label, :string, required: true
  attr :variant, :string, default: "ghost"
  attr :hint, :string, default: nil

  @doc "A state badge whose meaning is carried by its text, not by its colour."
  def state_badge(assigns) do
    ~H"""
    <.ui_badge variant={@variant} size="xs" title={@hint}>{@label}</.ui_badge>
    """
  end

  attr :message, :string, required: true

  def empty_state(assigns) do
    ~H"""
    <p class="px-1 py-6 text-center text-sm text-sr-muted">{@message}</p>
    """
  end

  attr :loading, :boolean, default: false

  def loading_skeleton(assigns) do
    ~H"""
    <div :if={@loading} class="space-y-3" aria-busy="true" aria-live="polite">
      <span class="sr-only">Loading notification settings</span>
      <div :for={_row <- 1..4} class="h-10 animate-pulse rounded-sr-control bg-sr-subtle"></div>
    </div>
    """
  end

  attr :confirmation, :map, default: nil

  @doc """
  The confirmation dialog every destructive action goes through.

  Disable channel, disable provider, and cancel silence are high impact and
  irreversible from the operator's point of view, so each names the object and
  states the consequence before it runs.
  """
  def confirmation_dialog(assigns) do
    ~H"""
    <.ui_modal
      :if={@confirmation}
      id="notifications-confirm"
      size="form"
      on_cancel={JS.push("dismiss_confirmation")}
    >
      <:title>{@confirmation.title}</:title>
      <p class="text-sm text-sr-ink/80">{@confirmation.message}</p>
      <ul
        :if={@confirmation[:items] not in [nil, []]}
        class="mt-2 list-disc space-y-1 pl-5 text-sm text-sr-ink/80"
      >
        <li :for={item <- @confirmation.items}>{item}</li>
      </ul>
      <:actions>
        <.ui_button type="button" size="sm" variant="ghost" phx-click="dismiss_confirmation">
          Cancel
        </.ui_button>
        <.ui_button
          type="button"
          size="sm"
          variant="danger"
          phx-click={@confirmation.event}
          phx-value-id={@confirmation.id}
          phx-value-version={@confirmation[:version]}
        >
          {@confirmation.confirm_label}
        </.ui_button>
      </:actions>
    </.ui_modal>
    """
  end

  # --- package-supplied contract rendering (tasks 3.5.4) ---------------------
  #
  # The widget renderer is the SAME one the events and logs pages use
  # (`SignalDisplayComponents.signal_display_widget/1`). Notifications get a
  # second surface for package contracts, not a second renderer: a widget type
  # that rendered one way on an event page and another way in the Delivery Log
  # would be two contracts wearing one name.

  attr :view, :map, required: true
  attr :id, :string, required: true
  attr :timezone, :string, required: true
  attr :class, :string, default: nil

  attr :only_contract, :boolean,
    default: false,
    doc:
      "Render nothing when the view degraded to the generic form. Used where the " <>
        "surrounding markup already shows the generic view."

  def contract_view(assigns) do
    ~H"""
    <div :if={render_contract_view?(@view, @only_contract)} class={@class}>
      <div class="space-y-3">
        <.signal_display_widget
          :for={{widget, widget_index} <- Enum.with_index(@view.widgets)}
          id={"#{@id}-widget-#{widget_index}"}
          widget={widget}
          timezone={@timezone}
        />
      </div>
      <p :for={diagnostic <- @view.diagnostics} class="mt-1 text-xs text-warning">
        {diagnostic}
      </p>
    </div>
    """
  end

  defp render_contract_view?(%{widgets: []}, _only_contract), do: false
  defp render_contract_view?(%{source: :generic}, true), do: false
  defp render_contract_view?(_view, _only_contract), do: true

  def channel_provider(%{provider: provider}) when is_struct(provider, Ash.NotLoaded), do: nil
  def channel_provider(%{provider: %{} = provider}), do: provider
  def channel_provider(_channel), do: nil

  def channel_label(nil, _index), do: "-"

  def channel_label(id, index) do
    case Map.get(index, to_string(id)) do
      nil -> "channel #{id}"
      channel -> channel.name
    end
  end

  def parse_int(value) when is_integer(value), do: value

  def parse_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, _rest} -> int
      :error -> 0
    end
  end

  def parse_int(_value), do: 0

  def truthy?(value), do: value in [true, "true", "1", "on", "yes"]
end

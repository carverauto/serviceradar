defmodule ServiceRadarWebNGWeb.CameraLive.PtzComponents do
  @moduledoc """
  The controls that move the live camera, from the `:ptz` state of
  `ServiceRadarWebNGWeb.CameraLive.PtzControl`. The `CameraPtzPad` hook turns
  presses and keys into `ptz_move`, `ptz_hold` and `ptz_stop`.
  """
  use ServiceRadarWebNGWeb, :html

  @directions [
    {"Up and left", "hero-arrow-up-left", -1, 1},
    {"Up", "hero-arrow-up", 0, 1},
    {"Up and right", "hero-arrow-up-right", 1, 1},
    {"Left", "hero-arrow-left", -1, 0},
    :home,
    {"Right", "hero-arrow-right", 1, 0},
    {"Down and left", "hero-arrow-down-left", -1, -1},
    {"Down", "hero-arrow-down", 0, -1},
    {"Down and right", "hero-arrow-down-right", 1, -1}
  ]

  @reasons %{
    forbidden: "You may not move this camera.",
    not_found: "This camera is no longer available to you.",
    camera_retired: "This camera was removed.",
    camera_missing: "Its vendor no longer reports this camera.",
    ptz_unsupported: "This camera cannot be moved.",
    assignment_not_found: "The camera plugin that found this camera is not running on its agent.",
    agent_offline: "The camera's agent is offline.",
    agent_upgrade_required: "The camera's agent must be upgraded before it can move cameras.",
    plugin_upgrade_required: "The camera plugin must be upgraded before it can move cameras.",
    unavailable: "Control could not be started. Try again.",
    session_closed: "Control ended. Press again to continue.",
    session_unknown: "Control ended. Press again to continue.",
    superseded: "Control ended because it was started again elsewhere.",
    idle: "Control ended after 15 seconds without use.",
    dead_man: "The camera stopped because the connection was interrupted. Press again.",
    not_ready: "The camera is not ready yet. Try again.",
    rate_limited: "Wait a second before choosing another position.",
    preset_not_found: "That preset no longer exists on the camera.",
    authentication: "The camera refused the stored user name or password.",
    ptz_not_permitted: "The stored camera account may not move this camera.",
    camera_control_queue_enabled: "The camera has its own control queue turned on, which is not supported.",
    connect_failed: "The agent could not reach the camera.",
    timeout: "The camera did not answer in time.",
    too_many_sessions: "The agent is already moving as many cameras as it can."
  }

  @other_reason "The camera did not accept the request."

  attr :ptz, :map, required: true

  def pad(assigns) do
    assigns =
      assign(assigns,
        disabled?: assigns.ptz.unavailable != nil or in_use?(assigns.ptz),
        pan_tilt?: assigns.ptz.capabilities["pan_tilt"] == true,
        zoom?: assigns.ptz.capabilities["zoom"] == true,
        presets?: assigns.ptz.capabilities["presets"] == true,
        directions: @directions
      )

    ~H"""
    <div
      id={"camera-ptz-pad-#{@ptz.camera_source_id}"}
      phx-hook="CameraPtzPad"
      role="group"
      tabindex="0"
      aria-label="Move the camera"
      aria-describedby="camera-ptz-status"
      data-role="camera-ptz-pad"
      data-disabled={to_string(@disabled?)}
      class="flex select-none flex-wrap items-center gap-x-5 gap-y-3 border-t border-sr-line bg-sr-surface px-3 py-2.5 text-xs text-sr-ink"
    >
      <div :if={@pan_tilt?} class="grid touch-none grid-cols-3 gap-1">
        <%= for direction <- @directions do %>
          <.home_button :if={direction == :home} disabled={@disabled?} />
          <.move_button
            :if={direction != :home}
            label={elem(direction, 0)}
            icon={elem(direction, 1)}
            pan={elem(direction, 2)}
            tilt={elem(direction, 3)}
            disabled={@disabled?}
          />
        <% end %>
      </div>

      <div :if={@zoom?} class="flex touch-none flex-col gap-1">
        <.move_button label="Zoom in" icon="hero-plus" zoom={1} disabled={@disabled?} />
        <.move_button label="Zoom out" icon="hero-minus" zoom={-1} disabled={@disabled?} />
      </div>

      <%!-- The browser owns the speed, so a render must not reset it. --%>
      <div :if={@pan_tilt? or @zoom?} id="camera-ptz-speed" phx-update="ignore">
        <label class="flex flex-col gap-1 text-sr-muted">
          Speed
          <input
            type="range"
            min="1"
            max="3"
            step="1"
            value="2"
            data-ptz-speed
            class="w-24 accent-sr-brand"
          />
        </label>
      </div>

      <div class="flex min-w-48 flex-1 flex-col gap-1.5">
        <div class="flex flex-wrap items-center gap-2">
          <p id="camera-ptz-status" role="status" class="font-medium">{status(@ptz)}</p>
          <.ui_button
            :if={@ptz.session}
            id="camera-ptz-release"
            type="button"
            phx-click="ptz_release"
            variant="outline"
            size="xs"
          >
            Release
          </.ui_button>
        </div>
        <p
          :if={@ptz.may_be_moving?}
          id="camera-ptz-may-be-moving"
          role="alert"
          class="font-medium text-amber-600 dark:text-amber-300"
        >
          The camera may still be moving. Its agent keeps trying to stop it.
        </p>
        <p :if={@ptz.notice} id="camera-ptz-notice" role="status" class="text-sr-muted">
          {reason(@ptz.notice)}
        </p>
        <div
          :if={@presets?}
          id="camera-ptz-presets"
          class="flex max-h-24 flex-wrap items-center gap-1.5 overflow-y-auto"
        >
          <.home_button :if={not @pan_tilt?} disabled={@disabled?} />
          <.ui_button
            :if={is_nil(@ptz.session)}
            id="camera-ptz-take"
            type="button"
            phx-click="ptz_take"
            disabled={@disabled?}
            variant="outline"
            size="xs"
          >
            Take control to see presets
          </.ui_button>
          <span :if={@ptz.session && is_nil(@ptz.presets)} class="text-sr-muted">
            Reading presets...
          </span>
          <span :if={@ptz.presets == []} class="text-sr-muted">This camera has no presets.</span>
          <.ui_button
            :for={{preset, index} <- Enum.with_index(@ptz.presets || [])}
            id={"camera-ptz-preset-#{index}"}
            type="button"
            phx-click="ptz_preset"
            phx-value-id={preset.id}
            disabled={@disabled?}
            variant="outline"
            size="xs"
          >
            {preset.name}
          </.ui_button>
        </div>
      </div>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :icon, :string, required: true
  attr :pan, :integer, default: 0
  attr :tilt, :integer, default: 0
  attr :zoom, :integer, default: 0
  attr :disabled, :boolean, required: true

  defp move_button(assigns) do
    ~H"""
    <button
      type="button"
      data-ptz-move
      data-pan={@pan}
      data-tilt={@tilt}
      data-zoom={@zoom}
      aria-label={@label}
      title={@label}
      disabled={@disabled}
      class={button_class()}
    >
      <.icon name={@icon} class="pointer-events-none size-4" />
    </button>
    """
  end

  attr :disabled, :boolean, required: true

  defp home_button(assigns) do
    ~H"""
    <button
      id="camera-ptz-home"
      type="button"
      data-ptz-home
      phx-click="ptz_preset"
      phx-value-id="home"
      aria-label="Home position"
      title="Home position"
      disabled={@disabled}
      class={button_class()}
    >
      <.icon name="hero-home" class="pointer-events-none size-4" />
    </button>
    """
  end

  defp button_class do
    "flex size-9 items-center justify-center rounded-md border border-sr-line bg-sr-canvas text-sr-ink " <>
      "transition-colors hover:border-sr-brand active:bg-sr-brand/20 disabled:cursor-not-allowed disabled:opacity-40"
  end

  defp status(%{unavailable: reason}) when not is_nil(reason), do: reason(reason)
  # Presets arrive when the camera has answered. A press before that moves it only
  # if it is still held by then.
  defp status(%{session: session, presets: nil}) when not is_nil(session), do: "Connecting to the camera..."
  defp status(%{session: session}) when not is_nil(session), do: "You are in control."
  defp status(%{controller: nil}), do: "Hold a button to move the camera."
  defp status(%{controller: %{user_id: id}, user_id: id}), do: "In use by you in another window."
  defp status(%{controller: %{name: name}}) when is_binary(name), do: "In use by #{name}."
  defp status(_ptz), do: "Someone else is moving this camera."

  defp in_use?(%{session: nil, controller: controller}), do: controller != nil
  defp in_use?(_ptz), do: false

  defp reason(reason), do: Map.get(@reasons, reason, @other_reason)
end

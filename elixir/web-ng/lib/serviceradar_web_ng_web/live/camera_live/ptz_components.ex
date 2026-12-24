defmodule ServiceRadarWebNGWeb.CameraLive.PtzComponents do
  @moduledoc """
  The controls that move the live camera, from the `:ptz` state of
  `ServiceRadarWebNGWeb.CameraLive.PtzControl`. The `CameraPtzPad` hook turns
  the stick, the zoom lever and keys into `ptz_move`, `ptz_hold` and `ptz_stop`.
  """
  use ServiceRadarWebNGWeb, :html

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
    session_closed: "Control ended. Move the camera again to continue.",
    session_unknown: "Control ended. Move the camera again to continue.",
    superseded: "Control ended because it was started again elsewhere.",
    idle: "Control ended after 15 seconds without use.",
    dead_man: "The camera stopped because the connection was interrupted. Move it again.",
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
        presets?: assigns.ptz.capabilities["presets"] == true
      )

    ~H"""
    <div
      id={"camera-ptz-pad-#{@ptz.camera_source_id}"}
      phx-hook="CameraPtzPad"
      role="group"
      tabindex="0"
      aria-label="Move the camera"
      aria-describedby="camera-ptz-status camera-ptz-keys"
      data-role="camera-ptz-pad"
      data-disabled={to_string(@disabled?)}
      class="group/ptz flex select-none flex-wrap items-center gap-x-5 gap-y-3 border-t border-sr-line bg-sr-surface px-3 py-2.5 text-xs text-sr-ink"
    >
      <%!-- The browser owns where the knobs are, so a render must not reset them. --%>
      <div
        :if={@pan_tilt? or @zoom?}
        id="camera-ptz-sticks"
        phx-update="ignore"
        class="flex items-center gap-4 group-data-[disabled=true]/ptz:pointer-events-none group-data-[disabled=true]/ptz:opacity-40"
      >
        <div
          :if={@pan_tilt?}
          data-ptz-stick
          title="Drag to move the camera"
          class="relative size-36 cursor-grab touch-none rounded-full border border-sr-line bg-sr-canvas shadow-inner active:cursor-grabbing"
        >
          <span class="pointer-events-none absolute inset-x-3 top-1/2 border-t border-sr-line"></span>
          <span class="pointer-events-none absolute inset-y-3 left-1/2 border-l border-sr-line"></span>
          <span
            data-ptz-knob
            class="absolute inset-0 m-auto size-14 translate-x-[calc(var(--ptz-x,0)*2.75rem)] translate-y-[calc(var(--ptz-y,0)*2.75rem)] rounded-full border-2 border-sr-brand bg-sr-brand/20 shadow-md"
          ></span>
        </div>
        <div
          :if={@zoom?}
          data-ptz-zoom
          title="Drag up to zoom in, down to zoom out"
          class="relative h-36 w-12 cursor-grab touch-none rounded-full border border-sr-line bg-sr-canvas shadow-inner active:cursor-grabbing"
        >
          <.icon
            name="hero-magnifying-glass-plus"
            class="pointer-events-none absolute inset-x-0 top-2 mx-auto size-4 text-sr-muted"
          />
          <.icon
            name="hero-magnifying-glass-minus"
            class="pointer-events-none absolute inset-x-0 bottom-2 mx-auto size-4 text-sr-muted"
          />
          <span
            data-ptz-knob
            class="absolute inset-0 m-auto size-10 translate-y-[calc(var(--ptz-y,0)*3.25rem)] rounded-full border-2 border-sr-brand bg-sr-brand/20 shadow-md"
          ></span>
        </div>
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
        <p :if={not @disabled? and (@pan_tilt? or @zoom?)} id="camera-ptz-keys" class="text-sr-muted">
          <span :if={@pan_tilt?}><.key>W</.key>
          <.key>A</.key>
          <.key>S</.key>
          <.key>D</.key>
          move</span>
          <span :if={@zoom?}><.key>Q</.key>
          <.key>E</.key>
          zoom out and in</span>
          <span><.key>Shift</.key>
          faster</span>
        </p>
        <%!-- The browser writes the name of a connected joystick here. --%>
        <p id="camera-ptz-gamepad" phx-update="ignore" data-ptz-gamepad class="text-sr-muted"></p>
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
          :if={@presets? or @pan_tilt?}
          id="camera-ptz-presets"
          class="flex max-h-24 flex-wrap items-center gap-1.5 overflow-y-auto"
        >
          <.home_button disabled={@disabled?} />
          <.ui_button
            :if={@presets? and is_nil(@ptz.session) and is_nil(@ptz.presets)}
            id="camera-ptz-take"
            data-ptz-take
            type="button"
            phx-click="ptz_take"
            disabled={@disabled?}
            variant="outline"
            size="xs"
          >
            Take control to see presets
          </.ui_button>
          <span :if={@presets? and @ptz.session != nil and is_nil(@ptz.presets)} class="text-sr-muted">
            Reading presets...
          </span>
          <span :if={@presets? and @ptz.presets == []} class="text-sr-muted">This camera has no presets.</span>
          <.ui_button
            :for={{preset, index} <- Enum.with_index(@ptz.presets || [])}
            id={"camera-ptz-preset-#{index}"}
            data-ptz-preset={index}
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

  slot :inner_block, required: true

  defp key(assigns) do
    ~H"""
    <kbd class="rounded border border-sr-line bg-sr-canvas px-1.5 py-0.5 font-sans text-[11px] text-sr-ink">{render_slot(
      @inner_block
    )}</kbd>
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
  # What is held before the session has opened moves the camera only if it is
  # still held by then.
  defp status(%{session: session, ready?: false}) when not is_nil(session), do: "Connecting to the camera..."
  defp status(%{session: session}) when not is_nil(session), do: "You are in control."
  defp status(%{controller: nil}), do: "Nobody is moving this camera."
  defp status(%{controller: %{user_id: id}, user_id: id}), do: "In use by you in another window."
  defp status(%{controller: %{name: name}}) when is_binary(name), do: "In use by #{name}."
  defp status(_ptz), do: "Someone else is moving this camera."

  defp in_use?(%{session: nil, controller: controller}), do: controller != nil
  defp in_use?(_ptz), do: false

  defp reason(reason), do: Map.get(@reasons, reason, @other_reason)
end

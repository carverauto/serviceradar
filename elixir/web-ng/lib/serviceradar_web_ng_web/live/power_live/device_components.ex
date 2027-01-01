defmodule ServiceRadarWebNGWeb.PowerLive.DeviceComponents do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.PowerLive.Data

  attr :edges, :list, required: true
  attr :accounts, :list, required: true
  attr :selected_device_uid, :any, required: true
  attr :inspect_device_form, :any, required: true

  def device_inspector_panel(assigns) do
    ~H"""
    <section
      id="device-power-selector"
      class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-3"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
          Device Power Inspector (Any Monitored UPS / PDU UID)
        </h2>
        <.form
          for={@inspect_device_form}
          id="device-power-inspector-form"
          phx-submit="inspect_device_form"
          class="flex items-center gap-2"
        >
          <input
            type="text"
            name="device_power[uid]"
            value={@selected_device_uid || ""}
            placeholder="ups-1.example.net"
            class="rounded-sr-control border border-sr-line bg-sr-surface px-2.5 py-1 font-mono text-xs text-sr-ink"
          />
          <button
            type="submit"
            class="rounded-sr-control bg-sr-brand px-3 py-1 text-xs font-medium text-white hover:opacity-90"
          >
            Inspect Device
          </button>
        </.form>
      </div>
      <%= if Data.inspectable_device_uids(@edges, @accounts) != [] do %>
        <div class="flex flex-wrap gap-2">
          <%= for uid <- Data.inspectable_device_uids(@edges, @accounts) do %>
            <button
              type="button"
              phx-click="inspect_device"
              phx-value-uid={uid}
              class={[
                "rounded-md border px-2 py-0.5 font-mono text-xs",
                if(@selected_device_uid == uid,
                  do: "border-sr-brand bg-sr-brand/10 text-sr-ink",
                  else: "border-sr-line text-sr-muted hover:border-sr-brand/50"
                )
              ]}
            >
              {uid}
            </button>
          <% end %>
        </div>
      <% end %>
    </section>
    """
  end

  attr :device_uid, :string, required: true
  attr :overview, :map, required: true

  def device_overview_panel(assigns) do
    ~H"""
    <section
      id="device-power-overview"
      class="rounded-lg border border-sr-line bg-sr-surface p-4"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
          3-Phase Device Power Overview &middot;
          <span class="font-mono text-sr-ink">{@device_uid}</span>
        </h2>
        <span class="rounded border border-sr-line px-2 py-0.5 text-xs text-sr-muted">
          Phase imbalance: {@overview.phase_imbalance_pct}%
        </span>
      </div>
      <div class="mt-3 grid grid-cols-1 gap-4 md:grid-cols-3">
        <div id="power-subsystem-input" class="rounded-md border border-sr-line p-3">
          <div class="text-xs font-semibold uppercase text-sr-muted">Input Phases</div>
          <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
            <%= if @overview.input_phases == [] do %>
              <span class="text-sr-muted">No input telemetry</span>
            <% else %>
              <%= for p <- @overview.input_phases do %>
                <div>
                  Phase {p.phase}: {Map.get(p, :voltage_v, "-")} V / {Map.get(p, :current_a, "-")} A
                  <%= if Map.has_key?(p, :power_kw) do %>
                    / {p.power_kw} kW
                  <% end %>
                  <%= if Map.has_key?(p, :apparent_kva) do %>
                    / {p.apparent_kva} kVA
                  <% end %>
                  <%= if Map.has_key?(p, :energy_kwh) do %>
                    / {p.energy_kwh} kWh
                  <% end %>
                  <%= if Map.has_key?(p, :frequency_hz) do %>
                    / {p.frequency_hz} Hz
                  <% end %>
                </div>
              <% end %>
            <% end %>
          </div>
        </div>

        <div id="power-subsystem-rectifier" class="rounded-md border border-sr-line p-3">
          <div class="text-xs font-semibold uppercase text-sr-muted">Rectifier</div>
          <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
            <%= if map_size(@overview.rectifier) == 0 do %>
              <span class="text-sr-muted">No rectifier telemetry</span>
            <% else %>
              <%= for {k, v} <- @overview.rectifier do %>
                <div>{k}: {v}</div>
              <% end %>
            <% end %>
          </div>
        </div>

        <div id="power-subsystem-dc-battery" class="rounded-md border border-sr-line p-3">
          <div class="text-xs font-semibold uppercase text-sr-muted">DC Bus &amp; Battery</div>
          <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
            <%= if map_size(@overview.dc_bus) == 0 and map_size(@overview.battery) == 0 do %>
              <span class="text-sr-muted">No DC bus / battery telemetry</span>
            <% else %>
              <%= for {k, v} <- Map.merge(@overview.dc_bus, @overview.battery) do %>
                <div>{k}: {v}</div>
              <% end %>
            <% end %>
          </div>
        </div>

        <div id="power-subsystem-inverter" class="rounded-md border border-sr-line p-3">
          <div class="text-xs font-semibold uppercase text-sr-muted">Inverter</div>
          <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
            <%= if map_size(@overview.inverter) == 0 do %>
              <span class="text-sr-muted">No inverter telemetry</span>
            <% else %>
              <%= for {k, v} <- @overview.inverter do %>
                <div>{k}: {v}</div>
              <% end %>
            <% end %>
          </div>
        </div>

        <div id="power-subsystem-bypass" class="rounded-md border border-sr-line p-3">
          <div class="text-xs font-semibold uppercase text-sr-muted">Bypass Phases</div>
          <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
            <%= if @overview.bypass_phases == [] do %>
              <span class="text-sr-muted">No bypass telemetry</span>
            <% else %>
              <%= for p <- @overview.bypass_phases do %>
                <div>
                  Phase {p.phase}: {Map.get(p, :voltage_v, "-")} V / {Map.get(p, :current_a, "-")} A
                  <%= if Map.has_key?(p, :power_kw) do %>
                    / {p.power_kw} kW
                  <% end %>
                  <%= if Map.has_key?(p, :apparent_kva) do %>
                    / {p.apparent_kva} kVA
                  <% end %>
                  <%= if Map.has_key?(p, :energy_kwh) do %>
                    / {p.energy_kwh} kWh
                  <% end %>
                </div>
              <% end %>
            <% end %>
          </div>
        </div>

        <div id="power-subsystem-output" class="rounded-md border border-sr-line p-3">
          <div class="text-xs font-semibold uppercase text-sr-muted">Output / PDU Phases</div>
          <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
            <%= if @overview.output_phases == [] do %>
              <span class="text-sr-muted">No output telemetry</span>
            <% else %>
              <%= for p <- @overview.output_phases do %>
                <div>
                  Phase {p.phase}: {Map.get(p, :voltage_v, "-")} V / {Map.get(p, :current_a, "-")} A
                  / {Map.get(p, :power_kw, "-")} kW
                  <%= if Map.has_key?(p, :apparent_kva) do %>
                    / {p.apparent_kva} kVA
                  <% end %>
                  <%= if Map.has_key?(p, :energy_kwh) do %>
                    / {p.energy_kwh} kWh
                  <% end %>
                  <%= if Map.has_key?(p, :load_pct) do %>
                    ({p.load_pct}% load)
                  <% end %>
                </div>
              <% end %>
            <% end %>
          </div>
        </div>
      </div>
    </section>
    """
  end
end

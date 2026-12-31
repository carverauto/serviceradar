defmodule ServiceRadarWebNGWeb.RuntimeFeatureTogglesComponents do
  @moduledoc """
  Shared UI component for rendering CNPG-backed runtime feature toggle cards
  across Settings pages.

  Displays each toggle's effective state, source badge (`Database override` vs
  `Bootstrap default`), deployment availability warning (when unavailable), a
  live enable/disable toggle button, and a reset-to-default action when an
  explicit database override is active.
  """

  use ServiceRadarWebNGWeb, :html

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :description, :string, default: nil
  attr :toggles, :list, required: true
  attr :writable, :boolean, default: true

  def runtime_feature_toggle_card(assigns) do
    ~H"""
    <section
      id={@id}
      class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-4"
    >
      <div>
        <h2 class="text-base font-semibold text-sr-ink">{@title}</h2>
        <p :if={@description} class="mt-0.5 text-sm text-sr-muted">{@description}</p>
      </div>

      <div class="divide-y divide-sr-line/70">
        <div
          :for={toggle <- @toggles}
          id={"runtime-toggle-#{toggle.key}"}
          class="flex flex-col gap-3 py-3 first:pt-0 last:pb-0 sm:flex-row sm:items-center sm:justify-between"
        >
          <div class="min-w-0 space-y-1">
            <div class="flex flex-wrap items-center gap-2">
              <span class="text-sm font-medium text-sr-ink">{toggle.label}</span>
              <.ui_badge
                size="sm"
                variant={if(toggle.effective_enabled, do: "success", else: "neutral")}
              >
                {if toggle.effective_enabled, do: "Enabled", else: "Disabled"}
              </.ui_badge>
              <.ui_badge
                size="sm"
                variant={if(toggle.source == "database", do: "info", else: "ghost")}
              >
                {if toggle.source == "database", do: "Database override", else: "Bootstrap default"}
              </.ui_badge>
              <.ui_badge :if={!toggle.availability.available} size="sm" variant="warning">
                Unavailable
              </.ui_badge>
            </div>
            <p :if={toggle.description} class="text-xs text-sr-muted">{toggle.description}</p>
            <p
              :if={!toggle.availability.available and toggle.availability.reason}
              class="text-xs text-warning"
            >
              {toggle.availability.reason}
            </p>
            <p class="text-[11px] text-sr-muted">
              Default: {if toggle.bootstrap_default, do: "enabled", else: "disabled"}
              <span :if={toggle.source == "database"}>
                &middot; Override: {if toggle.db_override, do: "enabled", else: "disabled"}
              </span>
            </p>
          </div>

          <div :if={@writable} class="flex shrink-0 items-center gap-2">
            <.ui_button
              :if={toggle.source == "database"}
              id={"runtime-toggle-#{toggle.key}-reset"}
              type="button"
              size="xs"
              variant="ghost"
              phx-click="reset_runtime_toggle"
              phx-value-key={toggle.key}
            >
              Reset to default
            </.ui_button>
            <.ui_button
              id={"runtime-toggle-#{toggle.key}-switch"}
              type="button"
              size="xs"
              variant={if(toggle_configured_enabled?(toggle), do: "outline", else: "primary")}
              phx-click="set_runtime_toggle"
              phx-value-key={toggle.key}
              phx-value-enabled={if(toggle_configured_enabled?(toggle), do: "false", else: "true")}
            >
              {if toggle_configured_enabled?(toggle), do: "Disable", else: "Enable"}
            </.ui_button>
          </div>
        </div>
      </div>
    </section>
    """
  end

  defp toggle_configured_enabled?(%{db_override: override}) when is_boolean(override), do: override
  defp toggle_configured_enabled?(%{bootstrap_default: default}), do: default == true
end

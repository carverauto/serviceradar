defmodule ServiceRadarWebNGWeb.Settings.AuthenticationLive.View do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.PasskeyComponents
  alias ServiceRadarWebNGWeb.Settings.AuthenticationLive.MobileSessions
  alias ServiceRadarWebNGWeb.Settings.AuthenticationLive.Panels
  alias ServiceRadarWebNGWeb.Settings.Shell

  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <Shell.settings_chrome
        current_path="/settings/authentication"
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <div>
          <h1 class="text-2xl font-semibold text-sr-ink">Authentication Settings</h1>
          <p class="text-sm text-sr-muted">
            Configure how users authenticate to ServiceRadar.
          </p>
        </div>

        <%= if @loading do %>
          <div class="flex justify-center py-12">
            <.ui_spinner size="lg" />
          </div>
        <% else %>
          <% sso_enabled = Panels.sso_enabled?(@form[:is_enabled].value, @form[:mode].value) %>
          <.form
            for={@form}
            id="authentication-settings-form"
            phx-change="validate"
            phx-submit="save"
            class="space-y-6"
          >
            <.ui_panel>
              <:header>
                <div class="flex items-center justify-between w-full">
                  <div>
                    <div class="text-sm font-semibold">Status</div>
                    <p class="text-xs text-sr-muted">
                      Enable or disable SSO authentication.
                    </p>
                  </div>
                  <label class="flex cursor-pointer items-center gap-2 gap-2">
                    <span class="text-sm font-medium text-sr-ink">Enabled</span>
                    <input
                      type="hidden"
                      name="settings[is_enabled]"
                      value="false"
                      disabled={password_only_mode?(@form[:mode].value)}
                    />
                    <input
                      type="checkbox"
                      name="settings[is_enabled]"
                      value="true"
                      checked={sso_enabled}
                      disabled={password_only_mode?(@form[:mode].value)}
                      class={ui_toggle_class()}
                    />
                  </label>
                </div>
              </:header>

              <%= if sso_enabled do %>
                <div
                  id="authentication-status"
                  class={ui_alert_class("success")}
                  data-auth-mode={@form[:mode].value}
                  data-sso-enabled="true"
                >
                  <svg
                    xmlns="http://www.w3.org/2000/svg"
                    class="stroke-current shrink-0 h-6 w-6"
                    fill="none"
                    viewBox="0 0 24 24"
                  >
                    <path
                      stroke-linecap="round"
                      stroke-linejoin="round"
                      stroke-width="2"
                      d="M9 12l2 2 4-4m6 2a9 9 0 11-18 0 9 9 0 0118 0z"
                    />
                  </svg>
                  <span>SSO authentication is enabled.</span>
                </div>
              <% else %>
                <div
                  id="authentication-status"
                  class={ui_alert_class("info")}
                  data-auth-mode={@form[:mode].value}
                  data-sso-enabled="false"
                >
                  <svg
                    xmlns="http://www.w3.org/2000/svg"
                    fill="none"
                    viewBox="0 0 24 24"
                    class="stroke-info shrink-0 w-6 h-6"
                  >
                    <path
                      stroke-linecap="round"
                      stroke-linejoin="round"
                      stroke-width="2"
                      d="M13 16h-1v-4h-1m1-4h.01M21 12a9 9 0 11-18 0 9 9 0 0118 0z"
                    >
                    </path>
                  </svg>
                  <span>
                    <%= if password_only_mode?(@form[:mode].value) do %>
                      Password authentication is active. SSO is not configured.
                    <% else %>
                      SSO is disabled. Users will authenticate with password only.
                    <% end %>
                  </span>
                </div>
              <% end %>
            </.ui_panel>

            <.ui_panel>
              <:header>
                <div>
                  <div class="text-sm font-semibold">Authentication Mode</div>
                  <p class="text-xs text-sr-muted">
                    Select how users should authenticate.
                  </p>
                </div>
              </:header>

              <div class="space-y-3">
                <%= for {label, value, description} <- @modes do %>
                  <label class={"flex items-start gap-3 p-4 border rounded-lg cursor-pointer transition-colors #{if to_string(@form[:mode].value) == to_string(value), do: "border-sr-brand bg-sr-brand/5", else: "border-sr-line hover:border-sr-brand/50"}"}>
                    <input
                      type="radio"
                      name="settings[mode]"
                      value={value}
                      checked={to_string(@form[:mode].value) == to_string(value)}
                      class="radio radio-primary mt-1"
                    />
                    <div>
                      <div class="font-medium">{label}</div>
                      <div class="text-sm text-sr-muted">{description}</div>
                    </div>
                  </label>
                <% end %>
              </div>
            </.ui_panel>

            <%= if to_string(@form[:mode].value) == "active_sso" do %>
              <Panels.oidc_config_panel
                form={@form}
                idp_preset={@idp_preset}
                pkce_modes={@pkce_modes}
              />

              <.ui_panel>
                <:header>
                  <div>
                    <div class="text-sm font-semibold">Local Password Login</div>
                    <p class="text-xs text-sr-muted">
                      Who may sign in with a password while SSO is enforced.
                    </p>
                  </div>
                </:header>

                <div class={ui_alert_class("info")}>
                  <svg
                    xmlns="http://www.w3.org/2000/svg"
                    fill="none"
                    viewBox="0 0 24 24"
                    class="stroke-info shrink-0 w-6 h-6"
                  >
                    <path
                      stroke-linecap="round"
                      stroke-linejoin="round"
                      stroke-width="2"
                      d="M13 16h-1v-4h-1m1-4h.01M21 12a9 9 0 11-18 0 9 9 0 0118 0z"
                    >
                    </path>
                  </svg>
                  <div class="text-sm">
                    Password login is now controlled <span class="font-medium">per account</span>,
                    enforced on the server. Regular accounts are SSO-only; enable
                    <span class="font-medium">Local password login</span>
                    on an account in
                    <.link navigate={~p"/settings/auth/users"} class="text-sr-brand hover:underline">
                      Users
                    </.link>
                    to let it keep password access. The
                    <code class="bg-sr-control px-1 rounded">
                      SERVICERADAR_AUTH_FORCE_LOCAL_LOGIN
                    </code>
                    environment switch is the break-glass recovery path.
                  </div>
                </div>
              </.ui_panel>

              <.ui_panel>
                <:header>
                  <div class="flex items-center justify-between w-full">
                    <div>
                      <div class="text-sm font-semibold">Auto-provision Accounts (JIT)</div>
                      <p class="text-xs text-sr-muted">
                        Auto-create a local account on first SSO login when none exists.
                      </p>
                    </div>
                    <label class="flex cursor-pointer items-center gap-2 gap-2">
                      <span class="text-sm font-medium text-sr-ink">Enabled</span>
                      <input
                        type="checkbox"
                        name="settings[sso_auto_provision]"
                        value="true"
                        checked={@form[:sso_auto_provision].value}
                        class={ui_toggle_class(class: "toggle-warning")}
                      />
                    </label>
                  </div>
                </:header>

                <%= if @form[:sso_auto_provision].value do %>
                  <div class={ui_alert_class("warning")}>
                    <svg
                      xmlns="http://www.w3.org/2000/svg"
                      fill="none"
                      viewBox="0 0 24 24"
                      class="stroke-current shrink-0 w-6 h-6"
                    >
                      <path
                        stroke-linecap="round"
                        stroke-linejoin="round"
                        stroke-width="2"
                        d="M12 9v2m0 4h.01m-6.938 4h13.856c1.54 0 2.502-1.667 1.732-3L13.732 4c-.77-1.333-2.694-1.333-3.464 0L3.34 16c-.77 1.333.192 3 1.732 3z"
                      />
                    </svg>
                    <span>
                      Any user who authenticates via your IdP will have a local account
                      created automatically on first login. They receive the default role
                      from
                      <.link
                        navigate={~p"/settings/auth/authorization"}
                        class="text-sr-brand hover:underline"
                      >
                        Authorization
                      </.link>
                      unless a mapping grants more. Only enable this if every IdP identity
                      that can sign in should be granted access.
                    </span>
                  </div>
                <% else %>
                  <div class={ui_alert_class("info")}>
                    <svg
                      xmlns="http://www.w3.org/2000/svg"
                      fill="none"
                      viewBox="0 0 24 24"
                      class="stroke-info shrink-0 w-6 h-6"
                    >
                      <path
                        stroke-linecap="round"
                        stroke-linejoin="round"
                        stroke-width="2"
                        d="M13 16h-1v-4h-1m1-4h.01M21 12a9 9 0 11-18 0 9 9 0 0118 0z"
                      >
                      </path>
                    </svg>
                    <span>
                      SSO identities without a pre-existing local account are denied login.
                      Provision accounts ahead of time in <.link
                        navigate={~p"/settings/auth/users"}
                        class="text-sr-brand hover:underline"
                      >Users</.link>.
                    </span>
                  </div>
                <% end %>
              </.ui_panel>
            <% end %>

            <%= if to_string(@form[:mode].value) == "passive_proxy" do %>
              <Panels.proxy_config_panel form={@form} />
            <% end %>

            <Panels.claim_mappings_panel form={@form} />

            <MobileSessions.mobile_sessions_panel form={@form} />

            <div class="flex justify-end gap-3">
              <.ui_button type="button" phx-click="reset" size="sm" variant="ghost">
                Reset
              </.ui_button>
              <.ui_button type="submit" phx-disable-with="Saving..." size="sm" variant="primary">
                Save Configuration
              </.ui_button>
            </div>
          </.form>
          <PasskeyComponents.policy />
        <% end %>
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  defp password_only_mode?(mode), do: not Panels.sso_enabled?(true, mode)
end

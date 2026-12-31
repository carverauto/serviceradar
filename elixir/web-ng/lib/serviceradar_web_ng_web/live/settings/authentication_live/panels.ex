defmodule ServiceRadarWebNGWeb.Settings.AuthenticationLive.Panels do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  def oidc_config_panel(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">OIDC Configuration</div>
          <p class="text-xs text-sr-muted">
            Configure your OpenID Connect identity provider.
          </p>
        </div>
      </:header>

      <div class="space-y-4">
        <div class="flex flex-col gap-1.5">
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">Identity Provider Preset</span>
          </label>
          <div class="flex flex-wrap gap-1">
            <.ui_button
              type="button"
              phx-click="apply_idp_preset"
              phx-value-preset="generic"
              size="sm"
              variant={if(@idp_preset == "generic", do: "primary", else: "outline")}
              active={@idp_preset == "generic"}
            >
              Generic OIDC
            </.ui_button>
            <.ui_button
              type="button"
              phx-click="apply_idp_preset"
              phx-value-preset="entra"
              size="sm"
              variant={if(@idp_preset == "entra", do: "primary", else: "outline")}
              active={@idp_preset == "entra"}
            >
              Microsoft Entra ID
            </.ui_button>
            <.ui_button
              type="button"
              phx-click="apply_idp_preset"
              phx-value-preset="authentik"
              size="sm"
              variant={if(@idp_preset == "authentik", do: "primary", else: "outline")}
              active={@idp_preset == "authentik"}
            >
              Authentik
            </.ui_button>
          </div>
          <label class="flex items-center justify-between gap-2">
            <span class="text-xs text-sr-muted">
              Prefills scopes and claim mappings for a known IdP. Does not submit the form — review and save.
            </span>
          </label>
        </div>

        <div class="flex flex-col gap-1.5">
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">Discovery URL</span>
          </label>
          <input
            type="url"
            name="settings[oidc_discovery_url]"
            value={@form[:oidc_discovery_url].value}
            class={ui_field_class(class: "w-full")}
            placeholder="https://login.example.com/.well-known/openid-configuration"
          />
          <label class="flex items-center justify-between gap-2">
            <span class="text-xs text-sr-muted">The OpenID Connect discovery endpoint URL</span>
          </label>
          <%= if @idp_preset == "entra" do %>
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
              <div class="text-xs">
                <div class="font-medium">
                  Microsoft Entra ID requires a tenant-pinned Discovery URL.
                </div>
                <div class="mt-1">
                  Use
                  <code class="bg-sr-control px-1 rounded">
                    https://login.microsoftonline.com/{"{tenant-id}"}/v2.0/.well-known/openid-configuration
                  </code>
                  (replace <code class="bg-sr-control px-1 rounded">{"{tenant-id}"}</code>
                  with your directory/tenant ID). The
                  <code class="bg-sr-control px-1 rounded">/common</code>
                  endpoint accepts any tenant and should not be used.
                </div>
              </div>
            </div>
          <% end %>
        </div>

        <div class="grid grid-cols-2 gap-4">
          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Client ID</span>
            </label>
            <input
              type="text"
              name="settings[oidc_client_id]"
              value={@form[:oidc_client_id].value}
              class={ui_field_class(class: "w-full")}
              placeholder="your-client-id"
            />
          </div>

          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Client Secret</span>
            </label>
            <input
              type="password"
              name="settings[oidc_client_secret]"
              value={@form[:oidc_client_secret].value}
              class={ui_field_class(class: "w-full")}
              placeholder="••••••••"
            />
            <label class="flex items-center justify-between gap-2">
              <span class="text-xs text-sr-muted">Leave blank to keep existing secret</span>
            </label>
          </div>
        </div>

        <div class="flex flex-col gap-1.5">
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">Scopes</span>
          </label>
          <input
            type="text"
            name="settings[oidc_scopes]"
            value={@form[:oidc_scopes].value}
            class={ui_field_class(class: "w-full")}
            placeholder="openid profile email offline_access"
          />
          <label class="flex items-center justify-between gap-2">
            <span class="text-xs text-sr-muted">
              Space-separated list of OAuth scopes. Include
              <code class="font-mono">offline_access</code>
              so ServiceRadar can check that the account is still allowed when a phone
              or MCP client renews its sign-in.
            </span>
          </label>
        </div>

        <fieldset class="fieldset">
          <legend class="fieldset-legend text-sm font-medium text-sr-ink">PKCE (S256)</legend>
          <p class="label text-xs text-sr-muted mb-2">
            Proof Key for Code Exchange on the ServiceRadar login client. This is
            not MCP OAuth PKCE (<code class="font-mono">/oauth/authorize</code>).
            The client secret is always sent. <code class="font-mono">plain</code> is never used.
          </p>
          <div class="flex flex-col gap-2">
            <%= for {label, value, help} <- @pkce_modes do %>
              <label class={"flex items-start gap-3 p-3 border rounded-lg cursor-pointer transition-colors #{if to_string(@form[:oidc_pkce_mode].value || :auto) == to_string(value), do: "border-sr-brand bg-sr-brand/5", else: "border-sr-line hover:border-sr-brand/50"}"}>
                <input
                  type="radio"
                  name="settings[oidc_pkce_mode]"
                  value={value}
                  checked={to_string(@form[:oidc_pkce_mode].value || :auto) == to_string(value)}
                  class="radio radio-primary mt-0.5"
                />
                <span>
                  <span class="text-sm font-medium text-sr-ink">{label}</span>
                  <span class="block text-xs text-sr-muted mt-0.5">{help}</span>
                </span>
              </label>
            <% end %>
          </div>
        </fieldset>

        <div class={ui_alert_class("info")}>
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
              d="M13 16h-1v-4h-1m1-4h.01M21 12a9 9 0 11-18 0 9 9 0 0118 0z"
            >
            </path>
          </svg>
          <div>
            <div class="font-medium">Redirect URI</div>
            <code class="text-xs">{ServiceRadarWebNGWeb.Endpoint.url()}/auth/oidc/callback</code>
            <div class="text-xs mt-1">Add this to your IdP's allowed redirect URIs.</div>
          </div>
        </div>

        <div class="flex items-center gap-3">
          <.ui_button
            type="button"
            phx-click="test_oidc"
            disabled={!@form[:oidc_discovery_url].value || @form[:oidc_discovery_url].value == ""}
            size="sm"
            variant="outline"
          >
            <svg
              xmlns="http://www.w3.org/2000/svg"
              class="h-4 w-4"
              fill="none"
              viewBox="0 0 24 24"
              stroke="currentColor"
            >
              <path
                stroke-linecap="round"
                stroke-linejoin="round"
                stroke-width="2"
                d="M9 12l2 2 4-4m6 2a9 9 0 11-18 0 9 9 0 0118 0z"
              />
            </svg>
            Test Configuration
          </.ui_button>
          <span class="text-xs text-sr-muted">Verify the discovery URL is accessible</span>
        </div>
      </div>
    </.ui_panel>
    """
  end

  def proxy_config_panel(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">Gateway/Proxy JWT Configuration</div>
          <p class="text-xs text-sr-muted">
            Configure JWT validation for API gateway authentication.
          </p>
        </div>
      </:header>

      <div class="space-y-4">
        <div class="flex flex-col gap-1.5">
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">JWT Header Name</span>
          </label>
          <input
            type="text"
            name="settings[jwt_header_name]"
            value={@form[:jwt_header_name].value || "Authorization"}
            class={ui_field_class(class: "w-full")}
            placeholder="Authorization"
          />
          <label class="flex items-center justify-between gap-2">
            <span class="text-xs text-sr-muted">
              The HTTP header containing the JWT (default: Authorization)
            </span>
          </label>
        </div>

        <div class="flex flex-col gap-1.5">
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">JWKS URL</span>
          </label>
          <input
            type="url"
            name="settings[jwt_jwks_url]"
            value={@form[:jwt_jwks_url].value}
            class={ui_field_class(class: "w-full")}
            placeholder="https://gateway.example.com/.well-known/jwks.json"
          />
          <label class="flex items-center justify-between gap-2">
            <span class="text-xs text-sr-muted">
              URL to fetch JSON Web Key Set for signature verification
            </span>
          </label>
        </div>

        <div class="sr-ui-divider text-xs text-sr-muted">OR</div>

        <div class="flex flex-col gap-1.5">
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">Public Key (PEM)</span>
          </label>
          <textarea
            name="settings[jwt_public_key_pem]"
            class={ui_field_class(mono: true, class: "w-full h-32 py-2.5 text-xs")}
            placeholder="-----BEGIN PUBLIC KEY-----&#10;...&#10;-----END PUBLIC KEY-----"
          ><%= @form[:jwt_public_key_pem].value %></textarea>
          <label class="flex items-center justify-between gap-2">
            <span class="text-xs text-sr-muted">
              Alternative to JWKS: paste the public key directly
            </span>
          </label>
        </div>

        <div class="grid grid-cols-2 gap-4">
          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Expected Issuer</span>
            </label>
            <input
              type="text"
              name="settings[jwt_issuer]"
              value={@form[:jwt_issuer].value}
              class={ui_field_class(class: "w-full")}
              placeholder="https://gateway.example.com"
            />
          </div>

          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Expected Audience</span>
            </label>
            <input
              type="text"
              name="settings[jwt_audience]"
              value={@form[:jwt_audience].value}
              class={ui_field_class(class: "w-full")}
              placeholder="serviceradar-api"
            />
          </div>
        </div>
      </div>
    </.ui_panel>
    """
  end

  def claim_mappings_panel(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">Claim Mappings</div>
          <p class="text-xs text-sr-muted">
            Map OIDC or JWT claims to user attributes.
          </p>
        </div>
      </:header>

      <div class="space-y-4">
        <div class="grid grid-cols-3 gap-4">
          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Email Claim</span>
            </label>
            <input
              type="text"
              name="settings[claim_email]"
              value={get_claim_mapping(@form, "email", "email")}
              class={ui_field_class(class: "w-full")}
              placeholder="email"
            />
          </div>

          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Name Claim</span>
            </label>
            <input
              type="text"
              name="settings[claim_name]"
              value={get_claim_mapping(@form, "name", "name")}
              class={ui_field_class(class: "w-full")}
              placeholder="name"
            />
          </div>

          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Subject Claim</span>
            </label>
            <input
              type="text"
              name="settings[claim_sub]"
              value={get_claim_mapping(@form, "sub", "sub")}
              class={ui_field_class(class: "w-full")}
              placeholder="sub"
            />
          </div>
        </div>

        <label class="flex items-center justify-between gap-2">
          <span class="text-xs text-sr-muted">
            Use dot notation for nested claims (e.g., "user.email")
          </span>
        </label>
      </div>
    </.ui_panel>
    """
  end

  defp get_claim_mapping(form, key, default) do
    mappings = form[:claim_mappings].value || %{}
    Map.get(mappings, key, default)
  end

  def sso_enabled?(enabled, mode)
      when enabled in [true, "true"] and mode in [:active_sso, "active_sso", :passive_proxy, "passive_proxy"], do: true

  def sso_enabled?(_enabled, _mode), do: false
end

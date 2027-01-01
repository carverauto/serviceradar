defmodule ServiceRadarWebNGWeb.NcmLive.CredentialComponents do
  @moduledoc """
  Pure Tailwind v4 components for the Device Configs tab's effective NCM
  credential rule summary, access test action, and device-specific override
  form.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.CoreComponents, only: [icon: 1, input: 1]

  attr :device_uid, :string, required: true
  attr :effective_credential, :any, default: nil
  attr :can_run_diag, :boolean, required: true
  attr :can_manage_credentials, :boolean, required: true
  attr :show_override_form, :boolean, required: true
  attr :override_form, :any, required: true

  def effective_credential_panel(assigns) do
    ~H"""
    <section
      id="ncm-effective-credential-panel"
      class="rounded-sr-panel border border-sr-line bg-sr-surface p-4"
    >
      <div class="flex flex-wrap items-start justify-between gap-4">
        <div class="space-y-1">
          <h2 class="text-sm font-semibold text-sr-ink">Effective Credential Rule</h2>
          <%= case @effective_credential do %>
            <% %{effective_rule: %{} = rule, fallback_rules: fallbacks} -> %>
              <div class="flex flex-wrap items-center gap-2 text-xs text-sr-muted">
                <span class="font-medium text-sr-ink">{rule["name"]}</span>
                <span class={[
                  "rounded-sr-control border px-2 py-0.5 text-[11px] font-medium",
                  if(rule["specificity"] == "device_override",
                    do: "border-sr-brand/40 bg-sr-brand/10 text-sr-brand",
                    else: "border-sr-line bg-sr-canvas text-sr-muted"
                  )
                ]}>
                  {if(rule["specificity"] == "device_override",
                    do: "Device Override",
                    else: "Scope: #{rule["scope_type"]}"
                  )}
                </span>
                <span>{rule["auth_method"]}</span>
                <span>purpose: {rule["purpose"]}</span>
                <span>port {rule["port"]}</span>
                <%= if is_boolean(rule["has_enable_password"]) do %>
                  <span>
                    enable password: {if(rule["has_enable_password"], do: "configured", else: "none")}
                  </span>
                <% end %>
                <span>fallbacks: {length(fallbacks)}</span>
              </div>
            <% %{effective_rule: nil} -> %>
              <p class="text-xs text-amber-700">
                No matching NCM credential rule found for {@device_uid}.
              </p>
            <% {:error, _reason} -> %>
              <p id="ncm-effective-credential-error" class="text-xs text-red-700">
                Effective credential rule unavailable for {@device_uid}.
              </p>
            <% _ -> %>
              <p class="text-xs text-sr-muted">Loading effective credential rule...</p>
          <% end %>
        </div>

        <div class="flex flex-wrap items-center gap-2">
          <%= if @can_run_diag do %>
            <button
              id="ncm-test-access"
              type="button"
              phx-click="test_access"
              phx-value-device_uid={@device_uid}
              class="inline-flex items-center gap-1.5 rounded-sr-control border border-sr-line bg-sr-canvas px-3 py-1.5 text-xs font-medium text-sr-ink hover:bg-sr-surface"
            >
              <.icon name="hero-signal" class="h-3.5 w-3.5" /> Test Access
            </button>
          <% end %>
          <%= if @can_manage_credentials do %>
            <button
              id="ncm-toggle-credential-override"
              type="button"
              phx-click="toggle_credential_override"
              class="inline-flex items-center gap-1.5 rounded-sr-control bg-sr-brand px-3 py-1.5 text-xs font-medium text-white shadow-sr-button hover:opacity-90"
            >
              <.icon name="hero-key" class="h-3.5 w-3.5" /> Add Device-Specific Override
            </button>
          <% end %>
        </div>
      </div>

      <%= if @can_manage_credentials and @show_override_form do %>
        <.form
          for={@override_form}
          id="ncm-credential-override-form"
          phx-submit="save_credential_override"
          class="mt-4 grid gap-3 border-t border-sr-line pt-4 sm:grid-cols-2 lg:grid-cols-3"
        >
          <.input
            field={@override_form[:name]}
            type="text"
            label="Rule Name"
            placeholder={"ncm-override-#{@device_uid}"}
          />
          <.input
            field={@override_form[:purpose]}
            type="select"
            label="Purpose"
            options={[
              {"Backup & Diagnostics (ncm_backup)", "ncm_backup"},
              {"Config & Scripts (ncm_config)", "ncm_config"}
            ]}
          />
          <.input
            field={@override_form[:auth_method]}
            type="select"
            label="Auth Method"
            options={[
              {"Username & password", "username_password"},
              {"SSH private key", "ssh_private_key"}
            ]}
          />
          <.input field={@override_form[:username]} type="text" label="Username" />
          <.input
            field={@override_form[:password]}
            type="password"
            label="Password (username_password)"
          />
          <.input
            field={@override_form[:enable_password]}
            type="password"
            label="Enable Password (optional)"
          />
          <.input
            field={@override_form[:private_key]}
            type="textarea"
            label="SSH Private Key PEM (ssh_private_key)"
          />
          <.input field={@override_form[:port]} type="number" label="SSH Port" />
          <.input
            field={@override_form[:ssh_host_key_policy]}
            type="select"
            label="Host Key Policy"
            options={[
              {"Known Hosts", "known_hosts"},
              {"Trust On First Use", "trust_on_first_use"},
              {"Skip Verify", "skip_verify"}
            ]}
          />
          <div class="flex items-end gap-2 sm:col-span-2 lg:col-span-3">
            <button
              type="submit"
              class="rounded-sr-control bg-sr-brand px-4 py-2 text-xs font-medium text-white shadow-sr-button hover:opacity-90"
            >
              Save Device Override
            </button>
            <button
              type="button"
              phx-click="toggle_credential_override"
              class="rounded-sr-control border border-sr-line bg-sr-canvas px-4 py-2 text-xs font-medium text-sr-ink hover:bg-sr-surface"
            >
              Cancel
            </button>
          </div>
        </.form>
      <% end %>
    </section>
    """
  end
end

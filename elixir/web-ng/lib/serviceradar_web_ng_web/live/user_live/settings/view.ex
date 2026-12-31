defmodule ServiceRadarWebNGWeb.UserLive.Settings.View do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Identity.RoleMappingSupport
  alias ServiceRadarWebNGWeb.PasskeyComponents
  alias ServiceRadarWebNGWeb.Settings.Shell

  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path="/settings/profile"
      page_title="Settings"
    >
      <Shell.settings_chrome
        current_path="/settings/profile"
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <div class="mx-auto w-full max-w-4xl p-6 space-y-6">
          <div>
            <h1 class="text-2xl font-semibold text-sr-ink">Account Settings</h1>
            <p class="text-sm text-sr-muted">
              Manage your login email and account profile settings.
            </p>
          </div>

          <%= if @idp_managed_identity do %>
            <.ui_panel>
              <:header>
                <div>
                  <div class="text-sm font-semibold">Email</div>
                  <p class="text-xs text-sr-muted">
                    This address is managed by your identity provider and cannot
                    be changed in ServiceRadar.
                  </p>
                </div>
              </:header>

              <p class="text-sm font-mono text-sr-ink">{@current_email}</p>
            </.ui_panel>

            <.ui_panel>
              <:header>
                <div>
                  <div class="text-sm font-semibold">Password</div>
                  <p class="text-xs text-sr-muted">
                    Password for this account is managed by your identity provider.
                  </p>
                </div>
              </:header>

              <p class="text-sm text-sr-muted">
                Sign in through SSO to change it there. ServiceRadar will not
                accept a password change for an identity-provider account.
              </p>
            </.ui_panel>
          <% else %>
            <.ui_panel>
              <:header>
                <div>
                  <div class="text-sm font-semibold">Email</div>
                  <p class="text-xs text-sr-muted">
                    Update the email used to sign in to ServiceRadar.
                  </p>
                </div>
              </:header>

              <.form
                for={@email_form}
                id="email_form"
                phx-submit="update_email"
                phx-change="validate_email"
              >
                <.input
                  field={@email_form[:email]}
                  type="email"
                  label="Email"
                  autocomplete="username"
                  required
                />
                <%= if has_password?(@current_scope.user) do %>
                  <.input
                    field={@email_form[:current_password]}
                    id="email_current_password"
                    type="password"
                    label="Current password"
                    autocomplete="current-password"
                    required
                  />
                <% end %>
                <.button variant="primary" phx-disable-with="Changing...">Change Email</.button>
              </.form>
            </.ui_panel>
          <% end %>

          <.ui_panel>
            <:header>
              <div>
                <div class="text-sm font-semibold">Access</div>
                <p class="text-xs text-sr-muted">
                  Your current role and how you signed in.
                </p>
              </div>
            </:header>

            <dl class="space-y-2 text-sm">
              <div class="flex gap-2">
                <dt class="w-32 shrink-0 text-sr-muted">Role</dt>
                <dd class="text-sr-ink">{format_role(@current_scope.user.role)}</dd>
              </div>
              <%= if @current_scope.user.role_profile_source == :idp and
                     not is_nil(@current_scope.user.role_profile_id) do %>
                <div class="flex gap-2">
                  <dt class="w-32 shrink-0 text-sr-muted">Assigned by</dt>
                  <dd class="text-sr-ink">Role profile assigned by identity provider</dd>
                </div>
              <% end %>
              <%= if auth_label = format_auth_method(@current_scope.user.last_auth_method) do %>
                <div class="flex gap-2">
                  <dt class="w-32 shrink-0 text-sr-muted">Signed in with</dt>
                  <dd class="text-sr-ink">{auth_label}</dd>
                </div>
              <% end %>
            </dl>

            <div
              :if={@sso_session?}
              id="sso-sign-in"
              class="mt-4 space-y-3 border-t border-sr-line pt-4"
            >
              <div>
                <div class="text-sm font-semibold">SSO sign-in</div>
                <p class="text-xs text-sr-muted">
                  Your sign-in identity and the role mappings it matched.
                  Role changes apply at your next sign-in.
                </p>
              </div>

              <p :if={is_nil(@sso_diagnosis)} class="text-xs text-sr-muted">Loading…</p>

              <%= if @sso_diagnosis do %>
                <dl class="space-y-2 text-sm">
                  <div
                    :for={{key, value} <- profile_identity(@sso_diagnosis.identity)}
                    class="flex gap-2"
                  >
                    <dt class="w-32 shrink-0 text-sr-muted"><code>{key}</code></dt>
                    <dd class="break-all text-sr-ink">{value}</dd>
                  </div>
                  <div
                    :for={{key, values} <- @sso_diagnosis.role_claims}
                    data-role-claim={key}
                    class="flex gap-2"
                  >
                    <dt class="w-32 shrink-0 text-sr-muted"><code>{key}</code></dt>
                    <dd class="text-sr-ink">{format_role_claim_count(values)}</dd>
                  </div>
                  <div
                    :if={@sso_diagnosis.role_claims == []}
                    class="flex gap-2"
                    id="sso-no-role-claims"
                  >
                    <dt class="w-32 shrink-0 text-sr-muted">Groups / roles</dt>
                    <dd class="text-sr-ink">None in this token</dd>
                  </div>
                </dl>

                <p
                  :if={@sso_diagnosis.groups_overage?}
                  id="sso-groups-overage"
                  class="text-xs text-warning"
                >
                  Your identity provider left the groups claim out because you are in too many groups,
                  so group mappings cannot match. Use app roles or a narrower groups claim.
                </p>

                <div id="sso-role-mappings" class="text-sm">
                  <div class="text-sr-muted">Role mappings</div>
                  <p
                    :if={@sso_diagnosis.resolution.matched == []}
                    id="sso-no-mapping"
                    class="text-sr-ink"
                  >
                    No mapping matched — the mappings grant only the default role
                    ({format_role(@sso_diagnosis.resolution.role)}).
                    <span :if={@sso_diagnosis.mapping_count > 0} class="text-sr-muted">
                      {@sso_diagnosis.mapping_count} configured.
                    </span>
                  </p>
                  <ul :if={@sso_diagnosis.resolution.matched != []} class="mt-1 space-y-1">
                    <li :for={mapping <- @sso_diagnosis.resolution.matched} class="text-sr-ink">
                      <code>{RoleMappingSupport.get_key(mapping, "source")}</code>
                      = <code>{RoleMappingSupport.get_key(mapping, "value")}</code>
                      → {mapping_grant(mapping, @sso_grant_labels)}
                    </li>
                  </ul>
                  <%= if note = role_outcome_note(@current_scope.user.role, @sso_diagnosis.resolution.role) do %>
                    <p id="sso-role-outcome" class="mt-1 text-sr-muted">{note}</p>
                  <% end %>
                </div>
              <% end %>
            </div>
          </.ui_panel>

          <.ui_panel>
            <:header>
              <div>
                <div class="text-sm font-semibold">Timezone</div>
                <p class="text-xs text-sr-muted">
                  Choose the timezone used to display timestamps in ServiceRadar.
                </p>
              </div>
            </:header>

            <p :if={@timezone_catalog_warning} class="mb-3 text-sm text-amber-700" role="status">
              {@timezone_catalog_warning}
            </p>

            <.form
              for={@timezone_form}
              id="timezone_form"
              phx-submit="update_timezone"
            >
              <div class="relative mb-3">
                <.input
                  field={@timezone_form[:timezone]}
                  id="user_timezone"
                  type="text"
                  label="Display timezone"
                  phx-hook="TimezoneSelect"
                  data-options-id="timezone_catalog"
                  data-current-timezone={@current_scope.user.timezone}
                  autocomplete="off"
                  role="combobox"
                  aria-autocomplete="list"
                  aria-controls="timezone_catalog"
                  aria-expanded="false"
                  aria-haspopup="listbox"
                  placeholder="Search, e.g. America/Chicago"
                  wrapper_class="grid gap-1.5"
                  required
                />
                <ul
                  id="timezone_catalog"
                  role="listbox"
                  aria-label="Timezones"
                  class="sr-ui-dropdown-menu absolute left-0 right-0 top-full z-[var(--sr-z-menu)] mt-1.5 hidden max-h-64 w-full overflow-y-auto rounded-sr-surface border border-sr-line bg-sr-raised p-1.5 shadow-sr-raised"
                >
                  <li :for={zone <- @timezone_catalog}>
                    <button
                      type="button"
                      role="option"
                      id={"timezone-option-#{String.replace(zone, "/", "-")}"}
                      tabindex="-1"
                      data-timezone={zone}
                      aria-selected="false"
                      class="flex w-full items-center rounded-sr-control px-3 py-2 text-left text-sm text-sr-ink outline-none hover:bg-sr-subtle"
                    >
                      {zone}
                    </button>
                  </li>
                  <li
                    data-timezone-empty
                    class="hidden px-3 py-2 text-sm text-sr-muted"
                    hidden
                  >
                    No matching timezones.
                  </li>
                </ul>
              </div>
              <.button variant="primary" phx-disable-with="Saving...">Save Timezone</.button>
            </.form>

            <div class="mt-4 text-sm text-sr-muted">
              Preview:
              <.user_time
                id="timezone-preview"
                value={@timezone_preview_at}
                timezone={@current_scope.user.timezone}
                style={:full}
              />
            </div>
          </.ui_panel>

          <.ui_panel>
            <:header>
              <div>
                <div class="text-sm font-semibold">Default homepage</div>
                <p class="text-xs text-sr-muted">
                  Where you land after signing in. Inherit uses your user group's homepage, or the deployment default.
                </p>
              </div>
            </:header>

            <.form for={@homepage_form} id="homepage_form" phx-submit="update_homepage">
              <.input
                field={@homepage_form[:choice]}
                id="user_homepage"
                type="select"
                label="Homepage"
                options={@homepage_options}
              />
              <.button variant="primary" phx-disable-with="Saving...">Save Homepage</.button>
            </.form>
          </.ui_panel>

          <PasskeyComponents.profile timezone={@current_scope.user.timezone} />

          <%= if not @idp_managed_identity and @can_change_password and has_password?(@current_scope.user) do %>
            <.ui_panel>
              <:header>
                <div>
                  <div class="text-sm font-semibold">Password</div>
                  <p class="text-xs text-sr-muted">
                    Changing your password removes all your passkeys.
                  </p>
                </div>
              </:header>

              <.form
                for={@password_form}
                id="password_form"
                action={~p"/users/update-password"}
                method="post"
                phx-change="validate_password"
                phx-submit="update_password"
                phx-trigger-action={@trigger_submit}
              >
                <input
                  name="user[email]"
                  type="hidden"
                  id="hidden_user_email"
                  autocomplete="username"
                  value={@current_email}
                />
                <.input
                  field={@password_form[:current_password]}
                  id="password_current_password"
                  type="password"
                  label="Current password"
                  autocomplete="current-password"
                />
                <.input
                  field={@password_form[:password]}
                  type="password"
                  label="New password"
                  autocomplete="new-password"
                  required
                />
                <.input
                  field={@password_form[:password_confirmation]}
                  type="password"
                  label="Confirm new password"
                  autocomplete="new-password"
                />
                <.button variant="primary" phx-disable-with="Saving...">
                  Save Password
                </.button>
              </.form>
            </.ui_panel>
          <% end %>
        </div>
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  @profile_identity_keys ~w[email preferred_username upn]

  defp profile_identity(identity) do
    Enum.filter(identity, fn {key, _value} -> key in @profile_identity_keys end)
  end

  defp format_role_claim_count([_one]), do: "1 value present in token"
  defp format_role_claim_count(values), do: "#{length(values)} values present in token"

  defp mapping_grant(mapping, labels) do
    role = RoleMappingSupport.get_key(mapping, "role")
    profile = label_for(labels.profiles, RoleMappingSupport.get_key(mapping, "role_profile_id"))
    group = label_for(labels.groups, RoleMappingSupport.get_key(mapping, "user_group_id"))

    [
      role && "role #{role}",
      profile && "profile #{profile}",
      group && "group #{group}"
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> "nothing"
      parts -> Enum.join(parts, ", ")
    end
  end

  defp label_for(_names, nil), do: nil
  defp label_for(_names, ""), do: nil
  defp label_for(names, id), do: Map.get(names, to_string(id), to_string(id))

  defp role_outcome_note(role, role), do: nil

  defp role_outcome_note(:admin, mapped_role) do
    "Your current role (Admin) was kept instead of #{format_role(mapped_role)}: " <>
      "SSO sign-in never lowers an existing admin."
  end

  defp role_outcome_note(current_role, mapped_role) do
    "Your current role (#{format_role(current_role)}) differs because it or the mappings changed " <>
      "after you signed in; your next sign-in sets it to #{format_role(mapped_role)}."
  end

  defp has_password?(user) do
    user.hashed_password != nil && user.hashed_password != ""
  end

  defp format_role(:admin), do: "Admin"
  defp format_role(:operator), do: "Operator"
  defp format_role(:helpdesk), do: "Helpdesk"
  defp format_role(:viewer), do: "Viewer"

  defp format_auth_method(:oidc), do: "SSO (OIDC)"
  defp format_auth_method(:passkey), do: "Passkey"
  defp format_auth_method(:password), do: "Password"
  defp format_auth_method(:gateway), do: "Gateway"
  defp format_auth_method(:api_token), do: "API token"
  defp format_auth_method(:oauth_client), do: "OAuth client"
  defp format_auth_method(nil), do: nil
end

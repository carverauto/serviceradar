defmodule ServiceRadarWebNGWeb.Settings.AuthUserLive.Show.View do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.PasskeyComponents
  alias ServiceRadarWebNGWeb.Settings.Shell

  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <Shell.settings_chrome
        current_path="/settings/auth/users"
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <div :if={is_nil(@user)} class="py-12 text-center text-sm text-sr-muted">
          Loading account...
        </div>

        <div :if={@user} class="space-y-6">
          <div class="flex flex-wrap items-start justify-between gap-4">
            <div class="space-y-1">
              <div class="flex items-center gap-2">
                <.ui_button navigate={~p"/settings/auth/users"} size="xs" variant="ghost">
                  <.icon name="hero-arrow-left" class="size-4" /> Back
                </.ui_button>
                <.ui_badge size="sm" variant="outline">Account</.ui_badge>
              </div>
              <h1 class="text-2xl font-semibold">{@user.email}</h1>
              <p class="text-sm opacity-70">View and edit access for this account.</p>
            </div>

            <div class="flex items-center gap-2">
              <.ui_button type="button" phx-click="toggle_edit" size="sm" variant="ghost">
                <.icon name="hero-pencil-square" class="size-4" />
                {if @editing, do: "Cancel", else: "Edit"}
              </.ui_button>
              <.ui_button
                :if={@user.status == :active}
                type="button"
                phx-click="deactivate"
                size="sm"
                variant="outline"
              >
                Deactivate
              </.ui_button>
              <.ui_button
                :if={@user.status != :active}
                type="button"
                phx-click="reactivate"
                size="sm"
                variant="outline"
              >
                Reactivate
              </.ui_button>
            </div>
          </div>

          <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
            <div class="sr-ui-card bg-sr-surface border border-sr-line">
              <div class="sr-ui-card-body space-y-4">
                <h2 class="sr-ui-card-title text-base">Profile</h2>

                <.form
                  for={@form}
                  id="user-detail-form"
                  phx-change="validate"
                  phx-submit="save"
                  class="space-y-4"
                >
                  <.input
                    field={@form[:display_name]}
                    type="text"
                    label="Display name"
                    disabled={!@editing}
                    class={ui_field_class(class: "w-full")}
                  />

                  <.input
                    field={@form[:role_profile_id]}
                    type="select"
                    label="Access profile"
                    disabled={!@editing}
                    options={profile_options(@role_profiles)}
                    class={ui_field_class(class: "w-full")}
                  />

                  <div class="grid grid-cols-2 gap-3 text-sm">
                    <div class="space-y-1">
                      <div class="text-xs opacity-60 font-semibold uppercase tracking-wide">
                        Status
                      </div>
                      <div class="font-mono">{to_string(@user.status || "—")}</div>
                    </div>
                    <div class="space-y-1">
                      <div class="text-xs opacity-60 font-semibold uppercase tracking-wide">
                        Last login
                      </div>
                      <div class="font-mono">
                        <.user_time
                          id={"settings-auth-user-#{@user.id}-last-login-at"}
                          value={canonical_datetime(@user.last_login_at)}
                          timezone={@current_scope.user.timezone || "Etc/UTC"}
                          style={:compact}
                          fallback="—"
                        />
                      </div>
                    </div>
                  </div>

                  <.ui_button :if={@editing} type="submit" size="sm" variant="primary">
                    Save changes
                  </.ui_button>
                </.form>

                <div class="sr-ui-divider"></div>

                <div class="flex items-center justify-between gap-3">
                  <div>
                    <div class="text-sm font-semibold">Security</div>
                    <div class="text-xs opacity-60">Set a temporary password for this account.</div>
                  </div>
                  <.ui_button
                    type="button"
                    phx-click="open_password_modal"
                    size="sm"
                    variant="outline"
                  >
                    Set password
                  </.ui_button>
                </div>

                <div class="flex items-center justify-between gap-3">
                  <div>
                    <div class="text-sm font-semibold">Local password login</div>
                    <div class="text-xs opacity-60">
                      Allow this account to sign in with a password when SSO is enforced.
                      SSO-only accounts should leave this off.
                    </div>
                  </div>
                  <input
                    type="checkbox"
                    class={ui_toggle_class()}
                    phx-click="toggle_local_login"
                    checked={@user.local_login_enabled == true}
                    aria-label="Local password login enabled"
                  />
                </div>
                <PasskeyComponents.admin_clear
                  :if={ServiceRadarWebNG.RBAC.can?(@current_scope, "settings.auth.manage")}
                  user_id={@user.id}
                />
              </div>
            </div>

            <div :if={@role_mapping_event} class="sr-ui-card bg-sr-surface border border-sr-line">
              <div class="sr-ui-card-body space-y-4">
                <div class="flex items-center justify-between gap-3">
                  <h2 class="sr-ui-card-title text-base">Access from group mappings</h2>
                  <.user_time
                    id={"settings-auth-user-role-mapping-#{@role_mapping_event.id}-inserted-at"}
                    value={canonical_datetime(@role_mapping_event.inserted_at)}
                    timezone={@current_scope.user.timezone || "Etc/UTC"}
                    style={:compact}
                    fallback="—"
                    class="text-xs opacity-60 font-mono"
                  />
                </div>

                <div class="text-xs opacity-70">
                  Applied at this user's last single sign-on. Removing them from a mapped group
                  revokes what it granted at their next sign-in. A role profile or group an
                  operator assigned by hand is not shown here and is never revoked automatically.
                </div>

                <div class="text-sm">
                  Resolved role:
                  <span class="font-mono">
                    {@role_mapping_event.metadata["resolved_role"]}
                  </span>
                </div>

                <div class="sr-ui-table-shell">
                  <table class={ui_table_class(size: "sm", zebra: true)}>
                    <thead>
                      <tr>
                        <th>Matched on</th>
                        <th>Granted</th>
                      </tr>
                    </thead>
                    <tbody>
                      <tr :for={mapping <- mapping_summaries(@role_mapping_event)}>
                        <td class="text-sm font-mono">{mapping_match(mapping)}</td>
                        <td class="text-sm font-mono">{mapping_grant(mapping)}</td>
                      </tr>
                      <tr :if={mapping_summaries(@role_mapping_event) == []}>
                        <td colspan="2" class="text-center opacity-60 py-6">
                          No mapping details recorded.
                        </td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              </div>
            </div>

            <div class="sr-ui-card bg-sr-surface border border-sr-line">
              <div class="sr-ui-card-body space-y-4">
                <div class="flex items-center justify-between gap-3">
                  <h2 class="sr-ui-card-title text-base">Login history</h2>
                  <div class={ui_join_class()}>
                    <.ui_button
                      type="button"
                      phx-click="events_prev"
                      disabled={is_nil(@events_page) or is_nil(@events_page.before)}
                      title="Newer"
                      size="xs"
                      variant="neutral"
                    >
                      <.icon name="hero-chevron-left" class="size-4" />
                    </.ui_button>
                    <.ui_button
                      type="button"
                      phx-click="events_next"
                      disabled={is_nil(@events_page) or not @events_page.more?}
                      title="Older"
                      size="xs"
                      variant="neutral"
                    >
                      <.icon name="hero-chevron-right" class="size-4" />
                    </.ui_button>
                  </div>
                </div>

                <div class="sr-ui-table-shell">
                  <table class={ui_table_class(size: "sm", zebra: true)}>
                    <thead>
                      <tr>
                        <th>Time</th>
                        <th>Event</th>
                        <th>Method</th>
                        <th>IP</th>
                      </tr>
                    </thead>
                    <tbody>
                      <tr :for={event <- @events}>
                        <td class="whitespace-nowrap font-mono text-xs opacity-80">
                          <.user_time
                            id={"settings-auth-user-event-#{event.id}-inserted-at"}
                            value={canonical_datetime(event.inserted_at)}
                            timezone={@current_scope.user.timezone || "Etc/UTC"}
                            style={:compact}
                            fallback="—"
                          />
                        </td>
                        <td class="text-sm">{event.event_type}</td>
                        <td class="text-sm font-mono">{blank_to_dash(event.auth_method)}</td>
                        <td class="text-sm font-mono">{blank_to_dash(event.ip)}</td>
                      </tr>
                      <tr :if={@events == []}>
                        <td colspan="4" class="text-center opacity-60 py-6">
                          No login events yet.
                        </td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              </div>
            </div>
          </div>
        </div>

        <.ui_modal
          :if={@user}
          id="set-password-modal"
          open={@show_password_modal}
          on_cancel="close_password_modal"
          phx-window-keydown="close_password_modal"
          phx-key="escape"
        >
          <:title>Set password</:title>

          <p class="text-sm text-sr-muted">
            This sets a new local password for <span class="font-mono text-sr-ink">{@user.email}</span>.
          </p>

          <.form
            for={@password_form}
            id="set-password-form"
            phx-submit="set_password"
            class="space-y-4"
          >
            <.input
              field={@password_form[:password]}
              type="password"
              label="New password"
              placeholder="min 12 characters"
              required
              class={ui_field_class(class: "w-full")}
            />

            <div class="flex justify-end gap-2 pt-1">
              <.ui_button phx-click="close_password_modal" type="button" size="sm" variant="outline">
                Cancel
              </.ui_button>
              <.ui_button type="submit" size="sm" variant="primary">
                Update password
              </.ui_button>
            </div>
          </.form>
        </.ui_modal>
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  defp profile_options(profiles) do
    profiles
    |> Enum.sort_by(fn profile -> {profile.system || false, profile.name} end, :desc)
    |> Enum.map(fn profile ->
      label = if profile.system, do: "#{profile.name} (system)", else: profile.name
      {label, profile.id}
    end)
  end

  defp canonical_datetime(nil), do: nil

  defp canonical_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> dt
      _ -> canonical_naive_datetime(value)
    end
  end

  defp canonical_datetime(%DateTime{} = dt), do: dt

  defp canonical_datetime(%NaiveDateTime{} = dt), do: DateTime.from_naive!(dt, "Etc/UTC")

  defp canonical_datetime(_), do: nil

  defp canonical_naive_datetime(value) do
    case NaiveDateTime.from_iso8601(value) do
      {:ok, ndt} -> DateTime.from_naive!(ndt, "Etc/UTC")
      _ -> nil
    end
  end

  defp blank_to_dash(nil), do: "—"
  defp blank_to_dash(""), do: "—"
  defp blank_to_dash(value), do: value

  defp mapping_summaries(event) do
    case event.metadata do
      %{"matched" => matched} when is_list(matched) -> matched
      _ -> []
    end
  end

  defp mapping_grant(%{} = mapping) do
    [
      mapping["role"] && "role #{mapping["role"]}",
      mapping["role_profile_id"] && "profile #{mapping["role_profile_id"]}",
      mapping["user_group_id"] && "group #{mapping["user_group_id"]}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  defp mapping_grant(_mapping), do: ""

  defp mapping_match(%{} = mapping) do
    case mapping["source"] do
      "claim" -> "#{mapping["claim"]} = #{mapping["value"]}"
      source -> "#{source} = #{mapping["value"]}"
    end
  end

  defp mapping_match(_mapping), do: ""
end

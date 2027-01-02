defmodule ServiceRadarWebNGWeb.NcmLive.ProfilesComponents do
  @moduledoc """
  View components for NCM backup profiles and external Wasm NCM cut-over
  precedence (`supersede_external_ncm`) using pure Tailwind v4 and `sr-*` tokens.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.CoreComponents, only: [input: 1]
  import ServiceRadarWebNGWeb.UIComponents, only: [ui_table_class: 1]

  attr :profiles, :list, required: true
  attr :profile_form, :any, required: true
  attr :vendor_options, :list, required: true
  attr :can_manage, :boolean, default: false

  def profiles_panel(assigns) do
    ~H"""
    <div class="grid gap-4 lg:grid-cols-3">
      <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4 lg:col-span-2">
        <h2 class="mb-3 text-sm font-semibold text-sr-ink">Backup Profiles</h2>
        <%= if @profiles == [] do %>
          <p class="text-sm text-sr-muted">No NCM backup profiles configured yet.</p>
        <% else %>
          <div class="overflow-x-auto">
            <table class={ui_table_class(size: "sm", class: "w-full")}>
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Transport</th>
                  <th>Target Query</th>
                  <th>Schedule</th>
                  <th>External NCM Policy</th>
                </tr>
              </thead>
              <tbody>
                <%= for profile <- @profiles do %>
                  <tr id={"ncm-profile-#{profile.id}"}>
                    <td class="font-medium text-sr-ink">{profile.name}</td>
                    <td class="font-mono text-xs">{profile.transport}</td>
                    <td class="font-mono text-xs text-sr-muted">{profile.target_query}</td>
                    <td class="font-mono text-xs">{profile.schedule_cron}</td>
                    <td class="text-xs">
                      <%= if @can_manage do %>
                        <button
                          id={"ncm-toggle-supersede-#{profile.id}"}
                          type="button"
                          phx-click="toggle_supersede_external_ncm"
                          phx-value-id={profile.id}
                          phx-value-enabled={
                            to_string(not Map.get(profile, :supersede_external_ncm, true))
                          }
                          class={[
                            "inline-flex items-center rounded-full border px-2.5 py-0.5 text-[11px] font-medium transition-colors",
                            if(Map.get(profile, :supersede_external_ncm, true),
                              do:
                                "border-emerald-500/30 bg-emerald-500/10 text-emerald-700 hover:bg-emerald-500/20",
                              else:
                                "border-amber-500/40 bg-amber-500/10 text-amber-700 hover:bg-amber-500/20"
                            )
                          ]}
                        >
                          {if(Map.get(profile, :supersede_external_ncm, true),
                            do: "Supersedes External NCM",
                            else: "Shadow Coexist"
                          )}
                        </button>
                      <% else %>
                        <span class="text-sr-muted">
                          {if(Map.get(profile, :supersede_external_ncm, true),
                            do: "Supersedes External NCM",
                            else: "Shadow Coexist"
                          )}
                        </span>
                      <% end %>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% end %>
      </div>

      <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
        <h2 class="mb-3 text-sm font-semibold text-sr-ink">Create Profile</h2>
        <%= if @can_manage do %>
          <.form
            for={@profile_form}
            id="ncm-profile-form"
            phx-submit="save_profile"
            class="space-y-3"
          >
            <.input field={@profile_form[:name]} type="text" label="Name" placeholder="core-ssh" />
            <.input
              field={@profile_form[:target_query]}
              type="text"
              label="Target SRQL Query"
              placeholder="in:devices role:router"
            />
            <.input
              field={@profile_form[:vendor_syntax]}
              type="select"
              label="Vendor Syntax"
              options={@vendor_options}
            />
            <.input
              field={@profile_form[:transport]}
              type="select"
              label="Transport"
              options={[{"SSH", "ssh"}, {"Telnet", "telnet"}, {"gNMI", "gnmi"}, {"Auto", "auto"}]}
            />
            <.input
              field={@profile_form[:schedule_cron]}
              type="text"
              label="Schedule (cron)"
              placeholder="0 */6 * * *"
            />
            <.input
              field={@profile_form[:supersede_external_ncm]}
              type="checkbox"
              label="Supersede external NCM imports"
            />
            <p class="text-[11px] text-sr-muted">
              When enabled, native captures take precedence over external Wasm NCM imports for the same device and config kind to prevent revision flapping during cut-over.
            </p>
            <button
              type="submit"
              class="w-full rounded-sr-control bg-sr-brand px-4 py-2 text-sm font-medium text-white shadow-sr-button hover:opacity-90"
            >
              Save Profile
            </button>
          </.form>
        <% else %>
          <p class="text-sm text-sr-muted">
            Requires <code>ncm.scripts.execute</code> permission to manage backup profiles.
          </p>
        <% end %>
      </div>
    </div>
    """
  end
end

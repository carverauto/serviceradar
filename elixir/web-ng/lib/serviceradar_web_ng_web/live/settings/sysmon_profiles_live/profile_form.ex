defmodule ServiceRadarWebNGWeb.Settings.SysmonProfilesLive.ProfileForm do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.QueryBuilderComponents

  alias ServiceRadarWebNGWeb.Settings.SysmonProfilesLive.Builder

  # Profile Form
  attr :form, :any, required: true
  attr :show_form, :atom, required: true
  attr :selected_profile, :any, default: nil
  attr :json_preview, :any, default: nil
  attr :target_device_count, :integer, default: nil
  attr :builder_open, :boolean, default: false
  attr :builder, :map, default: %{}
  attr :builder_sync, :boolean, default: true

  def profile_form(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div class="text-sm font-semibold">
          {if @show_form == :new_profile,
            do: "New Host Health Profile",
            else: "Edit #{@selected_profile.name}"}
        </div>
      </:header>

      <form id="sysmon-builder-form" phx-change="builder_change" phx-debounce="200"></form>

      <.form
        for={@form}
        id="sysmon-profile-form"
        phx-submit="save_profile"
        phx-change="validate_profile"
        phx-debounce="300"
        class="space-y-6"
      >
        <!-- Basic Info Section -->
        <div class="space-y-4">
          <h3 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
            Basic Information
          </h3>

          <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
            <div>
              <label class="flex items-center justify-between gap-2">
                <span class="text-sm font-medium text-sr-ink">Profile Name</span>
              </label>
              <.input
                type="text"
                field={@form[:name]}
                class={ui_field_class(class: "w-full")}
                placeholder="e.g., Production Servers"
                required
              />
            </div>
            <div>
              <label class="flex items-center justify-between gap-2">
                <span class="text-sm font-medium text-sr-ink">Sample Interval</span>
              </label>
              <.input
                type="text"
                field={@form[:sample_interval]}
                class={ui_field_class(class: "w-full")}
                placeholder="e.g., 10s, 1m, 30s"
              />
              <label class="flex items-center justify-between gap-2">
                <span class="text-xs text-sr-muted">
                  How often to collect metrics (e.g., 10s, 1m, 500ms)
                </span>
              </label>
            </div>
          </div>

          <div>
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Description</span>
            </label>
            <.input
              type="textarea"
              field={@form[:description]}
              class={ui_field_class(class: "w-full min-h-24 py-2.5")}
              placeholder="Optional description of this profile's purpose"
              rows="2"
            />
          </div>
        </div>

        <!-- Device Targeting Section -->
        <div class="space-y-4">
          <h3 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
            Device Targeting
          </h3>

          <div class="space-y-4">
            <!-- Query Input with Builder Toggle -->
            <div>
              <label class="flex items-center justify-between gap-2">
                <span class="text-sm font-medium text-sr-ink">Target Query (SRQL)</span>
              </label>
              <div class="flex items-center gap-2">
                <div class="flex-1">
                  <.input
                    type="text"
                    field={@form[:target_query]}
                    class={ui_field_class(mono: true, class: "w-full text-sm")}
                    placeholder="e.g., tags.role:database hostname:%prod%"
                  />
                </div>
                <.ui_icon_button
                  active={@builder_open}
                  aria-label="Toggle query builder"
                  title="Query builder"
                  phx-click="builder_toggle"
                >
                  <.icon name="hero-adjustments-horizontal" class="size-4" />
                </.ui_icon_button>
              </div>
              <label class="flex items-center justify-between gap-2">
                <span class="text-xs text-sr-muted">
                  Match devices with <code>tags.environment:production</code>,
                  <code>hostname:%example%</code>
                  or <code>type:3</code>.
                  Use <code>in:devices</code> alone only to target the entire fleet.
                </span>
              </label>
            </div>

            <!-- Visual Query Builder -->
            <div :if={@builder_open} class="border border-sr-line rounded-lg p-4 bg-sr-surface/50">
              <div class="flex items-center justify-between mb-4">
                <div class="text-sm font-semibold">Query Builder</div>
                <div class="flex items-center gap-2">
                  <.ui_badge :if={not @builder_sync} size="sm">Not applied</.ui_badge>
                  <.ui_button
                    :if={not @builder_sync}
                    size="sm"
                    variant="ghost"
                    type="button"
                    phx-click="builder_apply"
                  >
                    Apply to query
                  </.ui_button>
                </div>
              </div>

              <div class="flex flex-col gap-4">
                <!-- Filters Section -->
                <div class="flex flex-col gap-3">
                  <div class="text-xs text-sr-muted font-medium">
                    Match devices where:
                  </div>

                  <%= for {filter, idx} <- Enum.with_index(Map.get(@builder, "filters", [])) do %>
                    <div class="flex items-center gap-3">
                      <.query_builder_pill label="Filter">
                        <.ui_inline_select
                          name={"builder[filters][#{idx}][field]"}
                          form="sysmon-builder-form"
                        >
                          <option
                            :for={field <- Builder.fields()}
                            value={field}
                            selected={filter["field"] == field}
                          >
                            {field}
                          </option>
                        </.ui_inline_select>

                        <.ui_inline_select
                          name={"builder[filters][#{idx}][op]"}
                          class="text-xs text-sr-muted"
                          form="sysmon-builder-form"
                        >
                          <option
                            :if={Builder.contains?(filter["field"])}
                            value="contains"
                            selected={filter["op"] == "contains"}
                          >
                            contains
                          </option>
                          <option value="equals" selected={filter["op"] == "equals"}>equals</option>
                        </.ui_inline_select>

                        <.ui_inline_input
                          type="text"
                          name={"builder[filters][#{idx}][value]"}
                          value={filter["value"] || ""}
                          placeholder="value"
                          form="sysmon-builder-form"
                          class="placeholder:text-sr-muted w-48"
                        />
                      </.query_builder_pill>

                      <.ui_icon_button
                        size="xs"
                        aria-label="Remove filter"
                        title="Remove filter"
                        type="button"
                        phx-click="builder_remove_filter"
                        phx-value-idx={idx}
                      >
                        <.icon name="hero-x-mark" class="size-4" />
                      </.ui_icon_button>
                    </div>
                  <% end %>

                  <button
                    type="button"
                    class="inline-flex items-center gap-2 rounded-md border border-dashed border-sr-brand/40 px-3 py-2 text-sm text-sr-brand/80 hover:bg-sr-brand/5 w-fit"
                    phx-click="builder_add_filter"
                  >
                    <.icon name="hero-plus" class="size-4" /> Add filter
                  </button>
                </div>
              </div>
            </div>

            <!-- Device Count Preview -->
            <div :if={@target_device_count != nil} class="flex items-center gap-2">
              <.icon name="hero-device-phone-mobile" class="size-4 text-sr-muted" />
              <span class="text-sm">
                <span class="font-semibold">{@target_device_count}</span>
                <span class="text-sr-muted">device(s) match this query</span>
              </span>
            </div>

            <!-- Priority -->
            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div>
                <label class="flex items-center justify-between gap-2">
                  <span class="text-sm font-medium text-sr-ink">Priority</span>
                </label>
                <.input
                  type="number"
                  field={@form[:priority]}
                  class={ui_field_class(class: "w-full")}
                  min="0"
                  max="100"
                />
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs text-sr-muted">
                    Higher priority profiles are evaluated first (0-100)
                  </span>
                </label>
              </div>
            </div>
          </div>
        </div>

        <!-- Collectors Section -->
        <div class="space-y-4">
          <h3 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
            Metric Collectors
          </h3>

          <div class="grid grid-cols-2 md:grid-cols-5 gap-4">
            <label class="flex items-center gap-2 cursor-pointer">
              <.input
                type="checkbox"
                field={@form[:collect_cpu]}
                class={ui_checkbox_class()}
              />
              <span class="text-sm font-medium text-sr-ink">CPU</span>
            </label>
            <label class="flex items-center gap-2 cursor-pointer">
              <.input
                type="checkbox"
                field={@form[:collect_memory]}
                class={ui_checkbox_class()}
              />
              <span class="text-sm font-medium text-sr-ink">Memory</span>
            </label>
            <label class="flex items-center gap-2 cursor-pointer">
              <.input
                type="checkbox"
                field={@form[:collect_disk]}
                class={ui_checkbox_class()}
              />
              <span class="text-sm font-medium text-sr-ink">Disk</span>
            </label>
            <label class="flex items-center gap-2 cursor-pointer">
              <.input
                type="checkbox"
                field={@form[:collect_network]}
                class={ui_checkbox_class()}
              />
              <span class="text-sm font-medium text-sr-ink">Network</span>
            </label>
            <label class="flex items-center gap-2 cursor-pointer">
              <.input
                type="checkbox"
                field={@form[:collect_processes]}
                class={ui_checkbox_class()}
              />
              <span class="text-sm font-medium text-sr-ink">Processes</span>
            </label>
          </div>
          <p class="text-xs text-sr-muted">
            Note: Process collection can be resource-intensive on systems with many processes.
          </p>

          <div class="max-w-xs">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Process sample limit</span>
              <span class="text-xs text-sr-muted">Default 25, 0 = unlimited</span>
            </label>
            <.input
              type="number"
              field={@form[:process_limit]}
              min="0"
              max="2147483647"
              step="1"
              class={ui_field_class(class: "w-full")}
            />
          </div>
        </div>

        <!-- Disk Paths Section -->
        <div class="space-y-4">
          <h3 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
            Disk Paths
          </h3>

          <div>
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Mount Points to Monitor (optional)</span>
            </label>
            <.input
              type="text"
              field={@form[:disk_paths]}
              value={path_text(@form[:disk_paths].value)}
              class={ui_field_class(class: "w-full")}
              placeholder="/, /data, /var"
            />
            <label class="flex items-center justify-between gap-2">
              <span class="text-xs text-sr-muted">
                Leave empty to collect all disks. Use a comma-separated list to restrict collection.
              </span>
            </label>
          </div>
        </div>

        <!-- Disk Excludes Section -->
        <div class="space-y-4">
          <h3 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
            Disk Excludes
          </h3>

          <div>
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Mount Points to Exclude</span>
            </label>
            <.input
              type="text"
              field={@form[:disk_exclude_paths]}
              value={path_text(@form[:disk_exclude_paths].value)}
              class={ui_field_class(class: "w-full")}
              placeholder="/var/lib/docker, /var/lib/kubelet"
            />
            <label class="flex items-center justify-between gap-2">
              <span class="text-xs text-sr-muted">
                Comma-separated list of mount points to ignore when collecting all disks.
              </span>
            </label>
          </div>
        </div>

        <!-- Workload / Cgroup v2 Section -->
        <div class="space-y-4">
          <h3 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
            Workload / Cgroup v2 Metrics (Linux)
          </h3>

          <label class="flex items-center gap-2 cursor-pointer">
            <.input
              type="checkbox"
              field={@form[:collect_cgroups]}
              class={ui_checkbox_class()}
            />
            <span class="text-sm font-medium text-sr-ink">
              Collect Linux cgroup v2 workload metrics (CPU, memory, disk I/O, tasks)
            </span>
          </label>

          <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
            <div>
              <label class="flex items-center justify-between gap-2">
                <span class="text-sm font-medium text-sr-ink">Cgroup Roots</span>
              </label>
              <.input
                type="text"
                field={@form[:cgroup_roots]}
                value={path_text(@form[:cgroup_roots].value)}
                class={ui_field_class(mono: true, class: "w-full text-sm")}
                placeholder="/sys/fs/cgroup/system.slice"
              />
              <span class="text-xs text-sr-muted">
                Comma-separated absolute paths under <code>/sys/fs/cgroup</code>. Empty samples root only.
              </span>
            </div>
            <div>
              <label class="flex items-center justify-between gap-2">
                <span class="text-sm font-medium text-sr-ink">Cgroup Include Patterns</span>
              </label>
              <.input
                type="text"
                field={@form[:cgroup_include]}
                value={path_text(@form[:cgroup_include].value)}
                class={ui_field_class(mono: true, class: "w-full text-sm")}
                placeholder="/system.slice/*.service"
              />
              <span class="text-xs text-sr-muted">
                Comma-separated glob patterns matching cgroup hierarchy paths.
              </span>
            </div>
            <div>
              <label class="flex items-center justify-between gap-2">
                <span class="text-sm font-medium text-sr-ink">Cgroup Exclude Patterns</span>
              </label>
              <.input
                type="text"
                field={@form[:cgroup_exclude]}
                value={path_text(@form[:cgroup_exclude].value)}
                class={ui_field_class(mono: true, class: "w-full text-sm")}
                placeholder="/system.slice/example.service"
              />
              <span class="text-xs text-sr-muted">
                Comma-separated glob patterns whose subtrees are pruned.
              </span>
            </div>
            <div>
              <label class="flex items-center justify-between gap-2">
                <span class="text-sm font-medium text-sr-ink">Cgroup Sample Limit</span>
                <span class="text-xs text-sr-muted">1-128, default 32</span>
              </label>
              <.input
                type="number"
                field={@form[:cgroup_limit]}
                min="1"
                max="128"
                step="1"
                class={ui_field_class(class: "w-full")}
              />
            </div>
          </div>

          <p class="text-xs text-sr-muted">
            Per-workload tables surface on each Linux device's <strong>Details -> Workloads</strong>
            tab once sampled. Max 32 entries per list, 512 bytes per entry.
          </p>
        </div>

        <!-- Actions -->
        <div class="flex justify-end gap-2 pt-4 border-t border-sr-line">
          <.link navigate={~p"/settings/sysmon"}>
            <.ui_button variant="ghost">Cancel</.ui_button>
          </.link>
          <.ui_button type="submit" variant="primary">
            {if @show_form == :new_profile, do: "Create Profile", else: "Save Changes"}
          </.ui_button>
        </div>
      </.form>
    </.ui_panel>

    <!-- JSON Preview (for edit mode) -->
    <.ui_panel :if={@json_preview && @show_form == :edit_profile}>
      <:header>
        <div class="text-sm font-semibold">Compiled Config Preview</div>
      </:header>
      <pre class="bg-sr-subtle/50 p-4 rounded-lg text-xs font-mono overflow-x-auto max-h-64">{@json_preview}</pre>
    </.ui_panel>
    """
  end

  def path_text(paths) when is_list(paths), do: paths |> Enum.join(", ") |> strip_line_breaks()
  def path_text(text) when is_binary(text), do: strip_line_breaks(text)
  def path_text(text), do: text

  defp strip_line_breaks(text), do: String.replace(text, ["\r", "\n"], "")
end

defmodule ServiceRadarWebNGWeb.CatalogLive.InstallWizardComponents do
  @moduledoc """
  4-Step Guided Install & Upgrade Wizard components (`4.3`):
  1. Typed `config` parameter inputs (defaults, `min`/`max`/`enum`, required)
  2. `credential_slots` binding selector (`NetworkCredentialRule` / `NetworkCredentialSecret`
     with inline link to Settings -> Credentials) + `plugin_dependencies` readiness check
  3. Dry-Run Preview & Upgrade Diff Viewer (showing created/updated/preserved overrides +
     `Keep Forked (managed: false)` vs `Reset to Upstream` controls for diverged resources)
  4. Atomic apply & verification summary
  """

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.Prefill

  attr :wizard, :map, required: true
  attr :credential_options, :map, required: true
  attr :can_stage_dashboard_packages, :boolean, default: false

  def install_wizard_modal(assigns) do
    pack = assigns.wizard.pack
    step = assigns.wizard.step

    assigns =
      assigns
      |> assign(:pack, pack)
      |> assign(:step, step)

    ~H"""
    <dialog
      id="pack-install-wizard-modal"
      data-role="pack-install-wizard"
      phx-hook="DialogTopLayer"
      data-cancel="close_install_wizard"
      class="sr-ui-modal sr-ui-modal-open"
      aria-label={"Install wizard: #{@pack["name"]}"}
    >
      <div class="flex max-h-[92vh] w-[calc(100vw-2rem)] max-w-4xl flex-col overflow-hidden rounded-xl border border-sr-line bg-sr-surface shadow-2xl">
        <div class="flex items-center justify-between border-b border-sr-line px-6 py-4">
          <div>
            <h2 class="text-lg font-semibold text-sr-ink">
              {if(@pack["installed"], do: "Upgrade / Configure", else: "Install")} {@pack["name"]}
            </h2>
            <p class="text-xs font-mono text-sr-muted">
              {@pack["id"]} · target v{@pack["version"]}
              <span :if={@pack["installed_version"]}>
                (currently v{@pack["installed_version"]})
              </span>
            </p>
          </div>
          <.ui_button
            type="button"
            size="sm"
            variant="ghost"
            phx-click="close_install_wizard"
            aria-label="Close install wizard"
          >
            <.icon name="hero-x-mark" class="size-5" />
          </.ui_button>
        </div>

        <ol class="grid grid-cols-4 border-b border-sr-line bg-sr-subtle/60 text-xs">
          <li
            :for={
              {num, label} <- [
                {1, "1. Parameters"},
                {2, "2. Credentials & Dependencies"},
                {3, "3. Preview & Diff"},
                {4, "4. Apply & Verify"}
              ]
            }
            class={[
              "px-4 py-2.5 font-medium border-b-2 transition-colors",
              cond do
                @step == num -> "border-sr-brand text-sr-brand bg-sr-surface"
                @step > num -> "border-emerald-500 text-sr-ink"
                true -> "border-transparent text-sr-muted"
              end
            ]}
          >
            {label}
          </li>
        </ol>

        <div class="flex-1 overflow-y-auto p-6 space-y-5">
          <div
            :if={@wizard.error}
            id="wizard-error-banner"
            class="rounded-lg border border-red-500/40 bg-red-500/10 px-4 py-3 text-sm text-red-700 dark:text-red-300"
          >
            {@wizard.error}
          </div>

          <%= case @step do %>
            <% 1 -> %>
              <.step_one_parameters wizard={@wizard} pack={@pack} />
            <% 2 -> %>
              <.step_two_credentials_and_plugins
                wizard={@wizard}
                pack={@pack}
                credential_options={@credential_options}
                can_stage_dashboard_packages={@can_stage_dashboard_packages}
              />
            <% 3 -> %>
              <.step_three_preview_and_diff wizard={@wizard} pack={@pack} />
            <% 4 -> %>
              <.step_four_applied wizard={@wizard} pack={@pack} />
          <% end %>
        </div>

        <div class="flex items-center justify-between border-t border-sr-line bg-sr-subtle/40 px-6 py-3.5">
          <div>
            <.ui_button
              :if={@step in [2, 3]}
              id="wizard-back-btn"
              type="button"
              size="sm"
              variant="ghost"
              phx-click="wizard_prev_step"
            >
              Back
            </.ui_button>
          </div>

          <div class="flex items-center gap-2">
            <.ui_button
              :if={@step < 4}
              type="button"
              size="sm"
              variant="ghost"
              phx-click="close_install_wizard"
            >
              Cancel
            </.ui_button>

            <.ui_button
              :if={@step == 1}
              id="wizard-next-step-1-btn"
              type="button"
              size="sm"
              variant="primary"
              phx-click="wizard_next_step"
            >
              Next: Credentials & Dependencies
            </.ui_button>

            <.ui_button
              :if={@step == 2}
              id="wizard-next-step-2-btn"
              type="button"
              size="sm"
              variant="primary"
              phx-click="wizard_next_step"
            >
              Next: Preview & Diff
            </.ui_button>

            <.ui_button
              :if={@step == 3}
              id="wizard-apply-btn"
              type="button"
              size="sm"
              variant="primary"
              phx-click="wizard_apply_install"
            >
              {if(@pack["installed"], do: "Apply Upgrade", else: "Install Solution Pack")}
            </.ui_button>

            <.ui_button
              :if={@step == 4}
              id="wizard-done-btn"
              type="button"
              size="sm"
              variant="primary"
              phx-click="close_install_wizard"
            >
              Done
            </.ui_button>
          </div>
        </div>
      </div>
    </dialog>
    """
  end

  defp step_one_parameters(assigns) do
    descriptors = Map.get(assigns.pack, "config", [])
    assigns = assign(assigns, :descriptors, descriptors)

    ~H"""
    <div id="wizard-step-1" class="space-y-4">
      <div>
        <h3 class="text-sm font-semibold text-sr-ink">Configure Typed Pack Parameters</h3>
        <p class="mt-0.5 text-xs text-sr-muted">
          Values differing from defaults are stored in
          <code class="font-mono">parameter_overrides</code>
          and preserved across future pack upgrades.
        </p>
      </div>

      <div
        :if={@descriptors == []}
        class="rounded-lg border border-sr-line bg-sr-subtle p-4 text-sm text-sr-muted"
      >
        This pack has no configurable parameters. Continue to credential and plugin verification.
      </div>

      <.form
        :if={@descriptors != []}
        for={to_form(@wizard.config_values, as: :config)}
        id="wizard-config-form"
        phx-change="wizard_update_config"
        class="grid grid-cols-1 gap-4 md:grid-cols-2"
      >
        <div
          :for={cfg <- @descriptors}
          class="rounded-lg border border-sr-line bg-sr-subtle/40 p-3.5 space-y-1.5"
        >
          <div class="flex items-center justify-between gap-2">
            <label
              for={"wizard-cfg-#{cfg["key"]}"}
              class="text-xs font-mono font-semibold text-sr-ink"
            >
              {cfg["key"]}
              <span :if={cfg["required"] == true} class="text-red-500">*</span>
            </label>
            <.ui_badge variant="ghost" size="xs">{cfg["type"]}</.ui_badge>
          </div>

          <%= cond do %>
            <% is_list(cfg["enum"]) and cfg["enum"] != [] -> %>
              <select
                id={"wizard-cfg-#{cfg["key"]}"}
                name={"config[#{cfg["key"]}]"}
                class={ui_field_class(size: "sm", class: "w-full")}
              >
                <option
                  :for={opt <- cfg["enum"]}
                  value={to_string(opt)}
                  selected={
                    to_string(Map.get(@wizard.config_values, cfg["key"], cfg["default"])) ==
                      to_string(opt)
                  }
                >
                  {to_string(opt)}
                </option>
              </select>
            <% cfg["type"] == "boolean" -> %>
              <select
                id={"wizard-cfg-#{cfg["key"]}"}
                name={"config[#{cfg["key"]}]"}
                class={ui_field_class(size: "sm", class: "w-full")}
              >
                <option
                  value="true"
                  selected={
                    to_string(Map.get(@wizard.config_values, cfg["key"], cfg["default"])) == "true"
                  }
                >
                  true
                </option>
                <option
                  value="false"
                  selected={
                    to_string(Map.get(@wizard.config_values, cfg["key"], cfg["default"])) == "false"
                  }
                >
                  false
                </option>
              </select>
            <% cfg["type"] in ["integer", "number", "duration_seconds"] -> %>
              <input
                id={"wizard-cfg-#{cfg["key"]}"}
                type="number"
                step={if(cfg["type"] == "number", do: "any", else: "1")}
                min={cfg["min"]}
                max={cfg["max"]}
                name={"config[#{cfg["key"]}]"}
                value={Map.get(@wizard.config_values, cfg["key"], cfg["default"])}
                class={ui_field_class(size: "sm", class: "w-full")}
              />
            <% true -> %>
              <input
                id={"wizard-cfg-#{cfg["key"]}"}
                type="text"
                name={"config[#{cfg["key"]}]"}
                value={Map.get(@wizard.config_values, cfg["key"], cfg["default"])}
                class={ui_field_class(size: "sm", class: "w-full")}
              />
          <% end %>

          <p :if={cfg["description"]} class="text-xs text-sr-muted">{cfg["description"]}</p>
          <p class="font-mono text-[11px] text-sr-muted">
            Default: {inspect(cfg["default"])}
            <span :if={cfg["min"] != nil}> · Min: {cfg["min"]}</span>
            <span :if={cfg["max"] != nil}> · Max: {cfg["max"]}</span>
          </p>
        </div>
      </.form>
    </div>
    """
  end

  defp step_two_credentials_and_plugins(assigns) do
    slots = Map.get(assigns.pack, "credential_slots", [])
    dep_report = assigns.wizard.dependency_report || %{ready?: true, dependencies: [], dashboard_dependencies: []}
    plugin_deps = Map.get(dep_report, :dependencies, [])
    dashboard_deps = Map.get(dep_report, :dashboard_dependencies, [])
    plugin_ready? = not Enum.any?(plugin_deps, &(&1.required and &1.status != :satisfied))
    dashboard_ready? = not Enum.any?(dashboard_deps, &(&1.required and &1.status != :satisfied))

    has_unsatisfied_deps? =
      not Map.get(dep_report, :ready?, true) or
        Enum.any?(plugin_deps, &(&1.status != :satisfied)) or
        Enum.any?(dashboard_deps, &(&1.status != :satisfied))

    has_stageable_bundled? =
      Enum.any?(dashboard_deps, &(&1.bundled? and &1.status in [:missing, :artifact_missing]))

    secrets = Map.get(assigns.credential_options, :secrets, [])
    rules = Map.get(assigns.credential_options, :rules, [])
    primary_slot = first_unbound_slot(slots, assigns.wizard.credential_bindings)
    create_credential_url = primary_slot && Prefill.build_create_url(assigns.pack, primary_slot)

    assigns =
      assigns
      |> assign(:slots, slots)
      |> assign(:dep_report, dep_report)
      |> assign(:plugin_deps, plugin_deps)
      |> assign(:dashboard_deps, dashboard_deps)
      |> assign(:plugin_ready?, plugin_ready?)
      |> assign(:dashboard_ready?, dashboard_ready?)
      |> assign(:has_unsatisfied_deps?, has_unsatisfied_deps?)
      |> assign(:has_stageable_bundled?, has_stageable_bundled?)
      |> assign(:secrets, secrets)
      |> assign(:rules, rules)
      |> assign(:create_credential_url, create_credential_url)

    ~H"""
    <div id="wizard-step-2" class="space-y-6">
      <section class="space-y-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <div>
            <h3 class="text-sm font-semibold text-sr-ink">Credential Slot Bindings</h3>
            <p class="text-xs text-sr-muted">
              Bind each abstract slot to a CNPG <code class="font-mono">NetworkCredentialRule</code>
              or <code class="font-mono">NetworkCredentialSecret</code>.
            </p>
          </div>
          <.link
            :if={@slots != [] and @create_credential_url}
            id="wizard-create-credential-link"
            navigate={@create_credential_url}
            class="inline-flex items-center gap-1 rounded-sr-control border border-sr-line bg-sr-control px-3 py-1.5 text-xs font-medium text-sr-brand hover:bg-sr-subtle"
          >
            <.icon name="hero-key" class="size-3.5" /> Create Credential in Settings
          </.link>
        </div>

        <div
          :if={@slots == []}
          class="rounded-lg border border-sr-line bg-sr-subtle p-4 text-sm text-sr-muted"
        >
          No credential slots required by this pack.
        </div>

        <.form
          :if={@slots != []}
          for={to_form(@wizard.credential_bindings, as: :bindings)}
          id="wizard-bindings-form"
          phx-change="wizard_update_bindings"
          class="space-y-3"
        >
          <div
            :for={slot <- @slots}
            class="rounded-lg border border-sr-line bg-sr-subtle/40 p-4 space-y-2"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <div>
                <span class="font-mono text-xs font-semibold text-sr-ink">{slot["slot"]}</span>
                <span class="ml-2 text-xs text-sr-muted">
                  provider: {slot["provider"]} · role: {slot["role"]}
                </span>
              </div>
              <div class="flex items-center gap-2">
                <.link
                  id={"wizard-create-credential-#{slot_dom_id(slot["slot"])}"}
                  navigate={Prefill.build_create_url(@pack, slot)}
                  class={[
                    "inline-flex items-center gap-1 rounded-sr-control border border-sr-line",
                    "bg-sr-control px-2.5 py-1 text-xs font-medium text-sr-brand hover:bg-sr-subtle"
                  ]}
                >
                  <.icon name="hero-key" class="size-3" /> Create credential
                </.link>
                <.ui_badge
                  variant={if(slot["required"] != false, do: "warning", else: "ghost")}
                  size="xs"
                >
                  {if(slot["required"] != false, do: "Required", else: "Optional")}
                </.ui_badge>
              </div>
            </div>
            <p class="text-xs text-sr-muted">{slot["purpose"]}</p>

            <select
              id={"wizard-slot-#{slot["slot"]}"}
              name={"bindings[#{slot["slot"]}]"}
              class={ui_field_class(size: "sm", class: "w-full")}
            >
              <option value="">-- Select credential rule or secret --</option>
              <optgroup :if={@rules != []} label="Credential Rules (Dynamic Target Scoped)">
                <option
                  :for={r <- @rules}
                  value={"rule:#{r["id"]}"}
                  selected={Map.get(@wizard.credential_bindings, slot["slot"]) == "rule:#{r["id"]}"}
                >
                  Rule: {r["name"]} ({r["provider"]})
                </option>
              </optgroup>
              <optgroup :if={@secrets != []} label="Reusable Credential Secrets">
                <option
                  :for={s <- @secrets}
                  value={"secret:#{s["id"]}"}
                  selected={Map.get(@wizard.credential_bindings, slot["slot"]) == "secret:#{s["id"]}"}
                >
                  Secret: {s["name"]} ({s["provider"]} / {s["credential_kind"]})
                </option>
              </optgroup>
            </select>
          </div>
        </.form>
      </section>

      <section class="space-y-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h3 class="text-sm font-semibold text-sr-ink">Wasm Plugin Dependencies</h3>
          <div class="flex items-center gap-2">
            <.ui_button
              :if={@has_unsatisfied_deps?}
              id="wizard-recheck-dependencies-btn"
              type="button"
              size="xs"
              variant="outline"
              phx-click="recheck_dependencies"
            >
              <.icon name="hero-arrow-path" class="size-3.5" /> Recheck Dependencies
            </.ui_button>
            <.ui_badge
              variant={if(@plugin_ready?, do: "success", else: "error")}
              size="xs"
            >
              {if(@plugin_ready?, do: "Ready", else: "Action Required")}
            </.ui_badge>
          </div>
        </div>

        <div
          :if={@plugin_deps == []}
          class="rounded-lg border border-sr-line bg-sr-subtle p-4 text-xs text-sr-muted"
        >
          Zero external Wasm plugin dependencies declared. Runs on built-in core evaluators and runner.
        </div>

        <div :if={@plugin_deps != []} class="space-y-2">
          <div
            :for={dep <- @plugin_deps}
            class="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-sr-line bg-sr-surface p-3 text-xs"
          >
            <div>
              <div class="font-mono font-semibold text-sr-ink">
                {dep.package_id} ({dep.version_constraint})
              </div>
              <div class="text-sr-muted">{dep.message}</div>
            </div>
            <div class="flex items-center gap-2">
              <.ui_badge
                variant={
                  case dep.status do
                    :satisfied -> "success"
                    :staged_approval_required -> "warning"
                    _ -> "error"
                  end
                }
                size="xs"
              >
                {dep.status}
              </.ui_badge>
              <.link
                :if={dep.review_path}
                href={dep.review_path}
                target="_blank"
                rel="noopener noreferrer"
                class="font-medium text-sr-brand hover:underline"
              >
                Review Plugins
              </.link>
            </div>
          </div>
        </div>
      </section>

      <section id="wizard-dashboard-dependencies-section" class="space-y-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h3 class="text-sm font-semibold text-sr-ink">Dashboard Package Dependencies</h3>
          <div class="flex items-center gap-2">
            <.ui_button
              :if={@has_stageable_bundled? and @can_stage_dashboard_packages}
              id="wizard-stage-dashboard-packages-btn"
              type="button"
              size="xs"
              variant="primary"
              phx-click="stage_dashboard_packages"
            >
              Stage Bundled Dashboards
            </.ui_button>
            <.ui_badge
              variant={if(@dashboard_ready?, do: "success", else: "error")}
              size="xs"
            >
              {if(@dashboard_ready?, do: "Ready", else: "Action Required")}
            </.ui_badge>
          </div>
        </div>

        <div
          :if={@dashboard_deps == []}
          class="rounded-lg border border-sr-line bg-sr-subtle p-4 text-xs text-sr-muted"
        >
          Zero SDK dashboard package dependencies declared.
        </div>

        <div :if={@dashboard_deps != []} class="space-y-2">
          <div
            :for={{dep, idx} <- Enum.with_index(@dashboard_deps)}
            id={"wizard-dashboard-dep-#{idx}-#{slot_dom_id(dep.dashboard_id)}"}
            data-role="dashboard-dependency-row"
            class="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-sr-line bg-sr-surface p-3 text-xs"
          >
            <div class="space-y-0.5">
              <div class="flex flex-wrap items-center gap-2">
                <span class="font-mono font-semibold text-sr-ink">
                  {dep.dashboard_id} ({dep.version_constraint})
                </span>
                <.ui_badge :if={dep.bundled?} variant="info" size="xs">Bundled</.ui_badge>
                <.ui_badge :if={dep.route_slug} variant="ghost" size="xs">
                  /{dep.route_slug}
                </.ui_badge>
              </div>
              <div class="text-sr-muted">{dep.message}</div>
            </div>
            <div class="flex items-center gap-2">
              <.ui_badge
                variant={dashboard_dep_badge_variant(dep.status)}
                size="xs"
              >
                {dashboard_dep_status_label(dep.status)}
              </.ui_badge>
              <.link
                :if={dep.review_path || dep.status != :satisfied}
                href={dashboard_dep_review_href(dep)}
                target="_blank"
                rel="noopener noreferrer"
                class="font-medium text-sr-brand hover:underline"
              >
                Review Packages
              </.link>
            </div>
          </div>
        </div>
      </section>
    </div>
    """
  end

  defp step_three_preview_and_diff(assigns) do
    plan = assigns.wizard.preview_plan || %{}
    items = build_preview_rows(plan)
    assigns = assigns |> assign(:plan, plan) |> assign(:items, items)

    ~H"""
    <div id="wizard-step-3" class="space-y-5">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div>
          <h3 class="text-sm font-semibold text-sr-ink">
            Dry-Run Reconciliation Preview ({@plan[:mode] || :install})
          </h3>
          <p class="text-xs text-sr-muted">
            Review every check, rule, and dashboard action before writing to CNPG.
          </p>
        </div>
        <.ui_badge :if={@plan[:has_diverged?]} variant="warning" size="xs">
          Diverged Resources Detected
        </.ui_badge>
      </div>

      <div
        :if={map_size(@plan[:config_values] || %{}) > 0}
        class="rounded-lg border border-sr-line bg-sr-subtle/40 p-3.5"
      >
        <div class="text-xs font-semibold text-sr-ink">Resolved Parameter Overrides</div>
        <div class="mt-2 flex flex-wrap gap-2">
          <span
            :for={{k, v} <- @plan[:config_values] || %{}}
            class="rounded border border-sr-line bg-sr-surface px-2 py-0.5 font-mono text-xs text-sr-ink"
          >
            {k}={inspect(v)}
          </span>
        </div>
      </div>

      <div class="space-y-2.5">
        <div
          :for={item <- @items}
          data-role="preview-plan-item"
          data-resource-key={item.key}
          class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-3"
        >
          <div class="flex flex-wrap items-center justify-between gap-2">
            <div>
              <div class="flex items-center gap-2">
                <.ui_badge variant="ghost" size="xs">{item.kind}</.ui_badge>
                <span class="font-mono text-xs font-semibold text-sr-ink">{item.name}</span>
              </div>
              <p :if={item.note} class="mt-1 text-xs text-sr-muted">{item.note}</p>
            </div>

            <.ui_badge variant={action_badge_variant(item.action)} size="xs">
              {item.action}
            </.ui_badge>
          </div>

          <div
            :if={item.diverged?}
            class="rounded-lg border border-amber-500/30 bg-amber-500/5 p-3 space-y-2.5"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <span class="text-xs font-medium text-amber-700 dark:text-amber-300">
                Structural customization detected. Choose reconciliation strategy:
              </span>
              <div class="flex items-center gap-2">
                <button
                  id={"decision-keep-#{item.dom_id}"}
                  type="button"
                  phx-click="wizard_set_decision"
                  phx-value-key={item.key}
                  phx-value-decision="keep_customized"
                  class={[
                    "rounded-sr-control border px-2.5 py-1 text-xs font-medium",
                    if(Map.get(@wizard.decisions, item.key, "keep_customized") == "keep_customized",
                      do: "border-sr-brand bg-sr-brand text-white",
                      else: "border-sr-line bg-sr-surface text-sr-ink"
                    )
                  ]}
                >
                  {if(item.kind == "dashboard_package",
                    do: "Keep Customized",
                    else: "Keep Forked (managed: false)"
                  )}
                </button>
                <button
                  id={"decision-reset-#{item.dom_id}"}
                  type="button"
                  phx-click="wizard_set_decision"
                  phx-value-key={item.key}
                  phx-value-decision="reset_to_upstream"
                  class={[
                    "rounded-sr-control border px-2.5 py-1 text-xs font-medium",
                    if(Map.get(@wizard.decisions, item.key) == "reset_to_upstream",
                      do: "border-sr-brand bg-sr-brand text-white",
                      else: "border-sr-line bg-sr-surface text-sr-ink"
                    )
                  ]}
                >
                  Reset to Upstream v{@pack["version"]}
                </button>
              </div>
            </div>

            <div class="grid grid-cols-1 gap-2 md:grid-cols-2">
              <div class="rounded border border-sr-line bg-sr-canvas p-2">
                <div class="mb-1 text-[11px] font-semibold text-sr-muted">Current (Local)</div>
                <pre
                  class="max-h-40 overflow-auto text-[11px] font-mono text-sr-ink"
                  phx-no-curly-interpolation
                ><%= item.current_json %></pre>
              </div>
              <div class="rounded border border-sr-line bg-sr-canvas p-2">
                <div class="mb-1 text-[11px] font-semibold text-sr-muted">
                  Upstream v{@pack["version"]}
                </div>
                <pre
                  class="max-h-40 overflow-auto text-[11px] font-mono text-sr-ink"
                  phx-no-curly-interpolation
                ><%= item.upstream_json %></pre>
              </div>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp step_four_applied(assigns) do
    result = assigns.wizard.apply_result || %{}
    assigns = assign(assigns, :result, result)

    ~H"""
    <div id="wizard-step-4" class="space-y-4">
      <div class="flex items-start gap-3 rounded-lg border border-emerald-500/30 bg-emerald-500/10 p-4">
        <.icon
          name="hero-check-circle"
          class="size-6 shrink-0 text-emerald-600 dark:text-emerald-400"
        />
        <div>
          <h3 class="text-sm font-semibold text-sr-ink">
            Solution Pack {@pack["name"]} v{@pack["version"]} Applied
          </h3>
          <p class="mt-1 text-xs text-sr-muted">
            All checks, rules, and dashboards were reconciled atomically in CNPG.
          </p>
        </div>
      </div>

      <div class="flex flex-wrap items-center gap-2">
        <.link
          navigate={~p"/settings/declarative-checks"}
          class="inline-flex items-center gap-1.5 rounded-sr-control border border-sr-line bg-sr-control px-3 py-1.5 text-xs font-medium text-sr-ink hover:bg-sr-subtle"
        >
          <.icon name="hero-squares-plus" class="size-4" /> Open Declarative Checks
        </.link>
        <.link
          navigate={~p"/settings/rules"}
          class="inline-flex items-center gap-1.5 rounded-sr-control border border-sr-line bg-sr-control px-3 py-1.5 text-xs font-medium text-sr-ink hover:bg-sr-subtle"
        >
          <.icon name="hero-bell-alert" class="size-4" /> Open Alert Rules
        </.link>
        <.link
          navigate={~p"/dashboards"}
          class="inline-flex items-center gap-1.5 rounded-sr-control border border-sr-line bg-sr-control px-3 py-1.5 text-xs font-medium text-sr-ink hover:bg-sr-subtle"
        >
          <.icon name="hero-squares-2x2" class="size-4" /> Open Dashboards
        </.link>
      </div>
    </div>
    """
  end

  defp build_preview_rows(plan) do
    checks =
      plan
      |> Map.get(:checks, Map.get(plan, "checks", []))
      |> Enum.map(&format_plan_row("check", &1))

    rules =
      plan
      |> Map.get(:rules, Map.get(plan, "rules", []))
      |> Enum.map(&format_plan_row("rule", &1))

    dashboards =
      plan
      |> Map.get(:dashboards, Map.get(plan, "dashboards", []))
      |> Enum.map(&format_plan_row("dashboard", &1))

    dashboard_packages =
      plan
      |> Map.get(:dashboard_packages, Map.get(plan, "dashboard_packages", []))
      |> Enum.map(&format_plan_row("dashboard_package", &1))

    checks ++ rules ++ dashboards ++ dashboard_packages
  end

  defp format_plan_row(kind, item) do
    key =
      Map.get(item, :key) || Map.get(item, "key") ||
        "#{kind}:#{Map.get(item, :slug) || Map.get(item, :route_slug) || Map.get(item, :name)}"

    name = format_plan_item_name(kind, item, key)
    action = Map.get(item, :action) || Map.get(item, "action") || :create
    diverged? = Map.get(item, :diverged?, Map.get(item, "diverged?", false)) == true
    dom_id = String.replace(to_string(key), ~r/[^a-zA-Z0-9_-]/, "-")

    current_json =
      case Map.get(item, :existing) || Map.get(item, "existing") do
        nil -> "{}"
        map when is_map(map) -> safe_pretty_json(map)
        _ -> "{}"
      end

    upstream_json =
      case Map.get(item, :active_doc) || Map.get(item, "active_doc") || Map.get(item, :baseline_doc) ||
             Map.get(item, :target) || Map.get(item, "target") do
        nil -> "{}"
        map when is_map(map) -> safe_pretty_json(map)
        _ -> "{}"
      end

    %{
      key: to_string(key),
      dom_id: dom_id,
      kind: kind,
      name: to_string(name),
      action: to_string(action),
      diverged?: diverged?,
      note: Map.get(item, :note) || Map.get(item, "note"),
      current_json: current_json,
      upstream_json: upstream_json
    }
  end

  defp format_plan_item_name("dashboard_package", item, key) do
    route_slug = Map.get(item, :route_slug) || Map.get(item, "route_slug")
    dashboard_id = Map.get(item, :dashboard_id) || Map.get(item, "dashboard_id")

    cond do
      is_binary(route_slug) and is_binary(dashboard_id) -> "#{route_slug} (#{dashboard_id})"
      is_binary(route_slug) -> route_slug
      is_binary(dashboard_id) -> dashboard_id
      true -> key
    end
  end

  defp format_plan_item_name(_kind, item, key) do
    Map.get(item, :slug) || Map.get(item, "slug") || Map.get(item, :name) || Map.get(item, "name") || key
  end

  defp safe_pretty_json(%{__struct__: _} = struct) do
    struct
    |> Map.from_struct()
    |> Map.drop([:__meta__, :__metadata__, :aggregates, :calculations])
    |> Map.new(fn {k, v} -> {to_string(k), inspect_safe(v)} end)
    |> Jason.encode!(pretty: true)
  end

  defp safe_pretty_json(map) when is_map(map) do
    Jason.encode!(map, pretty: true)
  rescue
    _ -> inspect(map, pretty: true)
  end

  defp inspect_safe(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp inspect_safe(v) when is_list(v), do: Enum.map(v, &inspect_safe/1)
  defp inspect_safe(%{__struct__: _} = s), do: inspect(s)
  defp inspect_safe(v) when is_map(v), do: Map.new(v, fn {k, val} -> {to_string(k), inspect_safe(val)} end)
  defp inspect_safe(v), do: to_string(v)

  defp first_unbound_slot([], _bindings), do: nil

  defp first_unbound_slot(slots, bindings) do
    bindings = bindings || %{}

    Enum.find(slots, fn slot ->
      slot["slot"] |> then(&Map.get(bindings, &1, "")) |> to_string() |> String.trim() == ""
    end) || List.first(slots)
  end

  defp slot_dom_id(slot_name) do
    slot_name
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9_-]/, "-")
  end

  defp dashboard_dep_badge_variant(:satisfied), do: "success"
  defp dashboard_dep_badge_variant(:artifact_missing), do: "error"
  defp dashboard_dep_badge_variant(:staged_approval_required), do: "warning"
  defp dashboard_dep_badge_variant(:disabled_approval_required), do: "warning"
  defp dashboard_dep_badge_variant(:conflict), do: "error"
  defp dashboard_dep_badge_variant(_), do: "error"

  defp dashboard_dep_status_label(:satisfied), do: "Satisfied"
  defp dashboard_dep_status_label(:artifact_missing), do: "Missing Renderer Artifact — Re-Stage Required"
  defp dashboard_dep_status_label(:staged_approval_required), do: "Staged — Admin Approval Required"
  defp dashboard_dep_status_label(:disabled_approval_required), do: "Disabled — Review Required"
  defp dashboard_dep_status_label(:conflict), do: "Conflict — Different Artifact Published"
  defp dashboard_dep_status_label(_), do: "Missing"

  defp dashboard_dep_review_href(%{matched_package_id: id}) when is_binary(id) and id != "" do
    "/settings/dashboards/packages/#{id}"
  end

  defp dashboard_dep_review_href(dep) do
    Map.get(dep, :review_path) || "/settings/dashboards/packages"
  end

  defp action_badge_variant("create"), do: "success"
  defp action_badge_variant("upgrade"), do: "info"
  defp action_badge_variant("keep_customized"), do: "warning"
  defp action_badge_variant("reset_to_upstream"), do: "warning"
  defp action_badge_variant("skipped_diverged"), do: "warning"
  defp action_badge_variant("skipped_detached"), do: "warning"
  defp action_badge_variant(_), do: "ghost"
end

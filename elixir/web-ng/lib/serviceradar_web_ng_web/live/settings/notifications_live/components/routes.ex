defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Routes do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Policies
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Shared
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.EdgeRouteSafety
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Predicate
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation

  def routes_tab(assigns) do
    ~H"""
    <div class="space-y-4">
      <.ui_panel>
        <:header>
          <div>
            <div class="text-sm font-semibold">Routes</div>
            <p class="text-xs text-sr-muted">
              Evaluated in ascending priority. When continue is off the first matching route wins
              and evaluation stops - the same semantics Alertmanager gives the same name.
            </p>
          </div>
          <.ui_button :if={@can_manage} size="sm" variant="primary" phx-click="new_route">
            <.icon name="hero-plus" class="size-4" /> New route
          </.ui_button>
        </:header>

        <Shared.loading_skeleton loading={@loading} />

        <div :if={not @loading} class="overflow-x-auto">
          <table class={ui_table_class(size: "sm", class: "w-full")}>
            <thead>
              <tr>
                <th scope="col">Priority</th>
                <th scope="col">Route</th>
                <th scope="col">Matches</th>
                <th scope="col">Escalation policy</th>
                <th scope="col">Schedule</th>
                <th scope="col">Cadence</th>
                <th scope="col">Continue</th>
                <th scope="col" class="text-right">Actions</th>
              </tr>
            </thead>
            <tbody id="notification-routes" phx-update="stream">
              <tr :for={{dom_id, route} <- @streams.routes} id={dom_id}>
                <td class="font-mono text-xs">{route.priority}</td>
                <td>
                  <div class="font-medium text-sr-ink">{route.name}</div>
                  <Shared.state_badge
                    label={if route.enabled, do: "Enabled", else: "Disabled"}
                    variant={if route.enabled, do: "success", else: "ghost"}
                  />
                </td>
                <td class="max-w-xs break-words text-xs text-sr-muted">
                  {Predicate.summarize(route.match_expression)}
                </td>
                <td class="text-xs">
                  <div>{policy_name(route)}</div>
                  <Shared.state_badge
                    :if={Map.has_key?(@policy_warnings, to_string(route.escalation_policy_id))}
                    label="Edge-only ladder"
                    variant="warning"
                    hint={EdgeRouteSafety.remediation()}
                  />
                </td>
                <td class="text-xs text-sr-muted">{schedule_name(route)}</td>
                <td class="text-xs text-sr-muted">
                  <div>throttle {route.throttle_seconds || "-"}s</div>
                  <div>group wait {route.group_wait_seconds}s</div>
                  <div>group interval {route.group_interval_seconds || "-"}s</div>
                  <div :if={route.dedupe_key_template}>
                    dedupe {Presentation.truncate(route.dedupe_key_template, 40)}
                  </div>
                </td>
                <td>
                  <Shared.state_badge
                    label={if route.continue, do: "Continue", else: "Terminal"}
                    variant={if route.continue, do: "info", else: "ghost"}
                  />
                </td>
                <td class="text-right">
                  <div class="inline-flex gap-1">
                    <.ui_button
                      :if={@can_manage}
                      size="xs"
                      variant="ghost"
                      phx-click="move_route"
                      phx-value-id={route.id}
                      phx-value-direction="up"
                      aria-label={"Raise priority of #{route.name}"}
                    >
                      <.icon name="hero-arrow-up" class="size-3.5" />
                    </.ui_button>
                    <.ui_button
                      :if={@can_manage}
                      size="xs"
                      variant="ghost"
                      phx-click="move_route"
                      phx-value-id={route.id}
                      phx-value-direction="down"
                      aria-label={"Lower priority of #{route.name}"}
                    >
                      <.icon name="hero-arrow-down" class="size-3.5" />
                    </.ui_button>
                    <.ui_button
                      :if={@can_manage}
                      size="xs"
                      variant="ghost"
                      phx-click="edit_route"
                      phx-value-id={route.id}
                    >
                      Edit
                    </.ui_button>
                    <.ui_button
                      :if={@can_manage}
                      size="xs"
                      variant="ghost"
                      phx-click="toggle_route"
                      phx-value-id={route.id}
                    >
                      {if route.enabled, do: "Disable", else: "Enable"}
                    </.ui_button>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.ui_panel>

      <.route_editor :if={@route_form} form={@route_form} policies={@policies} schedules={@schedules} />

      <.routing_preview preview={@preview} />

      <Policies.policies_panel
        policies={@policies}
        can_manage={@can_manage}
        channel_index={@channel_index}
        policy_warnings={@policy_warnings}
      />

      <Policies.policy_editor :if={@policy_form} form={@policy_form} channel_index={@channel_index} />
    </div>
    """
  end

  attr :form, :map, required: true
  attr :policies, :list, default: []
  attr :schedules, :list, default: []

  def route_editor(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">
            {if @form.mode == :new, do: "New route", else: "Edit route"}
          </div>
          <p class="text-xs text-sr-muted">
            Predicate fields come from the same allow-list the dispatch-time evaluator resolves, so
            a route cannot save cleanly and then match nothing.
          </p>
        </div>
        <.ui_button type="button" size="sm" variant="ghost" phx-click="cancel_route_form">
          Close
        </.ui_button>
      </:header>

      <form phx-change="validate_route" phx-submit="save_route" class="space-y-4">
        <div :if={@form[:error]} class={ui_alert_class(variant: "error")}>{@form.error}</div>

        <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Name</span>
            <input
              type="text"
              name="route[name]"
              value={@form.params["name"]}
              required
              class={ui_field_class(class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Priority</span>
            <input
              type="number"
              name="route[priority]"
              value={@form.params["priority"]}
              class={ui_field_class(class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Escalation policy</span>
            <select name="route[escalation_policy_id]" class={ui_field_class(class: "w-full")}>
              <option value="">Select a policy</option>
              <option
                :for={policy <- @policies}
                value={policy.id}
                selected={to_string(policy.id) == @form.params["escalation_policy_id"]}
              >
                {policy.name}
              </option>
            </select>
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Schedule</span>
            <select name="route[schedule_id]" class={ui_field_class(class: "w-full")}>
              <option value="">Always</option>
              <option
                :for={schedule <- @schedules}
                value={schedule.id}
                selected={to_string(schedule.id) == @form.params["schedule_id"]}
              >
                {schedule.name}
              </option>
            </select>
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Throttle seconds</span>
            <input
              type="number"
              min="0"
              name="route[throttle_seconds]"
              value={@form.params["throttle_seconds"]}
              class={ui_field_class(class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Group wait seconds</span>
            <input
              type="number"
              min="0"
              name="route[group_wait_seconds]"
              value={@form.params["group_wait_seconds"]}
              class={ui_field_class(class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Group interval seconds</span>
            <input
              type="number"
              min="0"
              name="route[group_interval_seconds]"
              value={@form.params["group_interval_seconds"]}
              class={ui_field_class(class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Dedupe key template</span>
            <input
              type="text"
              name="route[dedupe_key_template]"
              value={@form.params["dedupe_key_template"]}
              class={ui_field_class(class: "w-full")}
            />
            <span class="text-xs text-sr-muted">
              Optional override. Left blank the engine uses the existing incident identity.
            </span>
          </label>
          <label class="flex items-center gap-2 pt-6">
            <input type="hidden" name="route[continue]" value="false" />
            <input
              type="checkbox"
              name="route[continue]"
              value="true"
              checked={Shared.truthy?(@form.params["continue"])}
              class={ui_checkbox_class()}
            />
            <span class="text-sm text-sr-ink">Continue to lower priority routes</span>
          </label>
        </div>

        <div class="rounded-sr-surface border border-sr-line p-3">
          <div class="mb-2 flex flex-wrap items-center justify-between gap-2">
            <div class="text-sm font-semibold">Match expression</div>
            <label class="flex items-center gap-2 text-xs text-sr-muted">
              Combine with
              <select name="route[combinator]" class={ui_field_class(size: "xs", class: "w-24")}>
                <option value="all" selected={@form.params["combinator"] == "all"}>ALL (AND)</option>
                <option value="any" selected={@form.params["combinator"] == "any"}>ANY (OR)</option>
              </select>
            </label>
          </div>

          <div :if={@form[:raw_expression]} class={ui_alert_class(variant: "info", class: "mb-2")}>
            This route uses a nested expression the row builder cannot represent. It is shown
            read-only; editing the rows below would change what it means.
          </div>

          <div class="space-y-2">
            <div
              :for={{row, index} <- Enum.with_index(@form.rows)}
              class="grid grid-cols-1 gap-2 md:grid-cols-[minmax(0,2fr)_minmax(0,1fr)_minmax(0,2fr)_auto]"
            >
              <select
                name={"route[rows][#{index}][field]"}
                class={ui_field_class(size: "sm", class: "w-full")}
                aria-label="Predicate field"
              >
                <option
                  :for={field <- Predicate.field_options()}
                  value={field}
                  selected={field == row["field"]}
                >
                  {field}
                </option>
                <option
                  :if={row["field"] not in Predicate.field_options()}
                  value={row["field"]}
                  selected
                >
                  {row["field"]}
                </option>
              </select>
              <select
                name={"route[rows][#{index}][operator]"}
                class={ui_field_class(size: "sm", class: "w-full")}
                aria-label="Predicate operator"
              >
                <option
                  :for={operator <- Predicate.operators()}
                  value={operator}
                  selected={operator == row["operator"]}
                >
                  {operator}
                </option>
              </select>
              <input
                type="text"
                name={"route[rows][#{index}][value]"}
                value={row["value"]}
                class={ui_field_class(size: "sm", class: "w-full")}
                aria-label="Predicate value"
              />
              <.ui_button
                type="button"
                size="xs"
                variant="ghost"
                phx-click="remove_predicate_row"
                phx-value-index={index}
                aria-label="Remove predicate row"
              >
                <.icon name="hero-trash" class="size-3.5" />
              </.ui_button>
            </div>
          </div>

          <p class="mt-2 text-xs text-sr-muted">
            Free-form incident keys are matchable by prefix: {Enum.join(
              Predicate.field_prefixes(),
              ", "
            )}
          </p>

          <.ui_button
            type="button"
            size="xs"
            variant="ghost"
            class="mt-2"
            phx-click="add_predicate_row"
          >
            <.icon name="hero-plus" class="size-3.5" /> Add condition
          </.ui_button>
        </div>

        <div class="flex flex-wrap gap-2">
          <.ui_button type="submit" size="sm" variant="primary">Save route</.ui_button>
          <.ui_button type="button" size="sm" variant="neutral" phx-click="preview_routing">
            Preview evaluation
          </.ui_button>
        </div>
      </form>
    </.ui_panel>
    """
  end

  attr :preview, :map, default: nil

  def routing_preview(assigns) do
    ~H"""
    <.ui_panel :if={@preview}>
      <:header>
        <div>
          <div class="text-sm font-semibold">Evaluation preview</div>
          <p class="text-xs text-sr-muted" title={@preview[:stored_title]}>
            {@preview.description}
          </p>
        </div>
      </:header>

      <Shared.empty_state
        :if={@preview.rows == []}
        message="No route claimed the sample alert. The dispatcher would record a suppressed delivery with reason no matching route."
      />

      <ol :if={@preview.rows != []} class="space-y-2">
        <li
          :for={row <- @preview.rows}
          class="flex flex-wrap items-center gap-2 rounded-sr-control border border-sr-line px-3 py-2 text-sm"
        >
          <span class="font-mono text-xs text-sr-muted">{row.priority}</span>
          <span class="font-medium">{row.name}</span>
          <Shared.state_badge label={row.status_label} variant={row.status_variant} />
          <span class="text-xs text-sr-muted">{row.note}</span>
        </li>
      </ol>
    </.ui_panel>
    """
  end

  defp policy_name(%{escalation_policy: %{name: name}}) when is_binary(name), do: name
  defp policy_name(_route), do: "(policy unavailable)"

  defp schedule_name(%{schedule: %{name: name}}) when is_binary(name), do: name
  defp schedule_name(_route), do: "always"
end

defmodule ServiceRadarWebNGWeb.Components.PromotionRuleBuilder.View do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.Components.PromotionRuleBuilder.RuleForm, only: [stringify: 1]
  alias ServiceRadar.Logging.SecretRedaction

  @severity_options [
    {"Fatal", "fatal"},
    {"Critical", "critical"},
    {"Error", "error"},
    {"Warning", "warn"},
    {"Info", "info"},
    {"Debug", "debug"},
    {"Trace", "trace"}
  ]

  def render(assigns) do
    assigns = assign(assigns, :severity_options, @severity_options)

    ~H"""
    <%!-- Single static root: stateful LiveComponents cannot root at a function component. --%>
    <div id="rule-builder-root" class="contents">
      <.ui_modal
        id="rule_builder_modal"
        on_cancel="close"
        on_cancel_target={@myself}
      >
        <:title>
          {if @mode == :edit, do: "Edit Event Rule", else: "Create Event Rule"}
        </:title>
        <p class="text-sm text-sr-muted">
          Configure match conditions to create events from logs.
          For advanced configuration, visit <.link
            navigate="/settings/rules?tab=events"
            class="text-sr-brand hover:underline"
          >Settings → Rules</.link>.
        </p>

        <.form
          for={@form}
          id="rule-builder-form"
          phx-change="validate"
          phx-submit="save"
          phx-target={@myself}
          phx-debounce="500"
          class="space-y-4 mt-4"
        >
          <!-- Rule Name -->
          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Rule Name</span>
            </label>
            <input
              type="text"
              name="rule[name]"
              value={@form[:name].value}
              class={ui_field_class()}
              placeholder="e.g., db-writer-errors"
              required
            />
          </div>

          <div class="sr-ui-divider text-xs text-sr-muted">Match Conditions</div>

          <!-- Message Body Contains -->
          <div class="flex flex-col gap-1.5">
            <label class="flex cursor-pointer items-center justify-start gap-3">
              <input
                type="checkbox"
                name="rule[body_contains_enabled]"
                value="true"
                checked={@form[:body_contains_enabled].value}
                class={ui_checkbox_class()}
              />
              <span class="text-sm font-medium text-sr-ink">Message contains</span>
            </label>
            <input
              type="text"
              name="rule[body_contains]"
              value={@form[:body_contains].value}
              class={[
                ui_field_class(size: "sm"),
                not @form[:body_contains_enabled].value && "opacity-50"
              ]}
              placeholder="e.g., Fetch error"
              disabled={not @form[:body_contains_enabled].value}
            />
            <label class="flex items-center justify-between gap-2">
              <span class="text-xs text-sr-muted">
                Case-insensitive substring match
              </span>
            </label>
          </div>

          <!-- Severity -->
          <div class="flex flex-col gap-1.5">
            <label class="flex cursor-pointer items-center justify-start gap-3">
              <input
                type="checkbox"
                name="rule[severity_enabled]"
                value="true"
                checked={@form[:severity_enabled].value}
                class={ui_checkbox_class()}
              />
              <span class="text-sm font-medium text-sr-ink">Severity level</span>
            </label>
            <select
              name="rule[severity_text]"
              class={[
                ui_field_class(size: "sm"),
                not @form[:severity_enabled].value && "opacity-50"
              ]}
              disabled={not @form[:severity_enabled].value}
            >
              <option value="">Any severity</option>
              <%= for {label, value} <- @severity_options do %>
                <option value={value} selected={@form[:severity_text].value == value}>
                  {label}
                </option>
              <% end %>
            </select>
          </div>

          <!-- Service Name -->
          <div class="flex flex-col gap-1.5">
            <label class="flex cursor-pointer items-center justify-start gap-3">
              <input
                type="checkbox"
                name="rule[service_name_enabled]"
                value="true"
                checked={@form[:service_name_enabled].value}
                class={ui_checkbox_class()}
              />
              <span class="text-sm font-medium text-sr-ink">Service name</span>
            </label>
            <input
              type="text"
              name="rule[service_name]"
              value={@form[:service_name].value}
              class={[
                ui_field_class(size: "sm"),
                not @form[:service_name_enabled].value && "opacity-50"
              ]}
              placeholder="e.g., serviceradar-db-event-writer"
              disabled={not @form[:service_name_enabled].value}
            />
          </div>

          <!-- Attribute Match -->
          <div class="flex flex-col gap-1.5">
            <label class="flex cursor-pointer items-center justify-start gap-3">
              <input
                type="checkbox"
                name="rule[attribute_enabled]"
                value="true"
                checked={@form[:attribute_enabled].value}
                class={ui_checkbox_class()}
              />
              <span class="text-sm font-medium text-sr-ink">Attribute equals</span>
            </label>
            <div class={[
              "flex gap-2",
              not @form[:attribute_enabled].value && "opacity-50"
            ]}>
              <input
                type="text"
                name="rule[attribute_key]"
                value={@form[:attribute_key].value}
                class={ui_field_class(size: "sm", class: "flex-1")}
                placeholder="Key (e.g., error)"
                disabled={not @form[:attribute_enabled].value}
              />
              <input
                type="text"
                name="rule[attribute_value]"
                value={@form[:attribute_value].value}
                class={ui_field_class(size: "sm", class: "flex-1")}
                placeholder="Value (e.g., connection failed)"
                disabled={not @form[:attribute_enabled].value}
              />
            </div>
            <!-- Show parsed attributes as suggestions -->
            <div
              :if={@form[:parsed_attributes].value && map_size(@form[:parsed_attributes].value) > 0}
              class="mt-2"
            >
              <span class="text-xs text-sr-muted">Available attributes:</span>
              <div class="flex flex-wrap gap-1 mt-1">
                <%= for {key, value} <- flatten_for_suggestions(@form[:parsed_attributes].value) do %>
                  <button
                    type="button"
                    class="inline-flex cursor-pointer items-center rounded-full border border-sr-line bg-sr-subtle px-2 text-xs font-semibold text-sr-muted transition-colors hover:border-sr-brand/40 hover:bg-sr-brand/10 hover:text-sr-brand"
                    phx-click="select_attribute"
                    phx-value-key={key}
                    phx-value-expected={value}
                    phx-target={@myself}
                  >
                    {key}={truncate(value, 20)}
                  </button>
                <% end %>
              </div>
            </div>
          </div>

          <div class="sr-ui-divider text-xs text-sr-muted">Event Options</div>

          <!-- Auto-create Alert -->
          <div class="flex flex-col gap-1.5">
            <label class="flex cursor-pointer items-center justify-start gap-3">
              <input
                type="checkbox"
                name="rule[auto_alert]"
                value="true"
                checked={@form[:auto_alert].value}
                class={ui_checkbox_class()}
              />
              <div>
                <span class="text-sm font-medium text-sr-ink">
                  Auto-create alert for matching events
                </span>
                <p class="text-xs text-sr-muted">
                  If disabled, alerts are only created for high/critical severity events
                </p>
              </div>
            </label>
          </div>

          <!-- Rule Preview Section -->
          <div class="bg-sr-subtle/50 rounded-lg p-4 mt-4">
            <div class="flex items-center justify-between mb-2">
              <span class="text-sm font-medium">Rule Preview</span>
              <.ui_button
                type="button"
                phx-click="test_rule"
                phx-target={@myself}
                disabled={@preview_state == :loading}
                size="xs"
                variant="ghost"
              >
                <.icon :if={@preview_state != :loading} name="hero-play" class="w-4 h-4" />
                <span :if={@preview_state == :loading} class="sr-ui-spinner sr-ui-spinner-xs"></span>
                Test Rule
              </.ui_button>
            </div>

            <div :if={@preview_state == :idle} class="text-sm text-sr-muted">
              Click "Test Rule" to see how many sampled logs from the last hour match.
            </div>

            <div :if={@preview_state == :loading} class="text-sm text-sr-muted">
              Testing rule against recent logs...
            </div>

            <div :if={@preview_state == :done && @preview_result} class="space-y-2">
              <div class="flex items-center gap-2">
                <.icon name="hero-check-circle" class="w-5 h-5 text-success" />
                <span class="text-sm">
                  <strong>{@preview_result.match_count}</strong> sampled logs from the last hour match
                </span>
              </div>

              <div :if={@preview_result.sample_logs != []} class="mt-2">
                <span class="text-xs text-sr-muted">Sample matches:</span>
                <div class="mt-1 space-y-1 max-h-32 overflow-y-auto">
                  <%= for log <- @preview_result.sample_logs do %>
                    <div class="text-xs font-mono bg-sr-control/50 px-2 py-1 rounded flex gap-2">
                      <span class="text-sr-muted">
                        <.user_time
                          id={"promotion-preview-log-#{preview_log_dom_id(log)}-timestamp"}
                          value={log["timestamp"]}
                          timezone={@current_scope.user.timezone || "Etc/UTC"}
                          style={:time}
                          fallback="--:--:--"
                        />
                      </span>
                      <span class={severity_class(log["severity_text"])}>{log["severity_text"]}</span>
                      <span class="truncate">{truncate(
                        SecretRedaction.redact_text(log["body"] || log["message"]),
                        60
                      )}</span>
                    </div>
                  <% end %>
                </div>
              </div>

              <div :if={@preview_result.sample_logs == []} class="text-sm text-warning">
                No logs would match this rule. Consider adjusting your conditions.
              </div>
            </div>

            <div :if={@preview_state == :error} class="text-sm text-error">
              {@preview_error}
            </div>
          </div>

          <!-- Validation Error -->
          <div :if={@error} class={ui_alert_class("error")}>
            <.icon name="hero-exclamation-circle" class="w-5 h-5" />
            <span>{@error}</span>
          </div>

          <!-- Actions -->
          <div class="flex justify-end gap-2 pt-1">
            <.ui_button type="button" phx-click="close" phx-target={@myself} size="sm" variant="ghost">
              Cancel
            </.ui_button>
            <.ui_button type="submit" disabled={@saving} size="sm" variant="primary">
              <span :if={@saving} class="sr-ui-spinner sr-ui-spinner-xs"></span>
              <.icon :if={not @saving and @mode == :create} name="hero-plus" class="w-4 h-4" />
              <.icon :if={not @saving and @mode == :edit} name="hero-check" class="w-4 h-4" />
              {if @mode == :edit, do: "Save Changes", else: "Create Rule"}
            </.ui_button>
          </div>
        </.form>
      </.ui_modal>
    </div>
    """
  end

  defp flatten_for_suggestions(attributes) when is_map(attributes) do
    attributes
    |> Enum.flat_map(fn
      {section, values} when is_map(values) ->
        Enum.map(values, fn {k, v} -> {"#{section}.#{k}", stringify(v)} end)

      {k, v} ->
        [{k, stringify(v)}]
    end)
    |> Enum.take(10)
  end

  defp flatten_for_suggestions(_), do: []

  defp truncate(nil, _max), do: ""
  defp truncate(str, max) when byte_size(str) <= max, do: str
  defp truncate(str, max), do: String.slice(str, 0, max) <> "..."

  defp preview_log_dom_id(log) do
    identity = log["id"] || log["uid"] || log["trace_id"] || :erlang.phash2(log)

    identity
    |> to_string()
    |> String.replace(~r/[^A-Za-z0-9_-]/u, "-")
  end

  defp severity_class(severity) when is_binary(severity) do
    case String.downcase(severity) do
      s when s in ["error", "critical", "fatal"] -> "text-error"
      s when s in ["warn", "warning"] -> "text-warning"
      _ -> "text-sr-muted"
    end
  end

  defp severity_class(_), do: "text-sr-muted"
end

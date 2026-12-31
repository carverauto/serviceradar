defmodule ServiceRadarWebNGWeb.Settings.RulesLive.Index do
  @moduledoc """
  LiveView for managing log normalization, event promotion, and alert rules.

  Zen rules are evaluated in-process by core-elx during ingestion.
  """

  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.Components.PackProvenanceComponents

  alias Datasvc.KV
  alias ServiceRadar.Cluster.ClusterStatus
  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Observability.EventRule
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.Observability.ZenRule
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Components.PromotionRuleBuilder
  alias ServiceRadarWebNGWeb.Settings.Shell

  @supported_tabs ~w(logs events alerts)

  @doc "In-page tab query parameter values handled by this LiveView."
  @spec supported_tabs() :: [String.t()]
  def supported_tabs, do: @supported_tabs

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "observability.rules.update") or
         RBAC.can?(scope, "observability.rules.create") do
      loaded =
        if connected?(socket) do
          [
            zen_rules: fn -> list_zen_rules(scope) end,
            event_rules: fn -> list_event_rules(scope) end,
            stateful_rules: fn -> list_stateful_rules(scope) end
          ]
          |> Task.async_stream(
            fn {key, fun} -> {key, fun.()} end,
            max_concurrency: 3,
            ordered: true,
            timeout: :infinity
          )
          |> Map.new(fn {:ok, pair} -> pair end)
        else
          %{zen_rules: [], event_rules: [], stateful_rules: []}
        end

      socket =
        socket
        |> assign(:page_title, "Events")
        |> assign(:active_tab, "logs")
        |> assign(:alert_evaluation_mode, nil)
        |> assign(:zen_rules, loaded.zen_rules)
        |> assign(:event_rules, loaded.event_rules)
        |> assign(:stateful_rules, loaded.stateful_rules)
        |> assign(:show_stateful_rule_editor, false)
        |> assign(:editing_stateful_rule, nil)
        |> assign(:stateful_rule_error, nil)
        |> assign(:stateful_rule_form, default_stateful_rule_form())
        |> assign(:stateful_rule_fork_prompt_open, false)
        |> assign(:pending_stateful_rule_attrs, nil)
        |> assign(:show_rule_builder, false)
        |> assign(:editing_rule, nil)

      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, "You do not have access to Events rules")
       |> push_navigate(to: ~p"/settings/profile")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab =
      params
      |> Map.get("tab", "logs")
      |> normalize_tab()

    alert_evaluation_mode =
      if connected?(socket), do: ClusterStatus.alert_evaluation_mode()

    {:noreply,
     socket
     |> assign(:active_tab, tab)
     |> assign(:alert_evaluation_mode, alert_evaluation_mode)}
  end

  @impl true
  def handle_event("delete_zen", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope
    id = to_string(id)

    case Enum.find(socket.assigns.zen_rules, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, socket}

      rule ->
        case Ash.destroy(rule, action: :destroy, scope: scope) do
          :ok ->
            {:noreply,
             socket
             |> assign(:zen_rules, list_zen_rules(scope))
             |> put_flash(:info, "Rule deleted")}

          {:ok, _destroyed} ->
            {:noreply,
             socket
             |> assign(:zen_rules, list_zen_rules(scope))
             |> put_flash(:info, "Rule deleted")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to delete rule")}
        end
    end
  end

  def handle_event("toggle_zen", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope
    id = to_string(id)

    case Enum.find(socket.assigns.zen_rules, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, socket}

      rule ->
        changeset =
          Ash.Changeset.for_update(rule, :update, %{enabled: !rule.enabled}, scope: scope)

        case Ash.update(changeset) do
          {:ok, _} ->
            {:noreply,
             socket
             |> assign(:zen_rules, list_zen_rules(scope))
             |> put_flash(:info, "Rule #{if rule.enabled, do: "disabled", else: "enabled"}")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to toggle rule")}
        end
    end
  end

  def handle_event("delete_promotion", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope
    id = to_string(id)

    case Enum.find(socket.assigns.event_rules, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, socket}

      rule ->
        case Ash.destroy(rule, scope: scope) do
          :ok ->
            {:noreply,
             socket
             |> assign(:event_rules, list_event_rules(scope))
             |> put_flash(:info, "Rule deleted")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to delete rule")}
        end
    end
  end

  def handle_event("toggle_promotion", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope
    id = to_string(id)

    case Enum.find(socket.assigns.event_rules, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, socket}

      rule ->
        changeset =
          Ash.Changeset.for_update(rule, :update, %{enabled: !rule.enabled}, scope: scope)

        case Ash.update(changeset) do
          {:ok, _} ->
            {:noreply,
             socket
             |> assign(:event_rules, list_event_rules(scope))
             |> put_flash(:info, "Rule #{if rule.enabled, do: "disabled", else: "enabled"}")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to toggle rule")}
        end
    end
  end

  def handle_event("delete_stateful", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope
    id = to_string(id)

    case Enum.find(socket.assigns.stateful_rules, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, socket}

      rule ->
        case Ash.destroy(rule, action: :destroy, scope: scope) do
          :ok ->
            {:noreply,
             socket
             |> assign(:stateful_rules, list_stateful_rules(scope))
             |> put_flash(:info, "Rule deleted")}

          {:ok, _destroyed} ->
            {:noreply,
             socket
             |> assign(:stateful_rules, list_stateful_rules(scope))
             |> put_flash(:info, "Rule deleted")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to delete rule")}
        end
    end
  end

  def handle_event("edit_stateful_rule", %{"id" => id}, socket) do
    id = to_string(id)

    case Enum.find(socket.assigns.stateful_rules, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Rule not found")}

      rule ->
        {:noreply,
         socket
         |> assign(:show_stateful_rule_editor, true)
         |> assign(:editing_stateful_rule, rule)
         |> assign(:stateful_rule_error, nil)
         |> assign(:stateful_rule_form, stateful_rule_form(rule))}
    end
  end

  def handle_event("cancel_stateful_rule", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_stateful_rule_editor, false)
     |> assign(:editing_stateful_rule, nil)
     |> assign(:stateful_rule_error, nil)
     |> assign(:stateful_rule_fork_prompt_open, false)
     |> assign(:pending_stateful_rule_attrs, nil)
     |> assign(:stateful_rule_form, default_stateful_rule_form())}
  end

  def handle_event("cancel_stateful_rule_fork", _params, socket) do
    {:noreply,
     socket
     |> assign(:stateful_rule_fork_prompt_open, false)
     |> assign(:pending_stateful_rule_attrs, nil)}
  end

  def handle_event("save_stateful_rule_override", _params, socket) do
    rule = socket.assigns.editing_stateful_rule
    attrs = socket.assigns.pending_stateful_rule_attrs

    if is_map(rule) and is_map(attrs) do
      override_attrs =
        attrs
        |> Map.put(:group_by, rule.group_by || [])
        |> Map.put(:managed, true)
        |> Map.put(:parameter_overrides, build_stateful_rule_overrides(rule, attrs))

      apply_stateful_rule_update(socket, rule, override_attrs, %{})
    else
      {:noreply, assign(socket, :stateful_rule_fork_prompt_open, false)}
    end
  end

  def handle_event("confirm_stateful_rule_fork", _params, socket) do
    rule = socket.assigns.editing_stateful_rule
    attrs = socket.assigns.pending_stateful_rule_attrs

    if is_map(rule) and is_map(attrs) do
      fork_attrs =
        attrs
        |> Map.put(:managed, false)
        |> Map.put(:parameter_overrides, build_stateful_rule_overrides(rule, attrs))

      apply_stateful_rule_update(socket, rule, fork_attrs, %{})
    else
      {:noreply, assign(socket, :stateful_rule_fork_prompt_open, false)}
    end
  end

  def handle_event("change_stateful_rule", %{"stateful_rule" => params}, socket) do
    {:noreply, assign(socket, :stateful_rule_form, merge_stateful_rule_form(socket, params))}
  end

  def handle_event("save_stateful_rule", %{"stateful_rule" => params}, socket) do
    rule = socket.assigns.editing_stateful_rule

    case build_stateful_rule_attrs(params) do
      {:ok, attrs} ->
        cond do
          managed_pack_rule?(rule) and stateful_structural_change?(rule, attrs) ->
            {:noreply,
             socket
             |> assign(:stateful_rule_fork_prompt_open, true)
             |> assign(:pending_stateful_rule_attrs, attrs)}

          managed_pack_rule?(rule) ->
            override_attrs =
              Map.put(attrs, :parameter_overrides, build_stateful_rule_overrides(rule, attrs))

            apply_stateful_rule_update(socket, rule, override_attrs, params)

          true ->
            apply_stateful_rule_update(socket, rule, attrs, params)
        end

      {:error, message, merged_form} ->
        {:noreply,
         socket
         |> assign(:stateful_rule_form, merged_form)
         |> assign(:stateful_rule_error, message)}
    end
  end

  def handle_event("new_promotion_rule", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_rule_builder, true)
     |> assign(:editing_rule, nil)}
  end

  def handle_event("edit_promotion_rule", %{"id" => id}, socket) do
    id = to_string(id)

    case Enum.find(socket.assigns.event_rules, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Rule not found")}

      rule ->
        {:noreply,
         socket
         |> assign(:show_rule_builder, true)
         |> assign(:editing_rule, rule)}
    end
  end

  @impl true
  def handle_info({:rule_builder_closed}, socket) do
    {:noreply,
     socket
     |> assign(:show_rule_builder, false)
     |> assign(:editing_rule, nil)}
  end

  def handle_info({:rule_created, rule}, socket) do
    scope = socket.assigns.current_scope

    {:noreply,
     socket
     |> assign(:show_rule_builder, false)
     |> assign(:editing_rule, nil)
     |> assign(:event_rules, list_event_rules(scope))
     |> put_flash(:info, "Rule \"#{rule.name}\" created successfully")}
  end

  def handle_info({:rule_updated, rule}, socket) do
    scope = socket.assigns.current_scope

    {:noreply,
     socket
     |> assign(:show_rule_builder, false)
     |> assign(:editing_rule, nil)
     |> assign(:event_rules, list_event_rules(scope))
     |> put_flash(:info, "Rule \"#{rule.name}\" updated successfully")}
  end

  defp normalize_tab(tab) do
    case tab do
      "log" -> "logs"
      "logs" -> "logs"
      "response" -> "events"
      "events" -> "events"
      "alerts" -> "alerts"
      _ -> "logs"
    end
  end

  @impl true
  def render(assigns) do
    tabs = [
      %{
        label: "Logs",
        patch: ~p"/settings/rules?tab=logs",
        active: assigns.active_tab == "logs"
      },
      %{
        label: "Events",
        patch: ~p"/settings/rules?tab=events",
        active: assigns.active_tab == "events"
      },
      %{
        label: "Alerts",
        patch: ~p"/settings/rules?tab=alerts",
        active: assigns.active_tab == "alerts"
      }
    ]

    assigns = assign(assigns, :tabs, tabs)

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <Shell.settings_chrome
        current_path="/settings/rules"
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <div>
          <h1 class="text-2xl font-semibold text-sr-ink">Events</h1>
          <p class="text-sm text-sr-muted">
            Build a pipeline from logs to events to alerts.
          </p>
        </div>

        <div class="rounded-xl border border-sr-line bg-sr-surface p-4">
          <div class="flex flex-wrap items-center gap-4">
            <div class="flex items-center gap-3">
              <.ui_badge variant="info" size="xs">1</.ui_badge>
              <div>
                <div class="text-sm font-semibold">Logs</div>
                <div class="text-xs text-sr-muted">Normalize and enrich raw inputs.</div>
              </div>
            </div>
            <.icon name="hero-arrow-right-mini" class="w-4 h-4 text-sr-muted" />
            <div class="flex items-center gap-3">
              <.ui_badge variant="warning" size="xs">2</.ui_badge>
              <div>
                <div class="text-sm font-semibold">Events</div>
                <div class="text-xs text-sr-muted">
                  Create events from logs or metric thresholds.
                </div>
              </div>
            </div>
            <.icon name="hero-arrow-right-mini" class="w-4 h-4 text-sr-muted" />
            <div class="flex items-center gap-3">
              <.ui_badge variant="success" size="xs">3</.ui_badge>
              <div>
                <div class="text-sm font-semibold">Alerts</div>
                <div class="text-xs text-sr-muted">Escalate events with thresholds.</div>
              </div>
            </div>
          </div>
        </div>

        <.ui_tabs tabs={@tabs} />

        <div :if={@active_tab == "logs"} class="space-y-6">
          <.ui_panel>
            <:header>
              <div>
                <div class="text-sm font-semibold">Log Normalization Rules</div>
                <p class="text-xs text-sr-muted">
                  Rules processed by the Zen engine to normalize and enrich logs.
                </p>
              </div>
              <.ui_button navigate={~p"/settings/rules/zen/new"} size="sm" variant="primary">
                <.icon name="hero-plus" class="w-4 h-4" /> New Rule
              </.ui_button>
            </:header>

            <div class="sr-ui-table-shell">
              <table class={ui_table_class()}>
                <thead>
                  <tr class="text-xs uppercase tracking-wide text-sr-muted">
                    <th>Rule</th>
                    <th>Subject</th>
                    <th>Description</th>
                    <th>Order</th>
                    <th>Status</th>
                    <th></th>
                  </tr>
                </thead>
                <tbody>
                  <%= for rule <- @zen_rules do %>
                    <tr class="hover">
                      <td>
                        <div class="flex items-center gap-2">
                          <.link
                            :if={not kv_only_rule?(rule)}
                            navigate={~p"/settings/rules/zen/#{rule.id}"}
                            class="font-mono text-sm text-sr-brand hover:underline"
                          >
                            {rule.name}
                          </.link>
                          <span :if={kv_only_rule?(rule)} class="font-mono text-sm">
                            {rule.name}
                          </span>
                          <.ui_badge :if={kv_only_rule?(rule)} size="xs" variant="outline">
                            KV
                          </.ui_badge>
                        </div>
                      </td>
                      <td>
                        <.ui_badge size="sm" variant="ghost" class="font-mono">
                          {rule.subject}
                        </.ui_badge>
                      </td>
                      <td class="text-sm text-sr-muted max-w-xs truncate">
                        {rule.description}
                      </td>
                      <td class="text-sm">{rule.order}</td>
                      <td>
                        <label class="swap">
                          <input
                            type="checkbox"
                            checked={rule.enabled}
                            disabled={kv_only_rule?(rule)}
                            phx-click="toggle_zen"
                            phx-value-id={rule.id}
                          />
                          <span class="swap-on">
                            <.ui_badge size="sm" variant="success">Enabled</.ui_badge>
                          </span>
                          <span class="swap-off">
                            <.ui_badge size="sm" variant="ghost">Disabled</.ui_badge>
                          </span>
                        </label>
                      </td>
                      <td class="text-right">
                        <div class="flex justify-end gap-1">
                          <.ui_button
                            :if={not kv_only_rule?(rule)}
                            navigate={~p"/settings/rules/zen/#{rule.id}"}
                            size="xs"
                            variant="ghost"
                          >
                            <.icon name="hero-pencil-square" class="w-4 h-4" />
                          </.ui_button>
                          <.ui_button
                            :if={not kv_only_rule?(rule)}
                            navigate={~p"/settings/rules/zen/clone/#{rule.id}"}
                            size="xs"
                            variant="ghost"
                          >
                            <.icon name="hero-document-duplicate" class="w-4 h-4" />
                          </.ui_button>
                          <.ui_button
                            :if={not kv_only_rule?(rule)}
                            type="button"
                            phx-click="delete_zen"
                            phx-value-id={rule.id}
                            data-confirm="Are you sure you want to delete this rule?"
                            size="xs"
                            variant="ghost"
                            class="text-error"
                          >
                            <.icon name="hero-trash" class="w-4 h-4" />
                          </.ui_button>
                        </div>
                      </td>
                    </tr>
                  <% end %>
                  <tr :if={@zen_rules == []}>
                    <td colspan="6" class="text-center text-sr-muted py-8">
                      <div class="flex flex-col items-center gap-2">
                        <.icon name="hero-inbox" class="w-8 h-8 opacity-40" />
                        <p>No rules configured yet.</p>
                        <.ui_button navigate={~p"/settings/rules/zen/new"} size="sm" variant="primary">
                          Create your first rule
                        </.ui_button>
                      </div>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </.ui_panel>
        </div>

        <div :if={@active_tab == "events"} class="space-y-6">
          <.ui_panel>
            <:header>
              <div>
                <div class="text-sm font-semibold">Event Rules</div>
                <p class="text-xs text-sr-muted">
                  Create events from logs or metrics for downstream alerting.
                </p>
              </div>
              <.ui_button type="button" phx-click="new_promotion_rule" size="sm" variant="primary">
                <.icon name="hero-plus" class="w-4 h-4" /> New Log Rule
              </.ui_button>
            </:header>

            <div class="sr-ui-table-shell">
              <table class={ui_table_class()}>
                <thead>
                  <tr class="text-xs uppercase tracking-wide text-sr-muted">
                    <th>Rule</th>
                    <th>Source</th>
                    <th>Match Conditions</th>
                    <th>Priority</th>
                    <th>Status</th>
                    <th></th>
                  </tr>
                </thead>
                <tbody>
                  <%= for rule <- @event_rules do %>
                    <% source_type = normalize_source_type(rule.source_type) %>
                    <% editable? = source_type == "log" %>
                    <tr class="hover">
                      <td class="font-mono text-sm">{rule.name}</td>
                      <td class="text-sm max-w-xs">
                        <.event_rule_source rule={rule} />
                      </td>
                      <td class="text-sm max-w-xs">
                        <%= if source_type == "log" do %>
                          <.match_conditions_summary match={rule.match} />
                        <% else %>
                          <.metric_rule_summary source={rule.source} />
                        <% end %>
                      </td>
                      <td class="text-sm">{rule.priority}</td>
                      <td>
                        <%= if editable? do %>
                          <label class="swap">
                            <input
                              type="checkbox"
                              checked={rule.enabled}
                              phx-click="toggle_promotion"
                              phx-value-id={rule.id}
                            />
                            <span class="swap-on">
                              <.ui_badge size="sm" variant="success">Enabled</.ui_badge>
                            </span>
                            <span class="swap-off">
                              <.ui_badge size="sm" variant="ghost">Disabled</.ui_badge>
                            </span>
                          </label>
                        <% else %>
                          <.ui_badge variant={if rule.enabled, do: "success", else: "ghost"} size="xs">
                            {if rule.enabled, do: "Enabled", else: "Disabled"}
                          </.ui_badge>
                        <% end %>
                      </td>
                      <td class="text-right">
                        <div class="flex justify-end gap-1">
                          <%= if editable? do %>
                            <.ui_button
                              type="button"
                              phx-click="edit_promotion_rule"
                              phx-value-id={rule.id}
                              size="xs"
                              variant="ghost"
                            >
                              <.icon name="hero-pencil-square" class="w-4 h-4" />
                            </.ui_button>
                            <.ui_button
                              type="button"
                              phx-click="delete_promotion"
                              phx-value-id={rule.id}
                              data-confirm="Are you sure you want to delete this rule?"
                              size="xs"
                              variant="ghost"
                              class="text-error"
                            >
                              <.icon name="hero-trash" class="w-4 h-4" />
                            </.ui_button>
                          <% else %>
                            <.ui_button
                              :if={metric_rule_path(rule)}
                              navigate={metric_rule_path(rule)}
                              size="xs"
                              variant="ghost"
                            >
                              <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4" />
                            </.ui_button>
                          <% end %>
                        </div>
                      </td>
                    </tr>
                  <% end %>
                  <tr :if={@event_rules == []}>
                    <td colspan="6" class="text-center text-sr-muted py-8">
                      <div class="flex flex-col items-center gap-2">
                        <.icon name="hero-inbox" class="w-8 h-8 opacity-40" />
                        <p>No event rules configured.</p>
                        <.ui_button
                          type="button"
                          phx-click="new_promotion_rule"
                          size="sm"
                          variant="primary"
                        >
                          Create your first log rule
                        </.ui_button>
                      </div>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </.ui_panel>
        </div>

        <div :if={@active_tab == "alerts"} class="space-y-6">
          <div
            :if={not is_nil(@alert_evaluation_mode) and @alert_evaluation_mode != :active}
            data-testid="alert-rules-evaluation-not-activated"
            class="flex flex-wrap items-center justify-between gap-2 rounded-sr-surface border border-amber-500/30 bg-amber-500/10 px-4 py-3 text-xs text-amber-800 dark:text-amber-200"
          >
            <div class="flex items-center gap-2">
              <.icon name="hero-exclamation-triangle" class="size-4 shrink-0 text-amber-500" />
              <span>
                Alert evaluation is not activated (mode: <code class="font-mono">{@alert_evaluation_mode}</code>). Stateful alert rules will not evaluate until
                <code class="font-mono">core.alertEvaluation.mode</code>
                is set to <code class="font-mono">active</code>.
              </span>
            </div>
            <.link
              navigate={~p"/observability/alerts"}
              class="font-medium underline underline-offset-2"
            >
              View Alerts
            </.link>
          </div>

          <.ui_panel>
            <:header>
              <div>
                <div class="text-sm font-semibold">Alert Rules (Stateful)</div>
                <p class="text-xs text-sr-muted">
                  Escalate event patterns into alerts with thresholds and cooldowns.
                </p>
              </div>
              <.ui_button type="button" disabled size="sm" variant="primary">
                <.icon name="hero-plus" class="w-4 h-4" /> New Rule
              </.ui_button>
            </:header>

            <div class="sr-ui-table-shell">
              <table class={ui_table_class()}>
                <thead>
                  <tr class="text-xs uppercase tracking-wide text-sr-muted">
                    <th>Rule</th>
                    <th>Signal</th>
                    <th>Threshold</th>
                    <th>Status</th>
                    <th></th>
                  </tr>
                </thead>
                <tbody>
                  <%= for rule <- @stateful_rules do %>
                    <tr class="hover">
                      <td>
                        <div class="flex flex-col gap-1">
                          <span class="font-mono text-sm">{rule.name}</span>
                          <span class="text-xs text-sr-muted">{rule.description}</span>
                          <.link
                            :if={github_subscription(rule)}
                            navigate={
                              ~p"/settings/integrations/webhooks?subscription=#{github_subscription(rule)}"
                            }
                            class="link text-xs"
                          >
                            Requires the GitHub {github_subscription(rule)} webhook subscription
                          </.link>
                        </div>
                      </td>
                      <td class="text-sm">{to_string(rule.signal)}</td>
                      <td class="text-sm">
                        {rule.threshold} / {rule.window_seconds}s
                      </td>
                      <td>
                        <.ui_badge variant={if rule.enabled, do: "success", else: "ghost"} size="xs">
                          {if rule.enabled, do: "Enabled", else: "Disabled"}
                        </.ui_badge>
                      </td>
                      <td class="text-right">
                        <div class="flex justify-end gap-1">
                          <.ui_button
                            type="button"
                            phx-click="edit_stateful_rule"
                            phx-value-id={rule.id}
                            size="xs"
                            variant="ghost"
                          >
                            <.icon name="hero-pencil-square" class="w-4 h-4" />
                          </.ui_button>
                          <.ui_button
                            type="button"
                            phx-click="delete_stateful"
                            phx-value-id={rule.id}
                            data-confirm="Are you sure?"
                            size="xs"
                            variant="ghost"
                            class="text-error"
                          >
                            <.icon name="hero-trash" class="w-4 h-4" />
                          </.ui_button>
                        </div>
                      </td>
                    </tr>
                  <% end %>
                  <tr :if={@stateful_rules == []}>
                    <td colspan="5" class="text-center text-sr-muted py-8">
                      <div class="flex flex-col items-center gap-2">
                        <.icon name="hero-inbox" class="w-8 h-8 opacity-40" />
                        <p>No alert rules configured.</p>
                      </div>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </.ui_panel>
        </div>
      </Shell.settings_chrome>

      <div
        :if={@show_stateful_rule_editor}
        id="stateful_rule_modal"
        class="fixed inset-0 z-50 flex items-center justify-center bg-sr-ink/35 p-4"
      >
        <div class="w-full max-w-2xl rounded-xl border border-sr-line bg-sr-surface shadow-xl">
          <div class="flex items-center justify-between border-b border-sr-line px-6 py-4">
            <div>
              <h3 class="text-lg font-semibold">Edit Alert Rule</h3>
              <p class="text-sm text-sr-muted">
                Tune incident grouping, cooldown, and renotify behavior.
              </p>
            </div>
            <.ui_button type="button" phx-click="cancel_stateful_rule" size="sm" variant="ghost">
              <.icon name="hero-x-mark" class="w-5 h-5" />
            </.ui_button>
          </div>

          <.form
            for={to_form(@stateful_rule_form, as: :stateful_rule)}
            id="stateful-rule-form"
            phx-change="change_stateful_rule"
            phx-submit="save_stateful_rule"
            class="space-y-6 px-6 py-5"
          >
            <.pack_provenance_banner
              :if={@editing_stateful_rule}
              pack_id={Map.get(@editing_stateful_rule, :pack_id)}
              pack_version={Map.get(@editing_stateful_rule, :pack_version)}
              managed={Map.get(@editing_stateful_rule, :managed, false)}
              resource_kind="alert rule"
            />

            <div :if={@stateful_rule_error} class={ui_alert_class(variant: "error", class: "text-sm")}>
              {@stateful_rule_error}
            </div>

            <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
              <label class="flex flex-col gap-1.5">
                <span class="text-xs font-medium text-sr-ink font-medium">Rule</span>
                <input
                  type="text"
                  value={@editing_stateful_rule && @editing_stateful_rule.name}
                  class={ui_field_class(size: "sm", class: "w-full")}
                  disabled
                />
              </label>

              <label class="flex flex-col gap-1.5">
                <span class="text-xs font-medium text-sr-ink font-medium">Enabled</span>
                <select
                  name="stateful_rule[enabled]"
                  class={ui_field_class(size: "sm", class: "w-full")}
                >
                  <option value="true" selected={@stateful_rule_form["enabled"] == "true"}>
                    Enabled
                  </option>
                  <option value="false" selected={@stateful_rule_form["enabled"] == "false"}>
                    Disabled
                  </option>
                </select>
              </label>
            </div>

            <label class="flex flex-col gap-1.5">
              <span class="text-xs font-medium text-sr-ink font-medium">Group By</span>
              <input
                type="text"
                name="stateful_rule[group_by]"
                value={@stateful_rule_form["group_by"]}
                class={ui_field_class(size: "sm", class: "w-full")}
                placeholder="rule, hostname"
              />
              <span class="text-xs text-sr-muted">
                Comma-separated event fields used to decide whether a new event updates the current incident.
              </span>
            </label>

            <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
              <label class="flex flex-col gap-1.5">
                <span class="text-xs font-medium text-sr-ink font-medium">Cooldown (seconds)</span>
                <input
                  type="number"
                  min="1"
                  name="stateful_rule[cooldown_seconds]"
                  value={@stateful_rule_form["cooldown_seconds"]}
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </label>

              <label class="flex flex-col gap-1.5">
                <span class="text-xs font-medium text-sr-ink font-medium">Renotify (seconds)</span>
                <input
                  type="number"
                  min="0"
                  name="stateful_rule[renotify_seconds]"
                  value={@stateful_rule_form["renotify_seconds"]}
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </label>
            </div>

            <div class="flex items-center justify-end gap-2">
              <.ui_button type="button" phx-click="cancel_stateful_rule" size="sm" variant="ghost">
                Cancel
              </.ui_button>
              <.ui_button type="submit" size="sm" variant="primary">
                Save Alert Rule
              </.ui_button>
            </div>
          </.form>
        </div>
      </div>

      <!-- Rule Builder Modal -->
      <.live_component
        :if={@show_rule_builder}
        module={PromotionRuleBuilder}
        id="rule-builder"
        rule={@editing_rule}
        current_scope={@current_scope}
      />

      <.pack_fork_confirmation_modal
        id="stateful-rule-fork-modal"
        open={Map.get(assigns, :stateful_rule_fork_prompt_open, false)}
        resource_label="alert rule"
        pack_id={@editing_stateful_rule && Map.get(@editing_stateful_rule, :pack_id)}
        pack_version={@editing_stateful_rule && Map.get(@editing_stateful_rule, :pack_version)}
        allow_override_save={true}
        on_save_override="save_stateful_rule_override"
        on_confirm_fork="confirm_stateful_rule_fork"
        on_cancel="cancel_stateful_rule_fork"
      />
    </Layouts.app>
    """
  end

  defp github_subscription(%{match: %{"attribute_equals" => %{"provider" => "github", "event_type" => event}}})
       when is_binary(event) do
    if event in ServiceRadar.Webhooks.GitHub.events(), do: event
  end

  defp github_subscription(_), do: nil

  defp managed_pack_rule?(rule) when is_map(rule) do
    Map.get(rule, :managed) == true and is_binary(Map.get(rule, :pack_id)) and
      Map.get(rule, :pack_id) != ""
  end

  defp managed_pack_rule?(_), do: false

  defp stateful_structural_change?(rule, attrs) do
    Enum.sort(rule.group_by || []) != Enum.sort(Map.get(attrs, :group_by, rule.group_by || []))
  end

  defp build_stateful_rule_overrides(rule, attrs) do
    existing = Map.get(rule, :parameter_overrides) || %{}

    existing
    |> Map.put("enabled", Map.get(attrs, :enabled, rule.enabled))
    |> Map.put("cooldown_seconds", Map.get(attrs, :cooldown_seconds, rule.cooldown_seconds))
    |> Map.put("renotify_seconds", Map.get(attrs, :renotify_seconds, rule.renotify_seconds))
  end

  defp apply_stateful_rule_update(socket, rule, attrs, params) do
    scope = socket.assigns.current_scope
    changeset = Ash.Changeset.for_update(rule, :update, attrs, scope: scope)

    case Ash.update(changeset) do
      {:ok, updated_rule} ->
        {:noreply,
         socket
         |> assign(:stateful_rules, list_stateful_rules(scope))
         |> assign(:show_stateful_rule_editor, false)
         |> assign(:editing_stateful_rule, nil)
         |> assign(:stateful_rule_error, nil)
         |> assign(:stateful_rule_fork_prompt_open, false)
         |> assign(:pending_stateful_rule_attrs, nil)
         |> assign(:stateful_rule_form, default_stateful_rule_form())
         |> put_flash(:info, "Rule \"#{updated_rule.name}\" updated successfully")}

      {:error, error} ->
        {:noreply,
         socket
         |> assign(:stateful_rule_form, merge_stateful_rule_form(socket, params))
         |> assign(:stateful_rule_fork_prompt_open, false)
         |> assign(:stateful_rule_error, format_error(error))}
    end
  end

  defp list_zen_rules(scope) do
    db_rules =
      ZenRule
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.sort([:subject, :order, :name])
      |> Ash.read(scope: scope)
      |> unwrap_page()

    db_keys = MapSet.new(db_rules, &zen_rule_key/1)

    kv_rules =
      "agents/"
      |> list_kv_zen_rules()
      |> Enum.reject(&(zen_rule_key(&1) in db_keys))

    Enum.sort_by(db_rules ++ kv_rules, &{&1.subject, &1.order || 0, &1.name})
  end

  defp list_kv_zen_rules(prefix) do
    case KV.list_keys(prefix, timeout: 2_000) do
      {:ok, keys} ->
        index_orders = kv_index_orders(keys)

        keys
        |> Enum.reject(&String.ends_with?(&1, "/_rules.json"))
        |> Enum.flat_map(&kv_zen_rule(&1, index_orders))

      _ ->
        []
    end
  end

  defp kv_index_orders(keys) do
    keys
    |> Enum.filter(&String.ends_with?(&1, "/_rules.json"))
    |> Enum.reduce(%{}, fn key, acc ->
      with {:ok, value, _revision} <- KV.get(key, timeout: 2_000),
           {:ok, decoded} <- Jason.decode(value),
           [fallback_agent_id, fallback_stream_name, fallback_subject, "_rules.json"] <-
             parse_kv_rule_key(key),
           rules when is_list(rules) <- Map.get(decoded, "rules") do
        agent_id = Map.get(decoded, "agent_id", fallback_agent_id)
        stream_name = Map.get(decoded, "stream_name", fallback_stream_name)
        subject = Map.get(decoded, "subject", fallback_subject)

        Enum.reduce(rules, acc, fn rule, orders ->
          name = Map.get(rule, "key")
          order = Map.get(rule, "order", 0)

          if is_binary(name) do
            Map.put(orders, {agent_id, stream_name, subject, name}, order)
          else
            orders
          end
        end)
      else
        _ -> acc
      end
    end)
  end

  defp kv_zen_rule(key, index_orders) do
    with [agent_id, stream_name, subject, filename] <- parse_kv_rule_key(key),
         name = Path.basename(filename, ".json"),
         {:ok, value, revision} <- KV.get(key, timeout: 2_000),
         {:ok, compiled_jdm} <- Jason.decode(value) do
      [
        %{
          id: "kv:" <> Base.url_encode64(key, padding: false),
          name: name,
          description: "Runtime rule loaded from KV",
          enabled: true,
          order: Map.get(index_orders, {agent_id, stream_name, subject, name}, 0),
          stream_name: stream_name,
          subject: subject,
          template: name,
          compiled_jdm: compiled_jdm,
          kv_revision: revision,
          agent_id: agent_id,
          kv_only?: true
        }
      ]
    else
      _ -> []
    end
  end

  defp parse_kv_rule_key(key) do
    case String.split(key, "/", parts: 5) do
      ["agents", agent_id, stream_name, subject, filename] ->
        [agent_id, stream_name, subject, filename]

      _ ->
        :error
    end
  end

  defp zen_rule_key(rule), do: {rule.agent_id, rule.stream_name, rule.subject, rule.name}
  defp kv_only_rule?(%{kv_only?: true}), do: true
  defp kv_only_rule?(_rule), do: false

  defp list_event_rules(scope) do
    EventRule
    |> Ash.Query.for_read(:read, %{})
    |> Ash.Query.sort([:source_type, :priority, :name])
    |> Ash.read(scope: scope)
    |> unwrap_page()
  end

  defp list_stateful_rules(scope) do
    StatefulAlertRule
    |> Ash.Query.for_read(:read, %{})
    |> Ash.read(scope: scope)
    |> unwrap_page()
  end

  defp unwrap_page({:ok, %Ash.Page.Keyset{results: results}}), do: results
  defp unwrap_page({:ok, %Ash.Page.Offset{results: results}}), do: results
  defp unwrap_page({:ok, results}) when is_list(results), do: results
  defp unwrap_page(_), do: []

  defp default_stateful_rule_form do
    %{
      "enabled" => "true",
      "group_by" => "",
      "cooldown_seconds" => "300",
      "renotify_seconds" => "21600"
    }
  end

  defp stateful_rule_form(rule) do
    %{
      "enabled" => if(rule.enabled, do: "true", else: "false"),
      "group_by" => Enum.join(rule.group_by || [], ", "),
      "cooldown_seconds" => to_string(rule.cooldown_seconds || 300),
      "renotify_seconds" => to_string(rule.renotify_seconds || 21_600)
    }
  end

  defp merge_stateful_rule_form(socket, params) do
    Map.merge(socket.assigns.stateful_rule_form, params)
  end

  defp build_stateful_rule_attrs(params) do
    merged_form = Map.merge(default_stateful_rule_form(), params)

    with {:ok, group_by} <- parse_group_by(merged_form["group_by"]),
         {:ok, cooldown_seconds} <-
           parse_positive_int(merged_form["cooldown_seconds"], "Cooldown"),
         {:ok, renotify_seconds} <-
           parse_non_negative_int(merged_form["renotify_seconds"], "Renotify") do
      {:ok,
       %{
         enabled: merged_form["enabled"] != "false",
         group_by: group_by,
         cooldown_seconds: cooldown_seconds,
         renotify_seconds: renotify_seconds
       }}
    else
      {:error, message} -> {:error, message, merged_form}
    end
  end

  defp parse_group_by(value) when is_binary(value) do
    keys =
      value
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    if keys == [] do
      {:error, "Group By must include at least one field"}
    else
      {:ok, keys}
    end
  end

  defp parse_group_by(_value), do: {:error, "Group By must include at least one field"}

  defp parse_positive_int(value, label) do
    case Integer.parse(to_string(value || "")) do
      {parsed, ""} when parsed > 0 -> {:ok, parsed}
      _ -> {:error, "#{label} must be a positive integer"}
    end
  end

  defp parse_non_negative_int(value, label) do
    case Integer.parse(to_string(value || "")) do
      {parsed, ""} when parsed >= 0 -> {:ok, parsed}
      _ -> {:error, "#{label} must be zero or greater"}
    end
  end

  defp format_error(%{errors: errors}) when is_list(errors) do
    Enum.map_join(errors, "; ", &format_error/1)
  end

  defp format_error(%{message: message}) when is_binary(message), do: message
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error(reason), do: inspect(reason)

  # Component to display match conditions summary
  attr(:match, :map, default: nil)
  attr(:rule, :map, required: true)

  defp event_rule_source(assigns) do
    %{rule: rule} = assigns
    label = if normalize_source_type(rule.source_type) == "metric", do: "Metric", else: "Log"
    details = event_rule_source_details(rule)
    assigns = assign(assigns, %{label: label, details: details})

    ~H"""
    <div class="flex flex-col gap-1">
      <.ui_badge size="xs" variant={if(@label == "Metric", do: "info", else: "ghost")}>
        {@label}
      </.ui_badge>
      <span class="text-xs text-sr-muted">{@details}</span>
    </div>
    """
  end

  attr(:source, :map, default: %{})

  defp metric_rule_summary(assigns) do
    metric = source_value(assigns.source, "metric") || "metric"
    assigns = assign(assigns, :metric, metric)

    ~H"""
    <.ui_badge size="xs" variant="ghost">threshold: {@metric}</.ui_badge>
    """
  end

  defp match_conditions_summary(assigns) do
    conditions = build_conditions_list(assigns.match)
    assigns = assign(assigns, :conditions, conditions)

    ~H"""
    <div class="flex flex-wrap gap-1">
      <%= if @conditions == [] do %>
        <span class="text-sr-muted">No conditions</span>
      <% else %>
        <%= for {icon, label} <- @conditions do %>
          <.ui_badge size="xs" variant="ghost">
            <.icon name={icon} class="w-3 h-3" />
            {label}
          </.ui_badge>
        <% end %>
      <% end %>
    </div>
    """
  end

  defp build_conditions_list(nil), do: []
  defp build_conditions_list(match) when map_size(match) == 0, do: []

  defp build_conditions_list(match) when is_map(match) do
    conditions = []

    conditions =
      if match["body_contains"] do
        body = SecretRedaction.redact_text(match["body_contains"])
        [{"hero-chat-bubble-bottom-center", "body: #{truncate(body, 15)}"} | conditions]
      else
        conditions
      end

    conditions =
      if match["severity_text"] do
        [{"hero-exclamation-triangle", "severity: #{match["severity_text"]}"} | conditions]
      else
        conditions
      end

    conditions =
      if match["service_name"] do
        [{"hero-server", "service: #{truncate(match["service_name"], 15)}"} | conditions]
      else
        conditions
      end

    conditions =
      if match["subject_prefix"] do
        [{"hero-envelope", "subject: #{truncate(match["subject_prefix"], 15)}"} | conditions]
      else
        conditions
      end

    conditions =
      if is_map(match["attribute_equals"]) and map_size(match["attribute_equals"]) > 0 do
        count = map_size(match["attribute_equals"])
        [{"hero-tag", "#{count} attr#{if count > 1, do: "s", else: ""}"} | conditions]
      else
        conditions
      end

    Enum.reverse(conditions)
  end

  defp truncate(str, max) when is_binary(str) and byte_size(str) > max do
    String.slice(str, 0, max) <> "..."
  end

  defp truncate(str, _max), do: str

  defp event_rule_source_details(rule) do
    source = rule.source || %{}

    case normalize_source_type(rule.source_type) do
      "metric" ->
        device_id = source_value(source, "device_id") || "unknown device"
        interface_uid = source_value(source, "interface_uid") || "unknown interface"
        metric = source_value(source, "metric")

        details =
          [device_id, interface_uid, metric]
          |> Enum.reject(&is_nil/1)
          |> Enum.map_join(" • ", &to_string/1)

        if details == "", do: "metric rule", else: details

      _ ->
        "log pattern"
    end
  end

  defp normalize_source_type(type) when is_atom(type), do: Atom.to_string(type)
  defp normalize_source_type(type) when is_binary(type), do: type
  defp normalize_source_type(_), do: "log"

  defp metric_rule_path(rule) do
    source = rule.source || %{}
    device_id = source_value(source, "device_id")
    interface_uid = source_value(source, "interface_uid")

    if device_id && interface_uid do
      ~p"/devices/#{device_id}/interfaces/#{interface_uid}"
    end
  end

  defp source_value(source, "device_id") when is_map(source) do
    Map.get(source, "device_id") || Map.get(source, :device_id)
  end

  defp source_value(source, "interface_uid") when is_map(source) do
    Map.get(source, "interface_uid") || Map.get(source, :interface_uid)
  end

  defp source_value(source, "metric") when is_map(source) do
    Map.get(source, "metric") || Map.get(source, :metric)
  end

  defp source_value(source, key) when is_map(source), do: Map.get(source, key)
end

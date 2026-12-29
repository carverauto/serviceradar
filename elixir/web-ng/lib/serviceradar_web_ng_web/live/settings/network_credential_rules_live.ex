defmodule ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive do
  @moduledoc """
  Network credential rules settings.
  """

  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.Components.AgentPicker

  alias Phoenix.HTML.Form
  alias ServiceRadar.Credentials.CredentialRuleConsumers
  alias ServiceRadar.Credentials.CredentialSecretBuilder
  alias ServiceRadar.Credentials.CredentialUsePolicy
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialRulePreview
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Credentials.PluginAssignmentMaterializer
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Plugins.ConfigSchema
  alias ServiceRadar.Plugins.IntegrationCatalog
  alias ServiceRadar.Plugins.IntegrationDescriptor
  alias ServiceRadar.Plugins.ProducerSchedule
  alias ServiceRadar.Plugins.SRQLInputResolver
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.PluginConfigForm
  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.CredentialFieldComponents
  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.CredentialInventoryComponents
  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.CredentialManagement
  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.EventCollection
  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.EventMode
  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.Prefill
  alias ServiceRadarWebNGWeb.Settings.Shell

  require Ash.Query

  @current_path "/settings/networks/credentials"
  @tls_policies ~w(verify skip_verify)a
  # The choice in a rule's credential list that opens the form for a new one.
  @new_secret_option "new"

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    if can_manage?(scope) do
      {:ok,
       socket
       |> assign(:page_title, "Credentials and Rules")
       |> assign(:current_path, @current_path)
       |> assign(:inventory_query, "")
       |> assign(:unused_only, false)
       |> assign(:rules, [])
       |> assign(:secrets, [])
       |> assign(:focused_credential_id, nil)
       |> assign(:credential_usage_by_id, %{})
       |> assign(:credential_modal, nil)
       |> assign(:credential_form, nil)
       |> assign(:credential_descriptor, nil)
       |> assign(:credential_modal_usage, :unavailable)
       |> assign(:credential_action_error, nil)
       |> assign(:credential_field_errors, %{})
       |> assign(:secret_options, [])
       |> assign(:secret_names, %{})
       |> assign(:integration_profiles, %{})
       |> assign(:integration_schedules, %{})
       |> assign(:agents, [])
       |> assign(:agent_query, nil)
       |> assign(:loading?, true)
       |> assign(:form_mode, nil)
       |> assign(:editing_rule, nil)
       |> assign(:rule_preview, nil)
       |> assign(:expanded_rule_id, nil)
       |> assign(:rule_consumers, nil)
       |> assign(:secret_form, nil)
       |> assign(:secret_descriptor, nil)
       |> assign(:secret_field_errors, %{})
       |> assign(:secret_return_on_save?, false)
       |> assign(:prefill_context, nil)
       |> assign(:rule_form, rule_form(default_rule_params()))}
    else
      {:ok,
       socket
       |> put_flash(:error, "Not authorized to manage credential rules")
       |> redirect(to: ~p"/settings/profile")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      socket
      |> assign(:current_path, @current_path)
      |> assign(:form_mode, socket.assigns.live_action)
      |> assign(:agent_query, nil)

    if connected?(socket) do
      Phoenix.PubSub.subscribe(ServiceRadar.PubSub, "producer_schedule:updated")
      {:noreply, load_page(socket, params)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:producer_schedule_updated, updated_schedule}, socket) do
    updated_schedules =
      Map.new(socket.assigns.integration_schedules, fn {rule_id, schedule} ->
        if schedule.id == updated_schedule.id do
          {rule_id, updated_schedule}
        else
          {rule_id, schedule}
        end
      end)

    {:noreply, assign(socket, :integration_schedules, updated_schedules)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_event("filter_inventory", %{"query" => query} = params, socket) do
    {:noreply, assign(socket, inventory_query: query, unused_only: params["unused"] == "true")}
  end

  def handle_event("clear_inventory", _, socket) do
    {:noreply, assign(socket, inventory_query: "", unused_only: false)}
  end

  def handle_event("save_rule", %{"credential_rule" => params}, socket) do
    case normalize_rule_params(params, socket.assigns.integration_profiles) do
      {:ok, attrs} ->
        descriptor = credential_method(socket.assigns.integration_profiles, attrs.provider, attrs.auth_method)
        secret = Enum.find(socket.assigns.secrets, &(&1.id == attrs.secret_id))

        if secret &&
             (secret_matches_rule?(secret, attrs.provider, descriptor) or
                current_binding?(socket.assigns.editing_rule, attrs.provider, attrs.auth_method, attrs.secret_id)) do
          save_rule(socket, attrs)
        else
          {:noreply, put_flash(socket, :error, "Choose a credential matching the provider and authentication method.")}
        end

      {:error, message} ->
        {:noreply,
         socket
         |> assign(:rule_form, rule_form(params))
         |> put_flash(:error, message)}
    end
  end

  def handle_event("close_rule_form", _params, socket), do: {:noreply, push_navigate(socket, to: @current_path)}

  def handle_event("change_rule", %{"credential_rule" => params} = event, socket) do
    normalized = normalize_rule_form_params(params, socket.assigns.integration_profiles)

    compatible =
      secret_options_for(
        socket.assigns.secrets,
        normalized["provider"],
        normalized["auth_method"],
        socket.assigns.editing_rule,
        socket.assigns.integration_profiles
      )

    params =
      if Enum.any?(compatible, fn {_label, id} -> id == normalized["secret_id"] end),
        do: normalized,
        else: Map.put(normalized, "secret_id", "")

    socket = assign(socket, :rule_form, rule_form(params))

    # Only when just chosen: the browser may still show it after a cancel.
    if event["_target"] == ["credential_rule", "secret_id"] and normalized["secret_id"] == @new_secret_option,
      do: handle_event("new_rule_secret", %{}, socket),
      else: {:noreply, socket}
  end

  def handle_event("open_agent_picker", _params, socket), do: {:noreply, assign(socket, :agent_query, "")}

  def handle_event("agent_picker_search", %{"query" => query}, socket),
    do: {:noreply, assign(socket, :agent_query, query)}

  def handle_event("close_agent_picker", _params, socket), do: {:noreply, assign(socket, :agent_query, nil)}

  def handle_event("agent_picker_select", %{"uid" => uid}, socket) do
    params = Map.put(socket.assigns.rule_form.params, "scope_value", uid)
    {:noreply, assign(socket, agent_query: nil, rule_form: rule_form(params))}
  end

  def handle_event("disable_rule", %{"id" => id}, socket) do
    update_enabled(socket, id, :disable, "Credential rule disabled")
  end

  def handle_event("enable_rule", %{"id" => id}, socket) do
    update_enabled(socket, id, :enable, "Credential rule enabled")
  end

  def handle_event("run_integration_now", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case Map.get(socket.assigns.integration_schedules, to_string(id)) do
      %ProducerSchedule{} = schedule ->
        case schedule
             |> Ash.Changeset.for_update(:run_now, %{}, scope: scope)
             |> Ash.update(scope: scope) do
          {:ok, updated} ->
            {:noreply,
             socket
             |> put_flash(:info, "Inventory refresh dispatched")
             |> assign(
               :integration_schedules,
               Map.put(socket.assigns.integration_schedules, to_string(id), updated)
             )}

          {:error, _reason} ->
            {:noreply, put_flash(socket, :error, "Inventory refresh could not be dispatched")}
        end

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The plugin schedule is not provisioned yet; wait for credential reconciliation"
         )}
    end
  end

  def handle_event("preview_rule", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    with %NetworkCredentialRule{} = rule <-
           Enum.find(socket.assigns.rules, &(to_string(&1.id) == to_string(id))),
         {:ok, preview} <-
           NetworkCredentialRulePreview.preview_rule(rule,
             resolver: credential_preview_resolver(),
             query_opts: [scope: scope],
             other_rules: socket.assigns.rules,
             sample_limit: 5
           ) do
      effective =
        PluginAssignmentMaterializer.dry_run_rule(rule,
          resolver: credential_preview_resolver(),
          query_opts: [scope: scope],
          target_limit: 50
        )

      {:noreply, assign(socket, :rule_preview, %{rule: rule, preview: preview, effective: effective})}
    else
      nil ->
        {:noreply, put_flash(socket, :error, "Credential rule not found")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Preview failed: #{format_error(reason)}")}
    end
  end

  def handle_event("close_preview", _params, socket) do
    {:noreply, assign(socket, :rule_preview, nil)}
  end

  def handle_event("toggle_consumers", %{"id" => id}, socket) do
    if to_string(socket.assigns.expanded_rule_id) == to_string(id) do
      {:noreply,
       socket
       |> assign(:expanded_rule_id, nil)
       |> assign(:rule_consumers, nil)}
    else
      case CredentialRuleConsumers.list_for_rule(to_string(id)) do
        {:ok, consumers} ->
          {:noreply,
           socket
           |> assign(:expanded_rule_id, to_string(id))
           |> assign(:rule_consumers, consumers)}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to load consumers: #{format_error(reason)}")}
      end
    end
  end

  def handle_event("new_rule_secret", _params, socket) do
    provider = form_string(socket.assigns.rule_form, :provider)
    auth_method = form_string(socket.assigns.rule_form, :auth_method)

    case credential_method(socket.assigns.integration_profiles, provider, auth_method) do
      nil ->
        {:noreply, put_flash(socket, :error, "Credential descriptor is no longer available")}

      descriptor ->
        {:noreply, open_descriptor_secret_form(socket, descriptor)}
    end
  end

  def handle_event("new_descriptor_secret", %{"provider" => provider, "method" => method}, socket) do
    case credential_method(socket.assigns.integration_profiles, provider, method) do
      nil ->
        {:noreply, put_flash(socket, :error, "Credential descriptor is no longer available")}

      descriptor ->
        {:noreply, open_descriptor_secret_form(socket, descriptor)}
    end
  end

  def handle_event("close_secret_form", _params, socket) do
    {:noreply, close_secret_form(socket)}
  end

  # Re-renders the form for the choice just made: picking a security level
  # decides which SNMPv3 fields exist. Only non-secret values are kept.
  def handle_event("change_secret", %{"credential_secret" => params}, socket) do
    params = sanitize_secret_form_params(params, socket.assigns.secret_descriptor)

    {:noreply,
     socket
     |> assign(:secret_form, secret_form(params))
     |> assign(:secret_field_errors, %{})}
  end

  def handle_event("save_secret", %{"credential_secret" => params}, socket) do
    case normalize_secret_params(params, socket.assigns.integration_profiles) do
      {:ok, attrs} ->
        save_secret(socket, attrs)

      {:error, message, field_errors} ->
        params = sanitize_secret_form_params(params, socket.assigns.secret_descriptor)

        {:noreply,
         socket
         |> assign(:secret_form, secret_form(params))
         |> assign(:secret_field_errors, field_errors)
         |> put_flash(:error, message)}
    end
  end

  def handle_event("edit_credential", %{"id" => id}, socket) do
    open_credential_modal(socket, :edit, id)
  end

  def handle_event("rotate_credential", %{"id" => id}, socket) do
    open_credential_modal(socket, :rotate, id)
  end

  def handle_event("delete_credential", %{"id" => id}, socket) do
    open_credential_modal(socket, :delete, id)
  end

  def handle_event("close_credential_modal", _params, socket) do
    {:noreply, clear_credential_modal(socket)}
  end

  def handle_event("save_credential_details", %{"credential_details" => params}, socket) do
    id = Map.get(params, "id", "")

    case CredentialManagement.edit_details(socket.assigns.current_scope, id, params) do
      {:ok, _updated} ->
        {:noreply,
         socket
         |> clear_credential_modal()
         |> put_flash(:info, "Credential details saved")
         |> reload_page_data()}

      {:error, :not_authorized} ->
        {:noreply, credential_action_unauthorized(socket)}

      {:error, :credential_not_found} ->
        {:noreply,
         socket
         |> clear_credential_modal()
         |> put_flash(:error, "Credential not found")
         |> reload_page_data()}

      {:error, :credential_managed_by_control_plane} ->
        {:noreply,
         socket
         |> clear_credential_modal()
         |> put_flash(:error, "Managed by ServiceRadar Cloud — credential is read-only")}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(
           :credential_form,
           credential_details_form(%{
             "id" => id,
             "name" => Map.get(params, "name", ""),
             "description" => Map.get(params, "description", "")
           })
         )
         |> assign(:credential_action_error, "Credential details could not be saved")}
    end
  end

  def handle_event("change_credential_rotation", %{"credential_rotation" => params}, socket) do
    id = if is_binary(params["id"]), do: params["id"], else: ""

    {:noreply,
     socket
     |> assign(:credential_form, credential_rotation_form(socket, id, params["fields"]))
     |> assign(:credential_field_errors, %{})}
  end

  def handle_event("save_credential_rotation", %{"credential_rotation" => params}, socket) do
    id = if is_binary(params["id"]), do: params["id"], else: ""
    save_credential_rotation(socket, id, Map.get(params, "fields", %{}))
  end

  def handle_event("confirm_delete_credential", %{"credential_delete" => params}, socket) do
    id = Map.get(params, "id", "")
    confirmation_id = Map.get(params, "confirmation_id", "")

    case CredentialManagement.delete(
           socket.assigns.current_scope,
           id,
           confirmation_id
         ) do
      {:ok, _deleted} ->
        {:noreply,
         socket
         |> clear_credential_modal()
         |> put_flash(:info, "Credential permanently deleted")
         |> push_patch(to: ~p"/settings/networks/credentials")}

      {:error, :not_authorized} ->
        {:noreply, credential_action_unauthorized(socket)}

      {:error, :credential_not_found} ->
        {:noreply,
         socket
         |> clear_credential_modal()
         |> put_flash(:error, "Credential not found")
         |> reload_page_data()}

      {:error, :credential_confirmation_mismatch} ->
        {:noreply,
         socket
         |> assign(:credential_form, credential_delete_form(id))
         |> assign(:credential_action_error, "Type the exact credential ID to confirm deletion")}

      {:error, :credential_managed_by_control_plane} ->
        {:noreply,
         socket
         |> clear_credential_modal()
         |> put_flash(:error, "Managed by ServiceRadar Cloud — credential is read-only")}

      {:error, :credential_in_use, context} ->
        {:noreply, show_delete_block(socket, context, "Credential is still in use")}

      {:error, :credential_usage_unavailable, context} ->
        {:noreply,
         show_delete_block(
           socket,
           context,
           "Usage is unavailable; the credential was not deleted"
         )}

      {:error, :credential_in_use} ->
        reopen_delete_after_race(socket, id)

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:credential_form, credential_delete_form(id))
         |> assign(:credential_action_error, "Credential could not be deleted")}
    end
  end

  defp inventory_matches?(values, query) do
    Enum.any?(values, fn value ->
      value |> to_string() |> String.downcase() |> String.contains?(query)
    end)
  end

  @impl true
  def render(assigns) do
    query = assigns.inventory_query |> String.trim() |> String.downcase()

    unused =
      Enum.filter(
        assigns.secrets,
        &CredentialInventoryComponents.unused?(&1, assigns.credential_usage_by_id)
      )

    credentials =
      for secret <- if(assigns.unused_only, do: unused, else: assigns.secrets),
          inventory_matches?(
            [
              secret.name,
              secret.provider,
              secret.username,
              get_in(assigns.integration_profiles, [secret.provider, "label"])
            ],
            query
          ),
          do: secret

    rules =
      for rule <- assigns.rules,
          inventory_matches?(
            [rule.name, rule.provider, format_scope(rule), assigns.secret_names[rule.secret_id]],
            query
          ),
          do: rule

    assigns =
      assigns
      |> assign(results: credentials, matching_rules: rules, unused_count: length(unused))
      |> assign(:provider_options, provider_options(assigns.integration_profiles))
      |> assign(:integration_profile_list, rule_profile_list(assigns.integration_profiles))
      |> assign(:credential_method_list, credential_method_list(assigns.integration_profiles))

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <Shell.settings_chrome
        current_path={@current_path}
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <section class="min-w-0 space-y-4 [overflow-wrap:anywhere]">
          <div class="flex flex-wrap items-center justify-between gap-3">
            <div>
              <h1 class="text-xl font-semibold">Credentials and Rules</h1>
              <p class="mt-1 text-sm text-sr-muted">
                Each rule connects one credential to a set of targets.
              </p>
            </div>
            <div class="sr-credential-creation relative flex flex-wrap gap-2 ml-auto justify-end">
              <.ui_button
                :if={RBAC.can?(@current_scope, "devices.import")}
                id="credentials-bulk-import-cameras-button"
                navigate={~p"/devices?import=cameras"}
                size="sm"
                variant="outline"
              >
                <.icon name="hero-arrow-up-tray" class="size-4" /> Bulk Import Cameras
              </.ui_button>
              <.ui_dropdown align="end" menu_class="w-60 max-w-60 max-h-[45dvh] overflow-y-auto">
                <:trigger>
                  <.ui_button type="button" size="sm" variant="ghost">New Credential</.ui_button>
                </:trigger>
                <:item :for={descriptor <- @credential_method_list}>
                  <button
                    type="button"
                    phx-click="new_descriptor_secret"
                    phx-value-provider={descriptor.provider}
                    phx-value-method={descriptor.method["id"]}
                  >
                    {descriptor.profile["label"]} · {descriptor.method["label"]}
                  </button>
                </:item>
                <:item :if={@credential_method_list == []}>
                  <span class="px-2 py-1 text-sm text-sr-muted">
                    Import and approve an integration package first
                  </span>
                </:item>
              </.ui_dropdown>
              <.ui_dropdown align="end" menu_class="w-60 max-w-60 max-h-[45dvh] overflow-y-auto">
                <:trigger>
                  <.ui_button type="button" size="sm" variant="primary">New Rule</.ui_button>
                </:trigger>
                <:item :for={profile <- @integration_profile_list}>
                  <.link navigate={
                    ~p"/settings/networks/credentials/new?provider=#{profile["provider"]}"
                  }>
                    {profile["label"]}
                  </.link>
                </:item>
                <:item :if={@integration_profile_list == []}>
                  <span class="px-2 py-1 text-sm text-sr-muted">
                    No approved integration descriptors
                  </span>
                </:item>
              </.ui_dropdown>
            </div>
          </div>

          <form
            id="credential-filter"
            phx-change="filter_inventory"
            phx-submit="filter_inventory"
            class="flex flex-wrap items-center gap-3 text-sm"
          >
            <input
              type="search"
              name="query"
              value={@inventory_query}
              phx-debounce="200"
              class="input input-sm min-w-0 max-w-full flex-1 basis-60"
              aria-label="Search credentials and rules"
              placeholder="Search credentials and rules"
            />
            <label class="flex items-center gap-2">
              <input
                type="checkbox"
                name="unused"
                value="true"
                class="checkbox checkbox-sm"
                checked={@unused_only}
                disabled={@credential_usage_by_id == :unavailable}
              />
              No consumers ({if @credential_usage_by_id == :unavailable,
                do: "unknown",
                else: @unused_count})
            </label>
            <button
              :if={@unused_only or @inventory_query != ""}
              type="button"
              class="link"
              phx-click="clear_inventory"
            >Reset</button>
            <a :if={!@unused_only} href="#credential-rules" class="link">Rules ({length(
              @matching_rules
            )})</a>
          </form>
          <p :if={@unused_only} class="text-sm text-sr-muted">
            Review these credentials before deletion. ServiceRadar checks assignments and active grants again when you delete.
          </p>
          <CredentialInventoryComponents.credential_inventory_table
            rule_methods={rule_methods(@secrets, @integration_profiles)}
            loading?={@loading?}
            secrets={@results}
            focused_credential_id={@focused_credential_id}
            integration_profiles={@integration_profiles}
            usage_by_id={@credential_usage_by_id}
          />

          <div :if={!@unused_only}>
            <div id="credential-rules" class="space-y-1 pt-2 scroll-mt-24">
              <h2 class="text-base font-semibold">Credential Rules</h2>
              <p class="text-sm text-sr-muted">
                Scoped rules bind a reusable credential to eligible targets and consumers.
              </p>
            </div>

            <div class="rounded-lg border border-sr-line bg-sr-surface">
              <div class="sr-credential-list">
                <table class={ui_table_class(size: "sm", fixed: true)}>
                  <thead>
                    <tr>
                      <th>Rule</th>
                      <th>Scope</th>
                      <th>Runtime</th>
                      <th class="text-right">Actions</th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr :if={@loading?}>
                      <td colspan="4" class="py-8 text-center text-sm text-sr-muted">
                        Loading credential rules.
                      </td>
                    </tr>
                    <tr :if={!@loading? and @matching_rules == []}>
                      <td colspan="4" class="py-8 text-center text-sm text-sr-muted">
                        No credential rules found.
                      </td>
                    </tr>
                    <%= for rule <- @matching_rules do %>
                      <tr>
                        <td>
                          <div class="font-medium">{rule.name}</div>
                          <div class="text-xs text-sr-muted">
                            {rule.provider} · {format_purposes(rule)}
                          </div>
                          <div class="mt-1 text-xs">
                            Credential ·
                            <.link
                              class="link"
                              navigate={
                                ~p"/settings/networks/credentials?credential_id=#{rule.secret_id}"
                              }
                            >
                              {Map.get(@secret_names, rule.secret_id, "Credential unavailable")}
                            </.link>
                          </div>
                        </td>
                        <td data-label="Scope">
                          {format_scope(rule)}
                          <div class="text-xs text-sr-muted">Priority {rule.priority}</div>
                          <span class={[
                            "badge badge-sm",
                            if(rule.enabled, do: "badge-success", else: "badge-ghost")
                          ]}>
                            {if rule.enabled, do: "Enabled", else: "Disabled"}
                          </span>
                        </td>
                        <td data-label="Runtime">
                          <span class={[
                            "inline-flex rounded-full px-2 py-0.5 text-xs font-semibold",
                            runtime_badge_class(rule, @integration_profiles, @integration_schedules)
                          ]}>
                            {runtime_label(rule, @integration_profiles, @integration_schedules)}
                          </span>
                          <div class="mt-1 text-xs text-sr-muted">
                            <span class="sr-only">Last activity</span>
                            <.runtime_status
                              rule={rule}
                              profiles={@integration_profiles}
                              schedules={@integration_schedules}
                              timezone={@current_scope.user.timezone || "Etc/UTC"}
                            />
                          </div>
                        </td>
                        <td>
                          <div class="flex flex-wrap justify-end gap-1">
                            <.ui_button
                              :if={
                                scheduled_integration_provider?(rule.provider, @integration_profiles)
                              }
                              type="button"
                              size="xs"
                              variant="ghost"
                              phx-click="run_integration_now"
                              phx-value-id={rule.id}
                              disabled={!Map.has_key?(@integration_schedules, to_string(rule.id))}
                            >
                              Run Now
                            </.ui_button>
                            <.ui_button
                              :if={
                                !scheduled_integration_provider?(rule.provider, @integration_profiles)
                              }
                              type="button"
                              size="xs"
                              variant="ghost"
                              phx-click="preview_rule"
                              phx-value-id={rule.id}
                            >
                              Preview
                            </.ui_button>
                            <.ui_button
                              type="button"
                              size="xs"
                              variant="ghost"
                              phx-click="toggle_consumers"
                              phx-value-id={rule.id}
                            >
                              Consumers
                            </.ui_button>
                            <.ui_button
                              navigate={~p"/settings/networks/credentials/#{rule.id}/edit"}
                              size="xs"
                              variant="ghost"
                            >
                              Edit
                            </.ui_button>
                            <.ui_button
                              :if={rule.enabled}
                              type="button"
                              size="xs"
                              variant="ghost"
                              phx-click="disable_rule"
                              phx-value-id={rule.id}
                            >
                              Disable
                            </.ui_button>
                            <.ui_button
                              :if={!rule.enabled}
                              type="button"
                              size="xs"
                              variant="ghost"
                              phx-click="enable_rule"
                              phx-value-id={rule.id}
                            >
                              Enable
                            </.ui_button>
                          </div>
                        </td>
                      </tr>
                      <tr :if={@expanded_rule_id == to_string(rule.id)} class="bg-sr-subtle/40">
                        <td colspan="4">
                          <.rule_consumers_panel
                            consumers={@rule_consumers}
                            rule_id={rule.id}
                            timezone={@current_scope.user.timezone || "Etc/UTC"}
                          />
                        </td>
                      </tr>
                    <% end %>
                  </tbody>
                </table>
              </div>
            </div>
          </div>
        </section>

        <.rule_form_modal
          :if={@form_mode in [:new, :edit]}
          form={@rule_form}
          mode={@form_mode}
          secrets={@secrets}
          provider_options={@provider_options}
          integration_profiles={@integration_profiles}
          agents={@agents}
          editing_rule={@editing_rule}
          prefill_context={@prefill_context}
        />

        <.agent_picker_modal
          :if={@agent_query && @form_mode in [:new, :edit]}
          open
          title="Select the agent this rule applies to"
          agents={@agents}
          selected={form_string(@rule_form, :scope_value)}
          query={@agent_query}
          show_netperf_filter={false}
        />

        <.rule_preview_modal :if={@rule_preview} rule_preview={@rule_preview} />
        <.secret_form_modal
          :if={@secret_form}
          form={@secret_form}
          descriptor={@secret_descriptor}
          field_errors={@secret_field_errors}
          prefill_context={@prefill_context}
        />
        <CredentialInventoryComponents.credential_action_modal
          :if={@credential_modal}
          modal={@credential_modal}
          form={@credential_form}
          descriptor={@credential_descriptor}
          usage={@credential_modal_usage}
          error={@credential_action_error}
          field_errors={@credential_field_errors}
        />
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  attr(:form, :map, required: true)
  attr(:descriptor, :map, default: nil)
  attr(:field_errors, :map, default: %{})
  attr(:prefill_context, :map, default: nil)

  defp secret_form_modal(assigns) do
    assigns =
      assigns
      |> assign(:secret_kind, form_string(assigns.form, :kind))
      |> assign(
        :secret_title,
        descriptor_secret_title(assigns.descriptor) ||
          secret_form_title(form_string(assigns.form, :kind))
      )

    ~H"""
    <dialog
      id="network-credential-secret-form-modal"
      class="sr-ui-modal sr-ui-modal-open"
      phx-hook="DialogTopLayer"
      data-cancel="close_secret_form"
      data-static-backdrop="true"
    >
      <div class="sr-ui-modal-box sr-ui-modal-box-lg rounded-lg">
        <div class="mb-4 flex items-center justify-between">
          <h2 class="text-lg font-semibold">{@secret_title}</h2>
          <.ui_button type="button" phx-click="close_secret_form" size="sm" variant="ghost">
            Close
          </.ui_button>
        </div>

        <Prefill.context_banner
          id="credential-secret-prefill-banner"
          context={@prefill_context}
        />

        <.form
          for={@form}
          id="credential-secret-form"
          phx-change="change_secret"
          phx-submit="save_secret"
          class="space-y-4"
        >
          <input type="hidden" name={@form[:kind].name} value={@secret_kind} />

          <div :if={@secret_kind == "descriptor" and @descriptor} class="space-y-4">
            <input
              type="hidden"
              name="credential_secret[provider]"
              value={@descriptor.provider}
            />
            <input
              type="hidden"
              name="credential_secret[auth_method]"
              value={@descriptor.method["id"]}
            />

            <p :if={@descriptor.method["description"]} class="text-sm text-sr-muted">
              {@descriptor.method["description"]}
            </p>

            <div class="grid gap-4 md:grid-cols-2">
              <.input field={@form[:name]} label="Name" required />
              <CredentialFieldComponents.descriptor_fields
                method={@descriptor.method}
                form_name="credential_secret"
                values={secret_form_field_values(@form, @descriptor)}
                errors={@field_errors}
              />
            </div>

            <.input field={@form[:description]} type="textarea" label="Description" />
          </div>

          <div class="sr-ui-modal-action">
            <.ui_button type="button" phx-click="close_secret_form" size="sm" variant="ghost">
              Cancel
            </.ui_button>
            <.ui_button type="submit" size="sm" variant="primary">Save</.ui_button>
          </div>
        </.form>
      </div>
    </dialog>
    """
  end

  attr(:consumers, :map, default: nil)
  attr(:rule_id, :any, required: true)
  attr(:timezone, :string, required: true)

  defp rule_consumers_panel(assigns) do
    ~H"""
    <div class="space-y-2 p-2 text-xs">
      <%= cond do %>
        <% is_nil(@consumers) -> %>
          <p class="text-sr-muted">Loading consumers.</p>
        <% @consumers.total == 0 -> %>
          <p class="text-sr-muted">
            No materialized plugin assignments yet — the reconciler has not produced assignments
            for this rule. Check that the rule is enabled and that its scope, purposes, and
            target query match connected agents.
          </p>
        <% true -> %>
          <p class="text-sr-muted">
            Materializes {@consumers.total} assignment(s)
            ({@consumers.enabled_count} enabled) across {length(@consumers.agent_uids)} agent(s).
            Last materialized
            <.user_time
              id={"settings-network-credential-rule-#{@rule_id}-last-materialized-at"}
              value={@consumers.last_materialized_at}
              timezone={@timezone}
              style={:compact}
              fallback="never"
            />.
          </p>
          <div class="sr-credential-list rounded-lg border border-sr-line bg-sr-surface">
            <table class="table table-xs table-fixed w-full">
              <thead>
                <tr>
                  <th>Agent</th>
                  <th>Plugin</th>
                  <th>Purpose</th>
                  <th>Status</th>
                  <th>Last Materialized</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={consumer <- @consumers.consumers}>
                  <td data-label="Agent" class="font-mono">{consumer.agent_uid}</td>
                  <td data-label="Plugin" class="font-mono">
                    {consumer.plugin_id}
                    <%= if consumer.plugin_version do %>
                      <span class="badge badge-sm badge-ghost ml-1">v{consumer.plugin_version}</span>
                    <% end %>
                  </td>
                  <td data-label="Purpose">{consumer.purpose}</td>
                  <td data-label="Status">
                    <span class={[
                      "badge badge-sm",
                      if(consumer.enabled, do: "badge-success", else: "badge-ghost")
                    ]}>
                      {if consumer.enabled, do: "enabled", else: "disabled"}
                    </span>
                  </td>
                  <td data-label="Last Materialized">
                    <.user_time
                      id={
                        "settings-network-credential-rule-#{dom_id_segment(@rule_id)}-consumer-#{dom_id_segment(consumer.agent_uid)}-#{dom_id_segment(consumer.plugin_id)}-#{dom_id_segment(consumer.purpose)}-last-materialized-at"
                      }
                      value={consumer.last_materialized_at}
                      timezone={@timezone}
                      style={:compact}
                      fallback="never"
                    />
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
      <% end %>
    </div>
    """
  end

  attr(:rule_preview, :map, required: true)

  defp rule_preview_modal(assigns) do
    ~H"""
    <dialog
      id="network-credential-rule-preview-modal"
      class="sr-ui-modal sr-ui-modal-open"
      phx-hook="DialogTopLayer"
      data-cancel="close_preview"
    >
      <div class="sr-ui-modal-box sr-ui-modal-box-xl rounded-lg">
        <div class="mb-4 flex items-center justify-between">
          <h2 class="text-lg font-semibold">Target Preview</h2>
          <.ui_button type="button" phx-click="close_preview" size="sm" variant="ghost">
            Close
          </.ui_button>
        </div>

        <div class="space-y-4">
          <div class="grid gap-3 md:grid-cols-4">
            <div class="rounded-lg border border-sr-line p-3">
              <div class="text-xs text-sr-muted">Matched</div>
              <div class="text-xl font-semibold">{@rule_preview.preview.matched_devices}</div>
            </div>
            <div class="rounded-lg border border-sr-line p-3">
              <div class="text-xs text-sr-muted">In Scope</div>
              <div class="text-xl font-semibold">{@rule_preview.preview.scoped_devices}</div>
            </div>
            <div class="rounded-lg border border-sr-line p-3">
              <div class="text-xs text-sr-muted">Agents</div>
              <div class="text-xl font-semibold">{length(@rule_preview.preview.agents)}</div>
            </div>
            <div class="rounded-lg border border-sr-line p-3">
              <div class="text-xs text-sr-muted">Conflicts</div>
              <div class="text-xl font-semibold">{length(@rule_preview.preview.conflicts)}</div>
            </div>
          </div>

          <div class="grid gap-4 lg:grid-cols-2">
            <section class="space-y-2">
              <h3 class="text-sm font-semibold">Agent Distribution</h3>
              <div class="sr-credential-list rounded-lg border border-sr-line">
                <table class={ui_table_class(size: "sm", fixed: true)}>
                  <thead>
                    <tr>
                      <th>Agent</th>
                      <th class="text-right">Devices</th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr :if={@rule_preview.preview.agents == []}>
                      <td colspan="2" class="py-4 text-center text-sm text-sr-muted">
                        No in-scope agents.
                      </td>
                    </tr>
                    <tr :for={agent <- @rule_preview.preview.agents}>
                      <td data-label="Agent">{agent.agent_id}</td>
                      <td data-label="Devices" class="text-right">{agent.device_count}</td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </section>

            <section class="space-y-2">
              <h3 class="text-sm font-semibold">Sample Devices</h3>
              <div class="sr-credential-list rounded-lg border border-sr-line">
                <table class={ui_table_class(size: "sm", fixed: true)}>
                  <thead>
                    <tr>
                      <th>Device</th>
                      <th>Address</th>
                      <th>Agent</th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr :if={@rule_preview.preview.sample_devices == []}>
                      <td colspan="3" class="py-4 text-center text-sm text-sr-muted">
                        No in-scope devices.
                      </td>
                    </tr>
                    <tr :for={device <- @rule_preview.preview.sample_devices}>
                      <td data-label="Device">{device_label(device)}</td>
                      <td data-label="Address">{device_address(device)}</td>
                      <td data-label="Agent">{device_agent(device)}</td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </section>
          </div>

          <section :if={@rule_preview.preview.conflicts != []} class="space-y-2">
            <h3 class="text-sm font-semibold text-error">Credential Conflicts</h3>
            <div class="sr-credential-list rounded-lg border border-error/30">
              <table class={ui_table_class(size: "sm", fixed: true)}>
                <thead>
                  <tr>
                    <th>Rule</th>
                    <th>Priority</th>
                    <th class="text-right">Overlapping Devices</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={conflict <- @rule_preview.preview.conflicts}>
                    <td data-label="Rule">{conflict.rule_id}</td>
                    <td data-label="Priority">{conflict.priority}</td>
                    <td data-label="Overlapping Devices" class="text-right">
                      {conflict.overlapping_devices}
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>

          <section class="space-y-2">
            <h3 class="text-sm font-semibold">Effective Inputs (dry run)</h3>
            <%= case Map.get(@rule_preview, :effective) do %>
              <% {:ok, effective} -> %>
                <p class="text-xs text-sr-muted">
                  {effective.targets.total} target(s) resolved from the rule's SRQL query
                  <span :if={effective.targets.truncated?}>
                    (showing first {length(effective.targets.sample)})
                  </span>
                  — secret references shown as-is; secret material is never resolved or displayed.
                </p>
                <div
                  :for={entry <- effective.purposes}
                  class="rounded-lg border border-sr-line p-3 space-y-2"
                >
                  <div class="flex flex-wrap items-center gap-2 text-xs">
                    <span class="badge badge-ghost badge-sm">{entry.purpose}</span>
                    <span class="font-mono">{entry.plugin_id}</span>
                    <span class="font-mono text-sr-muted">{entry.policy_id}</span>
                    <span :if={!entry.package_found?} class="badge badge-warning badge-sm">
                      no approved package
                    </span>
                    <span class="text-sr-muted">
                      every {entry.interval_seconds}s, timeout {entry.timeout_seconds}s
                    </span>
                  </div>
                  <pre class="max-h-64 whitespace-pre-wrap overflow-y-auto [overflow-wrap:anywhere] rounded bg-sr-subtle/60 p-2 text-[11px] font-mono"><%= encode_json(entry.params_template) %></pre>
                </div>
                <div
                  :if={effective.targets.sample != []}
                  class="sr-credential-list rounded-lg border border-sr-line"
                >
                  <table class="table table-xs table-fixed w-full">
                    <thead>
                      <tr>
                        <th>Target</th>
                        <th>Address</th>
                        <th>Agent</th>
                      </tr>
                    </thead>
                    <tbody>
                      <tr :for={device <- effective.targets.sample}>
                        <td data-label="Target">{device_label(device)}</td>
                        <td data-label="Address">{device_address(device)}</td>
                        <td data-label="Agent">{device_agent(device)}</td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              <% {:error, reason} -> %>
                <p class="text-xs text-error">Dry run failed: {format_error(reason)}</p>
              <% _ -> %>
                <p class="text-xs text-sr-muted">Dry run unavailable.</p>
            <% end %>
          </section>
        </div>
      </div>
    </dialog>
    """
  end

  attr(:form, :map, required: true)
  attr(:mode, :atom, required: true)
  attr(:secrets, :list, required: true)
  attr(:provider_options, :list, required: true)
  attr(:integration_profiles, :map, required: true)
  attr(:agents, :list, required: true)
  attr(:editing_rule, :any, default: nil)
  attr(:prefill_context, :map, default: nil)

  defp rule_form_modal(assigns) do
    assigns =
      assigns
      |> assign(:scope_type_value, form_string(assigns.form, :scope_type))
      |> assign(:provider_value, form_string(assigns.form, :provider))
      |> assign(:auth_method_value, form_string(assigns.form, :auth_method))

    integration_profile = Map.get(assigns.integration_profiles, assigns.provider_value)
    auth_descriptor = credential_method_descriptor(integration_profile, assigns.auth_method_value)
    rule_controls = profile_rule_controls(integration_profile)
    tls_policies = effective_tls_policies(auth_descriptor)
    ssh_host_key_policies = descriptor_values(auth_descriptor, "ssh_host_key_policies")

    assigns =
      assigns
      |> assign(:integration_profile, integration_profile)
      |> assign(:plugin_integration?, scheduled_integration_profile?(integration_profile))
      |> assign(:plugin_config_params, form_plugin_config(assigns.form))
      |> assign(
        :provider_auth_methods,
        provider_auth_methods(assigns.provider_value, assigns.integration_profiles)
      )
      |> assign(
        :provider_purposes,
        provider_purposes(assigns.provider_value, assigns.integration_profiles)
      )
      |> assign(
        :provider_scope_types,
        provider_scope_types(assigns.provider_value, assigns.integration_profiles)
      )
      |> assign(:show_ssh_policy?, ssh_host_key_policies != [])
      |> assign(:show_auto_discovery?, Map.get(rule_controls, "auto_discovery_enabled", false))
      |> assign(:show_collect_events?, EventCollection.supported?(integration_profile))
      |> assign(:show_event_mode?, EventMode.supported?(integration_profile))
      |> assign(:show_controller_host?, Map.get(rule_controls, "controller_host", false))
      |> assign(:controller_host_label, controller_host_label(integration_profile))
      |> assign(:show_allowed_ports?, Map.get(rule_controls, "allowed_ports", false))
      |> assign(:show_target_query?, Map.get(rule_controls, "target_query", false))
      |> assign(
        :show_tls_policy?,
        Map.get(rule_controls, "transport", false) and ssh_host_key_policies == []
      )
      |> assign(:new_secret_option, @new_secret_option)
      |> assign(:provider_tls_policies, tls_policies)
      |> assign(:provider_ssh_host_key_policies, ssh_host_key_policies)
      |> assign(
        :secret_options_for_rule,
        secret_options_for(
          assigns.secrets,
          assigns.provider_value,
          assigns.auth_method_value,
          assigns.editing_rule,
          assigns.integration_profiles
        )
      )

    ~H"""
    <dialog
      id="network-credential-rule-form-modal"
      class="sr-ui-modal sr-ui-modal-open"
      phx-hook="DialogTopLayer"
      data-cancel="close_rule_form"
      data-static-backdrop="true"
    >
      <div class="sr-ui-modal-box sr-ui-modal-box-xl rounded-lg">
        <div class="mb-4 flex items-center justify-between">
          <h2 class="text-lg font-semibold">
            {if @mode == :new, do: "New Credential Rule", else: "Edit Credential Rule"}
          </h2>
          <.ui_button navigate={~p"/settings/networks/credentials"} size="sm" variant="ghost">
            Close
          </.ui_button>
        </div>

        <Prefill.context_banner
          :if={@mode == :new}
          id="credential-rule-prefill-banner"
          context={@prefill_context}
          show_provider_warning?
        />

        <.form
          for={@form}
          id="credential-rule-form"
          phx-change="change_rule"
          phx-submit="save_rule"
          class="space-y-4"
        >
          <div
            :if={@integration_profile}
            class="rounded-lg border border-info/20 bg-info/10 p-3 text-sm text-sr-ink/90"
          >
            {@integration_profile["description"] || @integration_profile["label"]} Credentials are
            resolved by the trusted host and delivered only through scoped runtime grants.
          </div>
          <div
            :if={@plugin_integration?}
            class="rounded-lg border border-warning/30 bg-warning/10 p-3 text-sm text-sr-ink/90 space-y-2"
          >
            <p class="font-medium">Do not assign this plugin from Admin → Plugin Packages.</p>
            <p>
              Pick the agent in <span class="font-medium">Scope Value</span> below. Saving this
              rule creates the assignment and the inventory schedule. Put the service-account
              username and password in a credential on this page, not in package approval and
              not on Assign to Agent.
            </p>
          </div>
          <div
            :if={@provider_value == "unifi-protect"}
            class="rounded-lg border border-info/20 bg-info/10 p-3 text-sm text-sr-ink/90 space-y-2"
          >
            <p>
              Do not put the Protect password on the plugin assignment form. Create an API key
              secret (preferred) or a local-account secret, then this rule materializes it into
              the UniFi Protect camera plugins.
            </p>
            <p>
              The plugin talks to UniFi OS, not each camera: login at <span class="font-mono">https://&lt;controller&gt;/api/auth/login</span>,
              Protect bootstrap at <span class="font-mono">https://&lt;controller&gt;/proxy/protect/api/bootstrap</span>,
              RTSP/RTSPS relay on port 7447 (sometimes 7441). Create the key in UniFi OS under
              Settings → Control Plane → Integrations.
            </p>
          </div>

          <div class="grid gap-4 md:grid-cols-2">
            <.input field={@form[:name]} label="Name" required />
            <.input
              field={@form[:provider]}
              type="select"
              label="Provider"
              options={@provider_options}
              required
            />
            <.input field={@form[:priority]} type="number" label="Priority" min="0" required />
            <.input
              field={@form[:auth_method]}
              type="select"
              label="Auth Method"
              options={enum_options(@provider_auth_methods)}
              required
            />

            <div class="space-y-2">
              <.input
                field={@form[:secret_id]}
                type="select"
                label="Credential"
                options={
                  @secret_options_for_rule ++ [{"+ Add new credential...", @new_secret_option}]
                }
                prompt="Select a saved credential"
                required
              />
              <.ui_button
                id="credential-rule-new-secret"
                type="button"
                size="sm"
                variant="outline"
                phx-click="new_rule_secret"
              >
                <.icon name="hero-plus" class="size-4" /> New credential
              </.ui_button>
            </div>
            <fieldset class="rounded-lg border border-base-300 p-3 md:col-span-2">
              <legend class="px-1 text-sm font-medium">Purpose</legend>
              <input type="hidden" name="credential_rule[purposes][]" value="" />
              <div class="grid gap-2 sm:grid-cols-2">
                <label
                  :for={purpose <- @provider_purposes}
                  class="flex items-center gap-2 rounded-md border border-base-300 bg-sr-surface px-3 py-2 text-sm"
                >
                  <input
                    type="checkbox"
                    name="credential_rule[purposes][]"
                    value={to_string(purpose)}
                    checked={to_string(purpose) in form_purposes(@form)}
                    class="checkbox checkbox-sm"
                  />
                  <span class="font-mono">{to_string(purpose)}</span>
                </label>
              </div>
            </fieldset>
            <fieldset
              :if={"console_access" in form_purposes(@form)}
              class="fieldset rounded-lg border border-base-300 p-3 md:col-span-2"
            >
              <legend class="fieldset-legend px-1">Console credential users</legend>
              <p class="label mb-2">
                At least one exact role, user/IdP subject, or IdP group is required. Selectors are
                combined with OR; ServiceRadar rechecks them when the console stream attaches.
              </p>
              <div class="grid gap-3 md:grid-cols-3">
                <.input
                  field={@form[:credential_use_roles]}
                  label="Allowed roles"
                  placeholder="admin"
                />
                <.input
                  field={@form[:credential_use_principals]}
                  label="Allowed users or subjects"
                  placeholder="user UUID, IdP subject"
                />
                <.input
                  field={@form[:credential_use_groups]}
                  label="Allowed IdP groups"
                  placeholder="pve-console-operators"
                />
              </div>
              <p class="label">Separate multiple selectors with commas or new lines.</p>
            </fieldset>
            <.input
              :if={!@plugin_integration?}
              field={@form[:scope_type]}
              type="select"
              label="Scope Type"
              options={enum_options(@provider_scope_types)}
              required
            />
            <input
              :if={@plugin_integration?}
              type="hidden"
              name={@form[:scope_type].name}
              value={List.first(@provider_scope_types)}
            />
            <input
              :if={@plugin_integration?}
              type="hidden"
              name={@form[:tls_policy].name}
              value="verify"
            />
            <.agent_picker_field
              :if={@scope_type_value == "agent" and @agents != []}
              id="credential-rule-agent"
              label="Scope Value"
              field_name={@form[:scope_value].name}
              selected={form_string(@form, :scope_value)}
              target_key="scope_value"
              agents_by_uid={Map.new(@agents, &{&1.uid, &1})}
            />
            <.input
              :if={@scope_type_value != "agent" or @agents == []}
              field={@form[:scope_value]}
              label="Scope Value"
              placeholder={scope_value_placeholder(@scope_type_value)}
              required
            />
            <div :if={@show_controller_host?} class="space-y-2 md:col-span-2">
              <.input
                field={@form[:controller_host]}
                label={@controller_host_label}
                placeholder="controller.example.com or 10.0.0.1"
              />
              <p class="text-xs text-sr-muted">
                The management host this integration authenticates against, not one of the
                devices behind it. Hostname, IP, or <span class="font-mono">https://10.0.0.1</span>
                all work; ServiceRadar strips the URL down to the host. Leave blank only when
                the target query already resolves that host.
              </p>
            </div>
            <.input
              :if={@show_tls_policy?}
              field={@form[:tls_policy]}
              type="select"
              label="TLS Policy"
              options={enum_options(@provider_tls_policies)}
              required
            />
            <div :if={@show_tls_policy?} class="space-y-2 md:col-span-2">
              <.input
                field={@form[:ca_bundle_pem]}
                type="textarea"
                label="CA bundle (PEM)"
                placeholder="-----BEGIN CERTIFICATE-----"
              />
              <p class="text-xs text-sr-muted">
                Optional. Verify this rule's destinations against this anchor instead of the
                system trust store, for an appliance with a private or self-signed certificate.
                On Proxmox VE the cluster CA is <span class="font-mono">/etc/pve/pve-root-ca.pem</span>. Leave blank to use the
                system trust store.
              </p>
              <.input
                field={@form[:server_cert_fingerprint]}
                label="Server certificate fingerprint"
                placeholder="sha256:<64 hex characters>"
              />
              <p class="text-xs text-sr-muted">
                Optional alternative to a bundle: pin the leaf certificate. Supply one form of
                trust material or the other, not both.
              </p>
            </div>
            <.input
              :if={@show_ssh_policy?}
              field={@form[:ssh_host_key_policy]}
              type="select"
              label="SSH Host Key Policy"
              options={enum_options(@provider_ssh_host_key_policies)}
              required
            />
          </div>

          <input
            :if={@plugin_integration?}
            type="hidden"
            name={@form[:target_query].name}
            value="in:agents"
          />
          <div :if={@show_target_query?} class="space-y-2">
            <.input
              field={@form[:target_query]}
              type="textarea"
              label="Target Query"
              required
            />
            <p :if={@provider_value == "unifi-protect"} class="text-xs text-sr-muted">
              SRQL devices this rule applies to. Prefer
              <span class="font-mono">in:devices vendor:"Ubiquiti"</span>
              when the controller is in inventory. If it is not, keep a seed query that
              still matches at least one in-scope device and set the controller field
              above — the plugin calls that host, not the seed row IP.
            </p>
          </div>
          <fieldset :if={@plugin_integration?} class="space-y-4 border-t border-sr-line pt-4">
            <legend class="text-sm font-semibold">{@integration_profile["label"]}</legend>
            <PluginConfigForm.plugin_config_fields
              schema={@integration_profile["config_schema"]}
              params={@plugin_config_params}
              base_name="credential_rule[plugin_config]"
              docs_url={get_in(@integration_profile, ["documentation", "url"])}
            />
            <div class="grid gap-4 md:grid-cols-2">
              <.input
                field={@form[:cadence_seconds]}
                type="number"
                label="Cadence (seconds)"
                min={@integration_profile["producer_schedule"]["min_cadence_seconds"]}
                max={@integration_profile["producer_schedule"]["max_cadence_seconds"]}
                required
              />
              <.input
                field={@form[:schedule_enabled]}
                type="checkbox"
                label="Enable recurring inventory refresh"
              />
            </div>
            <p
              :if={secondary_producer_schedules(@integration_profile) != []}
              class="text-xs text-sr-muted"
              data-role="secondary-schedule-cadence"
            >
              The cadence applies to {producer_schedule_label(
                @integration_profile["producer_schedule"]
              )}. This rule also drives {Enum.map_join(
                secondary_producer_schedules(@integration_profile),
                ", ",
                &"#{producer_schedule_label(&1)} (every #{&1["default_cadence_seconds"]}s)"
              )} at the package default cadence, with the same credential and on/off switch.
            </p>
            <div class="space-y-2">
              <p class="text-sm font-medium text-sr-ink">
                When sources disagree, this source wins for
              </p>
              <label class="flex items-center gap-3 text-sm">
                <input
                  type="checkbox"
                  name="credential_rule[fact_authority][]"
                  value="switch_port_attachment"
                  class={ui_toggle_class()}
                  checked={"switch_port_attachment" in fact_authority_selected(@editing_rule)}
                />
                <span>Switch port</span>
              </label>
              <label class="flex items-center gap-3 text-sm">
                <input
                  type="checkbox"
                  name="credential_rule[fact_authority][]"
                  value="vlan_uid"
                  class={ui_toggle_class()}
                  checked={"vlan_uid" in fact_authority_selected(@editing_rule)}
                />
                <span>VLAN</span>
              </label>
            </div>
          </fieldset>
          <.input
            :if={@show_auto_discovery?}
            field={@form[:auto_discovery_enabled]}
            type="checkbox"
            label="Allow auto-discovery credential trials"
          />
          <div :if={@show_collect_events?}>
            <.input field={@form[:collect_events]} type="checkbox" label="Collect events" />
            <p class="text-xs text-sr-muted">
              Record what the matched devices report, such as motion, alarms and faults.
            </p>
          </div>
          <div :if={@show_event_mode?}>
            <.input
              field={@form[:event_mode]}
              type="select"
              label="Event delivery"
              options={EventMode.options(@form[:event_mode].value)}
            />
            <p class="text-xs text-sr-muted">
              Sampled delivery misses events between polls. Live delivery needs one open connection from the agent to every matched device. Both apply only while events are collected.
            </p>
          </div>
          <.input :if={@show_allowed_ports?} field={@form[:allowed_ports]} label="Allowed Ports" />
          <.input field={@form[:description]} type="textarea" label="Description" />

          <div class="sr-ui-modal-action">
            <.ui_button navigate={~p"/settings/networks/credentials"} size="sm" variant="ghost">
              Cancel
            </.ui_button>
            <.ui_button type="submit" size="sm" variant="primary">Save</.ui_button>
          </div>
        </.form>
      </div>
    </dialog>
    """
  end

  defp open_credential_modal(socket, operation, id) do
    case CredentialManagement.open(operation, socket.assigns.current_scope, id) do
      {:ok, context} ->
        {:noreply, show_credential_modal(socket, operation, context)}

      {:error, :not_authorized} ->
        {:noreply, credential_action_unauthorized(socket)}

      {:error, :credential_not_found} ->
        {:noreply,
         socket
         |> clear_credential_modal()
         |> put_flash(:error, "Credential not found")
         |> reload_page_data()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, credential_open_error(reason))}
    end
  end

  defp show_credential_modal(socket, :edit, context) do
    secret = context.secret

    socket
    |> assign(:current_scope, context.scope)
    |> assign(:credential_modal, %{kind: :edit, secret: secret})
    |> assign(
      :credential_form,
      credential_details_form(%{
        "id" => to_string(secret.id),
        "name" => secret.name,
        "description" => secret.description || ""
      })
    )
    |> assign(:credential_descriptor, nil)
    |> assign(:credential_modal_usage, :unavailable)
    |> assign(:credential_action_error, nil)
  end

  defp show_credential_modal(socket, :rotate, context) do
    socket
    |> assign(:current_scope, context.scope)
    |> assign(:credential_modal, %{kind: :rotate, secret: context.secret})
    |> assign(:credential_form, credential_rotation_form(context.secret.id))
    |> assign(:credential_descriptor, context.descriptor)
    |> assign(:credential_modal_usage, :unavailable)
    |> assign(:credential_action_error, nil)
    |> assign(:credential_field_errors, %{})
  end

  defp show_credential_modal(socket, :delete, context) do
    socket
    |> assign(:current_scope, context.scope)
    |> assign(:credential_modal, %{kind: :delete, secret: context.secret})
    |> assign(:credential_form, credential_delete_form(context.secret.id))
    |> assign(:credential_descriptor, nil)
    |> assign(:credential_modal_usage, context.usage)
    |> assign(:credential_action_error, nil)
  end

  defp show_delete_block(socket, context, message) do
    socket
    |> show_credential_modal(:delete, context)
    |> assign(:credential_action_error, message)
  end

  defp reopen_delete_after_race(socket, id) do
    case CredentialManagement.open(:delete, socket.assigns.current_scope, id) do
      {:ok, context} ->
        {:noreply,
         show_delete_block(
           socket,
           context,
           "Credential became used before deletion completed"
         )}

      {:error, :not_authorized} ->
        {:noreply, credential_action_unauthorized(socket)}

      {:error, _reason} ->
        {:noreply,
         socket
         |> clear_credential_modal()
         |> put_flash(:error, "Credential could not be deleted")
         |> reload_page_data()}
    end
  end

  defp clear_credential_modal(socket) do
    socket
    |> assign(:credential_modal, nil)
    |> assign(:credential_form, nil)
    |> assign(:credential_descriptor, nil)
    |> assign(:credential_modal_usage, :unavailable)
    |> assign(:credential_action_error, nil)
    |> assign(:credential_field_errors, %{})
  end

  defp credential_action_unauthorized(socket) do
    socket
    |> clear_credential_modal()
    |> put_flash(:error, "Not authorized to manage credentials")
    |> redirect(to: ~p"/settings/profile")
  end

  defp credential_details_form(params), do: to_form(params, as: :credential_details)

  defp credential_rotation_form(id), do: to_form(%{"id" => to_string(id)}, as: :credential_rotation)

  # Carries the non-secret choices back into the rotation form, so the fields
  # shown still match the security level picked. Secrets are dropped.
  defp credential_rotation_form(socket, id, submitted_fields) do
    case socket.assigns[:credential_descriptor] do
      %{method: %{} = method} ->
        to_form(
          %{
            "id" => to_string(id),
            "fields" => CredentialFieldComponents.values(method, submitted_fields, false)
          },
          as: :credential_rotation
        )

      _no_descriptor ->
        credential_rotation_form(id)
    end
  end

  defp credential_delete_form(id), do: to_form(%{"id" => to_string(id), "confirmation_id" => ""}, as: :credential_delete)

  defp save_credential_rotation(socket, id, submitted_values) do
    case CredentialManagement.rotate(
           socket.assigns.current_scope,
           id,
           submitted_values,
           credential_management_opts(socket)
         ) do
      {:ok, _rotated} ->
        {:noreply,
         socket
         |> clear_credential_modal()
         |> put_flash(:info, "Credential rotated")
         |> reload_page_data()}

      {:error, :not_authorized} ->
        {:noreply, credential_action_unauthorized(socket)}

      {:error, :credential_not_found} ->
        {:noreply,
         socket
         |> clear_credential_modal()
         |> put_flash(:error, "Credential not found")
         |> reload_page_data()}

      {:error, reason} ->
        {message, field_errors} = credential_rotation_error(socket, reason)

        {:noreply,
         socket
         |> assign(:credential_form, credential_rotation_form(socket, id, submitted_values))
         |> assign(:credential_action_error, message)
         |> assign(:credential_field_errors, field_errors)}
    end
  end

  defp credential_management_opts(%Phoenix.LiveView.Socket{private: private}) do
    Map.get(private, :credential_management_opts, [])
  end

  defp credential_open_error(:credential_managed_by_control_plane),
    do: "Managed by ServiceRadar Cloud — credential is read-only"

  defp credential_open_error(:credential_rotation_not_supported), do: "This credential cannot be rotated"

  defp credential_open_error(:credential_descriptor_unavailable),
    do:
      "Authentication method unavailable. Create a replacement credential and update its consumers before retiring this one."

  defp credential_open_error(_reason), do: "Credential action could not be opened"

  # A field the builder turned down is named by its descriptor label and
  # marked on the input; anything else is a form-level message.
  defp credential_rotation_error(socket, reason) do
    method =
      case socket.assigns[:credential_descriptor] do
        %{method: %{} = method} -> method
        _no_descriptor -> %{}
      end

    case CredentialFieldComponents.field_error(method, reason) do
      {field_id, message} -> {message, %{field_id => message}}
      nil -> {credential_rotation_error(reason), %{}}
    end
  end

  defp credential_rotation_error(:credential_managed_by_control_plane),
    do: "Managed by ServiceRadar Cloud — credential is read-only"

  defp credential_rotation_error(:credential_descriptor_unavailable),
    do:
      "Authentication method unavailable. Create a replacement credential and update its consumers before retiring this one."

  defp credential_rotation_error(:credential_rotation_not_supported), do: "This credential cannot be rotated"

  defp credential_rotation_error(_reason), do: "Credential rotation failed"

  defp load_page(socket, params) do
    socket =
      socket
      |> assign(:focused_credential_id, focused_credential_id(params["credential_id"]))
      |> reload_page_data()

    case socket.assigns.form_mode do
      :new ->
        new_rule_form(assign(socket, :editing_rule, nil), params)

      :edit ->
        socket
        |> assign(:prefill_context, nil)
        |> assign_edit_form(params["id"], socket.assigns.rules)

      _ ->
        socket
        |> assign(:prefill_context, nil)
        |> assign(:editing_rule, nil)
        |> assign(:rule_form, rule_form(default_rule_params()))
    end
  end

  # Only preselect an unambiguous method for a credential the operator can read.
  defp rule_methods(secrets, profiles) do
    for secret <- secrets,
        %{} = profile <- [Map.get(profiles, secret.provider)],
        Map.get(profile, "supports_rules", true),
        [method] <- [
          Enum.filter(profile["auth_methods"] || [], fn method ->
            secret_matches_rule?(secret, secret.provider, %{profile: profile, method: method})
          end)
        ],
        into: %{},
        do: {secret.id, method["id"]}
  end

  defp new_rule_form(socket, %{"credential_id" => id}) do
    %{secrets: secrets, integration_profiles: profiles} = socket.assigns

    with %{provider: provider} = secret <- Enum.find(secrets, &(&1.id == id)),
         method when is_binary(method) <- rule_methods([secret], profiles)[id] do
      defaults = default_rule_params(%{"provider" => provider}, profiles)

      socket
      |> assign(:prefill_context, nil)
      |> assign(:rule_form, rule_form(%{defaults | "secret_id" => id, "auth_method" => method}))
    else
      _ ->
        socket
        |> assign(:prefill_context, nil)
        |> put_flash(:error, "This credential is unavailable for a new rule.")
        |> push_patch(to: ~p"/settings/networks/credentials")
    end
  end

  defp new_rule_form(socket, params) do
    profiles = socket.assigns.integration_profiles
    prefill = Prefill.from_params(params, profiles)
    rule_provider = Prefill.rule_provider(prefill, profiles)
    rule_params = if rule_provider, do: Map.put(params, "provider", rule_provider), else: params

    defaults =
      rule_params
      |> default_rule_params(profiles)
      |> Prefill.apply_to_rule_defaults(prefill)

    socket =
      socket
      |> assign(:prefill_context, prefill)
      |> assign(:rule_form, rule_form(defaults))

    case prefill do
      %{banner?: true, descriptor: %{} = descriptor} ->
        open_descriptor_secret_form(
          socket,
          descriptor,
          Prefill.secret_defaults(prefill),
          return_on_save?: is_binary(prefill.return_to)
        )

      _ ->
        socket
    end
  end

  defp reload_page_data(socket) do
    scope = socket.assigns.current_scope

    integration_profiles = load_integration_profiles()
    rules = load_rules(scope)
    secrets = load_secrets(scope)
    agents = load_agents(scope)
    integration_schedules = load_integration_schedules(scope, integration_profiles)

    credential_usage_by_id =
      case CredentialManagement.usage_for_secrets(scope, secrets) do
        {:ok, usage_by_id} -> usage_by_id
        {:error, :credential_usage_unavailable} -> :unavailable
      end

    secret_names = Map.new(secrets, &{&1.id, secret_label(&1)})

    socket
    |> assign(:rules, rules)
    |> assign(:secrets, secrets)
    |> assign(:secret_options, Enum.map(secrets, &{secret_label(&1), &1.id}))
    |> assign(:secret_names, secret_names)
    |> assign(:credential_usage_by_id, credential_usage_by_id)
    |> assign(:integration_profiles, integration_profiles)
    |> assign(:integration_schedules, integration_schedules)
    |> assign(:agents, agents)
    |> assign(:loading?, false)
  end

  defp assign_edit_form(socket, id, rules) do
    case Enum.find(rules, &(to_string(&1.id) == to_string(id))) do
      nil ->
        socket
        |> put_flash(:error, "Credential rule not found")
        |> push_patch(to: ~p"/settings/networks/credentials")

      rule ->
        profile = Map.get(socket.assigns.integration_profiles, rule.provider)

        socket
        |> assign(:editing_rule, rule)
        |> assign(:rule_form, rule_form(rule_params(rule, profile)))
    end
  end

  defp save_rule(%{assigns: %{form_mode: :new}} = socket, attrs) do
    case NetworkCredentialRule
         |> Ash.Changeset.for_create(:create, attrs, scope: socket.assigns.current_scope)
         |> Ash.create(scope: socket.assigns.current_scope) do
      {:ok, rule} ->
        _ = sync_fact_authority(rule, socket.assigns.current_scope)

        case prefill_return_to(socket) do
          nil ->
            {:noreply,
             socket
             |> put_flash(:info, "Credential rule created")
             |> push_patch(to: ~p"/settings/networks/credentials")}

          return_to ->
            {:noreply,
             socket
             |> put_flash(:info, "Credential rule saved — select it in the install wizard.")
             |> push_navigate(to: return_to)}
        end

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to create rule: #{format_error(reason)}")}
    end
  end

  defp save_rule(%{assigns: %{form_mode: :edit, editing_rule: %NetworkCredentialRule{} = rule}} = socket, attrs) do
    attrs = merge_rule_metadata(rule, attrs)

    case rule
         |> Ash.Changeset.for_update(:update, attrs, scope: socket.assigns.current_scope)
         |> Ash.update(scope: socket.assigns.current_scope) do
      {:ok, rule} ->
        _ = sync_fact_authority(rule, socket.assigns.current_scope)

        {:noreply,
         socket
         |> put_flash(:info, "Credential rule saved")
         |> push_patch(to: ~p"/settings/networks/credentials")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to save rule: #{format_error(reason)}")}
    end
  end

  defp save_rule(socket, _attrs) do
    {:noreply, put_flash(socket, :error, "Credential rule form is not ready")}
  end

  defp sync_fact_authority(rule, scope) do
    metadata = normalize_metadata(rule.metadata)
    keys = fact_authority_selected(rule)
    instance = get_in(metadata, ["plugin_config", "instance_id"])

    ServiceRadar.Inventory.SourceFacts.Catalog.sync(
      "plugin_assignment",
      to_string(rule.id),
      to_string(rule.provider),
      instance,
      keys,
      actor: scope
    )
  end

  defp save_secret(socket, attrs) do
    case NetworkCredentialSecret
         |> Ash.Changeset.for_create(:create, attrs, scope: socket.assigns.current_scope)
         |> Ash.create(scope: socket.assigns.current_scope) do
      {:ok, secret} ->
        case if(socket.assigns.secret_return_on_save?, do: prefill_return_to(socket)) do
          nil ->
            {:noreply,
             socket
             |> put_flash(:info, "Credential secret saved")
             |> close_secret_form()
             |> reload_page_data()
             |> maybe_select_rule_secret(secret)}

          return_to ->
            {:noreply,
             socket
             |> put_flash(:info, "Credential saved — select it in the install wizard.")
             |> push_navigate(to: return_to)}
        end

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to save credential secret: #{format_error(reason)}")}
    end
  end

  defp update_enabled(socket, id, action, message) do
    scope = socket.assigns.current_scope

    with %NetworkCredentialRule{} = rule <-
           Enum.find(socket.assigns.rules, &(to_string(&1.id) == to_string(id))),
         {:ok, _rule} <-
           rule
           |> Ash.Changeset.for_update(action, %{}, scope: scope)
           |> Ash.update(scope: scope) do
      {:noreply,
       socket
       |> put_flash(:info, message)
       |> load_page(%{})}
    else
      nil ->
        {:noreply, put_flash(socket, :error, "Credential rule not found")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to update rule: #{format_error(reason)}")}
    end
  end

  defp maybe_select_rule_secret(%{assigns: %{form_mode: mode, rule_form: form}} = socket, secret)
       when mode in [:new, :edit] do
    provider = form_string(form, :provider)
    auth_method = form_string(form, :auth_method)

    descriptor = credential_method(socket.assigns.integration_profiles, provider, auth_method)

    if secret_matches_rule?(secret, provider, descriptor) do
      params =
        form
        |> rule_form_params()
        |> Map.put("secret_id", to_string(secret.id))

      assign(socket, :rule_form, rule_form(params))
    else
      socket
    end
  end

  defp maybe_select_rule_secret(socket, secret) do
    assign(socket, focused_credential_id: secret.id, inventory_query: "", unused_only: false)
  end

  defp rule_form_params(form) do
    %{
      "name" => form_string(form, :name),
      "description" => form_string(form, :description),
      "provider" => form_string(form, :provider),
      "auth_method" => form_string(form, :auth_method),
      "purpose" => form_string(form, :purpose),
      "purposes" => form_purposes(form),
      "target_query" => form_string(form, :target_query),
      "scope_type" => form_string(form, :scope_type),
      "scope_value" => form_string(form, :scope_value),
      "secret_id" => form_string(form, :secret_id),
      "priority" => form_string(form, :priority),
      "allowed_ports" => form_string(form, :allowed_ports),
      "tls_policy" => form_string(form, :tls_policy),
      "ca_bundle_pem" => form_string(form, :ca_bundle_pem),
      "server_cert_fingerprint" => form_string(form, :server_cert_fingerprint),
      "ssh_host_key_policy" => form_string(form, :ssh_host_key_policy),
      "auto_discovery_enabled" => form_string(form, :auto_discovery_enabled),
      "collect_events" => form_string(form, :collect_events),
      "event_mode" => form_string(form, :event_mode),
      "controller_host" => form_string(form, :controller_host),
      "plugin_config" => form_plugin_config(form),
      "schedule_enabled" => form_string(form, :schedule_enabled),
      "cadence_seconds" => form_string(form, :cadence_seconds)
    }
  end

  defp load_rules(scope) do
    NetworkCredentialRule
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.sort(priority: :asc, inserted_at: :asc)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, rules} -> rules
      _ -> []
    end
  end

  defp load_secrets(scope) do
    NetworkCredentialSecret
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.sort(provider: :asc, name: :asc)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, secrets} -> secrets
      _ -> []
    end
  end

  defp load_agents(scope) do
    Agent
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.sort(uid: :asc)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, agents} -> Enum.filter(agents, &active_agent?/1)
      _ -> []
    end
  end

  defp load_integration_profiles do
    case IntegrationCatalog.load() do
      {:ok, catalog} -> Map.new(catalog.credential_profiles, &{&1["provider"], &1})
      {:error, _reason} -> %{}
    end
  end

  # One schedule per rule: the row table, its runtime badge and Run Now all act
  # on a single schedule. A profile may bind several (`provisioning.schedule_ids`),
  # all sharing the rule's enabled flag, so the rule is represented by its
  # primary -- the first listed schedule of the profile's current package. Any
  # other schedule carrying the rule id (a secondary, or one left on a
  # superseded package) is only a fallback, so the primary wins regardless of
  # read order.
  defp load_integration_schedules(scope, profiles) do
    scheduled_profiles = profiles |> Map.values() |> Enum.filter(&scheduled_integration_profile?/1)

    schedule_ids =
      scheduled_profiles
      |> Enum.flat_map(&IntegrationDescriptor.producer_schedule_ids(&1["provisioning"]))
      |> Enum.uniq()

    primary_keys =
      MapSet.new(scheduled_profiles, fn profile ->
        {to_string(profile["plugin_package_id"]),
         profile["provisioning"] |> IntegrationDescriptor.producer_schedule_ids() |> List.first()}
      end)

    ProducerSchedule
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.filter(schedule_id in ^schedule_ids)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, schedules} ->
        Enum.reduce(schedules, %{}, &put_rule_schedule(&1, &2, primary_keys))

      _ ->
        %{}
    end
  end

  defp put_rule_schedule(schedule, acc, primary_keys) do
    case schedule.metadata |> normalize_metadata() |> Map.get("credential_rule_id") do
      rule_id when is_binary(rule_id) and rule_id != "" ->
        if MapSet.member?(
             primary_keys,
             {to_string(schedule.plugin_package_id), schedule.schedule_id}
           ),
           do: Map.put(acc, rule_id, schedule),
           else: Map.put_new(acc, rule_id, schedule)

      _ ->
        acc
    end
  end

  defp active_agent?(%Agent{status: status, last_seen_time: %DateTime{} = last_seen_time})
       when status in [:connected, :degraded, :connecting] do
    DateTime.diff(DateTime.utc_now(), last_seen_time, :minute) <= 30
  end

  defp active_agent?(%Agent{last_seen_time: %DateTime{} = last_seen_time}) do
    DateTime.diff(DateTime.utc_now(), last_seen_time, :minute) <= 30
  end

  defp active_agent?(_agent), do: false

  defp normalize_rule_params(params, integration_profiles) do
    providers = rule_provider_ids(integration_profiles)

    with {:ok, provider} <- string_enum_param(params, "provider", providers, "provider"),
         {:ok, auth_method} <-
           enum_param(
             params,
             "auth_method",
             provider_auth_methods(provider, integration_profiles),
             "auth method"
           ),
         {:ok, purposes} <- purposes_param(params, provider, integration_profiles),
         {:ok, scope_type} <-
           enum_param(
             params,
             "scope_type",
             provider_scope_types(provider, integration_profiles),
             "scope type"
           ),
         :ok <- validate_provider_scope(provider, scope_type, integration_profiles),
         {:ok, tls_policy} <- tls_policy_param(params),
         {:ok, ssh_policy} <-
           ssh_host_key_policy_param(
             params,
             credential_method_descriptor(Map.get(integration_profiles, provider), auth_method)
           ),
         :ok <-
           validate_descriptor_transport(
             Map.get(integration_profiles, provider),
             auth_method,
             tls_policy,
             ssh_policy
           ),
         {:ok, priority} <- integer_param(params, "priority", "priority"),
         {:ok, allowed_ports} <- allowed_ports(params["allowed_ports"]),
         {:ok, credential_use_policy} <- credential_use_policy_param(params, purposes),
         {:ok, metadata} <-
           rule_metadata(
             params,
             provider,
             purposes,
             Map.get(integration_profiles, provider),
             credential_use_policy
           ) do
      {:ok,
       %{
         name: required_string(params, "name"),
         description: blank_to_nil(params["description"]),
         provider: provider,
         auth_method: auth_method,
         purpose: primary_purpose(purposes),
         target_query: required_string(params, "target_query"),
         scope_type: scope_type,
         scope_value: required_string(params, "scope_value"),
         secret_id: required_string(params, "secret_id"),
         priority: priority,
         allowed_ports: allowed_ports,
         tls_policy: tls_policy,
         ca_bundle_pem: blank_to_nil(params["ca_bundle_pem"]),
         server_cert_fingerprint: blank_to_nil(params["server_cert_fingerprint"]),
         ssh_host_key_policy: ssh_policy,
         metadata: metadata
       }}
    end
  rescue
    # required_string/2 raises with the missing key as the message.
    error in ArgumentError -> {:error, missing_rule_field_message(error.message)}
  end

  @required_rule_field_labels %{
    "name" => "Name",
    "target_query" => "Target query",
    "scope_value" => "Scope value",
    "secret_id" => "Credential"
  }

  defp missing_rule_field_message(key) do
    case Map.fetch(@required_rule_field_labels, key) do
      {:ok, label} -> "#{label} is required"
      :error -> "Required fields are missing"
    end
  end

  # Returns `{:error, message, field_errors}`: the message for the flash, and
  # the same text keyed by field id when the builder turned one field down.
  defp normalize_secret_params(%{"kind" => "descriptor"} = params, integration_profiles) do
    provider = required_string(params, "provider")
    auth_method = required_string(params, "auth_method")

    case credential_method(integration_profiles, provider, auth_method) do
      nil ->
        {:error, "Credential descriptor is no longer available", %{}}

      descriptor ->
        with {:ok, values} <- descriptor_secret_values(params["fields"]),
             {:ok, attrs} <-
               CredentialSecretBuilder.build(
                 descriptor.profile,
                 auth_method,
                 values,
                 %{
                   name: required_string(params, "name"),
                   description: blank_to_nil(params["description"])
                 }
               ) do
          {:ok, attrs}
        else
          {:error, reason} -> secret_build_error(descriptor.method, reason)
        end
    end
  rescue
    ArgumentError -> {:error, "Required credential fields are missing", %{}}
  end

  defp normalize_secret_params(_params, _integration_profiles), do: {:error, "Credential descriptor is required", %{}}

  defp secret_build_error(method, reason) do
    case CredentialFieldComponents.field_error(method, reason) do
      {field_id, message} ->
        {:error, message, %{field_id => message}}

      nil ->
        case reason do
          :undeclared_credential_field -> {:error, "Credential form contains an undeclared field", %{}}
          :missing_fields -> {:error, "Required credential fields are missing", %{}}
          other -> {:error, "Credential could not be saved: #{format_error(other)}", %{}}
        end
    end
  end

  # Only shapes the submission. Which fields are required, how long they may
  # be and which options are offered is `CredentialSecretBuilder`'s decision,
  # made once for this form, rotation and the API.
  defp descriptor_secret_values(raw_values) when is_map(raw_values) do
    {:ok, Map.new(raw_values, fn {key, value} -> {to_string(key), to_string(value)} end)}
  end

  defp descriptor_secret_values(_raw_values), do: {:error, :missing_fields}

  defp default_rule_params(params \\ %{}, integration_profiles \\ %{})

  defp default_rule_params(params, integration_profiles) do
    requested_provider = params |> Map.get("provider", "") |> to_string() |> String.trim()

    profile =
      Map.get(integration_profiles, requested_provider) ||
        default_integration_profile(integration_profiles)

    base =
      cond do
        scheduled_integration_profile?(profile) -> scheduled_rule_defaults(profile)
        is_map(profile) -> manifest_rule_defaults(profile)
        true -> empty_rule_defaults()
      end

    apply_prefill_rule_params(base, params, profile)
  end

  defp apply_prefill_rule_params(defaults, params, profile) when is_map(params) do
    if scheduled_integration_profile?(profile) do
      defaults
    else
      case params |> Map.get("target_query") |> to_string() |> String.trim() do
        "" -> defaults
        query -> Map.put(defaults, "target_query", query)
      end
    end
  end

  defp empty_rule_defaults do
    %{
      "name" => "",
      "description" => "",
      "provider" => "",
      "auth_method" => "",
      "purpose" => "",
      "purposes" => [],
      "target_query" => "",
      "scope_type" => "agent",
      "scope_value" => "",
      "secret_id" => "",
      "priority" => "100",
      "allowed_ports" => "",
      "tls_policy" => "verify",
      "ssh_host_key_policy" => "known_hosts",
      "controller_host" => "",
      "credential_use_roles" => "admin",
      "credential_use_principals" => "",
      "credential_use_groups" => "",
      "auto_discovery_enabled" => "false",
      "plugin_config" => %{},
      "schedule_enabled" => "false",
      "cadence_seconds" => "86400"
    }
  end

  defp manifest_rule_defaults(profile) do
    defaults = profile["rule_defaults"] || %{}
    purposes = defaults["purposes"] || profile["purposes"] || []
    allowed_scopes = Enum.map(profile["scope_types"] || [], &to_string/1)
    default_scope = defaults["scope_type"] || List.first(allowed_scopes) || "agent"

    empty_rule_defaults()
    |> Map.merge(defaults)
    |> Map.put("provider", profile["provider"])
    |> Map.put("auth_method", defaults["auth_method"] || first_auth_method(profile))
    |> Map.put("purposes", purposes)
    |> Map.put("purpose", List.first(purposes) || "")
    |> Map.put("scope_type", default_scope)
    |> Map.put("collect_events", EventCollection.form_value(%{}, profile))
    |> EventMode.put_form_default(profile)
  end

  defp scheduled_rule_defaults(profile) do
    schedule = profile["producer_schedule"]
    purposes = profile["purposes"]

    %{
      "name" => "",
      "description" => "",
      "provider" => profile["provider"],
      "auth_method" => get_in(profile, ["auth_methods", Access.at(0), "id"]),
      "purpose" => List.first(purposes),
      "purposes" => purposes,
      "target_query" => "in:agents",
      "scope_type" => List.first(profile["scope_types"]),
      "scope_value" => "",
      "secret_id" => "",
      "priority" => "100",
      "allowed_ports" => "",
      "tls_policy" => "verify",
      "ssh_host_key_policy" => "known_hosts",
      "controller_host" => "",
      "auto_discovery_enabled" => "false",
      "plugin_config" => ConfigSchema.normalize_params(profile["config_schema"] || %{}, %{}),
      "schedule_enabled" => "false",
      "cadence_seconds" => to_string(schedule["default_cadence_seconds"])
    }
  end

  defp rule_params(rule, profile) do
    %{
      "name" => rule.name,
      "description" => rule.description || "",
      "provider" => rule.provider,
      "auth_method" => to_string(rule.auth_method),
      "purpose" => to_string(rule.purpose),
      "purposes" => rule_purposes(rule),
      "target_query" => rule.target_query,
      "scope_type" => to_string(rule.scope_type),
      "scope_value" => rule.scope_value,
      "secret_id" => to_string(rule.secret_id),
      "priority" => to_string(rule.priority),
      "allowed_ports" => Enum.join(rule.allowed_ports || [], ", "),
      "tls_policy" => to_string(rule.tls_policy),
      "ca_bundle_pem" => rule.ca_bundle_pem || "",
      "server_cert_fingerprint" => rule.server_cert_fingerprint || "",
      "ssh_host_key_policy" => to_string(rule.ssh_host_key_policy),
      "controller_host" => controller_host_from_metadata(rule.metadata),
      "credential_use_roles" => credential_policy_selectors(rule.metadata, "roles"),
      "credential_use_principals" => credential_policy_selectors(rule.metadata, "principals"),
      "credential_use_groups" => credential_policy_selectors(rule.metadata, "groups"),
      "auto_discovery_enabled" => auto_discovery_enabled?(rule),
      "collect_events" => EventCollection.form_value(rule.metadata, profile),
      "event_mode" => EventMode.form_value(rule.metadata, profile),
      "plugin_config" => metadata_form_value(rule.metadata, "plugin_config", %{}),
      "schedule_enabled" => metadata_form_value(rule.metadata, "schedule_enabled", false),
      "cadence_seconds" => metadata_form_value(rule.metadata, "cadence_seconds", 86_400)
    }
  end

  defp normalize_rule_form_params(params, integration_profiles) when is_map(params) do
    provider = normalize_provider(Map.get(params, "provider"), integration_profiles)
    profile = Map.get(integration_profiles, provider)
    defaults = default_rule_params(%{"provider" => provider}, integration_profiles)

    auth_method =
      normalize_auth_method(provider, Map.get(params, "auth_method"), integration_profiles)

    purposes =
      normalize_form_purposes(
        provider,
        Map.get(params, "purposes", Map.get(params, "purpose")),
        integration_profiles
      )

    scope_type =
      normalize_scope_type(provider, Map.get(params, "scope_type"), integration_profiles)

    params
    |> Map.put("provider", provider)
    |> Map.put("auth_method", to_string(auth_method))
    |> Map.put("purposes", purposes)
    |> Map.put("purpose", List.first(purposes))
    |> Map.put("scope_type", scope_type)
    |> Map.put_new("scope_value", "")
    |> Map.put_new("credential_use_roles", defaults["credential_use_roles"] || "admin")
    |> Map.put_new("credential_use_principals", "")
    |> Map.put_new("credential_use_groups", "")
    |> put_descriptor_default("target_query", defaults["target_query"], integration_profiles)
    |> put_descriptor_default("allowed_ports", defaults["allowed_ports"], integration_profiles)
    |> Map.put_new("controller_host", "")
    |> put_plugin_defaults(profile, defaults)
    |> clear_unsupported_profile_fields(profile)
    |> EventCollection.put_form_default(profile)
    |> EventMode.put_form_default(profile)
  end

  defp normalize_rule_form_params(_, integration_profiles), do: default_rule_params(%{}, integration_profiles)

  defp rule_form(params), do: to_form(params, as: :credential_rule)

  defp secret_form(params), do: to_form(params, as: :credential_secret)

  defp secret_form_title(_kind), do: "New Credential"

  defp provider_auth_methods(provider, integration_profiles) do
    case Map.get(integration_profiles, to_string(provider)) do
      %{} = profile ->
        Enum.map(profile["auth_methods"], & &1["id"])

      nil ->
        []
    end
  end

  defp provider_purposes(provider, integration_profiles) do
    case Map.get(integration_profiles, to_string(provider)) do
      %{} = profile ->
        profile["purposes"]

      nil ->
        []
    end
  end

  defp provider_scope_types(provider, integration_profiles) do
    case Map.get(integration_profiles, to_string(provider)) do
      %{} = profile ->
        profile["scope_types"]
        |> Enum.map(&resource_enum_value(:scope_type, &1))
        |> Enum.reject(&is_nil/1)

      nil ->
        []
    end
  end

  defp normalize_provider(value, integration_profiles) do
    value = value |> to_string() |> String.trim()
    allowed = rule_provider_ids(integration_profiles)

    if value in allowed do
      value
    else
      case default_integration_profile(integration_profiles) do
        %{} = profile -> profile["provider"]
        nil -> ""
      end
    end
  end

  defp normalize_auth_method(provider, value, integration_profiles) do
    value = value |> to_string() |> String.trim()
    allowed = provider_auth_methods(provider, integration_profiles)
    Enum.find(allowed, &(to_string(&1) == value)) || List.first(allowed)
  end

  defp normalize_scope_type(provider, value, integration_profiles) do
    value = value |> to_string() |> String.trim()
    allowed = Enum.map(provider_scope_types(provider, integration_profiles), &to_string/1)
    Enum.find(allowed, &(&1 == value)) || List.first(allowed) || "agent"
  end

  defp scope_value_placeholder("pool"), do: "e.g., pool-core-01"
  defp scope_value_placeholder("partition"), do: "e.g., default"
  defp scope_value_placeholder("device"), do: "e.g., sr:synthetic-router-01"
  defp scope_value_placeholder("gateway"), do: "e.g., gateway-01"
  defp scope_value_placeholder(_), do: nil

  defp normalize_form_purposes(provider, values, integration_profiles) do
    provider_purposes = provider_purposes(provider, integration_profiles)
    allowed = Enum.map(provider_purposes, &to_string/1)

    values
    |> normalize_purpose_values()
    |> Enum.filter(&(&1 in allowed))
    |> case do
      [] -> Enum.map(provider_purposes, &to_string/1)
      purposes -> purposes
    end
  end

  defp enum_param(params, key, allowed, label) do
    value = params |> Map.get(key, "") |> to_string()
    atom = Enum.find(allowed, &(to_string(&1) == value))
    if atom, do: {:ok, atom}, else: {:error, "Invalid #{label}"}
  end

  defp string_enum_param(params, key, allowed, label) do
    value = params |> Map.get(key, "") |> to_string() |> String.trim()
    if value in allowed, do: {:ok, value}, else: {:error, "Invalid #{label}"}
  end

  defp purposes_param(params, provider, integration_profiles) do
    allowed = provider_purposes(provider, integration_profiles)

    purposes =
      params
      |> Map.get("purposes", Map.get(params, "purpose", ""))
      |> normalize_purpose_values()
      |> Enum.map(fn value -> Enum.find(allowed, &(to_string(&1) == value)) end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if purposes == [], do: {:error, "Select at least one purpose"}, else: {:ok, purposes}
  end

  defp normalize_purpose_values(values) when is_list(values) do
    values
    |> Enum.map(&(&1 |> to_string() |> String.trim()))
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_purpose_values(value) do
    value
    |> to_string()
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp primary_purpose(purposes), do: hd(purposes)

  defp integer_param(params, key, label) do
    case Integer.parse(to_string(Map.get(params, key, ""))) do
      {value, ""} when value >= 0 -> {:ok, value}
      _ -> {:error, "Invalid #{label}"}
    end
  end

  defp allowed_ports(value) do
    value = String.trim(to_string(value || ""))

    if value == "" do
      {:ok, []}
    else
      value
      |> String.split([",", " "], trim: true)
      |> Enum.reduce_while({:ok, []}, fn part, {:ok, ports} ->
        case Integer.parse(part) do
          {port, ""} when port > 0 and port <= 65_535 -> {:cont, {:ok, [port | ports]}}
          _ -> {:halt, {:error, "Allowed ports must be numbers from 1 to 65535"}}
        end
      end)
      |> case do
        {:ok, ports} -> {:ok, Enum.reverse(ports)}
        error -> error
      end
    end
  end

  defp ssh_host_key_policy_param(params, %{"ssh_host_key_policies" => policies})
       when is_list(policies) and policies != [] do
    allowed =
      policies
      |> Enum.map(&resource_enum_value(:ssh_host_key_policy, &1))
      |> Enum.reject(&is_nil/1)

    enum_param(params, "ssh_host_key_policy", allowed, "SSH host key policy")
  end

  defp ssh_host_key_policy_param(_params, _descriptor), do: {:ok, :known_hosts}

  # Mirrors ssh_host_key_policy_param/2: an absent param falls back to the
  # resource default rather than failing the save, so a provider whose form
  # does not render the control can still be saved. Only a param that is
  # present and unrecognized is an error.
  defp tls_policy_param(params) do
    case params |> Map.get("tls_policy", "") |> to_string() |> String.trim() do
      "" -> {:ok, :verify}
      _ -> enum_param(params, "tls_policy", @tls_policies, "TLS policy")
    end
  end

  defp validate_descriptor_transport(profile, auth_method, tls_policy, ssh_policy) do
    method = credential_method_descriptor(profile, auth_method)
    tls_policies = effective_tls_policies(method)
    ssh_policies = descriptor_values(method, "ssh_host_key_policies")

    cond do
      to_string(tls_policy) not in tls_policies ->
        {:error, "Selected authentication method does not allow this TLS policy"}

      ssh_policies != [] and to_string(ssh_policy) not in ssh_policies ->
        {:error, "Selected authentication method does not allow this SSH host key policy"}

      true ->
        :ok
    end
  end

  defp credential_use_policy_param(params, purposes) do
    if "console_access" in purposes do
      roles = credential_selector_values(params["credential_use_roles"])
      principals = credential_selector_values(params["credential_use_principals"])
      groups = credential_selector_values(params["credential_use_groups"])
      selectors = roles ++ principals ++ groups

      cond do
        selectors == [] ->
          {:error, "Console access requires at least one allowed role, user, or IdP group"}

        length(selectors) > 128 or Enum.any?(selectors, &(byte_size(&1) > 256)) ->
          {:error, "Console credential selectors exceed the supported size"}

        true ->
          policy =
            %{"schema" => CredentialUsePolicy.schema()}
            |> maybe_put_policy_selectors("roles", roles)
            |> maybe_put_policy_selectors("principals", principals)
            |> maybe_put_policy_selectors("groups", groups)

          {:ok, policy}
      end
    else
      {:ok, nil}
    end
  end

  defp credential_selector_values(value) when is_binary(value) do
    value
    |> String.split(~r/[,\r\n]+/, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp credential_selector_values(values) when is_list(values),
    do: values |> Enum.flat_map(&credential_selector_values/1) |> Enum.uniq()

  defp credential_selector_values(_value), do: []

  defp maybe_put_policy_selectors(policy, _key, []), do: policy
  defp maybe_put_policy_selectors(policy, key, selectors), do: Map.put(policy, key, selectors)

  defp rule_metadata(params, _provider, purposes, profile, credential_use_policy) when is_map(profile) do
    if scheduled_integration_profile?(profile) do
      scheduled_rule_metadata(params, purposes, profile, credential_use_policy)
    else
      target_policy_rule_metadata(params, purposes, profile, credential_use_policy)
    end
  end

  defp rule_metadata(_params, _provider, _purposes, _profile, _credential_use_policy),
    do: {:error, "Credential descriptor is no longer available"}

  defp target_policy_rule_metadata(params, purposes, profile, credential_use_policy) do
    controls = profile_rule_controls(profile)

    metadata =
      maybe_put_metadata_string(
        %{
          "purposes" => Enum.map(purposes, &to_string/1),
          "auto_discovery_enabled" =>
            Map.get(controls, "auto_discovery_enabled", false) and
              boolean_param(params, "auto_discovery_enabled")
        },
        "host",
        params["controller_host"],
        Map.get(controls, "controller_host", false)
      )

    {:ok,
     metadata
     |> EventCollection.put_metadata(profile, params)
     |> EventMode.put_metadata(profile, params)
     |> maybe_put_credential_use_policy(credential_use_policy)}
  end

  defp scheduled_rule_metadata(params, purposes, profile, credential_use_policy) do
    schedule = profile["producer_schedule"]

    config =
      ConfigSchema.normalize_params(
        profile["config_schema"] || %{},
        params["plugin_config"] || %{}
      )

    with :ok <- ConfigSchema.validate_params(profile["config_schema"] || %{}, config),
         {:ok, cadence_seconds} <- strict_integer(params, "cadence_seconds"),
         true <-
           cadence_seconds >= schedule["min_cadence_seconds"] and
             cadence_seconds <= schedule["max_cadence_seconds"] do
      metadata =
        maybe_put_credential_use_policy(
          %{
            "plugin_integration" => true,
            "plugin_config" => config,
            "purposes" => Enum.map(purposes, &to_string/1),
            "schedule_enabled" => boolean_param(params, "schedule_enabled"),
            "cadence_seconds" => cadence_seconds,
            "fact_authority" => fact_authority_param(params)
          },
          credential_use_policy
        )

      {:ok, metadata}
    else
      false ->
        {:error,
         "Cadence must be between #{schedule["min_cadence_seconds"]} and #{schedule["max_cadence_seconds"]} seconds"}

      {:error, errors} when is_list(errors) ->
        {:error, "Invalid plugin configuration: #{Enum.join(errors, "; ")}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_put_credential_use_policy(metadata, policy) when is_map(policy),
    do: Map.put(metadata, "credential_use_policy", policy)

  defp maybe_put_credential_use_policy(metadata, _policy), do: metadata

  defp strict_integer(params, key) do
    case Integer.parse(to_string(Map.get(params, key, ""))) do
      {value, ""} -> {:ok, value}
      _ -> {:error, "Invalid setting: #{key}"}
    end
  end

  defp validate_provider_scope(provider, scope, integration_profiles) do
    case Map.get(integration_profiles, provider) do
      %{} = profile ->
        if scheduled_integration_profile?(profile) and scope != :agent,
          do: {:error, "Scheduled plugin integrations require agent scope"},
          else: :ok

      nil ->
        :ok
    end
  end

  defp maybe_put_metadata_string(metadata, key, value, true) do
    case blank_to_nil(value) do
      nil -> metadata
      value -> Map.put(metadata, key, value)
    end
  end

  defp maybe_put_metadata_string(metadata, _key, _value, _condition), do: metadata

  defp metadata_form_value(metadata, key, default) do
    metadata
    |> normalize_metadata()
    |> Map.get(key, default)
  end

  defp controller_host_from_metadata(metadata) do
    metadata = normalize_metadata(metadata)

    first_non_empty([
      Map.get(metadata, "host"),
      Map.get(metadata, "controller_host"),
      Map.get(metadata, "static_host")
    ]) || ""
  end

  defp credential_policy_selectors(metadata, key) do
    metadata
    |> normalize_metadata()
    |> Map.get("credential_use_policy", %{})
    |> normalize_metadata()
    |> Map.get(key, [])
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.join(", ")
  end

  defp put_default_when_blank(params, key, default) do
    case blank_to_nil(Map.get(params, key)) do
      nil -> Map.put(params, key, default)
      _value -> params
    end
  end

  defp put_descriptor_default(params, key, default, integration_profiles) do
    current = blank_to_nil(Map.get(params, key))

    known_defaults =
      integration_profiles
      |> Map.values()
      |> Enum.map(&get_in(&1, ["rule_defaults", key]))
      |> Enum.reject(&is_nil/1)

    if is_nil(current) or current in known_defaults,
      do: Map.put(params, key, default),
      else: params
  end

  defp put_plugin_defaults(params, profile, defaults) do
    if scheduled_integration_profile?(profile) do
      normalized =
        params
        |> Map.put("scope_type", defaults["scope_type"])
        |> Map.put("target_query", "in:agents")
        |> Map.put("allowed_ports", "")
        |> Map.put("tls_policy", "verify")
        |> Map.put_new("plugin_config", defaults["plugin_config"] || %{})

      normalized
      |> put_default_when_blank("schedule_enabled", defaults["schedule_enabled"])
      |> put_default_when_blank("cadence_seconds", defaults["cadence_seconds"])
    else
      params
    end
  end

  defp clear_unsupported_profile_fields(params, profile) do
    controls = profile_rule_controls(profile)

    params
    |> maybe_reset_field(
      "auto_discovery_enabled",
      "false",
      not Map.get(controls, "auto_discovery_enabled", false)
    )
    |> maybe_reset_field(
      "controller_host",
      "",
      not Map.get(controls, "controller_host", false)
    )
    |> maybe_reset_field(
      "ssh_host_key_policy",
      "known_hosts",
      descriptor_values(
        credential_method_descriptor(profile, Map.get(params, "auth_method")),
        "ssh_host_key_policies"
      ) == []
    )
  end

  defp maybe_reset_field(params, key, value, true), do: Map.put(params, key, value)
  defp maybe_reset_field(params, _key, _value, false), do: params

  defp required_string(params, key) do
    case params |> Map.get(key, "") |> to_string() |> String.trim() do
      "" -> raise ArgumentError, key
      value -> value
    end
  end

  defp blank_to_nil(value) do
    case value |> to_string() |> String.trim() do
      "" -> nil
      value -> value
    end
  end

  defp boolean_param(params, key) do
    params
    |> Map.get(key, "false")
    |> case do
      value when value in [true, "true", "on", "1", 1] -> true
      _ -> false
    end
  end

  defp merge_rule_metadata(rule, attrs) do
    metadata =
      rule.metadata
      |> normalize_metadata()
      |> Map.drop(managed_rule_metadata_keys())
      |> Map.merge(Map.get(attrs, :metadata, %{}))

    Map.put(attrs, :metadata, metadata)
  end

  defp managed_rule_metadata_keys do
    [
      "purposes",
      "auto_discovery_enabled",
      "host",
      "controller_host",
      "static_host",
      "plugin_integration",
      "plugin_config",
      "schedule_enabled",
      "cadence_seconds",
      "credential_use_policy",
      "fact_authority"
    ]
  end

  defp fact_authority_param(params) do
    params
    |> Map.get("fact_authority", [])
    |> List.wrap()
    |> Enum.map(&to_string/1)
    |> Enum.filter(&(&1 in ["switch_port_attachment", "vlan_uid"]))
  end

  defp fact_authority_selected(%{metadata: metadata}) when is_map(metadata) do
    metadata
    |> Map.get("fact_authority", [])
    |> List.wrap()
    |> Enum.map(&to_string/1)
  end

  defp fact_authority_selected(_rule), do: []

  defp normalize_metadata(metadata) when is_map(metadata), do: metadata
  defp normalize_metadata(_metadata), do: %{}

  defp auto_discovery_enabled?(rule) do
    rule
    |> Map.get(:metadata, %{})
    |> normalize_metadata()
    |> Map.get("auto_discovery_enabled", false)
    |> truthy?()
  end

  defp truthy?(value) when value in [true, "true", "on", "1", 1], do: true
  defp truthy?(_value), do: false

  defp credential_preview_resolver do
    Application.get_env(
      :serviceradar_web_ng,
      :network_credential_rule_preview_resolver,
      SRQLInputResolver
    )
  end

  defp enum_options(values), do: Enum.map(values, &{format_atom(&1), to_string(&1)})

  defp resource_enum_value(attribute_name, value) do
    allowed =
      NetworkCredentialRule
      |> Ash.Resource.Info.attribute(attribute_name)
      |> Map.get(:constraints, [])
      |> Keyword.get(:one_of, [])

    Enum.find(allowed, &(to_string(&1) == to_string(value)))
  end

  defp credential_method(integration_profiles, provider, method_id) do
    with %{} = profile <- Map.get(integration_profiles, to_string(provider)),
         %{} = method <-
           Enum.find(profile["auth_methods"] || [], &(&1["id"] == to_string(method_id))) do
      %{provider: profile["provider"], profile: profile, method: method}
    else
      _ -> nil
    end
  end

  defp credential_method_descriptor(profile, method_id) when is_map(profile) do
    Enum.find(profile["auth_methods"] || [], &(&1["id"] == to_string(method_id)))
  end

  defp credential_method_descriptor(_profile, _method_id), do: nil

  defp descriptor_values(descriptor, key, default \\ [])
  defp descriptor_values(%{} = descriptor, key, default), do: Map.get(descriptor, key, default)
  defp descriptor_values(_descriptor, _key, default), do: default

  # IntegrationDescriptor always materializes "tls_policies", normalizing an
  # absent manifest key to []. Core reads that as "any policy permitted"
  # (CredentialIntegration.allowed?/2), so the form must too: an empty list
  # narrows nothing and every policy stays on offer.
  #
  # An empty list therefore no longer distinguishes an SSH transport, which has
  # no TLS policy to choose. show_tls_policy? tests ssh_host_key_policies for
  # that instead.
  defp effective_tls_policies(descriptor) do
    case descriptor_values(descriptor, "tls_policies") do
      [] -> Enum.map(@tls_policies, &to_string/1)
      policies -> policies
    end
  end

  defp profile_rule_controls(%{} = profile), do: profile["rule_controls"] || %{}
  defp profile_rule_controls(_profile), do: %{}

  # "controller_host" is a generic rule control any profile may enable, and
  # IntegrationDescriptor has no slot for per-control copy (@allowed_rule_control_keys
  # is a closed allowlist whose values must be booleans). The descriptor label is the
  # only provider-specific text available, so it names the host and everything else
  # stays provider-neutral; per-provider guidance belongs in the profile banner and
  # the integration's docs page.
  defp controller_host_label(%{"label" => label}) when is_binary(label) and label != "", do: "#{label} controller host"

  defp controller_host_label(_profile), do: "Controller host"

  defp scheduled_integration_profile?(profile) when is_map(profile),
    do: get_in(profile, ["provisioning", "mode"]) == "producer_schedule"

  defp scheduled_integration_profile?(_profile), do: false

  # Schedules a `provisioning.schedule_ids` profile binds beyond its primary.
  # The rule's cadence field overrides the primary only; these keep their own
  # package default (see PluginIntegrationProvisioner).
  defp secondary_producer_schedules(%{"producer_schedules" => [_primary | rest]}), do: Enum.filter(rest, &is_map/1)

  defp secondary_producer_schedules(_profile), do: []

  defp producer_schedule_label(%{} = schedule), do: schedule["label"] || schedule["schedule_id"] || "the primary schedule"

  defp producer_schedule_label(_schedule), do: "the primary schedule"

  defp default_integration_profile(integration_profiles) do
    profiles = rule_profile_list(integration_profiles)

    Enum.find(profiles, &Map.get(&1, "default", false)) ||
      Enum.min_by(profiles, &String.downcase(&1["label"] || &1["provider"]), fn -> nil end)
  end

  defp first_auth_method(profile), do: get_in(profile, ["auth_methods", Access.at(0), "id"]) || ""

  defp credential_method_list(integration_profiles) do
    integration_profiles
    |> integration_profile_list()
    |> Enum.flat_map(fn profile ->
      Enum.map(profile["auth_methods"] || [], fn method ->
        %{provider: profile["provider"], profile: profile, method: method}
      end)
    end)
  end

  defp open_descriptor_secret_form(socket, descriptor, defaults \\ %{}, opts \\ []) do
    params = %{
      "kind" => "descriptor",
      "provider" => descriptor.provider,
      "auth_method" => descriptor.method["id"],
      "name" => Map.get(defaults, "name", ""),
      "description" => Map.get(defaults, "description", ""),
      "fields" => CredentialFieldComponents.values(descriptor.method, %{}, true)
    }

    socket
    |> assign(:secret_descriptor, descriptor)
    |> assign(:secret_form, secret_form(params))
    |> assign(:secret_field_errors, %{})
    |> assign(:secret_return_on_save?, Keyword.get(opts, :return_on_save?, false))
  end

  defp close_secret_form(socket) do
    socket
    |> assign(:secret_form, nil)
    |> assign(:secret_descriptor, nil)
    |> assign(:secret_field_errors, %{})
    |> assign(:secret_return_on_save?, false)
  end

  defp prefill_return_to(socket) do
    case socket.assigns[:prefill_context] do
      %{return_to: return_to} when is_binary(return_to) -> return_to
      _ -> nil
    end
  end

  defp sanitize_secret_form_params(params, nil), do: params

  defp sanitize_secret_form_params(params, descriptor) do
    Map.put(params, "fields", CredentialFieldComponents.values(descriptor.method, params["fields"], true))
  end

  defp descriptor_secret_title(nil), do: nil

  defp descriptor_secret_title(descriptor) do
    "New #{descriptor.profile["label"]} credential"
  end

  # Read back through `values/3` rather than straight from the params, so a
  # secret cannot reach the template whatever was assigned to the form.
  defp secret_form_field_values(%Form{params: params}, descriptor) do
    CredentialFieldComponents.values(descriptor.method, params["fields"], true)
  end

  defp provider_options(integration_profiles) do
    integration_profiles
    |> rule_profile_list()
    |> Enum.map(&{&1["label"], &1["provider"]})
  end

  defp integration_profile_list(integration_profiles) do
    integration_profiles
    |> Map.values()
    |> Enum.sort_by(&String.downcase(&1["label"] || &1["provider"]))
  end

  defp rule_profile_list(integration_profiles) do
    integration_profiles
    |> integration_profile_list()
    |> Enum.filter(&Map.get(&1, "supports_rules", true))
  end

  defp rule_provider_ids(integration_profiles) do
    integration_profiles
    |> rule_profile_list()
    |> Enum.map(& &1["provider"])
  end

  defp scheduled_integration_provider?(provider, integration_profiles),
    do: integration_profiles |> Map.get(to_string(provider)) |> scheduled_integration_profile?()

  defp form_plugin_config(%Form{params: params}) when is_map(params) do
    case Map.get(params, "plugin_config") do
      config when is_map(config) -> config
      _ -> %{}
    end
  end

  defp form_plugin_config(_form), do: %{}

  defp secret_options_for(secrets, provider, auth_method, editing_rule, integration_profiles) do
    descriptor = credential_method(integration_profiles, provider, auth_method)

    secrets
    |> Enum.filter(fn secret ->
      secret_matches_rule?(secret, provider, descriptor) or
        current_binding?(editing_rule, provider, auth_method, secret.id)
    end)
    |> Enum.map(&{secret_label(&1), &1.id})
  end

  defp current_binding?(%{provider: provider, auth_method: method, secret_id: id}, provider, auth_method, id),
    do: to_string(method) == to_string(auth_method)

  defp current_binding?(_, _, _, _), do: false

  defp secret_matches_rule?(secret, provider, %{profile: profile, method: method}) do
    to_string(secret.provider) == to_string(provider) and
      to_string(secret.credential_kind) == method["credential_kind"] and
      secret_auth_method_matches?(secret, profile, method)
  end

  defp secret_matches_rule?(_secret, _provider, _descriptor), do: false

  defp secret_auth_method_matches?(secret, profile, method) do
    case secret |> Map.get(:metadata, %{}) |> normalize_metadata() |> Map.get("auth_method") do
      auth_method when is_binary(auth_method) and auth_method != "" ->
        auth_method == method["id"]

      _missing ->
        profile
        |> Map.get("auth_methods", [])
        |> Enum.count(&(&1["credential_kind"] == method["credential_kind"]))
        |> Kernel.==(1)
    end
  end

  defp secret_label(secret) do
    [secret.provider, secret.name, format_atom(secret.credential_kind)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" / ")
  end

  defp focused_credential_id(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      id -> id
    end
  end

  defp focused_credential_id(_value), do: nil

  defp can_manage?(scope), do: RBAC.can?(scope, "settings.credentials.manage")

  defp format_scope(rule), do: "#{format_atom(rule.scope_type)}: #{rule.scope_value}"

  defp format_purposes(rule) do
    rule
    |> rule_purposes()
    |> Enum.map_join(", ", &String.replace(&1, "_", " "))
  end

  defp rule_purposes(rule) do
    metadata =
      rule
      |> Map.get(:metadata, %{})
      |> normalize_metadata()

    metadata
    |> Map.get("purposes", [to_string(rule.purpose)])
    |> normalize_purpose_values()
  end

  defp form_string(form, field) do
    form
    |> Form.input_value(field)
    |> to_string()
  end

  defp form_purposes(form) do
    form
    |> Form.input_value(:purposes)
    |> normalize_purpose_values()
  end

  defp device_label(device) when is_map(device) do
    first_non_empty([
      Map.get(device, "hostname"),
      Map.get(device, "name"),
      Map.get(device, "uid"),
      Map.get(device, "device_uid"),
      Map.get(device, "id")
    ])
  end

  defp device_address(device) when is_map(device) do
    first_non_empty([
      Map.get(device, "ip"),
      Map.get(device, "device_ip"),
      Map.get(device, "management_ip"),
      "-"
    ])
  end

  defp device_agent(device) when is_map(device) do
    first_non_empty([Map.get(device, "agent_id"), Map.get(device, "agent_uid"), "-"])
  end

  defp first_non_empty(values) when is_list(values) do
    Enum.find_value(values, "-", fn
      value when is_binary(value) ->
        value = String.trim(value)
        if value == "", do: nil, else: value

      value when not is_nil(value) ->
        to_string(value)

      _ ->
        nil
    end)
  end

  defp encode_json(value) do
    case Jason.encode(value, pretty: true) do
      {:ok, json} -> json
      _ -> inspect(value, pretty: true)
    end
  end

  defp format_last_test(%{last_test_status: nil}), do: "Not tested"

  defp format_last_test(rule) do
    [format_atom(rule.last_test_status), rule.last_test_message]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(": ")
  end

  defp runtime_label(rule, profiles, schedules) do
    if scheduled_integration_provider?(rule.provider, profiles) do
      case Map.get(schedules, to_string(rule.id)) do
        %{enabled: true} -> "Scheduled"
        %{} -> "On demand"
        nil -> "Pending"
      end
    else
      if auto_discovery_enabled?(rule), do: "Auto", else: "SRQL"
    end
  end

  defp runtime_badge_class(rule, profiles, schedules) do
    if scheduled_integration_provider?(rule.provider, profiles) do
      case Map.get(schedules, to_string(rule.id)) do
        %{enabled: true} -> "badge-success"
        %{} -> "badge-info"
        nil -> "badge-warning"
      end
    else
      if auto_discovery_enabled?(rule), do: "badge-warning", else: "badge-ghost"
    end
  end

  attr(:rule, :map, required: true)
  attr(:profiles, :list, required: true)
  attr(:schedules, :map, required: true)
  attr(:timezone, :string, required: true)

  defp runtime_status(assigns) do
    assigns =
      assign(
        assigns,
        :scheduled?,
        scheduled_integration_provider?(assigns.rule.provider, assigns.profiles)
      )

    ~H"""
    <%= if @scheduled? do %>
      <%= case Map.get(@schedules, to_string(@rule.id)) do %>
        <% %{last_status: status, last_run_at: last_run_at, last_error: last_error} -> %>
          {status} /
          <.user_time
            id={
              "settings-network-credential-rule-#{dom_id_segment(@rule.id)}-runtime-last-run-at"
            }
            value={last_run_at}
            timezone={@timezone}
            style={:compact}
            fallback="never"
          />
          <%= if last_error do %>
            <span class="text-error text-xs block truncate" title={last_error}>{last_error}</span>
          <% end %>
        <% nil -> %>
          Awaiting provisioning
      <% end %>
    <% else %>
      {format_last_test(@rule)}
    <% end %>
    """
  end

  defp format_atom(nil), do: nil

  defp format_atom(value) when is_atom(value) do
    value
    |> Atom.to_string()
    |> String.replace("_", " ")
  end

  defp format_atom(value), do: to_string(value)

  defp dom_id_segment(value) do
    value
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9_-]+/, "-")
    |> String.trim("-")
  end

  defp format_error(%Ash.Error.Invalid{} = error), do: Exception.message(error)
  defp format_error(%Ash.Error.Forbidden{} = error), do: Exception.message(error)
  defp format_error({field, reason}), do: "#{field}: #{inspect(reason)}"

  defp format_error(reason) when is_atom(reason), do: reason |> to_string() |> String.replace("_", " ")

  defp format_error(reason), do: inspect(reason)
end

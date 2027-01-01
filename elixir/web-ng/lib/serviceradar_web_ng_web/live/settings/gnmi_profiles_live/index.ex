defmodule ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index do
  @moduledoc """
  LiveView for managing gNMI telemetry collector profiles (`/settings/networks/gnmi`).

  Step 2 of the 3-step gNMI onboarding flow:
  Step 1 (`/settings/networks/credentials`) -> Step 2 (`/settings/networks/gnmi`) -> Step 3 (`DeviceLive`).

  All reads, writes, and target previews delegate through
  `ServiceRadarWebNG.Gnmi` with `socket.assigns.current_scope` (the same
  shared domain service backing `/api/admin/gnmi-profiles`). Profile mutations
  automatically schedule desired-state reconciliation.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias AshPhoenix.Form
  alias ServiceRadar.Gnmi.GnmiProfile
  alias ServiceRadarWebNG.Gnmi
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.MetricsPresets
  alias ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.ProfileForm
  alias ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.ProfilesPanel
  alias ServiceRadarWebNGWeb.Settings.Shell
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.Builder

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.networks.manage") do
      socket =
        socket
        |> assign(:page_title, "gNMI Profiles")
        |> assign(:current_path, "/settings/networks/gnmi")
        |> assign(:profiles, [])
        |> assign(:assignments, [])
        |> assign(:assignment_devices, %{})
        |> assign(:profile_target_counts, %{})
        |> assign(:gnmi_credentials, [])
        |> assign(:gnmi_rules, [])
        |> assign(:known_pools, ["pool-core-01"])
        |> assign(:selected_profile, nil)
        |> assign(:show_form, nil)
        |> assign(:ash_form, nil)
        |> assign(:form, nil)
        |> assign(:selected_metric_keys, MetricsPresets.selected_keys_for_preset("standard_interface"))
        |> assign(:subscriptions, [])
        |> assign(:metric_mappings, [])
        |> assign(:custom_subscriptions_json, "[]")
        |> assign(:custom_mappings_json, "[]")
        |> assign(:target_preview, %{count: 0, sample: []})
        |> assign(:builder_open, false)
        |> assign(:builder, Builder.default_builder_state())
        |> assign(:builder_sync, true)

      socket =
        if connected?(socket) do
          load_index_data(socket)
        else
          socket
        end

      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, "You do not have access to gNMI profiles")
       |> push_navigate(to: ~p"/settings/profile")}
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  @impl true
  def handle_event("validate_profile", %{"form" => params}, socket) do
    scope = socket.assigns.current_scope
    prev_preset = to_string(socket.assigns.form[:preset].value || "standard_interface")
    new_preset = to_string(params["preset"] || prev_preset)

    {selected_keys, compiled} =
      resolve_selection_and_compiled(params, prev_preset, new_preset)

    params =
      params
      |> normalize_blank_uuid("credential_secret_id")
      |> normalize_blank_uuid("credential_rule_id")
      |> Map.put("subscriptions", compiled.subscriptions)
      |> Map.put("metric_mappings", compiled.metric_mappings)

    ash_form = Form.validate(socket.assigns.ash_form, params)

    target_preview =
      if connected?(socket) do
        preview_targets(scope, params["target_query"] || "in:devices")
      else
        socket.assigns.target_preview
      end

    {:noreply,
     socket
     |> assign(:ash_form, ash_form)
     |> assign(:form, to_form(ash_form))
     |> assign(:selected_metric_keys, selected_keys)
     |> assign(:subscriptions, compiled.subscriptions)
     |> assign(:metric_mappings, compiled.metric_mappings)
     |> assign(
       :custom_subscriptions_json,
       Map.get(params, "custom_subscriptions_json", Jason.encode!(compiled.subscriptions, pretty: true))
     )
     |> assign(
       :custom_mappings_json,
       Map.get(params, "custom_mappings_json", Jason.encode!(compiled.metric_mappings, pretty: true))
     )
     |> assign(:target_preview, target_preview)}
  end

  def handle_event("select_port", %{"port" => port}, socket) do
    params = Map.put(socket.assigns.ash_form.params || %{}, "port", port)
    ash_form = Form.validate(socket.assigns.ash_form, params)

    {:noreply,
     socket
     |> assign(:ash_form, ash_form)
     |> assign(:form, to_form(ash_form))}
  end

  def handle_event("save_profile", %{"form" => params}, socket) do
    scope = socket.assigns.current_scope
    prev_preset = to_string(socket.assigns.form[:preset].value || "standard_interface")
    new_preset = to_string(params["preset"] || prev_preset)

    {_keys, compiled} = resolve_selection_and_compiled(params, prev_preset, new_preset)

    case decode_custom_overrides(new_preset, params, compiled) do
      {:ok, subscriptions, metric_mappings} ->
        attrs =
          params
          |> normalize_blank_uuid("credential_secret_id")
          |> normalize_blank_uuid("credential_rule_id")
          |> Map.drop(["selected_metrics", "custom_subscriptions_json", "custom_mappings_json"])
          |> Map.put("subscriptions", subscriptions)
          |> Map.put("metric_mappings", metric_mappings)

        persist_profile(socket, scope, attrs)

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("toggle_profile", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    with {:ok, profile} <- Gnmi.get_profile(scope, id),
         {:ok, _updated} <- Gnmi.update_profile(scope, id, %{enabled: not profile.enabled}) do
      {:noreply,
       socket
       |> load_index_data()
       |> put_flash(:info, if(profile.enabled, do: "gNMI profile disabled", else: "gNMI profile enabled"))}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to update profile: #{inspect(reason)}")}
    end
  end

  def handle_event("delete_profile", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case Gnmi.delete_profile(scope, id) do
      :ok ->
        {:noreply,
         socket
         |> load_index_data()
         |> put_flash(:info, "gNMI profile deleted")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to delete profile: #{inspect(reason)}")}
    end
  end

  def handle_event("builder_toggle", _params, socket) do
    {:noreply, assign(socket, :builder_open, not socket.assigns.builder_open)}
  end

  def handle_event("builder_add_filter", _params, socket) do
    filters = Map.get(socket.assigns.builder, "filters", [])

    updated =
      Map.put(
        socket.assigns.builder,
        "filters",
        filters ++ [%{"field" => "hostname", "op" => "contains", "value" => ""}]
      )

    {:noreply,
     socket
     |> assign(:builder, updated)
     |> assign(:builder_sync, false)}
  end

  def handle_event("builder_remove_filter", %{"idx" => idx_str}, socket) do
    idx = String.to_integer(idx_str)
    filters = socket.assigns.builder |> Map.get("filters", []) |> List.delete_at(idx)
    updated = Map.put(socket.assigns.builder, "filters", filters)

    {:noreply,
     socket
     |> assign(:builder, updated)
     |> assign(:builder_sync, false)}
  end

  def handle_event("builder_change", %{"builder" => builder_params}, socket) do
    filters =
      builder_params
      |> Map.get("filters", %{})
      |> Enum.sort_by(fn {k, _v} -> String.to_integer(k) end)
      |> Enum.map(fn {_k, v} -> v end)

    {:noreply,
     socket
     |> assign(:builder, %{"filters" => filters})
     |> assign(:builder_sync, false)}
  end

  def handle_event("builder_apply", _params, socket) do
    query = build_srql_from_filters(Map.get(socket.assigns.builder, "filters", []))
    params = Map.put(socket.assigns.ash_form.params || %{}, "target_query", query)
    ash_form = Form.validate(socket.assigns.ash_form, params)
    preview = preview_targets(socket.assigns.current_scope, query)

    {:noreply,
     socket
     |> assign(:ash_form, ash_form)
     |> assign(:form, to_form(ash_form))
     |> assign(:builder_sync, true)
     |> assign(:target_preview, preview)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <Shell.settings_chrome
        current_path="/settings/networks/gnmi"
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <div class="space-y-4">
          <%= if @show_form in [:new_profile, :edit_profile] do %>
            <ProfileForm.profile_form
              form={@form}
              show_form={@show_form}
              selected_profile={@selected_profile}
              selected_metric_keys={@selected_metric_keys}
              subscriptions={@subscriptions}
              metric_mappings={@metric_mappings}
              custom_subscriptions_json={@custom_subscriptions_json}
              custom_mappings_json={@custom_mappings_json}
              target_preview={@target_preview}
              builder_open={@builder_open}
              builder={@builder}
              builder_sync={@builder_sync}
              gnmi_credentials={@gnmi_credentials}
              gnmi_rules={@gnmi_rules}
              known_pools={@known_pools}
            />
          <% else %>
            <ProfilesPanel.profiles_panel
              profiles={@profiles}
              assignments={@assignments}
              assignment_devices={@assignment_devices}
              profile_target_counts={@profile_target_counts}
            />
          <% end %>
        </div>
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "gNMI Profiles")
    |> assign(:show_form, nil)
    |> assign(:selected_profile, nil)
    |> assign(:ash_form, nil)
    |> assign(:form, nil)
  end

  defp apply_action(socket, :new_profile, params) do
    scope = socket.assigns.current_scope
    preset = params["preset"] || "standard_interface"
    target_query = default_target_query(params)
    port = parse_port_param(params["port"], 6030)
    selected_keys = MetricsPresets.selected_keys_for_preset(preset)
    compiled = MetricsPresets.compile_selection(selected_keys)

    defaults = %{
      "name" => params["name"] || "",
      "preset" => preset,
      "target_query" => target_query,
      "pool_id" => params["pool_id"] || "pool-core-01",
      "partition_id" => "default",
      "port" => port,
      "connection_mode" => "dial_in",
      "tls_mode" => "verified_tls",
      "require_alpn_h2" => true,
      "ca_pem_ref" => "platform-trust-roots",
      "sample_interval_seconds" => 10,
      "heartbeat_interval_seconds" => 60,
      "max_in_flight" => 4,
      "enabled" => true,
      "priority" => 100
    }

    ash_form =
      Form.for_create(GnmiProfile, :create, domain: ServiceRadar.Gnmi, scope: scope, params: defaults)

    preview = if connected?(socket), do: preview_targets(scope, target_query), else: %{count: 0, sample: []}

    socket
    |> assign(:page_title, "New gNMI Profile")
    |> assign(:show_form, :new_profile)
    |> assign(:selected_profile, nil)
    |> assign(:ash_form, ash_form)
    |> assign(:form, to_form(ash_form))
    |> assign(:selected_metric_keys, selected_keys)
    |> assign(:subscriptions, compiled.subscriptions)
    |> assign(:metric_mappings, compiled.metric_mappings)
    |> assign(:custom_subscriptions_json, Jason.encode!(compiled.subscriptions, pretty: true))
    |> assign(:custom_mappings_json, Jason.encode!(compiled.metric_mappings, pretty: true))
    |> assign(:target_preview, preview)
    |> assign(:builder_open, false)
    |> assign(:builder, Builder.default_builder_state())
    |> assign(:builder_sync, true)
  end

  defp apply_action(socket, :edit_profile, %{"id" => id}) do
    scope = socket.assigns.current_scope

    case Gnmi.get_profile(scope, id) do
      {:ok, profile} ->
        ash_form = Form.for_update(profile, :update, domain: ServiceRadar.Gnmi, scope: scope)
        selected_keys = MetricsPresets.selected_keys_from_profile(profile.preset, profile.metric_mappings)

        {subs, mappings} =
          case {profile.subscriptions || [], profile.metric_mappings || [], to_string(profile.preset)} do
            {[], [], preset} when preset != "custom" ->
              compiled =
                MetricsPresets.compile_selection(selected_keys,
                  sample_interval_seconds: profile.sample_interval_seconds || 10,
                  heartbeat_interval_seconds: profile.heartbeat_interval_seconds || 60
                )

              {compiled.subscriptions, compiled.metric_mappings}

            {existing_subs, existing_mappings, _preset} ->
              {existing_subs, existing_mappings}
          end

        preview = if connected?(socket), do: preview_targets(scope, profile.target_query), else: %{count: 0, sample: []}

        socket
        |> assign(:page_title, "Edit #{profile.name}")
        |> assign(:show_form, :edit_profile)
        |> assign(:selected_profile, profile)
        |> assign(:ash_form, ash_form)
        |> assign(:form, to_form(ash_form))
        |> assign(:selected_metric_keys, selected_keys)
        |> assign(:subscriptions, subs)
        |> assign(:metric_mappings, mappings)
        |> assign(:custom_subscriptions_json, Jason.encode!(subs, pretty: true))
        |> assign(:custom_mappings_json, Jason.encode!(mappings, pretty: true))
        |> assign(:target_preview, preview)
        |> assign(:builder_open, false)
        |> assign(:builder, Builder.default_builder_state())
        |> assign(:builder_sync, true)

      _ ->
        socket
        |> put_flash(:error, "gNMI profile not found")
        |> push_navigate(to: ~p"/settings/networks/gnmi")
    end
  end

  defp load_index_data(socket) do
    scope = socket.assigns.current_scope

    profiles =
      case Gnmi.list_profiles(scope) do
        {:ok, list} -> list
        _ -> []
      end

    assignments =
      case Gnmi.list_assignments(scope) do
        {:ok, list} -> list
        _ -> []
      end

    assignment_devices =
      assignments
      |> Enum.map(& &1.device_uid)
      |> then(&Gnmi.devices_by_uid(scope, &1))

    counts =
      Map.new(profiles, fn profile ->
        case Gnmi.preview_targets(scope, profile.target_query) do
          {:ok, %{count: count}} -> {profile.id, {:ok, count}}
          _ -> {profile.id, :unknown}
        end
      end)

    socket
    |> assign(:profiles, profiles)
    |> assign(:assignments, assignments)
    |> assign(:assignment_devices, assignment_devices)
    |> assign(:profile_target_counts, counts)
    |> assign(:gnmi_credentials, Gnmi.list_gnmi_credentials(scope))
    |> assign(:gnmi_rules, Gnmi.list_gnmi_rules(scope))
    |> assign(:known_pools, Gnmi.known_pools(scope))
  end

  defp persist_profile(%{assigns: %{show_form: :new_profile}} = socket, scope, attrs) do
    case Gnmi.create_profile(scope, attrs) do
      {:ok, _profile} ->
        {:noreply,
         socket
         |> load_index_data()
         |> put_flash(:info, "gNMI profile created")
         |> push_navigate(to: ~p"/settings/networks/gnmi")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to create profile: #{format_error(reason)}")}
    end
  end

  defp persist_profile(%{assigns: %{show_form: :edit_profile, selected_profile: profile}} = socket, scope, attrs)
       when not is_nil(profile) do
    case Gnmi.update_profile(scope, profile.id, attrs) do
      {:ok, _updated} ->
        {:noreply,
         socket
         |> load_index_data()
         |> put_flash(:info, "gNMI profile updated")
         |> push_navigate(to: ~p"/settings/networks/gnmi")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to update profile: #{format_error(reason)}")}
    end
  end

  defp persist_profile(socket, _scope, _attrs) do
    {:noreply, put_flash(socket, :error, "gNMI profile form is not ready")}
  end

  defp resolve_selection_and_compiled(params, prev_preset, new_preset) do
    sample_sec = parse_positive_int(params["sample_interval_seconds"], 10)
    heartbeat_sec = parse_positive_int(params["heartbeat_interval_seconds"], 60)

    selected_keys =
      if new_preset != prev_preset and new_preset != "custom" do
        MetricsPresets.selected_keys_for_preset(new_preset)
      else
        params
        |> Map.get("selected_metrics", [])
        |> List.wrap()
        |> Enum.map(&to_string/1)
        |> Enum.reject(&(&1 == ""))
      end

    compiled =
      MetricsPresets.compile_selection(selected_keys,
        sample_interval_seconds: sample_sec,
        heartbeat_interval_seconds: heartbeat_sec
      )

    {selected_keys, compiled}
  end

  defp decode_custom_overrides("custom", params, compiled) do
    subs_raw = Map.get(params, "custom_subscriptions_json")
    maps_raw = Map.get(params, "custom_mappings_json")

    with {:ok, subs} <- decode_json_list(subs_raw, compiled.subscriptions, "custom subscriptions"),
         {:ok, mappings} <- decode_json_list(maps_raw, compiled.metric_mappings, "custom metric mappings") do
      {:ok, subs, mappings}
    end
  end

  defp decode_custom_overrides(_preset, _params, compiled) do
    {:ok, compiled.subscriptions, compiled.metric_mappings}
  end

  defp decode_json_list(nil, default, _label), do: {:ok, default}
  defp decode_json_list("", default, _label), do: {:ok, default}

  defp decode_json_list(raw, _default, label) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, list} when is_list(list) -> {:ok, list}
      _ -> {:error, "Invalid JSON array in #{label}"}
    end
  end

  defp preview_targets(scope, target_query) do
    case Gnmi.preview_targets(scope, target_query) do
      {:ok, preview} -> preview
      _ -> %{count: 0, sample: []}
    end
  end

  defp default_target_query(%{"target_query" => q}) when is_binary(q) and q != "", do: q

  defp default_target_query(%{"device_uid" => uid}) when is_binary(uid) and uid != "",
    do: ~s(in:devices uid:"#{String.replace(uid, "\"", "\\\"")}")

  defp default_target_query(_), do: "in:devices"

  defp parse_port_param(val, default) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {port, ""} when port in 1..65_535 -> port
      _ -> default
    end
  end

  defp parse_port_param(_, default), do: default

  defp parse_positive_int(val, default) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {num, ""} when num > 0 -> num
      _ -> default
    end
  end

  defp parse_positive_int(val, _default) when is_integer(val) and val > 0, do: val
  defp parse_positive_int(_, default), do: default

  defp normalize_blank_uuid(params, key) do
    case Map.get(params, key) do
      val when val in ["", nil] -> Map.put(params, key, nil)
      _ -> params
    end
  end

  defp build_srql_from_filters([]), do: "in:devices"

  defp build_srql_from_filters(filters) do
    clauses =
      filters
      |> Enum.map(fn f ->
        field = String.trim(to_string(f["field"] || ""))
        value = String.trim(to_string(f["value"] || ""))
        op = f["op"] || "contains"

        cond do
          field == "" or value == "" -> nil
          op == "equals" -> ~s(#{field}:"#{escape_srql(value)}")
          true -> ~s(#{field}:"%#{escape_srql(value)}%")
        end
      end)
      |> Enum.reject(&is_nil/1)

    Enum.join(["in:devices" | clauses], " ")
  end

  defp escape_srql(val), do: val |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")

  defp format_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, "; ", &Map.get(&1, :message, inspect(&1)))
  end

  defp format_error(reason), do: inspect(reason)
end

defmodule ServiceRadarWebNGWeb.Settings.SysmonProfilesLive.Index do
  @moduledoc """
  LiveView for managing sysmon profiles configuration.

  Provides UI for:
  - Host Health Profiles: Admin-managed monitoring configuration profiles with SRQL targeting
  """
  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.Settings.SysmonProfilesLive.Builder
  import ServiceRadarWebNGWeb.Settings.SysmonProfilesLive.Panels
  import ServiceRadarWebNGWeb.Settings.SysmonProfilesLive.ProfileForm

  alias AshPhoenix.Form
  alias ServiceRadar.AgentConfig.Compilers.SysmonCompiler
  alias ServiceRadar.SysmonProfiles.SysmonProfile
  alias ServiceRadarWebNG.HostHealth
  alias ServiceRadarWebNGWeb.Settings.Shell

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    if HostHealth.authorize(scope) == :ok do
      socket =
        socket
        |> assign(:page_title, "Host Health Profiles")
        |> assign(:profiles, if(connected?(socket), do: load_profiles(scope), else: []))
        |> assign(:selected_profile, nil)
        |> assign(:show_form, nil)
        |> assign(:ash_form, nil)
        |> assign(:form, nil)
        |> assign(:json_preview, nil)
        |> assign(:target_device_count, nil)
        |> assign(:builder_open, false)
        |> assign(:builder, default_builder_state())
        |> assign(:builder_sync, true)

      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, "You do not have access to Host Health profiles")
       |> push_navigate(to: ~p"/settings/profile")}
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Host Health Profiles")
    |> assign(:show_form, nil)
    |> assign(:ash_form, nil)
    |> assign(:form, nil)
    |> assign(:selected_profile, nil)
    |> assign(:json_preview, nil)
    |> assign(:builder_open, false)
    |> assign(:builder, default_builder_state())
    |> assign(:builder_sync, true)
  end

  defp apply_action(socket, :new_profile, _params) do
    scope = socket.assigns.current_scope

    ash_form =
      Form.for_create(SysmonProfile, :create, domain: ServiceRadar.SysmonProfiles, scope: scope)

    socket
    |> assign(:page_title, "New Host Health Profile")
    |> assign(:show_form, :new_profile)
    |> assign(:selected_profile, nil)
    |> assign(:ash_form, ash_form)
    |> assign(:form, to_form(ash_form))
    |> assign(:json_preview, nil)
    |> assign(:builder_open, false)
    |> assign(:builder, default_builder_state())
    |> assign(:builder_sync, true)
    |> assign(:target_device_count, nil)
  end

  defp apply_action(socket, :edit_profile, %{"id" => id}) do
    if connected?(socket), do: edit_profile(socket, id), else: socket
  end

  defp edit_profile(socket, id) do
    case load_profile(socket.assigns.current_scope, id) do
      nil ->
        socket
        |> put_flash(:error, "Profile not found")
        |> push_navigate(to: ~p"/settings/sysmon")

      profile ->
        scope = socket.assigns.current_scope

        ash_form =
          Form.for_update(profile, :update, domain: ServiceRadar.SysmonProfiles, scope: scope)

        json_preview = compile_profile_preview(profile)
        device_count = count_target_devices(scope, profile.target_query)

        # Parse the existing target_query into builder state if possible
        {builder, builder_sync} = parse_target_query_to_builder(profile.target_query)

        socket
        |> assign(:page_title, "Edit #{profile.name}")
        |> assign(:show_form, :edit_profile)
        |> assign(:selected_profile, profile)
        |> assign(:ash_form, ash_form)
        |> assign(:form, to_form(ash_form))
        |> assign(:json_preview, json_preview)
        |> assign(:target_device_count, device_count)
        |> assign(:builder_open, false)
        |> assign(:builder, builder)
        |> assign(:builder_sync, builder_sync)
    end
  end

  @impl true
  def handle_event("validate_profile", %{"form" => params}, socket) do
    scope = socket.assigns.current_scope
    params = transform_array_fields(params, socket.assigns.selected_profile)
    target_query = Map.get(params, "target_query")
    device_count = count_target_devices(scope, target_query)
    ash_form = Form.validate(socket.assigns.ash_form, params)
    {parsed_builder, builder_sync} = parse_target_query_to_builder(target_query)

    builder =
      if builder_sync or socket.assigns.builder_sync do
        parsed_builder
      else
        socket.assigns.builder
      end

    socket =
      socket
      |> assign(:ash_form, ash_form)
      |> assign(:form, to_form(ash_form))
      |> assign(:target_device_count, device_count)
      |> assign(:builder_sync, builder_sync)
      |> assign(:builder, builder)

    {:noreply, socket}
  end

  def handle_event("save_profile", %{"form" => params}, socket) do
    params = transform_array_fields(params, socket.assigns.selected_profile)
    ash_form = Form.validate(socket.assigns.ash_form, params)
    scope = socket.assigns.current_scope

    case Form.submit(ash_form, params: params) do
      {:ok, _profile} ->
        action = if socket.assigns.show_form == :new_profile, do: "created", else: "updated"

        {:noreply,
         socket
         |> assign(:profiles, load_profiles(scope))
         |> put_flash(:info, "Profile #{action}. Connected agents will receive the updated config.")
         |> push_navigate(to: ~p"/settings/sysmon")}

      {:error, ash_form} ->
        {:noreply,
         socket
         |> assign(:ash_form, ash_form)
         |> assign(:form, to_form(ash_form))}
    end
  end

  def handle_event("toggle_profile", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case load_profile(scope, id) do
      nil ->
        {:noreply, put_flash(socket, :error, "Profile not found")}

      profile ->
        new_enabled = !profile.enabled

        case HostHealth.update(scope, id, %{enabled: new_enabled}) do
          {:ok, _updated} ->
            {:noreply,
             socket
             |> assign(:profiles, load_profiles(scope))
             |> put_flash(
               :info,
               "Profile #{if new_enabled, do: "enabled", else: "disabled"}. Connected agents will receive the updated config."
             )}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to update profile")}
        end
    end
  end

  def handle_event("delete_profile", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case HostHealth.delete(scope, id) do
      :ok ->
        {:noreply,
         socket
         |> assign(:profiles, load_profiles(scope))
         |> put_flash(:info, "Profile deleted. Connected agents will receive the updated config.")}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Profile not found")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to delete profile")}
    end
  end

  def handle_event("preview_json", %{"id" => id}, socket) do
    case load_profile(socket.assigns.current_scope, id) do
      nil ->
        {:noreply, put_flash(socket, :error, "Profile not found")}

      profile ->
        json_preview = compile_profile_preview(profile)
        {:noreply, assign(socket, :json_preview, json_preview)}
    end
  end

  def handle_event("close_preview", _, socket) do
    {:noreply, assign(socket, :json_preview, nil)}
  end

  # Builder event handlers

  def handle_event("builder_toggle", _params, socket) do
    builder_open = !socket.assigns.builder_open

    socket =
      if builder_open do
        form_data = current_form_params(socket.assigns.ash_form)
        fallback_query = socket.assigns.selected_profile && socket.assigns.selected_profile.target_query
        target_query = Map.get(form_data, "target_query", fallback_query)
        {builder, builder_sync} = parse_target_query_to_builder(target_query)

        socket
        |> assign(:builder_open, true)
        |> assign(:builder, builder)
        |> assign(:builder_sync, builder_sync)
      else
        assign(socket, :builder_open, false)
      end

    {:noreply, socket}
  end

  def handle_event("builder_change", %{"builder" => builder_params}, socket) do
    builder = update_builder(socket.assigns.builder, builder_params)

    socket =
      socket
      |> assign(:builder, builder)
      |> maybe_sync_builder_to_form()

    {:noreply, socket}
  end

  def handle_event("builder_add_filter", _params, socket) do
    builder = socket.assigns.builder

    filters =
      builder
      |> Map.get("filters", [])
      |> List.wrap()

    updated_builder = Map.put(builder, "filters", filters ++ [empty_filter()])

    socket =
      socket
      |> assign(:builder, updated_builder)
      |> maybe_sync_builder_to_form()

    {:noreply, socket}
  end

  def handle_event("builder_remove_filter", %{"idx" => idx_str}, socket) do
    builder = socket.assigns.builder

    filters =
      builder
      |> Map.get("filters", [])
      |> List.wrap()

    index =
      case Integer.parse(idx_str) do
        {i, ""} -> i
        _ -> -1
      end

    updated_filters =
      filters
      |> Enum.with_index()
      |> Enum.reject(fn {_f, i} -> i == index end)
      |> Enum.map(fn {f, _i} -> f end)

    updated_builder = Map.put(builder, "filters", updated_filters)

    socket =
      socket
      |> assign(:builder, updated_builder)
      |> maybe_sync_builder_to_form()

    {:noreply, socket}
  end

  def handle_event("builder_apply", _params, socket) do
    query = build_target_query(socket.assigns.builder)

    {:noreply,
     socket
     |> assign(:builder_sync, true)
     |> apply_builder_query(query)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <Shell.settings_chrome
        current_path="/settings/sysmon"
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <div class="space-y-4">
          <!-- Content based on form state -->
          <%= if @show_form in [:new_profile, :edit_profile] do %>
            <.profile_form
              form={@form}
              show_form={@show_form}
              selected_profile={@selected_profile}
              json_preview={@json_preview}
              target_device_count={@target_device_count}
              builder_open={@builder_open}
              builder={@builder}
              builder_sync={@builder_sync}
            />
          <% else %>
            <.profiles_panel profiles={@profiles} json_preview={@json_preview} />
          <% end %>
        </div>

        <!-- JSON Preview Modal -->
        <.json_preview_modal :if={@json_preview && @show_form == nil} json_preview={@json_preview} />
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  # Helper Functions

  defp load_profiles(scope) do
    case HostHealth.list(scope) do
      {:ok, profiles} ->
        profiles

      {:error, _} ->
        []
    end
  end

  defp load_profile(scope, id) do
    case HostHealth.get(scope, id) do
      {:ok, profile} -> profile
      {:error, _} -> nil
    end
  end

  defp compile_profile_preview(profile) do
    config = SysmonCompiler.compile_profile(profile)
    Jason.encode!(config, pretty: true)
  rescue
    _ -> "{\"error\": \"Failed to compile config\"}"
  end

  defp count_target_devices(_scope, query) when query in [nil, ""], do: nil

  defp count_target_devices(scope, query) do
    case HostHealth.preview(scope, query) do
      {:ok, count} -> count
      {:error, _} -> nil
    end
  end

  defp maybe_sync_builder_to_form(socket) do
    if socket.assigns.builder_sync do
      apply_builder_query(socket, build_target_query(socket.assigns.builder))
    else
      socket
    end
  end

  defp apply_builder_query(socket, query) do
    params =
      socket.assigns.ash_form
      |> current_form_params()
      |> Map.put("target_query", query)

    ash_form = Form.validate(socket.assigns.ash_form, params)
    device_count = count_target_devices(socket.assigns.current_scope, query)

    socket
    |> assign(:ash_form, ash_form)
    |> assign(:form, to_form(ash_form))
    |> assign(:target_device_count, device_count)
  end

  defp current_form_params(ash_form) do
    Map.new(Form.params(ash_form) || %{}, fn {k, v} -> {to_string(k), v} end)
  end

  defp transform_array_fields(params, original) do
    params
    |> transform_csv_to_array("disk_paths", original && original.disk_paths)
    |> transform_csv_to_array("disk_exclude_paths", original && original.disk_exclude_paths)
    |> transform_csv_to_array("cgroup_roots", original && original.cgroup_roots)
    |> transform_csv_to_array("cgroup_include", original && original.cgroup_include)
    |> transform_csv_to_array("cgroup_exclude", original && original.cgroup_exclude)
    |> normalize_process_limit()
    |> normalize_cgroup_limit()
  end

  defp normalize_cgroup_limit(params) do
    case Map.get(params, "cgroup_limit") do
      "" -> Map.put(params, "cgroup_limit", "32")
      _ -> params
    end
  end

  defp normalize_process_limit(params) do
    case Map.get(params, "process_limit") do
      "" -> Map.put(params, "process_limit", "25")
      value when is_integer(value) and value < 0 -> Map.put(params, "process_limit", 0)
      _ -> params
    end
  end

  defp transform_csv_to_array(params, field, original) do
    case Map.get(params, field) do
      nil ->
        params

      value when is_binary(value) ->
        array =
          if is_list(original) and value == path_text(original) do
            original
          else
            parse_csv_paths(value)
          end

        Map.put(params, field, array)

      value when is_list(value) ->
        params

      _ ->
        params
    end
  end

  defp parse_csv_paths(""), do: []

  defp parse_csv_paths(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end
end

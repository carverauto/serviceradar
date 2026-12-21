defmodule ServiceRadarWebNGWeb.Settings.DeviceGroupsLive do
  @moduledoc """
  Device groups and device group grants.

  The tree: create, rename, move and delete device groups. A group that still
  has member devices or child groups cannot be deleted; the refusal is shown.

  The grants: give a user group scoped permissions (`devices.update` and camera
  viewing) over a device group and its descendants. Camera grants can be
  configured but are not honored by camera pages yet. A grant only widens access;
  fleet-wide permissions from role profiles are unaffected.
  """

  use ServiceRadarWebNGWeb, :live_view

  use Permit.Phoenix.LiveView,
    authorization_module: ServiceRadarWebNGWeb.Authorization,
    resource_module: ServiceRadar.Identity.DeviceGroupGrant

  alias ServiceRadar.Identity.DeviceGroupGrant
  alias ServiceRadar.Identity.DeviceGroupGrantPolicy
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadarWebNG.DeviceGroups
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Settings.DeviceGroupsLive.Components
  alias ServiceRadarWebNGWeb.Settings.Shell

  @route "/settings/auth/device-groups"

  @impl true
  def mount(_params, _session, socket) do
    if RBAC.can?(socket.assigns.current_scope, "settings.rbac.manage") do
      socket =
        socket
        |> assign(:page_title, "Device Groups")
        |> assign(:group_options, [])
        |> assign(:group_parents, %{})
        |> assign(:user_group_options, [])
        |> assign(:grant_ids, %{})
        |> stream_configure(:groups, dom_id: &"device-group-#{&1.id}")
        |> stream_configure(:grants, dom_id: &"device-group-grant-#{&1.id}")
        |> stream(:groups, [])
        |> stream(:grants, [])
        |> assign(:load_error, nil)
        |> assign(:editing_group_id, nil)
        |> assign(:group_form, group_form(%{}))
        |> assign(:edit_form, edit_form(%{}))
        |> assign(:grant_form, grant_form(%{}))
        |> assign(:scopable_permissions, AuthorizationContext.scopable_permissions())

      {:ok, if(connected?(socket), do: load(socket), else: socket)}
    else
      {:ok,
       socket
       |> put_flash(:error, "Admin access required")
       |> redirect(to: ~p"/settings/profile")}
    end
  end

  @impl true
  def handle_event("create_group", %{"group" => params}, socket) do
    attrs = group_attrs(params)

    case DeviceGroups.create(socket.assigns.current_scope, attrs) do
      {:ok, group} ->
        {:noreply,
         socket
         |> assign(:group_form, group_form(%{}))
         |> put_flash(:info, "Created device group #{group.name}")
         |> load()}

      {:error, error} ->
        {:noreply,
         socket
         |> assign(:group_form, group_form(params))
         |> put_flash(:error, error_message(error))}
    end
  end

  def handle_event("edit_group", %{"id" => id}, socket) do
    case DeviceGroups.get(socket.assigns.current_scope, id) do
      {:ok, group} ->
        params = %{"name" => group.name, "desc" => group.desc || "", "parent_id" => group.parent_id || ""}
        {:noreply, socket |> assign(:editing_group_id, id) |> assign(:edit_form, edit_form(params))}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, error_message(error))}
    end
  end

  def handle_event("cancel_edit_group", _params, socket) do
    {:noreply, assign(socket, :editing_group_id, nil)}
  end

  def handle_event("update_group", %{"group" => params}, socket) do
    id = socket.assigns.editing_group_id

    case DeviceGroups.update(socket.assigns.current_scope, id, group_attrs(params)) do
      {:ok, group} ->
        {:noreply,
         socket
         |> assign(:editing_group_id, nil)
         |> put_flash(:info, "Saved device group #{group.name}")
         |> load()}

      {:error, error} ->
        {:noreply,
         socket
         |> assign(:edit_form, edit_form(params))
         |> put_flash(:error, error_message(error))}
    end
  end

  def handle_event("delete_group", %{"id" => id}, socket) do
    case DeviceGroups.delete(socket.assigns.current_scope, id) do
      :ok -> {:noreply, socket |> put_flash(:info, "Deleted device group") |> load()}
      {:error, error} -> {:noreply, put_flash(socket, :error, error_message(error))}
    end
  end

  def handle_event("save_grant", %{"grant" => params}, socket) do
    permissions = params |> Map.get("permissions", []) |> List.wrap() |> Enum.reject(&(&1 == ""))
    user_group_id = Map.get(params, "user_group_id", "")
    device_group_id = Map.get(params, "device_group_id", "")
    scope = socket.assigns.current_scope

    result =
      case Map.get(socket.assigns.grant_ids, {user_group_id, device_group_id}) do
        nil ->
          DeviceGroupGrantPolicy.create(scope, %{
            user_group_id: user_group_id,
            device_group_id: device_group_id,
            permissions: permissions
          })

        grant_id ->
          DeviceGroupGrantPolicy.update(scope, grant_id, %{permissions: permissions})
      end

    case result do
      {:ok, _grant} ->
        {:noreply,
         socket
         |> assign(:grant_form, grant_form(%{}))
         |> put_flash(:info, "Saved device group grant")
         |> load()}

      {:error, error} ->
        {:noreply,
         socket
         |> assign(:grant_form, grant_form(params))
         |> put_flash(:error, error_message(error))}
    end
  end

  def handle_event("delete_grant", %{"id" => id}, socket) do
    case DeviceGroupGrantPolicy.delete(socket.assigns.current_scope, id) do
      {:ok, _grant} -> {:noreply, socket |> put_flash(:info, "Removed device group grant") |> load()}
      {:error, error} -> {:noreply, put_flash(socket, :error, error_message(error))}
    end
  end

  @impl true
  def event_mapping do
    Map.merge(Permit.Phoenix.LiveView.default_event_mapping(), %{
      "create_group" => :create,
      "edit_group" => :read,
      "cancel_edit_group" => :read,
      "update_group" => :update,
      "delete_group" => :delete,
      "save_grant" => :create,
      "delete_grant" => :delete
    })
  end

  @impl true
  def skip_preload, do: [:index, :read, :create, :update, :delete]

  @impl true
  def handle_unauthorized(_action, socket) do
    {:halt,
     socket
     |> put_flash(:error, "Admin access required")
     |> push_navigate(to: ~p"/settings/profile")}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :route, @route)

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <Shell.settings_chrome
        current_path={@route}
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <div class="space-y-6">
          <div class="space-y-1">
            <.ui_badge size="sm" variant="outline">Users &amp; Access</.ui_badge>
            <h1 class="text-2xl font-semibold">Device groups</h1>
            <p class="text-sm text-sr-muted">
              Organize devices into a tree of groups, then let user groups edit devices in a group
              and everything below it. Grants add to what role profiles allow; they never take
              access away. Camera permissions can be granted already, but camera pages do not
              honor them yet: camera access still needs the fleet-wide permission.
            </p>
          </div>

          <p :if={@load_error} id="device-groups-load-error" class="text-sm text-sr-danger">
            {@load_error}
          </p>

          <Components.group_tree
            groups={@streams.groups}
            group_options={@group_options}
            group_parents={@group_parents}
            group_form={@group_form}
            edit_form={@edit_form}
            editing_group_id={@editing_group_id}
          />

          <Components.grants
            grants={@streams.grants}
            any_grants?={@grant_ids != %{}}
            group_options={@group_options}
            user_group_options={@user_group_options}
            grant_form={@grant_form}
            scopable_permissions={@scopable_permissions}
          />
        </div>
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  defp load(socket) do
    scope = socket.assigns.current_scope

    with {:ok, groups} <- DeviceGroups.list_tree(scope),
         {:ok, user_groups} <- read_user_groups(scope),
         {:ok, grants} <- read_grants(scope) do
      labels = DeviceGroups.labels(groups)
      parents = Map.new(groups, &{&1.id, &1.parent_id})
      user_group_names = Map.new(user_groups, &{&1.id, &1.name})

      socket
      |> assign(:group_options, DeviceGroups.options(groups))
      |> assign(:group_parents, parents)
      |> update(:editing_group_id, fn id -> if Map.has_key?(parents, id), do: id end)
      |> assign(:user_group_options, Enum.map(user_groups, &{&1.name, &1.id}))
      |> assign(:grant_ids, Map.new(grants, &{{&1.user_group_id, &1.device_group_id}, &1.id}))
      |> stream(:groups, Enum.map(groups, &Map.put(&1, :label, labels[&1.id])), reset: true)
      |> stream(:grants, Enum.map(grants, &grant_row(&1, labels, user_group_names)), reset: true)
      |> assign(:load_error, nil)
    else
      {:error, error} -> assign(socket, :load_error, "Could not load device groups: " <> error_message(error))
    end
  end

  defp read_user_groups(scope) do
    UserGroup
    |> Ash.Query.for_read(:device_group_grant_picker, %{}, scope: scope)
    |> Ash.read(scope: scope)
  end

  defp read_grants(scope) do
    DeviceGroupGrant
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(scope: scope)
  end

  defp grant_row(grant, labels, user_group_names) do
    %{
      id: grant.id,
      user_group: Map.get(user_group_names, grant.user_group_id, grant.user_group_id),
      device_group: Map.get(labels, grant.device_group_id, grant.device_group_id),
      permissions: grant.permissions
    }
  end

  defp group_attrs(params) do
    %{
      name: params |> Map.get("name", "") |> String.trim(),
      desc: blank_to_nil(Map.get(params, "desc")),
      parent_id: blank_to_nil(Map.get(params, "parent_id"))
    }
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)

  defp group_form(params), do: to_form(params, as: :group)
  defp edit_form(params), do: to_form(params, as: :group, id: "edit_group")
  defp grant_form(params), do: to_form(params, as: :grant)

  defp error_message(:current_authority_denied), do: "You are not authorized to manage device group grants"
  defp error_message(:device_group_grant_not_found), do: "That grant no longer exists"
  defp error_message(%Ash.Error.Forbidden{}), do: "You are not authorized to make that change"

  defp error_message(%{__exception__: true, errors: [_ | _] = errors}), do: Enum.map_join(errors, "; ", &error_message/1)

  defp error_message(%{__exception__: true} = error), do: Exception.message(error)
  defp error_message(error) when is_binary(error), do: error
  defp error_message(error), do: inspect(error)
end

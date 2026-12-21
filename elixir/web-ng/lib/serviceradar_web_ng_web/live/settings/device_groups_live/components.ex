defmodule ServiceRadarWebNGWeb.Settings.DeviceGroupsLive.Components do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  @permission_labels %{
    "devices.update" => "Edit devices",
    "devices.cameras.view" => "View cameras (not yet enforced)",
    "devices.cameras.recordings.view" => "View camera recordings (not yet enforced)"
  }

  attr(:groups, :list, required: true)
  attr(:group_form, :any, required: true)
  attr(:edit_form, :any, required: true)
  attr(:editing_group_id, :string, default: nil)

  def group_tree(assigns) do
    ~H"""
    <section id="device-group-tree" class="space-y-3">
      <h2 class="text-lg font-semibold">Groups</h2>

      <p :if={@groups == []} class="text-sm text-sr-muted">No device groups yet.</p>

      <ul :if={@groups != []} class="divide-y divide-sr-line rounded-sr-control border border-sr-line">
        <li :for={group <- @groups} id={"device-group-#{group.id}"} class="px-3 py-2">
          <div
            :if={@editing_group_id != group.id}
            class="flex flex-wrap items-center justify-between gap-2"
            style={"padding-left: #{group.depth * 1.25}rem"}
          >
            <div>
              <span class="font-medium">{group.name}</span>
              <span class="ml-2 text-xs text-sr-muted">{group.member_count} device(s)</span>
              <p :if={group.desc} class="text-xs text-sr-muted">{group.desc}</p>
            </div>
            <div class="flex gap-2">
              <.ui_button size="xs" variant="ghost" phx-click="edit_group" phx-value-id={group.id}>
                Edit
              </.ui_button>
              <.ui_button
                size="xs"
                variant="ghost"
                phx-click="delete_group"
                phx-value-id={group.id}
                data-confirm={"Delete device group #{group.path}?"}
              >
                Delete
              </.ui_button>
            </div>
          </div>

          <.form
            :if={@editing_group_id == group.id}
            for={@edit_form}
            id="device-group-edit-form"
            phx-submit="update_group"
            class="grid gap-3 sm:grid-cols-3"
          >
            <.input field={@edit_form[:name]} type="text" label="Name" required />
            <.input
              field={@edit_form[:parent_id]}
              type="select"
              label="Parent"
              prompt="(top level)"
              options={parent_options(@groups, group.id)}
            />
            <.input field={@edit_form[:desc]} type="text" label="Description" />
            <div class="flex gap-2 sm:col-span-3">
              <.ui_button type="submit" size="sm" variant="primary">Save</.ui_button>
              <.ui_button type="button" size="sm" variant="ghost" phx-click="cancel_edit_group">
                Cancel
              </.ui_button>
            </div>
          </.form>
        </li>
      </ul>

      <.form
        for={@group_form}
        id="device-group-create-form"
        phx-submit="create_group"
        class="grid gap-3 rounded-sr-control border border-sr-line p-3 sm:grid-cols-3"
      >
        <.input field={@group_form[:name]} type="text" label="New group name" required />
        <.input
          field={@group_form[:parent_id]}
          type="select"
          label="Parent"
          prompt="(top level)"
          options={Enum.map(@groups, &{&1.path, &1.id})}
        />
        <.input field={@group_form[:desc]} type="text" label="Description" />
        <div class="sm:col-span-3">
          <.ui_button type="submit" size="sm" variant="primary">Create group</.ui_button>
        </div>
      </.form>
    </section>
    """
  end

  attr(:grants, :list, required: true)
  attr(:groups, :list, required: true)
  attr(:user_groups, :list, required: true)
  attr(:grant_form, :any, required: true)
  attr(:scopable_permissions, :list, required: true)

  def grants(assigns) do
    assigns =
      assigns
      |> assign(:group_paths, Map.new(assigns.groups, &{&1.id, &1.path}))
      |> assign(:user_group_names, Map.new(assigns.user_groups, &{&1.id, &1.name}))

    ~H"""
    <section id="device-group-grants" class="space-y-3">
      <h2 class="text-lg font-semibold">Grants</h2>
      <p class="text-sm text-sr-muted">
        A grant covers the device group and every group below it. Saving a grant for a user group
        and device group that already have one replaces its permissions.
      </p>

      <p :if={@grants == []} class="text-sm text-sr-muted">No grants yet.</p>

      <table :if={@grants != []} class="w-full text-sm">
        <thead>
          <tr class="text-left text-xs text-sr-muted">
            <th class="py-1">User group</th>
            <th class="py-1">Device group</th>
            <th class="py-1">Permissions</th>
            <th class="py-1"></th>
          </tr>
        </thead>
        <tbody>
          <tr
            :for={grant <- @grants}
            id={"device-group-grant-#{grant.id}"}
            class="border-t border-sr-line"
          >
            <td class="py-2">
              {Map.get(@user_group_names, grant.user_group_id, grant.user_group_id)}
            </td>
            <td class="py-2">
              {Map.get(@group_paths, grant.device_group_id, grant.device_group_id)}
            </td>
            <td class="py-2">{Enum.map_join(grant.permissions, ", ", &permission_label/1)}</td>
            <td class="py-2 text-right">
              <.ui_button
                size="xs"
                variant="ghost"
                phx-click="delete_grant"
                phx-value-id={grant.id}
                data-confirm="Remove this grant?"
              >
                Remove
              </.ui_button>
            </td>
          </tr>
        </tbody>
      </table>

      <.form
        for={@grant_form}
        id="device-group-grant-form"
        phx-submit="save_grant"
        class="grid gap-3 rounded-sr-control border border-sr-line p-3 sm:grid-cols-2"
      >
        <.input
          field={@grant_form[:user_group_id]}
          type="select"
          label="User group"
          prompt="Choose a user group"
          options={Enum.map(@user_groups, &{&1.name, &1.id})}
        />
        <.input
          field={@grant_form[:device_group_id]}
          type="select"
          label="Device group"
          prompt="Choose a device group"
          options={Enum.map(@groups, &{&1.path, &1.id})}
        />
        <fieldset class="sm:col-span-2">
          <legend class="text-sm font-medium">Permissions</legend>
          <input type="hidden" name="grant[permissions][]" value="" />
          <label
            :for={key <- @scopable_permissions}
            class="mr-4 inline-flex items-center gap-1 text-sm"
          >
            <input
              type="checkbox"
              name="grant[permissions][]"
              value={key}
              checked={key in List.wrap(@grant_form.params["permissions"])}
            />
            {permission_label(key)}
          </label>
        </fieldset>
        <div class="sm:col-span-2">
          <.ui_button type="submit" size="sm" variant="primary">Save grant</.ui_button>
        </div>
      </.form>
    </section>
    """
  end

  defp permission_label(key), do: Map.get(@permission_labels, key, key)

  # A group cannot move under itself or its descendants; the server refuses it
  # too, this only keeps the obvious wrong choices out of the list.
  defp parent_options(groups, group_id) do
    case Enum.find(groups, &(&1.id == group_id)) do
      nil ->
        Enum.map(groups, &{&1.path, &1.id})

      group ->
        prefix = group.path <> ServiceRadarWebNG.DeviceGroups.path_separator()

        groups
        |> Enum.reject(&(&1.id == group_id or String.starts_with?(&1.path, prefix)))
        |> Enum.map(&{&1.path, &1.id})
    end
  end
end

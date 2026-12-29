defmodule ServiceRadarWebNGWeb.InterfaceLive.SettingsAuth do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]

  alias ServiceRadarWebNG.RBAC

  @permission "devices.update"
  @denied_message "You do not have permission to update interface settings."

  def denied_message, do: @denied_message

  def authorize_update(socket) do
    scope = Map.get(socket.assigns, :current_scope)

    case RBAC.authorize_current(scope, []) do
      {:ok, current} ->
        socket = assign(socket, :current_scope, current)

        if RBAC.can?(current, @permission) do
          {:ok, socket}
        else
          {:error, socket}
        end

      {:error, :permission_revoked} ->
        restricted = if is_map(scope), do: Map.put(scope, :permissions, MapSet.new()), else: scope
        {:error, assign(socket, :current_scope, restricted)}
    end
  end
end

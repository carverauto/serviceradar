defmodule ServiceRadarWebNGWeb.CameraLive.CameraRemoval do
  @moduledoc """
  Operator camera removal and restore for the camera pages.

  Removing a camera retires its source as `operator_removed` without deleting
  its device (`ServiceRadar.Camera.Lifecycle.remove/2`, which requires
  `devices.delete` and closes the camera's relays). Restoring is refused while
  the camera's device is deleted.
  """

  import Phoenix.LiveView, only: [put_flash: 3]

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Camera.Lifecycle
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.CameraLifecycleView

  require Logger

  @manage_permission "devices.delete"

  @doc "Whether `scope` may remove and restore cameras."
  @spec can_manage?(term()) :: boolean()
  def can_manage?(scope), do: RBAC.can?(scope, @manage_permission)

  @doc "Removes the camera; flashes the outcome. Returns `{:ok | :error, socket}`."
  @spec remove(Socket.t(), String.t()) :: {:ok | :error, Socket.t()}
  def remove(socket, source_id) do
    case Lifecycle.remove(source_id, scope: socket.assigns.current_scope) do
      {:ok, source} ->
        {:ok, put_flash(socket, :info, "Removed #{label(source)}. Its recordings stay available.")}

      {:error, reason} ->
        log_failure("remove", source_id, reason)
        {:error, put_flash(socket, :error, CameraLifecycleView.remove_error(reason))}
    end
  end

  @doc "Restores a removed camera; flashes the outcome. Returns `{:ok | :error, socket}`."
  @spec restore(Socket.t(), String.t()) :: {:ok | :error, Socket.t()}
  def restore(socket, source_id) do
    case Lifecycle.restore(source_id, scope: socket.assigns.current_scope) do
      {:ok, source} ->
        {:ok, put_flash(socket, :info, "Restored #{label(source)}.")}

      {:error, reason} ->
        log_failure("restore", source_id, reason)
        {:error, put_flash(socket, :error, CameraLifecycleView.restore_error(reason))}
    end
  end

  defp label(source), do: source.display_name || source.vendor_camera_id || "the camera"

  defp log_failure(_action, _source_id, reason)
       when reason in [:forbidden, :not_found, :already_retired, :not_retired, :device_deleted], do: :ok

  defp log_failure(action, source_id, reason) do
    Logger.warning("Camera #{action} failed for #{source_id}: #{inspect(reason, limit: 20, printable_limit: 200)}")
  end
end

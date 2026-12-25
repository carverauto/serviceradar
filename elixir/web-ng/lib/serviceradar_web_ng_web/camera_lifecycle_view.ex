defmodule ServiceRadarWebNGWeb.CameraLifecycleView do
  @moduledoc """
  User-facing wording for a camera source's lifecycle (active, missing or
  retired), shared by the camera pages, the relay API and the relay viewers.

  A retired camera is never streamed: relay open is refused with
  `{:error, :camera_retired}`. Its recordings stay reachable until retention
  removes them, and every page that shows them labels the camera "Removed".
  """

  @relay_refused "This camera was removed, so it has no live view. Its retained recordings stay available."
  @missing_reason "Its vendor no longer reports this camera, so it has no live view."

  @reason_labels %{
    "device_deleted" => "its device was deleted",
    "vendor_removed" => "its vendor stopped reporting it",
    "operator_removed" => "an operator removed it"
  }

  @doc "Whether the source is retired."
  @spec retired?(term()) :: boolean()
  def retired?(%{retired_at: %DateTime{}}), do: true
  def retired?(_source), do: false

  @doc "Whether the source is missing: not retired, but no longer reported by its vendor."
  @spec missing?(term()) :: boolean()
  def missing?(%{retired_at: nil, missing_since: %DateTime{}}), do: true
  def missing?(_source), do: false

  @doc """
  The availability status a reader shows: `"missing"` for a missing source,
  otherwise `stored_status`. A missing source is never shown as available.
  """
  @spec availability_status(term(), String.t() | nil) :: String.t() | nil
  def availability_status(source, stored_status) do
    if missing?(source), do: "missing", else: stored_status
  end

  @doc "Why a missing camera has no live view."
  @spec missing_reason() :: String.t()
  def missing_reason, do: @missing_reason

  @doc "Why a camera was retired, as a clause (\"its device was deleted\")."
  @spec reason_label(String.t() | nil) :: String.t()
  def reason_label(reason), do: Map.get(@reason_labels, reason, "it was removed")

  @doc "The message shown when relay open is refused for a retired camera."
  @spec relay_refused_message() :: String.t()
  def relay_refused_message, do: @relay_refused

  @doc "The message shown when relay open is refused for an offline, unavailable, or disabled camera."
  @spec unavailable_message(String.t() | nil) :: String.t()
  def unavailable_message(status) when is_binary(status) do
    trimmed = String.trim(status)
    label = if trimmed == "", do: "unavailable", else: String.downcase(trimmed)
    "This camera is #{label}, so it has no live view."
  end

  def unavailable_message(_status), do: "This camera is unavailable, so it has no live view."

  @doc """
  A live tile for a retired camera: no session, the removed state, and the
  retire time and reason the page renders.
  """
  @spec retired_tile(map()) :: map()
  def retired_tile(source) do
    %{
      camera_source_id: source.id,
      sensor_kind: Map.get(source, :sensor_kind),
      label: source.display_name || source.vendor_camera_id || "Camera",
      detail: "Removed camera",
      session: nil,
      error: @relay_refused,
      retired: %{at: source.retired_at, reason: source.retired_reason}
    }
  end

  @doc """
  A live tile for a missing camera: listed but unavailable, with no session.
  Its relay is never opened.
  """
  @spec missing_tile(map()) :: map()
  def missing_tile(source) do
    %{
      camera_source_id: source.id,
      sensor_kind: Map.get(source, :sensor_kind),
      label: source.display_name || source.vendor_camera_id || "Camera",
      detail: "Missing camera",
      source_status: "missing",
      session: nil,
      error: @missing_reason,
      missing: %{since: source.missing_since}
    }
  end

  @doc "Flash text for a failed camera removal."
  @spec remove_error(term()) :: String.t()
  def remove_error(:forbidden), do: "You are not authorized to remove cameras."
  def remove_error(:not_found), do: "That camera no longer exists."
  def remove_error(:already_retired), do: "That camera was already removed."
  def remove_error(_reason), do: "The camera could not be removed. Try again."

  @doc "Flash text for a failed camera restore."
  @spec restore_error(term()) :: String.t()
  def restore_error(:forbidden), do: "You are not authorized to restore cameras."
  def restore_error(:not_found), do: "That camera no longer exists."
  def restore_error(:not_retired), do: "That camera is not removed."

  def restore_error(:device_deleted),
    do: "This camera's device is deleted. Restore the device before restoring the camera."

  def restore_error(_reason), do: "The camera could not be restored. Try again."
end

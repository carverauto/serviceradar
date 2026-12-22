defmodule ServiceRadarWebNGWeb.CameraAccessRecheck do
  @moduledoc """
  Periodic re-check of the cameras a connected LiveView shows.

  A page arms one timer from its connected mount, handles `message/0` by
  checking the camera ids it displays, and rearms after every check whatever
  the result. A grant removed after the page opened therefore takes the camera
  off the page within `interval_ms/0`, whether or not the tile holds a relay
  session.

  A failed read returns `:error`, so the page keeps what it shows until the
  next check rather than blanking every tile on a database hiccup.
  """

  alias ServiceRadarWebNGWeb.CameraAccess

  @interval_ms 15_000
  @message :recheck_camera_access

  @doc "The message a page receives when its check is due."
  @spec message() :: atom()
  def message, do: @message

  @doc "The re-check period in milliseconds."
  @spec interval_ms() :: pos_integer()
  def interval_ms, do: @interval_ms

  @doc "Arms the next check for the calling process."
  @spec schedule() :: reference()
  def schedule, do: Process.send_after(self(), @message, @interval_ms)

  @doc "Which of `ids` the caller may still view, or `:error` when the check could not run."
  @spec viewable(term(), [term()]) :: {:ok, MapSet.t(String.t())} | :error
  def viewable(scope, ids), do: fetch(&CameraAccess.fetch_viewable_ids/2, scope, camera_ids(ids))

  @doc """
  Which of `ids` the caller may still view, and which have recordings the
  caller may open, in one query each. `:error` when either read failed, so the
  page keeps its tiles and links until the next check.
  """
  @spec check(term(), [term()]) ::
          {:ok, %{viewable: MapSet.t(String.t()), recordings: MapSet.t(String.t())}} | :error
  def check(scope, ids) do
    with {:ok, viewable} <- viewable(scope, ids),
         {:ok, recordings} <- fetch(&CameraAccess.fetch_recording_ids/2, scope, camera_ids(ids)) do
      {:ok, %{viewable: viewable, recordings: recordings}}
    end
  end

  @doc """
  The cameras the caller may view, as a value that compares equal while the
  grants behind it are unchanged: `:all`, or the set of granted group ids.
  """
  @spec view_scope(term()) :: :all | {:device_groups, MapSet.t(String.t())}
  def view_scope(scope) do
    case CameraAccess.view_scope(scope) do
      :all -> :all
      {:device_groups, ids} -> {:device_groups, MapSet.new(ids)}
    end
  end

  @doc "Whether a tile shows a camera that `viewable` no longer contains."
  @spec lost?(map(), MapSet.t(String.t())) :: boolean()
  def lost?(tile, viewable) do
    case Map.get(tile, :camera_source_id) do
      id when is_binary(id) -> not MapSet.member?(viewable, id)
      _ -> false
    end
  end

  defp camera_ids(ids), do: ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

  defp fetch(_fetcher, _scope, []), do: {:ok, MapSet.new()}

  defp fetch(fetcher, scope, ids) do
    case fetcher.(scope, ids) do
      {:ok, allowed} -> {:ok, allowed}
      {:error, _reason} -> :error
    end
  end
end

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
  def viewable(scope, ids) do
    case ids |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        {:ok, MapSet.new()}

      camera_ids ->
        case CameraAccess.fetch_viewable_ids(scope, camera_ids) do
          {:ok, allowed} -> {:ok, allowed}
          {:error, _reason} -> :error
        end
    end
  end

  @doc """
  Keeps the tiles whose camera the caller may still view. A tile without a
  `camera_source_id` (an empty viewport) is kept.
  """
  @spec retain_viewable(term(), [map()]) :: {:ok, [map()]} | :error
  def retain_viewable(scope, tiles) when is_list(tiles) do
    with {:ok, allowed} <- viewable(scope, Enum.map(tiles, &Map.get(&1, :camera_source_id))) do
      {:ok, Enum.filter(tiles, &viewable_tile?(&1, allowed))}
    end
  end

  defp viewable_tile?(tile, allowed) do
    case Map.get(tile, :camera_source_id) do
      id when is_binary(id) -> MapSet.member?(allowed, id)
      _ -> true
    end
  end
end

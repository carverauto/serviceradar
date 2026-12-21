defmodule ServiceRadar.Camera.Poster do
  @moduledoc """
  Picks the still image shown for a camera that is not playing live
  (OpenSpec `add-camera-walls-and-dashboard-catalog`, design D6).

  Sources, in order:

    1. the newest playable recording thumbnail whose block started inside the
       freshness window, for a viewer who may view recordings;
    2. the camera's cached edge snapshot, at most a day old.

  When neither is fresh, a new still is requested from the edge
  (`ServiceRadar.Camera.EdgeSnapshot`). The caller does not wait for it: the
  older cached still is served meanwhile, and the next request sees the new one.

  A relay session's latest keyframe is not a source: it is H.264, and nothing in
  the deployment turns one into a JPEG on request.

  The caller must already have authorized the viewer for `source`.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.EdgeSnapshot
  alias ServiceRadar.Camera.Snapshot
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Camera.Thumbnail

  require Ash.Query

  @fresh_seconds 5 * 60
  @max_age_seconds 24 * 60 * 60

  @type still :: %{image: binary(), captured_at: DateTime.t(), source: :recording | :cache}

  @doc "How recent a still must be for no newer one to be requested, in seconds."
  @spec fresh_seconds() :: pos_integer()
  def fresh_seconds, do: @fresh_seconds

  @doc "How old a cached still may be and still be shown, in seconds."
  @spec max_age_seconds() :: pos_integer()
  def max_age_seconds, do: @max_age_seconds

  @doc """
  The still for `source`, or `{:none, reason}`, where the reason is `"pending"`
  or the class of the last failure.

  Options: `:recordings?` - whether the viewer may view recordings (default
  `false`); `:now`; and `:dispatch`, passed to `EdgeSnapshot.request/2`.
  """
  @spec fetch(Source.t(), keyword()) :: {:ok, still()} | {:none, String.t()} | {:error, term()}
  def fetch(source, opts \\ [])

  def fetch(%Source{retired_at: %DateTime{}}, _opts), do: {:error, :camera_retired}

  def fetch(%Source{} = source, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with :none <- recording_still(source, Keyword.get(opts, :recordings?, false), now) do
      source |> cached_still(now) |> refresh(source, now, opts)
    end
  end

  defp refresh({:error, _reason} = error, _source, _now, _opts), do: error

  defp refresh(cached, source, now, opts) do
    if fresh?(cached, now) do
      cached
    else
      reason =
        EdgeSnapshot.request(source, opts |> Keyword.take([:dispatch]) |> Keyword.put(:now, now))

      if cached == :none, do: {:none, reason}, else: cached
    end
  end

  defp fresh?({:ok, still}, now), do: DateTime.diff(now, still.captured_at) < @fresh_seconds
  defp fresh?(:none, _now), do: false

  defp recording_still(_source, false, _now), do: :none

  defp recording_still(source, true, now) do
    case Thumbnail.latest_for_camera(source.id, DateTime.shift(now, second: -@fresh_seconds)) do
      {:ok, still} -> {:ok, Map.put(still, :source, :recording)}
      {:error, :thumbnail_not_found} -> :none
      {:error, _reason} = error -> error
    end
  end

  defp cached_still(source, now) do
    oldest = DateTime.shift(now, second: -@max_age_seconds)
    actor = SystemActor.system(:camera_poster)

    Snapshot
    |> Ash.Query.filter(camera_source_id == ^source.id and captured_at >= ^oldest)
    |> Ash.Query.select([:camera_source_id, :image, :captured_at])
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, nil} -> :none
      {:ok, row} -> {:ok, %{image: row.image, captured_at: row.captured_at, source: :cache}}
      {:error, _reason} = error -> error
    end
  end
end

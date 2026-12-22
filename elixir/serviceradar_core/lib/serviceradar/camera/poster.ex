defmodule ServiceRadar.Camera.Poster do
  @moduledoc """
  Picks the still image shown for a camera that is not playing live
  (OpenSpec `add-camera-walls-and-dashboard-catalog`, design D6).

  The newer of two stills, each at most a day old and not dated after now:

    * the newest playable recording thumbnail, for a viewer who may view
      recordings;
    * the camera's cached edge snapshot.

  A thumbnail from the freshness window is served without reading the cache.
  When neither is fresh, a new still is requested from the edge
  (`ServiceRadar.Camera.EdgeSnapshot`). The caller does not wait for it: the
  older still is served meanwhile, and the next request sees the new one.

  A relay session's latest keyframe is not a source yet: it is H.264, and the
  media worker that makes recording thumbnails takes only recorded blocks.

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

  @doc "How old a still may be and still be shown, in seconds."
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

    recording = recording_still(source, Keyword.get(opts, :recordings?, false), now)

    if fresh?(recording, now) do
      recording
    else
      recording |> newer(cached_still(source, now)) |> refresh(source, now, opts)
    end
  end

  defp newer({:error, _reason} = error, _still), do: error
  defp newer(_still, {:error, _reason} = error), do: error
  defp newer(still, :none), do: still
  defp newer(:none, still), do: still

  defp newer({:ok, a}, {:ok, b}) do
    if DateTime.after?(a.captured_at, b.captured_at), do: {:ok, a}, else: {:ok, b}
  end

  defp refresh({:error, _reason} = error, _source, _now, _opts), do: error

  defp refresh(still, source, now, opts) do
    if fresh?(still, now) do
      still
    else
      reason =
        EdgeSnapshot.request(source, opts |> Keyword.take([:dispatch]) |> Keyword.put(:now, now))

      if still == :none, do: {:none, reason}, else: still
    end
  end

  defp fresh?({:ok, still}, now), do: DateTime.diff(now, still.captured_at) < @fresh_seconds
  defp fresh?(_none_or_error, _now), do: false

  defp recording_still(_source, false, _now), do: :none

  defp recording_still(source, true, now) do
    oldest = DateTime.shift(now, second: -@max_age_seconds)

    case Thumbnail.latest_for_camera(source.id, oldest, now) do
      {:ok, still} -> {:ok, Map.put(still, :source, :recording)}
      {:error, :thumbnail_not_found} -> :none
      {:error, _reason} = error -> error
    end
  end

  defp cached_still(source, now) do
    oldest = DateTime.shift(now, second: -@max_age_seconds)
    actor = SystemActor.system(:camera_poster)

    Snapshot
    |> Ash.Query.filter(
      camera_source_id == ^source.id and captured_at >= ^oldest and captured_at <= ^now
    )
    |> Ash.Query.select([:camera_source_id, :image, :captured_at])
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, nil} -> :none
      {:ok, row} -> {:ok, %{image: row.image, captured_at: row.captured_at, source: :cache}}
      {:error, _reason} = error -> error
    end
  end
end

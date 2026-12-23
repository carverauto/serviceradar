defmodule ServiceRadarWebNG.CameraFleetSummary do
  @moduledoc """
  Camera fleet counts for the dashboard camera card.

  Counts are aggregates over every camera the caller may view, read through
  `ServiceRadar.Camera.Source`'s `:viewable` action: retired cameras are not
  shown and not counted. A missing camera (complete vendor snapshots stopped
  reporting it) is counted, as missing and offline, and never as available.
  """

  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Camera.Source

  require Ash.Query

  @available_statuses ["available", "online", "active", "healthy"]
  @tile_limit 4

  @type t :: %{
          total: non_neg_integer(),
          online: non_neg_integer(),
          offline: non_neg_integer(),
          missing: non_neg_integer(),
          recording: non_neg_integer(),
          tiles: [map()]
        }

  @doc "An empty summary, for a caller that cannot read cameras."
  @spec empty() :: t()
  def empty, do: %{total: 0, online: 0, offline: 0, missing: 0, recording: 0, tiles: []}

  @doc """
  Summarizes the cameras `scope` may view: `total`, `online` (available and not
  missing), `missing`, `offline` (everything not available, missing included),
  `recording` (cameras with a live relay feeding media) and up to four `tiles`.
  """
  @spec summarize(map()) :: t()
  def summarize(scope) do
    viewable = Ash.Query.for_read(Source, :viewable, %{}, scope: scope)

    with {:ok, total} <- Ash.count(viewable, scope: scope),
         {:ok, online} <- Ash.count(available(viewable), scope: scope),
         {:ok, missing} <- Ash.count(Ash.Query.filter(viewable, not is_nil(missing_since)), scope: scope),
         {:ok, tiles} <- tiles(viewable, scope) do
      %{
        total: total,
        online: online,
        offline: max(total - online, 0),
        missing: missing,
        recording: recording_count(scope),
        tiles: tiles
      }
    else
      {:error, _reason} -> empty()
    end
  end

  defp available(query) do
    Ash.Query.filter(query, is_nil(missing_since) and availability_status in ^@available_statuses)
  end

  defp tiles(viewable, scope) do
    viewable
    |> Ash.Query.sort(display_name: :asc, device_uid: :asc, id: :asc)
    |> Ash.Query.limit(@tile_limit)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, sources} -> {:ok, Enum.map(sources, &tile/1)}
      {:error, _} = error -> error
    end
  end

  defp tile(source) do
    %{
      id: source.id,
      sensor_kind: source.sensor_kind,
      label: source.display_name || source.device_uid || "Camera",
      status: tile_status(source)
    }
  end

  defp tile_status(%{missing_since: %DateTime{}}), do: "missing"
  defp tile_status(source), do: source.availability_status || "unknown"

  # Distinct cameras whose relay is feeding media now. Bounded by relay
  # capacity, not by fleet size.
  defp recording_count(scope) do
    now = DateTime.utc_now()

    RelaySession
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.filter(
      status == :active and not is_nil(media_ingest_id) and media_ingest_id != "" and
        (is_nil(lease_expires_at) or lease_expires_at > ^now) and is_nil(camera_source.retired_at)
    )
    |> Ash.Query.select([:camera_source_id])
    |> Ash.read(scope: scope)
    |> case do
      {:ok, sessions} -> sessions |> Enum.map(& &1.camera_source_id) |> Enum.uniq() |> length()
      {:error, _reason} -> 0
    end
  end
end

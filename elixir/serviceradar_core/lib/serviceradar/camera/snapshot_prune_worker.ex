defmodule ServiceRadar.Camera.SnapshotPruneWorker do
  @moduledoc """
  Removes cached camera stills too old to be shown, so the image of a camera
  nobody views, or one that was removed, does not stay in the database.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.Poster
  alias ServiceRadar.Camera.Snapshot

  require Ash.Query

  @impl Oban.Worker
  def perform(_job), do: prune(DateTime.utc_now())

  @doc """
  Removes the stills past the display age at `now`. A row whose claim or
  cooldown is still running loses only its image; any other row whose still,
  or last request, is past the display age is deleted.
  """
  @spec prune(DateTime.t()) :: :ok | {:error, term()}
  def prune(now) do
    cutoff = DateTime.shift(now, second: -Poster.max_age_seconds())

    opts = [
      actor: SystemActor.system(:camera_snapshot_prune),
      strategy: [:atomic, :stream],
      return_errors?: true
    ]

    expired =
      Snapshot
      |> Ash.Query.filter(captured_at < ^cutoff and next_request_at > ^now)
      |> Ash.bulk_update(:expire, %{}, opts)

    deleted =
      Snapshot
      |> Ash.Query.filter(
        next_request_at <= ^now and
          (captured_at < ^cutoff or (is_nil(captured_at) and requested_at < ^cutoff))
      )
      |> Ash.bulk_destroy(:destroy, %{}, opts)

    case Enum.flat_map([expired, deleted], &errors/1) do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp errors(%Ash.BulkResult{status: :success}), do: []
  defp errors(%Ash.BulkResult{errors: errors}), do: errors
end

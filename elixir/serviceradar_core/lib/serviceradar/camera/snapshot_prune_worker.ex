defmodule ServiceRadar.Camera.SnapshotPruneWorker do
  @moduledoc """
  Deletes cached camera stills too old to be shown, so the image of a camera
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

  @doc "Deletes the rows whose still, or last request, is past the display age at `now`."
  @spec prune(DateTime.t()) :: :ok | {:error, term()}
  def prune(now) do
    cutoff = DateTime.shift(now, second: -Poster.max_age_seconds())

    Snapshot
    |> Ash.Query.filter(captured_at < ^cutoff or (is_nil(captured_at) and requested_at < ^cutoff))
    |> Ash.bulk_destroy(:destroy, %{},
      actor: SystemActor.system(:camera_snapshot_prune),
      strategy: [:atomic, :stream],
      return_errors?: true
    )
    |> case do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{errors: errors} -> {:error, errors}
    end
  end
end

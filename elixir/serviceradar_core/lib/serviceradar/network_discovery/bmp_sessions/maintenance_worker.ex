defmodule ServiceRadar.NetworkDiscovery.BmpSessions.MaintenanceWorker do
  @moduledoc """
  Periodic Oban worker maintaining BMP peer session confidence, retirement, and
  inventory joins:

  1. Marks sessions `unknown` when a connected router's BMP liveness heartbeat
     lapses beyond the configured timeout.
  2. Retires sessions whose joined router device was deleted (excluding merge
     tombstones, which are re-joined to the surviving device in step 4).
  3. Retires sessions continuously `down` or `unknown` for at least 7 days.
  4. Re-joins sessions lacking a matched device/interface (or referencing a
     merged device tombstone) once inventory learns the router address or
     interface subnet.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 5,
    unique: [period: :infinity, states: :incomplete]

  alias ServiceRadar.NetworkDiscovery.BmpSessions.Joiner
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Projector

  @impl Oban.Worker
  def perform(_job) do
    with {:ok, _lapsed} <- Projector.lapse_stale_connections(),
         {:ok, _deleted_dev} <- Projector.retire_sessions_for_deleted_devices(),
         {:ok, _expired} <- Projector.retire_expired_sessions(),
         {:ok, _rejoined} <- Joiner.reconcile_unmatched() do
      :ok
    end
  end
end

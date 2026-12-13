defmodule ServiceRadarCoreElx.CameraRecording.ArchiveCapacityAlertsJob do
  @moduledoc """
  Records the archive space warnings every five minutes. It runs apart from
  `ArchiveRetentionJob` so that a missing delete credential, a closed recovery
  gate or an unreachable provider does not silence them.
  """

  # ServiceRadar runs OSS Oban (Oban.Engines.Basic), not Oban Pro.
  # credo:disable-for-next-line Jump.CredoChecks.UseObanProWorker
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias ServiceRadar.Camera.ArchiveCapacityAlerts

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: ArchiveCapacityAlerts.run()
end

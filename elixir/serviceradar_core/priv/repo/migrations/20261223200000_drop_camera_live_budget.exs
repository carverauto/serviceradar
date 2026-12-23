defmodule ServiceRadar.Repo.Migrations.DropCameraLiveBudget do
  @moduledoc """
  Drops `camera_live_claims` and `camera_live_budget_settings`. There is no limit
  on how many live cameras one person may watch: viewers of a camera share one
  relay, so another viewer costs no camera stream.

  Claims expired within a minute and the settings row held only the limit, so no
  data worth keeping is lost. The tables are dropped by name and without CASCADE,
  so a dependency this migration does not know about makes it fail.

  A core of the build that had the limit can run during the rollout. It cannot
  open new camera relays until it is replaced.
  """

  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("DROP TABLE IF EXISTS platform.camera_live_claims")
    execute("DROP TABLE IF EXISTS platform.camera_live_budget_settings")
  end

  def down do
    raise Ecto.MigrationError,
      message: "The live camera limit tables are not restored: nothing reads them."
  end
end

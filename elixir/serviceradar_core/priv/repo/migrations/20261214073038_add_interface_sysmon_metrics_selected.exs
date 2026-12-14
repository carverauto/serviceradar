defmodule ServiceRadar.Repo.Migrations.AddInterfaceSysmonMetricsSelected do
  @moduledoc """
  Adds the Sysmon chart selection to `platform.interface_settings`.

  Existing rows stay NULL, which inherits the stored metrics selection.
  """

  use Ecto.Migration

  def change do
    alter table(:interface_settings, prefix: "platform") do
      add(:sysmon_metrics_selected, {:array, :text})
    end
  end
end

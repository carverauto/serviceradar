defmodule ServiceRadar.Repo.Migrations.AddDetailsToAddonStatuses do
  use Ecto.Migration

  def up do
    alter table(:addon_statuses, prefix: "platform") do
      add_if_not_exists :details, :map, null: false, default: %{}
    end
  end

  def down do
    alter table(:addon_statuses, prefix: "platform") do
      remove_if_exists :details, :map
    end
  end
end

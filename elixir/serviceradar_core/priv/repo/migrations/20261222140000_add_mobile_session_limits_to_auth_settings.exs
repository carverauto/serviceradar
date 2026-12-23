defmodule ServiceRadar.Repo.Migrations.AddMobileSessionLimitsToAuthSettings do
  @moduledoc """
  Adds the mobile sign-in limits administrators can change.

  The `auth_settings` table is a singleton managed manually (the resource sets
  `migrate? false`), so the columns are added by hand here.
  """

  use Ecto.Migration

  def up do
    alter table(:auth_settings, prefix: "platform") do
      add(:mobile_idle_days, :integer, null: false, default: 30)
      add(:mobile_absolute_days, :integer, null: false, default: 90)
      add(:mobile_unverified_sso_hours, :integer, null: false, default: 24)
    end
  end

  def down do
    alter table(:auth_settings, prefix: "platform") do
      remove(:mobile_idle_days)
      remove(:mobile_absolute_days)
      remove(:mobile_unverified_sso_hours)
    end
  end
end

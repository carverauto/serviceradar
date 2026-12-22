defmodule ServiceRadar.Repo.Migrations.GrantDevicesGroupsAssign do
  @moduledoc """
  Carries device group assignment over to the new `devices.groups.assign`
  permission.

  Assigning a device to a group used to need only `devices.update`. Every role
  profile, built-in or custom, that holds `devices.update` gains the new key so
  no operator loses the ability. Built-in profiles would also pick it up from the
  catalog on the next seeder run; updating them here closes the window before
  that run. Re-running is a no-op.
  """

  use Ecto.Migration

  @prefix "platform"

  def up do
    execute("""
    UPDATE #{@prefix}.role_profiles
    SET permissions = array_append(permissions, 'devices.groups.assign')
    WHERE 'devices.update' = ANY(permissions)
      AND NOT ('devices.groups.assign' = ANY(permissions))
    """)
  end

  def down do
    execute("""
    UPDATE #{@prefix}.role_profiles
    SET permissions = array_remove(permissions, 'devices.groups.assign')
    """)
  end
end

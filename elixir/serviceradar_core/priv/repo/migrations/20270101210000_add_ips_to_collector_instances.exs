defmodule ServiceRadar.Repo.Migrations.AddIpsToCollectorInstances do
  @moduledoc """
  Adds nullable `pod_ip` and `host_ip` columns to `platform.collector_instances`
  so attested enrollment and renewal can record Kubernetes runtime addresses.
  """

  use Ecto.Migration

  @prefix "platform"

  def up do
    alter table(:collector_instances, prefix: @prefix) do
      add_if_not_exists :pod_ip, :text
      add_if_not_exists :host_ip, :text
    end
  end

  def down do
    alter table(:collector_instances, prefix: @prefix) do
      remove_if_exists :host_ip, :text
      remove_if_exists :pod_ip, :text
    end
  end
end

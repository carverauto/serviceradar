defmodule ServiceRadar.Automation.Ansible.LaunchTargets do
  @moduledoc false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.AutomationTargetHold
  alias ServiceRadar.Automation.Ansible.AwxHostMembership
  alias ServiceRadar.Inventory.Device

  require Ash.Query

  @actor SystemActor.system(:ansible_launch_targets)

  def ensure_live(device_uids) do
    uids = Enum.uniq(device_uids)

    Device
    |> Ash.Query.filter(uid in ^uids and is_nil(deleted_at) and is_nil(source_retired_at))
    |> Ash.count(actor: @actor)
    |> case do
      {:ok, count} when count == length(uids) -> :ok
      {:ok, _} -> {:error, :target_no_longer_authorized}
      {:error, _} = error -> error
    end
  end

  def load_memberships(ids) do
    query = Ash.Query.filter(AwxHostMembership, id in ^ids)

    with {:ok, rows} <- Ash.read(query, actor: @actor),
         true <- length(rows) == length(ids) || {:error, :membership_set_drift},
         :ok <- ensure_live(Enum.map(rows, & &1.canonical_device_uid)) do
      by_id = Map.new(rows, &{&1.id, &1})
      {:ok, Enum.map(ids, &Map.fetch!(by_id, &1))}
    end
  end

  def active_holds(device_uids) do
    AutomationTargetHold
    |> Ash.Query.filter(active == true and canonical_device_uid in ^device_uids)
    |> Ash.Query.select([:canonical_device_uid])
    |> Ash.read(actor: @actor)
  end
end

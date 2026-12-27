defmodule ServiceRadar.Inventory.Changes.SetAcknowledgedBy do
  @moduledoc false
  # Stamps who acknowledged a deleted-device sighting.
  use Ash.Resource.Change

  alias ServiceRadar.Inventory.Changes.SetResolvedBy

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.force_change_attribute(
      changeset,
      :acknowledged_by,
      SetResolvedBy.actor_name(context.actor)
    )
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end

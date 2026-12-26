defmodule ServiceRadar.Inventory.MergeAuditNotifier do
  @moduledoc """
  Ash notifier that publishes cluster-wide identity transitions when a
  `MergeAudit` row is recorded.
  """

  use Ash.Notifier

  alias Ash.Notifier.Notification
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Inventory.MergeAudit

  @impl Ash.Notifier
  def notify(%Notification{
        resource: MergeAudit,
        action: %{type: :create},
        data: %MergeAudit{} = record
      }) do
    DevicePubSub.broadcast_identity_transition(record)
    :ok
  end

  def notify(_notification), do: :ok
end

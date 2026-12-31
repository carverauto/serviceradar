defmodule ServiceRadar.Security.RuntimeFeatureSettings.Notifier do
  @moduledoc """
  Post-commit Ash notifier broadcasting runtime feature toggle changes across
  the cluster so `ServiceRadar.Security.RuntimeFeatureSettingsRuntime` on every
  `core-elx` and `web-ng` node reloads immediately.
  """

  use Ash.Notifier

  alias Ash.Notifier.Notification
  alias ServiceRadar.Ash.NotificationQueue

  @topic "runtime_feature_settings:changed"

  @doc "PubSub topic used for runtime feature settings change notifications."
  @spec topic() :: String.t()
  def topic, do: @topic

  @impl true
  def notify(%Notification{
        resource: ServiceRadar.Security.RuntimeFeatureSettings,
        action: %{type: type, name: action_name},
        data: record
      })
      when type in [:create, :update] and is_map(record) do
    group = group_for_action(action_name)

    payload = %{
      group: group,
      revision: Map.get(record, :revision),
      updated_at: Map.get(record, :updated_at)
    }

    NotificationQueue.after_commit(fn ->
      if pubsub_running?() do
        Phoenix.PubSub.broadcast(
          ServiceRadar.PubSub,
          @topic,
          {:runtime_feature_settings_updated, payload}
        )
      end
    end)

    :ok
  end

  def notify(_notification), do: :ok

  defp group_for_action(:update_mcp), do: :mcp
  defp group_for_action(:update_remote_access), do: :remote_access
  defp group_for_action(:update_prefix_tags), do: :prefix_tags
  defp group_for_action(:update_geoip), do: :geoip
  defp group_for_action(:update_artifact_sync), do: :artifact_sync
  defp group_for_action(:update_artifact_retention), do: :artifact_retention
  defp group_for_action(:update_identity_policy), do: :identity_policy
  defp group_for_action(:update_catalog_refresh), do: :catalog_refresh
  defp group_for_action(_other), do: nil

  defp pubsub_running? do
    is_pid(Process.whereis(ServiceRadar.PubSub))
  end
end

defmodule ServiceRadar.Identity.OAuthClientNotifier do
  @moduledoc """
  Ash notifier for scoped OAuth client lifecycle events.

  Publishes OCSF audit entries via `ServiceRadar.Events.AuditNotifier` when
  scoped RUM session-summary or docs-search credentials are created, rotated, or
  revoked. Never includes raw secrets or bcrypt hashes in audit details.
  """

  use Ash.Notifier

  alias Ash.Notifier.Notification
  alias ServiceRadar.Events.AuditNotifier
  alias ServiceRadar.Identity.OAuthClient

  @web_property_actions [
    :create_for_web_property,
    :rotate_for_web_property,
    :revoke_for_web_property
  ]
  @docs_search_actions [
    :create_docs_search_client,
    :rotate_docs_search_client,
    :revoke_docs_search_client
  ]

  @impl Ash.Notifier
  def notify(
        %Notification{
          resource: OAuthClient,
          action: %{name: action_name},
          data: %{web_property_id: web_property_id} = record
        } = notification
      )
      when is_binary(web_property_id) and action_name in @web_property_actions do
    AuditNotifier.write_async(notification,
      action: audit_action(action_name),
      resource_type: "rum_session_summary_oauth_client",
      resource_id: to_string(record.id),
      resource_name: record.name,
      details: %{
        client_id: to_string(record.id),
        web_property_id: to_string(web_property_id),
        secret_prefix: record.secret_prefix,
        secret_version: record.secret_version,
        scopes: record.scopes,
        enabled: record.enabled,
        revoked_at: format_datetime(record.revoked_at)
      }
    )

    :ok
  end

  def notify(
        %Notification{resource: OAuthClient, action: %{name: action_name}, data: record} =
          notification
      )
      when action_name in @docs_search_actions do
    AuditNotifier.write_async(notification,
      action: audit_action(action_name),
      resource_type: "docs_search_oauth_client",
      resource_id: to_string(record.id),
      resource_name: record.name,
      details: %{
        client_id: to_string(record.id),
        secret_prefix: record.secret_prefix,
        secret_version: record.secret_version,
        scopes: record.scopes,
        enabled: record.enabled,
        revoked_at: format_datetime(record.revoked_at)
      }
    )

    :ok
  end

  def notify(_notification), do: :ok

  defp audit_action(:create_for_web_property), do: :create
  defp audit_action(:rotate_for_web_property), do: :rotate_secret
  defp audit_action(:revoke_for_web_property), do: :revoke
  defp audit_action(:create_docs_search_client), do: :create
  defp audit_action(:rotate_docs_search_client), do: :rotate_secret
  defp audit_action(:revoke_docs_search_client), do: :revoke

  defp format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_datetime(_), do: nil
end

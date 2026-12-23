defmodule ServiceRadarWebNG.OAuth.Audit do
  @moduledoc """
  Records authorization-server events as `ServiceRadar.Security.SecurityEvent`s.

  MCP keeps its original `mcp_oauth_*` kinds so existing history and filters
  still match. Every other client uses `oauth_*`, with the client in the details.
  """

  alias ServiceRadar.Security.Events

  @mcp_client "serviceradar-mcp"

  # {MCP kind, kind for every other client, severity}
  @kinds %{
    authorize_approved: {:mcp_oauth_authorize_approved, :oauth_authorize_approved, :info},
    authorize_denied: {:mcp_oauth_authorize_denied, :oauth_authorize_denied, :warning},
    token_issued: {:mcp_oauth_token_issued, :oauth_token_issued, :info},
    refreshed: {:mcp_oauth_refreshed, :oauth_refreshed, :info},
    refresh_reuse: {:mcp_oauth_refresh_reuse, :oauth_refresh_reuse, :warning},
    grant_revoked: {:mcp_oauth_grant_revoked, :oauth_grant_revoked, :info},
    idp_refresh_denied: {:mcp_oauth_idp_refresh_denied, :oauth_idp_refresh_denied, :warning},
    slo_revoked: {:mcp_oauth_slo_revoked, :oauth_slo_revoked, :warning}
  }

  def authorize_approved(opts), do: record(:authorize_approved, opts)
  def authorize_denied(opts), do: record(:authorize_denied, opts)
  def token_issued(opts), do: record(:token_issued, opts)
  def refreshed(opts), do: record(:refreshed, opts)
  def refresh_reuse(opts), do: record(:refresh_reuse, opts)
  def grant_revoked(opts), do: record(:grant_revoked, opts)
  def idp_refresh_denied(opts), do: record(:idp_refresh_denied, opts)
  def slo_revoked(opts), do: record(:slo_revoked, opts)

  @doc "The recorded kind and severity of `event` for `client_id`."
  @spec kind(atom(), String.t() | nil) :: {atom(), atom()}
  def kind(event, client_id) do
    {mcp, other, severity} = Map.fetch!(@kinds, event)
    {if(client_id in [@mcp_client, nil], do: mcp, else: other), severity}
  end

  defp record(event, opts) do
    client_id = Keyword.get(opts, :client_id)
    {kind, severity} = kind(event, client_id)

    Events.record(%{
      kind: kind,
      severity: severity,
      actor_id: stringify(Keyword.get(opts, :actor_id)),
      ip: Keyword.get(opts, :ip),
      route: Keyword.get(opts, :route, "/oauth/token"),
      details:
        %{
          "client_id" => client_id,
          "grant_id" => Keyword.get(opts, :grant_id),
          "user_id" => stringify(Keyword.get(opts, :user_id)),
          "scope" => Keyword.get(opts, :scope),
          "idp_sid" => Keyword.get(opts, :idp_sid),
          "error" => Keyword.get(opts, :error)
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
        |> Map.new()
    })
  end

  defp stringify(nil), do: nil
  defp stringify(value) when is_binary(value), do: value
  defp stringify(value), do: to_string(value)
end

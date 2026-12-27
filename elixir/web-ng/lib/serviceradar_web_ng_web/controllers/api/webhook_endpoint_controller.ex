defmodule ServiceRadarWebNGWeb.Api.WebhookEndpointController do
  @moduledoc """
  JSON API for inbound GitHub webhook endpoints. Signing keys stay in the
  credential inventory; responses carry only credential references.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Webhooks.GitHub
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Webhooks

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  def index(conn, _params) do
    with {:ok, scope} <- scope(conn),
         {:ok, endpoints} <- Webhooks.list_endpoints(scope) do
      json(conn, Enum.map(endpoints, &to_json(&1, scope)))
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, scope} <- scope(conn),
         {:ok, endpoint} <- Webhooks.get_endpoint(scope, id) do
      json(conn, to_json(endpoint, scope))
    end
  end

  def create(conn, params) do
    with {:ok, scope} <- scope(conn) do
      conn |> put_status(:created) |> respond(scope, Webhooks.create_endpoint(scope, body(params)))
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, scope} <- scope(conn) do
      respond(conn, scope, Webhooks.update_endpoint(scope, id, body(params)))
    end
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, scope} <- scope(conn),
         {:ok, _} <- Webhooks.delete_endpoint(scope, id) do
      send_resp(conn, :no_content, "")
    end
  end

  def rotate(conn, %{"id" => id} = params) do
    with {:ok, scope} <- scope(conn) do
      respond(conn, scope, Webhooks.rotate(scope, id, params["credential_id"]))
    end
  end

  def finish_rotation(conn, %{"id" => id}) do
    with {:ok, scope} <- scope(conn) do
      respond(conn, scope, Webhooks.finish_rotation(scope, id))
    end
  end

  def deliveries(conn, %{"id" => id}) do
    with {:ok, scope} <- scope(conn),
         {:ok, endpoint} <- Webhooks.get_endpoint(scope, id),
         {:ok, receipts} <- Webhooks.list_receipts(scope, endpoint) do
      json(
        conn,
        Enum.map(receipts, fn r ->
          %{
            delivery_id: r.delivery_id,
            event_type: r.event_type,
            result: r.result,
            received_at: r.received_at,
            event_id: if(r.result == "accepted", do: GitHub.event_id(r.endpoint_id, r.delivery_id))
          }
        end)
      )
    end
  end

  defp respond(conn, scope, {:ok, endpoint}), do: json(conn, to_json(endpoint, scope))

  defp respond(conn, _, {:error, {:invalid, message}}) do
    conn |> put_status(:bad_request) |> json(%{error: "invalid_request", message: message})
  end

  defp respond(_, _, error), do: error

  defp body(params), do: Map.delete(params, "id")

  defp scope(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) -> {:ok, scope}
      _ -> {:error, :unauthorized}
    end
  end

  defp to_json(endpoint, scope) do
    health = Webhooks.health(scope, endpoint)
    receiver = health.receiver

    %{
      id: endpoint.id,
      provider: "github",
      name: endpoint.name,
      enabled: endpoint.enabled,
      receiver: if(endpoint.assignment_id, do: "agent", else: "central"),
      assignment_id: endpoint.assignment_id,
      external_base: endpoint.external_base,
      credential_id: endpoint.credential_id,
      retiring_credential_id: endpoint.retiring_id,
      retire_at: endpoint.retire_at,
      organizations: endpoint.organizations,
      repositories: endpoint.repositories,
      subscriptions: endpoint.subscriptions,
      cidrs: endpoint.cidrs,
      rate_limit: endpoint.rate_limit,
      max_bytes: endpoint.max_bytes,
      pinged_at: health.pinged_at,
      applied_revision: endpoint.applied_revision,
      applied_at: endpoint.applied_at,
      desired_revision: receiver && receiver.desired,
      receiver_state: receiver && receiver.state,
      receiver_health: receiver && receiver.status && receiver.status.state,
      receiver_reported_at: receiver && receiver.status && receiver.status.reported_at,
      backlog: receiver && receiver.backlog,
      inserted_at: endpoint.inserted_at,
      updated_at: endpoint.updated_at
    }
  end
end

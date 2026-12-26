defmodule ServiceRadarWebNGWeb.Api.NotificationDeliveryController do
  @moduledoc """
  JSON API endpoints for inspecting notification delivery logs, failover chains,
  and grouped member outcomes.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Notifications.NotificationDelivery
  alias ServiceRadar.Notifications.NotificationDeliveryMember
  alias ServiceRadarWebNGWeb.Api.NotificationsSupport
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Data
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.DeliveryFilters

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @doc "GET /api/admin/notifications/deliveries"
  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def index(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.deliveries_view()),
         {:ok, limit} <- parse_limit(params["limit"]) do
      now = DateTime.utc_now()
      filters = DeliveryFilters.parse(params)

      deliveries =
        scope
        |> Data.list_deliveries(filters, now)
        |> Enum.take(limit)
        |> Enum.map(&NotificationsSupport.delivery_to_json/1)

      summary = Data.suppression_summary(scope, DeliveryFilters.since(filters, now))

      json(conn, %{
        data: deliveries,
        filters: DeliveryFilters.to_params(filters),
        limit: limit,
        suppression_summary: serialize_suppression_summary(summary)
      })
    else
      {:error, :invalid_request, message} ->
        NotificationsSupport.invalid_request(conn, message)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "GET /api/admin/notifications/deliveries/:id"
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.deliveries_view()),
         {:ok, delivery} <-
           NotificationsSupport.fetch_by_id(NotificationDelivery, id, scope),
         {:ok, members} <- fetch_members(delivery.id, scope) do
      chain = Data.failover_chain(scope, delivery)

      json(conn, %{
        data: NotificationsSupport.delivery_to_json(delivery),
        failover_chain: %{
          origin: chain.origin && NotificationsSupport.delivery_to_json(chain.origin),
          successors: Enum.map(chain.successors, &NotificationsSupport.delivery_to_json/1)
        },
        members: Enum.map(members, &NotificationsSupport.delivery_member_to_json/1)
      })
    end
  end

  defp fetch_members(delivery_id, scope) do
    NotificationDeliveryMember
    |> Ash.Query.for_read(:for_delivery, %{delivery_id: delivery_id}, scope: scope)
    |> Ash.Query.limit(200)
    |> Ash.read(scope: scope)
  end

  defp parse_limit(value) do
    max_limit = Data.delivery_limit()

    case NotificationsSupport.parse_optional_integer(value, "limit") do
      {:ok, nil} -> {:ok, max_limit}
      {:ok, int} when int > 0 -> {:ok, min(int, max_limit)}
      {:ok, _non_positive} -> {:error, :invalid_request, "limit must be positive"}
      error -> error
    end
  end

  defp serialize_suppression_summary(summary) do
    counts =
      Map.new(summary.counts, fn {reason, count} -> {to_string(reason), count} end)

    %{
      counts: counts,
      silences: summary.silences,
      sampled: summary.sampled,
      saturated: summary.saturated?
    }
  end
end

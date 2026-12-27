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
         {:ok, limit} <- parse_limit(params["limit"]),
         now = DateTime.utc_now(),
         {:ok, filters} <- parse_filters(params),
         {:ok, deliveries} <- Data.read_deliveries(scope, filters, now),
         {:ok, summary} <- Data.read_suppression_summary(scope, DeliveryFilters.since(filters, now)) do
      json(conn, %{
        data: deliveries |> Enum.take(limit) |> Enum.map(&NotificationsSupport.delivery_to_json/1),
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
         {:ok, members} <- fetch_members(delivery.id, scope),
         {:ok, chain} <- Data.read_failover_chain(scope, delivery) do
      json(conn, %{
        data: NotificationsSupport.delivery_to_json(delivery),
        failover_chain: %{
          origin: chain.origin && NotificationsSupport.delivery_to_json(chain.origin),
          successors: Enum.map(chain.successors, &NotificationsSupport.delivery_to_json/1)
        },
        members: Enum.map(members, &NotificationsSupport.delivery_member_to_json(&1, delivery))
      })
    end
  end

  defp fetch_members(delivery_id, scope) do
    NotificationDeliveryMember
    |> Ash.Query.for_read(:for_delivery, %{delivery_id: delivery_id}, scope: scope)
    |> Ash.read(scope: scope)
  end

  @filter_keys ~w(alert_id channel_id route_id state suppression_reason execution_route payload_format provider_version is_test window)a

  defp parse_filters(params) do
    filters = DeliveryFilters.parse(params)

    case Enum.find(@filter_keys, &rejected_filter?(params, filters, &1)) do
      nil -> {:ok, filters}
      key -> {:error, :invalid_request, "#{key} is not a supported delivery filter value"}
    end
  end

  defp rejected_filter?(params, filters, key) do
    case Map.fetch(params, Atom.to_string(key)) do
      :error -> false
      {:ok, raw} when key == :window -> raw != filters.window
      {:ok, _raw} -> is_nil(Map.fetch!(filters, key))
    end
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

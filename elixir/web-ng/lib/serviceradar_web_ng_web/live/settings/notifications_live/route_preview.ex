defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.RoutePreview do
  @moduledoc """
  The routing preview shared by the settings LiveView and the JSON API.

  It runs the engine's own `Router.match/3` and classifies each enabled route in
  `Router.evaluation_order/1`, so neither surface can drift from dispatch or
  from the other. Each surface only formats the classified rows.
  """

  alias ServiceRadar.Notifications.Router

  @type status :: :matched_terminal | :matched_continue | :not_matched | :not_evaluated

  @doc """
  Evaluates `subject` against `routes` and returns the router's decision plus one
  `{route, status}` per enabled route, in evaluation order.
  """
  @spec evaluate(map(), [struct()]) :: {map(), [{struct(), status()}]}
  def evaluate(subject, routes) when is_map(subject) and is_list(routes) do
    decision = Router.match(subject, Enum.map(routes, &route_map/1), DateTime.utc_now())
    {decision, classify(routes, decision)}
  end

  @doc """
  The routing subject for a stored alert: a plain string-keyed map, matching what
  the dispatcher builds from an alert snapshot.
  """
  @spec alert_subject(struct()) :: map()
  def alert_subject(alert) do
    %{
      "id" => stringify(alert.id),
      "title" => alert.title,
      "description" => Map.get(alert, :description),
      "severity" => stringify(Map.get(alert, :severity)),
      "status" => stringify(Map.get(alert, :status)),
      "source_type" => stringify(Map.get(alert, :source_type)),
      "source_id" => stringify(Map.get(alert, :source_id)),
      "device_uid" => Map.get(alert, :device_uid),
      "agent_uid" => Map.get(alert, :agent_uid),
      "metadata" => Map.get(alert, :metadata) || %{}
    }
  end

  @doc "Why a route received `status`, or nil when no explanation is needed."
  @spec note(status()) :: String.t() | nil
  def note(:matched_terminal), do: "continue is off on this route"
  def note(:matched_continue), do: "continue is on, evaluation falls through"
  def note(:not_matched), do: nil
  def note(:not_evaluated), do: "an earlier terminal route stopped evaluation"

  defp classify(routes, decision) do
    by_id = Map.new(routes, &{to_string(&1.id), &1})
    matched_ids = MapSet.new(decision.matched, &to_string(&1.route_id))
    halted = decision.halted_by && to_string(decision.halted_by)

    routes
    |> Enum.map(&route_map/1)
    |> Router.evaluation_order()
    |> Enum.with_index()
    |> Enum.map(fn {%{id: id}, index} ->
      id = to_string(id)
      {Map.fetch!(by_id, id), status(id, index, halted, matched_ids, decision.considered)}
    end)
  end

  defp status(id, _index, id, _matched_ids, _considered), do: :matched_terminal

  defp status(id, index, _halted, matched_ids, considered) do
    cond do
      MapSet.member?(matched_ids, id) -> :matched_continue
      index < considered -> :not_matched
      true -> :not_evaluated
    end
  end

  defp route_map(route) do
    %{
      id: route.id,
      enabled: route.enabled,
      priority: route.priority,
      continue: route.continue,
      match_expression: route.match_expression,
      escalation_policy_id: route.escalation_policy_id,
      schedule_id: route.schedule_id,
      dedupe_key_template: route.dedupe_key_template
    }
  end

  defp stringify(nil), do: ""
  defp stringify(value) when is_binary(value), do: value
  defp stringify(value), do: to_string(value)
end

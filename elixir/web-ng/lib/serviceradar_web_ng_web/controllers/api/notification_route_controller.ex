defmodule ServiceRadarWebNGWeb.Api.NotificationRouteController do
  @moduledoc """
  Authenticated HTTP/JSON API for notification routes, priority reordering,
  and live routing preview.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Notifications.NotificationRoute
  alias ServiceRadar.Notifications.Router, as: NotificationRouter
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.ConfigurationRequest
  alias ServiceRadarWebNGWeb.Api.NotificationsSupport
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Predicate

  require Ash.Query

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @route_limit 200

  def index(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_view()),
         {:ok, enabled} <- NotificationsSupport.parse_optional_boolean(params["enabled"], "enabled"),
         {:ok, policy_id} <-
           NotificationsSupport.parse_optional_uuid(
             params["escalation_policy_id"],
             "escalation_policy_id"
           ),
         {:ok, routes} <- list_routes(scope, enabled, policy_id) do
      json(conn, %{data: Enum.map(routes, &NotificationsSupport.route_to_json/1)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_view()),
         {:ok, route} <-
           NotificationsSupport.fetch_by_id(NotificationRoute, id, scope, load: [:escalation_policy, :schedule]) do
      conn
      |> ConfigurationRequest.put_etag(route)
      |> json(%{data: NotificationsSupport.route_to_json(route)})
    end
  end

  def create(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, attrs} <- build_create_attrs(params),
         {:ok, route} <-
           NotificationRoute
           |> Ash.Changeset.for_create(:create, attrs, scope: scope)
           |> Ash.create(scope: scope),
         {:ok, loaded} <- Ash.load(route, [:escalation_policy, :schedule], scope: scope) do
      conn
      |> put_status(:created)
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.route_to_json(loaded)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, route} <-
           NotificationsSupport.fetch_by_id(NotificationRoute, id, scope, load: [:escalation_policy, :schedule]),
         {:ok, attrs} <- build_update_attrs(params),
         {:ok, updated} <-
           route
           |> Ash.Changeset.for_update(:update, attrs, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.update(scope: scope)
           |> ConfigurationRequest.normalize_result(),
         {:ok, loaded} <- Ash.load(updated, [:escalation_policy, :schedule], scope: scope) do
      conn
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.route_to_json(loaded)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def enable(conn, %{"id" => id}), do: set_enabled(conn, id, :enable)
  def disable(conn, %{"id" => id}), do: set_enabled(conn, id, :disable)

  def delete(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, route} <- NotificationsSupport.fetch_by_id(NotificationRoute, id, scope),
         :ok <- destroy_route(route, scope, mutation_opts) do
      send_resp(conn, :no_content, "")
    end
  end

  def reorder(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, mode} <- parse_reorder_updates(params),
         {:ok, routes} <- list_routes(scope, nil, nil),
         {:ok, updates} <- build_reorder_updates(mode, routes),
         {:ok, _updated} <- apply_reorder(scope, updates),
         {:ok, reordered} <- list_routes(scope, nil, nil) do
      json(conn, %{data: Enum.map(reordered, &NotificationsSupport.route_to_json/1)})
    else
      {:error, :invalid_request, message} ->
        NotificationsSupport.invalid_request(conn, message)

      {:error, :route_not_found} ->
        {:error, :not_found}

      {:error, :route_mismatch, message} ->
        NotificationsSupport.unprocessable(conn, "route_reorder_mismatch", message)

      {:error, :priority_conflict, message} ->
        NotificationsSupport.unprocessable(conn, "route_priority_conflict", message)

      other ->
        other
    end
  end

  def preview(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_view()),
         {:ok, routes} <- list_routes(scope, nil, nil),
         {:ok, alert_info, subject} <- resolve_preview_subject(scope, params) do
      case subject do
        nil ->
          json(conn, %{
            data: %{
              alert: nil,
              outcome: "no_active_alert",
              considered: 0,
              halted_by: nil,
              matched: [],
              disabled: [],
              errors: [],
              rows: []
            }
          })

        alert_map ->
          decision =
            NotificationRouter.match(
              alert_map,
              Enum.map(routes, &route_map/1),
              DateTime.utc_now()
            )

          json(conn, %{
            data: %{
              alert: alert_info,
              outcome: to_string(decision.outcome),
              considered: decision.considered,
              halted_by: decision.halted_by,
              matched: Enum.map(decision.matched, &serialize_match/1),
              disabled: decision.disabled,
              errors: Enum.map(decision.errors, &%{route_id: &1.route_id, reason: &1.reason}),
              rows: preview_rows(routes, decision)
            }
          })
      end
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      {:error, :alert_not_found} -> {:error, :not_found}
      other -> other
    end
  end

  # --- queries & mutations ---------------------------------------------------

  defp list_routes(scope, enabled, policy_id) do
    NotificationRoute
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.load([:escalation_policy, :schedule])
    |> maybe_filter_enabled(enabled)
    |> maybe_filter_policy(policy_id)
    |> Ash.Query.sort(priority: :asc, id: :asc)
    |> Ash.Query.limit(@route_limit)
    |> Ash.read(scope: scope)
  end

  defp maybe_filter_enabled(query, nil), do: query
  defp maybe_filter_enabled(query, enabled), do: Ash.Query.filter(query, enabled == ^enabled)

  defp maybe_filter_policy(query, nil), do: query

  defp maybe_filter_policy(query, policy_id), do: Ash.Query.filter(query, escalation_policy_id == ^policy_id)

  defp set_enabled(conn, id, action) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, route} <-
           NotificationsSupport.fetch_by_id(NotificationRoute, id, scope, load: [:escalation_policy, :schedule]),
         {:ok, updated} <-
           route
           |> Ash.Changeset.for_update(action, %{}, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.update(scope: scope)
           |> ConfigurationRequest.normalize_result(),
         {:ok, loaded} <- Ash.load(updated, [:escalation_policy, :schedule], scope: scope) do
      conn
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.route_to_json(loaded)})
    end
  end

  defp destroy_route(route, scope, mutation_opts) do
    route
    |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope)
    |> ConfigurationRequest.constrain(mutation_opts)
    |> Ash.destroy(scope: scope)
    |> ConfigurationRequest.normalize_result()
  end

  # --- attributes & reordering -----------------------------------------------

  defp build_create_attrs(params) do
    with {:ok, policy_id} <-
           NotificationsSupport.parse_required_uuid(
             params["escalation_policy_id"],
             "escalation_policy_id"
           ),
         {:ok, attrs} <- build_shared_attrs(params, default_match_expression: %{}) do
      name = NotificationsSupport.blank_to_nil(params["name"])

      if is_binary(name) do
        {:ok,
         attrs
         |> Map.put(:name, name)
         |> Map.put(:escalation_policy_id, policy_id)
         |> maybe_put_enabled(params)}
      else
        {:error, :invalid_request, "name is required"}
      end
    end
  end

  defp build_update_attrs(params) do
    with {:ok, policy_id} <-
           NotificationsSupport.parse_optional_uuid(
             params["escalation_policy_id"],
             "escalation_policy_id"
           ),
         {:ok, attrs} <- build_shared_attrs(params, default_match_expression: :omit) do
      {:ok, maybe_put_non_nil(attrs, :escalation_policy_id, policy_id)}
    end
  end

  defp build_shared_attrs(params, opts) do
    with {:ok, schedule_id} <-
           NotificationsSupport.parse_optional_uuid(params["schedule_id"], "schedule_id"),
         {:ok, priority} <-
           NotificationsSupport.parse_optional_integer(params["priority"], "priority"),
         {:ok, throttle} <-
           NotificationsSupport.parse_optional_integer(
             params["throttle_seconds"],
             "throttle_seconds"
           ),
         {:ok, group_wait} <-
           NotificationsSupport.parse_optional_integer(
             params["group_wait_seconds"],
             "group_wait_seconds"
           ),
         {:ok, group_interval} <-
           NotificationsSupport.parse_optional_integer(
             params["group_interval_seconds"],
             "group_interval_seconds"
           ),
         {:ok, continue} <-
           NotificationsSupport.parse_optional_boolean(params["continue"], "continue"),
         {:ok, match_expression} <- resolve_match_expression(params, opts) do
      attrs =
        %{}
        |> maybe_put_param(params, "name", :name, &NotificationsSupport.blank_to_nil/1)
        |> maybe_put_param(params, "description", :description, &NotificationsSupport.blank_to_nil/1)
        |> maybe_put_param(params, "schedule_id", :schedule_id, fn _ -> schedule_id end)
        |> maybe_put_param(
          params,
          "dedupe_key_template",
          :dedupe_key_template,
          &NotificationsSupport.blank_to_nil/1
        )
        |> maybe_put_non_nil(:priority, priority)
        |> maybe_put_param(params, "throttle_seconds", :throttle_seconds, fn _ -> throttle end)
        |> maybe_put_non_nil(:group_wait_seconds, group_wait)
        |> maybe_put_param(params, "group_interval_seconds", :group_interval_seconds, fn _ ->
          group_interval
        end)
        |> maybe_put_non_nil(:continue, continue)
        |> maybe_put_match_expression(match_expression)

      {:ok, attrs}
    end
  end

  defp resolve_match_expression(params, opts) do
    cond do
      Map.has_key?(params, "match_expression") and is_map(params["match_expression"]) ->
        {:ok, params["match_expression"]}

      Map.has_key?(params, "match_expression") ->
        {:error, :invalid_request, "match_expression must be a JSON object"}

      Map.has_key?(params, "rows") ->
        combinator = Map.get(params, "combinator", "all")

        case Predicate.to_document(combinator, params["rows"]) do
          {:ok, doc} -> {:ok, doc}
          {:error, reason} -> {:error, :invalid_request, format_predicate_error(reason)}
        end

      true ->
        {:ok, Keyword.fetch!(opts, :default_match_expression)}
    end
  end

  defp parse_reorder_updates(%{"route_ids" => ids}) when is_list(ids) and ids != [] do
    with {:ok, parsed_ids} <- parse_uuid_list(ids, "route_ids") do
      {:ok, {:ordered_ids, parsed_ids}}
    end
  end

  defp parse_reorder_updates(%{"ordered_ids" => ids}) when is_list(ids) and ids != [] do
    with {:ok, parsed_ids} <- parse_uuid_list(ids, "ordered_ids") do
      {:ok, {:ordered_ids, parsed_ids}}
    end
  end

  defp parse_reorder_updates(%{"routes" => entries}) when is_list(entries) and entries != [] do
    entries
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case parse_route_priority_entry(entry) do
        {:ok, pair} -> {:cont, {:ok, [pair | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, pairs} ->
        with {:ok, unique_pairs} <- ensure_unique_ids(Enum.reverse(pairs), "routes") do
          {:ok, {:routes, unique_pairs}}
        end

      error ->
        error
    end
  end

  defp parse_reorder_updates(_params) do
    {:error, :invalid_request,
     "route_ids / ordered_ids (non-empty array of route UUIDs) or routes ([{id, priority}]) is required"}
  end

  defp build_reorder_updates({:ordered_ids, ids}, routes) do
    existing = MapSet.new(routes, &to_string(&1.id))
    requested = MapSet.new(ids)

    if MapSet.equal?(existing, requested) do
      updates =
        ids
        |> Enum.with_index(1)
        |> Enum.map(fn {id, idx} -> {id, idx * 10} end)

      {:ok, updates}
    else
      {:error, :route_mismatch, "route_ids / ordered_ids must contain the exact set of existing notification routes"}
    end
  end

  defp build_reorder_updates({:routes, entries}, routes) do
    existing_ids = MapSet.new(routes, &to_string(&1.id))
    entry_map = Map.new(entries, fn {id, priority} -> {to_string(id), priority} end)

    cond do
      not MapSet.subset?(MapSet.new(Map.keys(entry_map)), existing_ids) ->
        {:error, :route_not_found}

      length(Enum.uniq(Map.values(entry_map))) != map_size(entry_map) ->
        {:error, :priority_conflict, "routes priorities must be distinct"}

      true ->
        unchanged_priorities =
          routes
          |> Enum.reject(&Map.has_key?(entry_map, to_string(&1.id)))
          |> MapSet.new(& &1.priority)

        if Enum.any?(Map.values(entry_map), &MapSet.member?(unchanged_priorities, &1)) do
          {:error, :priority_conflict, "priority collides with another existing notification route"}
        else
          {:ok, entries}
        end
    end
  end

  defp parse_route_priority_entry(%{"id" => raw_id, "priority" => raw_priority}) do
    with {:ok, id} <- NotificationsSupport.parse_required_uuid(raw_id, "routes[].id"),
         {:ok, priority} <-
           NotificationsSupport.parse_optional_integer(raw_priority, "routes[].priority") do
      if is_integer(priority) and priority >= 0 do
        {:ok, {id, priority}}
      else
        {:error, :invalid_request, "routes[].priority must be a non-negative integer"}
      end
    end
  end

  defp parse_route_priority_entry(_entry),
    do: {:error, :invalid_request, "each routes entry must contain id and priority"}

  defp parse_uuid_list(ids, field) do
    ids
    |> Enum.reduce_while({:ok, []}, fn raw_id, {:ok, acc} ->
      case NotificationsSupport.parse_required_uuid(raw_id, field) do
        {:ok, uuid} -> {:cont, {:ok, [uuid | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, uuids} ->
        ordered = Enum.reverse(uuids)

        if length(Enum.uniq(ordered)) == length(ordered),
          do: {:ok, ordered},
          else: {:error, :invalid_request, "#{field} must not contain duplicate route ids"}

      error ->
        error
    end
  end

  defp ensure_unique_ids(pairs, field) do
    ids = Enum.map(pairs, &elem(&1, 0))

    if length(Enum.uniq(ids)) == length(ids),
      do: {:ok, pairs},
      else: {:error, :invalid_request, "#{field} must not contain duplicate route ids"}
  end

  defp apply_reorder(scope, updates) do
    fn ->
      Enum.each(updates, fn {id, priority} ->
        case NotificationsSupport.fetch_by_id(NotificationRoute, id, scope) do
          {:ok, route} ->
            case route
                 |> Ash.Changeset.for_update(:update, %{priority: priority}, scope: scope)
                 |> Ash.update(scope: scope) do
              {:ok, _updated} -> :ok
              {:error, error} -> Repo.rollback(error)
            end

          {:error, :not_found} ->
            Repo.rollback(:route_not_found)

          {:error, error} ->
            Repo.rollback(error)
        end
      end)

      :ok
    end
    |> Repo.transaction()
    |> case do
      {:ok, :ok} -> {:ok, :ok}
      {:error, reason} -> {:error, reason}
    end
  end

  # --- routing preview helpers -----------------------------------------------

  @flat_preview_keys ~w(
    id title description severity status source_type source_id alert_type
    service device_uid agent_uid partition_id rule_id tags metadata
  )

  defp resolve_preview_subject(scope, params) when is_map(params) do
    cond do
      is_binary(params["alert_id"]) and String.trim(params["alert_id"]) != "" ->
        fetch_preview_alert_by_id(scope, params["alert_id"])

      Map.has_key?(params, "alert") and is_map(params["alert"]) and not is_struct(params["alert"]) ->
        subject = stringify_keys(params["alert"])
        info = %{id: Map.get(subject, "id"), title: Map.get(subject, "title")}
        {:ok, info, subject}

      Map.has_key?(params, "alert") ->
        {:error, :invalid_request, "alert must be a JSON object"}

      has_flat_preview_params?(params) ->
        subject =
          params
          |> Map.take(@flat_preview_keys)
          |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
          |> Map.new()

        info = %{id: Map.get(subject, "id"), title: Map.get(subject, "title")}
        {:ok, info, subject}

      true ->
        fetch_latest_active_alert(scope)
    end
  end

  defp has_flat_preview_params?(params) do
    Enum.any?(@flat_preview_keys, fn key ->
      case Map.get(params, key) do
        nil -> false
        "" -> false
        map when is_map(map) -> map_size(map) > 0
        _other -> true
      end
    end)
  end

  defp fetch_preview_alert_by_id(scope, raw_id) do
    with {:ok, alert_id} <- NotificationsSupport.parse_required_uuid(raw_id, "alert_id") do
      Alert
      |> Ash.Query.for_read(:read, %{}, scope: scope)
      |> Ash.Query.filter(id == ^alert_id)
      |> Ash.Query.limit(1)
      |> Ash.read_one(scope: scope)
      |> case do
        {:ok, nil} -> {:error, :alert_not_found}
        {:ok, alert} -> {:ok, %{id: alert.id, title: alert.title}, alert_subject(alert)}
        {:error, error} -> {:error, error}
      end
    end
  end

  defp fetch_latest_active_alert(scope) do
    Alert
    |> Ash.Query.for_read(:active, %{}, scope: scope)
    |> Ash.Query.sort(created_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(scope: scope)
    |> case do
      {:ok, nil} -> {:ok, nil, nil}
      {:ok, alert} -> {:ok, %{id: alert.id, title: alert.title}, alert_subject(alert)}
      {:error, error} -> {:error, error}
    end
  end

  defp alert_subject(alert) do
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

  defp serialize_match(match) do
    %{
      route_id: match.route_id,
      priority: match.priority,
      continue: match.continue,
      escalation_policy_id: match.escalation_policy_id,
      schedule_id: match.schedule_id,
      dedupe_key_template: match.dedupe_key_template,
      order: match.order
    }
  end

  defp preview_rows(routes, decision) do
    matched_ids = MapSet.new(decision.matched, &to_string(&1.route_id))
    halted = decision.halted_by && to_string(decision.halted_by)
    considered = decision.considered

    routes
    |> Enum.filter(& &1.enabled)
    |> Enum.with_index()
    |> Enum.map(fn {route, index} ->
      id = to_string(route.id)

      {status, note} =
        cond do
          id == halted ->
            {"matched_terminal", "continue is off on this route"}

          MapSet.member?(matched_ids, id) ->
            {"matched_continue", "continue is on, evaluation falls through"}

          index < considered ->
            {"not_matched", nil}

          true ->
            {"not_evaluated", "an earlier terminal route stopped evaluation"}
        end

      %{
        route_id: route.id,
        name: route.name,
        priority: route.priority,
        status: status,
        note: note
      }
    end)
  end

  defp format_predicate_error({:unknown_field, field}), do: "#{field} is not a matchable field"
  defp format_predicate_error({:unknown_operator, op}), do: "#{op} is not a supported operator"
  defp format_predicate_error(reason), do: "invalid match_expression (#{inspect(reason)})"

  defp maybe_put_enabled(attrs, %{"enabled" => enabled}) when is_boolean(enabled), do: Map.put(attrs, :enabled, enabled)

  defp maybe_put_enabled(attrs, _params), do: attrs

  defp maybe_put_param(attrs, params, key, attr, transform) do
    if Map.has_key?(params, key),
      do: Map.put(attrs, attr, transform.(params[key])),
      else: attrs
  end

  defp maybe_put_non_nil(attrs, _attr, nil), do: attrs
  defp maybe_put_non_nil(attrs, attr, value), do: Map.put(attrs, attr, value)

  defp maybe_put_match_expression(attrs, :omit), do: attrs
  defp maybe_put_match_expression(attrs, doc), do: Map.put(attrs, :match_expression, doc)

  defp stringify(nil), do: nil
  defp stringify(value) when is_binary(value), do: value
  defp stringify(value), do: to_string(value)

  defp stringify_keys(map) do
    Map.new(map, fn {key, value} -> {to_string(key), value} end)
  end
end

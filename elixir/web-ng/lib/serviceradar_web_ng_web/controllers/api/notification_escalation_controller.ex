defmodule ServiceRadarWebNGWeb.Api.NotificationEscalationController do
  @moduledoc """
  Authenticated HTTP/JSON API for notification escalation policies, steps,
  step reordering, and step-channel fan-out attachments.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Notifications.NotificationEscalationPolicy
  alias ServiceRadar.Notifications.NotificationEscalationStep
  alias ServiceRadar.Notifications.NotificationEscalationStepChannel
  alias ServiceRadar.Notifications.NotificationRoute
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.ConfigurationRequest
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.NotificationsSupport
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access

  require Ash.Query

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @policy_limit 200

  @conditions %{
    "always" => :always,
    "if_unacknowledged" => :if_unacknowledged
  }

  # --- policies --------------------------------------------------------------

  def index_policies(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_view()),
         {:ok, enabled} <- NotificationsSupport.parse_optional_boolean(params["enabled"], "enabled"),
         {:ok, policies} <- list_policies(scope, enabled) do
      index = channel_index_for(scope, policies)

      json(conn, %{
        data: Enum.map(policies, &NotificationsSupport.policy_to_json(&1, index))
      })
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def show_policy(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_view()),
         {:ok, policy} <- fetch_policy_loaded(id, scope) do
      index = channel_index_for(scope, [policy])

      conn
      |> ConfigurationRequest.put_etag(policy)
      |> json(%{data: NotificationsSupport.policy_to_json(policy, index)})
    end
  end

  def create_policy(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, attrs} <- build_policy_attrs(params, require_name?: true),
         {:ok, policy} <-
           NotificationEscalationPolicy
           |> Ash.Changeset.for_create(:create, attrs, scope: scope)
           |> Ash.create(scope: scope),
         {:ok, loaded} <- fetch_policy_loaded(policy.id, scope) do
      index = channel_index_for(scope, [loaded])

      conn
      |> put_status(:created)
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.policy_to_json(loaded, index)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def update_policy(conn, %{"id" => id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, policy} <- NotificationsSupport.fetch_by_id(NotificationEscalationPolicy, id, scope),
         {:ok, attrs} <- build_policy_attrs(params, require_name?: false),
         {:ok, _updated} <-
           policy
           |> Ash.Changeset.for_update(:update, attrs, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.update(scope: scope)
           |> ConfigurationRequest.normalize_result(),
         {:ok, loaded} <- fetch_policy_loaded(id, scope) do
      index = channel_index_for(scope, [loaded])

      conn
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.policy_to_json(loaded, index)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def enable_policy(conn, %{"id" => id}), do: set_policy_enabled(conn, id, :enable)
  def disable_policy(conn, %{"id" => id}), do: set_policy_enabled(conn, id, :disable)

  def delete_policy(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, policy} <- NotificationsSupport.fetch_by_id(NotificationEscalationPolicy, id, scope),
         :ok <- destroy_policy(policy, scope, mutation_opts) do
      send_resp(conn, :no_content, "")
    else
      {:error, :policy_in_use} ->
        conn
        |> put_status(:conflict)
        |> json(%{
          error: "policy_in_use",
          message: "Escalation policy is referenced by one or more notification routes"
        })

      other ->
        other
    end
  end

  # --- steps -----------------------------------------------------------------

  def create_step(conn, %{"policy_id" => policy_id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, policy} <-
           NotificationsSupport.fetch_by_id(NotificationEscalationPolicy, policy_id, scope),
         {:ok, step_attrs} <- build_step_attrs(params),
         {:ok, created} <-
           with_locked_ladder(scope, policy.id, &append_step(scope, policy.id, &1, step_attrs)),
         {:ok, loaded} <- Ash.load(created, [:step_channels], scope: scope) do
      conn
      |> put_status(:created)
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.step_to_json(loaded)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      {:error, :non_monotonic_delay, message} -> non_monotonic(conn, message)
      other -> other
    end
  end

  def update_step(conn, %{"policy_id" => policy_id, "id" => id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, step} <- fetch_step_for_policy(policy_id, id, scope),
         {:ok, step_attrs} <- build_step_attrs(params),
         {:ok, updated} <-
           with_locked_ladder(scope, step.policy_id, &change_step(scope, &1, step, step_attrs, mutation_opts)),
         {:ok, loaded} <- Ash.load(updated, [:step_channels], scope: scope) do
      conn
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.step_to_json(loaded)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      {:error, :non_monotonic_delay, message} -> non_monotonic(conn, message)
      other -> other
    end
  end

  def delete_step(conn, %{"policy_id" => policy_id, "id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, step} <- fetch_step_for_policy(policy_id, id, scope),
         {:ok, :deleted} <-
           with_locked_ladder(scope, step.policy_id, &remove_step(scope, &1, step, mutation_opts)) do
      send_resp(conn, :no_content, "")
    end
  end

  def reorder_steps(conn, %{"policy_id" => policy_id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, policy} <-
           NotificationsSupport.fetch_by_id(NotificationEscalationPolicy, policy_id, scope),
         {:ok, ordered_ids} <- parse_ordered_step_ids(params),
         {:ok, :reordered} <- with_locked_ladder(scope, policy.id, &reorder_ladder(scope, &1, ordered_ids)),
         {:ok, reordered} <- list_steps_for_policy(scope, policy.id) do
      json(conn, %{data: Enum.map(reordered, &NotificationsSupport.step_to_json/1)})
    else
      {:error, :invalid_request, message} ->
        NotificationsSupport.invalid_request(conn, message)

      {:error, :step_mismatch, message} ->
        NotificationsSupport.unprocessable(conn, "step_reorder_mismatch", message)

      {:error, :non_monotonic_delay, message} ->
        non_monotonic(conn, message)

      other ->
        other
    end
  end

  # --- step channels ---------------------------------------------------------

  def index_step_channels(conn, %{"policy_id" => policy_id, "step_id" => step_id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_view()),
         {:ok, step} <- fetch_step_for_policy(policy_id, step_id, scope),
         {:ok, links} <- list_step_channels(scope, step.id) do
      json(conn, %{data: Enum.map(links, &NotificationsSupport.step_channel_to_json/1)})
    end
  end

  def attach_channel(conn, %{"policy_id" => policy_id, "step_id" => step_id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, step} <- fetch_step_for_policy(policy_id, step_id, scope),
         {:ok, channel_id} <- NotificationsSupport.parse_required_uuid(params["channel_id"], "channel_id"),
         {:ok, attached} <-
           NotificationEscalationStepChannel
           |> Ash.Changeset.for_create(:attach, %{step_id: step.id, channel_id: channel_id}, scope: scope)
           |> Ash.create(scope: scope) do
      conn
      |> put_status(:created)
      |> json(%{data: NotificationsSupport.step_channel_to_json(attached)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def detach_channel(conn, %{"policy_id" => policy_id, "step_id" => step_id, "channel_id" => channel_id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, step} <- fetch_step_for_policy(policy_id, step_id, scope),
         {:ok, target_id} <- NotificationsSupport.parse_required_uuid(channel_id, "channel_id"),
         {:ok, link} <- find_step_channel(scope, step.id, target_id),
         :ok <- Ash.destroy(link, scope: scope) do
      send_resp(conn, :no_content, "")
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  # --- query helpers ---------------------------------------------------------

  defp list_policies(scope, enabled) do
    steps_query =
      NotificationEscalationStep
      |> Ash.Query.for_read(:read, %{}, scope: scope)
      |> Ash.Query.load([:step_channels])
      |> Ash.Query.sort(step_number: :asc)

    NotificationEscalationPolicy
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> maybe_filter_enabled(enabled)
    |> Ash.Query.load(steps: steps_query)
    |> Ash.Query.sort(name: :asc)
    |> Ash.Query.limit(@policy_limit)
    |> Ash.read(scope: scope)
  end

  defp maybe_filter_enabled(query, nil), do: query
  defp maybe_filter_enabled(query, enabled), do: Ash.Query.filter(query, enabled == ^enabled)

  defp fetch_policy_loaded(id, scope) do
    steps_query =
      NotificationEscalationStep
      |> Ash.Query.for_read(:read, %{}, scope: scope)
      |> Ash.Query.load([:step_channels])
      |> Ash.Query.sort(step_number: :asc)

    NotificationsSupport.fetch_by_id(NotificationEscalationPolicy, id, scope, load: [steps: steps_query])
  end

  defp list_steps_for_policy(scope, policy_id) do
    NotificationEscalationStep
    |> Ash.Query.for_read(:for_policy, %{policy_id: policy_id}, scope: scope)
    |> Ash.Query.load([:step_channels])
    |> Ash.read(scope: scope)
  end

  defp list_step_channels(scope, step_id) do
    query = Ash.Query.for_read(NotificationEscalationStepChannel, :for_step, %{step_id: step_id}, scope: scope)

    query =
      if RBAC.can?(scope, Access.channels_view()),
        do: Ash.Query.load(query, [:channel]),
        else: query

    Ash.read(query, scope: scope)
  end

  defp find_step_channel(scope, step_id, target_id) do
    NotificationEscalationStepChannel
    |> Ash.Query.for_read(:for_step, %{step_id: step_id}, scope: scope)
    |> Ash.Query.filter(channel_id == ^target_id)
    |> Ash.Query.limit(1)
    |> Ash.read_one(scope: scope)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, link} -> {:ok, link}
      {:error, error} -> {:error, error}
    end
  end

  defp channel_index_for(scope, policies) do
    if RBAC.can?(scope, Access.channels_view()) do
      channel_ids =
        policies
        |> Enum.flat_map(&NotificationsSupport.loaded_list(&1, :steps))
        |> Enum.flat_map(&NotificationsSupport.loaded_list(&1, :step_channels))
        |> Enum.map(& &1.channel_id)
        |> Enum.uniq()

      NotificationsSupport.channel_safety_index(scope, NotificationsSupport.read_channels(scope, channel_ids))
    else
      %{}
    end
  end

  # --- policy mutations ------------------------------------------------------

  defp set_policy_enabled(conn, id, action) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, policy} <- NotificationsSupport.fetch_by_id(NotificationEscalationPolicy, id, scope),
         {:ok, _updated} <-
           policy
           |> Ash.Changeset.for_update(action, %{}, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.update(scope: scope)
           |> ConfigurationRequest.normalize_result(),
         {:ok, loaded} <- fetch_policy_loaded(id, scope) do
      index = channel_index_for(scope, [loaded])

      conn
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.policy_to_json(loaded, index)})
    end
  end

  defp fetch_step_for_policy(policy_id, step_id, scope) do
    with {:ok, policy} <-
           NotificationsSupport.fetch_by_id(NotificationEscalationPolicy, policy_id, scope),
         {:ok, step} <-
           NotificationsSupport.fetch_by_id(NotificationEscalationStep, step_id, scope) do
      if step.policy_id == policy.id, do: {:ok, step}, else: {:error, :not_found}
    end
  end

  defp destroy_policy(policy, scope, mutation_opts) do
    actor = SystemActor.system(:notification_escalation_api)

    referencing_routes =
      NotificationRoute
      |> Ash.Query.for_read(:read, %{}, actor: actor)
      |> Ash.Query.filter(escalation_policy_id == ^policy.id)
      |> Ash.Query.limit(1)
      |> Ash.read!(actor: actor)

    if referencing_routes == [] do
      policy
      |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope)
      |> ConfigurationRequest.constrain(mutation_opts)
      |> Ash.destroy(scope: scope)
      |> ConfigurationRequest.normalize_result()
      |> case do
        :ok ->
          :ok

        {:error, error} ->
          if foreign_key_in_use?(error), do: {:error, :policy_in_use}, else: {:error, error}
      end
    else
      {:error, :policy_in_use}
    end
  end

  defp foreign_key_in_use?(%Ash.Error.Invalid{errors: errors}), do: Enum.any?(errors, &fk_error_match?/1)

  defp foreign_key_in_use?(%Ash.Error.Unknown{errors: errors}), do: Enum.any?(errors, &fk_error_match?/1)

  defp foreign_key_in_use?(error), do: fk_error_match?(error)

  defp fk_error_match?(%{private_vars: vars}) when is_list(vars) do
    Keyword.get(vars, :constraint_type) == :foreign_key
  end

  defp fk_error_match?(%Ecto.ConstraintError{type: :foreign_key}), do: true

  defp fk_error_match?(err) when is_map(err) do
    msg = to_string(Map.get(err, :message) || Map.get(err, :error) || "")
    constraint = to_string(Map.get(err, :constraint) || "")

    String.contains?(constraint, "escalation_policy") or
      String.contains?(msg, "escalation_policy") or
      String.contains?(msg, "still referenced") or
      String.contains?(msg, "foreign key")
  end

  defp fk_error_match?(_err), do: false

  # --- step mutations --------------------------------------------------------

  defp with_locked_ladder(scope, policy_id, fun) do
    fn ->
      with {:ok, _policy} <- lock_policy(scope, policy_id),
           {:ok, steps} <- list_steps_for_policy(scope, policy_id),
           {:ok, result} <- fun.(steps) do
        result
      else
        {:error, tag, message} -> Repo.rollback({:rejected, tag, message})
        {:error, reason} -> Repo.rollback(reason)
      end
    end
    |> Repo.transaction()
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, {:rejected, tag, message}} -> {:error, tag, message}
      {:error, reason} -> {:error, reason}
    end
  end

  defp lock_policy(scope, policy_id) do
    NotificationEscalationPolicy
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.filter(id == ^policy_id)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(scope: scope)
    |> ConfigurationRequest.require_record()
  end

  defp append_step(scope, policy_id, steps, attrs) do
    attrs =
      %{delay_seconds: 0, condition: :if_unacknowledged}
      |> Map.merge(attrs)
      |> Map.merge(%{policy_id: policy_id, step_number: next_step_number(steps)})

    with :ok <- ensure_monotonic_delays(ladder_delays([attrs | steps])) do
      NotificationEscalationStep
      |> Ash.Changeset.for_create(:create, attrs, scope: scope)
      |> Ash.create(scope: scope)
    end
  end

  defp change_step(scope, steps, step, attrs, mutation_opts) do
    with {:ok, current} <- current_step(steps, step),
         :ok <- ensure_monotonic_delays(ladder_delays(Enum.map(steps, &apply_step_change(&1, current, attrs)))) do
      current
      |> Ash.Changeset.for_update(:update, attrs, scope: scope)
      |> ConfigurationRequest.constrain(mutation_opts)
      |> Ash.update(scope: scope)
      |> ConfigurationRequest.normalize_result()
    end
  end

  defp remove_step(scope, steps, step, mutation_opts) do
    with {:ok, current} <- current_step(steps, step),
         :ok <-
           current
           |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.destroy(scope: scope)
           |> ConfigurationRequest.normalize_result() do
      renumber_steps_in_tx(scope, Enum.reject(steps, &(&1.id == current.id)))
      {:ok, :deleted}
    end
  end

  defp reorder_ladder(scope, steps, ordered_ids) do
    with :ok <- validate_step_permutation(steps, ordered_ids),
         :ok <- ensure_monotonic_delays(reordered_delays(steps, ordered_ids)) do
      by_id = Map.new(steps, &{to_string(&1.id), &1})
      renumber_steps_in_tx(scope, Enum.map(ordered_ids, &Map.fetch!(by_id, &1)))
      {:ok, :reordered}
    end
  end

  defp current_step(steps, step) do
    case Enum.find(steps, &(&1.id == step.id)) do
      nil -> {:error, :not_found}
      current -> {:ok, current}
    end
  end

  defp renumber_steps_in_tx(_scope, []), do: :ok

  defp renumber_steps_in_tx(scope, ordered_steps) do
    max_step =
      ordered_steps
      |> Enum.map(& &1.step_number)
      |> Enum.max(fn -> 0 end)

    offset = max_step + 1_000

    ordered_steps
    |> Enum.with_index(1)
    |> Enum.map(fn {step, idx} -> update_step_number_in_tx(step, offset + idx, scope) end)
    |> Enum.with_index(1)
    |> Enum.each(fn {step, idx} -> update_step_number_in_tx(step, idx, scope) end)
  end

  defp update_step_number_in_tx(step, number, scope) do
    case step
         |> Ash.Changeset.for_update(:update, %{step_number: number}, scope: scope)
         |> Ash.update(scope: scope) do
      {:ok, updated} -> updated
      {:error, error} -> Repo.rollback(error)
    end
  end

  # --- parameter parsing -----------------------------------------------------

  defp build_policy_attrs(params, opts) do
    require_name? = Keyword.get(opts, :require_name?, false)

    with {:ok, repeat_count} <-
           NotificationsSupport.parse_optional_integer(params["repeat_count"], "repeat_count"),
         {:ok, repeat_interval} <-
           NotificationsSupport.parse_optional_integer(
             params["repeat_interval_seconds"],
             "repeat_interval_seconds"
           ),
         {:ok, resolve_notifies} <-
           NotificationsSupport.parse_optional_boolean(
             params["resolve_notifies"],
             "resolve_notifies"
           ),
         {:ok, enabled} <-
           NotificationsSupport.parse_optional_boolean(params["enabled"], "enabled") do
      name = NotificationsSupport.blank_to_nil(params["name"])

      if require_name? and is_nil(name) do
        {:error, :invalid_request, "name is required"}
      else
        attrs =
          %{}
          |> maybe_put_param(params, "name", :name, &NotificationsSupport.blank_to_nil/1)
          |> maybe_put_param(
            params,
            "description",
            :description,
            &NotificationsSupport.blank_to_nil/1
          )
          |> maybe_put_non_nil(:repeat_count, repeat_count)
          |> maybe_put_param(params, "repeat_interval_seconds", :repeat_interval_seconds, fn _ ->
            repeat_interval
          end)
          |> maybe_put_non_nil(:resolve_notifies, resolve_notifies)
          |> maybe_put_non_nil(:enabled, enabled)

        {:ok, attrs}
      end
    end
  end

  defp build_step_attrs(params) do
    with {:ok, delay_seconds} <-
           NotificationsSupport.parse_optional_integer(params["delay_seconds"], "delay_seconds"),
         {:ok, condition} <-
           NotificationsSupport.parse_optional_enum(params["condition"], @conditions, "condition") do
      attrs =
        %{}
        |> maybe_put_non_nil(:delay_seconds, delay_seconds)
        |> maybe_put_non_nil(:condition, condition)

      {:ok, attrs}
    end
  end

  defp next_step_number(steps) do
    steps
    |> Enum.map(& &1.step_number)
    |> Enum.max(fn -> 0 end)
    |> Kernel.+(1)
  end

  defp apply_step_change(%{id: id} = candidate, %{id: id}, attrs), do: Map.merge(candidate, attrs)
  defp apply_step_change(candidate, _step, _attrs), do: candidate

  defp ladder_delays(steps) do
    steps
    |> Enum.sort_by(& &1.step_number)
    |> Enum.map(& &1.delay_seconds)
  end

  defp reordered_delays(steps, ordered_ids) do
    by_id = Map.new(steps, &{to_string(&1.id), &1.delay_seconds})
    Enum.map(ordered_ids, &Map.fetch!(by_id, &1))
  end

  defp ensure_monotonic_delays(delays) do
    if delays == Enum.sort(delays) do
      :ok
    else
      {:error, :non_monotonic_delay,
       "escalation step delay_seconds must not decrease as step_number increases, because steps fire by absolute delay"}
    end
  end

  defp non_monotonic(conn, message), do: NotificationsSupport.unprocessable(conn, "non_monotonic_delay", message)

  defp parse_ordered_step_ids(%{"ordered_step_ids" => ids}) when is_list(ids) and ids != [] do
    with {:ok, uuids} <- parse_uuid_array(ids, "ordered_step_ids") do
      if length(Enum.uniq(uuids)) == length(uuids),
        do: {:ok, uuids},
        else: {:error, :invalid_request, "ordered_step_ids must not contain duplicates"}
    end
  end

  defp parse_ordered_step_ids(_params) do
    {:error, :invalid_request, "ordered_step_ids (non-empty array of step UUIDs) is required"}
  end

  defp validate_step_permutation(steps, ordered_ids) do
    existing = MapSet.new(steps, &to_string(&1.id))
    requested = MapSet.new(ordered_ids)

    if MapSet.equal?(existing, requested) do
      :ok
    else
      {:error, :step_mismatch, "ordered_step_ids must contain the exact set of steps belonging to this policy"}
    end
  end

  defp parse_uuid_array(list, field) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn raw, {:ok, acc} ->
      case NotificationsSupport.parse_required_uuid(raw, field) do
        {:ok, uuid} -> {:cont, {:ok, [uuid | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, uuids} -> {:ok, Enum.reverse(uuids)}
      error -> error
    end
  end

  defp maybe_put_param(attrs, params, key, attr, transform) do
    if Map.has_key?(params, key),
      do: Map.put(attrs, attr, transform.(params[key])),
      else: attrs
  end

  defp maybe_put_non_nil(attrs, _attr, nil), do: attrs
  defp maybe_put_non_nil(attrs, attr, value), do: Map.put(attrs, attr, value)
end

defmodule ServiceRadarWebNGWeb.Api.NotificationEscalationController do
  @moduledoc """
  Authenticated HTTP/JSON API for notification escalation policies, steps,
  step reordering, and step-channel fan-out attachments.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Notifications.NotificationChannel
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
  @channel_limit 200

  @conditions %{
    "always" => :always,
    "if_unacknowledged" => :if_unacknowledged
  }

  # --- policies --------------------------------------------------------------

  def index_policies(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_view()),
         {:ok, enabled} <- NotificationsSupport.parse_optional_boolean(params["enabled"], "enabled"),
         {:ok, policies} <- list_policies(scope, enabled) do
      index = channel_index_for(scope)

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
      index = channel_index_for(scope)

      conn
      |> ConfigurationRequest.put_etag(policy)
      |> json(%{data: NotificationsSupport.policy_to_json(policy, index)})
    end
  end

  def create_policy(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, attrs, steps} <- build_policy_attrs(params, require_name?: true),
         {:ok, policy} <- create_policy_with_steps(scope, attrs, steps),
         {:ok, loaded} <- fetch_policy_loaded(policy.id, scope) do
      index = channel_index_for(scope)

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
         {:ok, policy} <- fetch_policy_loaded(id, scope),
         {:ok, attrs, steps} <- build_policy_attrs(params, require_name?: false),
         {:ok, _updated} <- update_policy_with_steps(scope, policy, attrs, steps, mutation_opts),
         {:ok, loaded} <- fetch_policy_loaded(id, scope) do
      index = channel_index_for(scope)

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

  def index_steps(conn, %{"policy_id" => policy_id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_view()),
         {:ok, policy} <-
           NotificationsSupport.fetch_by_id(NotificationEscalationPolicy, policy_id, scope),
         {:ok, steps} <- list_steps_for_policy(scope, policy.id) do
      json(conn, %{data: Enum.map(steps, &NotificationsSupport.step_to_json/1)})
    end
  end

  def show_step(conn, %{"policy_id" => policy_id, "id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_view()),
         {:ok, step} <- fetch_step_for_policy(policy_id, id, scope, load: [:step_channels]) do
      conn
      |> ConfigurationRequest.put_etag(step)
      |> json(%{data: NotificationsSupport.step_to_json(step)})
    end
  end

  def create_step(conn, %{"policy_id" => policy_id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, policy} <-
           NotificationsSupport.fetch_by_id(NotificationEscalationPolicy, policy_id, scope),
         {:ok, step_attrs, channel_ids} <- build_step_create_attrs(scope, policy.id, params),
         {:ok, created} <- create_step_and_channels(scope, step_attrs, channel_ids),
         {:ok, loaded} <- Ash.load(created, [:step_channels], scope: scope) do
      conn
      |> put_status(:created)
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.step_to_json(loaded)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def update_step(conn, %{"policy_id" => policy_id, "id" => id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, step} <- fetch_step_for_policy(policy_id, id, scope, load: [:step_channels]),
         {:ok, step_attrs, channel_ids} <- build_step_update_attrs(params),
         {:ok, updated} <-
           update_step_and_channels(scope, step, step_attrs, channel_ids, mutation_opts),
         {:ok, loaded} <- Ash.load(updated, [:step_channels], scope: scope) do
      conn
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.step_to_json(loaded)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def delete_step(conn, %{"policy_id" => policy_id, "id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, step} <- fetch_step_for_policy(policy_id, id, scope),
         :ok <- destroy_step_and_renumber(scope, step, mutation_opts) do
      send_resp(conn, :no_content, "")
    end
  end

  def reorder_steps(conn, %{"policy_id" => policy_id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.routes_manage()),
         {:ok, policy} <-
           NotificationsSupport.fetch_by_id(NotificationEscalationPolicy, policy_id, scope),
         {:ok, ordered_ids} <- parse_ordered_step_ids(params),
         {:ok, steps} <- list_steps_for_policy(scope, policy.id),
         :ok <- validate_step_permutation(steps, ordered_ids),
         :ok <- apply_step_reorder(scope, steps, ordered_ids),
         {:ok, reordered} <- list_steps_for_policy(scope, policy.id) do
      json(conn, %{data: Enum.map(reordered, &NotificationsSupport.step_to_json/1)})
    else
      {:error, :invalid_request, message} ->
        NotificationsSupport.invalid_request(conn, message)

      {:error, :step_mismatch, message} ->
        NotificationsSupport.unprocessable(conn, "step_reorder_mismatch", message)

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
         {:ok, channel_ids, single?} <- parse_attach_channel_ids(params),
         {:ok, attached} <- attach_channels_tx(scope, step.id, channel_ids) do
      payload =
        if single?,
          do: NotificationsSupport.step_channel_to_json(hd(attached)),
          else: Enum.map(attached, &NotificationsSupport.step_channel_to_json/1)

      conn
      |> put_status(:created)
      |> json(%{data: payload})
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
    |> Ash.Query.filter(channel_id == ^target_id or id == ^target_id)
    |> Ash.Query.limit(1)
    |> Ash.read_one(scope: scope)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, link} -> {:ok, link}
      {:error, error} -> {:error, error}
    end
  end

  defp channel_index_for(scope) do
    if RBAC.can?(scope, Access.channels_view()) do
      NotificationChannel
      |> Ash.Query.for_read(:read, %{}, scope: scope)
      |> Ash.Query.limit(@channel_limit)
      |> Ash.read(scope: scope)
      |> case do
        {:ok, channels} ->
          Map.new(channels, fn channel ->
            {to_string(channel.id),
             %{
               id: channel.id,
               name: channel.name,
               enabled: channel.enabled,
               execution_route: channel.execution_route,
               partition_id: channel.partition_id,
               agent_uid: channel.agent_uid,
               fail_closed: channel.fail_closed,
               fallback_channel_id: channel.fallback_channel_id
             }}
          end)

        {:error, _reason} ->
          %{}
      end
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
      index = channel_index_for(scope)

      conn
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.policy_to_json(loaded, index)})
    end
  end

  defp fetch_step_for_policy(policy_id, step_id, scope, opts \\ []) do
    with {:ok, policy} <-
           NotificationsSupport.fetch_by_id(NotificationEscalationPolicy, policy_id, scope),
         {:ok, step} <-
           NotificationsSupport.fetch_by_id(NotificationEscalationStep, step_id, scope, opts) do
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

  defp create_policy_with_steps(scope, attrs, steps) do
    Repo.transaction(fn ->
      policy =
        case NotificationEscalationPolicy
             |> Ash.Changeset.for_create(:create, attrs, scope: scope)
             |> Ash.create(scope: scope) do
          {:ok, created} -> created
          {:error, error} -> Repo.rollback(error)
        end

      if is_list(steps) do
        replace_steps_in_tx(scope, policy.id, steps)
      end

      policy
    end)
  end

  defp update_policy_with_steps(scope, policy, attrs, steps, mutation_opts) do
    Repo.transaction(fn ->
      updated =
        case policy
             |> Ash.Changeset.for_update(:update, attrs, scope: scope)
             |> ConfigurationRequest.constrain(mutation_opts)
             |> Ash.update(scope: scope)
             |> ConfigurationRequest.normalize_result() do
          {:ok, record} -> record
          {:error, error} -> Repo.rollback(error)
        end

      if is_list(steps) do
        replace_steps_in_tx(scope, policy.id, steps)
      end

      updated
    end)
  end

  defp replace_steps_in_tx(scope, policy_id, steps) do
    case list_steps_for_policy(scope, policy_id) do
      {:ok, existing} ->
        Enum.each(existing, fn step ->
          case Ash.destroy(step, scope: scope) do
            :ok -> :ok
            {:ok, _} -> :ok
            {:error, error} -> Repo.rollback(error)
          end
        end)

      {:error, error} ->
        Repo.rollback(error)
    end

    steps
    |> Enum.with_index(1)
    |> Enum.each(fn {step_spec, number} ->
      attrs = %{
        policy_id: policy_id,
        step_number: number,
        delay_seconds: step_spec.delay_seconds,
        condition: step_spec.condition
      }

      created_step =
        case NotificationEscalationStep
             |> Ash.Changeset.for_create(:create, attrs, scope: scope)
             |> Ash.create(scope: scope) do
          {:ok, step} -> step
          {:error, error} -> Repo.rollback(error)
        end

      attach_channels_in_tx(scope, created_step.id, step_spec.channel_ids)
    end)
  end

  # --- step mutations --------------------------------------------------------

  defp create_step_and_channels(scope, step_attrs, channel_ids) do
    Repo.transaction(fn ->
      step =
        case NotificationEscalationStep
             |> Ash.Changeset.for_create(:create, step_attrs, scope: scope)
             |> Ash.create(scope: scope) do
          {:ok, created} -> created
          {:error, error} -> Repo.rollback(error)
        end

      attach_channels_in_tx(scope, step.id, channel_ids)
      step
    end)
  end

  defp update_step_and_channels(scope, step, step_attrs, channel_ids, mutation_opts) do
    Repo.transaction(fn ->
      updated =
        case step
             |> Ash.Changeset.for_update(:update, step_attrs, scope: scope)
             |> ConfigurationRequest.constrain(mutation_opts)
             |> Ash.update(scope: scope)
             |> ConfigurationRequest.normalize_result() do
          {:ok, record} -> record
          {:error, error} -> Repo.rollback(error)
        end

      if is_list(channel_ids) do
        replace_step_channels_in_tx(scope, step.id, channel_ids)
      end

      updated
    end)
  end

  defp destroy_step_and_renumber(scope, step, mutation_opts) do
    fn ->
      case step
           |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.destroy(scope: scope)
           |> ConfigurationRequest.normalize_result() do
        :ok -> :ok
        {:error, error} -> Repo.rollback(error)
      end

      case list_steps_for_policy(scope, step.policy_id) do
        {:ok, remaining} ->
          renumber_steps_in_tx(scope, remaining)

        {:error, error} ->
          Repo.rollback(error)
      end

      :ok
    end
    |> Repo.transaction()
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp apply_step_reorder(scope, steps, ordered_ids) do
    by_id = Map.new(steps, &{to_string(&1.id), &1})
    ordered_steps = Enum.map(ordered_ids, &Map.fetch!(by_id, &1))

    fn ->
      renumber_steps_in_tx(scope, ordered_steps)
      :ok
    end
    |> Repo.transaction()
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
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
    |> Enum.each(fn {step, idx} ->
      update_step_number_in_tx(step, offset + idx, scope)
    end)

    ordered_steps
    |> Enum.with_index(1)
    |> Enum.each(fn {step, idx} ->
      update_step_number_in_tx(step, idx, scope)
    end)
  end

  defp update_step_number_in_tx(step, number, scope) do
    case step
         |> Ash.Changeset.for_update(:update, %{step_number: number}, scope: scope)
         |> Ash.update(scope: scope) do
      {:ok, _updated} -> :ok
      {:error, error} -> Repo.rollback(error)
    end
  end

  defp replace_step_channels_in_tx(scope, step_id, channel_ids) do
    case NotificationEscalationStepChannel
         |> Ash.Query.for_read(:for_step, %{step_id: step_id}, scope: scope)
         |> Ash.read(scope: scope) do
      {:ok, existing} ->
        Enum.each(existing, fn link ->
          case Ash.destroy(link, scope: scope) do
            :ok -> :ok
            {:ok, _} -> :ok
            {:error, error} -> Repo.rollback(error)
          end
        end)

      {:error, error} ->
        Repo.rollback(error)
    end

    attach_channels_in_tx(scope, step_id, channel_ids)
  end

  defp attach_channels_tx(scope, step_id, channel_ids) do
    Repo.transaction(fn ->
      attach_channels_in_tx(scope, step_id, channel_ids)
    end)
  end

  defp attach_channels_in_tx(scope, step_id, channel_ids) do
    Enum.map(channel_ids, fn channel_id ->
      case NotificationEscalationStepChannel
           |> Ash.Changeset.for_create(:attach, %{step_id: step_id, channel_id: channel_id}, scope: scope)
           |> Ash.create(scope: scope) do
        {:ok, link} -> link
        {:error, error} -> Repo.rollback(error)
      end
    end)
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
           NotificationsSupport.parse_optional_boolean(params["enabled"], "enabled"),
         {:ok, steps} <- parse_optional_steps(params) do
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

        {:ok, attrs, steps}
      end
    end
  end

  defp parse_optional_steps(%{"steps" => steps}) when is_list(steps) do
    steps
    |> Enum.reduce_while({:ok, []}, fn step, {:ok, acc} ->
      case parse_inline_step(step) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end
  end

  defp parse_optional_steps(%{"steps" => _other}), do: {:error, :invalid_request, "steps must be an array"}

  defp parse_optional_steps(_params), do: {:ok, nil}

  defp parse_inline_step(%{} = step) do
    with {:ok, delay} <-
           NotificationsSupport.parse_optional_integer(step["delay_seconds"], "delay_seconds"),
         {:ok, condition} <-
           NotificationsSupport.parse_optional_enum(step["condition"], @conditions, "condition"),
         {:ok, channel_ids} <- parse_uuid_array(step["channel_ids"] || [], "channel_ids") do
      {:ok,
       %{
         delay_seconds: delay || 0,
         condition: condition || :if_unacknowledged,
         channel_ids: channel_ids
       }}
    end
  end

  defp parse_inline_step(_other), do: {:error, :invalid_request, "each step must be a JSON object"}

  defp build_step_create_attrs(scope, policy_id, params) do
    with {:ok, step_number} <-
           NotificationsSupport.parse_optional_integer(params["step_number"], "step_number"),
         {:ok, delay_seconds} <-
           NotificationsSupport.parse_optional_integer(params["delay_seconds"], "delay_seconds"),
         {:ok, condition} <-
           NotificationsSupport.parse_optional_enum(params["condition"], @conditions, "condition"),
         {:ok, channel_ids} <- parse_uuid_array(params["channel_ids"] || [], "channel_ids"),
         {:ok, next_number} <- resolve_step_number(scope, policy_id, step_number) do
      {:ok,
       %{
         policy_id: policy_id,
         step_number: next_number,
         delay_seconds: delay_seconds || 0,
         condition: condition || :if_unacknowledged
       }, channel_ids}
    end
  end

  defp build_step_update_attrs(params) do
    with {:ok, step_number} <-
           NotificationsSupport.parse_optional_integer(params["step_number"], "step_number"),
         {:ok, delay_seconds} <-
           NotificationsSupport.parse_optional_integer(params["delay_seconds"], "delay_seconds"),
         {:ok, condition} <-
           NotificationsSupport.parse_optional_enum(params["condition"], @conditions, "condition"),
         {:ok, channel_ids} <- parse_optional_channel_ids(params) do
      attrs =
        %{}
        |> maybe_put_non_nil(:step_number, step_number)
        |> maybe_put_non_nil(:delay_seconds, delay_seconds)
        |> maybe_put_non_nil(:condition, condition)

      {:ok, attrs, channel_ids}
    end
  end

  defp parse_optional_channel_ids(%{"channel_ids" => ids}), do: parse_uuid_array(ids, "channel_ids")

  defp parse_optional_channel_ids(_params), do: {:ok, nil}

  defp resolve_step_number(_scope, _policy_id, step_number) when is_integer(step_number), do: {:ok, step_number}

  defp resolve_step_number(scope, policy_id, nil) do
    with {:ok, steps} <- list_steps_for_policy(scope, policy_id) do
      max_num =
        steps
        |> Enum.map(& &1.step_number)
        |> Enum.max(fn -> 0 end)

      {:ok, max_num + 1}
    end
  end

  defp parse_ordered_step_ids(%{"ordered_step_ids" => ids}) when is_list(ids) and ids != [] do
    parse_unique_step_ids(ids, "ordered_step_ids")
  end

  defp parse_ordered_step_ids(%{"step_ids" => ids}) when is_list(ids) and ids != [] do
    parse_unique_step_ids(ids, "step_ids")
  end

  defp parse_ordered_step_ids(_params) do
    {:error, :invalid_request, "ordered_step_ids / step_ids (non-empty array of step UUIDs) is required"}
  end

  defp parse_unique_step_ids(ids, field) do
    with {:ok, uuids} <- parse_uuid_array(ids, field) do
      if length(Enum.uniq(uuids)) == length(uuids),
        do: {:ok, uuids},
        else: {:error, :invalid_request, "#{field} must not contain duplicates"}
    end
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

  defp parse_attach_channel_ids(%{"channel_id" => raw_id}) do
    with {:ok, uuid} <- NotificationsSupport.parse_required_uuid(raw_id, "channel_id") do
      {:ok, [uuid], true}
    end
  end

  defp parse_attach_channel_ids(%{"channel_ids" => ids}) when is_list(ids) and ids != [] do
    with {:ok, uuids} <- parse_uuid_array(ids, "channel_ids") do
      {:ok, Enum.uniq(uuids), false}
    end
  end

  defp parse_attach_channel_ids(_params) do
    {:error, :invalid_request, "channel_id or channel_ids is required"}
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

  defp parse_uuid_array(_other, field), do: {:error, :invalid_request, "#{field} must be an array of UUIDs"}

  defp maybe_put_param(attrs, params, key, attr, transform) do
    if Map.has_key?(params, key),
      do: Map.put(attrs, attr, transform.(params[key])),
      else: attrs
  end

  defp maybe_put_non_nil(attrs, _attr, nil), do: attrs
  defp maybe_put_non_nil(attrs, attr, value), do: Map.put(attrs, attr, value)
end

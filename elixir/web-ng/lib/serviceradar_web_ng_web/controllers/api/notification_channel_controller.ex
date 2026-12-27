defmodule ServiceRadarWebNGWeb.Api.NotificationChannelController do
  @moduledoc """
  Authenticated HTTP/JSON API for notification channels and test-send.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Notifications.Dispatcher
  alias ServiceRadar.Notifications.NotificationChannel
  alias ServiceRadar.Notifications.NotificationDelivery
  alias ServiceRadar.Notifications.NotificationProvider
  alias ServiceRadar.Notifications.Renderer
  alias ServiceRadar.Notifications.Transports.ChannelCredentials
  alias ServiceRadar.Plugins.ConfigSchema
  alias ServiceRadar.Plugins.SecretRefs
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.ConfigurationRequest
  alias ServiceRadarWebNGWeb.Api.NotificationsSupport
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Contracts
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.TestSend

  require Ash.Query

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @save_rejections [:invalid_configuration, :outbound_url_refused]

  @execution_routes %{
    "control_plane" => :control_plane,
    "edge_agent" => :edge_agent
  }

  @pre_dispatch_headlines [
    "Configuration is not valid",
    "Select a provider first",
    "Provider transport unavailable",
    "Test send is not available for this provider yet",
    "The test notification could not be rendered"
  ]

  def index(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.channels_view()),
         {:ok, enabled} <- NotificationsSupport.parse_optional_boolean(params["enabled"], "enabled"),
         {:ok, provider_id} <-
           NotificationsSupport.parse_optional_uuid(params["provider_id"], "provider_id"),
         {:ok, execution_route} <-
           NotificationsSupport.parse_optional_enum(
             params["execution_route"],
             @execution_routes,
             "execution_route"
           ),
         {:ok, channels} <- list_channels(scope, enabled, provider_id, execution_route),
         {:ok, index} <- NotificationsSupport.channel_safety_index(scope, channels) do
      json(conn, %{data: Enum.map(channels, &NotificationsSupport.channel_to_json(&1, index))})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.channels_view()),
         {:ok, channel} <-
           NotificationsSupport.fetch_by_id(NotificationChannel, id, scope, load: [:provider]),
         {:ok, index} <- NotificationsSupport.channel_safety_index(scope, [channel]) do
      conn
      |> ConfigurationRequest.put_etag(channel)
      |> json(%{data: NotificationsSupport.channel_to_json(channel, index)})
    end
  end

  def create(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.channels_manage()),
         {:ok, provider} <- resolve_provider(params),
         {:ok, attrs} <- build_create_attrs(params, provider),
         {:ok, channel} <-
           guard_channel_write(provider, fn ->
             NotificationChannel
             |> Ash.Changeset.for_create(:create, attrs, scope: scope)
             |> Ash.create(scope: scope)
           end),
         {:ok, loaded} <- Ash.load(channel, [:provider], scope: scope),
         {:ok, index} <- NotificationsSupport.channel_safety_index(scope, [loaded]) do
      conn
      |> put_status(:created)
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.channel_to_json(loaded, index)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      {:error, tag, message} when tag in @save_rejections -> save_rejected(conn, tag, message)
      {:error, :provider_not_found} -> {:error, :not_found}
      other -> other
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.channels_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, channel} <-
           NotificationsSupport.fetch_by_id(NotificationChannel, id, scope, load: [:provider]),
         :ok <- reject_provider_change(params, channel),
         {:ok, attrs} <- build_update_attrs(params, channel.provider),
         {:ok, updated} <-
           guard_channel_write(channel.provider, fn ->
             channel
             |> Ash.Changeset.for_update(:update, attrs, scope: scope)
             |> ConfigurationRequest.constrain(mutation_opts)
             |> Ash.update(scope: scope)
             |> ConfigurationRequest.normalize_result()
           end),
         {:ok, loaded} <- Ash.load(updated, [:provider], scope: scope),
         {:ok, index} <- NotificationsSupport.channel_safety_index(scope, [loaded]) do
      conn
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.channel_to_json(loaded, index)})
    else
      {:error, :invalid_request, message} ->
        NotificationsSupport.invalid_request(conn, message)

      {:error, tag, message} when tag in @save_rejections ->
        save_rejected(conn, tag, message)

      {:error, :provider_immutable} ->
        NotificationsSupport.unprocessable(
          conn,
          "provider_immutable",
          "provider_id cannot be changed on an existing channel"
        )

      other ->
        other
    end
  end

  def enable(conn, %{"id" => id}), do: set_enabled(conn, id, :enable)
  def disable(conn, %{"id" => id}), do: set_enabled(conn, id, :disable)

  def delete(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.channels_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, channel} <- NotificationsSupport.fetch_by_id(NotificationChannel, id, scope),
         :ok <- destroy_channel(channel, scope, mutation_opts) do
      send_resp(conn, :no_content, "")
    end
  end

  def test_send_unsaved(conn, params) do
    with {:ok, _scope} <- NotificationsSupport.authorize(conn, Access.test_send()),
         {:ok, provider} <- resolve_provider(params),
         {:ok, config, secrets} <- build_unsaved_test_payload(params, provider) do
      render_test_send(conn, provider, config, secrets)
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      {:error, :provider_not_found} -> {:error, :not_found}
      other -> other
    end
  end

  def test_send(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.test_send()),
         {:ok, channel} <-
           NotificationsSupport.fetch_by_id(NotificationChannel, id, scope, load: [:provider]),
         {:ok, delivery} <- record_test_delivery(channel, scope) do
      delivery.id
      |> Dispatcher.deliver()
      |> render_saved_test(conn, delivery)
    end
  end

  # --- channel queries & mutations -------------------------------------------

  defp list_channels(scope, enabled, provider_id, execution_route) do
    NotificationChannel
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.load([:provider])
    |> maybe_filter_enabled(enabled)
    |> maybe_filter_provider(provider_id)
    |> maybe_filter_route(execution_route)
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(scope: scope)
  end

  defp maybe_filter_enabled(query, nil), do: query
  defp maybe_filter_enabled(query, enabled), do: Ash.Query.filter(query, enabled == ^enabled)

  defp maybe_filter_provider(query, nil), do: query

  defp maybe_filter_provider(query, provider_id), do: Ash.Query.filter(query, provider_id == ^provider_id)

  defp maybe_filter_route(query, nil), do: query

  defp maybe_filter_route(query, execution_route), do: Ash.Query.filter(query, execution_route == ^execution_route)

  defp set_enabled(conn, id, action) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.channels_manage()),
         {:ok, mutation_opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, channel} <-
           NotificationsSupport.fetch_by_id(NotificationChannel, id, scope, load: [:provider]),
         {:ok, updated} <- toggle_channel(channel, action, scope, mutation_opts),
         {:ok, loaded} <- Ash.load(updated, [:provider], scope: scope),
         {:ok, index} <- NotificationsSupport.channel_safety_index(scope, [loaded]) do
      conn
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.channel_to_json(loaded, index)})
    else
      {:error, tag, message} when tag in @save_rejections -> save_rejected(conn, tag, message)
      other -> other
    end
  end

  defp toggle_channel(channel, :disable, scope, mutation_opts),
    do: apply_toggle(channel, :disable, scope, mutation_opts)

  defp toggle_channel(channel, :enable, scope, mutation_opts) do
    guard_channel_write(channel.provider, fn -> apply_toggle(channel, :enable, scope, mutation_opts) end)
  end

  defp apply_toggle(channel, action, scope, mutation_opts) do
    channel
    |> Ash.Changeset.for_update(action, %{}, scope: scope)
    |> ConfigurationRequest.constrain(mutation_opts)
    |> Ash.update(scope: scope)
    |> ConfigurationRequest.normalize_result()
  end

  defp guard_channel_write(provider, write) do
    fn ->
      with {:ok, channel} <- write.(),
           :ok <- validate_destination(channel, provider),
           :ok <- validate_configuration(channel, provider) do
        channel
      else
        {:error, tag, message} -> Repo.rollback({:rejected, tag, message})
        {:error, reason} -> Repo.rollback(reason)
      end
    end
    |> Repo.transaction()
    |> case do
      {:ok, channel} -> {:ok, channel}
      {:error, {:rejected, tag, message}} -> {:error, tag, message}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_configuration(channel, provider) do
    case TestSend.validate_saved_configuration(
           provider,
           channel.config || %{},
           channel.secret_refs || %{},
           channel.execution_route
         ) do
      :ok -> :ok
      {:error, message} -> {:error, :invalid_configuration, message}
    end
  end

  defp validate_destination(channel, provider) do
    case TestSend.validate_saved_destination(provider, channel.config || %{}, destination_secrets(channel, provider)) do
      :ok -> :ok
      {:error, message} -> {:error, :outbound_url_refused, message}
    end
  end

  defp destination_secrets(%{execution_route: :control_plane} = channel, provider) do
    opts = [
      broker_opts: ChannelCredentials.broker_opts(channel.id),
      grant_issuer: &ChannelCredentials.issue_grant(&1, channel.id, to_string(provider.provider_key))
    ]

    case SecretRefs.resolve_runtime_params(Contracts.config_schema(provider), channel.secret_refs || %{}, opts) do
      {:ok, resolved} -> resolved
      {:error, _errors} -> %{}
    end
  end

  defp destination_secrets(_channel, _provider), do: %{}

  defp save_rejected(conn, tag, message), do: NotificationsSupport.unprocessable(conn, Atom.to_string(tag), message)

  defp record_test_delivery(channel, scope) do
    NotificationDelivery
    |> Ash.Changeset.for_create(
      :record_test_dispatch,
      %{
        channel_id: channel.id,
        dedupe_key: "test-send:" <> Ecto.UUID.generate(),
        payload_format: negotiated_format(channel.provider),
        provider_version: channel.provider.definition_version,
        alert_snapshot: TestSend.sample_alert(),
        execution_route: channel.execution_route,
        agent_uid: channel.agent_uid,
        max_attempts: 1
      },
      scope: scope
    )
    |> Ash.create(scope: scope)
  end

  defp negotiated_format(provider) do
    case Renderer.negotiate_format(nil, provider.payload_formats) do
      {:ok, format} -> format
      {:error, _reason} -> nil
    end
  end

  defp render_saved_test({:retry, at}, conn, delivery) do
    retry_at = NotificationsSupport.format_datetime(at)

    with {:ok, settled} <- settle_unsent_test(delivery, "rate_limited", "channel rate limit reached") do
      conn
      |> put_status(:too_many_requests)
      |> json(%{
        error: "rate_limited",
        message: "The channel's rate limit is exhausted; retry after retry_at",
        retry_at: retry_at,
        data: NotificationsSupport.delivery_to_json(settled)
      })
    end
  end

  defp render_saved_test({:ok, _outcome}, conn, delivery), do: render_settled_test(conn, delivery)

  defp render_saved_test({:error, {:delivery_failed, _class}}, conn, delivery), do: render_settled_test(conn, delivery)

  defp render_saved_test({:error, _reason}, conn, delivery) do
    with {:ok, settled} <- settle_unsent_test(delivery, "dispatch_failed", "the test delivery could not be dispatched") do
      conn
      |> put_status(:internal_server_error)
      |> json(%{
        error: "dispatch_failed",
        message: "The test delivery could not be dispatched",
        data: NotificationsSupport.delivery_to_json(settled)
      })
    end
  end

  defp render_settled_test(conn, delivery) do
    with {:ok, recorded} <- reload_test_delivery(delivery) do
      status = if recorded.state == :dispatching, do: :accepted, else: :ok

      conn
      |> put_status(status)
      |> json(%{data: NotificationsSupport.delivery_to_json(recorded), outcome: %{result: to_string(recorded.state)}})
    end
  end

  defp settle_unsent_test(delivery, error_class, error_message) do
    with {:ok, current} <- reload_test_delivery(delivery) do
      if current.state == :pending do
        current
        |> Ash.Changeset.for_update(
          :record_cancelled,
          %{error_class: error_class, error_message: error_message},
          actor: test_delivery_actor()
        )
        |> Ash.update(actor: test_delivery_actor())
      else
        {:ok, current}
      end
    end
  end

  defp reload_test_delivery(delivery) do
    NotificationDelivery
    |> Ash.Query.for_read(:by_id, %{id: delivery.id}, actor: test_delivery_actor())
    |> Ash.read_one(actor: test_delivery_actor())
  end

  defp test_delivery_actor, do: SystemActor.system(:notification_channel_api)

  defp destroy_channel(channel, scope, mutation_opts) do
    channel
    |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope)
    |> ConfigurationRequest.constrain(mutation_opts)
    |> Ash.destroy(scope: scope)
    |> ConfigurationRequest.normalize_result()
  end

  # --- provider resolution & attribute normalization -------------------------

  defp resolve_provider(params) do
    actor = SystemActor.system(:notification_channel_api)

    with {:ok, id} <- NotificationsSupport.parse_required_uuid(params["provider_id"], "provider_id") do
      case NotificationProvider
           |> Ash.Query.for_read(:read, %{}, actor: actor)
           |> Ash.Query.filter(id == ^id)
           |> Ash.Query.limit(1)
           |> Ash.read_one(actor: actor) do
        {:ok, nil} -> {:error, :provider_not_found}
        {:ok, provider} -> {:ok, provider}
        {:error, error} -> {:error, error}
      end
    end
  end

  defp reject_provider_change(%{"provider_id" => new_id}, %{provider_id: current_id}) when is_binary(new_id) do
    if String.trim(new_id) == "" or String.trim(new_id) == to_string(current_id),
      do: :ok,
      else: {:error, :provider_immutable}
  end

  defp reject_provider_change(_params, _channel), do: :ok

  defp build_create_attrs(params, provider) do
    with {:ok, attrs} <- build_shared_attrs(params, provider, partial?: false) do
      name = NotificationsSupport.blank_to_nil(params["name"])

      if is_binary(name) do
        {:ok,
         attrs
         |> Map.put(:name, name)
         |> Map.put(:provider_id, provider.id)}
      else
        {:error, :invalid_request, "name is required"}
      end
    end
  end

  defp build_update_attrs(params, provider) do
    build_shared_attrs(params, provider, partial?: true)
  end

  defp build_shared_attrs(params, provider, opts) do
    partial? = Keyword.get(opts, :partial?, false)

    with {:ok, execution_route} <-
           NotificationsSupport.parse_optional_enum(
             params["execution_route"],
             @execution_routes,
             "execution_route"
           ),
         {:ok, fallback_channel_id} <-
           NotificationsSupport.parse_optional_uuid(
             params["fallback_channel_id"],
             "fallback_channel_id"
           ),
         {:ok, fail_closed} <-
           NotificationsSupport.parse_optional_boolean(params["fail_closed"], "fail_closed"),
         {:ok, rate_limit} <-
           NotificationsSupport.parse_optional_integer(
             params["rate_limit_per_minute"],
             "rate_limit_per_minute"
           ),
         {:ok, max_attempts} <-
           NotificationsSupport.parse_optional_integer(params["max_attempts"], "max_attempts"),
         {:ok, config_map} <- optional_map(params, "config"),
         {:ok, secret_refs_map} <- optional_map(params, "secret_refs"),
         {:ok, secrets_map} <- optional_map(params, "secrets"),
         {:ok, metadata_map} <- optional_map(params, "metadata"),
         {:ok, config, secret_refs} <-
           split_channel_config(provider, config_map, secret_refs_map, secrets_map) do
      attrs =
        %{}
        |> put_present(params, "name", :name, &NotificationsSupport.blank_to_nil/1)
        |> put_present(params, "description", :description, &NotificationsSupport.blank_to_nil/1)
        |> put_non_nil(:execution_route, execution_route)
        |> put_present(params, "agent_uid", :agent_uid, &NotificationsSupport.blank_to_nil/1)
        |> put_present(params, "fallback_channel_id", :fallback_channel_id, fn _ ->
          fallback_channel_id
        end)
        |> put_non_nil(:fail_closed, fail_closed)
        |> put_present(params, "rate_limit_per_minute", :rate_limit_per_minute, fn _ ->
          rate_limit
        end)
        |> put_non_nil(:max_attempts, max_attempts)
        |> put_non_nil(:metadata, metadata_map)
        |> put_config_attrs(params, config, secret_refs, partial?)

      {:ok, attrs}
    end
  end

  defp split_channel_config(provider, config_map, secret_refs_map, secrets_map) do
    schema = Contracts.config_schema(provider)
    secret_fields = SecretRefs.secret_ref_fields(schema)
    raw_config = stringify_keys(config_map || %{})
    raw_refs = stringify_keys(secret_refs_map || %{})
    raw_secrets = stringify_keys(secrets_map || %{})

    with :ok <- NotificationsSupport.validate_secret_values(secret_fields, [raw_config, raw_refs, raw_secrets]),
         {inline_secrets, remaining_config} = Map.split(raw_config, secret_fields),
         merged_refs = inline_secrets |> Map.merge(raw_refs) |> Map.merge(raw_secrets) |> Map.take(secret_fields),
         :ok <- NotificationsSupport.validate_config_shapes(schema, remaining_config),
         :ok <- NotificationsSupport.reject_credential_headers(remaining_config) do
      normalized_config =
        if is_map(config_map) and map_size(schema) > 0 do
          ConfigSchema.normalize_params(schema, remaining_config)
        else
          remaining_config
        end

      {:ok, normalized_config, merged_refs}
    end
  end

  defp put_config_attrs(attrs, params, config, secret_refs, partial?) do
    has_config? = Map.has_key?(params, "config")
    has_secrets? = Map.has_key?(params, "secret_refs") or Map.has_key?(params, "secrets")

    attrs =
      if not partial? or has_config?,
        do: Map.put(attrs, :config, config),
        else: attrs

    if not partial? or has_secrets? or map_size(secret_refs) > 0,
      do: Map.put(attrs, :secret_refs, secret_refs),
      else: attrs
  end

  # --- test-send helpers -----------------------------------------------------

  defp build_unsaved_test_payload(params, provider) do
    schema = Contracts.config_schema(provider)

    with {:ok, clean_config, secrets} <- extract_raw_test_payload(params, schema),
         :ok <- NotificationsSupport.validate_config_shapes(schema, clean_config) do
      {:ok, normalize_test_config(schema, clean_config), secrets}
    end
  end

  defp extract_raw_test_payload(params, schema) do
    with {:ok, config_map} <- optional_map(params, "config"),
         {:ok, secrets_map} <- optional_map(params, "secrets") do
      secret_fields = SecretRefs.secret_ref_fields(schema)
      raw_config = stringify_keys(config_map || %{})
      explicit_secrets = stringify_keys(secrets_map || %{})

      with :ok <- NotificationsSupport.validate_secret_values(secret_fields, [raw_config, explicit_secrets]) do
        {inline_secrets, clean_config} = split_test_secrets(raw_config, secret_fields)

        secrets =
          inline_secrets
          |> Map.merge(explicit_secrets)
          |> expand_secret_field_keys(schema)

        {:ok, clean_config, secrets}
      end
    end
  end

  defp normalize_test_config(schema, config) do
    if map_size(schema) > 0 do
      ConfigSchema.normalize_params(schema, config)
    else
      config
    end
  end

  defp expand_secret_field_keys(resolved, schema) do
    secret_fields = SecretRefs.secret_ref_fields(schema)

    Enum.reduce(secret_fields, resolved, fn field, acc ->
      runtime_key = SecretRefs.runtime_field_name(field)

      case Map.get(acc, runtime_key) || Map.get(acc, field) do
        value when is_binary(value) and value != "" ->
          acc |> Map.put(field, value) |> Map.put(runtime_key, value)

        _other ->
          acc
      end
    end)
  end

  defp split_test_secrets(raw_config, secret_fields) do
    secrets =
      for field <- secret_fields,
          value = NotificationsSupport.blank_to_nil(Map.get(raw_config, field)),
          is_binary(value) and not SecretRefs.secret_ref?(value),
          into: %{} do
        {field, value}
      end

    clean_config = Map.drop(raw_config, Map.keys(secrets))

    {secrets, clean_config}
  end

  defp render_test_send(conn, provider, config, secrets) do
    opts = Application.get_env(:serviceradar_web_ng, :notification_test_send_opts, [])

    case TestSend.run(provider, config, secrets, opts) do
      {:ok, outcome} ->
        json(conn, %{data: serialize_test_outcome(outcome)})

      {:error, %{headline: "Outbound URL refused"} = outcome} ->
        NotificationsSupport.unprocessable(
          conn,
          "outbound_url_refused",
          outcome.detail || outcome.headline,
          %{data: serialize_test_outcome(outcome)}
        )

      {:error, %{headline: headline} = outcome} when headline in @pre_dispatch_headlines ->
        NotificationsSupport.unprocessable(
          conn,
          "invalid_configuration",
          outcome.detail || headline,
          %{data: serialize_test_outcome(outcome)}
        )

      {:error, %{error_class: error_class} = outcome}
      when error_class in ["invalid_config", "invalid_configuration"] ->
        NotificationsSupport.unprocessable(
          conn,
          "invalid_configuration",
          outcome.detail || outcome.headline,
          %{data: serialize_test_outcome(outcome)}
        )

      {:error, outcome} ->
        json(conn, %{data: serialize_test_outcome(outcome)})
    end
  end

  defp serialize_test_outcome(outcome) do
    %{
      status: outcome.status,
      headline: outcome.headline,
      detail: outcome.detail,
      error_class: outcome.error_class,
      summary: Map.new(outcome.summary || []),
      redaction_policy: TestSend.redaction_policy()
    }
  end

  # --- shared helpers --------------------------------------------------------

  defp optional_map(params, key) do
    case Map.fetch(params, key) do
      :error ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, value} when is_map(value) and not is_struct(value) ->
        {:ok, value}

      {:ok, _other} ->
        {:error, :invalid_request, "#{key} must be a JSON object"}
    end
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), value} end)
  end

  defp put_present(map, params, key, attr, transform) do
    if Map.has_key?(params, key) do
      Map.put(map, attr, transform.(params[key]))
    else
      map
    end
  end

  defp put_non_nil(map, _attr, nil), do: map
  defp put_non_nil(map, attr, value), do: Map.put(map, attr, value)
end

defmodule ServiceRadarWebNGWeb.Api.NotificationChannelController do
  @moduledoc """
  Authenticated HTTP/JSON API for notification channels and test-send.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Notifications.NotificationChannel
  alias ServiceRadar.Notifications.NotificationProvider
  alias ServiceRadar.Notifications.Transports.ChannelCredentials
  alias ServiceRadar.Plugins.ConfigSchema
  alias ServiceRadar.Plugins.SecretRefs
  alias ServiceRadarWebNG.ConfigurationRequest
  alias ServiceRadarWebNGWeb.Api.NotificationsSupport
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Contracts
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.TestSend

  require Ash.Query

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @channel_limit 200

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
         {:ok, channels} <- list_channels(scope, enabled, provider_id, execution_route) do
      index = channel_index(channels)
      json(conn, %{data: Enum.map(channels, &NotificationsSupport.channel_to_json(&1, index))})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      other -> other
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.channels_view()),
         {:ok, channel} <-
           NotificationsSupport.fetch_by_id(NotificationChannel, id, scope, load: [:provider]) do
      index = channel_index_for_channel(scope, channel)

      conn
      |> ConfigurationRequest.put_etag(channel)
      |> json(%{data: NotificationsSupport.channel_to_json(channel, index)})
    end
  end

  def create(conn, params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.channels_manage()),
         {:ok, provider} <- resolve_provider_for_create(params),
         {:ok, attrs} <- build_create_attrs(params, provider),
         {:ok, channel} <-
           NotificationChannel
           |> Ash.Changeset.for_create(:create, attrs, scope: scope)
           |> Ash.create(scope: scope),
         {:ok, loaded} <- Ash.load(channel, [:provider], scope: scope) do
      index = channel_index_for_channel(scope, loaded)

      conn
      |> put_status(:created)
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.channel_to_json(loaded, index)})
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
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
           channel
           |> Ash.Changeset.for_update(:update, attrs, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.update(scope: scope)
           |> ConfigurationRequest.normalize_result(),
         {:ok, loaded} <- Ash.load(updated, [:provider], scope: scope) do
      index = channel_index_for_channel(scope, loaded)

      conn
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.channel_to_json(loaded, index)})
    else
      {:error, :invalid_request, message} ->
        NotificationsSupport.invalid_request(conn, message)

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
         {:ok, provider} <- resolve_provider_for_create(params),
         {:ok, config, secrets} <- build_unsaved_test_payload(params, provider) do
      render_test_send(conn, provider, config, secrets)
    else
      {:error, :invalid_request, message} -> NotificationsSupport.invalid_request(conn, message)
      {:error, :provider_not_found} -> {:error, :not_found}
      other -> other
    end
  end

  def test_send(conn, %{"id" => id} = params) do
    with {:ok, scope} <- NotificationsSupport.authorize(conn, Access.test_send()),
         {:ok, channel} <-
           NotificationsSupport.fetch_by_id(NotificationChannel, id, scope, load: [:provider]),
         {:ok, config, secrets} <- build_saved_test_payload(channel, params) do
      render_test_send(conn, channel.provider, config, secrets)
    else
      {:error, :invalid_request, message} ->
        NotificationsSupport.invalid_request(conn, message)

      {:error, :secret_unavailable, message} ->
        NotificationsSupport.unprocessable(conn, "secret_unavailable", message)

      other ->
        other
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
    |> Ash.Query.limit(@channel_limit)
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
         {:ok, updated} <-
           channel
           |> Ash.Changeset.for_update(action, %{}, scope: scope)
           |> ConfigurationRequest.constrain(mutation_opts)
           |> Ash.update(scope: scope)
           |> ConfigurationRequest.normalize_result(),
         {:ok, loaded} <- Ash.load(updated, [:provider], scope: scope) do
      index = channel_index_for_channel(scope, loaded)

      conn
      |> ConfigurationRequest.put_etag(loaded)
      |> json(%{data: NotificationsSupport.channel_to_json(loaded, index)})
    end
  end

  defp destroy_channel(channel, scope, mutation_opts) do
    channel
    |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope)
    |> ConfigurationRequest.constrain(mutation_opts)
    |> Ash.destroy(scope: scope)
    |> ConfigurationRequest.normalize_result()
  end

  # --- provider resolution & attribute normalization -------------------------

  defp resolve_provider_for_create(params) do
    actor = SystemActor.system(:notification_channel_api)

    cond do
      is_binary(params["provider_id"]) and String.trim(params["provider_id"]) != "" ->
        fetch_provider_by_id(params["provider_id"], actor)

      is_binary(params["provider_key"]) and String.trim(params["provider_key"]) != "" ->
        fetch_provider_by_key(params["provider_key"], actor)

      true ->
        {:error, :invalid_request, "provider_id or provider_key is required"}
    end
  end

  defp fetch_provider_by_id(raw_id, actor) do
    with {:ok, id} <- NotificationsSupport.parse_required_uuid(raw_id, "provider_id") do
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

  defp fetch_provider_by_key(raw_key, actor) do
    key = String.trim(raw_key)

    case NotificationProvider
         |> Ash.Query.for_read(:by_provider_key, %{provider_key: key}, actor: actor)
         |> Ash.read_one(actor: actor) do
      {:ok, nil} -> {:error, :provider_not_found}
      {:ok, provider} -> {:ok, provider}
      {:error, error} -> {:error, error}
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
         {:ok, metadata_map} <- optional_map(params, "metadata") do
      {config, secret_refs} =
        split_channel_config(provider, config_map, secret_refs_map, secrets_map)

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
    select_keys = Enum.map(secret_fields, &SecretRefs.credential_select_key/1)
    secret_keys = secret_fields ++ select_keys

    raw_config = stringify_keys(config_map || %{})
    {inline_secrets, remaining_config} = Map.split(raw_config, secret_keys)

    merged_refs =
      %{}
      |> Map.merge(inline_secrets)
      |> Map.merge(stringify_keys(secret_refs_map || %{}))
      |> Map.merge(stringify_keys(secrets_map || %{}))

    normalized_config =
      if is_map(config_map) and map_size(schema) > 0 do
        ConfigSchema.normalize_params(schema, remaining_config)
      else
        remaining_config
      end

    {normalized_config, merged_refs}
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

    with {:ok, clean_config, secrets} <- extract_raw_test_payload(params, schema) do
      {:ok, normalize_test_config(schema, clean_config), secrets}
    end
  end

  defp build_saved_test_payload(channel, params) do
    provider = channel.provider
    schema = Contracts.config_schema(provider)

    with {:ok, resolved_stored} <- resolve_saved_secrets(channel, provider, schema),
         {:ok, override_config, override_secrets} <- extract_raw_test_payload(params, schema) do
      base_config = stringify_keys(channel.config || %{})

      merged_config =
        if Map.has_key?(params, "config"),
          do: Map.merge(base_config, override_config),
          else: base_config

      secrets =
        resolved_stored
        |> expand_secret_field_keys(schema)
        |> Map.merge(override_secrets)

      {:ok, normalize_test_config(schema, merged_config), secrets}
    end
  end

  defp extract_raw_test_payload(params, schema) do
    with {:ok, config_map} <- optional_map(params, "config"),
         {:ok, secrets_map} <- optional_map(params, "secrets") do
      secret_fields = SecretRefs.secret_ref_fields(schema)
      raw_config = stringify_keys(config_map || %{})
      explicit_secrets = stringify_keys(secrets_map || %{})

      {inline_secrets, clean_config} = split_test_secrets(raw_config, secret_fields)

      secrets =
        inline_secrets
        |> Map.merge(explicit_secrets)
        |> expand_secret_field_keys(schema)

      {:ok, clean_config, secrets}
    end
  end

  defp normalize_test_config(schema, config) do
    if map_size(schema) > 0 do
      ConfigSchema.normalize_params(schema, config)
    else
      config
    end
  end

  defp resolve_saved_secrets(channel, provider, schema) do
    opts = [
      broker_opts: ChannelCredentials.broker_opts(channel.id),
      grant_issuer: &ChannelCredentials.issue_grant(&1, channel.id, to_string(provider.provider_key))
    ]

    case SecretRefs.resolve_runtime_params(schema, channel.secret_refs || %{}, opts) do
      {:ok, resolved} -> {:ok, resolved}
      {:error, errors} -> {:error, :secret_unavailable, Enum.join(errors, "; ")}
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
    select_keys = Enum.map(secret_fields, &SecretRefs.credential_select_key/1)

    secrets =
      for field <- secret_fields,
          value = NotificationsSupport.blank_to_nil(Map.get(raw_config, field)),
          is_binary(value) and not SecretRefs.secret_ref?(value),
          into: %{} do
        {field, value}
      end

    clean_config =
      raw_config
      |> Map.drop(select_keys)
      |> Map.drop(Map.keys(secrets))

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

  defp channel_index(channels) do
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
  end

  defp channel_index_for_channel(_scope, %{fallback_channel_id: nil} = channel) do
    channel_index([channel])
  end

  defp channel_index_for_channel(scope, channel) do
    case NotificationsSupport.fetch_by_id(NotificationChannel, channel.fallback_channel_id, scope) do
      {:ok, fallback} -> channel_index([channel, fallback])
      _other -> channel_index([channel])
    end
  end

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

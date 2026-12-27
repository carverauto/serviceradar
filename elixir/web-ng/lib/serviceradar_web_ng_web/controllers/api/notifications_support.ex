defmodule ServiceRadarWebNGWeb.Api.NotificationsSupport do
  @moduledoc """
  Shared authorization, parameter parsing, and JSON serialization helpers for
  `/api/admin/notifications/*` controllers.
  """

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn, only: [put_status: 2]

  alias ServiceRadar.Identity.User
  alias ServiceRadar.Notifications.NotificationChannel
  alias ServiceRadar.Notifications.Transports.GenericWebhook
  alias ServiceRadar.Plugins.SecretRefs
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Contracts
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.EdgeRouteSafety
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation

  require Ash.Query

  @uuid_regex ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/

  @doc """
  Authenticates and authorizes the current request against `permission`.

  For persisted `%User{}` accounts, authority is reloaded from persistence via
  `RBAC.authorize_current/2` so revoked permissions take effect immediately.
  """
  @spec authorize(Plug.Conn.t(), String.t()) ::
          {:ok, Scope.t()} | {:error, :unauthorized | :forbidden}
  def authorize(conn, permission) when is_binary(permission) do
    case conn.assigns[:current_scope] do
      %Scope{user: %User{status: :active}} = scope ->
        case RBAC.authorize_current(scope, [permission]) do
          {:ok, refreshed_scope} -> {:ok, refreshed_scope}
          _denied -> {:error, :forbidden}
        end

      _other ->
        {:error, :unauthorized}
    end
  end

  @doc """
  Reads one record by UUID through Ash policies using `scope`.
  """
  @spec fetch_by_id(module(), term(), Scope.t(), keyword()) ::
          {:ok, struct()} | {:error, :not_found | term()}
  def fetch_by_id(resource, id, scope, opts \\ [])

  def fetch_by_id(resource, id, scope, opts) when is_binary(id) do
    case cast_uuid(id) do
      {:ok, uuid} ->
        query =
          resource
          |> Ash.Query.for_read(:read, %{}, scope: scope)
          |> Ash.Query.filter(id == ^uuid)
          |> Ash.Query.limit(1)
          |> maybe_load(Keyword.get(opts, :load))

        case Ash.read_one(query, scope: scope) do
          {:ok, nil} -> {:error, :not_found}
          {:ok, record} -> {:ok, record}
          {:error, error} -> {:error, error}
        end

      :error ->
        {:error, :not_found}
    end
  end

  def fetch_by_id(_resource, _id, _scope, _opts), do: {:error, :not_found}

  defp cast_uuid(value) do
    trimmed = String.trim(value)
    if Regex.match?(@uuid_regex, trimmed), do: Ecto.UUID.cast(trimmed), else: :error
  end

  defp maybe_load(query, nil), do: query
  defp maybe_load(query, []), do: query
  defp maybe_load(query, load), do: Ash.Query.load(query, load)

  @doc """
  Edge-route safety index for `channels` plus the fallback each one names,
  read by id so presentation filters and list limits never hide a fallback.
  """
  @spec channel_safety_index(Scope.t(), [struct()]) :: {:ok, map()} | {:error, term()}
  def channel_safety_index(scope, channels) when is_list(channels) do
    known = Map.new(channels, &{to_string(&1.id), channel_safety_entry(&1)})

    missing =
      channels
      |> Enum.map(& &1.fallback_channel_id)
      |> Enum.reject(&(is_nil(&1) or Map.has_key?(known, to_string(&1))))
      |> Enum.uniq()

    with {:ok, fallbacks} <- read_channels(scope, missing) do
      {:ok, Map.merge(known, Map.new(fallbacks, &{to_string(&1.id), channel_safety_entry(&1)}))}
    end
  end

  @doc "Reads the channels with the given ids through Ash policies, without a row limit."
  @spec read_channels(Scope.t(), [term()]) :: {:ok, [struct()]} | {:error, term()}
  def read_channels(_scope, []), do: {:ok, []}

  def read_channels(scope, ids) do
    NotificationChannel
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.load([:provider])
    |> Ash.read(scope: scope)
  end

  defp channel_safety_entry(channel) do
    %{
      id: channel.id,
      name: channel.name,
      enabled: channel.enabled,
      execution_route: channel.execution_route,
      partition_id: channel.partition_id,
      agent_uid: channel.agent_uid,
      fail_closed: channel.fail_closed,
      fallback_channel_id: channel.fallback_channel_id,
      provider_status: EdgeRouteSafety.provider_status(channel)
    }
  end

  @doc "Parses an optional UUID param."
  @spec parse_optional_uuid(term(), String.t()) ::
          {:ok, String.t() | nil} | {:error, :invalid_request, String.t()}
  def parse_optional_uuid(nil, _field), do: {:ok, nil}
  def parse_optional_uuid("", _field), do: {:ok, nil}

  def parse_optional_uuid(value, field) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed == "" do
      {:ok, nil}
    else
      case cast_uuid(trimmed) do
        {:ok, uuid} -> {:ok, uuid}
        :error -> {:error, :invalid_request, "#{field} must be a valid UUID"}
      end
    end
  end

  def parse_optional_uuid(_value, field), do: {:error, :invalid_request, "#{field} must be a valid UUID"}

  @doc "Parses a required UUID param."
  @spec parse_required_uuid(term(), String.t()) ::
          {:ok, String.t()} | {:error, :invalid_request, String.t()}
  def parse_required_uuid(value, field) do
    case parse_optional_uuid(value, field) do
      {:ok, nil} -> {:error, :invalid_request, "#{field} is required"}
      other -> other
    end
  end

  @doc "Parses an optional integer param."
  @spec parse_optional_integer(term(), String.t()) ::
          {:ok, integer() | nil} | {:error, :invalid_request, String.t()}
  def parse_optional_integer(nil, _field), do: {:ok, nil}
  def parse_optional_integer("", _field), do: {:ok, nil}
  def parse_optional_integer(value, _field) when is_integer(value), do: {:ok, value}

  def parse_optional_integer(value, field) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} -> {:ok, parsed}
      _other -> {:error, :invalid_request, "#{field} must be an integer"}
    end
  end

  def parse_optional_integer(_value, field), do: {:error, :invalid_request, "#{field} must be an integer"}

  @doc "Parses an optional boolean param."
  @spec parse_optional_boolean(term(), String.t()) ::
          {:ok, boolean() | nil} | {:error, :invalid_request, String.t()}
  def parse_optional_boolean(nil, _field), do: {:ok, nil}
  def parse_optional_boolean("", _field), do: {:ok, nil}
  def parse_optional_boolean(value, _field) when is_boolean(value), do: {:ok, value}
  def parse_optional_boolean("true", _field), do: {:ok, true}
  def parse_optional_boolean("false", _field), do: {:ok, false}

  def parse_optional_boolean(_value, field), do: {:error, :invalid_request, "#{field} must be a boolean"}

  @doc "Maps a string or atom through a closed allowlist map without creating atoms."
  @spec parse_optional_enum(term(), map(), String.t()) ::
          {:ok, atom() | nil} | {:error, :invalid_request, String.t()}
  def parse_optional_enum(nil, _allowed, _field), do: {:ok, nil}
  def parse_optional_enum("", _allowed, _field), do: {:ok, nil}

  def parse_optional_enum(value, allowed, field) when is_binary(value) and is_map(allowed) do
    case Map.fetch(allowed, String.trim(value)) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, :invalid_request, "invalid #{field}"}
    end
  end

  def parse_optional_enum(_value, _allowed, field), do: {:error, :invalid_request, "invalid #{field}"}

  @doc "Parses an optional ISO 8601 timestamp that carries a UTC offset."
  @spec parse_optional_datetime(term(), String.t()) ::
          {:ok, DateTime.t() | nil} | {:error, :invalid_request, String.t()}
  def parse_optional_datetime(nil, _field), do: {:ok, nil}
  def parse_optional_datetime("", _field), do: {:ok, nil}

  def parse_optional_datetime(value, field) when is_binary(value) do
    trimmed = String.trim(value)

    case DateTime.from_iso8601(trimmed) do
      {:ok, dt, _offset} -> {:ok, dt}
      {:error, _reason} -> {:error, :invalid_request, "#{field} must be an ISO 8601 timestamp with a UTC offset"}
    end
  end

  def parse_optional_datetime(_value, field), do: {:error, :invalid_request, "#{field} must be an ISO 8601 timestamp"}

  @doc "Normalizes blank strings to nil."
  @spec blank_to_nil(term()) :: term()
  def blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def blank_to_nil(value), do: value

  @doc "Normalizes DateTime and NaiveDateTime values to UTC DateTime for JSON encoding."
  @spec format_datetime(DateTime.t() | NaiveDateTime.t() | nil) :: DateTime.t() | nil
  def format_datetime(nil), do: nil
  def format_datetime(%DateTime{} = dt), do: dt
  def format_datetime(%NaiveDateTime{} = dt), do: DateTime.from_naive!(dt, "Etc/UTC")

  @doc "Renders an explicit bad-request JSON error."
  @spec invalid_request(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def invalid_request(conn, message) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "invalid_request", message: message})
  end

  @doc "Renders an explicit unprocessable-entity JSON error."
  @spec unprocessable(Plug.Conn.t(), String.t(), String.t(), map()) :: Plug.Conn.t()
  def unprocessable(conn, error, message, extra \\ %{}) do
    body = Map.merge(%{error: error, message: message}, extra)

    conn
    |> put_status(:unprocessable_entity)
    |> json(body)
  end

  @doc "Serializes a `NotificationChannel` without ever leaking `_secret_material`."
  @spec channel_to_json(struct(), map()) :: map()
  def channel_to_json(channel, channel_index \\ %{}) do
    provider = loaded(Map.get(channel, :provider))
    public_refs = declared_public_refs(channel.secret_refs, provider)

    base = %{
      id: channel.id,
      name: channel.name,
      description: channel.description,
      provider_id: channel.provider_id,
      enabled: channel.enabled,
      config: redact_credential_headers(channel.config || %{}),
      secret_refs: public_refs,
      configured_secret_fields: public_refs |> Map.keys() |> Enum.sort(),
      execution_route: channel.execution_route,
      agent_uid: channel.agent_uid,
      partition_id: channel.partition_id,
      fallback_channel_id: channel.fallback_channel_id,
      fail_closed: channel.fail_closed,
      rate_limit_per_minute: channel.rate_limit_per_minute,
      max_attempts: channel.max_attempts,
      health: channel.health,
      last_success_at: format_datetime(channel.last_success_at),
      last_failure_at: format_datetime(channel.last_failure_at),
      last_error: channel.last_error,
      metadata: channel.metadata || %{},
      advisory: EdgeRouteSafety.channel_advisory(channel, channel_index),
      inserted_at: format_datetime(channel.inserted_at),
      updated_at: format_datetime(channel.updated_at)
    }

    maybe_put_assoc(base, :provider, provider, fn provider ->
      %{
        id: provider.id,
        provider_key: provider.provider_key,
        provider_type: provider.provider_type,
        display_name: provider.display_name,
        status: provider.status
      }
    end)
  end

  @doc """
  Refuses a channel `config` whose `headers` name a credential header; such
  values belong in `secret_refs`, because `config` is not a sensitive column.
  """
  @spec reject_credential_headers(map()) :: :ok | {:error, :invalid_request, String.t()}
  def reject_credential_headers(config) do
    case config |> config_headers() |> Map.keys() |> Enum.find(&GenericWebhook.credential_header?/1) do
      nil ->
        :ok

      name ->
        {:error, :invalid_request,
         "config.headers.#{name} carries a credential; use auth_mode with a secret reference instead"}
    end
  end

  defp redact_credential_headers(config) do
    case Map.get(config, "headers") do
      headers when is_map(headers) ->
        Map.put(
          config,
          "headers",
          Map.reject(config_headers(config), fn {name, _} -> GenericWebhook.credential_header?(name) end)
        )

      _other ->
        config
    end
  end

  defp config_headers(config) do
    case Map.get(config, "headers") do
      headers when is_map(headers) -> Map.new(headers, fn {name, value} -> {to_string(name), value} end)
      _other -> %{}
    end
  end

  @doc """
  Refuses config values whose JSON type cannot satisfy the provider schema's
  declared property type, and keys an `additionalProperties: false` object does
  not declare, before form-style normalization coerces or drops them.
  """
  @spec validate_config_shapes(map(), map()) :: :ok | {:error, :invalid_request, String.t()}
  def validate_config_shapes(schema, config) when is_map(schema) and is_map(config) do
    case shape_errors(schema, config, "config") do
      [] -> :ok
      [{:type, path} | _rest] -> {:error, :invalid_request, "#{path} has the wrong JSON type for the provider schema"}
      [{:undeclared, path} | _rest] -> {:error, :invalid_request, "#{path} is not a property of the provider schema"}
    end
  end

  defp shape_errors(%{"type" => type} = schema, value, path) when is_binary(type) do
    if json_type?(type, value), do: nested_shape_errors(schema, value, path), else: [{:type, path}]
  end

  defp shape_errors(schema, value, path), do: nested_shape_errors(schema, value, path)

  defp nested_shape_errors(%{"items" => items}, value, path) when is_map(items) and is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, index} -> shape_errors(items, item, "#{path}[#{index}]") end)
  end

  defp nested_shape_errors(schema, value, path) when is_map(value) do
    properties =
      case Map.get(schema, "properties") do
        properties when is_map(properties) -> properties
        _other -> %{}
      end

    undeclared =
      if Map.get(schema, "additionalProperties") == false,
        do:
          for(key <- Map.keys(value), not Map.has_key?(properties, to_string(key)), do: {:undeclared, "#{path}.#{key}"}),
        else: []

    undeclared ++
      Enum.flat_map(properties, fn {key, property} ->
        case Map.fetch(value, key) do
          {:ok, nil} -> []
          {:ok, child} when is_map(property) -> shape_errors(property, child, "#{path}.#{key}")
          _other -> []
        end
      end)
  end

  defp nested_shape_errors(_schema, _value, _path), do: []

  defp json_type?("string", value), do: is_binary(value)
  defp json_type?("integer", value), do: is_integer(value)
  defp json_type?("number", value), do: is_number(value)
  defp json_type?("boolean", value), do: is_boolean(value)
  defp json_type?("array", value), do: is_list(value)
  defp json_type?("object", value), do: is_map(value)
  defp json_type?(_type, _value), do: true

  defp declared_public_refs(secret_refs, nil) when is_map(secret_refs), do: %{}

  defp declared_public_refs(secret_refs, provider) when is_map(secret_refs) do
    secret_fields = provider |> Contracts.config_schema() |> SecretRefs.secret_ref_fields()

    secret_refs
    |> SecretRefs.public_params()
    |> Map.take(secret_fields)
  end

  defp declared_public_refs(_secret_refs, _provider), do: %{}

  @doc """
  Checks the credential values a request supplies for `secret_fields` across
  `maps`. Each must be a string or null; anything else would otherwise be read
  as absent and silently keep the stored credential. LiveView credential
  selector keys are not part of the JSON API.
  """
  @spec validate_secret_values([String.t()], [map()]) :: :ok | {:error, :invalid_request, String.t()}
  def validate_secret_values(secret_fields, maps) when is_list(maps) do
    Enum.find_value(maps, :ok, fn map ->
      Enum.find_value(map, fn {key, value} ->
        key = to_string(key)

        cond do
          String.ends_with?(key, "__credential") ->
            {:error, :invalid_request, "#{key} is not accepted; use secret_refs or secrets"}

          key in secret_fields and not (is_binary(value) or is_nil(value)) ->
            {:error, :invalid_request, "#{key} must be a string secret value or reference"}

          true ->
            nil
        end
      end)
    end)
  end

  @doc """
  Refuses a credential field submitted inside `config`: credentials are accepted
  only through the `secrets` and `secret_refs` maps.
  """
  @spec reject_config_credentials([String.t()], map()) :: :ok | {:error, :invalid_request, String.t()}
  def reject_config_credentials(secret_fields, config) when is_map(config) do
    case Enum.find(secret_fields, &Map.has_key?(config, &1)) do
      nil -> :ok
      field -> {:error, :invalid_request, "config.#{field} is a credential; send it in secrets or secret_refs"}
    end
  end

  @doc """
  Serializes a `NotificationProvider`. The stored definition is included only
  when `include_definition?` is true, because reading it requires
  notifications.providers.manage.
  """
  @spec provider_to_json(struct(), boolean()) :: map()
  def provider_to_json(provider, include_definition? \\ true) do
    json = %{
      id: provider.id,
      provider_key: provider.provider_key,
      provider_type: provider.provider_type,
      display_name: provider.display_name,
      description: provider.description,
      icon: provider.icon,
      config_schema: provider.config_schema || %{},
      capabilities: provider.capabilities || [],
      supported_routes: provider.supported_routes || [],
      payload_formats: provider.payload_formats || [],
      definition: provider.definition,
      definition_version: provider.definition_version,
      plugin_package_id: provider.plugin_package_id,
      action_key: provider.action_key,
      implementation_module: provider.implementation_module,
      source: provider.source,
      status: provider.status,
      default_max_attempts: provider.default_max_attempts,
      managed: provider.managed,
      template_version: provider.template_version,
      metadata: provider.metadata || %{},
      inserted_at: format_datetime(provider.inserted_at),
      updated_at: format_datetime(provider.updated_at)
    }

    if include_definition?, do: json, else: Map.delete(json, :definition)
  end

  @doc "Serializes a `NotificationRoute`."
  @spec route_to_json(struct()) :: map()
  def route_to_json(route) do
    base = %{
      id: route.id,
      name: route.name,
      description: route.description,
      enabled: route.enabled,
      priority: route.priority,
      match_expression: route.match_expression || %{},
      escalation_policy_id: route.escalation_policy_id,
      schedule_id: route.schedule_id,
      dedupe_key_template: route.dedupe_key_template,
      throttle_seconds: route.throttle_seconds,
      group_wait_seconds: route.group_wait_seconds,
      group_interval_seconds: route.group_interval_seconds,
      continue: route.continue,
      inserted_at: format_datetime(route.inserted_at),
      updated_at: format_datetime(route.updated_at)
    }

    base
    |> maybe_put_assoc(:escalation_policy, Map.get(route, :escalation_policy), fn policy ->
      %{id: policy.id, name: policy.name, enabled: policy.enabled}
    end)
    |> maybe_put_assoc(:schedule, Map.get(route, :schedule), fn schedule ->
      %{id: schedule.id, name: schedule.name, enabled: schedule.enabled, timezone: schedule.timezone}
    end)
  end

  @doc "Serializes a `NotificationEscalationPolicy` with loaded steps and channel links."
  @spec policy_to_json(struct(), map()) :: map()
  def policy_to_json(policy, channel_index \\ %{}) do
    steps = policy |> loaded_list(:steps) |> Enum.sort_by(& &1.step_number)

    channel_sets =
      Enum.map(steps, fn step ->
        step
        |> loaded_list(:step_channels)
        |> Enum.map(&to_string(&1.channel_id))
      end)

    %{
      id: policy.id,
      name: policy.name,
      description: policy.description,
      enabled: policy.enabled,
      repeat_count: policy.repeat_count,
      repeat_interval_seconds: policy.repeat_interval_seconds,
      resolve_notifies: policy.resolve_notifies,
      steps: Enum.map(steps, &step_to_json/1),
      edge_route_safety: EdgeRouteSafety.evaluate(channel_sets, channel_index),
      inserted_at: format_datetime(policy.inserted_at),
      updated_at: format_datetime(policy.updated_at)
    }
  end

  @doc "Serializes a `NotificationEscalationStep`."
  @spec step_to_json(struct()) :: map()
  def step_to_json(step) do
    step_channels = loaded_list(step, :step_channels)

    %{
      id: step.id,
      policy_id: step.policy_id,
      step_number: step.step_number,
      delay_seconds: step.delay_seconds,
      condition: step.condition,
      channel_ids: Enum.map(step_channels, & &1.channel_id),
      step_channels: Enum.map(step_channels, &step_channel_to_json/1),
      inserted_at: format_datetime(step.inserted_at),
      updated_at: format_datetime(step.updated_at)
    }
  end

  @doc "Serializes a `NotificationEscalationStepChannel`."
  @spec step_channel_to_json(struct()) :: map()
  def step_channel_to_json(link) do
    base = %{
      id: link.id,
      step_id: link.step_id,
      channel_id: link.channel_id,
      inserted_at: format_datetime(link.inserted_at),
      updated_at: format_datetime(link.updated_at)
    }

    maybe_put_assoc(base, :channel, Map.get(link, :channel), fn channel ->
      %{id: channel.id, name: channel.name, enabled: channel.enabled}
    end)
  end

  @doc "Serializes a `NotificationSilence`."
  @spec silence_to_json(struct()) :: map()
  def silence_to_json(silence) do
    %{
      id: silence.id,
      name: silence.name,
      comment: silence.comment,
      matchers: silence.matchers || %{},
      starts_at: format_datetime(silence.starts_at),
      ends_at: format_datetime(silence.ends_at),
      state: silence.state,
      created_by_user_id: silence.created_by_user_id,
      created_by: silence.created_by,
      inserted_at: format_datetime(silence.inserted_at),
      updated_at: format_datetime(silence.updated_at)
    }
  end

  @doc "Serializes a `NotificationDelivery` (never exposing raw wire payloads)."
  @spec delivery_to_json(struct()) :: map()
  def delivery_to_json(delivery) do
    %{
      id: delivery.id,
      alert_id: delivery.alert_id,
      alert_snapshot: delivery.alert_snapshot || %{},
      route_id: delivery.route_id,
      policy_id: delivery.policy_id,
      step_number: delivery.step_number,
      channel_id: delivery.channel_id,
      originating_delivery_id: delivery.originating_delivery_id,
      dedupe_key: delivery.dedupe_key,
      state: delivery.state,
      suppression_reason: delivery.suppression_reason,
      suppressing_silence_id: Presentation.suppressing_silence_id(delivery.result_summary),
      occurrence_count: delivery.occurrence_count,
      last_evaluated_at: format_datetime(delivery.last_evaluated_at),
      attempt_count: delivery.attempt_count,
      max_attempts: delivery.max_attempts,
      next_attempt_at: format_datetime(delivery.next_attempt_at),
      external_correlation_id: delivery.external_correlation_id,
      error_class: delivery.error_class,
      error_message: delivery.error_message,
      result_summary: delivery.result_summary || %{},
      rendered_payload_digest: delivery.rendered_payload_digest,
      payload_format: delivery.payload_format,
      provider_version: delivery.provider_version,
      is_test: delivery.is_test,
      execution_route: delivery.execution_route,
      lifecycle_reason: delivery.lifecycle_reason,
      agent_uid: delivery.agent_uid,
      command_id: delivery.command_id,
      queued_at: format_datetime(delivery.queued_at),
      started_at: format_datetime(delivery.started_at),
      finished_at: format_datetime(delivery.finished_at),
      inserted_at: format_datetime(delivery.inserted_at),
      updated_at: format_datetime(delivery.updated_at)
    }
  end

  @doc """
  Serializes a `NotificationDeliveryMember` with the outcome of the grouped
  delivery it belongs to; members share one transport attempt.
  """
  @spec delivery_member_to_json(struct(), struct()) :: map()
  def delivery_member_to_json(member, delivery) do
    %{
      id: member.id,
      delivery_id: member.delivery_id,
      alert_id: member.alert_id,
      source_due_at: format_datetime(member.source_due_at),
      alert_snapshot: member.alert_snapshot || %{},
      outcome: %{
        state: delivery.state,
        suppression_reason: delivery.suppression_reason,
        error_class: delivery.error_class,
        error_message: delivery.error_message,
        attempt_count: delivery.attempt_count,
        finished_at: format_datetime(delivery.finished_at)
      },
      inserted_at: format_datetime(member.inserted_at),
      updated_at: format_datetime(member.updated_at)
    }
  end

  defp maybe_put_assoc(map, key, assoc, mapper) do
    case loaded(assoc) do
      nil -> map
      record -> Map.put(map, key, mapper.(record))
    end
  end

  defp loaded(%Ash.NotLoaded{}), do: nil
  defp loaded(%_{} = record), do: record
  defp loaded(_other), do: nil

  @doc "A loaded list association, or `[]` when it is absent or not loaded."
  @spec loaded_list(map(), atom()) :: list()
  def loaded_list(record, key) do
    case Map.get(record, key) do
      list when is_list(list) -> list
      _other -> []
    end
  end
end

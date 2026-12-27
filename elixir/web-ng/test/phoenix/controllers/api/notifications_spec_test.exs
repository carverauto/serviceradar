defmodule ServiceRadarWebNGWeb.Api.NotificationsSpecTest do
  use ExUnit.Case, async: true

  import Plug.Conn

  alias ServiceRadar.Identity.User
  alias ServiceRadar.Notifications.NotificationDelivery
  alias ServiceRadar.Notifications.ProviderSeeder
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.NotificationsSupport
  alias ServiceRadarWebNGWeb.OpenAPI.AdminSpec
  alias ServiceRadarWebNGWeb.OpenAPI.NotificationsSpec
  alias ServiceRadarWebNGWeb.Router
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.TestSend

  @moduletag :db_free

  test "AdminSpec documents every /api/admin/notifications router path and method" do
    spec = AdminSpec.document()
    paths = spec["paths"]

    router_pairs =
      Router.__routes__()
      |> Enum.filter(&String.starts_with?(&1.path, "/api/admin/notifications"))
      |> MapSet.new(fn route ->
        openapi_path =
          Regex.replace(~r/:([a-z_]+)/, route.path, "{\\1}")

        {openapi_path, Atom.to_string(route.verb)}
      end)

    spec_pairs =
      NotificationsSpec.paths()
      |> Enum.flat_map(fn {path, methods} ->
        Enum.map(Map.keys(methods), &{path, &1})
      end)
      |> MapSet.new()

    assert MapSet.difference(router_pairs, spec_pairs) == MapSet.new()
    assert MapSet.difference(spec_pairs, router_pairs) == MapSet.new()

    for {path, method} <- spec_pairs do
      operation = get_in(paths, [path, method])
      assert operation["security"] == [%{"bearerAuth" => []}, %{"apiKeyAuth" => []}]
    end
  end

  test "every local reference emitted for notifications operations resolves in the AdminSpec document" do
    spec = AdminSpec.document()

    notification_paths =
      Map.filter(spec["paths"], fn {path, _ops} -> String.starts_with?(path, "/api/admin/notifications") end)

    assert map_size(notification_paths) > 0

    unresolved =
      notification_paths
      |> resolve_refs_transitively(spec, MapSet.new())
      |> Enum.reject(&resolves?(spec, &1))

    assert unresolved == []
  end

  test "NotificationsSupport.authorize refuses callers that are not active persisted users" do
    unauth_conn = Plug.Test.conn(:get, "/api/admin/notifications/channels")
    assert {:error, :unauthorized} = NotificationsSupport.authorize(unauth_conn, Access.channels_view())

    inactive_scope = %Scope{
      user: %User{id: Ecto.UUID.generate(), status: :inactive, role: :admin},
      permissions: MapSet.new([Access.channels_view()])
    }

    inactive_conn = assign(unauth_conn, :current_scope, inactive_scope)
    assert {:error, :unauthorized} = NotificationsSupport.authorize(inactive_conn, Access.channels_view())

    cached_scope = %Scope{
      user: %{id: Ecto.UUID.generate(), email: "viewer@example.com"},
      permissions: MapSet.new([Access.channels_view()])
    }

    cached_conn = assign(unauth_conn, :current_scope, cached_scope)
    assert {:error, :unauthorized} = NotificationsSupport.authorize(cached_conn, Access.channels_view())
  end

  test "TestSend enforces SSRF policy and scrubs secrets for declarative providers without DB" do
    provider = declarative_provider()

    ssrf_result =
      TestSend.run(
        provider,
        %{"target_url" => "https://127.0.0.1/notify"},
        %{"api_token" => "top-secret-token"},
        url_policy: [allow_http?: false]
      )

    assert {:error, %{status: :error, headline: "Outbound URL refused", detail: detail}} = ssrf_result
    assert detail =~ "request.url:"
    refute detail =~ "top-secret-token"

    keyed = put_in(provider, [:definition, "request", "url"], "https://127.0.0.1/{{ provider.key }}")

    assert {:error, %{headline: "Outbound URL refused"}} =
             TestSend.run(keyed, %{"target_url" => "https://hooks.example.com/notify"}, %{"api_token" => "t"},
               url_policy: [allow_http?: false]
             )
  end

  test "NotificationsSpec schemas reflect controller payloads accurately" do
    schemas = NotificationsSpec.schemas()

    for name <- ["NotificationChannelCreate", "NotificationChannelUpdate"] do
      refute Map.has_key?(schemas[name]["properties"], "enabled")
      refute Map.has_key?(schemas[name]["properties"], "provider_key")
      assert Map.has_key?(schemas[name]["properties"], "secrets")
    end

    assert schemas["NotificationChannelCreate"]["required"] == ["name", "provider_id"]
    refute Map.has_key?(schemas["NotificationChannelUpdate"]["properties"], "provider_id")
    refute Map.has_key?(schemas["NotificationChannelUpdate"], "required")
    assert schemas["NotificationChannelTestSend"]["required"] == ["provider_id"]
    assert schemas["NotificationSilenceCreate"]["required"] == ["comment", "ends_at"]
    assert schemas["NotificationRouteCreate"]["required"] == ["name", "escalation_policy_id"]
    assert schemas["NotificationEscalationPolicyCreate"]["required"] == ["name"]
    assert schemas["NotificationSilence"]["properties"]["name"]["nullable"]
    assert schemas["NotificationChannel"]["properties"]["rate_limit_per_minute"]["nullable"]
    assert schemas["NotificationEscalationPolicy"]["properties"]["edge_route_safety"]["nullable"]
    assert Map.has_key?(schemas["NotificationChannelTestSendResult"]["properties"], "redaction_policy")
    assert Map.has_key?(schemas["NotificationProviderVersionsResponse"]["properties"], "versions")
    assert Map.has_key?(schemas["NotificationRoute"]["properties"], "continue")
    assert Map.has_key?(schemas["NotificationEscalationPolicy"]["properties"], "repeat_count")
  end

  test "no notifications schema places keywords beside a $ref, which OpenAPI 3.0 ignores" do
    assert [] == ref_siblings(NotificationsSpec.schemas(), [])
  end

  test "a delivery without a failover predecessor validates against the emitted detail schema" do
    spec = OpenApiSpex.OpenApi.Decode.decode(AdminSpec.document())
    schema = Map.fetch!(spec.components.schemas, "NotificationDeliveryDetail")

    delivery = %NotificationDelivery{
      id: Ecto.UUID.generate(),
      state: :sent,
      occurrence_count: 1,
      attempt_count: 1,
      is_test: false
    }

    detail =
      %{
        data: NotificationsSupport.delivery_to_json(delivery),
        failover_chain: %{origin: nil, successors: []},
        members: []
      }
      |> Jason.encode!()
      |> Jason.decode!()

    assert {:ok, cast} = OpenApiSpex.cast_value(detail, schema, spec)
    assert get_in(cast, [:failover_chain, :origin]) == nil

    with_origin = put_in(detail, ["failover_chain", "origin"], detail["data"])
    assert {:ok, _cast} = OpenApiSpex.cast_value(with_origin, schema, spec)

    mistyped = put_in(detail, ["failover_chain", "origin"], "not-a-delivery")
    assert {:error, _errors} = OpenApiSpex.cast_value(mistyped, schema, spec)
  end

  test "channel config values must carry the JSON type their provider schema declares" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "to" => %{"type" => "array", "items" => %{"type" => "string"}},
        "bcc" => %{"type" => "array", "items" => %{"type" => "string"}},
        "port" => %{"type" => "integer"},
        "ratio" => %{"type" => "number"},
        "include_payload" => %{"type" => "boolean"},
        "headers" => %{"type" => "object", "properties" => %{"X-Team" => %{"type" => "string"}}}
      }
    }

    valid = %{
      "to" => ["oncall@example.com"],
      "bcc" => nil,
      "port" => 8443,
      "ratio" => 0.5,
      "include_payload" => true,
      "headers" => %{"X-Team" => "ops"}
    }

    assert :ok = NotificationsSupport.validate_config_shapes(schema, valid)

    for {path, config} <- [
          {"config.bcc", %{valid | "bcc" => %{"audit" => "audit@example.com"}}},
          {"config.to[1]", %{valid | "to" => ["oncall@example.com", ["nested"]]}},
          {"config.to[1]", %{valid | "to" => ["oncall@example.com", nil]}},
          {"config.port", %{valid | "port" => "8443"}},
          {"config.ratio", %{valid | "ratio" => "half"}},
          {"config.include_payload", %{valid | "include_payload" => "yes"}},
          {"config.headers", %{valid | "headers" => ["X-Team"]}},
          {"config.headers.X-Team", %{valid | "headers" => %{"X-Team" => 7}}}
        ] do
      assert {:error, :invalid_request, message} = NotificationsSupport.validate_config_shapes(schema, config)
      assert message =~ path
    end
  end

  test "config keys a closed provider schema does not declare are refused, not dropped" do
    schemas = Map.new(ProviderSeeder.default_providers(), &{&1.provider_key, &1.config_schema})

    assert :ok = NotificationsSupport.validate_config_shapes(schemas["email"], %{"to" => ["noc@example.com"]})

    assert {:error, :invalid_request, message} =
             NotificationsSupport.validate_config_shapes(schemas["email"], %{
               "to" => ["noc@example.com"],
               "relay" => "smtp.example.com"
             })

    assert message =~ "config.relay"

    assert :ok =
             NotificationsSupport.validate_config_shapes(schemas["webhook"], %{
               "url" => "https://hooks.example.com/notify",
               "headers" => %{"X-Team" => "ops"}
             })

    nested = %{
      "type" => "object",
      "properties" => %{
        "routing" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{"team" => %{"type" => "string"}}
        }
      }
    }

    assert :ok = NotificationsSupport.validate_config_shapes(nested, %{"routing" => %{"team" => "ops"}, "extra" => 1})

    assert {:error, :invalid_request, nested_message} =
             NotificationsSupport.validate_config_shapes(nested, %{"routing" => %{"team" => "ops", "teem" => "ops"}})

    assert nested_message =~ "config.routing.teem"

    closed = %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{"routing" => %{"type" => "object", "additionalProperties" => false}}
    }

    assert :ok = NotificationsSupport.validate_config_shapes(closed, %{"routing" => %{}})

    for {path, config} <- [
          {"config.extra", %{"extra" => 1}},
          {"config.routing.team", %{"routing" => %{"team" => "ops"}}}
        ] do
      assert {:error, :invalid_request, message} = NotificationsSupport.validate_config_shapes(closed, config)
      assert message =~ path
    end

    assert {:error, :invalid_request, bare_message} =
             NotificationsSupport.validate_config_shapes(%{"type" => "object", "additionalProperties" => false}, %{
               "extra" => 1
             })

    assert bare_message =~ "config.extra"
  end

  test "request timestamps must carry a UTC offset" do
    assert {:ok, %DateTime{}} = NotificationsSupport.parse_optional_datetime("2026-03-01T10:00:00Z", "starts_at")
    assert {:ok, %DateTime{}} = NotificationsSupport.parse_optional_datetime("2026-03-01T10:00:00+02:00", "starts_at")

    assert {:error, :invalid_request, message} =
             NotificationsSupport.parse_optional_datetime("2026-03-01T10:00:00", "starts_at")

    assert message =~ "starts_at"
  end

  defp ref_siblings(%{"$ref" => _} = map, path) when map_size(map) > 1, do: [Enum.reverse(path)]

  defp ref_siblings(map, path) when is_map(map),
    do: Enum.flat_map(map, fn {key, value} -> ref_siblings(value, [key | path]) end)

  defp ref_siblings(list, path) when is_list(list), do: Enum.flat_map(list, &ref_siblings(&1, path))
  defp ref_siblings(_other, _path), do: []

  defp resolve_refs_transitively(node, spec, seen) do
    node
    |> collect_refs()
    |> Enum.reduce(seen, fn ref, acc ->
      if MapSet.member?(acc, ref) do
        acc
      else
        acc = MapSet.put(acc, ref)

        case pointer_target(spec, ref) do
          {:ok, target} -> resolve_refs_transitively(target, spec, acc)
          :error -> acc
        end
      end
    end)
  end

  defp collect_refs(%{"$ref" => ref} = map) when is_binary(ref) do
    [ref | map |> Map.delete("$ref") |> collect_refs()]
  end

  defp collect_refs(map) when is_map(map), do: map |> Map.values() |> Enum.flat_map(&collect_refs/1)
  defp collect_refs(list) when is_list(list), do: Enum.flat_map(list, &collect_refs/1)
  defp collect_refs(_other), do: []

  defp resolves?(spec, ref), do: match?({:ok, _}, pointer_target(spec, ref))

  defp pointer_target(spec, "#/" <> pointer) do
    pointer
    |> String.split("/")
    |> Enum.reduce_while({:ok, spec}, fn segment, {:ok, node} ->
      case node do
        %{^segment => child} -> {:cont, {:ok, child}}
        _other -> {:halt, :error}
      end
    end)
  end

  defp pointer_target(_spec, _ref), do: :error

  test "UUID params accept only canonical textual UUIDs" do
    uuid = "0190c2d4-7b1e-7a3c-9f00-1234567890ab"

    assert {:ok, ^uuid} = NotificationsSupport.parse_optional_uuid(uuid, "alert_id")
    assert {:ok, ^uuid} = NotificationsSupport.parse_optional_uuid(" #{uuid} ", "alert_id")

    for value <- ["abcdefghijklmnop", "0190c2d47b1e7a3c9f001234567890ab", "not-a-uuid"] do
      assert {:error, :invalid_request, "alert_id must be a valid UUID"} =
               NotificationsSupport.parse_optional_uuid(value, "alert_id")
    end
  end

  test "secret values must be strings and LiveView credential selectors are refused" do
    assert :ok = NotificationsSupport.validate_secret_values(["token"], [%{"token" => "s3cret"}, %{"token" => nil}])
    assert :ok = NotificationsSupport.validate_secret_values(["token"], [%{"other" => %{"nested" => true}}])

    for bad <- [%{}, ["a"], 42, true] do
      assert {:error, :invalid_request, "token must be a string secret value or reference"} =
               NotificationsSupport.validate_secret_values(["token"], [%{}, %{"token" => bad}])
    end

    assert {:error, :invalid_request, message} =
             NotificationsSupport.validate_secret_values(["token"], [%{"token__credential" => "abc"}])

    assert message =~ "token__credential is not accepted"
  end

  test "saved destinations refuse private URLs in config, secrets, and rendered declarative requests" do
    assert {:error, "url: " <> _} = TestSend.validate_saved_destination(nil, %{"url" => "https://127.0.0.1/hook"}, %{})

    assert {:error, "url: " <> _} =
             TestSend.validate_saved_destination(nil, %{"url" => "http://hooks.example.com/hook"}, %{})

    assert {:error, "webhook_url: " <> _} =
             TestSend.validate_saved_destination(nil, %{}, %{"webhook_url" => "https://10.1.2.3/api/webhooks/1/x"})

    assert {:error, "request.url: " <> _} =
             TestSend.validate_saved_destination(
               declarative_provider(),
               %{"target_url" => "https://192.168.1.20/notify"},
               %{"api_token" => "synthetic-token"}
             )

    assert :ok = TestSend.validate_saved_destination(nil, %{"channel" => "#alerts"}, %{})

    assert {:error, "request.url: " <> missing} =
             TestSend.validate_saved_destination(declarative_provider(), %{}, %{"api_token" => "synthetic-token"})

    assert missing =~ "config.target_url"

    endpoint_provider =
      declarative_provider()
      |> put_in([:definition, "config_schema", "properties", "endpoint"], %{"type" => "string"})
      |> put_in([:definition, "config_schema", "properties", "callback"], %{"type" => "string", "format" => "uri"})
      |> put_in([:definition, "request", "url"], "https://hooks.example.com/{{ config.endpoint }}")

    assert :ok =
             TestSend.validate_saved_destination(endpoint_provider, %{"endpoint" => "oncall"}, %{
               "api_token" => "synthetic-token"
             })

    assert {:error, "request.url: " <> _} =
             TestSend.validate_saved_destination(
               put_in(endpoint_provider, [:definition, "request", "url"], "https://{{ config.endpoint }}/notify"),
               %{"endpoint" => "127.0.0.1"},
               %{"api_token" => "synthetic-token"}
             )

    assert {:error, "callback: " <> _} =
             TestSend.validate_saved_destination(
               endpoint_provider,
               %{"endpoint" => "oncall", "callback" => "https://10.1.2.3/cb"},
               %{}
             )

    token = %{"api_token" => "synthetic-token"}

    assert {:error, "request.url: " <> message} =
             TestSend.validate_saved_destination(endpoint_provider, %{"endpoint" => "on call"}, token)

    assert message =~ "whitespace"

    assert {:error, "request.url: " <> _} =
             TestSend.validate_saved_destination(endpoint_provider, %{"endpoint" => "on call"}, %{})

    assert {:error, "request.url: " <> omitted} = TestSend.validate_saved_destination(endpoint_provider, %{}, token)
    assert omitted =~ "config.endpoint"

    secret_url =
      put_in(endpoint_provider, [:definition, "request", "url"], "https://hooks.example.com/{{ secrets.api_token }}")

    assert :ok = TestSend.validate_saved_destination(secret_url, %{}, %{})

    for template <- [
          "https://hooks.example.com/{{ provider.key }}/{{ delivery.id }}",
          "https://hooks.example.com/{{ alert.status }}/{{ snapshot.id }}/{{ config.endpoint }}"
        ] do
      runtime_url = put_in(endpoint_provider, [:definition, "request", "url"], template)

      assert :ok = TestSend.validate_saved_destination(runtime_url, %{"endpoint" => "oncall"}, token)
      assert :ok = TestSend.validate_saved_destination(runtime_url, %{"endpoint" => "oncall"}, %{})
    end
  end

  test "an unsaved test send accepts a secret under its declared field name only" do
    provider =
      declarative_provider()
      |> put_in([:definition, "config_schema", "required"], ["target_url"])
      |> update_in([:definition, "config_schema", "properties"], fn properties ->
        properties
        |> Map.delete("api_token")
        |> Map.put("api_token_secret_ref", %{"type" => "string", "secretRef" => true, "credentialKind" => "api_token"})
      end)

    config = %{"target_url" => "https://127.0.0.1/notify"}
    opts = [url_policy: [allow_http?: false]]

    assert {:error, %{headline: "Outbound URL refused"}} =
             TestSend.run(provider, config, %{"api_token_secret_ref" => "synthetic-token"}, opts)

    assert {:error, %{headline: "Configuration is not valid"}} =
             TestSend.run(provider, config, %{"api_token" => "synthetic-token"}, opts)
  end

  test "saved channel configurations must satisfy their transport's rules" do
    webhook = native_provider("GenericWebhook")
    url = "https://hooks.example.com/structure"
    ref = "secretref:synthetic-credential"

    assert :ok = TestSend.validate_saved_configuration(webhook, %{"url" => url}, %{}, :control_plane)

    assert :ok =
             TestSend.validate_saved_configuration(
               webhook,
               %{"url" => url, "auth_mode" => "header", "auth_header_name" => "X-Signature"},
               %{"token" => ref},
               :control_plane
             )

    assert :ok =
             TestSend.validate_saved_configuration(
               webhook,
               %{"url" => url, "auth_mode" => "basic", "username" => "relay"},
               %{"password" => ref},
               :control_plane
             )

    for {config, refs, field} <- [
          {%{"auth_mode" => "header"}, %{"token" => ref}, "auth_header_name"},
          {%{"auth_mode" => "basic"}, %{"password" => ref}, "username"},
          {%{"auth_mode" => "bearer"}, %{}, "secret_refs.token"},
          {%{"auth_mode" => "header", "auth_header_name" => "X-Signature"}, %{}, "secret_refs.token"},
          {%{"auth_mode" => "basic", "username" => "relay"}, %{"token" => ref}, "secret_refs.password"},
          {%{"auth_mode" => "bearer"}, %{"token" => "plain-text-token"}, "secret_refs.token"},
          {%{"headers" => %{"X-Team" => "ops\nX-Evil: 1"}}, %{}, "headers.x-team"}
        ] do
      assert {:error, message} =
               TestSend.validate_saved_configuration(webhook, Map.put(config, "url", url), refs, :control_plane)

      assert message =~ field <> ":"
    end

    slack = native_provider("Slack")

    assert :ok =
             TestSend.validate_saved_configuration(
               slack,
               %{"mode" => "incoming_webhook"},
               %{"webhook_url" => ref},
               :control_plane
             )

    for {config, refs, route, field} <- [
          {%{"mode" => "incoming_webhook"}, %{}, :control_plane, "webhook_url"},
          {%{"mode" => "incoming_webhook"}, %{"webhook_url" => ref}, :edge_agent, "execution_route"},
          {%{"mode" => "bot_token", "channel" => "#noc"}, %{}, :control_plane, "bot_token"},
          {%{"mode" => "bot_token"}, %{"bot_token" => ref}, :control_plane, "channel"},
          {%{"mode" => "incoming_webhook", "interactive" => true}, %{"webhook_url" => ref}, :control_plane,
           "api_app_id"}
        ] do
      assert {:error, message} = TestSend.validate_saved_configuration(slack, config, refs, route)
      assert message =~ field <> ":"
    end

    email = native_provider("Email")

    assert :ok = TestSend.validate_saved_configuration(email, %{"to" => ["noc@example.com"]}, %{}, :control_plane)

    for {field, config} <- [
          {"to", %{"to" => ["not-an-address"]}},
          {"cc", %{"to" => ["noc@example.com"], "cc" => ["not-an-address"]}},
          {"bcc", %{"to" => ["noc@example.com"], "bcc" => ["not-an-address"]}},
          {"from", %{"to" => ["noc@example.com"], "from" => "not-an-address"}}
        ] do
      assert {:error, message} = TestSend.validate_saved_configuration(email, config, %{}, :control_plane)
      assert message =~ field <> ":"
    end

    declarative = declarative_provider()
    target = %{"target_url" => "https://hooks.example.com/notify"}
    token = %{"api_token" => ref}

    assert :ok = TestSend.validate_saved_configuration(declarative, target, token, :control_plane)

    for {config, refs, route, field} <- [
          {%{}, token, :control_plane, "target_url"},
          {Map.put(target, "url", url), token, :control_plane, "url"},
          {target, %{}, :control_plane, "secret_refs.api_token:"},
          {target, %{"api_token" => "plain-text-token"}, :control_plane, "secret_refs.api_token:"},
          {target, %{"api_token_secret_ref" => ref}, :control_plane, "secret_refs.api_token:"},
          {target, token, :edge_agent, "execution_route:"}
        ] do
      assert {:error, message} = TestSend.validate_saved_configuration(declarative, config, refs, route)
      assert message =~ field
    end

    upgraded =
      declarative
      |> put_in([:definition, "config_schema", "properties", "team"], %{"type" => "string"})
      |> put_in([:definition, "config_schema", "required"], ["target_url", "api_token", "team"])
      |> put_in([:definition, "request", "url"], "{{ config.target_url }}/{{ config.team }}")

    assert {:error, message} = TestSend.validate_saved_configuration(upgraded, target, token, :control_plane)
    assert message =~ "team"

    assert :ok =
             TestSend.validate_saved_configuration(upgraded, Map.put(target, "team", "sre"), token, :control_plane)

    runtime_url =
      put_in(
        declarative,
        [:definition, "request", "url"],
        "https://hooks.example.com/{{ provider.key }}/{{ delivery.id }}"
      )

    assert :ok = TestSend.validate_saved_configuration(runtime_url, target, token, :control_plane)
  end

  test "a saved declarative channel must supply every optional value its templates substitute" do
    ref = "secretref:synthetic:signing"

    optional =
      declarative_provider()
      |> put_in([:definition, "config_schema", "properties", "team"], %{"type" => "string"})
      |> put_in([:definition, "config_schema", "properties", "signing_key"], %{
        "type" => "string",
        "secretRef" => true,
        "credentialKind" => "api_token"
      })
      |> put_in([:definition, "request", "headers"], %{
        "x-api-token" => "{{ secrets.api_token }}",
        "x-signature" => "{{ secrets.signing_key }}"
      })
      |> put_in([:definition, "request", "body"], %{"team" => "{{ config.team }}"})

    target = %{"target_url" => "https://hooks.example.com/notify"}
    token = %{"api_token" => "secretref:synthetic:token"}

    assert {:error, message} = TestSend.validate_saved_configuration(optional, target, token, :control_plane)
    assert message =~ "{{ config.team }}"
    assert message =~ "{{ secrets.signing_key }}"

    assert :ok =
             TestSend.validate_saved_configuration(
               optional,
               Map.put(target, "team", "sre"),
               Map.put(token, "signing_key", ref),
               :control_plane
             )

    defaulted =
      optional
      |> put_in([:definition, "request", "headers"], %{"x-api-token" => "{{ secrets.api_token }}"})
      |> put_in([:definition, "request", "body"], %{"team" => "{{ config.team | default: \"noc\" }}"})

    assert :ok = TestSend.validate_saved_configuration(defaulted, target, token, :control_plane)
  end

  defp native_provider(transport) do
    %{provider_type: :native, implementation_module: "ServiceRadar.Notifications.Transports." <> transport}
  end

  defp declarative_provider do
    %{
      provider_key: "custom_webhook",
      provider_type: :declarative,
      payload_formats: [:markdown, :plain],
      supported_routes: [:control_plane],
      definition_version: 2,
      definition: %{
        "schema_version" => 1,
        "key" => "custom_webhook",
        "display_name" => "Custom Webhook",
        "capabilities" => ["send", "test"],
        "payload_formats" => ["markdown", "plain"],
        "routes" => ["control_plane"],
        "config_schema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["target_url", "api_token"],
          "properties" => %{
            "target_url" => %{"type" => "string"},
            "api_token" => %{
              "type" => "string",
              "secretRef" => true,
              "credentialKind" => "api_token"
            }
          }
        },
        "request" => %{
          "method" => "POST",
          "url" => "{{ config.target_url }}",
          "headers" => %{"x-api-token" => "{{ secrets.api_token }}"},
          "body_format" => "json",
          "body" => %{"text" => "{{ alert.title }}"}
        },
        "success" => %{"status" => [200, 202]},
        "failure" => %{"retryable_status" => [429, "500-599"]}
      }
    }
  end
end

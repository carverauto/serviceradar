defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.TestSend do
  @moduledoc """
  Test-send for a channel that has not been saved yet.

  The requirement is precise: an operator fills in a provider configuration,
  types a bot token, and presses *Send test* **before** the channel exists. So
  this cannot go through the dispatcher, which starts from a persisted
  `NotificationChannel` and a `NotificationDelivery` row. It goes through the
  same transport the dispatcher would call, with the same
  `ServiceRadar.Notifications.Transport.Request` struct, the same
  `validate_config/1`, and the same `ServiceRadar.Notifications.Renderer` - a
  test that took a shortcut would not be evidence the channel works.

  Nothing about the decision engine is reimplemented here. This module resolves
  the transport, renders a synthetic notification, calls `test/2`, and reduces
  the `Transport.Result` to something the LiveView can display.

  ## The secret never round-trips through the DOM

  The in-form secret arrives once, in the submitted parameters, and is handed
  straight to `Request.secrets`. It is not written to socket assigns, not echoed
  back into the form, and not included in the returned summary: the result is
  built from `Result.result_summary` after `ActionRedaction`, and the operator's
  own typed value is added to the scrub list so a provider that echoes the
  credential back in an error string cannot put it on the page.

  ## SSRF

  Any operator-supplied outbound URL in the configuration is validated by
  `Palisade.OutboundURLPolicy.validate_https_public_url/2` before a
  request is made, and the specific rejection reason is surfaced - "not HTTPS",
  "private address" - rather than a generic failure that leaves an operator
  guessing.

  ## No delivery row

  A test send from an unsaved channel writes no `NotificationChannel` and no
  `NotificationDelivery`: there is no channel id to attribute one to. Test
  deliveries recorded by the engine for a *saved* channel carry `is_test: true`
  and are rendered distinctly in the Delivery Log; this path simply produces
  none, which is why the inline result is the only record of it.
  """

  alias Palisade.OutboundURLPolicy
  alias ServiceRadar.Automation.Northbound.ActionRedaction
  alias ServiceRadar.Notifications.Declarative.Definition
  alias ServiceRadar.Notifications.Dispatcher
  alias ServiceRadar.Notifications.Renderer
  alias ServiceRadar.Notifications.Transport.Request
  alias ServiceRadar.Notifications.Transport.Result
  alias ServiceRadar.Notifications.Transports.Declarative
  alias ServiceRadar.Notifications.Transports.Email
  alias ServiceRadar.Notifications.Transports.GenericWebhook
  alias ServiceRadar.Notifications.Transports.Registry
  alias ServiceRadar.Plugins.SecretRefs
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Contracts

  # Persist-time `validate_config/1` requires secretRef fields to be stored
  # references. A test send that just received plaintext in `secrets` has no
  # reference yet; this stand-in satisfies that contract without putting the
  # typed secret back into `config`.
  @test_send_secret_ref "secretref:test-send:pending"

  @redaction_policy "northbound-action-redaction-v1"

  @runtime_url_token "runtime"

  @test_id "00000000-0000-0000-0000-000000000000"

  @subject "ServiceRadar test notification"
  @body "This is a test notification from ServiceRadar. If you can read it, this channel configuration can deliver a page."

  # Config keys that carry an operator-supplied outbound URL in a first-party
  # native provider schema. A declarative provider names its URL fields itself,
  # with `format: "uri"`, and its rendered request URL is checked as well.
  @url_keys ~w(url webhook_url api_base_url endpoint)

  @type outcome :: %{
          status: :ok | :error,
          headline: String.t(),
          detail: String.t() | nil,
          error_class: String.t() | nil,
          summary: [{String.t(), String.t()}]
        }

  @doc """
  Runs a test send against the in-form configuration.

  `provider` is the selected `NotificationProvider`; `config` is the
  non-secret configuration map; `secrets` maps each `secretRef` property name to
  the plaintext the operator just typed.
  """
  @spec run(term(), map(), map(), keyword()) :: {:ok, outcome()} | {:error, outcome()}
  def run(provider, config, secrets, opts \\ []) do
    secrets = runtime_secrets(provider, secrets)

    with {:ok, module} <- transport_module(provider),
         :ok <- validate_urls(provider, config, secrets, opts),
         :ok <- validate_config(module, provider, config, secrets),
         {:ok, rendered} <- render(provider),
         request = request(provider, config, secrets, rendered),
         :ok <- validate_declarative_url(provider, request, opts) do
      request
      |> module.test(Keyword.get(opts, :transport_opts, []))
      |> outcome(Map.values(secrets))
    else
      {:error, %{status: :error} = outcome} -> {:error, outcome}
    end
  end

  defp runtime_secrets(provider, secrets) do
    for field <- SecretRefs.secret_ref_fields(secret_schema(provider)),
        value = Map.get(secrets, field),
        is_binary(value) and value != "",
        key <- Enum.uniq([field, SecretRefs.runtime_field_name(field)]),
        into: %{},
        do: {key, value}
  end

  defp secret_schema(%{provider_type: :declarative, definition: %{"config_schema" => schema}}) when is_map(schema),
    do: schema

  defp secret_schema(provider), do: Contracts.config_schema(provider)

  # --- transport resolution --------------------------------------------------

  # `:native` and `:declarative` tiers are dispatchable from the control plane.
  # `:wasm_plugin` requires the agent plugin host, and `:stream` is a firehose
  # broadcast rather than a point-to-point destination.
  defp transport_module(%{provider_type: :native, implementation_module: module}) when is_binary(module) do
    case Registry.resolve(module) do
      {:ok, resolved} ->
        {:ok, resolved}

      {:error, reason} ->
        # --- validation ------------------------------------------------------------
        {:error, failure("Provider transport unavailable", Registry.describe_error(reason))}
    end
  end

  defp transport_module(%{provider_type: :declarative}), do: {:ok, Declarative}

  defp transport_module(%{provider_type: type}) do
    {:error,
     failure(
       "Test send is not available for this provider yet",
       "#{inspect(type)} providers are dispatched through the plugin host, which needs a saved channel. Save the channel first, then test it."
     )}
  end

  defp transport_module(_provider) do
    {:error, failure("Select a provider first", "A test send needs a provider to dispatch through.")}
  end

  defp validate_urls(provider, config, secrets, opts) do
    (url_values(config, provider) ++ url_values(secrets, provider))
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reduce_while(:ok, fn {key, url}, :ok ->
      case OutboundURLPolicy.validate_https_public_url(url, Keyword.get(opts, :url_policy, [])) do
        {:ok, _uri} ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt,
           {:error,
            failure(
              "Outbound URL refused",
              "#{key}: #{url_rejection(reason)}"
            )}}
      end
    end)
  end

  @doc """
  The outbound URL policy applied to a saved channel's effective destination when
  it is created, updated or enabled: every URL in its configuration, every URL its
  resolved secrets carry (a Slack or Discord webhook URL is a secret), and the
  request URL a declarative provider renders from both.

  Scheme, port and literal loopback, link-local or private hosts are refused
  here, and so is a declarative request URL that renders as no URL at all. A host
  name that cannot be resolved right now, or a declarative URL that cannot be
  rendered without a credential that is unavailable right now, is left to the
  transport, which re-applies the same policy at send.
  """
  @spec validate_saved_destination(term(), map(), map()) :: :ok | {:error, String.t()}
  def validate_saved_destination(provider, config, secrets) when is_map(config) and is_map(secrets) do
    with {:ok, rendered} <- declarative_destination(provider, config, secrets) do
      (url_values(config, provider) ++ url_values(secrets, provider) ++ rendered)
      |> Enum.find_value(:ok, fn {key, url} ->
        case OutboundURLPolicy.validate_https_public_url(url) do
          {:ok, _uri} -> nil
          {:error, :dns_resolution_failed} -> nil
          {:error, reason} -> {:error, "#{key}: #{url_rejection(reason)}"}
        end
      end)
    end
  end

  @doc """
  The provider's current contract, applied to a saved channel's effective
  configuration when it is created, updated or enabled: its `config`, its stored
  `secret_refs` under their field names, and its execution route. The route must
  be one the provider supports; a native channel must satisfy its transport's
  rules, and a declarative channel the current definition's `config_schema` and
  required secret references. A configuration that would always be rejected at
  send is not stored; template variables only a dispatch supplies, such as
  `delivery.id`, are left to the send.

  Nothing here resolves a credential or the network, so a credential store or
  host that is unavailable right now never reads as invalid configuration. Plain
  URLs are left to `validate_saved_destination/3`, and an email channel is judged
  without the deployment mailer, whose availability is not part of the channel.
  """
  @spec validate_saved_configuration(term(), map(), map(), term()) :: :ok | {:error, String.t()}
  def validate_saved_configuration(provider, config, secret_refs, route) when is_map(config) and is_map(secret_refs) do
    case route_errors(provider, route) ++ contract_errors(provider, config, secret_refs, route) do
      [] -> :ok
      errors -> {:error, config_errors(errors)}
    end
  end

  defp route_errors(%{supported_routes: [_ | _] = routes}, route) when not is_nil(route) do
    if to_string(route) in Enum.map(routes, &to_string/1),
      do: [],
      else: [%{field: "execution_route", message: "is not one of the routes the provider supports"}]
  end

  defp route_errors(_provider, _route), do: []

  defp contract_errors(%{provider_type: :native, implementation_module: module}, config, secret_refs, route)
       when is_binary(module) do
    with {:ok, resolved} <- Registry.resolve(module),
         {:error, errors} <- saved_rules(resolved, effective_config(config, secret_refs, route)) do
      errors
    else
      _other -> []
    end
  end

  defp contract_errors(%{provider_type: :declarative, definition: raw}, config, secret_refs, _route) do
    case Definition.parse(raw) do
      {:ok, definition} -> declarative_errors(definition, stringify_keys(config), stored_refs(secret_refs))
      {:error, errors} -> [%{field: "definition", message: Definition.describe_errors(errors)}]
    end
  end

  defp contract_errors(_provider, _config, _secret_refs, _route), do: []

  defp declarative_errors(definition, config, refs) do
    schema_errors =
      case Declarative.validate_config(config, definition: definition) do
        :ok -> []
        {:error, errors} -> errors
      end

    missing_refs =
      for field <- required_secret_fields(definition.config_schema),
          not Map.has_key?(refs, field),
          do: %{field: "secret_refs.#{field}", message: "is required"}

    schema_errors ++ missing_refs ++ template_gaps(definition, config, refs)
  end

  defp template_gaps(definition, config, refs) do
    context = %{
      "config" => config,
      "secrets" => Map.new(refs, fn {key, value} -> {SecretRefs.runtime_field_name(key), value} end)
    }

    required = List.wrap(Map.get(definition.config_schema, "required"))
    covered = Enum.flat_map(required, &["config." <> &1, "secrets." <> SecretRefs.runtime_field_name(&1)])
    extra_paths = Definition.config_paths(definition) ++ Definition.secret_paths(definition)

    for {document_path, template} <- Definition.templates(definition),
        {:ok, _rendered, unresolved} <- [
          Renderer.render_string(url_template(template), context, :plain,
            field: if(document_path == "request.url", do: :request_url, else: :body_template),
            extra_paths: extra_paths
          )
        ],
        %{path: path, default_applied?: false} <- unresolved,
        String.starts_with?(path, ["config.", "secrets."]),
        path not in covered,
        uniq: true,
        do: %{field: document_path, message: "substitutes {{ #{path} }}, which this channel does not supply"}
  end

  defp required_secret_fields(schema) when is_map(schema) do
    required = List.wrap(Map.get(schema, "required"))
    Enum.filter(SecretRefs.secret_ref_fields(schema), &(&1 in required))
  end

  defp required_secret_fields(_schema), do: []

  defp saved_rules(GenericWebhook, config), do: GenericWebhook.validate_channel(config)
  defp saved_rules(Email, config), do: Email.validate_config(config, mailer_diagnostic: :ok)

  defp saved_rules(module, config) do
    module.validate_config(Map.drop(config, Enum.map(url_values(config, nil), &elem(&1, 0))))
  end

  defp stored_refs(secret_refs) do
    for {key, value} <- SecretRefs.public_params(secret_refs),
        is_binary(value) and SecretRefs.secret_ref?(value),
        into: %{},
        do: {key, value}
  end

  defp runtime_refs(secret_refs) do
    Map.new(stored_refs(secret_refs), fn {key, value} -> {SecretRefs.runtime_field_name(key), value} end)
  end

  defp effective_config(config, secret_refs, route) do
    config
    |> stringify_keys()
    |> Map.merge(runtime_refs(secret_refs))
    |> Map.put("execution_route", route && to_string(route))
  end

  defp declarative_destination(%{provider_type: :declarative, definition: raw}, config, secrets) when is_map(raw) do
    with {:ok, definition} <- Definition.parse(raw),
         {:ok, url, unresolved} when is_binary(url) <-
           Renderer.render_string(
             url_template(definition.request.url),
             %{"config" => stringify_keys(config), "secrets" => stringify_keys(secrets)},
             :plain,
             field: :request_url,
             extra_paths: Definition.config_paths(definition) ++ Definition.secret_paths(definition)
           ),
         [] <- unresolved_config(unresolved) do
      cond do
        Enum.any?(unresolved, &(not &1.default_applied?)) ->
          {:ok, []}

        String.trim(url) == "" or String.match?(url, ~r/[\s\x00-\x1f\x7f]/) ->
          {:error, "request.url: rendered with whitespace or a control character in it, which is not a URL"}

        true ->
          {:ok, [{"request.url", url}]}
      end
    else
      [%{path: path} | _rest] ->
        {:error, "request.url: substitutes {{ #{path} }}, which this channel does not supply"}

      _other ->
        {:ok, []}
    end
  end

  defp declarative_destination(_provider, _config, _secrets), do: {:ok, []}

  defp unresolved_config(unresolved) do
    Enum.filter(unresolved, &(not &1.default_applied? and String.starts_with?(&1.path, "config.")))
  end

  defp url_template(template) do
    Regex.replace(~r/\{\{(.*?)\}\}/s, template, fn whole, expression ->
      if String.trim(expression) =~ ~r/\A(config|secrets)\./, do: whole, else: @runtime_url_token
    end)
  end

  defp url_values(map, provider) when is_map(map) do
    url_keys = url_keys(provider)

    map
    |> Enum.filter(fn {key, value} ->
      is_binary(value) and String.trim(value) != "" and to_string(key) in url_keys and
        not SecretRefs.secret_ref?(String.trim(value))
    end)
    |> Enum.map(fn {key, value} -> {to_string(key), String.trim(value)} end)
  end

  defp url_values(_map, _provider), do: []

  defp url_keys(%{provider_type: :declarative, definition: %{"config_schema" => %{"properties" => properties}}})
       when is_map(properties) do
    for {key, %{"format" => "uri"}} <- properties,
        name <- [key, SecretRefs.runtime_field_name(key)],
        uniq: true,
        do: name
  end

  defp url_keys(%{provider_type: :declarative}), do: []
  defp url_keys(_provider), do: @url_keys

  # These heads must match the atoms the policy ACTUALLY returns. The full surface is
  # `:invalid_url`, `:disallowed_scheme`, `:disallowed_port` from
  # Palisade.OutboundURLPolicy, plus `:disallowed_host`,
  # `:dns_resolution_failed` and `:invalid_cidr` passed through from
  # Palisade.NetworkAddressPolicy. An earlier version of this function
  # named four atoms nobody returns (`:scheme_not_allowed`, `:port_not_allowed`,
  # `:host_not_allowed`, `:private_address`), so every scheme, port and host refusal
  # fell through to the generic clause - defeating the whole point of this function,
  # which is to tell an operator WHICH rule refused their URL instead of leaving them
  # guessing. If you add a reason to either policy, add it here too.
  defp url_rejection(:invalid_url), do: "the value is not a URL"
  defp url_rejection(:disallowed_scheme), do: "only https:// URLs are allowed"
  defp url_rejection(:disallowed_port), do: "the port is not allowed"

  defp url_rejection(:disallowed_host),
    do: "the host is not allowed (loopback, link-local, and private addresses are refused)"

  defp url_rejection(:dns_resolution_failed), do: "the host name could not be resolved"
  defp url_rejection(:invalid_cidr), do: "the configured address policy is invalid"
  defp url_rejection(reason), do: "rejected by the outbound URL policy (#{inspect(reason)})"

  defp validate_config(Declarative, provider, config, _secrets) do
    case Declarative.validate_config(stringify_keys(config),
           definition: Map.get(provider, :definition)
         ) do
      :ok -> :ok
      {:error, errors} -> {:error, failure("Configuration is not valid", config_errors(errors))}
    end
  end

  defp validate_config(module, _provider, config, secrets) do
    case module.validate_config(config_for_validation(config, secrets)) do
      :ok -> :ok
      {:error, errors} -> {:error, failure("Configuration is not valid", config_errors(errors))}
    end
  end

  defp validate_declarative_url(%{provider_type: :declarative, definition: raw}, request, opts) when is_map(raw) do
    url_opts = Keyword.get(opts, :url_policy, [])

    case Definition.parse(raw) do
      {:ok, definition} ->
        case Declarative.render_request(definition, Declarative.context(request)) do
          {:ok, %{url: url}} ->
            check_declarative_url("request.url", url, url_opts)

          {:error, errors} ->
            {:error, failure("Configuration is not valid", config_errors(errors))}
        end

      _other ->
        :ok
    end
  end

  defp validate_declarative_url(_provider, _request, _opts), do: :ok

  defp check_declarative_url(field, url, url_opts) do
    case OutboundURLPolicy.validate_https_public_url(url, url_opts) do
      {:ok, _uri} -> :ok
      {:error, reason} -> {:error, failure("Outbound URL refused", "#{field}: #{url_rejection(reason)}")}
    end
  end

  defp config_for_validation(config, secrets) when is_map(config) and is_map(secrets) do
    Enum.reduce(secrets, stringify_keys(config), fn {key, value}, acc ->
      field = to_string(key)

      if present_secret?(value) and not present_secret?(Map.get(acc, field)) do
        # --- rendering -------------------------------------------------------------
        Map.put(acc, field, @test_send_secret_ref)
      else
        acc
      end
    end)
  end

  defp config_for_validation(config, _secrets), do: config

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), value} end)
  end

  defp present_secret?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_secret?(_value), do: false

  defp config_errors(errors) when is_list(errors) do
    Enum.map_join(errors, "; ", &config_error/1)
  end

  defp config_errors(other), do: inspect(other)

  defp config_error(%{field: nil, message: message}), do: message
  defp config_error(%{field: field, message: message}), do: "#{field}: #{message}"
  defp config_error(%{"field" => field, "message" => message}), do: "#{field}: #{message}"
  defp config_error(other), do: inspect(other)

  defp render(provider) do
    formats = Map.get(provider, :payload_formats) || []

    template = %{subject_template: @subject, body_template: body_template()}

    case Renderer.render(sample_alert(), template, nil,
           supported_formats: formats,
           provider_version: Map.get(provider, :definition_version),
           include_action_links?: false,
           links: test_links()
         ) do
      {:ok, rendered} ->
        {:ok, rendered}

      {:error, reason} ->
        {:error, failure("The test notification could not be rendered", Renderer.describe_error(reason))}
    end
  end

  @doc """
  The synthetic alert a test notification renders. It is clearly labelled and
  never attributed to a real alert, so nothing here can be mistaken for one in a
  destination's history.
  """
  @spec sample_alert() :: map()
  def sample_alert do
    %{
      "id" => @test_id,
      "title" => @subject,
      "message" => @body,
      "description" => @body,
      "severity" => "info",
      "status" => "pending",
      "alert_class" => "notification_test",
      "source" => "serviceradar",
      "is_test" => true
    }
  end

  defp body_template do
    case public_base_url() do
      nil -> @body
      base -> @body <> " Open ServiceRadar: #{base}/alerts"
    end
  end

  defp test_links do
    case public_base_url() do
      nil -> %{}
      base -> %{"alert" => base <> "/alerts"}
    end
  end

  defp public_base_url do
    env = System.get_env("SERVICERADAR_NOTIFICATION_ACTION_BASE_URL")

    if is_binary(env) and String.trim(env) != "" do
      env |> String.trim() |> String.trim_trailing("/")
    else
      endpoint_public_base_url()
    end

    # --- result ----------------------------------------------------------------
  end

  # Endpoint.url/0 reads persistent_term and raises when the endpoint is not
  # started. db_free CI (`unit_tests_phoenix_live`) runs with --no-start.
  defp endpoint_public_base_url do
    case ServiceRadarWebNGWeb.Endpoint.url() do
      url when is_binary(url) ->
        trimmed = url |> String.trim() |> String.trim_trailing("/")
        if trimmed == "", do: nil, else: trimmed

      _other ->
        nil
    end
  rescue
    _ -> nil
  end

  defp request(provider, config, secrets, rendered) do
    delivery_id = Ecto.UUID.generate()
    dedupe_key = "test-send:" <> delivery_id
    now = DateTime.to_iso8601(DateTime.utc_now())

    %Request{
      delivery_id: delivery_id,
      dedupe_key: dedupe_key,
      alert_id: nil,
      channel_id: nil,
      provider_key: Map.get(provider, :provider_key),
      provider_version: Map.get(provider, :definition_version),
      payload_format: rendered.payload_format,
      payload: rendered.payload,
      subject: rendered.subject,
      body: rendered.body,
      config: config,
      secrets: secrets,
      execution_route: :control_plane,
      attempt: 1,
      max_attempts: 1,
      is_test: true,
      metadata: %{
        "rendered_payload_digest" => rendered.digest,
        "definition" => Map.get(provider, :definition),
        "template_context" => %{
          "alert" => sample_alert(),
          "snapshot" => sample_alert(),
          "channel" => %{"id" => @test_id, "name" => "Unsaved test channel", "execution_route" => "control_plane"},
          "provider" => %{
            "key" => Map.get(provider, :provider_key),
            "display_name" => Map.get(provider, :display_name)
          },
          "delivery" => %{
            "id" => delivery_id,
            "state" => "dispatching",
            "attempt_count" => 1,
            "max_attempts" => 1,
            "occurrence_count" => 1,
            "dedupe_key" => dedupe_key,
            "payload_format" => to_string(rendered.payload_format),
            "queued_at" => now,
            "started_at" => now,
            "lifecycle_reason" => "fire",
            "event_action" => to_string(Dispatcher.event_action(:fire))
          },
          "system" => %{"now" => now},
          "links" => test_links()
        }
      }
    }
  end

  defp outcome(%Result{disposition: :delivered} = result, sensitive) do
    {:ok,
     %{
       status: :ok,
       headline: "The destination accepted the test notification",
       detail: nil,
       error_class: nil,
       summary: summary(result, sensitive)
     }}
  end

  defp outcome(%Result{} = result, sensitive) do
    {:error,
     %{
       status: :error,
       headline: headline(result.disposition),
       detail: redact_text(result.error_message, sensitive),
       error_class: result.error_class,
       summary: summary(result, sensitive)
     }}
  end

  defp outcome(other, _sensitive) do
    {:error, failure("The transport returned an unexpected result", inspect(other))}
  end

  defp headline(:retryable_failure), do: "The destination refused the test, and a retry could succeed"

  defp headline(_disposition), do: "The destination refused the test"

  defp summary(%Result{result_summary: summary}, sensitive) when is_map(summary) do
    summary
    |> ActionRedaction.redact()
    |> Enum.reject(fn {_key, value} -> is_map(value) or is_list(value) end)
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.take(8)
    |> Enum.map(fn {key, value} ->
      {to_string(key), value |> to_string() |> scrub(sensitive) |> String.slice(0, 200)}
    end)
  end

  defp summary(_result, _sensitive), do: []

  defp redact_text(nil, _sensitive), do: nil

  defp redact_text(message, sensitive) when is_binary(message) do
    message
    |> scrub(sensitive)
    |> String.slice(0, 500)
  end

  defp redact_text(message, sensitive), do: message |> inspect() |> redact_text(sensitive)

  # ActionRedaction matches on key names; a credential echoed inside a message
  # VALUE has no key to match, so the operator's own typed secrets are scrubbed
  # by value as a second pass.
  defp scrub(text, sensitive) do
    sensitive
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.reduce(text, &String.replace(&2, &1, "[redacted]"))
  end

  defp failure(headline, detail) do
    %{status: :error, headline: headline, detail: detail, error_class: nil, summary: []}
  end

  @doc "The redaction policy every displayed test result has passed."
  @spec redaction_policy() :: String.t()
  def redaction_policy, do: @redaction_policy
end

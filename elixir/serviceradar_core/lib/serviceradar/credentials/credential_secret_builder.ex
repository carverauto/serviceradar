defmodule ServiceRadar.Credentials.CredentialSecretBuilder do
  @moduledoc """
  Builds encrypted credential attributes from a validated package descriptor.

  Package manifests choose only a bounded storage encoding. They never supply
  executable serializers and never receive the submitted plaintext values.
  """

  alias ServiceRadar.Credentials.ProxmoxApiToken
  alias ServiceRadar.Credentials.SshPrivateKeyCredential

  @credential_kinds %{
    "api_token" => :api_token,
    "username_password" => :username_password,
    "ssh_private_key" => :ssh_private_key,
    "certificate" => :certificate,
    # SNMP needs no encoder of its own: a descriptor declares the fields its
    # version uses (community, or username + auth/priv protocol and password)
    # and the default `json` payload format stores exactly the map
    # `SNMPProfiles.CredentialResolver.broker_json_credential/3` already reads.
    "snmp" => :snmp,
    "opaque" => :opaque
  }

  @rotatable_states [:active, :rotation_due, :rotation_failed]
  @awx_default_token_lifetime_seconds 90 * 86_400
  @rotation_attributes [
    :secret_payload,
    :username,
    :public_fingerprint,
    :metadata,
    :next_rotation_due_at
  ]

  @spec build(map(), String.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def build(profile, auth_method, values, common_attrs)
      when is_map(profile) and is_binary(auth_method) and is_map(values) and is_map(common_attrs) do
    with %{} = method <- find_method(profile, auth_method),
         {:ok, normalized_values} <- validate_values(method, values),
         {:ok, payload} <- encode_payload(method, normalized_values),
         {:ok, credential_kind} <- credential_kind(method["credential_kind"]),
         :ok <- validate_provider_payload(profile, credential_kind, normalized_values, payload),
         {:ok, public_fingerprint} <-
           public_fingerprint(credential_kind, method, normalized_values, payload) do
      metadata = %{
        "auth_method" => auth_method,
        "credential_descriptor" => "package_manifest.v1",
        "plugin_id" => profile["plugin_id"],
        "plugin_version" => profile["plugin_version"]
      }

      rotated_at = Map.get(common_attrs, :last_rotated_at) || DateTime.utc_now()

      {:ok,
       common_attrs
       |> Map.merge(%{
         provider: profile["provider"],
         credential_kind: credential_kind,
         username: public_username(method, normalized_values),
         public_fingerprint: public_fingerprint,
         secret_payload: payload,
         last_rotated_at: rotated_at,
         metadata: metadata |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()
       })
       |> maybe_put_default_rotation_due_at(profile["provider"], rotated_at)}
    else
      nil -> {:error, :credential_method_not_found}
      {:error, _reason} = error -> error
    end
  end

  def build(_profile, _auth_method, _values, _common_attrs),
    do: {:error, :invalid_credential_descriptor}

  @doc """
  Builds a complete replacement for one descriptor-backed internal credential.

  The current approved profile must match the credential's stored provider,
  kind, and authentication method. All required values must be present in
  `submitted_values`. Existing material is never merged, except that a field
  declaring `"keep_on_rotation" => true` and submitted blank keeps its value from
  the current payload, read through the `:current_payload` option (a function
  returning `{:ok, payload}`) only in that case.
  """
  @spec build_rotation(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def build_rotation(secret, profile, submitted_values, opts)
      when is_map(secret) and is_map(profile) and is_map(submitted_values) and is_list(opts) do
    with :ok <- validate_rotation_source(secret),
         :ok <- validate_rotation_state(secret),
         :ok <- validate_rotation_provider(secret, profile),
         {:ok, auth_method} <- rotation_auth_method(secret, profile),
         %{} = method <- find_method(profile, auth_method),
         {:ok, method_kind} <- credential_kind(method["credential_kind"]),
         :ok <- validate_rotation_kind(secret, method_kind),
         {:ok, values} <-
           keep_current_values(method, submitted_values, Keyword.get(opts, :current_payload)),
         rotated_at = Keyword.get(opts, :now, DateTime.utc_now()),
         {:ok, attrs} <- build(profile, auth_method, values, %{last_rotated_at: rotated_at}) do
      {:ok,
       attrs
       |> Map.take(@rotation_attributes)
       |> Map.put(:next_rotation_due_at, rotation_due_at(secret, attrs))}
    else
      nil -> {:error, :credential_method_not_found}
      {:error, _reason} = error -> error
    end
  end

  def build_rotation(_secret, _profile, _submitted_values, _opts),
    do: {:error, :invalid_credential_rotation}

  defp keep_current_values(method, values, current_payload) do
    case Enum.filter(method["fields"] || [], &kept_on_rotation?(&1, values)) do
      [] ->
        {:ok, values}

      kept ->
        with {:ok, current} <- current_payload_values(current_payload) do
          {:ok,
           Enum.reduce(kept, values, fn %{"id" => id}, acc ->
             case Map.get(current, id) do
               value when is_binary(value) and value != "" -> Map.put(acc, id, value)
               _absent -> acc
             end
           end)}
        end
    end
  end

  defp kept_on_rotation?(%{"keep_on_rotation" => true, "id" => id}, values) do
    case Map.get(values, id) do
      nil -> true
      value when is_binary(value) -> String.trim(value) == ""
      _other -> false
    end
  end

  defp kept_on_rotation?(_field, _values), do: false

  defp current_payload_values(load) when is_function(load, 0) do
    case load.() do
      {:ok, payload} when is_binary(payload) ->
        case Jason.decode(payload) do
          {:ok, %{} = decoded} -> {:ok, decoded}
          _not_an_object -> {:ok, %{}}
        end

      _failed ->
        {:error, :invalid_credential_rotation}
    end
  end

  defp current_payload_values(_load), do: {:error, :invalid_credential_rotation}

  @doc """
  The fields of `method` that the submitted `values` call for, each paired with
  whether it must be filled in.

  A field may carry `"applies_when" => %{"field" => id, "values" => [...]}`,
  naming another field and the values of it this one belongs to. Once that
  field has a value, this one is either called for or left out entirely.
  `"required" => true` inside `applies_when` makes it mandatory in the first
  case. While the other field is blank this one is kept, and only its own
  `"required"` flag applies.

  Forms render from this and `build/4` validates against it, so what an
  operator is shown and what the server enforces are the same rule.
  """
  @spec applicable_fields(map(), map()) :: [{map(), boolean()}]
  def applicable_fields(method, values) when is_map(method) and is_map(values) do
    Enum.flat_map(method["fields"] || [], fn field ->
      case field_condition(field, values) do
        :excluded -> []
        condition -> [{field, required?(field, condition)}]
      end
    end)
  end

  defp maybe_put_default_rotation_due_at(attrs, "awx", rotated_at) do
    Map.put_new_lazy(attrs, :next_rotation_due_at, fn ->
      DateTime.shift(rotated_at, second: @awx_default_token_lifetime_seconds)
    end)
  end

  defp maybe_put_default_rotation_due_at(attrs, _provider, _rotated_at), do: attrs

  defp rotation_due_at(%{provider: "awx"}, attrs), do: Map.get(attrs, :next_rotation_due_at)
  defp rotation_due_at(secret, _attrs), do: Map.get(secret, :next_rotation_due_at)

  defp validate_rotation_source(%{source_type: :internal_encrypted}), do: :ok
  defp validate_rotation_source(_secret), do: {:error, :credential_rotation_not_supported}

  defp validate_rotation_state(%{rotation_state: state}) when state in @rotatable_states, do: :ok

  defp validate_rotation_state(_secret), do: {:error, :credential_rotation_not_allowed}

  defp rotation_auth_method(%{metadata: metadata} = secret, profile) when is_map(metadata) do
    case {
      Map.fetch(metadata, "credential_descriptor"),
      Map.fetch(metadata, "auth_method")
    } do
      {{:ok, "package_manifest.v1"}, {:ok, auth_method}}
      when is_binary(auth_method) and auth_method != "" ->
        {:ok, auth_method}

      {:error, :error} ->
        infer_legacy_auth_method(secret, profile)

      _partial_or_stale ->
        {:error, :credential_descriptor_unavailable}
    end
  end

  defp rotation_auth_method(_secret, _profile), do: {:error, :credential_descriptor_unavailable}

  defp infer_legacy_auth_method(%{credential_kind: stored_kind}, %{"auth_methods" => auth_methods})
       when is_list(auth_methods) do
    matching_methods =
      Enum.filter(auth_methods, fn method ->
        is_map(method) and credential_kind(method["credential_kind"]) == {:ok, stored_kind}
      end)

    case matching_methods do
      [%{"id" => auth_method}] when is_binary(auth_method) and auth_method != "" ->
        {:ok, auth_method}

      [] ->
        {:error, :credential_descriptor_unavailable}

      [_first, _second | _rest] ->
        {:error, :credential_auth_method_ambiguous}

      _invalid_method ->
        {:error, :credential_descriptor_unavailable}
    end
  end

  defp infer_legacy_auth_method(_secret, _profile),
    do: {:error, :credential_descriptor_unavailable}

  defp validate_rotation_provider(%{provider: provider}, %{"provider" => provider})
       when is_binary(provider), do: :ok

  defp validate_rotation_provider(_secret, _profile), do: {:error, :credential_provider_mismatch}

  defp validate_rotation_kind(%{credential_kind: credential_kind}, credential_kind), do: :ok

  defp validate_rotation_kind(_secret, _method_kind), do: {:error, :credential_kind_mismatch}

  defp find_method(profile, auth_method) do
    Enum.find(profile["auth_methods"] || [], &(&1["id"] == auth_method))
  end

  defp validate_values(method, values) do
    fields_by_id = Map.new(method["fields"] || [], &{&1["id"], &1})

    if Enum.any?(Map.keys(values), &(not Map.has_key?(fields_by_id, to_string(&1)))) do
      {:error, :undeclared_credential_field}
    else
      # Fields outside `applicable_fields/2` belong to a choice the operator
      # did not make. Whatever was submitted for them is discarded rather than
      # stored, so switching a form away from a choice cannot leave its values
      # behind in the credential.
      method
      |> applicable_fields(values)
      |> Enum.reduce_while({:ok, %{}}, fn {field, required?}, {:ok, acc} ->
        id = field["id"]

        case validate_value(field, Map.get(values, id, ""), required?) do
          :blank -> {:cont, {:ok, acc}}
          {:ok, value} -> {:cont, {:ok, Map.put(acc, id, value)}}
          {:error, reason} -> {:halt, {:error, {reason, id}}}
        end
      end)
    end
  end

  defp validate_value(_field, value, _required?) when not is_binary(value),
    do: {:error, :invalid_credential_field}

  defp validate_value(field, value, required?) do
    cond do
      required? and String.trim(value) == "" ->
        {:error, :missing_credential_field}

      byte_size(value) < (field["min_length"] || 0) ->
        {:error, :invalid_credential_field}

      byte_size(value) > (field["max_length"] || 16_384) ->
        {:error, :invalid_credential_field}

      value == "" ->
        :blank

      not offered_option?(field, value) ->
        {:error, :invalid_credential_field}

      true ->
        {:ok, value}
    end
  end

  defp field_condition(%{"applies_when" => %{"field" => controller, "values" => allowed}}, values)
       when is_binary(controller) and is_list(allowed) do
    case values |> Map.get(controller, "") |> controller_value() do
      "" -> :undecided
      value -> if value in allowed, do: :selected, else: :excluded
    end
  end

  defp field_condition(_field, _values), do: :unconditional

  defp controller_value(value) when is_binary(value), do: String.trim(value)
  defp controller_value(_value), do: ""

  defp required?(%{"required" => true}, _condition), do: true
  defp required?(%{"applies_when" => %{"required" => true}}, :selected), do: true
  defp required?(_field, _condition), do: false

  # A field with options stores only one of them. Without this a name the
  # consumer does not recognise is stored and fails later, at the point of use.
  defp offered_option?(%{"options" => options}, value) when is_list(options),
    do: Enum.any?(options, &(&1["value"] == value))

  defp offered_option?(_field, _value), do: true

  defp encode_payload(method, values) do
    case method["payload"] || %{"format" => "json"} do
      %{"format" => "scalar", "field" => field} ->
        required_payload_value(values, field)

      %{"format" => "template", "template" => template} ->
        render_payload_template(template, values)

      %{"format" => "json"} ->
        Jason.encode(values)

      _ ->
        {:error, :invalid_credential_payload_encoding}
    end
  end

  # A Proxmox API token renders one `user@realm!token=secret` string; a form value
  # carrying its own `@` or `!` renders an identity Proxmox does not have.
  defp validate_provider_payload(%{"provider" => "proxmox"}, :api_token, values, payload),
    do: ProxmoxApiToken.validate_form(values, payload)

  defp validate_provider_payload(%{"provider" => "gnmi"}, :certificate, values, _payload) do
    cert_pem? = non_blank_value?(Map.get(values, "client_cert_pem"))
    key_pem? = non_blank_value?(Map.get(values, "client_key_pem"))
    cert_ref? = non_blank_value?(Map.get(values, "client_cert_ref"))

    cond do
      cert_pem? != key_pem? ->
        {:error,
         {:missing_credential_field, if(cert_pem?, do: "client_key_pem", else: "client_cert_pem")}}

      cert_pem? or cert_ref? ->
        :ok

      true ->
        {:error, {:missing_credential_field, "client_cert_pem"}}
    end
  end

  defp validate_provider_payload(%{"provider" => "gnmi"}, :username_password, values, _payload) do
    cert_pem? = non_blank_value?(Map.get(values, "client_cert_pem"))
    key_pem? = non_blank_value?(Map.get(values, "client_key_pem"))

    if cert_pem? == key_pem? do
      :ok
    else
      {:error,
       {:missing_credential_field, if(cert_pem?, do: "client_key_pem", else: "client_cert_pem")}}
    end
  end

  defp validate_provider_payload(_profile, _credential_kind, _values, _payload), do: :ok

  defp non_blank_value?(value) when is_binary(value), do: String.trim(value) != ""
  defp non_blank_value?(_), do: false

  defp required_payload_value(values, field) do
    case Map.get(values, field) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:missing_credential_field, field}}
    end
  end

  defp render_payload_template(template, values) when is_binary(template) do
    placeholders = Regex.scan(~r/\{\{([a-z0-9_.-]+)\}\}/, template, capture: :all_but_first)

    Enum.reduce_while(placeholders, {:ok, template}, fn [field], {:ok, rendered} ->
      case Map.get(values, field) do
        value when is_binary(value) and value != "" ->
          {:cont, {:ok, String.replace(rendered, "{{#{field}}}", value)}}

        _ ->
          {:halt, {:error, {:missing_credential_field, field}}}
      end
    end)
  end

  defp render_payload_template(_template, _values),
    do: {:error, :invalid_credential_payload_encoding}

  defp public_username(method, values) do
    username_field =
      get_in(method, ["payload", "username_field"]) ||
        Enum.find_value(method["fields"] || [], fn field ->
          if field["public"], do: field["id"]
        end)

    case Map.get(values, username_field) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          username -> username
        end

      _ ->
        nil
    end
  end

  defp credential_kind(kind) do
    case Map.fetch(@credential_kinds, kind) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, :unsupported_credential_kind}
    end
  end

  defp public_fingerprint(:ssh_private_key, method, values, _payload) do
    private_key =
      method
      |> Map.get("fields", [])
      |> Enum.filter(& &1["secret"])
      |> Enum.find_value(fn field ->
        case Map.get(values, field["id"]) do
          value when is_binary(value) -> if ssh_private_key?(value), do: value
          _value -> nil
        end
      end)

    case private_key do
      value when is_binary(value) -> {:ok, SshPrivateKeyCredential.fingerprint(value)}
      _missing -> {:error, :invalid_private_key}
    end
  end

  defp public_fingerprint(_credential_kind, _method, _values, payload),
    do: {:ok, fingerprint(payload)}

  defp ssh_private_key?(value) when is_binary(value) do
    String.contains?(value, "-----BEGIN ") and String.contains?(value, " PRIVATE KEY-----")
  end

  defp fingerprint(payload) do
    digest = :sha256 |> :crypto.hash(payload) |> Base.encode16(case: :lower)
    "sha256:" <> digest
  end
end

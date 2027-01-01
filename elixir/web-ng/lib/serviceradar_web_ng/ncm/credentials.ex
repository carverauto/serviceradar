defmodule ServiceRadarWebNG.Ncm.Credentials do
  @moduledoc """
  Shared API-first domain service for inspecting a device's effective NCM
  credential rule, running an NCM access test via the edge add-on pipeline, and
  creating a device-specific unified CNPG credential override (with optional
  encrypted `enable_password`).
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialSecretBuilder
  alias ServiceRadar.Credentials.NativeDescriptors
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.NetworkConfig.CredentialResolver
  alias ServiceRadar.NetworkConfig.Orchestrator
  alias ServiceRadar.NetworkConfig.TargetResolver
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Ncm

  @perm_view "ncm.configs.view"
  @perm_diag "ncm.diagnostics.run"
  @perm_manage_creds "settings.credentials.manage"

  @allowed_purposes ["ncm_backup", "ncm_config"]
  @allowed_auth_methods ["username_password", "ssh_private_key"]
  @allowed_host_key_policies ["known_hosts", "trust_on_first_use", "skip_verify"]

  @doc "Inspect a device's effective NCM credential rule and ordered fallback chain (redacted)."
  @spec effective_credential_for_device(term(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def effective_credential_for_device(scope, device_uid, opts \\ []) do
    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, uid} <- validate_non_blank(device_uid, :invalid_device_uid),
         {:ok, op} <- normalize_operation(Keyword.get(opts, :operation, "backup")),
         {:ok, port} <- normalize_port(Keyword.get(opts, :port, 22)),
         {:ok, target} <- resolve_target(uid, opts),
         {:ok, summary} <- describe_rule(scope, target, uid, op, port, opts) do
      {:ok,
       Map.merge(summary, %{
         device_uid: uid,
         operation: op,
         port: port
       })}
    end
  end

  @doc "Queue a read-only NCM backup execution to verify edge SSH/enable access end-to-end."
  @spec test_device_access(term(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def test_device_access(scope, device_uid, opts \\ []) do
    with :ok <- Ncm.authorize(scope, @perm_diag),
         {:ok, uid} <- validate_non_blank(device_uid, :invalid_device_uid),
         {:ok, port} <- normalize_port(Keyword.get(opts, :port, 22)),
         {:ok, target} <- resolve_target(uid, opts),
         {:ok, summary} <- describe_rule(scope, target, uid, "backup", port, opts),
         {:ok, execution, targets} <- launch_access_test(scope, target, uid, port, opts) do
      {:ok,
       %{
         execution: execution,
         targets: targets,
         effective_rule: summary.effective_rule,
         fallback_rules: summary.fallback_rules
       }}
    end
  end

  @doc """
  Create a device-specific NCM credential override in unified CNPG tables
  (`platform.network_credential_secrets` + `platform.network_credential_rules`).
  Supports optional encrypted `enable_password` inside the encrypted secret
  payload with zero new plaintext columns.
  """
  @spec create_device_credential_override(term(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_device_credential_override(scope, device_uid, attrs, opts \\ [])

  def create_device_credential_override(scope, device_uid, attrs, opts) when is_map(attrs) do
    actor = SystemActor.system(:ncm_credential_override)

    with :ok <- Ncm.authorize(scope, @perm_manage_creds),
         {:ok, uid} <- validate_non_blank(device_uid, :invalid_device_uid),
         {:ok, normalized} <- validate_override_attrs(uid, attrs),
         {:ok, secret_attrs} <- build_override_secret_attrs(normalized),
         {:ok, rule} <- persist_override_atomically(uid, normalized, secret_attrs, actor, opts) do
      {:ok,
       %{
         rule_id: rule.id,
         name: rule.name,
         device_uid: uid,
         scope_type: to_string(rule.scope_type),
         scope_value: rule.scope_value,
         purpose: rule.purpose,
         auth_method: rule.auth_method,
         priority: rule.priority,
         allowed_ports: rule.allowed_ports,
         ssh_host_key_policy: to_string(rule.ssh_host_key_policy),
         has_enable_password: normalized.has_enable_password?
       }}
    end
  end

  def create_device_credential_override(_scope, _device_uid, _attrs, _opts), do: {:error, :invalid_override_payload}

  defp resolve_target(uid, opts) do
    resolver = Keyword.get(opts, :device_resolver, &TargetResolver.resolve_device/2)
    resolver.(uid, actor: SystemActor.system(:ncm_credential_resolver))
  end

  defp describe_rule(scope, target, uid, op, port, opts) do
    cred_ctx = %{
      device_uid: uid,
      agent_id: Map.get(target, :agent_id),
      gateway_id: Map.get(target, :gateway_id),
      partition: Map.get(target, :partition),
      pool_id: Map.get(target, :pool_id),
      port: port,
      operation: op
    }

    include_enable? = Ncm.authorize(scope, @perm_manage_creds) == :ok

    describer =
      Keyword.get(opts, :rule_describer, &CredentialResolver.describe_effective_rule/2)

    describer.(
      cred_ctx,
      opts
      |> Keyword.put_new(:actor, SystemActor.system(:ncm_credential_resolver))
      |> Keyword.put(:include_enable_password_status?, include_enable?)
    )
  end

  defp launch_access_test(scope, target, uid, port, opts) do
    launcher = Keyword.get(opts, :execution_launcher, &Orchestrator.launch_execution/3)

    launcher.(
      %{
        kind: :backup,
        target_query: "in:devices uid:#{uid}",
        vendor_syntax: target.vendor_syntax,
        canary_count: 1,
        max_concurrency: 1,
        requested_by_actor_id: Ncm.actor_id(scope),
        metadata: %{"config_kind" => "running", "port" => port, "access_test" => true}
      },
      [target],
      actor: Ncm.scope_actor(scope)
    )
  end

  defp validate_override_attrs(uid, attrs) do
    name = fetch_str(attrs, "name") || "ncm-override-#{String.slice(uid, 0, 24)}"
    purpose = fetch_str(attrs, "purpose") || "ncm_config"
    auth_method = fetch_str(attrs, "auth_method") || "username_password"
    host_key_policy = fetch_str(attrs, "ssh_host_key_policy") || "known_hosts"
    username = fetch_str(attrs, "username") || ""
    password = fetch_raw_str(attrs, "password")
    private_key = fetch_raw_str(attrs, "private_key")
    enable_password = fetch_raw_str(attrs, "enable_password") || ""

    with {:ok, port} <- normalize_port(Map.get(attrs, "port") || Map.get(attrs, :port) || 22),
         {:ok, priority} <-
           normalize_priority(Map.get(attrs, "priority") || Map.get(attrs, :priority) || 10),
         true <- purpose in @allowed_purposes || {:error, {:invalid_purpose, purpose}},
         true <-
           auth_method in @allowed_auth_methods || {:error, {:unsupported_auth_method, auth_method}},
         true <-
           host_key_policy in @allowed_host_key_policies ||
             {:error, {:invalid_host_key_policy, host_key_policy}} do
      values =
        %{"username" => username}
        |> maybe_put_secret("password", password, auth_method == "username_password")
        |> maybe_put_secret("private_key", private_key, auth_method == "ssh_private_key")
        |> maybe_put_non_empty("enable_password", enable_password)

      {:ok,
       %{
         name: name,
         purpose: purpose,
         auth_method: auth_method,
         host_key_policy: String.to_existing_atom(host_key_policy),
         values: values,
         port: port,
         priority: priority,
         has_enable_password?: enable_password != ""
       }}
    end
  end

  defp build_override_secret_attrs(normalized) do
    with {:ok, descriptor} <- NativeDescriptors.fetch("ncm") do
      CredentialSecretBuilder.build(descriptor, normalized.auth_method, normalized.values, %{
        name: normalized.name
      })
    end
  end

  defp persist_override_atomically(uid, normalized, secret_attrs, actor, opts) do
    secret_creator = Keyword.get(opts, :secret_creator, &NetworkCredentialSecret.create_secret/2)
    rule_creator = Keyword.get(opts, :rule_creator, &NetworkCredentialRule.create_rule/2)

    case Repo.transaction(fn ->
           with {:ok, secret} <- secret_creator.(secret_attrs, actor: actor),
                {:ok, rule} <-
                  create_device_rule(uid, normalized, secret.id, actor, rule_creator) do
             rule
           else
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, rule} -> {:ok, rule}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_device_rule(uid, normalized, secret_id, actor, rule_creator) do
    escaped =
      uid
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")

    rule_attrs = %{
      name: normalized.name,
      enabled: true,
      priority: normalized.priority,
      provider: "ncm",
      auth_method: normalized.auth_method,
      purpose: normalized.purpose,
      target_query: "in:devices uid:\"#{escaped}\"",
      scope_type: :device,
      scope_value: uid,
      secret_id: secret_id,
      allowed_ports: [normalized.port],
      ssh_host_key_policy: normalized.host_key_policy
    }

    rule_creator.(rule_attrs, actor: actor)
  end

  defp maybe_put_secret(map, key, val, true) when is_binary(val), do: Map.put(map, key, val)
  defp maybe_put_secret(map, _key, _val, _), do: map

  defp maybe_put_non_empty(map, key, val) when is_binary(val) and val != "", do: Map.put(map, key, val)

  defp maybe_put_non_empty(map, _key, _val), do: map

  defp normalize_operation(op) when op in ["backup", "diagnostic", "script", "rollback"], do: {:ok, op}

  defp normalize_operation(other), do: {:error, {:invalid_operation, other}}

  defp normalize_port(p) when is_integer(p) and p >= 1 and p <= 65_535, do: {:ok, p}

  defp normalize_port(p) when is_binary(p) do
    case Integer.parse(String.trim(p)) do
      {n, ""} when n >= 1 and n <= 65_535 -> {:ok, n}
      _ -> {:error, :invalid_port}
    end
  end

  defp normalize_port(_), do: {:error, :invalid_port}

  defp normalize_priority(p) when is_integer(p) and p >= 0 and p <= 10_000, do: {:ok, p}

  defp normalize_priority(p) when is_binary(p) do
    case Integer.parse(String.trim(p)) do
      {n, ""} when n >= 0 and n <= 10_000 -> {:ok, n}
      _ -> {:error, :invalid_priority}
    end
  end

  defp normalize_priority(_), do: {:error, :invalid_priority}

  defp fetch_str(map, key) do
    case fetch_raw_str(map, key) do
      val when is_binary(val) -> Ncm.non_blank(val)
      _ -> nil
    end
  end

  defp fetch_raw_str(map, key) do
    case Map.get(map, key) do
      val when is_binary(val) ->
        val

      nil ->
        atom_key =
          try do
            String.to_existing_atom(key)
          rescue
            ArgumentError -> nil
          end

        if atom_key && is_binary(Map.get(map, atom_key)), do: Map.get(map, atom_key)

      _ ->
        nil
    end
  end

  defp validate_non_blank(val, err) when is_binary(val) do
    case Ncm.non_blank(val) do
      nil -> {:error, err}
      trimmed -> {:ok, trimmed}
    end
  end

  defp validate_non_blank(_, err), do: {:error, err}
end

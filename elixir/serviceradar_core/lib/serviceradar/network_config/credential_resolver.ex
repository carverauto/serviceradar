defmodule ServiceRadar.NetworkConfig.CredentialResolver do
  @moduledoc """
  Canonical scoped SSH credential resolver for NCM targets using unified
  `platform.network_credential_rules` and `platform.network_credential_secrets`
  (`ServiceRadar.Credentials.SecretBroker`).

  Resolution order:
  1. Explicit `credential_rule_id` (from profile or execution metadata) if bound.
  2. Enabled `NetworkCredentialRule` rows for SSH (`provider in ["ncm", "ssh"]`,
     `auth_method in [:ssh_private_key, :username_password]`), ordered by
     `(priority ASC, inserted_at ASC)`, matching the target's edge scope AND
     `target_query`.

  Fails closed when no matching rule exists or secret resolution fails.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialRulePreview
  alias ServiceRadar.Credentials.SecretBroker

  require Ash.Query

  @allowed_providers ["ncm", "ssh"]
  @allowed_auth_methods [:ssh_private_key, :username_password]

  @type resolved_ssh :: %{
          rule_id: String.t(),
          username: String.t(),
          password: String.t(),
          private_key_pem: String.t(),
          ssh_host_key_policy: String.t(),
          expected_host_key: String.t(),
          port: pos_integer()
        }

  @spec resolve_for_target(map(), keyword()) :: {:ok, resolved_ssh()} | {:error, term()}
  def resolve_for_target(target_ctx, opts \\ []) when is_map(target_ctx) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_credential_resolver))
    explicit_rule_id = Map.get(target_ctx, :credential_rule_id)

    with {:ok, %NetworkCredentialRule{} = rule} <-
           find_matching_rule(explicit_rule_id, target_ctx, actor, opts),
         {:ok, resolved} <-
           resolve_secret(rule, actor, opts) do
      {:ok, build_ssh_credentials(rule, resolved, target_ctx)}
    end
  end

  defp find_matching_rule(rule_id, target_ctx, actor, opts)
       when is_binary(rule_id) and rule_id != "" do
    rule_loader = Keyword.get(opts, :rule_loader, &NetworkCredentialRule.get_by_id/2)

    with {:ok, %NetworkCredentialRule{} = rule} <- rule_loader.(rule_id, actor: actor),
         :ok <- validate_rule_eligible(rule),
         true <- rule_matches_scope?(rule, target_ctx) do
      {:ok, rule}
    else
      false -> {:error, :credential_rule_scope_mismatch}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :credential_rule_not_found}
    end
  end

  defp find_matching_rule(_nil_or_empty, target_ctx, actor, opts) do
    rules_loader = Keyword.get(opts, :rules_loader, &load_candidate_rules/1)

    with {:ok, rules} <- rules_loader.(actor) do
      rules
      |> Enum.filter(&(&1.enabled == true and &1.auth_method in @allowed_auth_methods))
      |> Enum.sort_by(&{&1.priority || 100, &1.inserted_at})
      |> Enum.find(fn rule ->
        rule_matches_scope?(rule, target_ctx) and rule_matches_target_query?(rule, target_ctx, opts)
      end)
      |> case do
        %NetworkCredentialRule{} = matched -> {:ok, matched}
        nil -> {:error, :no_matching_credential_rule}
      end
    end
  end

  defp load_candidate_rules(actor) do
    NetworkCredentialRule
    |> Ash.Query.filter(
      enabled == true and provider in ^@allowed_providers and
        auth_method in ^@allowed_auth_methods
    )
    |> Ash.Query.sort(priority: :asc, inserted_at: :asc)
    |> Ash.read(actor: actor)
  end

  defp validate_rule_eligible(%NetworkCredentialRule{enabled: false}),
    do: {:error, :credential_rule_disabled}

  defp validate_rule_eligible(%NetworkCredentialRule{auth_method: method})
       when method not in @allowed_auth_methods,
       do: {:error, {:unsupported_auth_method, method}}

  defp validate_rule_eligible(%NetworkCredentialRule{}), do: :ok

  @doc false
  def rule_matches_scope?(%NetworkCredentialRule{} = rule, target_ctx) do
    scope_value = rule.scope_value

    case rule.scope_type do
      :device ->
        Map.get(target_ctx, :device_uid) == scope_value

      :agent ->
        Map.get(target_ctx, :agent_id) == scope_value

      :gateway ->
        Map.get(target_ctx, :gateway_id) == scope_value

      :partition ->
        Map.get(target_ctx, :partition) == scope_value

      :pool ->
        Map.get(target_ctx, :pool_id) == scope_value

      nil ->
        true

      _ ->
        false
    end
  end

  defp rule_matches_target_query?(%NetworkCredentialRule{} = rule, target_ctx, opts) do
    device_uid = Map.get(target_ctx, :device_uid)

    case Keyword.get(opts, :target_matcher) do
      fun when is_function(fun, 2) ->
        fun.(rule, target_ctx)

      nil ->
        case NetworkCredentialRulePreview.preview_rule(
               rule,
               Keyword.merge([detect_conflicts?: false], Keyword.take(opts, [:resolver]))
             ) do
          {:ok, %{scoped_device_uids: uids}} -> MapSet.member?(uids, device_uid)
          _ -> false
        end
    end
  end

  defp resolve_secret(rule, actor, opts) do
    secret_resolver =
      Keyword.get(opts, :secret_resolver, &SecretBroker.resolve_network_credential_secret/2)

    secret_resolver.(rule.secret_id, actor: actor)
  end

  defp build_ssh_credentials(rule, resolved, target_ctx) do
    username =
      get_in(resolved, [:secret, :username]) ||
        (is_struct(resolved[:secret]) and Map.get(resolved.secret, :username)) || ""

    default_port =
      case rule.allowed_ports do
        [p | _] when is_integer(p) and p > 0 -> p
        _ -> 22
      end

    %{
      rule_id: rule.id,
      username: username,
      password: if(rule.auth_method == :username_password, do: resolved.value || "", else: ""),
      private_key_pem:
        if(rule.auth_method == :ssh_private_key, do: resolved.value || "", else: ""),
      ssh_host_key_policy: to_string(rule.ssh_host_key_policy || :known_hosts),
      expected_host_key: get_in(rule.metadata || %{}, ["expected_host_key"]) || "",
      port: Map.get(target_ctx, :port) || default_port
    }
  end
end

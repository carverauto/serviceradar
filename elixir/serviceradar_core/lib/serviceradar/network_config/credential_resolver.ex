defmodule ServiceRadar.NetworkConfig.CredentialResolver do
  @moduledoc """
  Canonical scoped SSH credential resolver for NCM targets using unified
  `platform.network_credential_rules` and `platform.network_credential_secrets`
  (`ServiceRadar.Credentials.SecretBroker`).

  Resolution order:
  1. Explicit `credential_rule_id` (from profile or execution metadata) if bound.
  2. Enabled `NetworkCredentialRule` rows for NCM (`provider == "ncm"`,
     `auth_method in ["ssh_private_key", "username_password"]`), ordered by
     specificity (`:device` or single-device `uid:` target query before `:pool`,
     `:agent`, `:gateway`, `:partition`), then `(priority ASC, inserted_at ASC, id ASC)`.

  Every rule selection (explicit or automatic) enforces canonical eligibility:
  enabled flag, provider, persisted string `auth_method`, operation-scoped
  `purpose` (`ncm_backup` for read-only backups/diagnostics; `ncm_config` for
  all operations including scripts/restores/rollbacks), edge scope,
  `allowed_ports`, and SRQL `target_query` membership. Fails closed when no
  matching rule exists or secret resolution fails.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialRulePreview
  alias ServiceRadar.Credentials.SecretBroker

  require Ash.Query

  @allowed_providers ["ncm"]
  @allowed_auth_methods ["ssh_private_key", "username_password"]
  @read_only_purposes ["ncm_backup", "ncm_config"]
  @mutation_purposes ["ncm_config"]
  @allowed_purposes ["ncm_config", "ncm_backup"]
  @max_candidates 5
  @single_device_query_re ~r/\Ain:devices\s+uid:(?:"([^"]+)"|([^\s()]+))\s*\z/i

  @type resolved_ssh :: %{
          rule_id: String.t(),
          username: String.t(),
          password: String.t(),
          private_key_pem: String.t(),
          enable_password: String.t(),
          ssh_host_key_policy: String.t(),
          expected_host_key: String.t(),
          port: pos_integer()
        }

  @spec max_candidates() :: pos_integer()
  def max_candidates, do: @max_candidates

  @spec resolve_for_target(map(), keyword()) :: {:ok, resolved_ssh()} | {:error, term()}
  def resolve_for_target(target_ctx, opts \\ []) when is_map(target_ctx) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_credential_resolver))
    explicit_rule_id = Map.get(target_ctx, :credential_rule_id)

    with {:ok, %NetworkCredentialRule{} = rule} <-
           find_matching_rule(explicit_rule_id, target_ctx, actor, opts),
         {:ok, resolved} <- resolve_secret(rule, actor, opts) do
      build_ssh_credentials(rule, resolved, target_ctx)
    end
  end

  @doc """
  Return ordered matching credential rules (capped at `@max_candidates`) for
  fallback-chain dispatch on SSH/enable authentication failures.
  """
  @spec list_matching_rules(map(), keyword()) ::
          {:ok, [NetworkCredentialRule.t()]} | {:error, term()}
  def list_matching_rules(target_ctx, opts \\ []) when is_map(target_ctx) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_credential_resolver))
    explicit_rule_id = Map.get(target_ctx, :credential_rule_id)
    tried_ids = MapSet.new(Keyword.get(opts, :exclude_rule_ids, []))

    if is_binary(explicit_rule_id) and explicit_rule_id != "" do
      with {:ok, rule} <- find_matching_rule(explicit_rule_id, target_ctx, actor, opts) do
        if MapSet.member?(tried_ids, rule.id),
          do: {:error, :no_matching_credential_rule},
          else: {:ok, [rule]}
      end
    else
      rules_loader = Keyword.get(opts, :rules_loader, &load_candidate_rules/1)
      limit = clamp_candidate_limit(Keyword.get(opts, :max_candidates, @max_candidates))

      with {:ok, rules} <- rules_loader.(actor) do
        matched =
          rules
          |> sort_rules_by_specificity()
          |> Stream.filter(fn rule ->
            not MapSet.member?(tried_ids, rule.id) and
              validate_rule_for_target(rule, target_ctx, opts) == :ok
          end)
          |> Enum.take(limit)

        if matched == [],
          do: {:error, :no_matching_credential_rule},
          else: {:ok, matched}
      end
    end
  end

  @doc "Resolve the first eligible credential rule not present in `:exclude_rule_ids`."
  @spec resolve_next_for_target(map(), keyword()) ::
          {:ok, resolved_ssh(), non_neg_integer()} | {:error, term()}
  def resolve_next_for_target(target_ctx, opts \\ []) when is_map(target_ctx) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_credential_resolver))

    with {:ok, [rule | rest]} <- list_matching_rules(target_ctx, opts),
         {:ok, resolved} <- resolve_secret(rule, actor, opts),
         {:ok, creds} <- build_ssh_credentials(rule, resolved, target_ctx) do
      {:ok, creds, length(rest)}
    end
  end

  @doc """
  Return redacted rule metadata for the device's effective credential rule and
  ordered fallback chain. Never returns plaintext secrets or key material.
  """
  @spec describe_effective_rule(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def describe_effective_rule(target_ctx, opts \\ []) when is_map(target_ctx) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_credential_resolver))

    case list_matching_rules(target_ctx, opts) do
      {:ok, [primary | fallbacks]} ->
        {:ok,
         %{
           effective_rule: summarize_rule(primary, target_ctx, actor, opts),
           fallback_rules: Enum.map(fallbacks, &summarize_rule(&1, target_ctx, actor, opts))
         }}

      {:error, :no_matching_credential_rule} ->
        {:ok, %{effective_rule: nil, fallback_rules: []}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp summarize_rule(%NetworkCredentialRule{} = rule, target_ctx, actor, opts) do
    base = %{
      "rule_id" => rule.id,
      "name" => rule.name,
      "priority" => rule.priority || 100,
      "specificity" => specificity_label(rule),
      "scope_type" => to_string(rule.scope_type),
      "provider" => rule.provider,
      "auth_method" => rule.auth_method,
      "purpose" => rule.purpose,
      "port" => effective_port(rule, target_ctx)
    }

    if Keyword.get(opts, :include_enable_password_status?, false) do
      Map.put(base, "has_enable_password", rule_has_enable_password?(rule, actor, opts))
    else
      base
    end
  end

  defp rule_has_enable_password?(%NetworkCredentialRule{} = rule, actor, opts) do
    case resolve_secret(rule, actor, opts) do
      {:ok, resolved} ->
        payload = parse_broker_payload(Map.get(resolved, :value))
        val = Map.get(payload, "enable_password")
        is_binary(val) and val != ""

      _ ->
        false
    end
  end

  defp find_matching_rule(rule_id, target_ctx, actor, opts)
       when is_binary(rule_id) and rule_id != "" do
    rule_loader = Keyword.get(opts, :rule_loader, &NetworkCredentialRule.get_by_id/2)

    with {:ok, %NetworkCredentialRule{} = rule} <- rule_loader.(rule_id, actor: actor),
         :ok <- validate_rule_for_target(rule, target_ctx, opts) do
      {:ok, rule}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :credential_rule_not_found}
    end
  end

  defp find_matching_rule(_nil_or_empty, target_ctx, actor, opts) do
    case list_matching_rules(
           target_ctx,
           opts |> Keyword.put(:actor, actor) |> Keyword.put(:max_candidates, 1)
         ) do
      {:ok, [matched | _]} -> {:ok, matched}
      {:error, reason} -> {:error, reason}
    end
  end

  defp clamp_candidate_limit(n) when is_integer(n) and n >= 1, do: min(n, @max_candidates)
  defp clamp_candidate_limit(_), do: @max_candidates

  defp sort_rules_by_specificity(rules) do
    Enum.sort_by(rules, fn rule ->
      {
        rule_specificity_rank(rule),
        rule.priority || 100,
        inserted_at_sort_key(rule.inserted_at),
        to_string(rule.id || "")
      }
    end)
  end

  defp rule_specificity_rank(%NetworkCredentialRule{} = rule) do
    cond do
      rule.scope_type == :device -> 0
      single_device_target_query?(rule.target_query) -> 0
      rule.scope_type == :pool -> 1
      rule.scope_type == :agent -> 2
      rule.scope_type == :gateway -> 3
      rule.scope_type == :partition -> 4
      true -> 5
    end
  end

  defp specificity_label(%NetworkCredentialRule{} = rule) do
    if rule.scope_type == :device or single_device_target_query?(rule.target_query),
      do: "device_override",
      else: to_string(rule.scope_type)
  end

  defp single_device_target_query?(query) when is_binary(query) do
    case Regex.run(@single_device_query_re, String.trim(query), capture: :all_but_first) do
      [quoted] -> valid_single_device_uid?(quoted)
      [quoted, ""] -> valid_single_device_uid?(quoted)
      ["", bare] -> valid_single_device_uid?(bare)
      _ -> false
    end
  end

  defp single_device_target_query?(_), do: false

  defp valid_single_device_uid?(uid),
    do: is_binary(uid) and uid != "" and not String.contains?(uid, "%")

  defp inserted_at_sort_key(%DateTime{} = dt), do: DateTime.to_unix(dt, :microsecond)
  defp inserted_at_sort_key(_), do: 0

  defp load_candidate_rules(actor) do
    NetworkCredentialRule
    |> Ash.Query.filter(
      enabled == true and provider in ^@allowed_providers and
        auth_method in ^@allowed_auth_methods and purpose in ^@allowed_purposes
    )
    |> Ash.Query.sort(priority: :asc, inserted_at: :asc)
    |> Ash.read(actor: actor)
  end

  defp validate_rule_for_target(%NetworkCredentialRule{} = rule, target_ctx, opts) do
    cond do
      rule.enabled != true ->
        {:error, :credential_rule_disabled}

      rule.provider not in @allowed_providers ->
        {:error, {:unsupported_credential_provider, rule.provider}}

      rule.auth_method not in @allowed_auth_methods ->
        {:error, {:unsupported_auth_method, rule.auth_method}}

      not rule_matches_purpose?(rule, target_ctx) ->
        {:error, {:credential_rule_purpose_mismatch, rule.purpose}}

      not rule_matches_scope?(rule, target_ctx) ->
        {:error, :credential_rule_scope_mismatch}

      not rule_matches_port?(rule, target_ctx) ->
        {:error, {:credential_rule_port_not_allowed, effective_port(rule, target_ctx)}}

      not rule_matches_target_query?(rule, target_ctx, opts) ->
        {:error, :credential_rule_target_mismatch}

      true ->
        :ok
    end
  end

  defp rule_matches_purpose?(%NetworkCredentialRule{purpose: purpose}, target_ctx) do
    allowed = allowed_purposes_for_operation(Map.get(target_ctx, :operation))

    case Map.get(target_ctx, :purpose) do
      expected when is_binary(expected) and expected != "" ->
        purpose == expected and purpose in allowed

      _ ->
        purpose in allowed
    end
  end

  defp allowed_purposes_for_operation(op) when op in ["backup", "diagnostic"],
    do: @read_only_purposes

  defp allowed_purposes_for_operation(op) when op in ["script", "rollback"],
    do: @mutation_purposes

  defp allowed_purposes_for_operation(_unknown), do: []

  @doc false
  def rule_matches_scope?(%NetworkCredentialRule{} = rule, target_ctx) do
    scope_value = rule.scope_value

    case rule.scope_type do
      :device ->
        is_binary(scope_value) and scope_value != "" and
          Map.get(target_ctx, :device_uid) == scope_value

      :agent ->
        is_binary(scope_value) and scope_value != "" and
          Map.get(target_ctx, :agent_id) == scope_value

      :gateway ->
        is_binary(scope_value) and scope_value != "" and
          Map.get(target_ctx, :gateway_id) == scope_value

      :partition ->
        is_binary(scope_value) and scope_value != "" and
          Map.get(target_ctx, :partition) == scope_value

      :pool ->
        is_binary(scope_value) and scope_value != "" and
          Map.get(target_ctx, :pool_id) == scope_value

      _ ->
        false
    end
  end

  defp rule_matches_port?(%NetworkCredentialRule{allowed_ports: ports}, target_ctx)
       when is_list(ports) and ports != [] do
    effective = Map.get(target_ctx, :port) || hd(ports)
    is_integer(effective) and effective in ports
  end

  defp rule_matches_port?(%NetworkCredentialRule{}, target_ctx) do
    port = Map.get(target_ctx, :port)
    is_nil(port) or (is_integer(port) and port >= 1 and port <= 65_535)
  end

  defp effective_port(%NetworkCredentialRule{allowed_ports: [p | _]}, target_ctx) do
    Map.get(target_ctx, :port) || p
  end

  defp effective_port(%NetworkCredentialRule{}, target_ctx) do
    Map.get(target_ctx, :port) || 22
  end

  defp rule_matches_target_query?(%NetworkCredentialRule{} = rule, target_ctx, opts) do
    device_uid = Map.get(target_ctx, :device_uid)

    case Keyword.get(opts, :target_matcher) do
      fun when is_function(fun, 2) ->
        fun.(rule, target_ctx)

      nil ->
        if is_binary(device_uid) and device_uid != "" do
          scoped_rule = %{
            rule
            | target_query: scope_target_query_to_device(rule.target_query, device_uid)
          }

          case NetworkCredentialRulePreview.preview_rule(
                 scoped_rule,
                 Keyword.merge([detect_conflicts?: false], Keyword.take(opts, [:resolver]))
               ) do
            {:ok, %{scoped_device_uids: uids}} -> MapSet.member?(uids, device_uid)
            _ -> false
          end
        else
          false
        end
    end
  end

  @doc false
  def scope_target_query_to_device(target_query, device_uid)
      when is_binary(target_query) and is_binary(device_uid) and device_uid != "" do
    trimmed = String.trim(target_query)

    cond do
      not Regex.match?(~r/\Ain:devices(?:\s|$)/i, trimmed) ->
        trimmed

      String.contains?(device_uid, ["\n", "\r"]) ->
        trimmed

      Regex.match?(~r/(?:^|\s)(?:or|\(|limit:|sort:|stats:)/i, trimmed) ->
        trimmed

      true ->
        escaped =
          device_uid
          |> String.replace("\\", "\\\\")
          |> String.replace("\"", "\\\"")

        rest = String.trim_leading(binary_part(trimmed, 10, byte_size(trimmed) - 10))
        limit_clause = if String.contains?(device_uid, "%"), do: "", else: " limit:1"

        if rest == "" do
          "in:devices uid:\"#{escaped}\"#{limit_clause}"
        else
          "in:devices uid:\"#{escaped}\" #{rest}#{limit_clause}"
        end
    end
  end

  def scope_target_query_to_device(target_query, _device_uid), do: target_query

  defp resolve_secret(rule, actor, opts) do
    secret_resolver =
      Keyword.get(opts, :secret_resolver, &SecretBroker.resolve_network_credential_secret/2)

    secret_resolver.(rule.secret_id, actor: actor)
  end

  defp build_ssh_credentials(rule, resolved, target_ctx) do
    payload = parse_broker_payload(Map.get(resolved, :value))
    secret_struct = Map.get(resolved, :secret)

    username =
      non_blank(Map.get(payload, "username")) ||
        non_blank(is_map(secret_struct) && Map.get(secret_struct, :username)) ||
        ""

    password =
      if rule.auth_method == "username_password" do
        Map.get(payload, "password") || Map.get(payload, :scalar) || ""
      else
        ""
      end

    private_key_pem =
      if rule.auth_method == "ssh_private_key" do
        Map.get(payload, "private_key") ||
          Map.get(payload, "private_key_pem") ||
          Map.get(payload, :scalar) ||
          ""
      else
        ""
      end

    enable_password =
      case Map.get(payload, "enable_password") do
        val when is_binary(val) -> val
        _ -> ""
      end

    cond do
      username == "" ->
        {:error, :missing_credential_username}

      rule.auth_method == "username_password" and password == "" ->
        {:error, :missing_credential_password}

      rule.auth_method == "ssh_private_key" and private_key_pem == "" ->
        {:error, :missing_credential_private_key}

      true ->
        {:ok,
         %{
           rule_id: rule.id,
           username: username,
           password: password,
           private_key_pem: private_key_pem,
           enable_password: enable_password,
           ssh_host_key_policy: to_string(rule.ssh_host_key_policy || :known_hosts),
           expected_host_key: get_in(rule.metadata || %{}, ["expected_host_key"]) || "",
           port: effective_port(rule, target_ctx)
         }}
    end
  end

  defp parse_broker_payload(value) when is_binary(value) and value != "" do
    case Jason.decode(value) do
      {:ok, map} when is_map(map) -> map
      _ -> %{scalar: value}
    end
  end

  defp parse_broker_payload(_), do: %{}

  defp non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_), do: nil
end

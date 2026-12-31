defmodule ServiceRadar.NetworkConfig.Compliance do
  @moduledoc """
  Declarative configuration compliance evaluator backed exclusively by
  `network_config_nif`, built-in hardening policy pack seeding, and
  revision evaluation persistence.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.CompliancePack
  alias ServiceRadar.NetworkConfig.ComplianceResult
  alias ServiceRadar.NetworkConfig.Native
  alias ServiceRadar.NetworkConfig.Revision

  @valid_scopes ~w(full stanza)
  @valid_requirements ~w(required forbidden)
  @valid_modes ~w(all any none)
  @valid_match_kinds ~w(whole_line literal regex)

  @spec evaluate(String.t(), [map()], [map()]) :: {:ok, map()} | {:error, String.t()}
  def evaluate(body, stanzas, rules)
      when is_binary(body) and is_list(stanzas) and is_list(rules) do
    with :ok <- validate_rules(rules) do
      stanzas_json = Jason.encode!(Enum.map(stanzas, &stanza_wire/1))
      rules_json = Jason.encode!(Enum.map(rules, &rule_wire/1))

      case Native.evaluate_compliance_json(body, stanzas_json, rules_json) do
        {:ok, json} -> json |> Jason.decode() |> format_decode()
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    error -> handle_nif_error(error)
  end

  @spec validate_rules([map()]) :: :ok | {:error, String.t()}
  def validate_rules(rules) when is_list(rules) do
    Enum.reduce_while(rules, :ok, fn rule, :ok ->
      case validate_rule(rule) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def validate_rules(_), do: {:error, "rules must be a list"}

  @doc "Seed all built-in hardening policy packs idempotently in CNPG."
  @spec seed_builtin_packs(keyword()) :: {:ok, [CompliancePack.t()]} | {:error, term()}
  def seed_builtin_packs(opts \\ []) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_compliance))

    builtin_packs()
    |> Enum.reduce_while({:ok, []}, fn attrs, {:ok, acc} ->
      case CompliancePack.create(attrs, actor: actor) do
        {:ok, pack} -> {:cont, {:ok, [pack | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, packs} -> {:ok, Enum.reverse(packs)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Evaluate a captured revision against every enabled compliance pack whose
  `vendor_syntaxes` applies to `revision.vendor_syntax` (or empty list for all
  vendors) and persist each verdict via `ComplianceResult.record/2`.
  """
  @spec evaluate_revision(Revision.t(), [map()], keyword()) ::
          {:ok, [ComplianceResult.t()]} | {:error, term()}
  def evaluate_revision(%Revision{} = revision, stanzas, opts \\ []) when is_list(stanzas) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_compliance))
    now = Keyword.get(opts, :evaluated_at, DateTime.utc_now())

    with {:ok, packs} <- load_enabled_packs(actor) do
      applicable =
        Enum.filter(packs, fn pack ->
          pack.vendor_syntaxes == [] or revision.vendor_syntax in pack.vendor_syntaxes
        end)

      applicable
      |> Enum.reduce_while({:ok, []}, fn pack, {:ok, acc} ->
        with {:ok, eval} <- evaluate(revision.body, stanzas, pack.rules),
             {:ok, result} <-
               ComplianceResult.record(
                 %{
                   pack_id: pack.id,
                   pack_name: pack.name,
                   device_uid: revision.device_uid,
                   revision_id: revision.id,
                   status: if(eval["status"] == "compliant", do: :compliant, else: :non_compliant),
                   passed_count: eval["passed_count"] || 0,
                   failed_count: eval["failed_count"] || 0,
                   findings: eval["findings"] || [],
                   evaluated_at: now
                 },
                 actor: actor
               ) do
          {:cont, {:ok, [result | acc]}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, results} -> {:ok, Enum.reverse(results)}
        {:error, _} = err -> err
      end
    end
  end

  @doc "Built-in baseline hardening policy packs."
  @spec builtin_packs() :: [map()]
  def builtin_packs do
    [
      %{
        name: "cisco-eos-mgmt-hardening",
        description:
          "Baseline management-plane hardening for Cisco IOS/IOS-XE, NX-OS, IOS-XR, and Arista EOS.",
        vendor_syntaxes: ["cisco_ios", "cisco_nxos", "cisco_iosxr", "arista_eos"],
        builtin: true,
        enabled: true,
        rules: [
          %{
            "id" => "mgmt-no-http-server",
            "title" => "Disable plain HTTP management server",
            "severity" => "high",
            "scope" => "full",
            "stanza_kind" => nil,
            "requirement" => "required",
            "mode" => "all",
            "match_kind" => "whole_line",
            "patterns" => ["no ip http server"],
            "remediation" => "Apply 'no ip http server' in global configuration."
          },
          %{
            "id" => "mgmt-forbid-http-server",
            "title" => "Forbid enabled HTTP management server",
            "severity" => "high",
            "scope" => "full",
            "stanza_kind" => nil,
            "requirement" => "forbidden",
            "mode" => "any",
            "match_kind" => "whole_line",
            "patterns" => ["ip http server"],
            "remediation" => "Remove 'ip http server' and restrict access to HTTPS/SSH."
          },
          %{
            "id" => "mgmt-ntp-configured",
            "title" => "Require NTP server configuration",
            "severity" => "medium",
            "scope" => "full",
            "stanza_kind" => nil,
            "requirement" => "required",
            "mode" => "any",
            "match_kind" => "regex",
            "patterns" => ["^\\s*ntp\\s+server\\s+\\S+"],
            "remediation" => "Configure at least one authenticated NTP server."
          },
          %{
            "id" => "mgmt-syslog-configured",
            "title" => "Require remote syslog host",
            "severity" => "medium",
            "scope" => "full",
            "stanza_kind" => nil,
            "requirement" => "required",
            "mode" => "any",
            "match_kind" => "regex",
            "patterns" => [
              "^\\s*logging\\s+(?:host\\s+(?:vrf\\s+\\S+\\s+)?\\S+|(?:\\d{1,3}\\.){3}\\d{1,3}\\b|[0-9a-fA-F:]+:[0-9a-fA-F:]+)"
            ],
            "remediation" => "Configure remote syslog forwarding."
          }
        ]
      },
      %{
        name: "junos-vyos-mgmt-hardening",
        description: "Baseline management-plane hardening for Juniper Junos and VyOS.",
        vendor_syntaxes: ["juniper_junos", "vyos"],
        builtin: true,
        enabled: true,
        rules: [
          %{
            "id" => "junos-forbid-telnet",
            "title" => "Forbid unencrypted Telnet service",
            "severity" => "high",
            "scope" => "full",
            "stanza_kind" => nil,
            "requirement" => "forbidden",
            "mode" => "any",
            "match_kind" => "whole_line",
            "patterns" => ["set system services telnet", "set service telnet"],
            "remediation" => "Disable telnet and enforce SSH."
          },
          %{
            "id" => "junos-ntp-present",
            "title" => "Require NTP server configuration",
            "severity" => "medium",
            "scope" => "full",
            "stanza_kind" => nil,
            "requirement" => "required",
            "mode" => "any",
            "match_kind" => "regex",
            "patterns" => [
              "^\\s*set\\s+system\\s+ntp\\s+server\\s+\\S+",
              "^\\s*ntp\\s*\\{"
            ],
            "remediation" => "Configure NTP servers."
          }
        ]
      },
      %{
        name: "routeros-mgmt-hardening",
        description: "Baseline hardening for MikroTik RouterOS.",
        vendor_syntaxes: ["mikrotik_routeros"],
        builtin: true,
        enabled: true,
        rules: [
          %{
            "id" => "mgmt-forbid-plain-www",
            "title" => "Forbid unencrypted management API",
            "severity" => "high",
            "scope" => "full",
            "stanza_kind" => nil,
            "requirement" => "forbidden",
            "mode" => "any",
            "match_kind" => "literal",
            "patterns" => ["set telnet disabled=no", "set www disabled=no"],
            "remediation" => "Disable telnet and plain HTTP management services."
          }
        ]
      }
    ]
  end

  defp load_enabled_packs(actor) do
    with {:ok, packs} <- CompliancePack.list_enabled(actor: actor) do
      if Enum.any?(packs, & &1.builtin) do
        {:ok, packs}
      else
        with {:ok, _seeded} <- seed_builtin_packs(actor: actor) do
          CompliancePack.list_enabled(actor: actor)
        end
      end
    end
  end

  defp validate_rule(rule) when is_map(rule) do
    id = get_field(rule, "id", "")
    scope = get_field(rule, "scope", "")
    stanza_kind = get_field(rule, "stanza_kind", nil)
    requirement = get_field(rule, "requirement", "")
    mode = get_field(rule, "mode", "")
    match_kind = get_field(rule, "match_kind", "")
    patterns = get_field(rule, "patterns", nil)

    cond do
      not is_binary(id) or String.trim(id) == "" ->
        {:error, "compliance rule is missing id"}

      scope not in @valid_scopes ->
        {:error, "compliance rule '#{id}' has invalid scope '#{inspect(scope)}'"}

      scope == "stanza" and (not is_binary(stanza_kind) or String.trim(stanza_kind) == "") ->
        {:error, "compliance rule '#{id}' with scope 'stanza' requires stanza_kind"}

      requirement not in @valid_requirements ->
        {:error, "compliance rule '#{id}' has invalid requirement '#{inspect(requirement)}'"}

      mode not in @valid_modes ->
        {:error, "compliance rule '#{id}' has invalid mode '#{inspect(mode)}'"}

      match_kind not in @valid_match_kinds ->
        {:error, "compliance rule '#{id}' has invalid match_kind '#{inspect(match_kind)}'"}

      not is_list(patterns) or patterns == [] ->
        {:error, "compliance rule '#{id}' must declare at least one pattern"}

      true ->
        validate_patterns(id, match_kind, patterns)
    end
  end

  defp validate_rule(_), do: {:error, "compliance rule must be a map"}

  defp validate_patterns(id, match_kind, patterns) do
    Enum.reduce_while(patterns, :ok, fn pattern, :ok ->
      cond do
        not is_binary(pattern) or String.trim(pattern) == "" ->
          {:halt, {:error, "compliance rule '#{id}' contains an empty pattern"}}

        match_kind == "regex" ->
          case Regex.compile(pattern) do
            {:ok, _} -> {:cont, :ok}
            {:error, {msg, _}} -> {:halt, {:error, "compliance rule '#{id}' invalid regex: #{msg}"}}
          end

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp stanza_wire(stanza) do
    %{
      stanza_kind: Map.get(stanza, :stanza_kind) || Map.get(stanza, "stanza_kind") || "",
      stanza_key: Map.get(stanza, :stanza_key) || Map.get(stanza, "stanza_key") || "",
      parent_stanza_key:
        Map.get(stanza, :parent_stanza_key) || Map.get(stanza, "parent_stanza_key"),
      ordinal: Map.get(stanza, :ordinal) || Map.get(stanza, "ordinal") || 0,
      line_start: Map.get(stanza, :line_start) || Map.get(stanza, "line_start") || 1,
      line_end: Map.get(stanza, :line_end) || Map.get(stanza, "line_end") || 1,
      body_hash: Map.get(stanza, :body_hash) || Map.get(stanza, "body_hash") || "",
      body: Map.get(stanza, :body) || Map.get(stanza, "body") || "",
      facts_json: Map.get(stanza, :facts_json) || Map.get(stanza, "facts_json") || "{}"
    }
  end

  defp rule_wire(rule) do
    %{
      id: get_field(rule, "id", ""),
      title: get_field(rule, "title", ""),
      severity: get_field(rule, "severity", "medium"),
      scope: get_field(rule, "scope", ""),
      stanza_kind: get_field(rule, "stanza_kind", nil),
      requirement: get_field(rule, "requirement", ""),
      mode: get_field(rule, "mode", ""),
      match_kind: get_field(rule, "match_kind", ""),
      patterns: get_field(rule, "patterns", []),
      remediation: get_field(rule, "remediation", nil)
    }
  end

  defp get_field(map, key, default) do
    case Map.fetch(map, key) do
      {:ok, val} ->
        val

      :error ->
        atom =
          try do
            String.to_existing_atom(key)
          rescue
            ArgumentError -> nil
          end

        if atom && Map.has_key?(map, atom), do: Map.get(map, atom), else: default
    end
  end

  defp format_decode({:ok, val}), do: {:ok, val}
  defp format_decode({:error, err}), do: {:error, Exception.message(err)}

  defp handle_nif_error(error) do
    message = Exception.message(error)

    if String.contains?(message, "nif") do
      {:error, "network config nif is not loaded"}
    else
      {:error, message}
    end
  end
end

defmodule ServiceRadar.NetworkConfig.Compliance do
  @moduledoc """
  Declarative configuration compliance evaluator backed exclusively by
  `network_config_nif`, built-in hardening policy pack seeding, and
  revision evaluation persistence.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.ChasmCompiler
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
      case CompliancePack.seed(attrs, actor: actor) do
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

    with {:ok, packs} <- load_enabled_packs(actor),
         {:ok, existing_results} <- ComplianceResult.list_for_revision(revision.id, actor: actor) do
      existing_by_pack = Map.new(existing_results, &{&1.pack_id, &1})
      rev_vendor = ChasmCompiler.normalize_vendor(revision.vendor_syntax)

      applicable =
        Enum.filter(packs, fn pack ->
          normalized = ChasmCompiler.normalize_vendor_list(pack.vendor_syntaxes || [])
          normalized == [] or rev_vendor in normalized
        end)

      applicable
      |> Enum.reduce_while({:ok, []}, fn pack, {:ok, acc} ->
        evaluated_at =
          case Map.get(existing_by_pack, pack.id) do
            %{evaluated_at: prev} when not is_nil(prev) ->
              if DateTime.after?(prev, now), do: prev, else: now

            _ ->
              now
          end

        with {:ok, eval} <- evaluate(revision.body, stanzas, pack.rules),
             {:ok, result} <-
               ComplianceResult.record(
                 %{
                   pack_id: pack.id,
                   pack_name: pack.name,
                   device_uid: revision.device_uid,
                   revision_id: revision.id,
                   status:
                     if(eval["status"] == "compliant", do: :compliant, else: :non_compliant),
                   passed_count: eval["passed_count"] || 0,
                   failed_count: eval["failed_count"] || 0,
                   findings: eval["findings"] || [],
                   evaluated_at: evaluated_at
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
          },
          %{
            "id" => "mgmt-aaa-new-model",
            "title" => "Require AAA new-model authentication",
            "severity" => "high",
            "scope" => "full",
            "stanza_kind" => nil,
            "requirement" => "required",
            "mode" => "all",
            "match_kind" => "whole_line",
            "patterns" => ["aaa new-model"],
            "remediation" =>
              "Enable 'aaa new-model' for centralized authentication and authorization."
          },
          %{
            "id" => "mgmt-password-encryption",
            "title" => "Require service password-encryption",
            "severity" => "medium",
            "scope" => "full",
            "stanza_kind" => nil,
            "requirement" => "required",
            "mode" => "all",
            "match_kind" => "whole_line",
            "patterns" => ["service password-encryption"],
            "remediation" =>
              "Enable 'service password-encryption' so local secrets are not stored in cleartext."
          },
          %{
            "id" => "mgmt-forbid-default-snmp-community",
            "title" => "Forbid default SNMP community strings",
            "severity" => "high",
            "scope" => "full",
            "stanza_kind" => nil,
            "requirement" => "forbidden",
            "mode" => "any",
            "match_kind" => "regex",
            "patterns" => ["^\\s*snmp-server\\s+community\\s+(?:public|private)\\b"],
            "remediation" =>
              "Remove default 'public'/'private' SNMP communities and migrate to SNMPv3."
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
            "match_kind" => "regex",
            "patterns" => [
              "^\\s*set\\s+system\\s+services\\s+telnet(?:\\s|$)",
              "^\\s*set\\s+service\\s+telnet(?:\\s|$)",
              "^\\s*telnet\\s*(?:;|\\{)",
              "\\bservices\\s*\\{[^}]*\\btelnet\\s*(?:;|\\{)"
            ],
            "remediation" => "Disable telnet and enforce SSH."
          },
          %{
            "id" => "junos-ntp-present",
            "title" => "Require NTP server configuration",
            "severity" => "medium",
            "scope" => "stanza",
            "stanza_kind" => "ntp",
            "requirement" => "required",
            "mode" => "any",
            "match_kind" => "regex",
            "patterns" => [
              "^\\s*set\\s+system\\s+ntp\\s+server\\s+\\S+",
              "^\\s*set\\s+service\\s+ntp\\s+server\\s+\\S+",
              "^\\s*server\\s+['\"]?[^;\\s'\"]+['\"]?\\s*(?:;|\\{|$)"
            ],
            "remediation" => "Configure at least one NTP server."
          },
          %{
            "id" => "junos-forbid-default-snmp-community",
            "title" => "Forbid default SNMP community strings",
            "severity" => "high",
            "scope" => "stanza",
            "stanza_kind" => "snmp",
            "requirement" => "forbidden",
            "mode" => "any",
            "match_kind" => "regex",
            "patterns" => [
              "^\\s*set\\s+(?:service\\s+)?snmp\\s+community\\s+['\"]?(?:public|private)['\"]?(?:\\s|$)",
              "^\\s*community\\s+['\"]?(?:public|private)['\"]?\\s*\\{"
            ],
            "remediation" =>
              "Remove default 'public'/'private' SNMP communities and migrate to SNMPv3."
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
            "scope" => "stanza",
            "stanza_kind" => "service",
            "requirement" => "forbidden",
            "mode" => "any",
            "match_kind" => "regex",
            "patterns" => routeros_insecure_service_patterns(),
            "remediation" => "Disable telnet and plain HTTP management services."
          },
          %{
            "id" => "routeros-forbid-default-snmp-community",
            "title" => "Forbid default SNMP community strings",
            "severity" => "high",
            "scope" => "stanza",
            "stanza_kind" => "snmp",
            "requirement" => "forbidden",
            "mode" => "any",
            "match_kind" => "regex",
            "patterns" => ["\\bname=\"?(?:public|private)\"?\\b"],
            "remediation" =>
              "Remove default 'public'/'private' SNMP communities and enforce SNMPv3."
          }
        ]
      }
    ]
  end

  defp routeros_insecure_service_patterns do
    prop = ~S'[A-Za-z0-9_-]+=(?:"[^"]*"|\S+)'
    svc_list = ~S'(?:[A-Za-z0-9_-]+,)*(?:telnet|www)(?:,[A-Za-z0-9_-]+)*'

    selector =
      "(?:\"#{svc_list}\"|#{svc_list}|numbers=(?:\"#{svc_list}\"|#{svc_list})|" <>
        ~S'\[\s*find\b[^\]]*\s(?:default-)?name=(?:"(?:telnet|www)"|(?:telnet|www))(?:\s[^\]]*)?\])'

    prefix = ~S'^\s*(?:/ip\s+service\s+)?set\s+'

    [
      "#{prefix}(?:#{prop}\\s+)*#{selector}(?:\\s+#{prop})*\\s+disabled=no(?:\\s|$)",
      "#{prefix}(?:#{prop}\\s+)*disabled=no(?:\\s+#{prop})*\\s+#{selector}(?:\\s|$)"
    ]
  end

  defp load_enabled_packs(actor) do
    CompliancePack.list_enabled(actor: actor)
  end

  defp validate_rule(rule) when is_map(rule) do
    id = get_field(rule, "id", "")
    title = get_field(rule, "title", "")
    severity = get_field(rule, "severity", "medium")
    scope = get_field(rule, "scope", "")
    stanza_kind = get_field(rule, "stanza_kind", nil)
    requirement = get_field(rule, "requirement", "")
    mode = get_field(rule, "mode", "")
    match_kind = get_field(rule, "match_kind", "")
    patterns = get_field(rule, "patterns", nil)
    remediation = get_field(rule, "remediation", nil)

    cond do
      not is_binary(id) or String.trim(id) == "" ->
        {:error, "compliance rule is missing id"}

      not is_binary(title) or String.trim(title) == "" ->
        {:error, "compliance rule '#{id}' title must be a non-empty string"}

      not is_binary(severity) or String.trim(severity) == "" ->
        {:error, "compliance rule '#{id}' severity must be a non-empty string"}

      scope not in @valid_scopes ->
        {:error, "compliance rule '#{id}' has invalid scope '#{inspect(scope)}'"}

      not is_nil(stanza_kind) and (not is_binary(stanza_kind) or String.trim(stanza_kind) == "") ->
        {:error, "compliance rule '#{id}' stanza_kind must be a non-empty string or nil"}

      scope == "stanza" and (not is_binary(stanza_kind) or String.trim(stanza_kind) == "") ->
        {:error, "compliance rule '#{id}' with scope 'stanza' requires stanza_kind"}

      requirement not in @valid_requirements ->
        {:error, "compliance rule '#{id}' has invalid requirement '#{inspect(requirement)}'"}

      mode not in @valid_modes ->
        {:error, "compliance rule '#{id}' has invalid mode '#{inspect(mode)}'"}

      match_kind not in @valid_match_kinds ->
        {:error, "compliance rule '#{id}' has invalid match_kind '#{inspect(match_kind)}'"}

      not is_nil(remediation) and not is_binary(remediation) ->
        {:error, "compliance rule '#{id}' remediation must be a string or nil"}

      not is_list(patterns) or patterns == [] ->
        {:error, "compliance rule '#{id}' must declare at least one pattern"}

      true ->
        validate_patterns_with_native(rule, id, match_kind, patterns)
    end
  end

  defp validate_rule(_), do: {:error, "compliance rule must be a map"}

  defp validate_patterns_with_native(rule, id, match_kind, patterns) do
    cond do
      Enum.any?(patterns, &(not is_binary(&1) or String.trim(&1) == "")) ->
        {:error, "compliance rule '#{id}' contains an empty or non-string pattern"}

      match_kind == "regex" ->
        case Native.evaluate_compliance_json("", "[]", Jason.encode!([rule_wire(rule)])) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end

      true ->
        :ok
    end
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
      facts_json:
        Map.get(stanza, :facts_json) ||
          Map.get(stanza, "facts_json") ||
          case Map.get(stanza, :facts) || Map.get(stanza, "facts") do
            m when is_map(m) -> Jason.encode!(m)
            _ -> "{}"
          end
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

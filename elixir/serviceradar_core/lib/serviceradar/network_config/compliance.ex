defmodule ServiceRadar.NetworkConfig.Compliance do
  @moduledoc """
  Declarative configuration compliance evaluator backed by `network_config_nif`
  (with a pure-Elixir fallback when NIF compilation is disabled) and built-in
  hardening policy packs for supported vendor syntaxes.
  """

  alias ServiceRadar.NetworkConfig.Native

  @spec evaluate(String.t(), [map()], [map()]) :: {:ok, map()} | {:error, String.t()}
  def evaluate(body, stanzas, rules)
      when is_binary(body) and is_list(stanzas) and is_list(rules) do
    stanzas_json = Jason.encode!(Enum.map(stanzas, &stanza_wire/1))
    rules_json = Jason.encode!(Enum.map(rules, &rule_wire/1))

    case Native.evaluate_compliance_json(body, stanzas_json, rules_json) do
      {:ok, json} -> json |> Jason.decode() |> format_decode()
      {:error, reason} -> {:error, reason}
    end
  rescue
    _ -> {:ok, fallback_evaluate(body, stanzas, rules)}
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
            "match_kind" => "literal",
            "patterns" => ["ntp server "],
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
            "match_kind" => "literal",
            "patterns" => ["logging host ", "logging "],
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
            "match_kind" => "literal",
            "patterns" => ["ntp server", "system ntp"],
            "remediation" => "Configure NTP servers."
          }
        ]
      },
      %{
        name: "routeros-srl-mgmt-hardening",
        description: "Baseline hardening for MikroTik RouterOS and Nokia SR Linux.",
        vendor_syntaxes: ["mikrotik_routeros", "nokia_srl"],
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
      id: get_field(rule, "id", "rule"),
      title: get_field(rule, "title", ""),
      severity: get_field(rule, "severity", "medium"),
      scope: get_field(rule, "scope", "full"),
      stanza_kind: get_field(rule, "stanza_kind", nil),
      requirement: get_field(rule, "requirement", "required"),
      mode: get_field(rule, "mode", "all"),
      match_kind: get_field(rule, "match_kind", "whole_line"),
      patterns: get_field(rule, "patterns", []),
      remediation: get_field(rule, "remediation", nil)
    }
  end

  defp fallback_evaluate(body, stanzas, rules) do
    findings = Enum.map(rules, &eval_rule(body, stanzas, rule_wire(&1)))
    failed = Enum.count(findings, &(!&1["passed"]))
    passed = length(findings) - failed

    %{
      "status" => if(failed == 0, do: "compliant", else: "non_compliant"),
      "passed_count" => passed,
      "failed_count" => failed,
      "findings" => findings
    }
  end

  defp eval_rule(body, stanzas, rule) do
    targets =
      if rule.scope == "stanza" do
        stanzas
        |> Enum.map(&stanza_wire/1)
        |> Enum.filter(&(&1.stanza_kind == rule.stanza_kind))
      else
        [%{body: body, line_start: 1, stanza_key: nil}]
      end

    case targets do
      [] ->
        ok = rule.requirement == "forbidden"

        %{
          "rule_id" => rule.id,
          "title" => rule.title,
          "severity" => rule.severity,
          "passed" => ok,
          "stanza_key" => nil,
          "line_start" => nil,
          "line_end" => nil,
          "matched_text" => nil,
          "remediation" => if(ok, do: nil, else: rule.remediation)
        }

      _ ->
        Enum.find_value(targets, fn target ->
          {ok, line, text} = eval_block(target.body, target.line_start, rule)

          if ok do
            nil
          else
            %{
              "rule_id" => rule.id,
              "title" => rule.title,
              "severity" => rule.severity,
              "passed" => false,
              "stanza_key" => target.stanza_key,
              "line_start" => line,
              "line_end" => line,
              "matched_text" => text,
              "remediation" => rule.remediation
            }
          end
        end) ||
          %{
            "rule_id" => rule.id,
            "title" => rule.title,
            "severity" => rule.severity,
            "passed" => true,
            "stanza_key" => nil,
            "line_start" => nil,
            "line_end" => nil,
            "matched_text" => nil,
            "remediation" => nil
          }
    end
  end

  defp eval_block(text, base_line, rule) do
    matches = Enum.map(rule.patterns, &match_pattern(text, base_line, rule.match_kind, &1))
    all? = Enum.all?(matches, &(!is_nil(&1)))
    any? = Enum.any?(matches, &(!is_nil(&1)))
    first = Enum.find(matches, &(!is_nil(&1)))

    passed? =
      case {rule.requirement, rule.mode} do
        {"required", "all"} -> all?
        {"required", "any"} -> any?
        {"required", "none"} -> not any?
        {"forbidden", "all"} -> not all?
        {"forbidden", "any"} -> not any?
        {"forbidden", "none"} -> not any?
        _ -> false
      end

    case {passed?, first} do
      {true, _} -> {true, nil, nil}
      {false, {ln, txt}} -> {false, ln, txt}
      {false, nil} -> {false, nil, nil}
    end
  end

  defp match_pattern(text, base_line, "whole_line", pattern) do
    expected = String.trim(pattern)

    text
    |> String.split("\n")
    |> Enum.with_index()
    |> Enum.find_value(fn {line, idx} ->
      if String.trim(line) == expected, do: {base_line + idx, String.trim(line)}
    end)
  end

  defp match_pattern(text, base_line, "literal", pattern) do
    text
    |> String.split("\n")
    |> Enum.with_index()
    |> Enum.find_value(fn {line, idx} ->
      if String.contains?(line, pattern), do: {base_line + idx, String.trim(line)}
    end)
  end

  defp match_pattern(text, base_line, "regex", pattern) do
    case Regex.compile(pattern) do
      {:ok, re} ->
        text
        |> String.split("\n")
        |> Enum.with_index()
        |> Enum.find_value(fn {line, idx} ->
          if Regex.match?(re, line), do: {base_line + idx, String.trim(line)}
        end)

      _ ->
        nil
    end
  end

  defp match_pattern(_, _, _, _), do: nil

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
end

defmodule ServiceRadar.NetworkConfig.Compliance.BuiltinPacks do
  @moduledoc """
  Built-in baseline management-plane hardening compliance packs for NCM.
  """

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
end

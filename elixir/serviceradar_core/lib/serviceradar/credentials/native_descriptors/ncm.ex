defmodule ServiceRadar.Credentials.NativeDescriptors.Ncm do
  @moduledoc """
  Native credential descriptor for Network Configuration Management (NCM / SSH).
  """

  @provider "ncm"

  @spec descriptor() :: map()
  def descriptor do
    %{
      "provider" => @provider,
      "label" => "Network Config Management (NCM / SSH)",
      "description" =>
        "Scoped SSH username/password or private-key credentials for Chasm NCM backups, diagnostics, command scripts, and restores.",
      "plugin_id" => "ncm",
      "plugin_version" => "native",
      "supports_rules" => true,
      "purposes" => ["ncm_config", "ncm_backup"],
      "scope_types" => ["agent", "gateway", "partition", "device", "pool"],
      "rule_controls" => %{"target_query" => true, "allowed_ports" => true},
      "rule_defaults" => %{
        "target_query" => "in:devices",
        "allowed_ports" => [22],
        "ssh_host_key_policy" => "known_hosts"
      },
      "auth_methods" => ssh_auth_methods(),
      "provisioning" => %{"mode" => "credential_only"}
    }
  end

  defp ssh_auth_methods do
    [
      %{
        "id" => "username_password",
        "label" => "Username & password",
        "credential_kind" => "username_password",
        "ssh_host_key_policies" => ["known_hosts", "trust_on_first_use", "skip_verify"],
        "fields" => [
          %{
            "id" => "username",
            "label" => "Username",
            "control" => "text",
            "required" => true,
            "secret" => false,
            "public" => true
          },
          %{
            "id" => "password",
            "label" => "Password",
            "control" => "password",
            "required" => true,
            "secret" => true,
            "public" => false
          },
          %{
            "id" => "enable_password",
            "label" => "Enable password (optional)",
            "control" => "password",
            "required" => false,
            "secret" => true,
            "public" => false
          }
        ],
        "payload" => %{"format" => "json", "username_field" => "username"}
      },
      %{
        "id" => "ssh_private_key",
        "label" => "SSH private key",
        "credential_kind" => "ssh_private_key",
        "ssh_host_key_policies" => ["known_hosts", "trust_on_first_use", "skip_verify"],
        "fields" => [
          %{
            "id" => "username",
            "label" => "Username",
            "control" => "text",
            "required" => true,
            "secret" => false,
            "public" => true
          },
          %{
            "id" => "private_key",
            "label" => "Private key (PEM)",
            "control" => "textarea",
            "required" => true,
            "secret" => true,
            "public" => false
          },
          %{
            "id" => "enable_password",
            "label" => "Enable password (optional)",
            "control" => "password",
            "required" => false,
            "secret" => true,
            "public" => false
          }
        ],
        "payload" => %{"format" => "json", "username_field" => "username"}
      }
    ]
  end
end

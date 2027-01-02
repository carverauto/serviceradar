defmodule ServiceRadar.Credentials.NativeDescriptors.Gnmi do
  @moduledoc """
  Native credential descriptor for gNMI telemetry and configuration targets.
  """

  @provider "gnmi"

  @spec descriptor() :: map()
  def descriptor do
    %{
      "provider" => @provider,
      "label" => "gNMI",
      "description" =>
        "Username/password and optional TLS client certificate credentials for gNMI telemetry collection.",
      "plugin_id" => "gnmi",
      "plugin_version" => "native",
      "supports_rules" => true,
      "purposes" => ["gnmi_subscribe", "gnmi_config"],
      "scope_types" => ["device", "partition", "pool"],
      "rule_controls" => %{"target_query" => true},
      "rule_defaults" => %{"target_query" => "in:devices"},
      "auth_methods" => [
        %{
          "id" => "username_password",
          "label" => "Username & password",
          "credential_kind" => "username_password",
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
              "id" => "client_cert_pem",
              "label" => "Client certificate (PEM)",
              "control" => "textarea",
              "required" => false,
              "secret" => true,
              "public" => false
            },
            %{
              "id" => "client_key_pem",
              "label" => "Client private key (PEM)",
              "control" => "textarea",
              "required" => false,
              "secret" => true,
              "public" => false
            },
            %{
              "id" => "ca_cert_pem",
              "label" => "CA certificate bundle (PEM)",
              "control" => "textarea",
              "required" => false,
              "secret" => true,
              "public" => false
            },
            %{
              "id" => "client_cert_ref",
              "label" => "Client certificate reference",
              "control" => "text",
              "required" => false,
              "secret" => false,
              "public" => true
            },
            %{
              "id" => "tls_server_name",
              "label" => "TLS server name",
              "control" => "text",
              "required" => false,
              "secret" => false,
              "public" => true
            },
            %{
              "id" => "verify_tls",
              "label" => "Verify TLS certificate",
              "control" => "select",
              "options" => [
                %{"value" => "true", "label" => "Verify TLS"},
                %{"value" => "false", "label" => "Skip TLS verification"}
              ],
              "default" => "true",
              "required" => false,
              "secret" => false,
              "public" => true
            }
          ],
          "payload" => %{"format" => "json", "username_field" => "username"}
        },
        %{
          "id" => "client_certificate",
          "label" => "mTLS client certificate",
          "credential_kind" => "certificate",
          "fields" => [
            %{
              "id" => "client_cert_pem",
              "label" => "Client certificate (PEM)",
              "control" => "textarea",
              "required" => false,
              "secret" => true,
              "public" => false
            },
            %{
              "id" => "client_key_pem",
              "label" => "Client private key (PEM)",
              "control" => "textarea",
              "required" => false,
              "secret" => true,
              "public" => false
            },
            %{
              "id" => "ca_cert_pem",
              "label" => "CA certificate bundle (PEM)",
              "control" => "textarea",
              "required" => false,
              "secret" => true,
              "public" => false
            },
            %{
              "id" => "client_cert_ref",
              "label" => "Client certificate reference",
              "control" => "text",
              "required" => false,
              "secret" => false,
              "public" => true
            },
            %{
              "id" => "username",
              "label" => "Username",
              "control" => "text",
              "required" => false,
              "secret" => false,
              "public" => true
            },
            %{
              "id" => "tls_server_name",
              "label" => "TLS server name",
              "control" => "text",
              "required" => false,
              "secret" => false,
              "public" => true
            },
            %{
              "id" => "verify_tls",
              "label" => "Verify TLS certificate",
              "control" => "select",
              "options" => [
                %{"value" => "true", "label" => "Verify TLS"},
                %{"value" => "false", "label" => "Skip TLS verification"}
              ],
              "default" => "true",
              "required" => false,
              "secret" => false,
              "public" => true
            }
          ],
          "payload" => %{"format" => "json", "username_field" => "username"}
        }
      ],
      "provisioning" => %{"mode" => "credential_only"}
    }
  end
end

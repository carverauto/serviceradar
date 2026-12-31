defmodule ServiceRadar.Credentials.NativeDescriptors do
  @moduledoc """
  Credential descriptors for protocols ServiceRadar speaks itself.

  A package-owned integration publishes its credential descriptor in a signed
  manifest, and `CredentialSecretBuilder` renders and stores from that. SNMP has
  no package to publish one: it is a protocol the platform implements directly,
  so the descriptor has to come from somewhere else.

  It comes from here, in **exactly the shape a manifest would supply**. That is
  the point. `CredentialSecretBuilder.build/4` is unchanged and cannot tell the
  difference, so a native credential is validated, encoded, fingerprinted and
  redacted by the same code as a package one — no second path to keep in step.

  `design.md` anticipates built-in protocol services eventually publishing
  through the same persisted descriptor contract. When that arrives this module
  is what gets published; until then it is the same data, held in code. What it
  must never become is a *registry* that package-owned providers can be resolved
  through — the change this belongs to is explicit that Wasm providers have no
  native fallback. Everything here is a protocol or core-owned feed with no
  package, and the list is meant to stay short.

  ## Why SNMP is one descriptor with two auth methods

  v1/v2c authenticate with a community string; v3 with a user, an auth secret,
  and optionally a privacy secret. Those are two ways to authenticate to the
  same protocol, which is what an auth method *is* — not two different kinds of
  credential. An operator picks the one their devices speak, exactly as they
  would choose between token and username/password for an HTTP integration.

  Both encode to `credential_kind: :snmp`, whose JSON payload is read by
  `SNMPProfiles.CredentialResolver.broker_json_credential/3`. The field ids
  below are that function's keys; renaming one here silently stops the value
  reaching the poller, so they are asserted in the tests.
  """

  alias ServiceRadar.SNMPProfiles.ProtocolFormatter

  @s3_compatible_provider "s3_compatible"
  @snmp_provider "snmp"
  @gnmi_provider "gnmi"
  @ncm_provider "ncm"
  @ssh_provider "ssh"
  @vulnerability_service_provider "vulnerability-service"

  @doc "Every native descriptor, keyed by provider."
  @spec all() :: %{String.t() => map()}
  def all,
    do: %{
      @s3_compatible_provider => s3_compatible(),
      @snmp_provider => snmp(),
      @gnmi_provider => gnmi(),
      @ncm_provider => ncm(),
      @ssh_provider => ssh(),
      "github-webhook" => github_webhook(),
      "unifi" => unifi(),
      @vulnerability_service_provider => vulnerability_service(),
      "alienvault-otx-core" => otx()
    }

  def github_webhook do
    %{
      "provider" => "github-webhook",
      "label" => "GitHub webhook",
      "description" => "Signing secret for incoming GitHub deliveries.",
      "plugin_id" => "github-webhook",
      "plugin_version" => "native",
      "purposes" => ["webhook_signing"],
      "scope_types" => ["agent"],
      "auth_methods" => [
        %{
          "id" => "hmac_sha256",
          "label" => "HMAC-SHA256",
          "credential_kind" => "opaque",
          "fields" => [
            %{
              "id" => "signing_key",
              "label" => "Signing secret",
              "control" => "password",
              "required" => true,
              "secret" => true,
              "public" => false
            }
          ],
          "payload" => %{"format" => "scalar", "field" => "signing_key"}
        }
      ],
      "provisioning" => %{"mode" => "credential_only"}
    }
  end

  def unifi do
    %{
      "provider" => "unifi",
      "label" => "UniFi Network",
      "description" => "Network controller API key for mapper discovery.",
      "plugin_id" => "unifi",
      "plugin_version" => "native",
      "supports_rules" => true,
      "purposes" => ["mapper_discovery"],
      "scope_types" => ["agent"],
      "rule_controls" => %{"target_query" => true},
      "auth_methods" => [
        %{
          "id" => "api_token",
          "label" => "API key",
          "credential_kind" => "api_token",
          "fields" => [
            %{
              "id" => "api_key",
              "label" => "API key",
              "control" => "password",
              "required" => true,
              "secret" => true,
              "public" => false
            }
          ],
          "payload" => %{"format" => "scalar", "field" => "api_key"}
        }
      ],
      "provisioning" => %{"mode" => "credential_only"}
    }
  end

  @doc "Fetch a native descriptor by provider, if one exists."
  @spec fetch(String.t() | nil) :: {:ok, map()} | :error
  def fetch(provider) when is_binary(provider), do: Map.fetch(all(), provider)
  def fetch(_provider), do: :error

  @doc """
  The SNMP credential descriptor.

  `plugin_id`/`plugin_version` are recorded in secret metadata by the builder.
  They read `snmp`/`native` so an operator inspecting a credential can see it
  came from the platform rather than from an installed package.
  """
  @spec snmp() :: map()
  def snmp do
    %{
      "provider" => @snmp_provider,
      "label" => "SNMP",
      "description" =>
        "Community string or SNMPv3 user credentials, reusable across SNMP profiles and targets.",
      "plugin_id" => "snmp",
      "plugin_version" => "native",
      "supports_rules" => true,
      "purposes" => ["snmp_monitoring"],
      "scope_types" => ["agent"],
      # A rule's target query picks the devices on its agent that use the
      # credential (`in:devices hostname:host01`, say). The rule form only
      # renders the field when this control is on, and a rule cannot be saved
      # without a query, so SNMP needs both the control and a default.
      # `in:devices` matches every device, as the SNMP resolver treats it.
      "rule_controls" => %{"target_query" => true},
      "rule_defaults" => %{"target_query" => "in:devices"},
      "auth_methods" => [
        %{
          "id" => "community",
          "label" => "Community string (v1 / v2c)",
          "credential_kind" => "snmp",
          "fields" => [
            %{
              "id" => "community",
              "label" => "Community string",
              "control" => "password",
              "required" => true,
              "secret" => true,
              "public" => false
            },
            # Optional: a payload without a version resolves as v2c. Stored
            # with the community so a consumer that references the credential
            # without a version of its own (a mapper job) still sends v1. A
            # rotation that leaves it blank keeps the stored version.
            %{
              "id" => "version",
              "label" => "SNMP version",
              "control" => "select",
              "options" => [
                %{"value" => "v2c", "label" => "v2c"},
                %{"value" => "v1", "label" => "v1"}
              ],
              "default" => "v2c",
              "required" => false,
              "secret" => false,
              "public" => false,
              "keep_on_rotation" => true,
              "rotation_blank_label" => "Keep current version"
            }
          ]
        },
        %{
          "id" => "v3",
          "label" => "SNMPv3 user",
          "credential_kind" => "snmp",
          "fields" => [
            # Public so it is stored as the secret's `username` and can be shown
            # in a credential list without decrypting anything.
            %{
              "id" => "username",
              "label" => "Username",
              "control" => "text",
              "required" => true,
              "secret" => false,
              "public" => true
            },
            # The level decides which of the fields below exist at all: a
            # noAuthNoPriv credential has no passwords to store. A UniFi device
            # shows one password and hides SHA + AES-128 authPriv behind it; put
            # the same password in both fields and pick those protocols.
            #
            # Optional: a credential written without a level has it inferred
            # from its passwords by the resolver, and callers other than the
            # credential form rely on that.
            select_field(
              "security_level",
              "Security level",
              ProtocolFormatter.security_level_options(),
              ProtocolFormatter.default_option(:security_level)
            ),
            # Carried with the credential rather than left on the profile: the
            # protocols are part of what these secrets mean, so a credential
            # reused across profiles stays self-describing. The resolver reads
            # the payload first and falls back to the record, so a profile that
            # sets them still works.
            "auth_protocol"
            |> select_field(
              "Authentication protocol",
              ProtocolFormatter.auth_protocol_options(),
              ProtocolFormatter.default_option(:auth_protocol)
            )
            |> applies_at(levels([:auth_no_priv, :auth_priv])),
            applies_at(
              %{
                "id" => "auth_password",
                "label" => "Authentication password",
                "control" => "password",
                "required" => true,
                "secret" => true,
                "public" => false
              },
              levels([:auth_no_priv, :auth_priv])
            ),
            "priv_protocol"
            |> select_field(
              "Privacy protocol",
              ProtocolFormatter.priv_protocol_options(),
              ProtocolFormatter.default_option(:priv_protocol)
            )
            |> applies_at(levels([:auth_priv])),
            applies_at(
              %{
                "id" => "priv_password",
                "label" => "Privacy password",
                "control" => "password",
                "required" => false,
                "secret" => true,
                "public" => false
              },
              levels([:auth_priv])
            )
          ]
        }
      ],
      "provisioning" => %{"mode" => "credential_only"}
    }
  end

  @doc """
  The gNMI target credential descriptor.

  Supports username/password authentication and optional TLS client certificate
  references, TLS server-name overrides, and verification preferences. Credentials
  are never placed directly in NATS KV desired-state entries; collectors redeem
  short-lived scoped `CredentialBrokerGrant` tokens at runtime.
  """
  @spec gnmi() :: map()
  def gnmi do
    %{
      "provider" => @gnmi_provider,
      "label" => "gNMI",
      "description" =>
        "Username/password and optional TLS client certificate credentials for gNMI telemetry collection.",
      "plugin_id" => "gnmi",
      "plugin_version" => "native",
      "supports_rules" => true,
      "purposes" => ["gnmi_subscribe"],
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
              "id" => "client_cert_ref",
              "label" => "Client certificate reference",
              "control" => "text",
              "required" => true,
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

  @doc """
  The Network Configuration Management (NCM) SSH credential descriptor.
  """
  @spec ncm() :: map()
  def ncm do
    %{
      "provider" => @ncm_provider,
      "label" => "Network Config Management (NCM / SSH)",
      "description" =>
        "Scoped SSH username/password or private-key credentials for Chasm NCM backups, diagnostics, command scripts, and restores.",
      "plugin_id" => "ncm",
      "plugin_version" => "native",
      "supports_rules" => true,
      "purposes" => ["ncm", "ncm_config", "ncm_backup", "config_management"],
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

  @doc """
  The generic SSH device credential descriptor accepted by NCM and SSH device workflows.
  """
  @spec ssh() :: map()
  def ssh do
    %{
      "provider" => @ssh_provider,
      "label" => "SSH Device Access",
      "description" =>
        "Reusable SSH username/password or private-key credentials for managed network devices.",
      "plugin_id" => "ssh",
      "plugin_version" => "native",
      "supports_rules" => true,
      "purposes" => ["ssh", "ncm", "ncm_config", "ncm_backup", "config_management"],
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
          }
        ],
        "payload" => %{"format" => "json", "username_field" => "username"}
      }
    ]
  end

  @doc """
  The key of the vulnerability service, which core itself uses. The settings of
  the service define its scope, so it has no device rules.
  """
  @spec vulnerability_service() :: map()
  def vulnerability_service do
    %{
      "provider" => @vulnerability_service_provider,
      "label" => "Vulnerability service",
      "description" => "API key that core uses to download vulnerability data.",
      "plugin_id" => "vulnerability-service",
      "plugin_version" => "native",
      "supports_rules" => false,
      "purposes" => ["vulnerability_check"],
      "scope_types" => [],
      "auth_methods" => [
        %{
          "id" => "api_token",
          "label" => "API token",
          "credential_kind" => "api_token",
          "fields" => [
            %{
              "id" => "api_token",
              "label" => "API token",
              "control" => "password",
              "required" => true,
              "secret" => true,
              "public" => false
            }
          ],
          "payload" => %{"format" => "scalar", "field" => "api_token"}
        }
      ],
      "provisioning" => %{"mode" => "credential_only"}
    }
  end

  @doc "Core OTX feed credential; the singleton feed defines scope, not device-query rules."
  def otx do
    Map.merge(vulnerability_service(), %{
      "provider" => "alienvault-otx-core",
      "label" => "AlienVault OTX (core)",
      "description" => "API token for the core-hosted OTX subscribed-pulse feed.",
      "plugin_id" => "alienvault-otx-core",
      "purposes" => ["threat_intel_sync"]
    })
  end

  @doc """
  The S3-compatible object-storage credential descriptor for camera archive bindings.

  `ServiceRadar.Camera.ArchiveBinding` defines the immutable control-plane
  destination endpoint, region, and bucket rather than a monitored device target
  query (`supports_rules: false`, `scope_types: []`). The single `"access_key"`
  auth method encodes JSON into `credential_kind: "opaque"`, matching stored
  `s3_compatible` records in `platform.network_credential_secrets` so existing
  credentials resolve and rotate without re-keying their kind.
  """
  @spec s3_compatible() :: map()
  def s3_compatible do
    %{
      "provider" => @s3_compatible_provider,
      "label" => "S3-Compatible Object Storage",
      "description" =>
        "Access key credentials for camera archive S3-compatible object storage destinations.",
      "plugin_id" => "s3_compatible",
      "plugin_version" => "native",
      "supports_rules" => false,
      "purposes" => [
        "camera_archive_write",
        "camera_archive_read",
        "camera_archive_retention"
      ],
      "scope_types" => [],
      "auth_methods" => [
        %{
          "id" => "access_key",
          "label" => "Access key",
          "credential_kind" => "opaque",
          "fields" => [
            %{
              "id" => "access_key_id",
              "label" => "Access key ID",
              "control" => "text",
              "required" => true,
              "secret" => false,
              "public" => true,
              "max_length" => 256
            },
            %{
              "id" => "secret_access_key",
              "label" => "Secret access key",
              "control" => "password",
              "required" => true,
              "secret" => true,
              "public" => false,
              "max_length" => 512
            }
          ],
          "payload" => %{"format" => "json", "username_field" => "access_key_id"}
        }
      ],
      "provisioning" => %{"mode" => "credential_only"}
    }
  end

  # A field the operator chooses from a fixed list. The options come from the
  # module the backend normalises with, so the form cannot offer a name the
  # resolver would not recognise; `CredentialSecretBuilder` rejects any other
  # value.
  defp select_field(id, label, options, default) do
    %{
      "id" => id,
      "label" => label,
      "control" => "select",
      "options" => Enum.map(options, &%{"value" => &1.value, "label" => &1.label}),
      "default" => default.value,
      "required" => false,
      "secret" => false,
      "public" => false
    }
  end

  defp levels(ids), do: Enum.map(ids, &ProtocolFormatter.security_level_value/1)

  # Ties a field to the security levels that use it: left out of the
  # credential at any other level, mandatory at these. With no level submitted
  # the field keeps its own `"required"` flag, which is how a credential that
  # leaves the level to be inferred from its passwords is still written.
  defp applies_at(field, levels) do
    Map.put(field, "applies_when", %{
      "field" => "security_level",
      "values" => levels,
      "required" => true
    })
  end
end

defmodule ServiceRadar.NetworkConfig.TransportResolverTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.NetworkConfig.CredentialResolver
  alias ServiceRadar.NetworkConfig.TransportResolver

  @moduletag :unit

  @verified_caps %{
    "probe_status" => "succeeded",
    "gnmi_version" => "0.10.0",
    "supported_encodings" => ["JSON_IETF", "ASCII"],
    "read_verified" => true,
    "write_enabled" => true,
    "verified_origin" => "openconfig",
    "verified_paths" => ["/"],
    "supported_models" => [
      %{
        "name" => "openconfig-interfaces",
        "organization" => "OpenConfig working group",
        "version" => "3.0.0"
      }
    ]
  }

  defp gnmi_rule(purpose, auth_method \\ "username_password", secret_id \\ "sec-gnmi") do
    %NetworkCredentialRule{
      id: Ecto.UUID.generate(),
      enabled: true,
      priority: 10,
      provider: "gnmi",
      auth_method: auth_method,
      purpose: purpose,
      allowed_ports: [6030, 9339],
      scope_type: :agent,
      scope_value: "agent-01",
      secret_id: secret_id
    }
  end

  defp ssh_rule do
    %NetworkCredentialRule{
      id: Ecto.UUID.generate(),
      enabled: true,
      priority: 10,
      provider: "ncm",
      auth_method: "username_password",
      purpose: "ncm_backup",
      allowed_ports: [22],
      scope_type: :agent,
      scope_value: "agent-01",
      secret_id: "sec-ssh",
      ssh_host_key_policy: :known_hosts
    }
  end

  test "auto transport prefers gnmi when verified capabilities, eligibility, and gnmi_config CNPG rule exist" do
    rule = gnmi_rule("gnmi_config")

    ctx = %{
      device_uid: "sr:leaf-01",
      agent_id: "agent-01",
      vendor_syntax: "arista_eos",
      requested_transport: "auto",
      operation: "gnmi_get",
      gnmi_origin: "openconfig",
      gnmi_encoding: "json_ietf",
      device_metadata: %{"dpi" => %{"gnmi.candidate" => %{"count" => 4}}}
    }

    cred_opts = [
      rules_loader: fn _ -> {:ok, [rule]} end,
      target_matcher: fn _r, _c -> true end,
      secret_resolver: fn "sec-gnmi", _ ->
        {:ok,
         %{
           secret: %NetworkCredentialSecret{username: "netops-gnmi"},
           value: Jason.encode!(%{"password" => Ash.UUIDv7.generate(), "verify_tls" => "true"})
         }}
      end
    ]

    assert {:ok, resolved} =
             TransportResolver.resolve(
               ctx,
               [capabilities_lookup: fn "sr:leaf-01" -> @verified_caps end] ++ cred_opts
             )

    assert resolved.transport == "gnmi"
    assert resolved.config_format == "yang_json_ietf"
    assert resolved.port == 6030
    assert resolved.reason == :auto_verified_gnmi
    assert [%{"name" => "openconfig-interfaces"}] = resolved.yang_models
  end

  test "CredentialResolver rejects telemetry-only gnmi_subscribe rules, requires rule-bound PEMs, and rejects verify_tls=false" do
    alias ServiceRadar.Credentials.CredentialSecretBuilder
    alias ServiceRadar.Credentials.NativeDescriptors

    sub_rule = gnmi_rule("gnmi_subscribe")
    cfg_cert_rule = gnmi_rule("gnmi_config", "client_certificate", "sec-cert")

    base_ctx = %{
      device_uid: "sr:leaf-01",
      agent_id: "agent-01",
      provider: "gnmi",
      port: 9339,
      operation: "gnmi_set"
    }

    assert {:error, :no_matching_credential_rule} =
             CredentialResolver.resolve_for_target(base_ctx,
               rules_loader: fn _ -> {:ok, [sub_rule]} end,
               target_matcher: fn _, _ -> true end
             )

    assert {:error, {:credential_rule_purpose_mismatch, "gnmi_subscribe"}} =
             CredentialResolver.resolve_for_target(
               Map.put(base_ctx, :credential_rule_id, sub_rule.id),
               rule_loader: fn _, _ -> {:ok, sub_rule} end,
               target_matcher: fn _, _ -> true end
             )

    cert_pem =
      "-----BEGIN CERTIFICATE-----\n" <> Ash.UUIDv7.generate() <> "\n-----END CERTIFICATE-----"

    key_pem =
      "-----BEGIN " <>
        "PRIVATE KEY-----\n" <> Ash.UUIDv7.generate() <> "\n-----END " <> "PRIVATE KEY-----"

    ca_pem =
      "-----BEGIN CERTIFICATE-----\n" <> Ash.UUIDv7.generate() <> "\n-----END CERTIFICATE-----"

    assert {:ok, gnmi_descriptor} = NativeDescriptors.fetch("gnmi")

    assert {:ok, built_cert} =
             CredentialSecretBuilder.build(
               gnmi_descriptor,
               "client_certificate",
               %{
                 "client_cert_pem" => cert_pem,
                 "client_key_pem" => key_pem,
                 "ca_cert_pem" => ca_pem,
                 "tls_server_name" => "leaf01.example.net",
                 "verify_tls" => "true"
               },
               %{}
             )

    assert {:error, {:missing_credential_field, "client_cert_pem"}} =
             CredentialSecretBuilder.build(
               gnmi_descriptor,
               "client_certificate",
               %{"tls_server_name" => "leaf01.example.net"},
               %{}
             )

    assert {:error, {:missing_credential_field, "client_key_pem"}} =
             CredentialSecretBuilder.build(
               gnmi_descriptor,
               "client_certificate",
               %{"client_cert_pem" => cert_pem},
               %{}
             )

    assert {:ok, resolved_cert} =
             CredentialResolver.resolve_for_target(base_ctx,
               rules_loader: fn _ -> {:ok, [cfg_cert_rule]} end,
               target_matcher: fn _, _ -> true end,
               secret_resolver: fn "sec-cert", _ ->
                 {:ok,
                  %{
                    secret: %NetworkCredentialSecret{username: built_cert.username},
                    value: built_cert.secret_payload
                  }}
               end
             )

    assert {:ok, built_up} =
             CredentialSecretBuilder.build(
               gnmi_descriptor,
               "username_password",
               %{
                 "username" => "netops",
                 "password" => Ash.UUIDv7.generate(),
                 "ca_cert_pem" => ca_pem,
                 "verify_tls" => "true"
               },
               %{}
             )

    assert {:ok, %{tls_mode: "tls", username: "netops", ca_cert_pem: ^ca_pem}} =
             CredentialResolver.resolve_for_target(base_ctx,
               rules_loader: fn _ -> {:ok, [gnmi_rule("gnmi_config")]} end,
               target_matcher: fn _, _ -> true end,
               secret_resolver: fn _, _ ->
                 {:ok,
                  %{
                    secret: %NetworkCredentialSecret{username: built_up.username},
                    value: built_up.secret_payload
                  }}
               end
             )

    assert {:error, :missing_gnmi_client_certificate} =
             CredentialResolver.resolve_for_target(base_ctx,
               rules_loader: fn _ -> {:ok, [cfg_cert_rule]} end,
               target_matcher: fn _, _ -> true end,
               secret_resolver: fn "sec-cert", _ ->
                 {:ok,
                  %{
                    secret: %NetworkCredentialSecret{username: nil},
                    value: Jason.encode!(%{"client_cert_ref" => Ash.UUIDv7.generate()})
                  }}
               end
             )

    assert resolved_cert.tls_mode == "mtls"
    assert resolved_cert.tls_server_name == "leaf01.example.net"
    assert resolved_cert.client_cert_pem == cert_pem
    assert resolved_cert.client_key_pem == key_pem
    assert resolved_cert.ca_cert_pem == ca_pem

    # verify_tls="false" is rejected by the gNMI credential boundary.
    assert {:error, :gnmi_unverified_tls_forbidden} =
             CredentialResolver.resolve_for_target(base_ctx,
               rules_loader: fn _ -> {:ok, [gnmi_rule("gnmi_config")]} end,
               target_matcher: fn _, _ -> true end,
               secret_resolver: fn _, _ ->
                 {:ok,
                  %{
                    secret: %NetworkCredentialSecret{username: "netops"},
                    value:
                      Jason.encode!(%{
                        "password" => Ash.UUIDv7.generate(),
                        "verify_tls" => "false"
                      })
                  }}
               end
             )

    # username_password without client cert selects server-verified tls mode.
    assert {:ok, %{tls_mode: "tls", username: "netops"}} =
             CredentialResolver.resolve_for_target(base_ctx,
               rules_loader: fn _ -> {:ok, [gnmi_rule("gnmi_config")]} end,
               target_matcher: fn _, _ -> true end,
               secret_resolver: fn _, _ ->
                 {:ok,
                  %{
                    secret: %NetworkCredentialSecret{username: "netops"},
                    value: Jason.encode!(%{"password" => Ash.UUIDv7.generate()})
                  }}
               end
             )
  end

  test "auto transport falls back to ssh only when ssh credentials exist and flags dpi gnmi.candidate" do
    ctx = %{
      device_uid: "sr:edge-01",
      agent_id: "agent-01",
      vendor_syntax: "cisco_ios",
      requested_transport: "auto",
      operation: "backup",
      device_metadata: %{"dpi" => %{"gnmi.candidate" => %{"count" => 1}}}
    }

    ssh_opts = [
      rules_loader: fn _ -> {:ok, [ssh_rule()]} end,
      target_matcher: fn _, _ -> true end,
      secret_resolver: fn "sec-ssh", _ ->
        {:ok,
         %{
           secret: %NetworkCredentialSecret{username: "netops"},
           value: Jason.encode!(%{"password" => Ash.UUIDv7.generate()})
         }}
      end
    ]

    assert {:ok, resolved_no_caps} =
             TransportResolver.resolve(
               ctx,
               [capabilities_lookup: fn _ -> nil end] ++ ssh_opts
             )

    assert resolved_no_caps.transport == "ssh"
    assert resolved_no_caps.config_format == "cli_text"
    assert resolved_no_caps.port == 22
    assert resolved_no_caps.reason == :auto_fallback_ssh_needs_probe

    assert {:ok, resolved_probed_fallback} =
             TransportResolver.resolve(
               ctx,
               [capabilities_lookup: fn _ -> Map.put(@verified_caps, "read_verified", false) end] ++
                 ssh_opts
             )

    assert resolved_probed_fallback.transport == "ssh"
    assert resolved_probed_fallback.reason == :auto_fallback_ssh

    assert {:error, :gnmi_eligibility_unknown} =
             TransportResolver.resolve(ctx,
               capabilities_lookup: fn _ -> nil end,
               rules_loader: fn _ -> {:ok, []} end
             )
  end

  test "explicit gnmi enforces read_verified, write_enabled, canonical encodings, and origin model matching" do
    base_ctx = %{
      device_uid: "sr:leaf-02",
      agent_id: "agent-01",
      vendor_syntax: "nokia_srl",
      requested_transport: "gnmi",
      operation: "gnmi_get",
      gnmi_origin: "openconfig",
      gnmi_encoding: "json_ietf"
    }

    assert {:error, :gnmi_capabilities_missing} =
             TransportResolver.resolve(base_ctx,
               capabilities_lookup: fn _ -> nil end,
               gnmi_credential_check: fn _ -> true end
             )

    # Canonical encoding match rejects non-canonical JSONIETF alias.
    assert {:error, {:gnmi_encoding_not_supported, "json_ietf"}} =
             TransportResolver.resolve(base_ctx,
               capabilities_lookup: fn _ ->
                 Map.put(@verified_caps, "supported_encodings", ["JSONIETF"])
               end,
               gnmi_credential_check: fn _ -> true end
             )

    # Read requires read_verified; write requires write_enabled and profile opt-in.
    unverified_read = Map.put(@verified_caps, "read_verified", false)

    assert {:error, :gnmi_read_not_verified} =
             TransportResolver.resolve(base_ctx,
               capabilities_lookup: fn _ -> unverified_read end,
               gnmi_credential_check: fn _ -> true end
             )

    read_only = Map.put(@verified_caps, "write_enabled", false)

    assert {:error, :gnmi_write_not_eligible} =
             TransportResolver.resolve(Map.put(base_ctx, :operation, "gnmi_set"),
               capabilities_lookup: fn _ -> read_only end,
               gnmi_credential_check: fn _ -> true end
             )

    assert {:error, :gnmi_write_not_eligible} =
             TransportResolver.resolve(
               Map.merge(base_ctx, %{operation: "gnmi_set", gnmi_write_enabled: false}),
               capabilities_lookup: fn _ -> @verified_caps end,
               gnmi_credential_check: fn _ -> true end
             )

    # Model origin mismatch, specific path model mismatch, unverified path, and startup config are rejected.
    assert {:error, {:gnmi_model_not_supported, "vendor-other"}} =
             TransportResolver.resolve(Map.put(base_ctx, :gnmi_origin, "vendor-other"),
               capabilities_lookup: fn _ -> @verified_caps end,
               gnmi_credential_check: fn _ -> true end
             )

    assert {:error, {:gnmi_model_not_supported, "/acl/acl-sets"}} =
             TransportResolver.resolve(
               Map.put(base_ctx, :gnmi_scope_targets, [
                 %{"origin" => "openconfig", "path" => "/interfaces/interface[name=Eth1]/config"},
                 %{"origin" => "openconfig", "path" => "/acl/acl-sets"}
               ]),
               capabilities_lookup: fn _ -> @verified_caps end,
               gnmi_credential_check: fn _ -> true end
             )

    scoped_caps =
      Map.merge(@verified_caps, %{
        "verified_origin" => "openconfig",
        "verified_paths" => ["/interfaces"]
      })

    assert {:error, {:gnmi_path_not_verified, "/system/config"}} =
             TransportResolver.resolve(
               Map.put(base_ctx, :gnmi_scope_targets, [
                 %{"origin" => "openconfig", "path" => "/system/config"}
               ]),
               capabilities_lookup: fn _ ->
                 Map.put(scoped_caps, "supported_models", [
                   %{
                     "name" => "openconfig-interfaces",
                     "organization" => "OpenConfig",
                     "version" => "3.0.0"
                   },
                   %{
                     "name" => "openconfig-system",
                     "organization" => "OpenConfig",
                     "version" => "1.0.0"
                   }
                 ])
               end,
               gnmi_credential_check: fn _ -> true end
             )

    assert {:error, {:gnmi_path_not_verified, "/"}} =
             TransportResolver.resolve(base_ctx,
               capabilities_lookup: fn _ -> Map.put(@verified_caps, "verified_paths", []) end,
               gnmi_credential_check: fn _ -> true end
             )

    for op <- ["backup", "diagnostic"], bad_enc <- ["json", "ascii"] do
      assert {:error, {:gnmi_encoding_not_supported, ^bad_enc}} =
               TransportResolver.resolve(
                 Map.merge(base_ctx, %{operation: op, gnmi_encoding: bad_enc}),
                 capabilities_lookup: fn _ -> @verified_caps end,
                 gnmi_credential_check: fn _ -> true end
               )
    end

    assert {:error, :gnmi_startup_config_unsupported} =
             TransportResolver.resolve(Map.put(base_ctx, :config_kind, "startup"),
               capabilities_lookup: fn _ -> @verified_caps end,
               gnmi_credential_check: fn _ -> true end
             )

    assert {:error, :no_matching_gnmi_config_credential} =
             TransportResolver.resolve(base_ctx,
               capabilities_lookup: fn _ -> @verified_caps end,
               gnmi_credential_check: fn _ -> false end
             )

    # Endpoint port parsing supports IPv4 and IPv6 host:port strings.
    assert TransportResolver.parse_endpoint_port("192.0.2.10:6030") == 6030
    assert TransportResolver.parse_endpoint_port("[2001:db8::1]:9339") == 9339
    assert TransportResolver.parse_endpoint_port("192.0.2.10") == nil
  end

  test "explicit ssh and telnet always stay on CLI transport" do
    assert {:ok, %{transport: "ssh", config_format: "cli_text", port: 22}} =
             TransportResolver.resolve(
               %{device_uid: "sr:edge-01", requested_transport: "ssh"},
               capabilities_lookup: fn _ -> @verified_caps end,
               gnmi_credential_check: fn _ -> true end
             )

    assert {:ok, %{transport: "telnet", config_format: "cli_text", port: 23}} =
             TransportResolver.resolve(%{
               device_uid: "sr:legacy-01",
               requested_transport: "telnet"
             })
  end

  test "binds capability eligibility to host/port, requires positive model evidence, and honors profile write grants" do
    base_ctx = %{
      device_uid: "sr:leaf-01",
      host: "192.0.2.10",
      vendor_syntax: "arista_eos",
      requested_transport: "gnmi",
      gnmi_encoding: "json_ietf"
    }

    bound_caps = Map.merge(@verified_caps, %{"endpoint" => "192.0.2.10:6030", "port" => 6030})

    # Host or explicit gnmi_port mismatch against cached capability endpoint fails closed.
    assert {:error, {:gnmi_endpoint_mismatch, "192.0.2.99", "192.0.2.10"}} =
             TransportResolver.resolve(Map.put(base_ctx, :host, "192.0.2.99"),
               capabilities_lookup: fn _ -> bound_caps end,
               gnmi_credential_check: fn _ -> true end
             )

    assert {:error, {:gnmi_endpoint_mismatch, 9339, 6030}} =
             TransportResolver.resolve(Map.put(base_ctx, :gnmi_port, 9339),
               capabilities_lookup: fn _ -> bound_caps end,
               gnmi_credential_check: fn _ -> true end
             )

    # Unknown OpenConfig root, unadvertised /lacp, substring origin match, and unsupported non-OC root fail closed.
    assert {:error, {:gnmi_model_not_supported, "/lacp/interfaces"}} =
             TransportResolver.resolve(
               Map.put(base_ctx, :gnmi_scope_targets, [
                 %{"origin" => "openconfig", "path" => "/lacp/interfaces"}
               ]),
               capabilities_lookup: fn _ -> bound_caps end,
               gnmi_credential_check: fn _ -> true end
             )

    assert {:error, {:gnmi_model_not_supported, "/unknown-root/leaf"}} =
             TransportResolver.resolve(
               Map.put(base_ctx, :gnmi_scope_targets, [
                 %{"origin" => "openconfig", "path" => "/unknown-root/leaf"}
               ]),
               capabilities_lookup: fn _ -> bound_caps end,
               gnmi_credential_check: fn _ -> true end
             )

    assert {:error, {:gnmi_model_not_supported, "config"}} =
             TransportResolver.resolve(Map.put(base_ctx, :gnmi_origin, "config"),
               capabilities_lookup: fn _ -> bound_caps end,
               gnmi_credential_check: fn _ -> true end
             )

    # Read-verified device gains write eligibility from matching write-enabled profile, while explicit false denies.
    read_only_caps =
      Map.merge(bound_caps, %{"write_enabled" => false, "config_eligibility" => "read_verified"})

    assert {:ok, %{transport: "gnmi", port: 6030}} =
             TransportResolver.resolve(Map.put(base_ctx, :operation, "script"),
               capabilities_lookup: fn _ -> read_only_caps end,
               gnmi_credential_check: fn _ -> true end,
               profile_write_check: fn "sr:leaf-01" -> true end
             )

    assert {:error, :gnmi_write_not_eligible} =
             TransportResolver.resolve(
               Map.merge(base_ctx, %{operation: "script", gnmi_write_enabled: false}),
               capabilities_lookup: fn _ -> read_only_caps end,
               gnmi_credential_check: fn _ -> true end,
               profile_write_check: fn "sr:leaf-01" -> true end
             )
  end

  test "CapabilitiesProbe enforces strict port/path validation, authoritative agent binding, and persistence error propagation" do
    alias ServiceRadar.NetworkConfig.CapabilitiesProbe

    # Write-grant preservation binds strictly to endpoint, port, and verified_origin.
    alias ServiceRadar.NetworkConfig.CapabilitiesProbe.Store
    alias ServiceRadar.NetworkConfig.DeviceGnmiCapability

    # Diagnostic changeset only persists json_ietf encoding.
    alias ServiceRadar.NetworkConfig.Diagnostic

    # Profile changesets preserve custom Telnet port on description edits and reset defaults on transport switch.
    alias ServiceRadar.NetworkConfig.Profile

    target = %{
      device_uid: "sr:leaf-01",
      host: "192.0.2.10",
      vendor_syntax: "arista_eos",
      agent_id: "agent-auth-1",
      gateway_id: nil,
      partition: "default",
      pool_id: nil
    }

    assert {:error, :invalid_gnmi_port} =
             CapabilitiesProbe.probe(
               %{"device_uid" => "sr:leaf-01", "gnmi_port" => "not-a-port"},
               target_resolver: fn _ -> {:ok, target} end
             )

    assert {:error, :invalid_gnmi_paths} =
             CapabilitiesProbe.probe(
               %{
                 "device_uid" => "sr:leaf-01",
                 "gnmi_paths" => ["/interfaces/interface[name=unclosed"]
               },
               target_resolver: fn _ -> {:ok, target} end
             )

    assert {:error, :unauthorized_agent_override} =
             CapabilitiesProbe.probe(
               %{"device_uid" => "sr:leaf-01", "agent_id" => "agent-spoofed"},
               target_resolver: fn _ -> {:ok, target} end
             )

    custom_telnet = %Profile{
      name: "legacy",
      target_query: "in:devices",
      vendor_syntax: "cisco_ios",
      transport: "telnet",
      port: 2323,
      config_kinds: ["running"],
      schedule_cron: "0 */6 * * *",
      timeout_seconds: 60
    }

    desc_cs = Ash.Changeset.for_update(custom_telnet, :update, %{description: "Updated"})
    assert desc_cs.valid?
    assert Ash.Changeset.get_attribute(desc_cs, :port) == 2323

    default_telnet = %{custom_telnet | port: 23}
    switch_cs = Ash.Changeset.for_update(default_telnet, :update, %{transport: "ssh"})
    assert switch_cs.valid?
    assert Ash.Changeset.get_attribute(switch_cs, :port) == 22

    bad_path_cs =
      Ash.Changeset.for_create(Profile, :create, %{
        name: "bad-gnmi",
        target_query: "in:devices",
        vendor_syntax: "arista_eos",
        transport: "gnmi",
        gnmi_paths: ["/interfaces/interface[name=unclosed"]
      })

    refute bad_path_cs.valid?

    for bad_enc <- ["json", "ascii"] do
      bad_enc_cs =
        Ash.Changeset.for_create(Profile, :create, %{
          name: "bad-enc-#{bad_enc}",
          target_query: "in:devices",
          vendor_syntax: "arista_eos",
          transport: "gnmi",
          gnmi_encoding: bad_enc
        })

      refute bad_enc_cs.valid?
    end

    assert {:ok, unprobed_cap} =
             CapabilitiesProbe.get_cached("sr:leaf-01",
               device_metadata: %{"dpi" => %{"gnmi.candidate" => %{"count" => 1}}}
             )

    assert unprobed_cap["needs_probe"] == true
    assert unprobed_cap["probe_status"] == "unprobed"

    assert {:ok, empty_probe} =
             CapabilitiesProbe.record_relay_probe_result(
               %ServiceRadar.NetworkConfig.NcmExecutionTarget{
                 device_uid: "sr:leaf-01",
                 host: "192.0.2.10",
                 vendor_syntax: "arista_eos",
                 return_id: "ret-empty-probe",
                 metadata: %{"gnmi_origin" => "openconfig", "resolved_port" => 6030}
               },
               %{
                 "status" => "succeeded",
                 "body" => Jason.encode!(%{"read_verified" => true, "verified_paths" => []})
               },
               %{role: :system},
               persist_capability: fn _ -> :ok end
             )

    assert empty_probe["read_verified"] == false
    assert empty_probe["verified_paths"] == []

    for bad_enc <- ["json", "ascii"] do
      bad_diag_cs =
        Ash.Changeset.for_create(Diagnostic, :create, %{
          name: "diag-#{bad_enc}",
          execution_kind: "gnmi_get",
          gnmi_origin: "openconfig",
          gnmi_paths: ["/system/config"],
          gnmi_encoding: bad_enc
        })

      refute bad_diag_cs.valid?
    end

    ok_diag_cs =
      Ash.Changeset.for_create(Diagnostic, :create, %{
        name: "diag-json-ietf",
        execution_kind: "gnmi_get",
        gnmi_origin: "openconfig",
        gnmi_paths: ["/system/config"],
        gnmi_encoding: "json_ietf"
      })

    assert ok_diag_cs.valid?

    existing_cap = %DeviceGnmiCapability{
      device_uid: "sr:leaf-01",
      endpoint: "192.0.2.10:6030",
      port: 6030,
      verified_origin: "openconfig",
      write_enabled: true,
      read_verified: true,
      probe_status: "succeeded"
    }

    assert Store.preserve_write_grant?(existing_cap, "192.0.2.10:6030", 6030, "openconfig")
    refute Store.preserve_write_grant?(existing_cap, "192.0.2.10:9339", 9339, "openconfig")
    refute Store.preserve_write_grant?(existing_cap, "192.0.2.99:6030", 6030, "openconfig")
    refute Store.preserve_write_grant?(existing_cap, "192.0.2.10:6030", 6030, "vendor-other")

    # DeviceGnmiCapability authorizes set_write_enabled & by_device with ncm.configs.restore alone.
    restore_only = %{role: :operator, permissions: MapSet.new(["ncm.configs.restore"])}
    diag_only = %{role: :operator, permissions: MapSet.new(["ncm.diagnostics.run"])}
    view_only = %{role: :operator, permissions: MapSet.new(["ncm.configs.view"])}

    assert Ash.can?({DeviceGnmiCapability, :by_device}, restore_only)
    assert Ash.can?({existing_cap, :set_write_enabled}, restore_only)
    refute Ash.can?({DeviceGnmiCapability, :upsert_probe}, restore_only)

    assert Ash.can?({DeviceGnmiCapability, :upsert_probe}, diag_only)
    refute Ash.can?({existing_cap, :set_write_enabled}, diag_only)

    assert Ash.can?({DeviceGnmiCapability, :by_device}, view_only)
    refute Ash.can?({existing_cap, :set_write_enabled}, view_only)

    # Explicit empty origin ("") is preserved on DeviceGnmiCapability, Profile, and Diagnostic changesets.
    empty_cap_cs =
      Ash.Changeset.for_create(DeviceGnmiCapability, :upsert_probe, %{
        device_uid: "sr:leaf-empty",
        endpoint: "192.0.2.11:6030",
        port: 6030,
        probe_status: "succeeded",
        read_verified: true,
        verified_origin: "",
        verified_paths: ["/"]
      })

    assert empty_cap_cs.valid?
    assert Ash.Changeset.get_attribute(empty_cap_cs, :verified_origin) == ""

    empty_profile_cs =
      Ash.Changeset.for_create(Profile, :create, %{
        name: "empty-origin-prof",
        target_query: "in:devices",
        vendor_syntax: "arista_eos",
        transport: "gnmi",
        gnmi_origin: ""
      })

    assert empty_profile_cs.valid?
    assert Ash.Changeset.get_attribute(empty_profile_cs, :gnmi_origin) == ""

    empty_diag_cs =
      Ash.Changeset.for_create(Diagnostic, :create, %{
        name: "empty-origin-diag",
        execution_kind: "gnmi_get",
        gnmi_origin: "",
        gnmi_paths: ["/system/config"]
      })

    assert empty_diag_cs.valid?
    assert Ash.Changeset.get_attribute(empty_diag_cs, :gnmi_origin) == ""
  end

  test "TransportResolver enforces gnmi_tls_mode credential compatibility for auto fallback and explicit gnmi" do
    basic_auth_secret_ref = "ref-" <> Ash.UUIDv7.generate()
    basic_auth_rule = gnmi_rule("gnmi_config", "username_password", basic_auth_secret_ref)

    opts = [
      capabilities_lookup: fn _ -> @verified_caps end,
      rules_loader: fn _ -> {:ok, [basic_auth_rule, ssh_rule()]} end,
      target_matcher: fn _, _ -> true end,
      secret_resolver: fn
        ^basic_auth_secret_ref, _ ->
          {:ok,
           %{
             secret: %NetworkCredentialSecret{username: "netops"},
             value: Jason.encode!(%{"password" => Ash.UUIDv7.generate(), "verify_tls" => "true"})
           }}

        "sec-ssh", _ ->
          {:ok,
           %{
             secret: %NetworkCredentialSecret{username: "netops"},
             value: Jason.encode!(%{"password" => Ash.UUIDv7.generate()})
           }}
      end
    ]

    mtls_auto = %{
      device_uid: "sr:leaf-01",
      agent_id: "agent-01",
      vendor_syntax: "arista_eos",
      requested_transport: "auto",
      operation: "backup",
      gnmi_origin: "openconfig",
      gnmi_encoding: "json_ietf",
      gnmi_tls_mode: "mtls"
    }

    assert {:ok, %{transport: "ssh", reason: :auto_fallback_ssh}} =
             TransportResolver.resolve(mtls_auto, opts)

    assert {:error, :missing_gnmi_client_certificate} =
             TransportResolver.resolve(Map.put(mtls_auto, :requested_transport, "gnmi"), opts)

    assert {:ok, %{transport: "gnmi", reason: :explicit_gnmi}} =
             TransportResolver.resolve(
               Map.merge(mtls_auto, %{requested_transport: "gnmi", gnmi_tls_mode: "tls"}),
               opts
             )

    # A client_certificate-only rule (no password) cannot satisfy gnmi_tls_mode: "tls":
    # auto falls back to SSH and explicit gnmi fails fast before dispatch.
    cert_rule = gnmi_rule("gnmi_config", "client_certificate", "sec-gnmi-cert")

    cert_pem =
      "-----BEGIN CERTIFICATE-----\n" <> Ash.UUIDv7.generate() <> "\n-----END CERTIFICATE-----"

    key_pem =
      "-----BEGIN " <>
        "PRIVATE KEY-----\n" <> Ash.UUIDv7.generate() <> "\n-----END " <> "PRIVATE KEY-----"

    cert_opts = [
      capabilities_lookup: fn _ -> @verified_caps end,
      rules_loader: fn _ -> {:ok, [cert_rule, ssh_rule()]} end,
      target_matcher: fn _, _ -> true end,
      secret_resolver: fn
        "sec-gnmi-cert", _ ->
          {:ok,
           %{
             secret: %NetworkCredentialSecret{username: nil},
             value:
               Jason.encode!(%{
                 "client_cert_pem" => cert_pem,
                 "client_key_pem" => key_pem,
                 "verify_tls" => "true"
               })
           }}

        "sec-ssh", _ ->
          {:ok,
           %{
             secret: %NetworkCredentialSecret{username: "netops"},
             value: Jason.encode!(%{"password" => Ash.UUIDv7.generate()})
           }}
      end
    ]

    tls_only_auto = Map.put(mtls_auto, :gnmi_tls_mode, "tls")

    assert {:ok, %{transport: "ssh", reason: :auto_fallback_ssh}} =
             TransportResolver.resolve(tls_only_auto, cert_opts)

    assert {:error, :missing_gnmi_credentials} =
             TransportResolver.resolve(
               Map.put(tls_only_auto, :requested_transport, "gnmi"),
               cert_opts
             )

    assert {:ok, %{transport: "gnmi", reason: :explicit_gnmi}} =
             TransportResolver.resolve(
               Map.merge(tls_only_auto, %{requested_transport: "gnmi", gnmi_tls_mode: "mtls"}),
               cert_opts
             )
  end

  test "TargetTransportValidator refuses restoring masked revisions and never infers external_ncm" do
    alias ServiceRadar.NetworkConfig.Orchestrator.TargetTransportValidator
    alias ServiceRadar.NetworkConfig.Revision

    masked = %Revision{
      id: Ash.UUIDv7.generate(),
      device_uid: "sr:leaf-01.example.net",
      config_kind: :running,
      config_format: "cli_text",
      transport_used: "external_ncm",
      secrets_masked: true,
      body: "username admin secret ****\n"
    }

    unmasked = %{masked | secrets_masked: false, body: "hostname leaf-01\n"}

    assert {:error, :cannot_restore_masked_revision} =
             TargetTransportValidator.validate_restore_allowed(masked)

    assert {:error, :cannot_restore_masked_revision} =
             TargetTransportValidator.validate_restore_by_format(false, masked, [], %{})

    assert {:error, :cannot_restore_masked_revision} =
             TargetTransportValidator.validate_restore_by_format(true, masked, [], %{})

    assert :ok = TargetTransportValidator.validate_restore_allowed(unmasked)
    assert "ssh" == TargetTransportValidator.resolve_restore_transport(unmasked, %{})

    assert "ssh" ==
             TargetTransportValidator.resolve_restore_transport(unmasked, %{
               "transport" => "external_ncm"
             })

    assert "gnmi" ==
             TargetTransportValidator.resolve_restore_transport(
               %{unmasked | config_format: "yang_json_ietf"},
               %{"transport" => "external_ncm"}
             )
  end
end

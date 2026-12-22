defmodule ServiceRadar.Credentials.CredentialSecretBuilderTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Credentials.CredentialSecretBuilder
  alias ServiceRadar.TestSupport.CredentialIntegrationFixtures

  test "builds a scalar secret from an arbitrary package descriptor" do
    profile =
      Map.merge(CredentialIntegrationFixtures.target_policy_profile(), %{
        "plugin_id" => "example-network",
        "plugin_version" => "1.2.3"
      })

    assert {:ok, attrs} =
             CredentialSecretBuilder.build(
               profile,
               "api_token",
               %{"token" => "sensitive-token"},
               %{name: "Example token", description: nil}
             )

    assert attrs.name == "Example token"
    assert attrs.provider == "example-network"
    assert attrs.credential_kind == :api_token
    assert attrs.secret_payload == "sensitive-token"
    assert attrs.username == nil
    assert attrs.public_fingerprint =~ "sha256:"

    assert attrs.metadata == %{
             "auth_method" => "api_token",
             "credential_descriptor" => "package_manifest.v1",
             "plugin_id" => "example-network",
             "plugin_version" => "1.2.3"
           }

    refute inspect(attrs.metadata) =~ "sensitive-token"
  end

  test "stores only a declared public username outside the encrypted payload" do
    profile = CredentialIntegrationFixtures.target_policy_profile()

    assert {:ok, attrs} =
             CredentialSecretBuilder.build(
               profile,
               "username_password",
               %{"username" => "operator", "password" => "sensitive-password"},
               %{name: "Example account"}
             )

    assert attrs.credential_kind == :username_password
    assert attrs.username == "operator"
    assert attrs.secret_payload == "sensitive-password"
    refute inspect(attrs.metadata) =~ "sensitive-password"
  end

  test "supports bounded template and JSON storage encodings" do
    profile = %{
      "provider" => "example-provider",
      "auth_methods" => [
        method("template", "opaque", %{
          "format" => "template",
          "template" => "{{client_id}}:{{client_secret}}",
          "username_field" => "client_id"
        }),
        method("json", "certificate", %{"format" => "json"})
      ]
    }

    assert {:ok, template_attrs} =
             CredentialSecretBuilder.build(
               profile,
               "template",
               %{"client_id" => "client-a", "client_secret" => "secret-a"},
               %{name: "Template credential"}
             )

    assert template_attrs.secret_payload == "client-a:secret-a"
    assert template_attrs.username == "client-a"

    assert {:ok, json_attrs} =
             CredentialSecretBuilder.build(
               profile,
               "json",
               %{"client_id" => "client-b", "client_secret" => "secret-b"},
               %{name: "JSON credential"}
             )

    assert Jason.decode!(json_attrs.secret_payload) == %{
             "client_id" => "client-b",
             "client_secret" => "secret-b"
           }
  end

  test "rejects missing, oversized, and undeclared values" do
    profile = CredentialIntegrationFixtures.target_policy_profile()

    assert {:error, {:missing_credential_field, "token"}} =
             CredentialSecretBuilder.build(profile, "api_token", %{"token" => ""}, %{})

    assert {:error, :undeclared_credential_field} =
             CredentialSecretBuilder.build(
               profile,
               "api_token",
               %{"token" => "ok", "unexpected" => "must-not-be-stored"},
               %{}
             )

    assert {:error, {:invalid_credential_field, "token"}} =
             CredentialSecretBuilder.build(
               profile,
               "api_token",
               %{"token" => String.duplicate("x", 16_385)},
               %{}
             )

    assert {:error, :credential_method_not_found} =
             CredentialSecretBuilder.build(profile, "core-special-case", %{}, %{})
  end

  test "validates SSH private-key material and preserves key fingerprint semantics" do
    method = %{
      "id" => "key_pair",
      "credential_kind" => "ssh_private_key",
      "fields" => [
        %{
          "id" => "private_key",
          "required" => true,
          "secret" => true,
          "public" => false
        }
      ],
      "payload" => %{"format" => "json"}
    }

    profile = %{"provider" => "example-provider", "auth_methods" => [method]}

    assert {:error, :invalid_private_key} =
             CredentialSecretBuilder.build(
               profile,
               "key_pair",
               %{"private_key" => "not-a-private-key"},
               %{name: "Invalid key"}
             )

    private_key =
      "-----BEGIN OPENSSH PRIVATE KEY-----\n" <>
        "b3BlbnNzaC10ZXN0LWtleS1tYXRlcmlhbA==\n" <>
        "-----END OPENSSH PRIVATE KEY-----"

    assert {:ok, attrs} =
             CredentialSecretBuilder.build(
               profile,
               "key_pair",
               %{"private_key" => private_key},
               %{name: "Valid key"}
             )

    assert attrs.public_fingerprint ==
             "SHA256:" <> Base.encode64(:crypto.hash(:sha256, private_key), padding: false)

    refute inspect(Map.delete(attrs, :secret_payload)) =~ "PRIVATE KEY"
    assert Jason.decode!(attrs.secret_payload) == %{"private_key" => private_key}
  end

  defp method(id, credential_kind, payload) do
    %{
      "id" => id,
      "credential_kind" => credential_kind,
      "fields" => [
        %{
          "id" => "client_id",
          "required" => true,
          "secret" => false,
          "public" => true
        },
        %{
          "id" => "client_secret",
          "required" => true,
          "secret" => true,
          "public" => false
        }
      ],
      "payload" => payload
    }
  end

  describe "Proxmox API token descriptor" do
    # Mirrors the proxmox-inventory manifest's api_token method.
    @proxmox_profile %{
      "provider" => "proxmox",
      "auth_methods" => [
        %{
          "id" => "api_token",
          "credential_kind" => "api_token",
          "fields" => [
            %{"id" => "user", "required" => true, "secret" => false, "public" => false},
            %{"id" => "realm", "required" => true, "secret" => false, "public" => false},
            %{"id" => "token_id", "required" => true, "secret" => false, "public" => false},
            %{"id" => "token_secret", "required" => true, "secret" => true, "public" => false}
          ],
          "payload" => %{
            "format" => "template",
            "template" => "{{user}}@{{realm}}!{{token_id}}={{token_secret}}",
            "username_field" => "user"
          }
        }
      ]
    }

    test "renders a complete user@realm!token=secret value" do
      assert {:ok, attrs} =
               CredentialSecretBuilder.build(
                 @proxmox_profile,
                 "api_token",
                 proxmox_values(%{}),
                 %{name: "PVE token"}
               )

      assert attrs.secret_payload == "svc@pve!inventory=00000000-1111-4222-8333-444444444444"
    end

    test "rejects identity fields that carry their own @ or !" do
      assert {:error, {:invalid_credential_field, "user"}} =
               CredentialSecretBuilder.build(
                 @proxmox_profile,
                 "api_token",
                 proxmox_values(%{"user" => "svc@pve", "realm" => "pam"}),
                 %{name: "PVE token"}
               )

      assert {:error, {:invalid_credential_field, "token_id"}} =
               CredentialSecretBuilder.build(
                 @proxmox_profile,
                 "api_token",
                 proxmox_values(%{"token_id" => "svc@pve!inventory"}),
                 %{name: "PVE token"}
               )
    end

    defp proxmox_values(overrides) do
      Map.merge(
        %{
          "user" => "svc",
          "realm" => "pve",
          "token_id" => "inventory",
          "token_secret" => "00000000-1111-4222-8333-444444444444"
        },
        overrides
      )
    end
  end

  describe "native SNMP descriptor" do
    # SNMP has no package to publish a descriptor, so NativeDescriptors supplies
    # one in the shape a manifest would. The point of that shape is that the
    # builder is unchanged -- these assert it really does go through the same
    # path, and that the field ids match what
    # SNMPProfiles.CredentialResolver.broker_json_credential/3 reads. Renaming a
    # field id there would otherwise silently stop the value reaching the poller.
    alias ServiceRadar.Credentials.NativeDescriptors

    test "the community method builds through the ordinary builder" do
      assert {:ok, attrs} =
               CredentialSecretBuilder.build(
                 NativeDescriptors.snmp(),
                 "community",
                 %{"community" => "public-ish"},
                 %{name: "Edge switches", description: nil}
               )

      assert attrs.provider == "snmp"
      assert attrs.credential_kind == :snmp
      assert NativeDescriptors.snmp()["supports_rules"] == true
      assert Jason.decode!(attrs.secret_payload) == %{"community" => "public-ish"}
      assert attrs.public_fingerprint =~ "sha256:"
      assert attrs.metadata["plugin_id"] == "snmp"
      assert attrs.metadata["plugin_version"] == "native"
      refute inspect(attrs.metadata) =~ "public-ish"
    end

    test "the community method stores an SNMPv1 version and refuses one it does not offer" do
      assert {:ok, attrs} =
               CredentialSecretBuilder.build(
                 NativeDescriptors.snmp(),
                 "community",
                 %{"community" => "legacy-ish", "version" => "v1"},
                 %{name: "Legacy switches", description: nil}
               )

      assert Jason.decode!(attrs.secret_payload) == %{
               "community" => "legacy-ish",
               "version" => "v1"
             }

      assert {:error, {:invalid_credential_field, "version"}} =
               CredentialSecretBuilder.build(
                 NativeDescriptors.snmp(),
                 "community",
                 %{"community" => "legacy-ish", "version" => "v3"},
                 %{name: "Legacy switches", description: nil}
               )
    end

    test "the v3 method stores the username publicly and the rest encrypted" do
      assert {:ok, attrs} =
               CredentialSecretBuilder.build(
                 NativeDescriptors.snmp(),
                 "v3",
                 %{
                   "username" => "monitor",
                   "security_level" => "authPriv",
                   "auth_protocol" => "SHA",
                   "auth_password" => "auth-secret",
                   "priv_protocol" => "AES",
                   "priv_password" => "priv-secret"
                 },
                 %{name: "Core switches", description: nil}
               )

      assert attrs.credential_kind == :snmp

      # Public username is readable without decrypting anything.
      assert attrs.username == "monitor"

      assert %{
               "username" => "monitor",
               "security_level" => "authPriv",
               "auth_protocol" => "SHA",
               "auth_password" => "auth-secret",
               "priv_protocol" => "AES",
               "priv_password" => "priv-secret"
             } = Jason.decode!(attrs.secret_payload)

      refute inspect(attrs.metadata) =~ "auth-secret"
      refute inspect(attrs.metadata) =~ "priv-secret"
    end

    test "the security level decides which v3 fields are stored" do
      for {level, stored_fields} <- [
            {"noAuthNoPriv", ~w(security_level username)},
            {"authNoPriv", ~w(auth_password auth_protocol security_level username)},
            {"authPriv",
             ~w(auth_password auth_protocol priv_password priv_protocol security_level username)}
          ] do
        assert {:ok, attrs} =
                 CredentialSecretBuilder.build(
                   NativeDescriptors.snmp(),
                   "v3",
                   %{v3_submission() | "security_level" => level},
                   %{name: "Level #{level}", description: nil}
                 )

        payload = Jason.decode!(attrs.secret_payload)

        assert payload |> Map.keys() |> Enum.sort() == stored_fields, level
        assert payload["security_level"] == level
      end
    end

    test "a level requires every field it uses and none it does not" do
      for {level, field, expected} <- [
            {"noAuthNoPriv", "auth_password", :ok},
            {"noAuthNoPriv", "auth_protocol", :ok},
            {"authNoPriv", "auth_protocol", {:missing_credential_field, "auth_protocol"}},
            {"authNoPriv", "auth_password", {:missing_credential_field, "auth_password"}},
            {"authNoPriv", "priv_password", :ok},
            {"authPriv", "auth_protocol", {:missing_credential_field, "auth_protocol"}},
            {"authPriv", "priv_protocol", {:missing_credential_field, "priv_protocol"}},
            {"authPriv", "priv_password", {:missing_credential_field, "priv_password"}}
          ] do
        values = v3_submission() |> Map.put("security_level", level) |> Map.put(field, "")

        result =
          CredentialSecretBuilder.build(NativeDescriptors.snmp(), "v3", values, %{
            name: "Missing #{field}",
            description: nil
          })

        case expected do
          :ok -> assert {:ok, _attrs} = result, "#{level} without #{field}"
          reason -> assert result == {:error, reason}, "#{level} without #{field}"
        end
      end
    end

    test "a level or protocol the form does not offer is rejected by field" do
      for {field, value} <- [
            {"security_level", "authpriv"},
            {"security_level", "auth_priv"},
            {"auth_protocol", "SHA-256"},
            {"auth_protocol", "SHA3"},
            {"priv_protocol", "AES128"},
            {"priv_protocol", "aes"}
          ] do
        assert CredentialSecretBuilder.build(
                 NativeDescriptors.snmp(),
                 "v3",
                 Map.put(v3_submission(), field, value),
                 %{name: "Unknown #{field}", description: nil}
               ) == {:error, {:invalid_credential_field, field}},
               "#{field}=#{value}"
      end
    end

    test "community and v3 authentication are required but v3 privacy is optional" do
      assert {:ok, _attrs} =
               CredentialSecretBuilder.build(
                 NativeDescriptors.snmp(),
                 "v3",
                 %{"username" => "monitor", "auth_password" => "auth-secret"},
                 %{name: "No privacy", description: nil}
               )

      assert {:error, {:missing_credential_field, "auth_password"}} =
               CredentialSecretBuilder.build(
                 NativeDescriptors.snmp(),
                 "v3",
                 %{"username" => "monitor"},
                 %{name: "No auth", description: nil}
               )

      assert {:error, {:missing_credential_field, "community"}} =
               CredentialSecretBuilder.build(
                 NativeDescriptors.snmp(),
                 "community",
                 %{"community" => ""},
                 %{name: "Blank", description: nil}
               )
    end
  end

  describe "native API token descriptors" do
    alias ServiceRadar.Credentials.NativeDescriptors

    test "the descriptors build scalar inventory tokens with native provenance" do
      for {profile, provider} <- [
            {NativeDescriptors.vulnerability_service(), "vulnerability-service"},
            {NativeDescriptors.otx(), "alienvault-otx-core"}
          ] do
        assert {:ok, attrs} =
                 CredentialSecretBuilder.build(
                   profile,
                   "api_token",
                   %{"api_token" => "invented-feed-token"},
                   %{
                     name: "Invented feed",
                     description: nil
                   }
                 )

        assert attrs.provider == provider
        assert attrs.credential_kind == :api_token
        assert attrs.secret_payload == "invented-feed-token"
        assert attrs.metadata["plugin_id"] == provider
        assert attrs.metadata["plugin_version"] == "native"
        assert attrs.metadata["auth_method"] == "api_token"
      end
    end

    test "rejects an empty token" do
      assert {:error, {:missing_credential_field, "api_token"}} =
               CredentialSecretBuilder.build(
                 NativeDescriptors.vulnerability_service(),
                 "api_token",
                 %{"api_token" => ""},
                 %{name: "Blank", description: nil}
               )
    end
  end

  describe "native s3_compatible descriptor" do
    alias ServiceRadar.Credentials.NativeDescriptors

    test "builds opaque JSON access-key credentials with public access_key_id and rotates legacy opaque records" do
      profile = NativeDescriptors.s3_compatible()
      assert profile["supports_rules"] == false

      assert profile["purposes"] == [
               "camera_archive_write",
               "camera_archive_read",
               "camera_archive_retention"
             ]

      synthetic_secret = String.duplicate("s", 24)
      rotated_secret = String.duplicate("r", 24)

      assert {:ok, attrs} =
               CredentialSecretBuilder.build(
                 profile,
                 "access_key",
                 %{
                   "access_key_id" => "SYNTHETICACCESSKEY01",
                   "secret_access_key" => synthetic_secret
                 },
                 %{name: "Synthetic archive writer", description: nil}
               )

      assert attrs.provider == "s3_compatible"
      assert attrs.credential_kind == :opaque
      assert attrs.username == "SYNTHETICACCESSKEY01"
      assert attrs.metadata["plugin_id"] == "s3_compatible"
      assert attrs.metadata["plugin_version"] == "native"
      assert attrs.metadata["auth_method"] == "access_key"
      refute inspect(Map.delete(attrs, :secret_payload)) =~ synthetic_secret

      assert Jason.decode!(attrs.secret_payload) == %{
               "access_key_id" => "SYNTHETICACCESSKEY01",
               "secret_access_key" => synthetic_secret
             }

      legacy_secret =
        rotatable_secret(%{
          provider: "s3_compatible",
          credential_kind: :opaque,
          metadata: %{}
        })

      assert {:ok, rotated} =
               CredentialSecretBuilder.build_rotation(
                 legacy_secret,
                 profile,
                 %{
                   "access_key_id" => "SYNTHETICACCESSKEY02",
                   "secret_access_key" => rotated_secret
                 },
                 []
               )

      assert rotated.username == "SYNTHETICACCESSKEY02"
      assert rotated.metadata["auth_method"] == "access_key"
      assert rotated.metadata["plugin_id"] == "s3_compatible"
      assert rotated.metadata["plugin_version"] == "native"
      refute inspect(Map.delete(rotated, :secret_payload)) =~ rotated_secret
    end

    test "rejects missing, oversized, or undeclared S3 fields" do
      profile = NativeDescriptors.s3_compatible()

      assert {:error, {:missing_credential_field, "secret_access_key"}} =
               CredentialSecretBuilder.build(
                 profile,
                 "access_key",
                 %{"access_key_id" => "SYNTHETICACCESSKEY01"},
                 %{name: "Incomplete"}
               )

      assert {:error, {:invalid_credential_field, "secret_access_key"}} =
               CredentialSecretBuilder.build(
                 profile,
                 "access_key",
                 %{
                   "access_key_id" => "SYNTHETICACCESSKEY01",
                   "secret_access_key" => String.duplicate("s", 513)
                 },
                 %{name: "Oversized"}
               )

      assert {:error, :undeclared_credential_field} =
               CredentialSecretBuilder.build(
                 profile,
                 "access_key",
                 %{
                   "access_key_id" => "SYNTHETICACCESSKEY01",
                   "secret_access_key" => String.duplicate("x", 16),
                   "session_token" => String.duplicate("t", 16)
                 },
                 %{name: "Unsupported STS"}
               )
    end
  end

  describe "build_rotation/4" do
    alias ServiceRadar.Credentials.NativeDescriptors

    test "defaults AWX token next_rotation_due_at to 90 days on build and rotation when omitted" do
      now = ~U[2026-10-25 12:00:00.000000Z]
      expected_due = DateTime.shift(now, day: 90)

      awx_profile =
        CredentialIntegrationFixtures.target_policy_profile()
        |> Map.put("provider", "awx")
        |> Map.put("plugin_id", "awx")
        |> Map.put("plugin_version", "0.1.22")

      assert {:ok, built} =
               CredentialSecretBuilder.build(
                 awx_profile,
                 "api_token",
                 %{"token" => "awx-token-material"},
                 %{name: "AWX token", last_rotated_at: now}
               )

      assert built.next_rotation_due_at == expected_due

      awx_secret =
        rotatable_secret(%{
          provider: "awx",
          credential_kind: :api_token,
          next_rotation_due_at: nil,
          metadata: %{
            "credential_descriptor" => "package_manifest.v1",
            "auth_method" => "api_token"
          }
        })

      assert {:ok, rotated} =
               CredentialSecretBuilder.build_rotation(
                 awx_secret,
                 awx_profile,
                 %{"token" => "awx-rotated-material"},
                 now: now
               )

      assert rotated.next_rotation_due_at == expected_due
    end

    test "builds only replacement-safe attributes and preserves the due date" do
      due_at = ~U[2027-01-02 03:04:05.000000Z]

      secret =
        rotatable_secret(%{
          secret_payload: "old-material-must-never-be-merged",
          next_rotation_due_at: due_at
        })

      assert {:ok, attrs} =
               CredentialSecretBuilder.build_rotation(
                 secret,
                 CredentialIntegrationFixtures.target_policy_profile(),
                 %{"username" => "new-operator", "password" => "new-password"},
                 []
               )

      assert Enum.sort(Map.keys(attrs)) ==
               Enum.sort([
                 :secret_payload,
                 :username,
                 :public_fingerprint,
                 :metadata,
                 :next_rotation_due_at
               ])

      assert attrs.secret_payload == "new-password"
      assert attrs.username == "new-operator"
      assert attrs.next_rotation_due_at == due_at
      assert attrs.metadata["credential_descriptor"] == "package_manifest.v1"
      assert attrs.metadata["auth_method"] == "username_password"
      refute inspect(attrs) =~ "old-material-must-never-be-merged"
    end

    test "requires a complete replacement instead of falling back to old material" do
      secret = rotatable_secret(%{secret_payload: "old-secret-must-not-fill-required-field"})

      assert {:error, {:missing_credential_field, "password"}} =
               CredentialSecretBuilder.build_rotation(
                 secret,
                 CredentialIntegrationFixtures.target_policy_profile(),
                 %{"username" => "new-operator"},
                 []
               )
    end

    test "rejects external, rotating, and disabled credentials before reading submitted material" do
      marker = "rotation-state-secret-marker"
      profile = CredentialIntegrationFixtures.target_policy_profile()

      cases = [
        {rotatable_secret(%{source_type: :external_reference}),
         :credential_rotation_not_supported},
        {rotatable_secret(%{rotation_state: :rotating}), :credential_rotation_not_allowed},
        {rotatable_secret(%{rotation_state: :disabled}), :credential_rotation_not_allowed}
      ]

      for {secret, expected_error} <- cases do
        # The undeclared field would fail value validation; the state error
        # proves the state check runs before the submitted values are read.
        result =
          CredentialSecretBuilder.build_rotation(
            secret,
            profile,
            %{"username" => "operator", "password" => marker, "undeclared" => marker},
            []
          )

        assert {:error, ^expected_error} = result
        refute inspect(result) =~ marker
      end
    end

    test "rejects stale descriptor identity, provider, kind, and auth method" do
      profile = CredentialIntegrationFixtures.target_policy_profile()
      values = %{"username" => "operator", "password" => "replacement"}

      cases = [
        {rotatable_secret(%{
           metadata: %{"credential_descriptor" => "package_manifest.v1"}
         }), profile, :credential_descriptor_unavailable},
        {rotatable_secret(), Map.put(profile, "provider", "other-provider"),
         :credential_provider_mismatch},
        {rotatable_secret(%{credential_kind: :api_token}), profile, :credential_kind_mismatch},
        {rotatable_secret(%{
           metadata: %{
             "credential_descriptor" => "package_manifest.v1",
             "auth_method" => "removed-method"
           }
         }), profile, :credential_method_not_found}
      ]

      for {secret, fresh_profile, expected_error} <- cases do
        assert {:error, ^expected_error} =
                 CredentialSecretBuilder.build_rotation(secret, fresh_profile, values, [])
      end
    end

    test "allows every declared rotatable lifecycle state" do
      profile = CredentialIntegrationFixtures.target_policy_profile()
      values = %{"username" => "operator", "password" => "replacement"}

      for state <- [:active, :rotation_due, :rotation_failed] do
        assert {:ok, %{secret_payload: "replacement"}} =
                 CredentialSecretBuilder.build_rotation(
                   rotatable_secret(%{rotation_state: state}),
                   profile,
                   values,
                   []
                 )
      end
    end

    test "backfills descriptor metadata for an unambiguous legacy credential" do
      profile =
        CredentialIntegrationFixtures.target_policy_profile()
        |> Map.put("plugin_id", "example-network-package")
        |> Map.put("plugin_version", "9.8.7")

      legacy_secret =
        rotatable_secret(%{
          metadata: %{
            "legacy_username_key" => "api_username",
            "legacy_password_key" => "api_password"
          }
        })

      assert {:ok, attrs} =
               CredentialSecretBuilder.build_rotation(
                 legacy_secret,
                 profile,
                 %{"username" => "new-operator", "password" => "replacement"},
                 []
               )

      assert attrs.metadata == %{
               "auth_method" => "username_password",
               "credential_descriptor" => "package_manifest.v1",
               "plugin_id" => "example-network-package",
               "plugin_version" => "9.8.7"
             }
    end

    test "fails closed when a legacy credential kind maps to multiple current methods" do
      profile = CredentialIntegrationFixtures.target_policy_profile()
      username_password = Enum.at(profile["auth_methods"], 1)

      ambiguous_profile =
        Map.put(profile, "auth_methods", [
          Map.put(username_password, "id", "password_primary"),
          Map.put(username_password, "id", "password_secondary")
        ])

      assert {:error, :credential_auth_method_ambiguous} =
               CredentialSecretBuilder.build_rotation(
                 rotatable_secret(%{metadata: %{}}),
                 ambiguous_profile,
                 %{"username" => "new-operator", "password" => "replacement"},
                 []
               )
    end

    test "does not infer over partial or stale explicit descriptor metadata" do
      profile = CredentialIntegrationFixtures.target_policy_profile()
      values = %{"username" => "operator", "password" => "replacement"}

      metadata_cases = [
        %{"credential_descriptor" => "package_manifest.v1"},
        %{"auth_method" => "username_password"},
        %{
          "credential_descriptor" => "package_manifest.v0",
          "auth_method" => "username_password"
        }
      ]

      for metadata <- metadata_cases do
        assert {:error, :credential_descriptor_unavailable} =
                 CredentialSecretBuilder.build_rotation(
                   rotatable_secret(%{metadata: metadata}),
                   profile,
                   values,
                   []
                 )
      end
    end

    test "an SNMP community rotation left on a blank version keeps the stored version" do
      secret = snmp_community_secret()

      assert {:ok, attrs} =
               CredentialSecretBuilder.build_rotation(
                 secret,
                 NativeDescriptors.snmp(),
                 %{"community" => "rotated-community", "version" => ""},
                 current_payload: fn ->
                   {:ok, Jason.encode!(%{"community" => "old-community", "version" => "v1"})}
                 end
               )

      assert Jason.decode!(attrs.secret_payload) == %{
               "community" => "rotated-community",
               "version" => "v1"
             }
    end

    test "an explicit version wins, and the stored payload is not read for it" do
      assert {:ok, attrs} =
               CredentialSecretBuilder.build_rotation(
                 snmp_community_secret(),
                 NativeDescriptors.snmp(),
                 %{"community" => "rotated-community", "version" => "v2c"},
                 current_payload: fn -> flunk("an explicit version must not read the payload") end
               )

      assert Jason.decode!(attrs.secret_payload) == %{
               "community" => "rotated-community",
               "version" => "v2c"
             }
    end

    test "a blank version whose stored payload cannot be read refuses the rotation" do
      assert {:error, :invalid_credential_rotation} =
               CredentialSecretBuilder.build_rotation(
                 snmp_community_secret(),
                 NativeDescriptors.snmp(),
                 %{"community" => "rotated-community"},
                 current_payload: fn -> {:error, :unavailable} end
               )
    end
  end

  defp snmp_community_secret do
    rotatable_secret(%{
      provider: "snmp",
      credential_kind: :snmp,
      metadata: %{"credential_descriptor" => "package_manifest.v1", "auth_method" => "community"}
    })
  end

  # Everything the form can submit for a v3 credential. Each case using it
  # changes the security level or one field and says what must come out.
  defp v3_submission do
    marker = Integer.to_string(System.unique_integer([:positive]))

    Map.put(
      %{
        "security_level" => "authPriv",
        "auth_protocol" => "SHA256",
        "auth_password" => "auth-marker-" <> marker,
        "priv_protocol" => "AES",
        "priv_password" => "priv-marker-" <> marker
      },
      "username",
      "monitor"
    )
  end

  defp rotatable_secret(overrides \\ %{}) do
    Map.merge(
      %{
        id: "01900000-0000-7000-8000-000000000001",
        provider: "example-network",
        credential_kind: :username_password,
        source_type: :internal_encrypted,
        rotation_state: :active,
        next_rotation_due_at: nil,
        metadata: %{
          "credential_descriptor" => "package_manifest.v1",
          "auth_method" => "username_password"
        }
      },
      overrides
    )
  end
end

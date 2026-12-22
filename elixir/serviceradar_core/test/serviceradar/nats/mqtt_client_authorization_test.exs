defmodule ServiceRadar.NATS.MqttClientAuthorizationTest do
  @moduledoc """
  Unit tests for camera MQTT client permission building, NATS auth callout
  token decoding/signing for username/password over TLS and opt-in mTLS,
  cross-site subject isolation, and wildcard/empty segment rejection.
  """

  use ExUnit.Case, async: true

  alias NKEYS.Keypair
  alias ServiceRadar.Edge.ManagedComponentNatsPermissions
  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.NATS.CertificateAuthorizationToken, as: Token
  alias ServiceRadar.NATS.MqttClientAuthenticator
  alias ServiceRadar.NATS.MqttClientPermissions

  @header %{"typ" => "JWT", "alg" => "ed25519-nkey"}

  describe "MqttClientPermissions" do
    test "grants strict publish-only access to mqtt.events.<vendor>.<site>.> and denies all subscribes" do
      assert {:ok, callout} = MqttClientPermissions.callout_permissions("axis", "site-alpha")
      assert callout.publish == ["mqtt.events.axis.site-alpha.>"]
      assert "$SYS.>" in callout.publish_deny
      assert "events.>" in callout.publish_deny
      assert callout.subscribe == []
      assert callout.subscribe_deny == [">"]
      assert callout.payload == 65_536
      assert callout.subs == 0

      assert {:ok, %{payload: 32_768}} =
               MqttClientPermissions.callout_permissions("axis", "site-alpha",
                 max_payload: 32_768
               )
    end

    test "enforces cross-site isolation and blocks internal platform subjects" do
      {:ok, %{publish: [allowed]}} =
        MqttClientPermissions.callout_permissions("axis", "site-alpha")

      assert Config.nats_filter_covers?(allowed, "mqtt.events.axis.site-alpha.cam-001.motion")
      refute Config.nats_filter_covers?(allowed, "mqtt.events.axis.site-beta.cam-001.motion")
      refute Config.nats_filter_covers?(allowed, "events.alerts")
      refute Config.nats_filter_covers?(allowed, "logs.syslog")
      refute Config.nats_filter_covers?(allowed, "$SYS.REQ.USER.AUTH")
    end

    test "rejects empty, wildcard, and delimiter-bearing vendor or site segments" do
      bad_tokens = [
        nil,
        "",
        " ",
        "*",
        ">",
        "+",
        "#",
        "site.alpha",
        "site/alpha",
        "site alpha",
        "axis*",
        "$SYS"
      ]

      for bad <- bad_tokens do
        assert {:error, :invalid_vendor} =
                 MqttClientPermissions.callout_permissions(bad, "site-alpha")

        assert {:error, :invalid_site} = MqttClientPermissions.callout_permissions("axis", bad)
      end

      assert {:error, :invalid_max_payload} =
               MqttClientPermissions.callout_permissions("axis", "site-alpha", max_payload: 0)

      assert {:error, :invalid_max_payload} =
               MqttClientPermissions.callout_permissions("axis", "site-alpha", max_payload: -1)
    end
  end

  describe "opt-in mTLS camera component permissions" do
    test "grants publish-only MQTT scope for valid mqtt-camera components" do
      permissions =
        ManagedComponentNatsPermissions.for_component(%{
          component_type: "mqtt-camera",
          metadata: %{"vendor" => "axis", "site" => "site-alpha"}
        })

      assert permissions.publish == ["mqtt.events.axis.site-alpha.>"]
      assert permissions.subscribe == []
      assert permissions.subscribe_deny == [">"]
      assert permissions.subs == 0
    end

    test "rejects mqtt-camera components with missing or wildcard scope" do
      assert ManagedComponentNatsPermissions.for_component(%{
               component_type: "mqtt-camera",
               metadata: %{"vendor" => "axis", "site" => "*"}
             }) == nil

      assert ManagedComponentNatsPermissions.for_component(%{
               component_type: "mqtt-camera",
               metadata: %{"vendor" => ">", "site" => "site-alpha"}
             }) == nil

      assert ManagedComponentNatsPermissions.for_component(%{
               component_type: "mqtt-camera",
               metadata: %{}
             }) == nil
    end
  end

  describe "NATS auth callout for CNPG-backed username/password MQTT clients over TLS" do
    test "decodes MQTT callout request, authenticates synthetic CNPG secret, and signs publish-only user JWT" do
      server = new_server_key()
      issuer = Token.new_key(:account)
      user = Token.new_key(:user)
      now = 1_780_000_000

      token =
        sign_auth_request(
          server,
          issuer.public_key,
          user.public_key,
          %{
            "client_info" => %{
              "id" => 42,
              "kind" => "Client",
              "mqtt_id" => "axis-cam-001"
            },
            "connect_opts" => %{
              "user" => "cam-site-alpha",
              "pass" => "synthetic-mqtt-pass-1"
            },
            "client_tls" => %{
              "version" => "1.3",
              "cipher" => "TLS_AES_256_GCM_SHA384"
            }
          },
          now
        )

      assert {:ok, request} = Token.decode_request(token, issuer.public_key, now)
      assert request.auth_method == :mqtt_credentials
      assert request.mqtt_client_id == "axis-cam-001"
      assert request.username == "cam-site-alpha"
      assert request.tls_version == "1.3"

      credential_loader = fn "cam-site-alpha" ->
        {:ok,
         [
           %{
             provider: "nats-mqtt",
             credential_kind: :username_password,
             username: "cam-site-alpha",
             rotation_state: :active,
             metadata: %{"vendor" => "axis", "site" => "site-alpha"},
             secret_payload: Jason.encode!(%{"password" => "synthetic-mqtt-pass-1"})
           }
         ]}
      end

      assert {:allow, grant} =
               MqttClientAuthenticator.authorize(request,
                 credential_loader: credential_loader,
                 now: now
               )

      assert grant.publish == ["mqtt.events.axis.site-alpha.>"]
      assert grant.subscribe == []
      assert grant.subscribe_deny == [">"]
      assert grant.payload == 65_536
      assert grant.subs == 0

      {:ok, signer} = Keypair.from_seed(issuer.seed)
      response_jwt = Token.encode_response(request, {:allow, grant}, signer, "SERVICERADAR", now)
      response_claims = decode_jwt_body!(response_jwt)
      user_jwt = response_claims["nats"]["jwt"]

      assert {:ok, user_nkey} = Token.verify_user_jwt(user_jwt)
      assert user_nkey == user.public_key

      user_claims = decode_jwt_body!(user_jwt)
      assert user_claims["aud"] == "SERVICERADAR"
      assert user_claims["nats"]["pub"]["allow"] == ["mqtt.events.axis.site-alpha.>"]
      assert user_claims["nats"]["sub"] == %{"deny" => [">"]}
      assert user_claims["nats"]["payload"] == 65_536
      assert user_claims["nats"]["subs"] == 0
    end

    test "denies wrong password, disabled credentials, and wildcard scope in CNPG secret" do
      base_request = %{
        auth_method: :mqtt_credentials,
        mqtt_client_id: "axis-cam-002",
        username: "cam-site-alpha",
        password: "wrong-password",
        tls_version: "1.3"
      }

      loader = fn _user ->
        {:ok,
         [
           %{
             provider: "nats-mqtt",
             credential_kind: :username_password,
             username: "cam-site-alpha",
             rotation_state: :active,
             metadata: %{"vendor" => "axis", "site" => "site-alpha"},
             secret_payload: %{"password" => "correct-password"}
           }
         ]}
      end

      assert {:deny, "mqtt credentials rejected"} =
               MqttClientAuthenticator.authorize(base_request, credential_loader: loader)

      disabled_loader = fn _user ->
        {:ok,
         [
           %{
             provider: "nats-mqtt",
             credential_kind: :username_password,
             username: "cam-site-alpha",
             rotation_state: :disabled,
             metadata: %{"vendor" => "axis", "site" => "site-alpha"},
             secret_payload: %{"password" => "correct-password"}
           }
         ]}
      end

      assert {:deny, "mqtt credentials rejected"} =
               MqttClientAuthenticator.authorize(
                 %{base_request | password: "correct-password"},
                 credential_loader: disabled_loader
               )

      wildcard_loader = fn _user ->
        {:ok,
         [
           %{
             provider: "nats-mqtt",
             credential_kind: :username_password,
             username: "cam-site-alpha",
             rotation_state: :active,
             metadata: %{"vendor" => "axis", "site" => ">"},
             secret_payload: %{"password" => "correct-password"}
           }
         ]}
      end

      assert {:deny, "mqtt client scope rejected: invalid_site"} =
               MqttClientAuthenticator.authorize(
                 %{base_request | password: "correct-password"},
                 credential_loader: wildcard_loader
               )
    end

    test "never admits a camera management credential as a broker publishing credential" do
      request = %{
        auth_method: :mqtt_credentials,
        mqtt_client_id: "axis-cam-003",
        username: "cam-site-alpha",
        password: "correct-password",
        tls_version: "1.3"
      }

      for {provider, kind} <- [
            {"axis-camera", :username_password},
            {"nats-mqtt", :api_token}
          ] do
        loader = fn _user ->
          {:ok,
           [
             %{
               provider: provider,
               credential_kind: kind,
               username: "cam-site-alpha",
               rotation_state: :active,
               metadata: %{"vendor" => "axis", "site" => "site-alpha"},
               secret_payload: %{"password" => "correct-password"}
             }
           ]}
        end

        assert {:deny, "mqtt credentials rejected"} =
                 MqttClientAuthenticator.authorize(request, credential_loader: loader)
      end
    end

    test "refuses plaintext MQTT credentials by default and admits only with explicit lab override" do
      plaintext_request = %{
        auth_method: :mqtt_credentials,
        mqtt_client_id: "axis-cam-lab",
        username: "cam-lab",
        password: "lab-password",
        tls_version: nil
      }

      loader = fn _user ->
        {:ok,
         [
           %{
             provider: "nats-mqtt",
             credential_kind: :username_password,
             username: "cam-lab",
             rotation_state: :active,
             metadata: %{"vendor" => "axis", "site" => "lab-01"},
             secret_payload: %{"password" => "lab-password"}
           }
         ]}
      end

      assert {:deny, "mqtt tls required"} =
               MqttClientAuthenticator.authorize(plaintext_request, credential_loader: loader)

      assert {:allow, %{publish: ["mqtt.events.axis.lab-01.>"]}} =
               MqttClientAuthenticator.authorize(plaintext_request,
                 credential_loader: loader,
                 allow_insecure_plaintext: true
               )
    end

    test "rejects non-MQTT username/password callout requests without verified client certificates" do
      server = new_server_key()
      issuer = Token.new_key(:account)
      user = Token.new_key(:user)
      now = 1_780_000_000

      non_mqtt_token =
        sign_auth_request(
          server,
          issuer.public_key,
          user.public_key,
          %{
            "client_info" => %{"id" => 99, "kind" => "Client"},
            "connect_opts" => %{"user" => "cam-site-alpha", "pass" => "secret"},
            "client_tls" => %{"version" => "1.3"}
          },
          now
        )

      assert {:error, :invalid_authorization_request} =
               Token.decode_request(non_mqtt_token, issuer.public_key, now)
    end
  end

  defp new_server_key do
    # Prefix 13 << 3 = 104 => 'N' public key (NATS server key)
    bytes = <<18::5, 13::5, 0::6, :crypto.strong_rand_bytes(32)::binary>>
    seed = Base.encode32(<<bytes::binary, NKEYS.CRC.compute(bytes)::little-16>>, padding: false)
    {:ok, key} = Keypair.from_seed(seed)
    %{seed: seed, keypair: key, public_key: Keypair.public_key(key)}
  end

  defp sign_auth_request(server, issuer_nkey, user_nkey, extra_nats, now) do
    nats =
      Map.merge(
        %{
          "type" => "authorization_request",
          "version" => 2,
          "server_id" => %{"id" => server.public_key},
          "user_nkey" => user_nkey
        },
        extra_nats
      )

    claims = %{
      "iss" => server.public_key,
      "sub" => issuer_nkey,
      "aud" => "nats-authorization-request",
      "iat" => now,
      "exp" => now + 30,
      "nats" => nats
    }

    header = @header |> Jason.encode!() |> Base.url_encode64(padding: false)
    body = claims |> Jason.encode!() |> Base.url_encode64(padding: false)
    unsigned = header <> "." <> body
    unsigned <> "." <> Base.url_encode64(Keypair.sign(server.keypair, unsigned), padding: false)
  end

  defp decode_jwt_body!(jwt) do
    [_header, body, _sig] = String.split(jwt, ".")
    body |> Base.url_decode64!(padding: false) |> Jason.decode!()
  end
end

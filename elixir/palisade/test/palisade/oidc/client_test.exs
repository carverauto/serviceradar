defmodule Palisade.OIDC.ClientTest do
  use ExUnit.Case, async: true

  alias Palisade.OIDC.Client
  alias Palisade.OIDC.Client.Config
  alias Palisade.PKCE

  @issuer "https://1.1.1.1"
  @now 1_800_000_000

  defp base_config(overrides \\ %{}) do
    struct!(
      Config,
      Map.merge(
        %{
          client_id: "web-client",
          client_secret: "secret-123",
          redirect_uri: "https://app.example.com/auth/callback",
          discovery_url: @issuer,
          issuer: @issuer,
          authorization_endpoint: "#{@issuer}/authorize",
          token_endpoint: "#{@issuer}/token",
          jwks_uri: "#{@issuer}/jwks"
        },
        overrides
      )
    )
  end

  describe "authorize_url/2" do
    test "builds S256 PKCE authorization URL and session state" do
      config = base_config(%{discovery_url: nil})

      assert {:ok, url, session} = Client.authorize_url(config)
      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert params["client_id"] == "web-client"
      assert params["redirect_uri"] == "https://app.example.com/auth/callback"
      assert params["response_type"] == "code"
      assert params["code_challenge_method"] == "S256"
      assert params["code_challenge"] == PKCE.challenge_s256(session.code_verifier)
      assert session.pkce? == true
      assert PKCE.valid_verifier_format?(session.code_verifier)
      assert byte_size(session.state) == 43
      assert byte_size(session.nonce) == 43
    end

    test "respects pkce_mode :required and :auto against discovery metadata" do
      no_s256_meta = %{
        "issuer" => @issuer,
        "authorization_endpoint" => "#{@issuer}/authorize",
        "token_endpoint" => "#{@issuer}/token",
        "jwks_uri" => "#{@issuer}/jwks",
        "code_challenge_methods_supported" => ["plain"]
      }

      assert {:error, :pkce_s256_unsupported} =
               Client.authorize_url(base_config(%{pkce_mode: :required}), metadata: no_s256_meta)

      assert {:ok, url, session} =
               Client.authorize_url(base_config(%{pkce_mode: :auto}), metadata: no_s256_meta)

      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      refute Map.has_key?(params, "code_challenge")
      assert session.pkce? == false
      assert session.code_verifier == nil
    end

    test "rejects private/loopback authorization_endpoint via SSRF policy" do
      config =
        base_config(%{authorization_endpoint: "https://127.0.0.1/authorize", discovery_url: nil})

      assert {:error, :disallowed_host} = Client.authorize_url(config)
    end
  end

  describe "exchange_code/4 and refresh_tokens/3" do
    test "exchanges code with PKCE code_verifier via :http_poster seam" do
      parent = self()

      poster = fn url, opts ->
        send(parent, {:posted, url, opts})
        {:ok, %{status: 200, body: %{"access_token" => "at", "id_token" => "idt"}}}
      end

      assert {:ok, %{"access_token" => "at"}} =
               Client.exchange_code(base_config(), "code-1", "verifier-1", http_poster: poster)

      assert_receive {:posted, "https://1.1.1.1/token", opts}
      assert opts[:form][:grant_type] == "authorization_code"
      assert opts[:form][:code] == "code-1"
      assert opts[:form][:code_verifier] == "verifier-1"
      assert opts[:form][:client_secret] == "secret-123"
    end

    test "retries once on closed pooled connection and succeeds on attempt 2" do
      attempts = :atomics.new(1, signed: false)

      poster = fn _url, _opts ->
        case :atomics.add_get(attempts, 1, 1) do
          1 -> {:error, %Req.TransportError{reason: :closed}}
          2 -> {:ok, %{status: 200, body: %{"access_token" => "recovered"}}}
        end
      end

      assert {:ok, %{"access_token" => "recovered"}} =
               Client.exchange_code(base_config(), "code-1", nil,
                 http_poster: poster,
                 retry_delay_ms: 1
               )

      assert :atomics.get(attempts, 1) == 2
    end

    test "does not retry timeout or HTTP error responses" do
      attempts = :atomics.new(1, signed: false)

      timeout_poster = fn _url, _opts ->
        :atomics.add(attempts, 1, 1)
        {:error, %Req.TransportError{reason: :timeout}}
      end

      assert {:error, :token_exchange_failed} =
               Client.exchange_code(base_config(), "code-1", nil,
                 http_poster: timeout_poster,
                 retry_delay_ms: 1
               )

      assert :atomics.get(attempts, 1) == 1

      http_err_poster = fn _url, _opts ->
        :atomics.add(attempts, 1, 1)
        {:ok, %{status: 400, body: %{"error" => "invalid_grant"}}}
      end

      assert {:error, :token_exchange_failed} =
               Client.exchange_code(base_config(), "code-1", nil,
                 http_poster: http_err_poster,
                 retry_delay_ms: 1
               )

      assert :atomics.get(attempts, 1) == 2
    end

    test "refresh_tokens/3 posts grant_type=refresh_token and validates input" do
      assert {:error, :invalid_refresh_token} = Client.refresh_tokens(base_config(), "")
      assert {:error, :invalid_refresh_token} = Client.refresh_tokens(base_config(), nil)

      parent = self()

      poster = fn url, opts ->
        send(parent, {:refreshed, url, opts})
        {:ok, %{status: 200, body: %{"access_token" => "new-at"}}}
      end

      assert {:ok, %{"access_token" => "new-at"}} =
               Client.refresh_tokens(base_config(), "rt-1", http_poster: poster)

      assert_receive {:refreshed, "https://1.1.1.1/token", opts}
      assert opts[:form][:grant_type] == "refresh_token"
      assert opts[:form][:refresh_token] == "rt-1"
    end
  end

  describe "verify_id_token/3 and verify_logout_token/3" do
    setup do
      jwk = JOSE.JWK.generate_key({:okp, :Ed25519})
      {_modules, pub_map} = JOSE.JWK.to_public_map(jwk)
      pub_jwk = Map.merge(pub_map, %{"kid" => "oidc-1", "use" => "sig"})
      %{jwk: jwk, jwks: [pub_jwk]}
    end

    test "verifies valid ID token and enforces nonce", %{jwk: jwk, jwks: jwks} do
      claims = %{
        "iss" => @issuer,
        "aud" => "web-client",
        "sub" => "user-123",
        "email" => "alice@example.com",
        "nonce" => "nonce-xyz",
        "exp" => @now + 300,
        "iat" => @now,
        "nbf" => @now
      }

      token = sign(jwk, "oidc-1", claims)

      assert {:error, :missing_nonce} =
               Client.verify_id_token(base_config(), token, jwks: jwks, now: @now)

      assert {:error, :invalid_nonce} =
               Client.verify_id_token(base_config(), token, jwks: jwks, nonce: "wrong", now: @now)

      assert {:ok, ^claims} =
               Client.verify_id_token(base_config(), token,
                 jwks: jwks,
                 nonce: "nonce-xyz",
                 now: @now
               )
    end

    test "verify_logout_token/3 validates BCL rules (rejects nonce, requires sub or sid, checks event)",
         %{
           jwk: jwk,
           jwks: jwks
         } do
      base_bcl = %{
        "iss" => @issuer,
        "aud" => "web-client",
        "iat" => @now,
        "jti" => "jti-1",
        "events" => %{"http://schemas.openid.net/event/backchannel-logout" => %{}}
      }

      # Valid with sid only
      sid_tok = sign(jwk, "oidc-1", Map.put(base_bcl, "sid", "sess-1"))
      assert {:ok, _} = Client.verify_logout_token(base_config(), sid_tok, jwks: jwks, now: @now)

      # Valid with sub only
      sub_tok = sign(jwk, "oidc-1", Map.put(base_bcl, "sub", "user-1"))
      assert {:ok, _} = Client.verify_logout_token(base_config(), sub_tok, jwks: jwks, now: @now)

      # Rejects nonce
      with_nonce =
        sign(jwk, "oidc-1", Map.merge(base_bcl, %{"sid" => "sess-1", "nonce" => "bad"}))

      assert {:error, :nonce_present} =
               Client.verify_logout_token(base_config(), with_nonce, jwks: jwks, now: @now)

      # Rejects missing both sub and sid
      missing_sub_sid = sign(jwk, "oidc-1", base_bcl)

      assert {:error, :missing_sid} =
               Client.verify_logout_token(base_config(), missing_sub_sid, jwks: jwks, now: @now)

      # Rejects missing backchannel-logout event
      wrong_event =
        sign(jwk, "oidc-1", Map.merge(base_bcl, %{"sid" => "sess-1", "events" => %{}}))

      assert {:error, :invalid_events} =
               Client.verify_logout_token(base_config(), wrong_event, jwks: jwks, now: @now)
    end
  end

  describe "extract_user_info/2" do
    test "extracts standard and nested mapped claims" do
      assert {:ok, %{email: "a@example.com", name: "Alice", external_id: "sub-1"}} =
               Client.extract_user_info(%{
                 "email" => " a@example.com ",
                 "name" => " Alice ",
                 "sub" => " sub-1 "
               })

      config =
        base_config(%{
          claim_mappings: %{
            "email" => "profile.email",
            "name" => "profile.display_name",
            "sub" => "uid"
          }
        })

      assert {:ok, %{email: "nested@example.com", name: nil, external_id: "u-9"}} =
               Client.extract_user_info(
                 %{"uid" => "u-9", "profile" => %{"email" => "nested@example.com"}},
                 config
               )

      assert {:error, :missing_external_id} = Client.extract_user_info(%{"email" => "a@b.com"})
      assert {:error, :missing_email} = Client.extract_user_info(%{"sub" => "u-1"})
    end
  end

  defp sign(jwk, kid, claims) do
    {_protected, compact} =
      jwk
      |> JOSE.JWT.sign(%{"alg" => "EdDSA", "kid" => kid}, claims)
      |> JOSE.JWS.compact()

    compact
  end
end

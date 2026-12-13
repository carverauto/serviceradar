defmodule Palisade.JWT.VerifierTest do
  use ExUnit.Case, async: true

  alias Palisade.JWT.Verifier
  alias Palisade.OIDC.JWKS

  @issuer "https://id.example.com"
  @audience "api-audience"
  @now 1_800_000_000

  describe "signature verification across asymmetric algorithms" do
    test "verifies EdDSA (Ed25519), ES256 (P-256), and RS256 tokens" do
      for {alg, gen_param} <- [
            {"EdDSA", {:okp, :Ed25519}},
            {"ES256", {:ec, :secp256r1}},
            {"RS256", {:rsa, 2048}}
          ] do
        {jwk, pub_jwk} = generate_key(gen_param, "kid-#{alg}")
        token = sign_jwt(jwk, %{"alg" => alg, "kid" => "kid-#{alg}"}, base_claims())

        assert {:ok, claims} =
                 Verifier.verify(token, [pub_jwk],
                   issuer: @issuer,
                   audience: @audience,
                   now: @now
                 )

        assert claims["sub"] == "user-1"
      end
    end

    test "rejects alg: none and HS256 downgrade attacks before verification" do
      {_jwk, rsa_pub} = generate_key({:rsa, 2048}, "rsa-1")

      none_header = Base.url_encode64(~s({"alg":"none","typ":"JWT"}), padding: false)
      payload = Base.url_encode64(Jason.encode!(base_claims()), padding: false)
      none_token = "#{none_header}.#{payload}."
      none_with_sig = "#{none_header}.#{payload}.fakesig"

      assert {:error, :disallowed_algorithm} = Verifier.verify(none_token, [rsa_pub], now: @now)

      assert {:error, :disallowed_algorithm} =
               Verifier.verify(none_with_sig, [rsa_pub], now: @now)

      # Even if a caller accidentally includes "none" in allowed_algs, it is rejected
      assert {:error, :disallowed_algorithm} =
               Verifier.verify(none_with_sig, [rsa_pub],
                 allowed_algs: ["RS256", "none"],
                 now: @now
               )

      # HS256 downgrade signed using an oct key or public key bytes
      oct_jwk = JOSE.JWK.from_oct("super-secret-hmac-key-0123456789")
      hs_token = sign_jwt(oct_jwk, %{"alg" => "HS256", "kid" => "rsa-1"}, base_claims())

      oct_pub = %{
        "kty" => "oct",
        "kid" => "rsa-1",
        "k" => Base.url_encode64("super-secret-hmac-key-0123456789", padding: false)
      }

      assert {:error, :disallowed_algorithm} =
               Verifier.verify(hs_token, [rsa_pub, oct_pub], now: @now)
    end

    test "rejects tampered payloads and invalid signatures" do
      {jwk, pub_jwk} = generate_key({:okp, :Ed25519}, "ed-1")
      {other_jwk, _other_pub} = generate_key({:okp, :Ed25519}, "ed-1")

      bad_sig_token = sign_jwt(other_jwk, %{"alg" => "EdDSA", "kid" => "ed-1"}, base_claims())
      assert {:error, :invalid_signature} = Verifier.verify(bad_sig_token, [pub_jwk], now: @now)

      [h, _p, s] =
        jwk
        |> sign_jwt(%{"alg" => "EdDSA", "kid" => "ed-1"}, base_claims())
        |> String.split(".")

      tampered_payload =
        Base.url_encode64(Jason.encode!(Map.put(base_claims(), "sub", "admin")), padding: false)

      assert {:error, :invalid_signature} =
               Verifier.verify("#{h}.#{tampered_payload}.#{s}", [pub_jwk], now: @now)
    end
  end

  describe "claims validation" do
    setup do
      {jwk, pub_jwk} = generate_key({:okp, :Ed25519}, "ed-claims")
      %{jwk: jwk, jwks: [pub_jwk]}
    end

    test "enforces exp, nbf, and iat with 60s clock skew", %{jwk: jwk, jwks: jwks} do
      # Missing exp rejected by default
      no_exp =
        sign_jwt(jwk, %{"alg" => "EdDSA", "kid" => "ed-claims"}, Map.delete(base_claims(), "exp"))

      assert {:error, :missing_exp} = Verifier.verify(no_exp, jwks, now: @now)

      # Expired beyond 60s skew
      expired =
        sign_jwt(
          jwk,
          %{"alg" => "EdDSA", "kid" => "ed-claims"},
          base_claims(%{"exp" => @now - 61})
        )

      assert {:error, :token_expired} = Verifier.verify(expired, jwks, now: @now)

      # Expired within 60s skew
      within_skew =
        sign_jwt(
          jwk,
          %{"alg" => "EdDSA", "kid" => "ed-claims"},
          base_claims(%{"exp" => @now - 60})
        )

      assert {:ok, _} = Verifier.verify(within_skew, jwks, now: @now)

      # Future nbf beyond 60s skew
      future_nbf =
        sign_jwt(
          jwk,
          %{"alg" => "EdDSA", "kid" => "ed-claims"},
          base_claims(%{"nbf" => @now + 61})
        )

      assert {:error, :token_not_yet_valid} = Verifier.verify(future_nbf, jwks, now: @now)

      # Future iat beyond 60s skew
      future_iat =
        sign_jwt(
          jwk,
          %{"alg" => "EdDSA", "kid" => "ed-claims"},
          base_claims(%{"iat" => @now + 61})
        )

      assert {:error, :invalid_iat} = Verifier.verify(future_iat, jwks, now: @now)
    end

    test "enforces issuer, exact audience, nonce, typ, and required_claims", %{
      jwk: jwk,
      jwks: jwks
    } do
      token =
        sign_jwt(
          jwk,
          %{"alg" => "EdDSA", "kid" => "ed-claims", "typ" => "at+jwt"},
          base_claims(%{"nonce" => "nonce-123", "org_id" => "org-1"})
        )

      assert {:ok, _} =
               Verifier.verify(token, jwks,
                 issuer: @issuer,
                 audience: @audience,
                 nonce: "nonce-123",
                 typ: "at+jwt",
                 required_claims: ["sub", "org_id"],
                 now: @now
               )

      assert {:error, :invalid_issuer} =
               Verifier.verify(token, jwks, issuer: "https://other.example.com", now: @now)

      assert {:error, :invalid_audience} =
               Verifier.verify(token, jwks, audience: "other-api", now: @now)

      assert {:error, :invalid_nonce} =
               Verifier.verify(token, jwks, nonce: "wrong-nonce", now: @now)

      assert {:error, :nonce_present} =
               Verifier.verify(token, jwks, nonce: :forbid, now: @now)

      assert {:error, :invalid_typ} =
               Verifier.verify(token, jwks, typ: "logout+jwt", now: @now)

      assert {:error, {:missing_claim, "missing_key"}} =
               Verifier.verify(token, jwks, required_claims: ["missing_key"], now: @now)

      # Explicit falsy/empty issuer or audience fails closed instead of skipping checks
      assert {:error, :invalid_issuer} = Verifier.verify(token, jwks, issuer: false, now: @now)
      assert {:error, :invalid_issuer} = Verifier.verify(token, jwks, issuer: "", now: @now)

      assert {:error, :invalid_audience} =
               Verifier.verify(token, jwks, audience: false, now: @now)

      assert {:error, :invalid_clock_skew} =
               Verifier.verify(token, jwks, clock_skew_seconds: -1, now: @now)

      # Oversized tokens are rejected before decoding/signature work
      assert {:error, :token_too_large} =
               Verifier.verify(token, jwks, max_token_bytes: 32, now: @now)
    end
  end

  describe "JWKS URI rotation with 60s throttle" do
    test "refetches on unknown kid once per 60s window" do
      server = :"verifier_jwks_#{System.unique_integer([:positive])}"
      start_supervised!({JWKS, name: server})

      {old_jwk, old_pub} = generate_key({:okp, :Ed25519}, "k1")
      {new_jwk, new_pub} = generate_key({:okp, :Ed25519}, "k2")
      {_unknown_jwk, _} = generate_key({:okp, :Ed25519}, "k3")
      jwks_uri = "https://1.1.1.1/jwks"

      calls = :atomics.new(1, signed: false)

      fetcher = fn _url, _opts ->
        n = :atomics.add_get(calls, 1, 1)
        keys = if n == 1, do: [old_pub], else: [old_pub, new_pub]
        {:ok, %{status: 200, body: %{"keys" => keys}}}
      end

      t1 = sign_jwt(old_jwk, %{"alg" => "EdDSA", "kid" => "k1"}, base_claims())
      t2 = sign_jwt(new_jwk, %{"alg" => "EdDSA", "kid" => "k2"}, base_claims())

      assert {:ok, _} =
               Verifier.verify(t1, jwks_uri,
                 jwks_server: server,
                 fetcher: fetcher,
                 now: @now,
                 now_ms: 1_000
               )

      assert :atomics.get(calls, 1) == 1

      # Unknown kid "k2" triggers a throttled refetch and succeeds
      assert {:ok, _} =
               Verifier.verify(t2, jwks_uri,
                 jwks_server: server,
                 fetcher: fetcher,
                 now: @now,
                 now_ms: 2_000
               )

      assert :atomics.get(calls, 1) == 2

      # Flood of unknown kid "k3" within 60s does NOT trigger extra fetches
      t3 = sign_jwt(new_jwk, %{"alg" => "EdDSA", "kid" => "k3"}, base_claims())

      assert {:error, :key_not_found} =
               Verifier.verify(t3, jwks_uri,
                 jwks_server: server,
                 fetcher: fetcher,
                 now: @now,
                 now_ms: 3_000
               )

      assert :atomics.get(calls, 1) == 2
    end
  end

  defp generate_key(spec, kid) do
    jwk = JOSE.JWK.generate_key(spec)
    {_modules, public_map} = JOSE.JWK.to_public_map(jwk)
    {jwk, Map.merge(public_map, %{"kid" => kid, "use" => "sig"})}
  end

  defp sign_jwt(jwk, header, claims) do
    {_protected, compact} =
      jwk
      |> JOSE.JWT.sign(header, claims)
      |> JOSE.JWS.compact()

    compact
  end

  defp base_claims(overrides \\ %{}) do
    Map.merge(
      %{
        "iss" => @issuer,
        "aud" => @audience,
        "sub" => "user-1",
        "exp" => @now + 300,
        "iat" => @now,
        "nbf" => @now
      },
      overrides
    )
  end
end

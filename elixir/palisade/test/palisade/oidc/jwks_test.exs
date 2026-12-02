defmodule Palisade.OIDC.JWKSTest do
  use ExUnit.Case, async: false

  alias Palisade.OIDC.JWKS

  @jwks_uri "https://1.1.1.1/jwks"

  test "raises ArgumentError when named server is not running unless server: nil" do
    assert_raise ArgumentError, ~r/not running/, fn ->
      JWKS.get_or_fetch(@jwks_uri, server: :nonexistent_jwks_server)
    end

    key = %{"kty" => "OKP", "crv" => "Ed25519", "kid" => "k1", "x" => "abc"}
    fetcher = fn _url, _opts -> {:ok, %{status: 200, body: %{"keys" => [key]}}} end

    assert {:ok, [^key]} = JWKS.get_or_fetch(@jwks_uri, server: nil, fetcher: fetcher)
  end

  test "supports default child_spec/1 supervision and SSRF rejection" do
    start_supervised!(JWKS)

    for bad_url <- [
          "http://1.1.1.1/jwks",
          "https://127.0.0.1/jwks",
          "https://169.254.169.254/jwks",
          "https://10.0.0.1/jwks",
          "https://localhost/jwks"
        ] do
      assert {:error, reason} = JWKS.get_or_fetch(bad_url)
      assert reason in [:disallowed_scheme, :disallowed_host]
    end
  end

  test "caches JWKS in ETS and enforces 60s force_refresh throttle without busting stale cache" do
    server = :"jwks_throttle_#{System.unique_integer([:positive])}"
    start_supervised!({JWKS, name: server})

    old_key = %{"kty" => "RSA", "kid" => "old-1", "use" => "sig"}
    new_key = %{"kty" => "RSA", "kid" => "new-2", "use" => "sig"}
    calls = :atomics.new(1, signed: false)

    fetcher = fn _url, _opts ->
      count = :atomics.add_get(calls, 1, 1)

      keys =
        case count do
          1 -> [old_key]
          2 -> [old_key, new_key]
          _ -> [new_key]
        end

      {:ok, %{status: 200, body: %{"keys" => keys}}}
    end

    # Initial populate at t = 1_000
    assert {:ok, [^old_key]} =
             JWKS.get_or_fetch(@jwks_uri, server: server, fetcher: fetcher, now_ms: 1_000)

    # Subsequent normal read hits ETS cache
    assert {:ok, [^old_key]} =
             JWKS.get_or_fetch(@jwks_uri, server: server, fetcher: fetcher, now_ms: 2_000)

    assert :atomics.get(calls, 1) == 1

    # First force_refresh at t = 3_000 succeeds and updates cache
    assert {:ok, [^old_key, ^new_key]} =
             JWKS.get_or_fetch(@jwks_uri,
               server: server,
               fetcher: fetcher,
               force_refresh: true,
               now_ms: 3_000
             )

    assert :atomics.get(calls, 1) == 2

    # Second force_refresh within 60_000ms is throttled and preserves cached keys
    assert {:error, :jwks_refetch_throttled} =
             JWKS.get_or_fetch(@jwks_uri,
               server: server,
               fetcher: fetcher,
               force_refresh: true,
               now_ms: 62_999
             )

    assert :atomics.get(calls, 1) == 2

    assert {:ok, [^old_key, ^new_key]} =
             JWKS.get_or_fetch(@jwks_uri, server: server, fetcher: fetcher, now_ms: 62_999)

    # Once 60_000ms window elapses (t = 63_000), force_refresh succeeds again
    assert {:ok, [^new_key]} =
             JWKS.get_or_fetch(@jwks_uri,
               server: server,
               fetcher: fetcher,
               force_refresh: true,
               now_ms: 63_000
             )

    assert :atomics.get(calls, 1) == 3
  end

  test "preserves previously valid cached keys and throttles for 60s when force_refresh gets HTTP 503" do
    server = :"jwks_503_#{System.unique_integer([:positive])}"
    start_supervised!({JWKS, name: server})

    cached_key = %{"kty" => "RSA", "kid" => "cached-1", "use" => "sig"}
    calls = :atomics.new(1, signed: false)

    fetcher = fn _url, _opts ->
      case :atomics.add_get(calls, 1, 1) do
        1 -> {:ok, %{status: 200, body: %{"keys" => [cached_key]}}}
        _ -> {:ok, %{status: 503, body: %{"error" => "service_unavailable"}}}
      end
    end

    # Prime cache at t = 1_000
    assert {:ok, [^cached_key]} =
             JWKS.get_or_fetch(@jwks_uri, server: server, fetcher: fetcher, now_ms: 1_000)

    assert :atomics.get(calls, 1) == 1

    # force_refresh fails with 503 at t = 2_000
    assert {:error, :jwks_fetch_failed} =
             JWKS.get_or_fetch(@jwks_uri,
               server: server,
               fetcher: fetcher,
               force_refresh: true,
               now_ms: 2_000
             )

    assert :atomics.get(calls, 1) == 2

    # Previously valid cached keys are STILL returned without hitting upstream
    assert {:ok, [^cached_key]} =
             JWKS.get_or_fetch(@jwks_uri, server: server, fetcher: fetcher, now_ms: 2_500)

    assert :atomics.get(calls, 1) == 2

    # Subsequent force_refresh calls within 60s are throttled (no upstream stampede)
    assert {:error, :jwks_refetch_throttled} =
             JWKS.get_or_fetch(@jwks_uri,
               server: server,
               fetcher: fetcher,
               force_refresh: true,
               now_ms: 61_999
             )

    assert :atomics.get(calls, 1) == 2

    assert {:ok, [^cached_key]} =
             JWKS.get_or_fetch(@jwks_uri, server: server, fetcher: fetcher, now_ms: 61_999)

    assert :atomics.get(calls, 1) == 2
  end

  test "select_jwk/3 matches kid/alg, skips enc keys, and rejects incompatible key types" do
    ed_key = %{"kty" => "OKP", "crv" => "Ed25519", "kid" => "ed-1", "use" => "sig"}
    rsa_key = %{"kty" => "RSA", "kid" => "rsa-1", "alg" => "RS256", "use" => "sig"}
    enc_key = %{"kty" => "RSA", "kid" => "rsa-enc", "use" => "enc"}

    keys = [ed_key, rsa_key, enc_key]

    assert {:ok, ^ed_key} = JWKS.select_jwk(keys, "ed-1", "EdDSA")
    assert {:ok, ^rsa_key} = JWKS.select_jwk(%{"keys" => keys}, "rsa-1", "RS256")
    assert {:error, :key_not_found} = JWKS.select_jwk(keys, "rsa-enc", "RS256")
    assert {:error, :key_not_found} = JWKS.select_jwk(keys, "ed-1", "RS256")
    assert {:error, :key_not_found} = JWKS.select_jwk(keys, "rsa-1", "ES256")
    assert {:error, :key_not_found} = JWKS.select_jwk(keys, "missing", "RS256")

    # Single compatible key without kid succeeds; ambiguous multi-key without kid fails closed
    assert {:ok, ^ed_key} = JWKS.select_jwk([ed_key], nil, "EdDSA")

    assert {:error, :key_not_found} =
             JWKS.select_jwk([ed_key, %{ed_key | "kid" => "ed-2"}], nil, "EdDSA")
  end
end

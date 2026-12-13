defmodule Palisade.OIDC.DiscoveryTest do
  use ExUnit.Case, async: true

  alias Palisade.OIDC.Discovery

  @valid_metadata %{
    "issuer" => "https://1.1.1.1",
    "authorization_endpoint" => "https://1.1.1.1/authorize",
    "token_endpoint" => "https://1.1.1.1/token",
    "jwks_uri" => "https://1.1.1.1/jwks"
  }

  describe "SSRF outbound URL enforcement" do
    test "rejects private, loopback, link-local, and non-HTTPS discovery URLs before fetching" do
      called = :atomics.new(1, signed: false)

      fetcher = fn _url, _opts ->
        :atomics.add(called, 1, 1)
        {:ok, %{status: 200, body: @valid_metadata}}
      end

      for url <- [
            "http://1.1.1.1",
            "https://127.0.0.1",
            "https://169.254.169.254/latest/meta-data",
            "https://10.0.0.5",
            "https://192.168.1.1",
            "https://[::1]",
            "https://localhost",
            "https://idp.local",
            "https://1.1.1.1:8443",
            "",
            nil
          ] do
        assert {:error, reason} = Discovery.fetch(url, fetcher: fetcher)
        assert reason in [:disallowed_scheme, :disallowed_host, :disallowed_port, :invalid_url]
      end

      assert :atomics.get(called, 1) == 0
    end

    test "rejects discovery metadata whose endpoints point to private/loopback/non-HTTPS URLs" do
      for {field, bad_url} <- [
            {"authorization_endpoint", "https://127.0.0.1/authorize"},
            {"token_endpoint", "https://169.254.169.254/token"},
            {"jwks_uri", "http://1.1.1.1/jwks"},
            {"jwks_uri", "https://10.0.0.1/jwks"}
          ] do
        bad_metadata = Map.put(@valid_metadata, field, bad_url)
        fetcher = fn _url, _opts -> {:ok, %{status: 200, body: bad_metadata}} end

        assert {:error, {:invalid_endpoint, ^field, _reason}} =
                 Discovery.fetch("https://1.1.1.1", fetcher: fetcher)
      end
    end
  end

  describe "metadata validation and suffix normalization" do
    test "appends /.well-known/openid-configuration once when omitted" do
      parent = self()

      fetcher = fn url, _opts ->
        send(parent, {:fetched, url})
        {:ok, %{status: 200, body: @valid_metadata}}
      end

      assert {:ok, @valid_metadata} = Discovery.fetch("https://1.1.1.1/", fetcher: fetcher)
      assert_receive {:fetched, "https://1.1.1.1/.well-known/openid-configuration"}

      assert {:ok, @valid_metadata} =
               Discovery.fetch("https://1.1.1.1/.well-known/openid-configuration",
                 fetcher: fetcher
               )

      assert_receive {:fetched, "https://1.1.1.1/.well-known/openid-configuration"}

      assert Discovery.ensure_discovery_suffix("https://1.1.1.1/tenant?v=1") ==
               "https://1.1.1.1/tenant/.well-known/openid-configuration?v=1"
    end

    test "requires issuer, authorization_endpoint, token_endpoint, and jwks_uri" do
      incomplete = Map.drop(@valid_metadata, ["jwks_uri", "token_endpoint"])
      fetcher = fn _url, _opts -> {:ok, %{status: 200, body: incomplete}} end

      assert {:error, {:missing_metadata_fields, ["token_endpoint", "jwks_uri"]}} =
               Discovery.fetch("https://1.1.1.1", fetcher: fetcher)
    end

    test "enforces expected_issuer when provided" do
      fetcher = fn _url, _opts -> {:ok, %{status: 200, body: @valid_metadata}} end

      assert {:error, :issuer_mismatch} =
               Discovery.fetch("https://1.1.1.1",
                 fetcher: fetcher,
                 expected_issuer: "https://other.example.com"
               )

      assert {:ok, @valid_metadata} =
               Discovery.fetch("https://1.1.1.1",
                 fetcher: fetcher,
                 expected_issuer: "https://1.1.1.1"
               )
    end

    test "caches metadata in optional ETS table and supports force_refresh" do
      table = :ets.new(:discovery_test_cache, [:set, :public])
      calls = :atomics.new(1, signed: false)

      fetcher = fn _url, _opts ->
        :atomics.add(calls, 1, 1)
        {:ok, %{status: 200, body: @valid_metadata}}
      end

      assert {:ok, @valid_metadata} =
               Discovery.fetch("https://1.1.1.1", cache: table, fetcher: fetcher)

      assert {:ok, @valid_metadata} =
               Discovery.fetch("https://1.1.1.1", cache: table, fetcher: fetcher)

      assert :atomics.get(calls, 1) == 1

      assert {:ok, @valid_metadata} =
               Discovery.fetch("https://1.1.1.1",
                 cache: table,
                 force_refresh: true,
                 fetcher: fetcher
               )

      assert :atomics.get(calls, 1) == 2
    end
  end
end

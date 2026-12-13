defmodule Palisade.RedirectOriginTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Palisade.RedirectOrigin

  describe "sanitize_relative_path/2" do
    test "accepts safe same-origin relative paths" do
      assert RedirectOrigin.sanitize_relative_path("/") == "/"

      assert RedirectOrigin.sanitize_relative_path("/app/items?page=2#summary") ==
               "/app/items?page=2#summary"

      assert RedirectOrigin.sanitize_relative_path("/auth/callback?code=abc") ==
               "/auth/callback?code=abc"
    end

    test "rejects open-redirect and control-character vectors" do
      for unsafe <- [
            nil,
            "",
            :atom,
            "dashboard",
            "//evil.example.com",
            "///evil.example.com/path",
            "/\\evil.example.com",
            "\\/evil.example.com",
            "https://evil.example.com/path",
            "http://evil.example.com",
            "javascript:alert(1)",
            "\n/dashboard",
            "/dashboard\r\nSet-Cookie: a=b",
            "/dashboard\0",
            "/" <> <<0xFF>>
          ] do
        assert RedirectOrigin.sanitize_relative_path(unsafe) == "/",
               "expected #{inspect(unsafe)} to fall back to /"

        assert RedirectOrigin.sanitize_relative_path(unsafe, default: "/home") == "/home"
      end
    end

    property "never returns a protocol-relative or external URL" do
      check all(suffix <- StreamData.string(:ascii, min_length: 0, max_length: 64)) do
        for candidate <- [
              "//" <> suffix,
              "/\\" <> suffix,
              "https://" <> suffix,
              "http://" <> suffix
            ] do
          result = RedirectOrigin.sanitize_relative_path(candidate)
          assert result == "/"
        end
      end
    end
  end

  describe "allowed_origin?/2" do
    test "matches normalized scheme, host case, and effective port" do
      allowlist = ["https://app.example.com", "http://localhost:4000"]

      assert RedirectOrigin.allowed_origin?("https://app.example.com", allowlist)
      assert RedirectOrigin.allowed_origin?("HTTPS://APP.EXAMPLE.COM:443", allowlist)
      assert RedirectOrigin.allowed_origin?("http://localhost:4000", allowlist)
      assert RedirectOrigin.allowed_origin?("http://LOCALHOST:4000", allowlist)
    end

    test "rejects mismatched ports, schemes, paths, subdomains, and userinfo" do
      allowlist = ["https://app.example.com"]

      for rejected <- [
            "http://app.example.com",
            "https://app.example.com:8443",
            "https://evil.app.example.com",
            "https://app.example.com.evil.com",
            "https://app.example.com/path",
            "https://app.example.com/",
            "https://app.example.com?x=1",
            "https://app.example.com#frag",
            "https://user@app.example.com",
            " https://app.example.com",
            "https://app.example.com\n",
            "https://app.example.com\\evil",
            "https://app.example.com" <> <<0xFF>>,
            nil,
            ""
          ] do
        refute RedirectOrigin.allowed_origin?(rejected, allowlist),
               "expected #{inspect(rejected)} to be rejected"
      end

      refute RedirectOrigin.allowed_origin?("https://app.example.com", nil)
      refute RedirectOrigin.allowed_origin?("https://app.example.com", [])
    end
  end

  describe "validate_redirect_uri/3" do
    test "requires exact match by default" do
      registered = ["https://app.example.com/auth/callback", "http://127.0.0.1:4317/cli/callback"]

      assert {:ok, "https://app.example.com/auth/callback"} =
               RedirectOrigin.validate_redirect_uri(
                 "https://app.example.com/auth/callback",
                 registered
               )

      assert {:ok, "http://127.0.0.1:4317/cli/callback"} =
               RedirectOrigin.validate_redirect_uri(
                 "http://127.0.0.1:4317/cli/callback",
                 registered
               )

      for rejected <- [
            "https://app.example.com/auth/callback/extra",
            "https://app.example.com/auth/callback?x=1",
            "https://app.example.com/auth/callback#frag",
            "https://user@app.example.com/auth/callback",
            "https://app.example.com:8443/auth/callback",
            "http://127.0.0.1:9999/cli/callback",
            "https://evil.example.com/auth/callback",
            "https://app.example.com\\evil/auth/callback",
            "https://app.example.com/auth/" <> <<0xFF>>,
            ""
          ] do
        assert {:error, :invalid_redirect_uri} =
                 RedirectOrigin.validate_redirect_uri(rejected, registered),
               "expected #{inspect(rejected)} to be rejected"
      end
    end

    test "allows RFC 8252 loopback ephemeral ports only when allow_loopback_ephemeral_port: true" do
      registered = ["http://127.0.0.1:4317/cli/callback", "http://[::1]:4317/cli/callback"]

      assert {:ok, "http://127.0.0.1:54321/cli/callback"} =
               RedirectOrigin.validate_redirect_uri(
                 "http://127.0.0.1:54321/cli/callback",
                 registered,
                 allow_loopback_ephemeral_port: true
               )

      assert {:ok, "http://[::1]:61000/cli/callback"} =
               RedirectOrigin.validate_redirect_uri(
                 "http://[::1]:61000/cli/callback",
                 registered,
                 allow_loopback_ephemeral_port: true
               )

      for rejected <- [
            "http://127.0.0.1:54321/other",
            "http://127.0.0.1:54321/cli/callback?evil=1",
            "http://127.0.0.1:54321/cli/callback#frag",
            "https://127.0.0.1:54321/cli/callback",
            "http://127.0.0.1/cli/callback",
            "http://127.0.0.1/cli/callback?x=:80",
            "http://[::1]/cli/callback?x=:80",
            "http://192.0.2.1:54321/cli/callback"
          ] do
        assert {:error, :invalid_redirect_uri} =
                 RedirectOrigin.validate_redirect_uri(
                   rejected,
                   registered,
                   allow_loopback_ephemeral_port: true
                 )
      end

      assert {:error, :invalid_redirect_uri} =
               RedirectOrigin.validate_redirect_uri(
                 "http://127.0.0.1/cli/callback?x=:80",
                 ["http://127.0.0.1:4317/cli/callback?x=:80"],
                 allow_loopback_ephemeral_port: true
               )
    end
  end
end

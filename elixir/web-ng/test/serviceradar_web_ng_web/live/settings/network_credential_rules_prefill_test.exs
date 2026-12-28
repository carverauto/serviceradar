defmodule ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.PrefillTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.Prefill

  @moduletag :db_free

  @profiles %{
    "example-hypervisor" => %{
      "provider" => "example-hypervisor",
      "label" => "Example Hypervisor",
      "supports_rules" => true,
      "rule_defaults" => %{"auth_method" => "api_token"},
      "auth_methods" => [
        %{"id" => "username_password", "label" => "Username / password", "credential_kind" => "password"},
        %{"id" => "api_token", "label" => "API token", "credential_kind" => "api_token"}
      ]
    },
    "standalone-vault" => %{
      "provider" => "standalone-vault",
      "label" => "Standalone Vault",
      "supports_rules" => false,
      "auth_methods" => [
        %{"id" => "bearer_token", "label" => "Bearer token", "credential_kind" => "api_token"}
      ]
    }
  }

  describe "build_create_url/2" do
    test "builds prefill query params with safe catalog return_to" do
      pack = %{
        "id" => "io.example.hypervisor-pack",
        "slug" => "example-hypervisor-pack",
        "name" => "Example Hypervisor Pack"
      }

      slot = %{
        "slot" => "hypervisor_api",
        "provider" => "example_hypervisor",
        "purpose" => "Poll synthetic hypervisor metrics"
      }

      url = Prefill.build_create_url(pack, slot)
      uri = URI.parse(url)
      query = URI.decode_query(uri.query)

      assert uri.path == "/settings/networks/credentials/new"
      assert query["provider"] == "example_hypervisor"
      assert query["slot"] == "hypervisor_api"
      assert query["pack"] == "Example Hypervisor Pack"
      assert query["name"] == "Example Hypervisor Pack (hypervisor_api)"
      assert query["purpose"] == "Poll synthetic hypervisor metrics"
      assert query["return_to"] == "/catalog/example-hypervisor-pack"
    end

    test "falls back to /catalog for unsafe slugs and truncates long purpose" do
      pack = %{
        "id" => "io.example.long",
        "slug" => "../settings",
        "name" => "Example Pack"
      }

      slot = %{
        "slot" => "api_key",
        "provider" => "example-hypervisor",
        "purpose" => String.duplicate("a", 260)
      }

      query =
        pack
        |> Prefill.build_create_url(slot)
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.decode_query()

      assert query["return_to"] == "/catalog"
      assert String.length(query["purpose"]) == 200
      assert String.ends_with?(query["purpose"], "…")
    end
  end

  describe "from_params/2" do
    test "returns nil when only provider is present to keep existing /new flows unchanged" do
      assert Prefill.from_params(%{"provider" => "example-hypervisor"}, @profiles) == nil
      assert Prefill.from_params(%{}, @profiles) == nil
    end

    test "matches provider case-insensitively and normalizes underscores to hyphens" do
      params = %{
        "provider" => "EXAMPLE_HYPERVISOR",
        "slot" => "hypervisor_api",
        "pack" => "Example Hypervisor Pack",
        "name" => "Example Hypervisor Pack (hypervisor_api)",
        "purpose" => "Authenticate polling",
        "return_to" => "/catalog/example-hypervisor-pack"
      }

      context = Prefill.from_params(params, @profiles)

      assert context.provider == "example-hypervisor"
      assert context.descriptor.provider == "example-hypervisor"
      assert context.descriptor.method["id"] == "api_token"
      assert context.return_to == "/catalog/example-hypervisor-pack"
      assert context.banner? == true
      assert context.unmatched_provider? == false
      assert Prefill.rule_provider(context, @profiles) == "example-hypervisor"

      assert Prefill.secret_defaults(context) == %{
               "name" => "Example Hypervisor Pack (hypervisor_api)",
               "description" => "Authenticate polling"
             }
    end

    test "exposes descriptor for standalone-only profiles without forcing rule_provider" do
      params = %{
        "provider" => "standalone_vault",
        "slot" => "vault_token",
        "pack" => "Vault Pack",
        "return_to" => "/catalog/vault-pack"
      }

      context = Prefill.from_params(params, @profiles)

      assert context.provider == "standalone-vault"
      assert context.descriptor.method["id"] == "bearer_token"
      assert Prefill.rule_provider(context, @profiles) == nil
    end

    test "flags unmatched providers gracefully and drops unsafe return_to values" do
      params = %{
        "provider" => "unknown_vendor",
        "slot" => "vendor_api",
        "pack" => "Unknown Pack",
        "return_to" => "https://evil.example/phish"
      }

      context = Prefill.from_params(params, @profiles)

      assert context.provider == nil
      assert context.descriptor == nil
      assert context.unmatched_provider? == true
      assert context.return_to == nil
      assert context.banner? == true
    end
  end

  describe "sanitize_return_to/1" do
    test "allows only safe internal /catalog paths" do
      assert Prefill.sanitize_return_to("/catalog") == "/catalog"
      assert Prefill.sanitize_return_to("/catalog/example-pack") == "/catalog/example-pack"
      assert Prefill.sanitize_return_to("/catalog/example-pack?tab=installed") == "/catalog/example-pack?tab=installed"

      for unsafe <- [
            "https://evil.test/catalog",
            "http://evil.test/catalog",
            "//evil.test/catalog",
            "/catalog-evil",
            "/catalog/../settings",
            "/settings/networks/credentials",
            "javascript:alert(1)",
            "/catalog\\evil",
            "/catalog\r\nSet-Cookie: a=b",
            "",
            nil
          ] do
        assert Prefill.sanitize_return_to(unsafe) == nil, "expected #{inspect(unsafe)} to be rejected"
      end
    end
  end

  describe "context_banner/1" do
    test "renders pack, slot, purpose, Back to Catalog link, and optional warning" do
      context = %{
        pack: "Example Hypervisor Pack",
        slot: "hypervisor_api",
        purpose: "Authenticate synthetic hypervisor polling",
        requested_provider: "unknown_vendor",
        return_to: "/catalog/example-hypervisor-pack",
        banner?: true,
        unmatched_provider?: true
      }

      html =
        render_component(&Prefill.context_banner/1,
          context: context,
          id: "test-prefill-banner",
          show_provider_warning?: true
        )

      doc = LazyHTML.from_fragment(html)
      assert html =~ "Example Hypervisor Pack"
      assert html =~ "hypervisor_api"
      assert html =~ "Authenticate synthetic hypervisor polling"
      assert html =~ "No approved integration profile matched"

      assert doc
             |> LazyHTML.query("#test-prefill-banner-return-link")
             |> LazyHTML.attribute("href") == ["/catalog/example-hypervisor-pack"]
    end

    test "renders empty markup when context is absent" do
      html =
        render_component(&Prefill.context_banner/1,
          context: nil,
          id: "empty-banner",
          show_provider_warning?: false
        )

      assert String.trim(html) == ""
    end
  end
end

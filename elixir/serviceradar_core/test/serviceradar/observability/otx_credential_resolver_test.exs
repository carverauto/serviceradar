defmodule ServiceRadar.Observability.OtxCredentialResolverTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Observability.OtxCredentialResolver

  @moduletag :db_free

  @secret_id "018f3f56-1111-7222-8333-123456789abc"

  defp issuer(test_pid) do
    fn attrs, _actor ->
      send(test_pid, {:grant_attrs, attrs})
      {:ok, Map.merge(attrs, %{id: "grant-1", status: :issued})}
    end
  end

  defp secret(provider) do
    fn _grant, opts ->
      assert opts[:audit?]

      {:ok,
       %{value: "  token-value  ", secret: %{provider: provider, credential_kind: :api_token}}}
    end
  end

  test "resolves a credential ID and a stored reference through a grant limited to the OTX API" do
    for ref <- [@secret_id, "credentialref:network-credential-secret:#{@secret_id}"] do
      assert {:ok, "token-value"} =
               OtxCredentialResolver.resolve(ref,
                 grant_issuer: issuer(self()),
                 secret_resolver: secret("alienvault-otx-core")
               )

      assert_received {:grant_attrs,
                       %{
                         secret_id: @secret_id,
                         allowed_hosts: ["otx.alienvault.com"],
                         allowed_methods: ["GET"],
                         allowed_ports: [443],
                         purpose: "threat_intel_sync",
                         resolution_location: :control_plane
                       }}
    end
  end

  test "refuses another provider's credential" do
    assert {:error, :invalid_otx_credential} =
             OtxCredentialResolver.resolve(@secret_id,
               grant_issuer: issuer(self()),
               secret_resolver: secret("proxmox")
             )
  end

  test "refuses a plaintext token before it asks for a grant" do
    assert {:error, :invalid_otx_credential_ref} =
             OtxCredentialResolver.resolve("plaintext-token", grant_issuer: issuer(self()))

    refute_received {:grant_attrs, _}
  end
end

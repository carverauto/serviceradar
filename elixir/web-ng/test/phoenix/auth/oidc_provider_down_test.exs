defmodule ServiceRadarWebNGWeb.Auth.OIDCProviderDownTest do
  @moduledoc "Anybody can send a logout token, so a provider that is down must not be asked for each."

  use ExUnit.Case, async: false

  alias Palisade.OIDC.Discovery
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Auth.OIDCClient

  @moduletag :db_free

  # Refused by the outbound policy before anything is sent.
  @provider "http://idp.example.com"
  @failure_key "failed:oidc_metadata:#{@provider}"

  setup do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)
    if is_nil(Process.whereis(ServiceRadar.PubSub)), do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    if is_nil(Process.whereis(ConfigCache)), do: start_supervised!(ConfigCache)

    put_settings()

    on_exit(fn ->
      if :ets.whereis(ConfigCache) != :undefined do
        :ets.delete(ConfigCache, :auth_settings)
        ConfigCache.clear_cache()
      end
    end)
  end

  test "many bad logout tokens ask a provider that is down once" do
    assert asked(fn ->
             for _ <- 1..25, do: assert({:error, :discovery_failed} = OIDCClient.verify_logout_token("bad"))
           end) == 1
  end

  test "after a while one request asks again and the others still do not" do
    OIDCClient.verify_logout_token("bad")
    ConfigCache.put_cached(@failure_key, System.monotonic_time(:millisecond) - 1)

    assert asked(fn -> for _ <- 1..25, do: OIDCClient.verify_logout_token("bad") end) == 1
  end

  defp asked(fun) do
    Code.ensure_loaded!(Discovery)
    :erlang.trace_pattern({Discovery, :fetch, 1}, true, [:call_count])
    fun.()
    {:call_count, count} = :erlang.trace_info({Discovery, :fetch, 1}, :call_count)
    count
  after
    :erlang.trace_pattern({Discovery, :fetch, 1}, false, [:call_count])
  end

  defp put_settings do
    ConfigCache.clear_cache()

    settings = %{
      is_enabled: true,
      mode: :active_sso,
      provider_type: :oidc,
      oidc_client_id: "client-id",
      oidc_client_secret_encrypted: "client-secret",
      oidc_discovery_url: @provider,
      oidc_scopes: "openid email profile"
    }

    :ets.insert(ConfigCache, {:auth_settings, settings, System.monotonic_time(:millisecond) + to_timeout(minute: 5)})
  end
end

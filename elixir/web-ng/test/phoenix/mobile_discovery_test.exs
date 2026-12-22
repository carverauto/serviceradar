defmodule ServiceRadarWebNGWeb.MobileDiscoveryTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  setup do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    if is_nil(Process.whereis(ServiceRadar.PubSub)), do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    if is_nil(Process.whereis(ConfigCache)), do: start_supervised!(ConfigCache)

    previous_loader = Application.fetch_env(:serviceradar_web_ng, :auth_settings_loader)

    on_exit(fn ->
      case previous_loader do
        {:ok, loader} -> Application.put_env(:serviceradar_web_ng, :auth_settings_loader, loader)
        :error -> Application.delete_env(:serviceradar_web_ng, :auth_settings_loader)
      end

      if :ets.whereis(ConfigCache) != :undefined, do: :ets.delete(ConfigCache, :auth_settings)
    end)
  end

  test "an anonymous app is told that it can sign in" do
    for settings <- [
          {:error, :not_configured},
          {:ok, %{is_enabled: true, mode: :active_sso}},
          # Saved but switched off, so the gateway does not authenticate anyone.
          {:ok, %{is_enabled: false, mode: :passive_proxy}}
        ] do
      assert discover(settings)["sign_in"] == %{"available" => true, "reason" => nil}
    end
  end

  test "sign-in is unavailable behind an authenticating gateway" do
    document = discover({:ok, %{is_enabled: true, mode: :passive_proxy}})

    assert document["sign_in"] == %{"available" => false, "reason" => "passive_proxy"}
  end

  defp discover(settings) do
    Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn -> settings end)
    ConfigCache.invalidate()

    :get
    |> build_conn("/.well-known/serviceradar/mobile")
    |> Router.call(Router.init([]))
    |> json_response(200)
  end
end

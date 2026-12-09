defmodule ServiceRadarWebNG.HorizonProxy.Upstream do
  @moduledoc """
  Web-NG facade delegating Horizon upstream base URL/API key resolution,
  ETS caching, and SSRF validation to `ServiceRadar.Integrations.HorizonUpstream`.
  """

  use GenServer

  alias ServiceRadar.Integrations.HorizonSettings
  alias ServiceRadar.Integrations.HorizonUpstream

  @type source :: HorizonUpstream.source()
  @type config :: HorizonUpstream.config()
  @type sourced_config :: HorizonUpstream.sourced_config()

  @env_resolver {:serviceradar_web_ng, :horizon_proxy_upstream_resolver}

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    HorizonUpstream.init_cache_table()
    {:ok, %{}}
  end

  @spec invalidate_cache() :: :ok
  defdelegate invalidate_cache(), to: HorizonUpstream

  @spec resolve() :: {:ok, config()} | {:error, :not_configured | :invalid_upstream_url}
  def resolve do
    HorizonUpstream.resolve(env_resolver: @env_resolver)
  end

  @spec resolve_with_source() ::
          {:ok, sourced_config()} | {:error, :not_configured | :invalid_upstream_url}
  def resolve_with_source do
    HorizonUpstream.resolve_with_source(env_resolver: @env_resolver)
  end

  @spec resolve_settings_credentials(HorizonSettings.t()) ::
          {:ok, config()} | {:error, :not_configured}
  defdelegate resolve_settings_credentials(settings), to: HorizonUpstream

  @spec validate_base_url(term()) :: {:ok, String.t()} | {:error, :invalid_upstream_url}
  defdelegate validate_base_url(url), to: HorizonUpstream
end

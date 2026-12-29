defmodule ServiceRadar.Gnmi.DesiredStateSync do
  @moduledoc """
  Coordinator GenServer that periodically reconciles `GnmiProfile` resources
  into the `serviceradar-gnmi-desired` NATS KV bucket (handling proactive
  `CredentialBrokerGrant` renewal before expiry) and provisions gNMI JetStream
  streams/mirrors on active edge NATS leaves.
  """

  use GenServer

  alias ServiceRadar.Edge.NatsLeafConfigGenerator
  alias ServiceRadar.EventWriter.LeafSources
  alias ServiceRadar.Gnmi.DesiredStateCompiler
  alias ServiceRadar.NATS.Connection

  require Logger

  @initial_delay_ms 5_000
  @reconcile_interval_ms to_timeout(minute: 5)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Returns the PID of DesiredStateSync if running."
  @spec whereis() :: pid() | nil
  def whereis, do: GenServer.whereis(__MODULE__)

  @doc "Triggers an asynchronous desired-state reconcile when running."
  @spec reconcile() :: :ok
  def reconcile do
    case whereis() do
      nil -> :ok
      pid -> GenServer.cast(pid, :reconcile)
    end
  end

  @impl true
  def init(_opts) do
    Process.send_after(self(), :reconcile, @initial_delay_ms)
    {:ok, %{}}
  end

  @impl true
  def handle_cast(:reconcile, state) do
    run_reconcile()
    {:noreply, state}
  end

  @impl true
  def handle_info(:reconcile, state) do
    run_reconcile()
    Process.send_after(self(), :reconcile, @reconcile_interval_ms)
    {:noreply, state}
  end

  defp run_reconcile do
    if repo_enabled?() and nats_enabled?() do
      reconcile_leaf_streams()

      case DesiredStateCompiler.reconcile() do
        {:ok, summary} ->
          Logger.debug("gNMI desired-state reconcile complete", summary: summary)

        {:error, reason} ->
          Logger.warning("gNMI desired-state reconcile deferred", reason: inspect(reason))
      end
    end
  end

  defp reconcile_leaf_streams do
    with {:ok, conn} <- Connection.get(),
         {:ok, sites} <- LeafSources.load_active_edge_sites() do
      request = fn subject, payload ->
        case Gnat.request(conn, subject, payload, receive_timeout: 5_000) do
          {:ok, %{body: body}} ->
            case Jason.decode(body) do
              {:ok, %{"error" => err}} -> {:error, err}
              {:ok, reply} -> {:ok, reply}
              other -> other
            end

          error ->
            error
        end
      end

      Enum.each(sites, fn site ->
        site_id = Map.get(site, :edge_site_id) || Map.get(site, :id)

        if is_binary(site_id) and site_id != "" do
          _ = NatsLeafConfigGenerator.provision_gnmi_leaf_streams(request, site_id)
        end
      end)
    else
      _ -> :ok
    end
  end

  defp repo_enabled?, do: Application.get_env(:serviceradar_core, :repo_enabled, true) != false

  defp nats_enabled? do
    case System.get_env("NATS_ENABLED") do
      nil -> Application.get_env(:serviceradar_core, :nats_enabled, false)
      value when value in ["true", "1", "yes"] -> true
      _ -> false
    end
  end
end

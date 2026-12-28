defmodule ServiceRadar.TelemetryWriter.TrapLeafStream do
  @moduledoc """
  Core creates the bounded trap queue on enrolled leaves. The trap receiver
  has publish-only credentials. A disconnected leaf keeps its source and
  local queue until the next connection.
  """

  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.ManagedComponentNatsPermissions
  alias ServiceRadar.NATS.JetstreamConsumer
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  require Ash.Query
  require Logger

  @stream "SNMP_TRAPS"

  def tag_sites([], _actor), do: []

  def tag_sites(sites, actor) do
    ids = Enum.map(sites, & &1.edge_site_id)

    CollectorPackage
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    # Bundle signing can fail while certificate enrollment remains active.
    |> Ash.Query.filter(
      collector_type == :trapd and edge_site_id in ^ids and status != :revoked and
        (status != :failed or
           exists(
             managed_component,
             component_type == "trapd" and not blocked and edge_site_id == parent(edge_site_id)
           ))
    )
    |> Ash.Query.select([:edge_site_id])
    |> Ash.read()
    |> case do
      {:ok, packages} ->
        bound = MapSet.new(packages, & &1.edge_site_id)
        Enum.map(sites, &Map.put(&1, :trapd?, MapSet.member?(bound, &1.edge_site_id)))

      {:error, reason} ->
        Logger.warning("Cannot check trap collector bindings", reason: inspect(reason))
        sites
    end
  end

  def ensure_queues(request, sites) do
    sites
    |> Enum.filter(&eligible?/1)
    |> Enum.map(& &1.edge_site_id)
    |> Enum.uniq()
    |> Enum.each(fn site_id ->
      domain = ManagedComponentNatsPermissions.jetstream_domain(site_id)

      case ensure_queue(request, domain) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to provision leaf trap queue",
            domain: domain,
            reason: inspect(reason)
          )
      end
    end)
  end

  defp eligible?(%{trapd?: true, status: status, edge_site_id: id})
       when status in [:connected, :provisioned] and is_binary(id) and id != "", do: true

  defp eligible?(_), do: false

  defp ensure_queue(request, domain) do
    case JetstreamConsumer.stream_info(request, @stream, domain) do
      {:ok, _, _} -> :ok
      :absent -> create(request, domain)
      {:error, _} = error -> error
    end
  end

  defp create(request, domain) do
    config = StateStreamSpec.snmp_traps_stream_config(profile: :compact, replicas: 1)
    api = JetstreamConsumer.js_api(domain)

    case request.("#{api}.STREAM.CREATE.#{@stream}", Jason.encode!(config)) do
      {:ok, %{"error" => reason}} -> {:error, reason}
      {:ok, %{"config" => %{"name" => @stream}}} -> :ok
      {:error, _} = error -> error
      other -> {:error, {:unexpected_stream_create_response, other}}
    end
  end
end

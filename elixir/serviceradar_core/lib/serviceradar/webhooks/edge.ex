defmodule ServiceRadar.Webhooks.Edge do
  @moduledoc "Issues assignment-scoped signing leases."

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialBrokerGrant
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Webhooks.Endpoint

  require Ash.Query
  require Logger

  @actor SystemActor.system(:webhook_edge)

  # Only enrich the approved winner, after validation of operator params.
  def configure(%{addon_id: "webhook", assignment_id: assignment}, agent, params)
      when is_binary(assignment) do
    endpoints =
      Endpoint
      |> Ash.Query.filter(enabled and assignment_id == ^assignment)
      |> Ash.Query.sort(id: :asc)
      |> Ash.read!(actor: @actor)

    {routes, grants} =
      Enum.reduce(endpoints, {[], []}, fn ep, {routes, grants} ->
        case route(ep, agent) do
          {:ok, route, keys} ->
            {[route | routes], keys ++ grants}

          _ ->
            Logger.warning("Signing lease unavailable for webhook endpoint #{ep.id}")
            {routes, grants}
        end
      end)

    applied = MapSet.new(routes, & &1.id)

    %{
      "assignment" => assignment,
      "revision" => revision(Enum.filter(endpoints, &MapSet.member?(applied, &1.id))),
      "port" => Map.get(params, "port", 9847),
      "endpoints" => routes,
      "credential_brokers" => grants
    }
  end

  def configure(_, _, params), do: params

  def revision(endpoints) do
    changes =
      endpoints
      |> Enum.map(&{&1.id, DateTime.to_unix(&1.updated_at, :microsecond)})
      |> Enum.sort()

    :sha256 |> :crypto.hash(:erlang.term_to_binary(changes)) |> Base.encode16(case: :lower)
  end

  defp route(ep, agent) do
    with {:ok, key} <- grant(ep, agent, ep.credential_id),
         {:ok, old} <- previous(ep, agent) do
      route = %{
        id: ep.id,
        assignment: ep.assignment_id,
        grant: key.id,
        previous: old && old.id,
        retireAt: ep.retire_at && DateTime.to_unix(ep.retire_at),
        organizations: ep.organizations,
        repositories: ep.repositories,
        subscriptions: ep.subscriptions,
        cidrs: ep.cidrs,
        limit: ep.rate_limit,
        maxBytes: ep.max_bytes
      }

      keys = [key, old] |> Enum.reject(&is_nil/1) |> Enum.map(&CredentialBrokerGrant.to_payload/1)
      {:ok, route, keys}
    end
  end

  defp previous(ep, agent) do
    if ep.retire_at && DateTime.after?(ep.retire_at, DateTime.utc_now()),
      do: grant(ep, agent, ep.retiring_id),
      else: {:ok, nil}
  end

  defp grant(ep, agent, id) do
    case NetworkCredentialSecret.get_by_id(id, actor: @actor) do
      {:ok,
       %{provider: "github-webhook", credential_kind: :opaque, source_type: :internal_encrypted}} ->
        CredentialBrokerGrant.reuse_or_issue(
          %{
            secret_id: id,
            agent_id: agent,
            consumer_kind: :plugin,
            consumer_id: ep.assignment_id,
            target_kind: "webhook_endpoint",
            target_id: ep.id,
            grant_type: "plugin_credential",
            purpose: "webhook_signing",
            resolution_location: :agent,
            ttl_seconds: 3600
          },
          actor: @actor,
          min_remaining_seconds: 900
        )

      _ ->
        {:error, :credential}
    end
  end
end

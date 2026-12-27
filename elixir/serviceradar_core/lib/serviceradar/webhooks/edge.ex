defmodule ServiceRadar.Webhooks.Edge do
  @moduledoc "Issues assignment-scoped signing leases."

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialBrokerGrant
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Webhooks.Endpoint

  require Ash.Query
  require Logger

  @actor SystemActor.system(:webhook_edge)
  @relay "record-relay:v1"
  @port 9847

  @doc "Whether an add-on package may relay webhook records: approved with record-relay:v1."
  def relay_approved?(%{addon_id: "webhook", status: :approved, approved_capabilities: caps})
      when is_list(caps),
      do: @relay in caps

  def relay_approved?(_), do: false

  @doc """
  The queued-record count a healthy webhook receiver reports in its status, or
  nil. The receiver reports its backlog while healthy so the supervisor keeps
  draining it; that report is not a degradation.
  """
  def backlog(%{addon_id: "webhook", degradation_reason: "queued records: " <> count}) do
    case Integer.parse(count) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  def backlog(_), do: nil

  @doc """
  Whether `value` is a source prefix that central ingress and the agent
  receiver parse alike: canonical text with a prefix length of at least one,
  and not an IPv4-mapped IPv6 address, which the two receivers match differently.
  """
  def prefix?(value) when is_binary(value) do
    with [address, length] <- String.split(value, "/"),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(address)),
         false <- match?({0, 0, 0, 0, 0, 0xFFFF, _, _}, ip),
         {bits, ""} <- Integer.parse(length),
         true <- bits >= 1 and bits <= if(tuple_size(ip) == 4, do: 32, else: 128) do
      value == "#{:inet.ntoa(ip)}/#{bits}"
    else
      _ -> false
    end
  end

  def prefix?(_), do: false

  @doc "The receiver port an assignment's params select."
  def port(params) when is_map(params), do: Map.get(params, "port", @port)
  def port(_), do: @port

  # Only enrich the approved winner, after validation of operator params, and
  # only when its effective capabilities let the supervisor start the relay.
  def configure(%{addon_id: "webhook", assignment_id: assignment} = addon, agent, params)
      when is_binary(assignment) do
    if @relay in List.wrap(addon[:capabilities]),
      do: routes(assignment, agent, params),
      else: params
  end

  def configure(_, _, params), do: params

  defp routes(assignment, agent, params) do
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
    port = port(params)

    %{
      "assignment" => assignment,
      "revision" => revision(Enum.filter(endpoints, &MapSet.member?(applied, &1.id)), port),
      "port" => port,
      "endpoints" => routes,
      "credential_brokers" => grants
    }
  end

  def revision(endpoints, port) do
    changes =
      endpoints
      |> Enum.map(&{&1.id, DateTime.to_unix(&1.updated_at, :microsecond)})
      |> Enum.sort()

    :sha256
    |> :crypto.hash(:erlang.term_to_binary({to_string(port), changes}))
    |> Base.encode16(case: :lower)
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

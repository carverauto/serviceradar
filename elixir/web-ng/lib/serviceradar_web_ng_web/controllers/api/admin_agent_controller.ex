defmodule ServiceRadarWebNGWeb.Api.AdminAgentController do
  @moduledoc """
  Edge API for registered agents (`GET /api/admin/agents`), the edge pipeline
  readiness report (`GET /api/admin/agents/edge-pipeline-readiness`), and operator
  lifecycle actions (`POST /api/admin/agents/:uid/retire`, `DELETE /api/admin/agents/:uid`).

  Requires `settings.edge.manage`, so a CLI token scoped to `edge.manage` can
  inspect, retire, and delete agents without needing the full `/api/v2` JSON:API surface.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Edge.PipelineReadiness
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Infrastructure.AgentLifecycle
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.RBAC

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @default_limit 200
  @max_limit 1000

  @doc "GET /api/admin/agents"
  def index(conn, params) do
    with :ok <- authorize(conn) do
      query =
        Agent
        |> Ash.Query.for_read(:read)
        |> Ash.Query.sort(last_seen_time: :desc_nils_last)
        |> Ash.Query.limit(limit(params["limit"]))
        |> Ash.Query.load(:device)

      with {:ok, agents} <- Ash.read(query, actor: actor(conn)) do
        facts = PipelineReadiness.facts()
        json(conn, %{data: Enum.map(agents, &agent_to_json(&1, facts))})
      end
    end
  end

  @doc """
  GET /api/admin/agents/edge-pipeline-readiness

  Every agent that would be off the durable edge-record pipeline, with each reason
  (`ServiceRadar.Edge.PipelineReadiness`). `ready` is true when none would be. Read-only.
  """
  def edge_pipeline_readiness(conn, _params) do
    with :ok <- authorize(conn),
         {:ok, entries} <- PipelineReadiness.report() do
      json(conn, %{ready: entries == [], data: entries})
    end
  end

  @doc """
  POST /api/admin/agents/:uid/retire

  Retires an agent into `:superseded` state with `superseded_at` set so it leaves
  default operational views, revokes its edge output grants, and records optional
  `reason` metadata. Idempotent when the agent is already superseded/retired.
  """
  def retire(conn, %{"uid" => uid} = params) do
    with :ok <- authorize(conn),
         {:ok, %Agent{} = agent} <-
           AgentLifecycle.retire(uid,
             scope: conn.assigns[:current_scope],
             reason: params["reason"]
           ) do
      facts = PipelineReadiness.facts()
      json(conn, %{data: agent_to_json(agent, facts)})
    end
  end

  @doc """
  DELETE /api/admin/agents/:uid

  Permanently deletes a retired, superseded, disconnected, or unavailable agent.
  Refuses active agents (409 `agent_still_active`) and agents still referenced by
  blocking ownership records (409 `agent_in_use`).
  """
  def delete(conn, %{"uid" => uid}) do
    with :ok <- authorize(conn),
         {:ok, _agent} <- AgentLifecycle.delete(uid, scope: conn.assigns[:current_scope]) do
      send_resp(conn, :no_content, "")
    else
      {:error, :agent_still_active} ->
        conn
        |> put_status(:conflict)
        |> json(%{
          error: "agent_still_active",
          message: "Retire or disconnect the agent before deleting it."
        })

      {:error, {:agent_in_use, blockers}} ->
        conn
        |> put_status(:conflict)
        |> json(%{
          error: "agent_in_use",
          message: "Remove blocking references before deleting this agent.",
          blockers: blockers
        })

      other ->
        other
    end
  end

  defp agent_to_json(agent, facts) do
    {conditions, conditions_error} = edge_pipeline_conditions(agent, facts)
    metadata = if is_map(agent.metadata), do: agent.metadata, else: %{}

    %{
      uid: agent.uid,
      name: agent.name,
      gateway_id: agent.gateway_id,
      status: agent.status,
      superseded_at: agent.superseded_at,
      superseded_by: agent.superseded_by,
      retired_at: Map.get(metadata, "retired_at"),
      retired_by: Map.get(metadata, "retired_by"),
      retired_reason: Map.get(metadata, "retired_reason"),
      last_seen: agent.last_seen_time,
      version: agent.version,
      partition: partition(metadata),
      edge_pipeline_conditions: conditions,
      edge_pipeline_conditions_error: conditions_error
    }
  end

  defp edge_pipeline_conditions(agent, {:ok, facts}), do: {PipelineReadiness.conditions(agent, facts), nil}

  defp edge_pipeline_conditions(_agent, {:error, reason}) when is_atom(reason), do: {nil, Atom.to_string(reason)}

  defp edge_pipeline_conditions(_agent, {:error, _reason}), do: {nil, "edge_pipeline_conditions_unavailable"}

  defp partition(metadata) do
    Map.get(metadata, "partition_id") || Map.get(metadata, "partition") ||
      Map.get(metadata, :partition_id) || Map.get(metadata, :partition)
  end

  defp limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> min(n, @max_limit)
      _ -> @default_limit
    end
  end

  defp limit(_), do: @default_limit

  defp authorize(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        if RBAC.can?(scope, "settings.edge.manage"), do: :ok, else: {:error, :forbidden}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp actor(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} when not is_nil(user) -> conn.assigns[:ash_actor] || user
      _ -> nil
    end
  end
end

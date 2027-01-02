defmodule ServiceRadar.Infrastructure.AgentLifecycle do
  @moduledoc """
  Shared operator lifecycle service for retiring and permanently deleting agents.

  Both the HTTP/JSON API (`AdminAgentController`) and the Web UI (`AgentLive.Show`,
  `AgentLive.Index`) call this module so authorization, state guards, foreign-key
  handling, output-grant revocation, and PubSub broadcasts stay consistent across
  every surface.

  Retiring transitions the agent to `:superseded` with `superseded_at` set and
  `superseded_by` left `nil` (so `AgentSupersession` does not mistake an operator
  retirement marker for a replacement agent UID), revokes its standing edge output
  grants, clears `gateway_id`, and records `retired_at`/`retired_by`/`retired_reason`
  in `metadata`. Because `rust/srql/src/query/agents.rs` filters out rows where
  `superseded_at IS NOT NULL` unless `include_deleted:true` or an explicit lifecycle
  filter is supplied, retired agents leave the default operational list immediately.

  Deleting permanently removes only `:superseded`, `:disconnected`, or `:unavailable`
  rows. Active rows (`:connecting`, `:connected`, `:degraded`) are rejected with
  `{:error, :agent_still_active}`. Blocking ownership references
  (`k8s_inventory_cluster_bindings`, `managed_components`) abort with
  `{:error, {:agent_in_use, blockers}}`. Nullable historical references (`alerts`,
  `checkers`, `service_checks`) are detached (`SET agent_uid = NULL`) inside the
  same transaction before deleting the agent row.
  """

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Repo

  @manage_permission "settings.edge.manage"
  @deletable_statuses [:superseded, :disconnected, :unavailable]
  @deletable_status_strings Enum.map(@deletable_statuses, &Atom.to_string/1)
  @pubsub ServiceRadar.PubSub
  @registrations_topic "agent:registrations"

  @doc "Statuses from which an agent record may be permanently deleted."
  @spec deletable_statuses() :: [atom()]
  def deletable_statuses, do: @deletable_statuses

  @doc "Returns true when the given agent or status may be permanently deleted."
  @spec deletable?(Agent.t() | atom() | String.t() | nil) :: boolean()
  def deletable?(%Agent{status: status}), do: status in @deletable_statuses
  def deletable?(status) when is_atom(status), do: status in @deletable_statuses
  def deletable?(status) when is_binary(status), do: status in @deletable_status_strings
  def deletable?(_), do: false

  @doc """
  Retires an agent into `:superseded` state with `superseded_at` set and
  `superseded_by` left `nil`.

  Options:
    * `:scope` - an `Ash.Scope` value (preferred in web-ng)
    * `:actor` - an Ash actor map/struct
    * `:reason` - optional operator note persisted in `metadata["retired_reason"]`

  Idempotent when the agent is already `:superseded`.
  """
  @spec retire(String.t(), keyword()) :: {:ok, Agent.t()} | {:error, term()}
  def retire(uid, opts \\ [])

  def retire(uid, opts) when is_binary(uid) do
    ash_opts = extract_ash_opts(opts)
    reason = Keyword.get(opts, :reason)

    with :ok <- authorize_manage(ash_opts),
         {:ok, %Agent{} = agent} <- fetch_agent(uid, ash_opts) do
      if agent.status == :superseded do
        {:ok, agent}
      else
        case agent
             |> Ash.Changeset.for_update(:retire, %{reason: reason}, ash_opts)
             |> Ash.update(ash_opts) do
          {:ok, updated} ->
            broadcast({:agent_retired, updated.uid})
            {:ok, updated}

          {:error, _reason} = error ->
            error
        end
      end
    end
  end

  def retire(_uid, _opts), do: {:error, :not_found}

  @doc """
  Permanently deletes a retired, superseded, disconnected, or unavailable agent.

  Options:
    * `:scope` - an `Ash.Scope` value (preferred in web-ng)
    * `:actor` - an Ash actor map/struct
  """
  @spec delete(String.t(), keyword()) ::
          {:ok, Agent.t()}
          | {:error,
             :not_found | :forbidden | :agent_still_active | {:agent_in_use, map()} | term()}
  def delete(uid, opts \\ [])

  def delete(uid, opts) when is_binary(uid) do
    ash_opts = extract_ash_opts(opts)

    with :ok <- authorize_manage(ash_opts),
         {:ok, %Agent{} = _agent} <- fetch_agent(uid, ash_opts) do
      result =
        Repo.transaction(fn ->
          case lock_agent_status(uid) do
            nil ->
              Repo.rollback(:not_found)

            status when status not in @deletable_status_strings ->
              Repo.rollback(:agent_still_active)

            _status ->
              delete_locked_agent(uid, ash_opts)
          end
        end)

      case result do
        {:ok, deleted} ->
          broadcast({:agent_deleted, uid})
          {:ok, deleted}

        {:error, _reason} = error ->
          error
      end
    end
  end

  def delete(_uid, _opts), do: {:error, :not_found}

  defp delete_locked_agent(uid, ash_opts) do
    case blocking_references(uid) do
      blockers when map_size(blockers) > 0 ->
        Repo.rollback({:agent_in_use, blockers})

      _empty ->
        with {:ok, _revoked} <- OutputGrants.revoke_agent(uid, :identity_superseded),
             :ok <- detach_nullable_references(uid),
             {:ok, %Agent{} = agent} <- fetch_agent(uid, ash_opts),
             :ok <- Ash.destroy(agent, ash_opts) do
          agent
        else
          {:ok, nil} -> Repo.rollback(:not_found)
          {:error, reason} -> Repo.rollback(reason)
        end
    end
  end

  defp lock_agent_status(uid) do
    case SQL.query!(
           Repo,
           "SELECT status::text FROM platform.ocsf_agents WHERE uid = $1 FOR UPDATE",
           [uid]
         ) do
      %{rows: [[status]]} -> status
      %{rows: []} -> nil
    end
  end

  defp blocking_references(uid) do
    Enum.reduce(
      [
        {:k8s_inventory_cluster_bindings,
         "SELECT count(*)::bigint FROM platform.k8s_inventory_cluster_bindings WHERE agent_id = $1"},
        {:managed_components,
         "SELECT count(*)::bigint FROM platform.managed_components WHERE host_agent_id = $1"}
      ],
      %{},
      fn {table, sql}, acc ->
        case SQL.query!(Repo, sql, [uid]) do
          %{rows: [[count]]} when is_integer(count) and count > 0 -> Map.put(acc, table, count)
          _ -> acc
        end
      end
    )
  end

  defp detach_nullable_references(uid) do
    Enum.each(
      [
        "UPDATE platform.alerts SET agent_uid = NULL WHERE agent_uid = $1",
        "UPDATE platform.checkers SET agent_uid = NULL WHERE agent_uid = $1",
        "UPDATE platform.service_checks SET agent_uid = NULL WHERE agent_uid = $1"
      ],
      fn sql ->
        SQL.query!(Repo, sql, [uid])
      end
    )

    :ok
  end

  defp fetch_agent(uid, ash_opts) do
    Agent
    |> Ash.Query.for_read(:by_uid, %{uid: uid})
    |> Ash.read_one(ash_opts)
    |> case do
      {:ok, %Agent{} = agent} -> {:ok, agent}
      {:ok, nil} -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp authorize_manage(ash_opts) do
    case resolve_actor(ash_opts) do
      %{role: :system} ->
        :ok

      %{permissions: %MapSet{} = permissions} ->
        if ServiceRadar.Identity.RBAC.Catalog.holds?(permissions, @manage_permission) do
          :ok
        else
          {:error, :forbidden}
        end

      nil ->
        {:error, :forbidden}

      actor ->
        if RBAC.has_permission?(actor, @manage_permission) do
          :ok
        else
          {:error, :forbidden}
        end
    end
  end

  defp resolve_actor(ash_opts) do
    cond do
      Keyword.has_key?(ash_opts, :actor) ->
        Keyword.get(ash_opts, :actor)

      Keyword.has_key?(ash_opts, :scope) ->
        case Ash.Scope.ToOpts.get_actor(Keyword.get(ash_opts, :scope)) do
          {:ok, actor} -> actor
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp extract_ash_opts(opts) do
    cond do
      Keyword.get(opts, :scope) != nil -> [scope: Keyword.fetch!(opts, :scope)]
      Keyword.get(opts, :actor) != nil -> [actor: Keyword.fetch!(opts, :actor)]
      true -> []
    end
  end

  defp broadcast(event) do
    case Process.whereis(@pubsub) do
      nil -> :ok
      _pid -> Phoenix.PubSub.broadcast(@pubsub, @registrations_topic, event)
    end
  end
end

defmodule ServiceRadarWebNG.SRQL.Provider do
  @moduledoc """
  Deployment-owned read adapter for Rust-translated provider plans.

  The configured module must check entitlement in capabilities/1 and again
  on read. It must verify current access to every contributing source before
  filtering, counting or paging. A withheld latest revision hides the record.
  History authorizes each revision separately. Never serialize the scope to a
  peer. Remote implementations must authenticate the peer and principal, bound
  response bytes and time, and disable retries.

  Capabilities are versioned maps with an entities map keyed by canonical name.
  Each declaration has a fields list and a boolean history flag. Pages contain
  version, rows, snapshot and has_more. Snapshot handles are opaque references.
  """
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNG.SRQL.Provider.Schema

  @callback capabilities(Scope.t()) :: {:ok, map()} | {:error, :forbidden | :unavailable}
  @callback read(map(), Scope.t()) ::
              {:ok, map()} | {:error, :forbidden | :unavailable | :snapshot_released}

  @entities ~w(cases recommendations)
  @salt "srql-provider-v1"
  @ttl 300

  @doc "Return only validated declarations visible to this caller. Reads reauthorize independently."
  def discover(%Scope{} = scope) do
    allowed = Enum.filter(@entities, &(EntityAccess.authorize("in:" <> &1, scope) == :ok))

    with [_ | _] <- allowed,
         {:ok, adapter} <- configured_adapter(),
         {:ok, declarations} <- capabilities(adapter, scope) do
      Map.take(declarations, allowed)
    else
      _ -> %{}
    end
  end

  def discover(_), do: %{}

  @doc "Optional entities whose predicates only the canonical translator and adapter may validate."
  def entity?(entity), do: entity in @entities

  def execute(plan, scope) do
    with {:ok, adapter, fields} <- prepare(plan, scope),
         binding = binding_digest(plan, scope, adapter, fields),
         {:ok, request} <- resume(plan, binding),
         {:ok, page} <- read(adapter, request, scope),
         {:ok, page} <- Schema.validate_page(page, request, fields),
         :ok <- check_snapshot(request, page) do
      columns = columns(plan["aggregate"], fields)
      rows = Enum.map(page["rows"], fn row -> Enum.map(columns, &Map.get(row, &1)) end)
      result = %Postgrex.Result{columns: columns, rows: rows, num_rows: length(rows)}

      pagination = %{
        "limit" => plan["limit"],
        "next_cursor" => next_cursor(page, request, binding)
      }

      {:ok, result, pagination}
    end
  end

  defp columns(nil, fields), do: fields
  defp columns(aggregate, _), do: [aggregate["group_by"], aggregate["alias"]]

  defp binding_digest(plan, scope, adapter, fields) do
    query = plan |> Map.drop(~w(cursor limit time_range)) |> Map.update!("filters", &Enum.sort/1)
    grants = scope |> EntityAccess.permission_set() |> Enum.sort()
    principal = {scope.user.id, grants, scope.identity_claims}

    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({adapter, fields, principal, query}, [:deterministic])
    )
  end

  defp secret do
    :serviceradar_web_ng
    |> Application.fetch_env!(ServiceRadarWebNGWeb.Endpoint)
    |> Keyword.fetch!(:secret_key_base)
  end

  defp resume(%{"cursor" => nil} = plan, _), do: {:ok, Map.delete(plan, "cursor")}

  defp resume(%{"cursor" => token} = plan, binding) when is_binary(token) and byte_size(token) <= 8192 do
    case Phoenix.Token.verify(secret(), @salt, token, max_age: @ttl) do
      {:ok, {^binding, range, snapshot, key}} ->
        request =
          plan
          |> Map.delete("cursor")
          |> Map.merge(%{"time_range" => range, "snapshot" => snapshot, "after" => key})

        {:ok, request}

      {:error, :expired} ->
        {:error, :cursor_expired}

      _ ->
        {:error, :incompatible_cursor}
    end
  end

  defp resume(_, _), do: {:error, :incompatible_cursor}

  defp check_snapshot(%{"snapshot" => expected}, %{"snapshot" => actual}) when expected != actual,
    do: {:error, :incompatible_cursor}

  defp check_snapshot(_, _), do: :ok

  defp next_cursor(%{"has_more" => false}, _, _), do: nil

  defp next_cursor(page, plan, binding) do
    keys =
      if plan["aggregate"], do: [plan["aggregate"]["group_by"]], else: ~w(updated_at id revision)

    last = page["rows"] |> List.last() |> Map.take(keys)
    Phoenix.Token.sign(secret(), @salt, {binding, plan["time_range"], page["snapshot"], last})
  end

  defp read(adapter, request, scope) do
    case adapter.read(request, scope) do
      {:ok, page} -> {:ok, page}
      {:error, :forbidden} -> {:error, :forbidden}
      {:error, :snapshot_released} -> {:error, :incompatible_cursor}
      _ -> {:error, :provider_unavailable}
    end
  rescue
    _ -> {:error, :provider_unavailable}
  catch
    :exit, _ -> {:error, :provider_unavailable}
  end

  defp prepare(%{"kind" => "provider", "version" => 1, "entity" => entity} = plan, %Scope{} = scope)
       when entity in @entities do
    with :ok <- EntityAccess.authorize("in:" <> entity, scope),
         {:ok, adapter} <- configured_adapter(),
         {:ok, declarations} <- capabilities(adapter, scope),
         {:ok, fields} <- Schema.select_fields(declarations, plan) do
      {:ok, adapter, fields}
    end
  end

  defp prepare(%{"kind" => "provider", "version" => 1, "entity" => entity}, _) when entity in @entities,
    do: {:error, :forbidden}

  defp prepare(_, _), do: {:error, :unsupported_read_model}

  defp configured_adapter do
    case Application.get_env(:serviceradar_web_ng, :srql_provider) do
      nil -> {:error, :provider_disabled}
      module when is_atom(module) -> {:ok, module}
      _ -> {:error, :provider_unavailable}
    end
  end

  defp capabilities(adapter, scope) do
    case adapter.capabilities(scope) do
      {:ok, capabilities} -> Schema.declarations(capabilities)
      {:error, :forbidden} -> {:error, :forbidden}
      _ -> {:error, :provider_unavailable}
    end
  rescue
    _ -> {:error, :provider_unavailable}
  catch
    :exit, _ -> {:error, :provider_unavailable}
  end
end

defmodule ServiceRadar.Camera.Lifecycle do
  @moduledoc """
  Operator-facing camera source lifecycle (OpenSpec
  `add-camera-walls-and-dashboard-catalog`, design D2).

    * `remove/2` retires a camera as `operator_removed` without deleting its
      device. The camera leaves every live view; its recordings stay reachable.
    * `restore/2` reactivates a retired camera, and is refused while its device is
      soft-deleted (restore the device instead). The device check and the
      reactivation hold the device row, so a concurrent device deletion cannot
      slip between them.
    * `reactivate_device_cameras/2` reactivates the sources an operator device
      restore brings back: only those retired as `device_deleted`, so an operator
      removal survives a device delete and restore. Only operator restore entry
      points call it; gateway, sweep and mapper restores leave cameras retired.
    * `list_removed/1` pages through retired cameras, most recent first.

  `remove/2` and `restore/2` require `devices.delete` (system actors pass). The
  caller is given as `:scope` (a `%{user: user}` scope) or `:actor`, and that
  caller is what the lifecycle event and `retired_by` record. Writes run as a
  system actor, because `ServiceRadar.Camera.Source` lifecycle actions are
  system-only.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.RetiredSourceRelays
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Inventory.Device

  require Ash.Query

  @delete_permission "devices.delete"
  @default_page_limit 50
  @system_actor SystemActor.system(:camera_source_lifecycle)

  @type caller_opts :: [scope: map(), actor: map()]
  @type error ::
          :forbidden | :not_found | :already_retired | :not_retired | :device_deleted | term()

  @doc """
  Retires a camera source as `operator_removed` and closes its live relays.

  Returns `{:error, :already_retired}` for a source that is already retired.
  """
  @spec remove(String.t(), caller_opts()) :: {:ok, Source.t()} | {:error, error()}
  def remove(source_id, opts \\ []) do
    caller = caller(opts)

    with :ok <- authorize(caller),
         {:ok, source} <- fetch(source_id, opts),
         :ok <- require_unretired(source),
         {:ok, retired} <-
           transition(source, :retire, %{
             reason: "operator_removed",
             changed_by: label(caller),
             at: DateTime.utc_now()
           }) do
      :ok = RetiredSourceRelays.close_for_source(retired.id)
      {:ok, retired}
    end
  end

  @doc """
  Reactivates a retired camera source.

  Refused with `{:error, :device_deleted}` while the camera's device is
  soft-deleted, and with `{:error, :not_retired}` for a source that is not retired.
  A device whose row was purged no longer blocks the restore: the next discovery
  run recreates it.
  """
  @spec restore(String.t(), caller_opts()) :: {:ok, Source.t()} | {:error, error()}
  def restore(source_id, opts \\ []) do
    caller = caller(opts)

    with :ok <- authorize(caller),
         {:ok, source} <- fetch(source_id, opts),
         :ok <- require_retired(source) do
      with_device_locked(source.device_uid, fn
        %Device{deleted_at: %DateTime{}} ->
          {:error, :device_deleted}

        _live_or_purged ->
          transition(source, :reactivate, %{changed_by: label(caller), reason: "operator_restore"})
      end)
    end
  end

  @doc """
  Reactivates the device's camera sources retired as `device_deleted`, after an
  operator restored the device. Returns the number reactivated.

  Call it from operator restore entry points only.
  """
  @spec reactivate_device_cameras(String.t(), caller_opts()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def reactivate_device_cameras(device_uid, opts \\ []) when is_binary(device_uid) do
    changed_by = opts |> caller() |> label()

    with_device_locked(device_uid, fn
      %Device{deleted_at: %DateTime{}} ->
        {:ok, 0}

      _live_or_purged ->
        Source
        |> Ash.Query.for_read(:read, %{}, actor: @system_actor)
        |> Ash.Query.filter(device_uid == ^device_uid and retired_reason == "device_deleted")
        |> Ash.read()
        |> case do
          {:ok, sources} -> reactivate_all(sources, changed_by)
          {:error, _} = error -> error
        end
    end)
  end

  @doc """
  Pages through retired camera sources, most recently retired first.

  `opts`: the caller (`:scope` or `:actor`; only cameras it may view, live or
  recorded, are listed), `:limit`
  (default #{@default_page_limit}) and `:offset` (default 0).
  """
  @spec list_removed(keyword()) :: {:ok, Ash.Page.Offset.t()} | {:error, term()}
  def list_removed(opts \\ []) do
    Source
    |> Ash.Query.for_read(:removed, %{}, read_opts(opts))
    |> Ash.read(
      page: [
        limit: Keyword.get(opts, :limit, @default_page_limit),
        offset: Keyword.get(opts, :offset, 0),
        count: true
      ]
    )
  end

  defp reactivate_all(sources, changed_by) do
    Enum.reduce_while(sources, {:ok, 0}, fn source, {:ok, count} ->
      source
      |> Ash.Changeset.for_update(
        :reactivate,
        %{changed_by: changed_by, reason: "device_restored"},
        actor: @system_actor
      )
      |> Ash.update()
      |> case do
        {:ok, _source} -> {:cont, {:ok, count + 1}}
        {:error, error} -> skip_stale(error, count)
      end
    end)
  end

  @doc false
  # Lifecycle writes are compare-and-set (`RecordLifecycleEvent`): a write whose
  # source changed lifecycle since it was read is skipped, not an error.
  @spec ignore_stale({:ok, term()} | {:error, term()}) :: :ok | {:error, term()}
  def ignore_stale({:ok, _record}), do: :ok
  def ignore_stale({:error, error}), do: if(stale?(error), do: :ok, else: {:error, error})

  defp skip_stale(error, count),
    do: if(stale?(error), do: {:cont, {:ok, count}}, else: {:halt, {:error, error}})

  defp stale?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))

  defp stale?(_error), do: false

  defp transition(source, action, args) do
    source
    |> Ash.Changeset.for_update(action, args, actor: @system_actor)
    |> Ash.update()
  end

  defp fetch(source_id, opts) do
    case Source.get_by_id(source_id, Keyword.put(read_opts(opts), :not_found_error?, false)) do
      {:ok, %Source{} = source} -> {:ok, source}
      {:ok, nil} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp require_unretired(%Source{retired_at: nil}), do: :ok
  defp require_unretired(%Source{}), do: {:error, :already_retired}

  defp require_retired(%Source{retired_at: nil}), do: {:error, :not_retired}
  defp require_retired(%Source{}), do: :ok

  # Reactivation runs while the device row is share-locked: a device deletion
  # either committed first and is seen here, or waits, and its trigger then
  # retires what was reactivated.
  defp with_device_locked(device_uid, fun) do
    [Device, Source]
    |> Ash.transact(fn ->
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: true}, actor: @system_actor)
      |> Ash.Query.filter(uid == ^device_uid)
      |> Ash.Query.lock("FOR SHARE")
      |> Ash.read_one()
      |> case do
        {:ok, device} -> {:done, fun.(device)}
        {:error, _} = error -> {:done, error}
      end
    end)
    |> case do
      {:ok, {:done, result}} -> result
      {:error, _} = error -> error
    end
  end

  defp authorize(caller) do
    cond do
      SystemActor.system_actor?(caller) -> :ok
      is_map(caller) and RBAC.has_permission?(caller, @delete_permission) -> :ok
      true -> {:error, :forbidden}
    end
  end

  defp caller(opts) do
    case Keyword.get(opts, :scope) do
      %{user: user} when not is_nil(user) -> user
      _ -> Keyword.get(opts, :actor)
    end
  end

  defp read_opts(opts) do
    case Keyword.get(opts, :scope) do
      nil -> [actor: Keyword.get(opts, :actor)]
      scope -> [scope: scope]
    end
  end

  @doc false
  # The lifecycle event's and `retired_by`'s record of who acted, the same way
  # `Device :bulk_soft_delete` records `deleted_by`.
  @spec label(term()) :: String.t()
  def label(%{} = actor) do
    value = Map.get(actor, :id) || Map.get(actor, "id") || Map.get(actor, :email)
    if is_nil(value) or value == "", do: "unknown", else: to_string(value)
  end

  def label(_actor), do: "unknown"
end

defmodule ServiceRadar.Identity.RBAC do
  @moduledoc """
  RBAC evaluation helpers for role profiles and device group grants.

  A user's `ServiceRadar.Identity.RBAC.AuthorizationContext` holds their
  fleet-wide permission set and, per scopable key, the device group ids their
  device group grants cover (descendants included). It is resolved through one
  shared cache:
  - **L1**: Shared ETS table via `RBAC.Cache` (cross-process, TTL-based)
  - **L2**: Database queries via `effective_authority/2` and
    `RBAC.DeviceGroupGrants.load/1` (fallback)

  Permissions are stored as `MapSet.t(String.t())` for O(1) membership checks.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.Identity.RBAC.DeviceGroupGrants
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadar.Identity.UserGroupMembership

  require Ash.Query
  require Logger

  @spec catalog() :: list()
  def catalog, do: Catalog.catalog()

  @spec permission_keys() :: list(String.t())
  def permission_keys, do: Catalog.permission_keys()

  @spec permissions_for_user(User.t() | map(), keyword()) :: MapSet.t(String.t())
  def permissions_for_user(user, opts \\ [])

  def permissions_for_user(%User{} = user, opts) do
    authorization_context(user, opts).permissions
  end

  # Backward compat for map actors with pre-loaded permissions
  def permissions_for_user(%{permissions: %MapSet{} = permissions}, _opts) do
    permissions
  end

  def permissions_for_user(%{permissions: permissions}, _opts) when is_list(permissions) do
    MapSet.new(permissions)
  end

  def permissions_for_user(%{role: role}, _opts) do
    Catalog.permissions_for_role(role)
  end

  def permissions_for_user(_, _opts), do: MapSet.new()

  @doc """
  The user's cached authorization context: fleet-wide permissions plus the
  device group ids each scopable key is granted on. `fresh?: true` bypasses the
  cache and refreshes it.

  A miss is rebuilt from the user as persisted now, not from `user`, which may
  predate a profile change. When the stored record does not exist or cannot be
  read, the answer comes from `user` as given, and is not cached.

  A user whose record carries a role profile holds no fleet-wide permissions
  for a check that fails to load their authority. The failure is not cached.
  We invalidate the local entry and broadcast the invalidation to other nodes
  through PubSub. Each node reloads the context on its next call after invalidation.
  """
  @spec authorization_context(User.t(), keyword()) :: AuthorizationContext.t()
  def authorization_context(%User{} = user, opts \\ []) do
    cached =
      if Keyword.get(opts, :fresh?, false), do: :miss, else: Cache.get(user.id)

    case cached do
      {:ok, %AuthorizationContext{} = context} -> context
      :miss -> publish_context(user.id, opts) || elem(query_context(user, opts), 1)
    end
  end

  @doc """
  The device group ids the actor holds a device group grant for under `key`,
  expanded to every descendant group. `[]` when there are none.

  A `%User{}` and a map actor carrying a user `:id` (the web-ng scope actor) both
  resolve by user id through the cached authorization context, and a cache miss
  rebuilds it from the persisted user, never from the actor value, which may be
  older than the user's current profile. A revoked grant therefore stops
  applying on the next check. Other actors (system, service accounts) hold no
  grants.
  """
  @spec granted_device_group_ids(term(), String.t(), keyword()) :: [String.t()]
  def granted_device_group_ids(actor, key, opts \\ [])

  def granted_device_group_ids(%{role: :system}, _key, _opts), do: []

  def granted_device_group_ids(%{id: user_id}, key, opts)
      when is_binary(user_id) and is_binary(key) do
    case current_context(user_id, opts) do
      %AuthorizationContext{} = context -> AuthorizationContext.device_group_ids(context, key)
      nil -> []
    end
  end

  def granted_device_group_ids(_actor, _key, _opts), do: []

  @doc """
  Whether the user `user_id` holds `key` fleet-wide now, read from the same
  cached authorization context as `granted_device_group_ids/3`. A permission
  set an actor carries may be older than a role profile change; this is not.
  `false` for a user that no longer exists.
  """
  @spec currently_holds?(String.t(), String.t(), keyword()) :: boolean()
  def currently_holds?(user_id, key, opts \\ []) when is_binary(user_id) and is_binary(key) do
    case current_context(user_id, opts) do
      %AuthorizationContext{permissions: permissions} -> Catalog.holds?(permissions, key)
      nil -> false
    end
  end

  defp current_context(user_id, opts) do
    case Cache.get(user_id) do
      {:ok, %AuthorizationContext{} = cached} -> cached
      :miss -> publish_context(user_id, opts)
    end
  end

  defp load_user(user_id, opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:rbac))

    case Ash.get(User, user_id, actor: actor) do
      {:ok, %User{} = user} -> user
      _ -> nil
    end
  end

  defp publish_context(user_id, opts) do
    generation = Cache.generation(user_id)

    case load_user(user_id, opts) do
      %User{} = user ->
        {status, context} = query_context(user, opts)
        if status == :ok, do: Cache.put(user_id, context, generation)
        context

      nil ->
        nil
    end
  end

  # `:error` marks a context that must not be cached.
  defp query_context(user, opts) do
    {status, permissions} = query_permissions(user, opts)

    {status,
     %AuthorizationContext{
       permissions: permissions,
       device_group_ids: query_device_group_ids(user)
     }}
  end

  # Fails closed: a role profile can be narrower than the base role, so a user
  # who has one gets nothing when it cannot be read. Without one, the base role
  # alone decides, and the catalog defines it.
  defp query_permissions(user, opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:rbac))

    case effective_authority(user, actor) do
      {:ok, %{permissions: %MapSet{} = permissions}} ->
        {:ok, permissions}

      {:error, _reason} when is_nil(user.role_profile_id) ->
        {:ok, Catalog.permissions_for_role(user.role)}

      {:error, _reason} ->
        Logger.warning("Permissions could not be loaded for user #{user.id}")
        invalidate_user_cache(user.id)
        {:error, MapSet.new()}
    end
  end

  # Fails closed: a grant that cannot be read authorizes nothing.
  defp query_device_group_ids(user) do
    case DeviceGroupGrants.load(user.id) do
      {:ok, ids} ->
        ids

      {:error, reason} ->
        Logger.warning("Device group grants could not be loaded: #{inspect(reason)}")
        %{}
    end
  end

  @doc "Compatibility no-op: RBAC caching is shared ETS only."
  def clear_process_cache, do: :ok

  @spec has_permission?(User.t() | map(), String.t(), keyword()) :: boolean()
  def has_permission?(user, permission, opts \\ []) do
    Catalog.holds?(permissions_for_user(user, opts), permission)
  end

  @spec equivalent_keys(String.t()) :: [String.t()]
  def equivalent_keys(permission), do: Catalog.equivalent_keys(permission)

  @doc """
  Broadcasts a cache invalidation for the given user ID.
  Call this when a user's role, profile, user group membership or device group
  grants change.
  """
  @spec invalidate_user_cache(String.t()) :: :ok
  def invalidate_user_cache(user_id) when is_binary(user_id) do
    Cache.invalidate(user_id)

    if Process.whereis(ServiceRadar.PubSub) do
      Phoenix.PubSub.broadcast(
        ServiceRadar.PubSub,
        "rbac:cache_invalidation",
        {:rbac_cache_invalidate, user_id}
      )
    end

    :ok
  end

  @doc """
  Broadcasts a full cache invalidation (e.g. when a RoleProfile changes, or a
  device group is created, moved or deleted).
  """
  @spec invalidate_all_caches() :: :ok
  def invalidate_all_caches do
    Cache.invalidate_all()

    if Process.whereis(ServiceRadar.PubSub) do
      Phoenix.PubSub.broadcast(
        ServiceRadar.PubSub,
        "rbac:cache_invalidation",
        {:rbac_cache_invalidate_all}
      )
    end

    :ok
  end

  @spec effective_profile(User.t(), map()) :: {:ok, RoleProfile.t()} | {:error, term()}
  def effective_profile(%User{} = user, actor) do
    cond do
      not is_nil(user.role_profile_id) ->
        RoleProfile.get_by_id(user.role_profile_id, actor: actor)

      system_profile = Catalog.system_profile_for_role(user.role) ->
        RoleProfile.get_by_system_name(system_profile.system_name, actor: actor)

      true ->
        {:error, :no_profile}
    end
  end

  @spec effective_authority(User.t(), map()) ::
          {:ok,
           %{
             permissions: MapSet.t(String.t()),
             profile_versions: [%{id: String.t(), updated_at: DateTime.t()}]
           }}
          | {:error, term()}
  def effective_authority(%User{} = user, actor) do
    with {:ok, base} <- strict_base_profile(user, actor),
         {:ok, memberships} <- UserGroupMembership.list_by_user(user.id, actor: actor),
         {:ok, groups} <- load_groups_with_profiles(memberships, actor) do
      profiles =
        [base | Enum.map(groups, & &1.role_profile)]
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq_by(& &1.id)
        |> Enum.sort_by(&to_string(&1.id))

      {:ok,
       %{
         permissions: union_permissions(profiles),
         profile_versions: Enum.map(profiles, &profile_version/1)
       }}
    end
  end

  @spec effective_permissions(User.t(), map()) :: {:ok, MapSet.t(String.t())} | {:error, term()}
  def effective_permissions(%User{} = user, actor) do
    with {:ok, %{permissions: permissions}} <- effective_authority(user, actor),
         do: {:ok, permissions}
  end

  defp strict_base_profile(user, actor) do
    case effective_profile(user, actor) do
      {:ok, %RoleProfile{} = profile} -> {:ok, profile}
      {:ok, nil} -> {:error, :no_profile}
      {:error, _reason} = error -> error
    end
  end

  defp load_groups_with_profiles([], _actor), do: {:ok, []}

  defp load_groups_with_profiles(memberships, actor) do
    group_ids = memberships |> Enum.map(& &1.group_id) |> Enum.uniq()

    UserGroup
    |> Ash.Query.filter(id in ^group_ids)
    |> Ash.read(actor: actor, load: [:role_profile])
    |> case do
      {:ok, groups} when length(groups) == length(group_ids) -> {:ok, groups}
      {:ok, _groups} -> {:error, :group_not_found}
      {:error, _reason} = error -> error
    end
  end

  defp union_permissions(profiles) do
    Enum.reduce(profiles, MapSet.new(), fn profile, permissions ->
      MapSet.union(permissions, MapSet.new(profile.permissions || []))
    end)
  end

  defp profile_version(profile), do: %{id: to_string(profile.id), updated_at: profile.updated_at}
end

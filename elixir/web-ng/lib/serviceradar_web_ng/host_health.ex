defmodule ServiceRadarWebNG.HostHealth do
  @moduledoc """
  Host Health profile operations for settings and automation.

  The SysmonProfile resource validates targeting and notifies the agent
  configuration dispatcher after a successful mutation, including form saves.
  """

  use Boundary,
    top_level?: true,
    check: [apps: [:serviceradar_core]],
    deps: [ServiceRadar, ServiceRadarWebNG.Accounts, ServiceRadarWebNG.RBAC],
    exports: :all

  alias ServiceRadar.SysmonProfiles.SysmonProfile
  alias ServiceRadar.SysmonProfiles.Targeting
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.RBAC

  def authorize(%Scope{user: user} = scope) when not is_nil(user) do
    if RBAC.can?(scope, "settings.sysmon_profiles.manage"), do: :ok, else: {:error, :forbidden}
  end

  def authorize(_), do: {:error, :unauthorized}

  def list(scope) do
    with :ok <- authorize(scope) do
      SysmonProfile
      |> Ash.Query.for_read(:read, %{}, scope: scope)
      |> Ash.Query.sort(priority: :desc, name: :asc)
      |> Ash.read(scope: scope)
    end
  end

  def get(scope, id) do
    with :ok <- authorize(scope),
         {:ok, uuid} <- Ecto.UUID.cast(id),
         {:ok, %SysmonProfile{} = profile} <-
           Ash.get(SysmonProfile, uuid, scope: scope, not_found_error?: false) do
      {:ok, profile}
    else
      {:ok, nil} -> {:error, :not_found}
      :error -> {:error, :not_found}
      error -> error
    end
  end

  def preview(scope, target_query) do
    with :ok <- authorize(scope),
         {:ok, actor} <- Ash.Scope.ToOpts.get_actor(scope) do
      Targeting.preview(target_query, actor)
    end
  end

  def create(scope, attrs) do
    with :ok <- authorize(scope) do
      SysmonProfile
      |> Ash.Changeset.for_create(:create, attrs, scope: scope)
      |> Ash.create(scope: scope)
    end
  end

  def update(scope, id, attrs) do
    with {:ok, profile} <- get(scope, id) do
      profile
      |> Ash.Changeset.for_update(:update, attrs, scope: scope)
      |> Ash.update(scope: scope)
    end
  end

  def delete(scope, id) do
    with {:ok, profile} <- get(scope, id) do
      profile
      |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope)
      |> Ash.destroy(scope: scope)
    end
  end
end

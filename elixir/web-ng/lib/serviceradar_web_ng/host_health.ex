defmodule ServiceRadarWebNG.HostHealth do
  @moduledoc """
  Host Health profile operations for settings and automation.

  The SysmonProfile resource validates targeting and notifies the agent
  configuration dispatcher after a successful mutation, including form saves.
  """

  use Boundary,
    top_level?: true,
    check: [apps: [:serviceradar_core]],
    deps: [ServiceRadar, ServiceRadarWebNG, ServiceRadarWebNG.Accounts, ServiceRadarWebNG.RBAC],
    exports: :all

  alias ServiceRadar.SysmonProfiles.SysmonProfile
  alias ServiceRadar.SysmonProfiles.Targeting
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.ConfigurationRequest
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
         {:ok, uuid} <- Ecto.UUID.cast(id) do
      SysmonProfile
      |> Ash.get(uuid, scope: scope)
      |> ConfigurationRequest.require_record()
    else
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

  def update(scope, id, attrs, opts \\ []) do
    with {:ok, profile} <- get(scope, id) do
      profile
      |> Ash.Changeset.for_update(:update, attrs, scope: scope)
      |> ConfigurationRequest.constrain(opts)
      |> Ash.update(scope: scope)
      |> ConfigurationRequest.normalize_result()
    end
  end

  def delete(scope, id, opts \\ []) do
    with {:ok, profile} <- get(scope, id) do
      profile
      |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope)
      |> ConfigurationRequest.constrain(opts)
      |> Ash.destroy(scope: scope)
      |> ConfigurationRequest.normalize_result()
    end
  end
end

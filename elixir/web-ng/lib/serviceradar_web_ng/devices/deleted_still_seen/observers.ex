defmodule ServiceRadarWebNG.Devices.DeletedStillSeen.Observers do
  @moduledoc """
  Names for what still finds a deleted device.

  A sighting (`ServiceRadar.Inventory.DeletedDeviceSighting`) stores its observer as a kind and a
  reference: a sweep group, discovery job, integration source or plugin assignment id, or an
  agent uid. This resolves the references of many sightings with one read per resource, as the
  signed-in user. A reference that no longer names anything, or that the user may not read, keeps
  the stored text and has no target.
  """

  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Integrations.IntegrationSource
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.SweepJobs.SweepGroup

  require Ash.Query
  require Logger

  # What the recorders store when they do not know which job or assignment made the report.
  @unnamed_refs %{mapper: "mapper", camera: "camera_inventory"}

  @type key :: {atom(), String.t()}
  @type target :: {:sweep | :mapper | :sync | :plugin | :agent, String.t()}
  @type observer :: %{name: String.t() | nil, target: target() | nil}

  @doc """
  The observer of each `{kind, reference}`, keyed by it. `name` is nil when the report did not say
  which job it came from.
  """
  @spec resolve(map(), Enumerable.t()) :: %{key() => observer()}
  def resolve(scope, keys) do
    keys = Enum.uniq(keys)

    names =
      %{}
      |> Map.merge(named(scope, SweepGroup, :sweep, keys))
      |> Map.merge(named(scope, MapperJob, :mapper, keys))
      |> Map.merge(named(scope, IntegrationSource, :sync, keys))
      |> Map.merge(plugins(scope, keys))

    agents = agents(scope, Enum.reject(keys, &(is_map_key(names, &1) or elem(&1, 0) in [:sweep, :sync])))

    Map.new(keys, fn {kind, ref} = key ->
      cond do
        observer = names[key] -> {key, observer}
        observer = agents[ref] -> {key, observer}
        @unnamed_refs[kind] == ref -> {key, %{name: nil, target: nil}}
        true -> {key, %{name: ref, target: nil}}
      end
    end)
  end

  defp named(scope, resource, kind, keys) do
    resource
    |> read_ids(scope, uuids(keys, kind), [:id, :name])
    |> Map.new(&{{kind, &1.id}, %{name: &1.name, target: {kind, &1.id}}})
  end

  defp plugins(scope, keys) do
    ids = uuids(keys, :camera) ++ uuids(keys, :sync)
    fields = [:id, :plugin_package_id, :rollout_plugin_package_id, :agent_uid]
    assignments = read_ids(PluginAssignment, scope, ids, fields)

    package_ids = assignments |> Enum.map(&PluginAssignment.effective_package_id/1) |> Enum.uniq()
    packages = PluginPackage |> read_ids(scope, package_ids, [:id, :name]) |> Map.new(&{&1.id, &1.name})

    for %{id: id} = assignment <- assignments,
        package_id = PluginAssignment.effective_package_id(assignment),
        name = packages[package_id],
        kind <- [:camera, :sync],
        into: %{} do
      {{kind, id}, %{name: assignment_name(name, assignment.agent_uid), target: {:plugin, package_id}}}
    end
  end

  # One package can be assigned to several agents; the agent tells the assignments apart.
  defp assignment_name(package, agent_uid) when is_binary(agent_uid) and agent_uid != "", do: "#{package} on #{agent_uid}"

  defp assignment_name(package, _agent_uid), do: package

  defp agents(_scope, []), do: %{}

  defp agents(scope, keys) do
    uids = keys |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    Agent
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.filter(uid in ^uids)
    |> Ash.Query.select([:uid, :name])
    |> Ash.read(scope: scope, page: [limit: length(uids)])
    |> rows(Agent)
    |> Map.new(&{&1.uid, %{name: agent_name(&1), target: {:agent, &1.uid}}})
  end

  defp agent_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp agent_name(%{uid: uid}), do: uid

  defp read_ids(_resource, _scope, [], _fields), do: []

  defp read_ids(resource, scope, ids, fields) do
    resource
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select(fields)
    |> Ash.read(scope: scope)
    |> rows(resource)
  end

  # A name is a convenience: when it cannot be read, the row still shows the reference.
  defp rows(result, resource) do
    case Page.unwrap(result) do
      {:ok, rows} ->
        rows

      {:error, reason} ->
        Logger.info("Could not name #{inspect(resource)} observers: #{inspect(reason, limit: 5)}")
        []
    end
  end

  defp uuids(keys, kind) do
    for {^kind, ref} <- keys, {:ok, ^ref} <- [Ecto.UUID.cast(ref)], do: ref
  end
end

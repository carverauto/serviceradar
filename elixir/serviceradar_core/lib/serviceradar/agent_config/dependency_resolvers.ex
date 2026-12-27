defmodule ServiceRadar.AgentConfig.DependencyResolvers do
  @moduledoc """
  Resolver helpers for agent config dependency catalog entries.

  Resolvers return either a list of agent IDs affected by a resource change or
  `:all_online` when the resource change is intentionally fleet-scoped.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheck
  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperTargets
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  require Logger

  @edge_probe_kinds ~w(http_request http_journey tcp_connect tls_handshake dns_lookup)

  @type agent_selection :: [String.t()] | :all_online
  @type affected_agents :: agent_selection() | {:partition, String.t(), agent_selection()}

  @doc "Resolves a coalesced invalidation scope, falling back to the fleet on uncertainty."
  def invalidation_agents(_type, :all_online), do: :all_online
  def invalidation_agents(:snmp, {:device, uid}), do: SNMPCompiler.affected_agents_for_device(uid)
  def invalidation_agents(_type, {:device, _uid}), do: :all_online
  def invalidation_agents(_type, agents) when is_list(agents), do: agents

  def invalidation_agents(type, %MapSet{} = scope) do
    Enum.reduce_while(scope, [], fn
      {:agent, id}, agents ->
        {:cont, Enum.uniq([id | agents])}

      {:device, uid}, agents ->
        case invalidation_agents(type, {:device, uid}) do
          :all_online -> {:halt, :all_online}
          owners -> {:cont, Enum.uniq(owners ++ agents)}
        end
    end)
  end

  @doc "Resolves mapper consumers of a changed seed or unbound UniFi controller address."
  def mapper_alias_agents(%{partition: partition, alias_value: address})
      when is_binary(partition) and partition != "" do
    actor = SystemActor.system(:mapper_alias_config_invalidation)

    jobs =
      MapperJob
      |> Ash.Query.for_read(:enabled_by_partition, %{partition: partition}, actor: actor)
      |> Ash.Query.load([:seeds, :unifi_controllers])
      |> Ash.read!(actor: actor)

    snmp_jobs = Enum.filter(jobs, &(&1.discovery_mode in [:snmp, :snmp_api]))
    address_key = DeviceLookup.canonical_ip(address) || address

    seed_jobs =
      Enum.filter(jobs, fn job ->
        (job.discovery_mode in [:snmp, :snmp_api] and MapperTargets.dynamic?(job)) or
          Enum.any?(job.seeds, fn %{seed: seed} ->
            (DeviceLookup.canonical_ip(seed) || seed) == address_key
          end)
      end)

    # An alias can make a queried device's address ambiguous. Seeds are pooled
    # across the jobs visible to a compiler invocation.
    seed_assignments =
      for seed_job <- seed_jobs,
          snmp_job <- snmp_jobs,
          seed_job.agent_id == snmp_job.agent_id or
            is_nil(seed_job.agent_id) or is_nil(snmp_job.agent_id),
          do: seed_job.agent_id || snmp_job.agent_id

    controller_assignments =
      for job <- jobs,
          Enum.any?(job.unifi_controllers, fn controller ->
            is_nil(controller.credential_secret_id) and
              URI.parse(controller.base_url).host == address
          end),
          do: job.agent_id

    case Enum.uniq(seed_assignments ++ controller_assignments) do
      [] when seed_jobs == [] or snmp_jobs == [] ->
        []

      assignments ->
        {:partition, partition, if(nil in assignments, do: :all_online, else: assignments)}
    end
  rescue
    _ ->
      Logger.warning("Mapper alias lookup failed, invalidating the affected partition")

      {:partition, partition, :all_online}
  end

  def mapper_alias_agents(_record), do: []

  @doc "Resolves every poller of a changed explicit SNMP target."
  def snmp_target_agents(record) do
    actor = SystemActor.system(:snmp_config_invalidation)

    case Ash.get(SNMPProfile, Map.get(record, :snmp_profile_id), actor: actor) do
      {:ok, %{agent_ids: [_ | _] = agents}} -> agents
      _ -> :all_online
    end
  rescue
    _ -> :all_online
  end

  @doc "Resolves the parent profile's pollers for an OID change."
  def snmp_oid_agents(record) do
    actor = SystemActor.system(:snmp_config_invalidation)

    case Ash.get(SNMPTarget, Map.get(record, :snmp_target_id), actor: actor) do
      {:ok, %SNMPTarget{} = target} -> snmp_target_agents(target)
      _ -> :all_online
    end
  rescue
    _ -> :all_online
  end

  @doc """
  Resolves the target agent for a `ConfigInstance`, or `:all_online` when the
  instance applies to any agent in the partition (`agent_id` is `nil`).
  """
  @spec config_instance_agents(map() | struct()) :: affected_agents()
  def config_instance_agents(record) do
    case record_agent_id(record) do
      [] -> :all_online
      agents -> agents
    end
  end

  @doc "Notify only the agent hosting the endpoint. Central endpoints have no assignment."
  def webhook_agents(%{assignment_id: id}) when is_binary(id) do
    case Ash.get(AddonAssignment, id, actor: SystemActor.system(:webhook_agent_config)) do
      {:ok, assignment} -> record_agent_id(assignment)
      _ -> []
    end
  end

  def webhook_agents(_), do: []

  @doc """
  Resolves a single assigned agent from common `agent_id`/`agent_uid` fields.
  """
  @spec record_agent_id(map() | struct()) :: affected_agents()
  def record_agent_id(record) do
    record
    |> first_present([:agent_id, "agent_id", :agent_uid, "agent_uid"])
    |> wrap_agent_id()
  end

  @doc """
  Resolves an agent by `uid`, used by resources that are themselves agent records.
  """
  @spec record_uid(map() | struct()) :: affected_agents()
  def record_uid(record) do
    record
    |> first_present([:uid, "uid", :id, "id"])
    |> wrap_agent_id()
  end

  @doc """
  Resolves the agents affected by a `DeclarativeCheck` lifecycle change.

  Core-only checks (no edge probe nodes) return `[]` so posture checks do not
  trigger agent config pushes. Checks with edge probes return the unique
  explicit `agent_id` values when every edge probe names an agent, or
  `:all_online` when any edge probe leaves `agent_id` unset.
  """
  @spec declarative_check_agents(map() | struct()) :: affected_agents()
  def declarative_check_agents(record) when is_map(record) do
    nodes = get_value(record, :nodes) || get_value(record, "nodes") || []

    edge_probes =
      nodes
      |> List.wrap()
      |> Enum.filter(&edge_probe_node?/1)

    case edge_probes do
      [] ->
        []

      probes ->
        probes
        |> Enum.reduce_while([], fn node, acc ->
          case edge_probe_agent_id(node) do
            nil -> {:halt, :all_online}
            agent_id -> {:cont, [agent_id | acc]}
          end
        end)
        |> case do
          :all_online -> :all_online
          agent_ids -> agent_ids |> Enum.uniq() |> Enum.sort()
        end
    end
  end

  def declarative_check_agents(_record), do: []

  @doc """
  Resolves the agents affected by a `DeclarativeCheckCredentialBinding` change
  by looking up its parent `DeclarativeCheck`.
  """
  @spec declarative_check_binding_agents(map() | struct()) :: affected_agents()
  def declarative_check_binding_agents(record) when is_map(record) do
    case first_present(record, [:check_id, "check_id"]) do
      nil ->
        :all_online

      check_id ->
        actor = SystemActor.system(:declarative_check_config_invalidation)

        case DeclarativeCheck.get_by_id(check_id, actor: actor) do
          {:ok, check} -> declarative_check_agents(check)
          _ -> :all_online
        end
    end
  rescue
    _ -> :all_online
  end

  def declarative_check_binding_agents(_record), do: :all_online

  @doc """
  Marks the change as applying to all currently online agents.
  """
  @spec all_online(map() | struct()) :: :all_online
  def all_online(_record), do: :all_online

  defp edge_probe_node?(node) when is_map(node) do
    kind = node["kind"] || node[:kind] || node["type"] || node[:type]
    to_string(kind) in @edge_probe_kinds
  end

  defp edge_probe_node?(_), do: false

  defp edge_probe_agent_id(node) when is_map(node) do
    config = node["config"] || node[:config] || %{}

    case config["agent_id"] || config[:agent_id] do
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  defp first_present(record, keys) do
    Enum.find_value(keys, fn key ->
      case get_value(record, key) do
        value when is_binary(value) and value != "" -> value
        _ -> nil
      end
    end)
  end

  defp get_value(record, key) when is_atom(key) do
    Map.get(record, key) || safe_struct_value(record, key)
  end

  defp get_value(record, key) when is_binary(key), do: Map.get(record, key)

  defp safe_struct_value(record, key) when is_struct(record) do
    Map.get(record, key)
  end

  defp safe_struct_value(_record, _key), do: nil

  defp wrap_agent_id(agent_id) when is_binary(agent_id) and agent_id != "", do: [agent_id]
  defp wrap_agent_id(_agent_id), do: []
end

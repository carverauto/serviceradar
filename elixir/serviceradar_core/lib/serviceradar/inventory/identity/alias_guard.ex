defmodule ServiceRadar.Inventory.Identity.AliasGuard do
  @moduledoc """
  Strong-identity guards for IP-alias driven merges.

  A confirmed IP alias may corroborate identity but must never override
  it: the agent check-in path never merges on alias evidence, and an alias
  held by an identified device is invalidated (marked stale).
  """

  alias Ash.Notifier.Notification
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.AliasPolicy
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.DecisionLog
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.InterfaceMacs
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.Identity.Resolver

  require Ash.Query
  require Logger

  # Marks an IP alias row expire_superseded_ip_aliases/4 staled, the one stale row a
  # later sighting of its own device revives (revive_superseded_ip_alias/2).
  @superseded_key "stale_reason"
  @superseded_value "superseded"

  @doc """
  Handles the confirmed IP aliases other devices hold of the address a resolved device was just
  seen at. An alias never merges: an address is evidence, not identity, and DHCP hands the same
  address to other devices.

  When an alias holder owns identifiers of its own, it is a different identified device that
  once held the address, so its alias is invalidated (marked stale) and the decision is
  recorded. An address-only holder is left alone. Alias rows are per device, so the resolved
  device's own row is never a holder, and every other holder is handled.
  """
  def maybe_merge_ip_alias_device(device_id, ids, actor) do
    ip = Ids.ids_get_string(ids, :ip)
    partition = Ids.ids_get_partition(ids)

    with true <- AliasPolicy.valid_alias_ip?(ip),
         true <- Ids.present_id?(ip),
         {:ok, alias_device_ids} <-
           Resolver.lookup_alias_device_ids(ip, partition, actor, except: device_id) do
      # Merging here used to require distinct agents or disjoint MACs to veto it, so a holder
      # identified by something else (a source-authoritative id with no MAC reported) counted
      # as "not distinct" and was folded into whichever device leased its old address.
      for alias_device_id <- alias_device_ids,
          not Ids.service_device_id?(alias_device_id),
          identified?(alias_device_id, actor) do
        invalidate_ip_alias(ip, partition, alias_device_id, device_id, actor)
      end
    end

    :ok
  end

  @doc """
  Whether two devices hold distinct STRONG identity — different agents, or
  different MACs. A shared bare IP must never merge across such a conflict.

  Distinct MACs are the network-agnostic signal that a recycling IP (a churned
  pod address, a reused DHCP lease) has rebound to different hardware — no IP
  range list or per-deployment config required.
  """
  @spec distinct_strong_identity_conflict?(String.t(), String.t(), term()) :: boolean()
  def distinct_strong_identity_conflict?(device_a, device_b, actor) do
    distinct_agent_identity_conflict?(device_a, device_b, actor) or
      distinct_mac_conflict?(device_a, device_b, actor)
  end

  @doc """
  Whether two devices hold registered MAC identities that are entirely
  disjoint — the network-agnostic signal that they are different hardware.
  False when either side has no registered MAC (unknown is not distinct).
  """
  @spec distinct_mac_conflict?(String.t(), String.t(), term()) :: boolean()
  def distinct_mac_conflict?(device_a, device_b, actor) do
    macs_a = device_macs(device_a, actor)
    macs_b = device_macs(device_b, actor)

    macs_a != [] and macs_b != [] and
      MapSet.disjoint?(MapSet.new(macs_a), MapSet.new(macs_b)) and
      not Mac.any_hardware_mac_siblings?(macs_a, macs_b) and
      not same_chassis?(device_a, device_b, macs_a, macs_b, actor)
  end

  @doc """
  Whether two devices each own at least one identifier and nothing corroborates that they are
  one chassis. When they do, a shared IP address is the only thing linking them, and DHCP hands
  addresses to other devices, so the address is never evidence that they are one device: an
  address-driven merge must not proceed.

  Wider than `distinct_mac_conflict?/3`, which vetoes only when BOTH sides hold MACs. A device
  identified by an agent or source-authoritative id and a device identified only by its MAC are
  just as distinct, and "unknown is not distinct" is exactly how a recycled address merged them.
  The own-interface claim (`same_chassis?/5`) still lifts the veto, as it does there.
  """
  @spec distinct_identified_devices?(String.t(), String.t(), term()) :: boolean()
  def distinct_identified_devices?(device_a, device_b, actor) do
    identified?(device_a, actor) and identified?(device_b, actor) and
      not same_chassis?(
        device_a,
        device_b,
        device_macs(device_a, actor),
        device_macs(device_b, actor),
        actor
      )
  end

  defp identified?(device_id, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    DeviceIdentifier
    |> Ash.Query.filter(device_id == ^device_id)
    |> Ash.Query.limit(1)
    |> Ash.read(query_opts)
    |> log_identifier_read_error(device_id)
    |> identified_read_result?()
  rescue
    e ->
      Logger.warning("Failed to load identifiers for #{device_id}: #{inspect(e)}")
      # Fail closed: an unreadable device is treated as identified, so the veto holds and no
      # address-driven merge happens on missing evidence.
      true
  end

  # Pure decision table for the identifier read, public for tests.
  @doc false
  @spec identified_read_result?(term()) :: boolean()
  def identified_read_result?({:ok, [_ | _]}), do: true
  def identified_read_result?({:ok, []}), do: false
  # Any error fails closed, treating the device as identified so the veto holds and nothing
  # merges on missing evidence.
  def identified_read_result?(_error), do: true

  defp log_identifier_read_error({:ok, _} = result, _device_id), do: result

  defp log_identifier_read_error(error, device_id) do
    Logger.warning("Failed to load identifiers for #{device_id}: #{inspect(error)}")
    error
  end

  # Whether both devices' own-interface tables claim the MAC anchoring the other
  # device. Reciprocal evidence is required because either reporting device can
  # supply an untrusted one-sided claim.
  #
  # This NARROWS a veto; it is not a merge rule. The merge it unblocks still
  # requires its own evidence: a confirmed IP alias. Without that alias nothing
  # here causes a merge, which is why an own-interface claim alone can never
  # collapse two devices.
  #
  # The veto exists because disjoint MACs are the network-agnostic tell that a
  # recycled IP has rebound to different hardware. Reciprocal own-interface
  # claims are direct evidence that the addresses belong to one chassis.
  #
  # Cost is two indexed lookups on device_identifiers, which holds a few rows per
  # device. It deliberately does NOT read platform.discovered_interfaces, which
  # is a high-cardinality state table and is unsuitable for this hot guard.
  defp same_chassis?(device_a, device_b, macs_a, macs_b, actor) do
    claims?(device_a, macs_b, actor) and claims?(device_b, macs_a, actor)
  end

  defp claims?(device_id, other_macs, actor) do
    with true <- other_macs != [],
         {:ok, partition} <- device_partition(device_id, actor) do
      not MapSet.disjoint?(
        InterfaceMacs.registered_values(device_id, partition, actor),
        MapSet.new(other_macs)
      )
    else
      _ -> false
    end
  end

  defp device_partition(device_id, actor) do
    case Device.get_by_uid(device_id, false, actor: actor) do
      {:ok, %{partition: partition}} -> {:ok, normalize_partition(partition)}
      _ -> :error
    end
  end

  defp normalize_partition(partition) when partition in [nil, ""], do: "default"
  defp normalize_partition(partition), do: partition

  defp device_macs(device_id, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    DeviceIdentifier
    |> Ash.Query.filter(device_id == ^device_id and identifier_type == :mac)
    |> Ash.read(query_opts)
    |> case do
      {:ok, identifiers} -> identifiers |> Enum.map(& &1.identifier_value) |> Enum.uniq()
      _ -> []
    end
  rescue
    e ->
      Logger.warning("Failed to load MAC identities for #{device_id}: #{inspect(e)}")
      []
  end

  @doc """
  Check whether two devices hold distinct agent identities.

  True when both devices are bound to agents (via `agent_id` identifier rows
  or the device's `agent_id` attribute) and those agent sets are disjoint.
  Such devices must never be merged by weak or medium evidence.
  """
  @spec distinct_agent_identity_conflict?(String.t(), String.t(), term()) :: boolean()
  @spec distinct_agent_identity_conflict?(String.t(), String.t(), term(), map()) :: boolean()
  def distinct_agent_identity_conflict?(device_a, device_b, actor, simulated \\ %{}) do
    agents_a = device_agent_identities(device_a, actor) ++ Map.get(simulated, device_a, [])
    agents_b = device_agent_identities(device_b, actor) ++ Map.get(simulated, device_b, [])

    agents_a != [] and agents_b != [] and
      MapSet.disjoint?(MapSet.new(agents_a), MapSet.new(agents_b))
  end

  defp device_agent_identities(device_id, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    identifier_agents =
      DeviceIdentifier
      |> Ash.Query.filter(device_id == ^device_id and identifier_type == :agent_id)
      |> Ash.read(query_opts)
      |> case do
        {:ok, identifiers} -> Enum.map(identifiers, & &1.identifier_value)
        _ -> []
      end

    attribute_agent =
      case Device.get_by_uid(device_id, true, actor: actor) do
        {:ok, %Device{agent_id: agent_id}} when is_binary(agent_id) ->
          case String.trim(agent_id) do
            "" -> []
            trimmed -> [trimmed]
          end

        _ ->
          []
      end

    Enum.uniq(identifier_agents ++ attribute_agent)
  rescue
    e ->
      Logger.warning("Failed to load agent identities for #{device_id}: #{inspect(e)}")
      []
  end

  @doc """
  Invalidate (mark stale) IP alias states that conflict with strong identity.

  Used when an alias-driven merge is blocked because the alias points at a
  device bound to a different agent; staling the alias removes it from
  resolution so it stops feeding merge attempts.
  """
  @spec invalidate_ip_alias(String.t(), String.t() | nil, String.t(), String.t(), term()) :: :ok
  def invalidate_ip_alias(ip, partition, alias_device_id, device_id, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    query =
      DeviceAliasState
      |> Ash.Query.filter(
        alias_type == :ip and alias_value == ^ip and device_id == ^alias_device_id and
          state in [:detected, :confirmed, :updated]
      )
      |> Resolver.maybe_filter_alias_partition(partition)

    case Ash.read(query, query_opts) do
      {:ok, alias_states} when alias_states != [] ->
        Enum.each(alias_states, fn alias_state ->
          alias_state
          |> Ash.Changeset.for_update(:mark_stale, %{})
          |> Ash.update(query_opts)
          |> case do
            {:ok, _} -> :ok
            {:error, error} -> Logger.warning("Failed to stale alias: #{inspect(error)}")
          end
        end)

        # The alias owner just lost an identity value, so its composition changed
        # and the fence has to move. Once here rather than inside the Enum.each
        # above: several alias rows for one IP are one transition, not N.
        #
        # alias_device_id, not device_id -- the read filters
        # `device_id == ^alias_device_id`, so the rows staled above all belong to
        # the alias owner. device_id is only the conflicting party, named in the
        # log line and otherwise untouched.
        bump_alias_owner_revision(alias_device_id, query_opts)

        Logger.warning(
          "Invalidated IP alias #{ip} on #{alias_device_id}: conflicts with agent identity " <>
            "of #{device_id}"
        )

        :telemetry.execute(
          [:serviceradar, :identity_reconciler, :alias, :invalidated],
          %{count: length(alias_states)},
          %{alias_ip: ip, alias_device_id: alias_device_id, device_id: device_id}
        )

        DecisionLog.record(
          :alias_invalidated,
          "ip_alias_conflicts_with_identity",
          [alias_device_id, device_id],
          subject: ip,
          source: "alias_guard",
          evidence: %{
            "alias_ip" => ip,
            "partition" => partition,
            "alias_device_id" => alias_device_id,
            "device_id" => device_id,
            "staled_alias_count" => length(alias_states)
          }
        )

      _ ->
        :ok
    end

    :ok
  rescue
    e ->
      Logger.warning("Failed to invalidate conflicting alias #{ip}: #{inspect(e)}")
      :ok
  end

  @doc """
  Revive `alias_state` when it is an IP alias row `expire_superseded_ip_aliases/4` staled
  and its own device has just been sighted at the address again: the address came back to
  it. The revival does not expire the other holder's row; the live holder is then the one
  sighted last. Any other row, including one `invalidate_ip_alias/5` staled, is returned
  unchanged. Returns the notifications for the caller to send after its commit.
  """
  @spec revive_superseded_ip_alias(DeviceAliasState.t(), term()) ::
          {:ok, DeviceAliasState.t(), [Notification.t()]} | {:error, term()}
  def revive_superseded_ip_alias(
        %DeviceAliasState{
          alias_type: :ip,
          state: :stale,
          metadata: %{@superseded_key => @superseded_value} = metadata
        } =
          alias_state,
        actor
      ) do
    query_opts = if actor, do: [actor: actor], else: []

    alias_state
    |> Ash.Changeset.for_update(:reactivate, %{metadata: Map.delete(metadata, @superseded_key)})
    |> Ash.update(Keyword.put(query_opts, :return_notifications?, true))
  end

  def revive_superseded_ip_alias(alias_state, _actor), do: {:ok, alias_state, []}

  @doc """
  Expire every other device's live IP alias of `ip` once `holder_device_id` holds a
  confirmed alias of it: an address has one live holder per partition. Staled in the
  caller's transaction, with the same revision bump as `invalidate_ip_alias/5`, so a
  recycled address stops being attributed to the device that held it before. Returns the
  notifications of the staled rows for the caller to send after its commit.
  """
  @spec expire_superseded_ip_aliases(String.t(), String.t() | nil, String.t(), term()) ::
          {:ok, [Notification.t()]} | {:error, term()}
  def expire_superseded_ip_aliases(ip, partition, holder_device_id, actor) do
    query_opts = if actor, do: [actor: actor], else: []

    query =
      DeviceAliasState
      |> Ash.Query.filter(
        alias_type == :ip and alias_value == ^ip and device_id != ^holder_device_id and
          state in [:detected, :confirmed, :updated]
      )
      |> Resolver.maybe_filter_alias_partition(partition)

    with {:ok, alias_states} <- Ash.read(query, query_opts),
         {:ok, notifications} <- stale_all(alias_states, query_opts) do
      bumped =
        alias_states
        |> Enum.map(& &1.device_id)
        |> Enum.uniq()
        |> Enum.flat_map(&bump_revision_in_transaction(&1, query_opts))

      {:ok, notifications ++ bumped}
    end
  end

  # bump_alias_owner_revision/2 for a caller holding a transaction: the bump's notifications
  # are returned for it to send after the commit.
  defp bump_revision_in_transaction(device_id, query_opts) do
    actor = Keyword.get(query_opts, :actor) || SystemActor.system(:alias_guard)

    with {:ok, %Device{} = device} <- Device.get_by_uid(device_id, false, actor: actor),
         {:ok, _device, notifications} <-
           Device.bump_identity_revision(device, actor: actor, return_notifications?: true) do
      notifications
    else
      _ -> []
    end
  end

  defp stale_all(alias_states, query_opts) do
    Enum.reduce_while(alias_states, {:ok, []}, fn alias_state, {:ok, acc} ->
      metadata = Map.put(alias_state.metadata || %{}, @superseded_key, @superseded_value)

      alias_state
      |> Ash.Changeset.for_update(:mark_stale, %{metadata: metadata})
      |> Ash.update(Keyword.put(query_opts, :return_notifications?, true))
      |> case do
        {:ok, _staled, notifications} -> {:cont, {:ok, notifications ++ acc}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # Best-effort, matching the rest of this function: a failed bump must not stop
  # an alias from being invalidated, since leaving a conflicting alias in
  # resolution is the worse outcome.
  #
  # A tombstoned alias owner is skipped deliberately rather than chased through
  # an include_deleted read: :soft_delete already carries a bump, so its fence has
  # moved and there is nothing here to correct.
  defp bump_alias_owner_revision(alias_device_id, query_opts) do
    actor = Keyword.get(query_opts, :actor) || SystemActor.system(:alias_guard)

    case Device.get_by_uid(alias_device_id, false, actor: actor) do
      {:ok, %Device{} = device} ->
        case Device.bump_identity_revision(device, actor: actor) do
          {:ok, _} ->
            :ok

          {:error, error} ->
            Logger.warning(
              "Failed to bump identity revision for alias owner #{alias_device_id}: " <>
                inspect(error)
            )

            :ok
        end

      _ ->
        :ok
    end
  end
end

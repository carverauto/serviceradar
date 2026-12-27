defmodule ServiceRadar.Automation.Ansible.AwxMembershipReconciler do
  @moduledoc """
  Materializes durable AWX host memberships from device-discovery aggregates.

  Membership identity comes only from the AWX source tuple embedded in the
  discovery record. Host names and addresses are retained as evidence, but are
  never used to select a device or merge memberships. Legacy AWX envelopes that
  do not advertise the generation/fingerprint/completeness contract remain
  valid device discoveries, but cannot create execution identities.
  """

  alias Ash.Page.Keyset
  alias ServiceRadar.Automation.Ansible.AwxHostMembership
  alias ServiceRadar.Automation.Ansible.AwxInventoryObservationFence
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo

  require Ash.Expr
  require Ash.Query

  @schema "serviceradar.device_discovery.v1"
  @source "awx"
  @max_aggregates 64
  @max_hosts_per_aggregate 50_000

  # Page size for the streamed device-evidence read. Bounded deliberately: the
  # stream opts out of Ash's max_page_size clamp, so nothing else limits how much
  # a single query would pull for a large controller.
  @awx_evidence_batch_size 250
  @max_existing_memberships 100_000
  @max_generation 9_223_372_036_854_775_807
  @max_host_name_bytes 255
  @max_ansible_host_bytes 1_024
  @fingerprint_regex ~r/\Asha256:[0-9a-f]{64}\z/
  @contract_keys ["source_generation", "source_fingerprint", "complete"]
  @authority_fields [
    :controller_id,
    :inventory_id,
    :awx_host_id,
    :canonical_device_uid,
    :host_name,
    :ansible_host,
    :enabled,
    :current,
    :expired_at,
    :link_disposition,
    :link_evidence,
    :quarantine_reason,
    :quarantined_at,
    :source_fingerprint
  ]

  @type source_tuple :: {String.t(), pos_integer(), pos_integer()}

  @doc """
  Reconciles every explicitly versioned AWX aggregate in a plugin payload.

  The caller must invoke this only after the corresponding device inventory
  sync succeeds. All membership changes for one aggregate run in a transaction;
  an older generation or a same-generation fingerprint conflict aborts it.
  """
  @spec reconcile(map() | list(), keyword()) :: :ok | {:error, term()}
  def reconcile(payload, opts) do
    actor = Keyword.fetch!(opts, :actor)
    dependencies = dependencies(opts)

    with {:ok, aggregates} <- parse(payload) do
      reconcile_aggregates(
        aggregates,
        actor,
        dependencies,
        Keyword.get(opts, :return_notifications?, false)
      )
    end
  rescue
    error -> {:error, error}
  end

  @doc false
  def notify_committed(notifications, opts \\ []) do
    dispatch_notifications(notifications, dependencies(opts))
  end

  @doc "Rejects already superseded observations before device inventory writes."
  def preflight(payload, opts \\ []) do
    check = Keyword.get(opts, :check_observation, &AwxInventoryObservationFence.check/1)

    with {:ok, aggregates} <- parse(payload) do
      Enum.reduce_while(aggregates, :ok, fn aggregate, :ok ->
        case check.(aggregate) do
          {:ok, disposition} when disposition in [:initial, :advance, :replay] -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  @doc false
  @spec parse(map() | list()) :: {:ok, [map()]} | {:error, term()}
  def parse(payload) do
    envelopes = discovery_envelopes(payload)

    if length(envelopes) > @max_aggregates do
      {:error, {:too_many_awx_aggregates, length(envelopes), @max_aggregates}}
    else
      envelopes
      |> Enum.reduce_while({:ok, []}, fn envelope, {:ok, aggregates} ->
        case parse_envelope(envelope) do
          :legacy -> {:cont, {:ok, aggregates}}
          {:ok, aggregate} -> {:cont, {:ok, [aggregate | aggregates]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, aggregates} -> validate_unique_controllers(Enum.reverse(aggregates))
        error -> error
      end
    end
  end

  @doc false
  @spec device_evidence_index([map() | struct()]) :: %{optional(source_tuple()) => [String.t()]}
  def device_evidence_index(devices) when is_list(devices) do
    devices
    |> Enum.reduce(%{}, fn device, index ->
      uid = field(device, :uid)
      metadata = field(device, :metadata)

      if is_binary(uid) and is_map(metadata) do
        metadata
        |> awx_membership_entries()
        |> Enum.reduce(index, fn awx, inner ->
          with {:ok, controller_id} <- canonical_uuid(value(awx, "controller_id")),
               {:ok, inventory_id} <- positive_integer(value(awx, "inventory_id")),
               {:ok, awx_host_id} <- positive_integer(value(awx, "host_id")) do
            Map.update(inner, {controller_id, inventory_id, awx_host_id}, [uid], &[uid | &1])
          else
            _ -> inner
          end
        end)
      else
        index
      end
    end)
    |> Map.new(fn {tuple, uids} -> {tuple, uids |> Enum.uniq() |> Enum.sort()} end)
  end

  defp awx_membership_entries(metadata) do
    primary =
      case value(metadata, "awx") do
        awx when is_map(awx) -> [awx]
        _ -> []
      end

    additional =
      case value(metadata, "awx_memberships") do
        memberships when is_map(memberships) ->
          memberships |> Map.values() |> Enum.filter(&is_map/1)

        _ ->
          []
      end

    primary ++ additional
  end

  @doc """
  Returns the devices that currently carry one AWX source tuple, sorted, from
  the same device-evidence query and index reconciliation uses. Releasing a
  quarantined membership evaluates its tuple with this so release and the next
  synchronization cannot disagree about the match.
  """
  @spec current_matches(source_tuple(), term()) :: {:ok, [String.t()]} | {:error, term()}
  def current_matches({controller_id, _inventory_id, _awx_host_id} = tuple, actor) do
    with {:ok, index} <- resolve_links(%{controller_id: controller_id}, actor) do
      {:ok, Map.get(index, tuple, [])}
    end
  end

  defp dependencies(opts) do
    %{
      transaction: Keyword.get(opts, :transaction, &default_transaction/1),
      lock_observation:
        Keyword.get(opts, :lock_observation, &AwxInventoryObservationFence.lock_and_check/1),
      advance_observation:
        Keyword.get(opts, :advance_observation, &AwxInventoryObservationFence.advance/1),
      load_existing: Keyword.get(opts, :load_existing, &load_existing/2),
      resolve_links: Keyword.get(opts, :resolve_links, &resolve_links/2),
      upsert: Keyword.get(opts, :upsert, &upsert_membership/2),
      expire: Keyword.get(opts, :expire, &expire_membership/3),
      notify: Keyword.get(opts, :notify, &Ash.Notifier.notify/1)
    }
  end

  defp reconcile_aggregates(aggregates, actor, dependencies, return_notifications?) do
    aggregates
    |> Enum.reduce_while({:ok, []}, fn aggregate, {:ok, accumulated} ->
      case dependencies.transaction.(fn ->
             reconcile_aggregate(aggregate, actor, dependencies)
           end) do
        {:ok, notifications} when is_list(notifications) ->
          collect_or_dispatch(notifications, accumulated, dependencies, return_notifications?)

        {:ok, {:ok, notifications}} when is_list(notifications) ->
          collect_or_dispatch(notifications, accumulated, dependencies, return_notifications?)

        :ok ->
          {:cont, {:ok, accumulated}}

        {:ok, :ok} ->
          {:cont, {:ok, accumulated}}

        {:error, reason} ->
          {:halt, {:error, reason}}

        other ->
          {:halt, {:error, {:invalid_membership_transaction_result, other}}}
      end
    end)
    |> case do
      {:ok, batches} when return_notifications? ->
        {:ok, batches |> Enum.reverse() |> List.flatten()}

      {:ok, _batches} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp reconcile_aggregate(aggregate, actor, dependencies) do
    with {:ok, observation} <- dependencies.lock_observation.(aggregate),
         {:ok, existing} <- dependencies.load_existing.(aggregate.controller_id, actor),
         :ok <- validate_existing_bound(existing),
         :ok <- validate_generation(aggregate, existing),
         :ok <- validate_same_generation_source_state(aggregate, existing),
         :ok <- validate_observation_bootstrap(observation, aggregate, existing),
         {:ok, evidence_index} <- dependencies.resolve_links.(aggregate, actor),
         aggregate = Map.put(aggregate, :replayed?, observation == :replay),
         {:ok, upsert_notifications} <-
           upsert_memberships(aggregate, existing, evidence_index, actor, dependencies),
         {:ok, expire_notifications} <-
           maybe_expire_absent(aggregate, existing, actor, dependencies),
         :ok <- dependencies.advance_observation.(aggregate) do
      {:ok, upsert_notifications ++ expire_notifications}
    end
  end

  defp validate_observation_bootstrap(:initial, aggregate, existing) do
    if Enum.any?(existing, &(field(&1, :source_generation) == aggregate.source_generation)) do
      # Legacy memberships cannot reconstruct whether their source was complete.
      # Require a newer observation before establishing the independent fence.
      {:error, :awx_inventory_observation_bootstrap_requires_newer_generation}
    else
      :ok
    end
  end

  defp validate_observation_bootstrap(_observation, _aggregate, _existing), do: :ok

  defp validate_existing_bound(existing) when length(existing) <= @max_existing_memberships,
    do: :ok

  defp validate_existing_bound(existing) do
    {:error, {:too_many_existing_awx_memberships, length(existing), @max_existing_memberships}}
  end

  defp validate_generation(aggregate, existing) do
    max_existing_generation =
      existing
      |> Enum.map(&field(&1, :source_generation))
      |> Enum.filter(&is_integer/1)
      |> Enum.max(fn -> 0 end)

    cond do
      aggregate.source_generation < max_existing_generation ->
        {:error,
         {:stale_awx_membership_generation, aggregate.controller_id, aggregate.source_generation,
          max_existing_generation}}

      aggregate.source_generation == max_existing_generation and
          Enum.any?(existing, fn membership ->
            field(membership, :source_generation) == aggregate.source_generation and
                field(membership, :source_fingerprint) != aggregate.source_fingerprint
          end) ->
        {:error,
         {:conflicting_awx_membership_fingerprint, aggregate.controller_id,
          aggregate.source_generation}}

      true ->
        :ok
    end
  end

  defp validate_same_generation_source_state(aggregate, existing) do
    incoming_by_tuple =
      Map.new(aggregate.hosts, &{host_tuple(aggregate.controller_id, &1), &1})

    Enum.reduce_while(existing, :ok, fn membership, :ok ->
      host = Map.get(incoming_by_tuple, membership_tuple(membership))

      if field(membership, :source_generation) == aggregate.source_generation and
           not is_nil(host) and
           (field(membership, :current) != true or
              not is_nil(field(membership, :expired_at)) or
              field(membership, :host_name) != host.host_name or
              field(membership, :ansible_host) != host.ansible_host or
              field(membership, :enabled) != host.enabled) do
        {:halt,
         {:error,
          {:conflicting_same_generation_awx_membership_state, membership_tuple(membership)}}}
      else
        {:cont, :ok}
      end
    end)
  end

  defp upsert_memberships(aggregate, existing, evidence_index, actor, dependencies) do
    existing_by_tuple = Map.new(existing, &{membership_tuple(&1), &1})

    aggregate.hosts
    |> Enum.reduce_while({:ok, []}, fn host, {:ok, notification_batches} ->
      tuple = host_tuple(aggregate.controller_id, host)
      existing_membership = Map.get(existing_by_tuple, tuple)
      matching_device_uids = Map.get(evidence_index, tuple, [])

      link =
        existing_membership
        |> link_attributes(matching_device_uids, tuple)
        |> record_quarantine(existing_membership, aggregate.observed_at)

      attrs = %{
        controller_id: aggregate.controller_id,
        inventory_id: host.inventory_id,
        awx_host_id: host.awx_host_id,
        canonical_device_uid: link.canonical_device_uid,
        source_generation: aggregate.source_generation,
        host_name: host.host_name,
        ansible_host: host.ansible_host,
        enabled: host.enabled,
        current: true,
        last_seen_at: aggregate.observed_at,
        expired_at: nil,
        link_disposition: link.disposition,
        link_evidence: link.evidence,
        quarantine_reason: link.quarantine_reason,
        quarantined_at: link.quarantined_at,
        source_fingerprint: aggregate.source_fingerprint,
        metadata: host.metadata
      }

      unchanged? = unchanged_authority?(existing_membership, attrs)

      attrs =
        if unchanged?,
          do: Map.put(attrs, :source_generation, field(existing_membership, :source_generation)),
          else: attrs

      result =
        if aggregate.replayed? and not unchanged? do
          {:error, :same_observation_authority_changed}
        else
          dependencies.upsert.(attrs, actor)
        end

      case write_notifications(result) do
        {:ok, notifications} ->
          {:cont, {:ok, [notifications | notification_batches]}}

        {:error, reason} ->
          {:halt, {:error, {:awx_membership_upsert_failed, tuple, reason}}}

        {:invalid, other} ->
          {:halt, {:error, {:invalid_membership_upsert_result, tuple, other}}}
      end
    end)
    |> flatten_notification_batches()
  end

  defp unchanged_authority?(nil, _attrs), do: false

  defp unchanged_authority?(existing, attrs) do
    Enum.all?(@authority_fields, &(field(existing, &1) == Map.fetch!(attrs, &1)))
  end

  defp maybe_expire_absent(%{complete: false}, _existing, _actor, _dependencies), do: {:ok, []}

  defp maybe_expire_absent(aggregate, existing, actor, dependencies) do
    seen = MapSet.new(aggregate.hosts, &host_tuple(aggregate.controller_id, &1))

    existing
    |> Enum.filter(&(field(&1, :current) == true))
    |> Enum.reject(&MapSet.member?(seen, membership_tuple(&1)))
    |> Enum.reduce_while({:ok, []}, fn membership, {:ok, notification_batches} ->
      tuple = membership_tuple(membership)

      attrs = %{
        source_generation: aggregate.source_generation,
        expired_at: aggregate.observed_at,
        source_fingerprint: aggregate.source_fingerprint,
        metadata: expiration_metadata(aggregate, membership)
      }

      result =
        if aggregate.replayed?,
          do: {:error, :same_observation_authority_changed},
          else: dependencies.expire.(membership, attrs, actor)

      case write_notifications(result) do
        {:ok, notifications} ->
          {:cont, {:ok, [notifications | notification_batches]}}

        {:error, reason} ->
          {:halt, {:error, {:awx_membership_expire_failed, tuple, reason}}}

        {:invalid, other} ->
          {:halt, {:error, {:invalid_membership_expire_result, tuple, other}}}
      end
    end)
    |> flatten_notification_batches()
  end

  defp flatten_notification_batches({:ok, batches}) do
    {:ok, batches |> Enum.reverse() |> List.flatten()}
  end

  defp flatten_notification_batches({:error, _reason} = error), do: error

  defp write_notifications({:ok, _record, %{notifications: notifications}})
       when is_list(notifications),
       do: {:ok, notifications}

  defp write_notifications({:ok, _record, notifications}) when is_list(notifications),
    do: {:ok, notifications}

  defp write_notifications({:ok, _record}), do: {:ok, []}
  defp write_notifications(:ok), do: {:ok, []}
  defp write_notifications({:error, reason}), do: {:error, reason}
  defp write_notifications(other), do: {:invalid, other}

  defp dispatch_notifications([], _dependencies), do: :ok

  defp dispatch_notifications(notifications, dependencies) do
    case dependencies.notify.(notifications) do
      [] ->
        :ok

      remaining when is_list(remaining) ->
        {:error, {:awx_membership_notifications_not_dispatched, length(remaining)}}

      other ->
        {:error, {:invalid_membership_notification_dispatch_result, other}}
    end
  end

  defp collect_or_dispatch(notifications, accumulated, _dependencies, true),
    do: {:cont, {:ok, [notifications | accumulated]}}

  defp collect_or_dispatch(notifications, accumulated, dependencies, false) do
    case dispatch_notifications(notifications, dependencies) do
      :ok -> {:cont, {:ok, accumulated}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  defp expiration_metadata(aggregate, membership) do
    membership
    |> field(:metadata)
    |> normalize_map()
    |> Map.merge(%{
      "expired_by_complete_aggregate" => true,
      "expired_collection_id" => aggregate.collection_id
    })
  end

  # Each quarantine names the rule that fired. A row that is already quarantined
  # stays quarantined (`:sticky`) and keeps the reason and time it entered with;
  # only a human release (`AwxMembershipQuarantineRelease`) leaves the state.
  defp link_attributes(existing, [canonical_device_uid], tuple) do
    cond do
      quarantined?(existing) ->
        quarantined_link(existing, tuple, [canonical_device_uid], :sticky)

      approved?(existing) and field(existing, :canonical_device_uid) != canonical_device_uid ->
        quarantined_link(existing, tuple, [canonical_device_uid], :approved_device_changed)

      approved?(existing) and field(existing, :current) != true ->
        quarantined_link(
          existing,
          tuple,
          [canonical_device_uid],
          :approved_membership_not_current
        )

      approved?(existing) ->
        %{
          canonical_device_uid: canonical_device_uid,
          disposition: :approved,
          evidence:
            merge_link_evidence(existing, source_tuple_evidence(tuple, [canonical_device_uid]))
        }

      true ->
        %{
          canonical_device_uid: canonical_device_uid,
          disposition: :proposed,
          evidence: source_tuple_evidence(tuple, [canonical_device_uid])
        }
    end
  end

  defp link_attributes(existing, matching_device_uids, tuple) do
    cond do
      quarantined?(existing) ->
        quarantined_link(existing, tuple, matching_device_uids, :sticky)

      length(matching_device_uids) > 1 ->
        quarantined_link(existing, tuple, matching_device_uids, :ambiguous_device_match)

      approved?(existing) ->
        quarantined_link(existing, tuple, matching_device_uids, :approved_link_lost_match)

      true ->
        %{
          canonical_device_uid: nil,
          disposition: :unlinked,
          evidence: source_tuple_evidence(tuple, matching_device_uids)
        }
    end
  end

  defp quarantined?(existing),
    do: not is_nil(existing) and field(existing, :link_disposition) == :quarantined

  defp approved?(existing),
    do: not is_nil(existing) and field(existing, :link_disposition) == :approved

  defp quarantined_link(existing, tuple, matching_device_uids, reason) do
    %{
      canonical_device_uid: nil,
      disposition: :quarantined,
      quarantine_reason: reason,
      evidence: merge_link_evidence(existing, source_tuple_evidence(tuple, matching_device_uids))
    }
  end

  defp record_quarantine(%{quarantine_reason: :sticky} = link, existing, _observed_at) do
    Map.merge(link, %{
      quarantine_reason: field(existing, :quarantine_reason),
      quarantined_at: field(existing, :quarantined_at)
    })
  end

  defp record_quarantine(%{quarantine_reason: _reason} = link, _existing, observed_at),
    do: Map.put(link, :quarantined_at, observed_at)

  defp record_quarantine(link, _existing, _observed_at),
    do: Map.merge(link, %{quarantine_reason: nil, quarantined_at: nil})

  defp merge_link_evidence(existing, source_evidence) do
    existing
    |> field(:link_evidence)
    |> normalize_map()
    |> Map.merge(source_evidence)
  end

  @doc """
  The link evidence for one AWX source tuple and the devices that match it: the
  exact six-key shape that membership approval accepts.
  """
  @spec source_tuple_evidence(source_tuple(), [String.t()]) :: map()
  def source_tuple_evidence({controller_id, inventory_id, awx_host_id}, device_uids) do
    %{
      "kind" => "stored_awx_source_tuple",
      "controller_id" => controller_id,
      "inventory_id" => inventory_id,
      "awx_host_id" => awx_host_id,
      "matching_device_uids" => Enum.sort(device_uids),
      "match_count" => length(device_uids)
    }
  end

  defp default_transaction(fun) do
    Repo.transaction(
      fn ->
        case fun.() do
          {:ok, notifications} when is_list(notifications) -> notifications
          :ok -> []
          {:error, reason} -> Repo.rollback(reason)
        end
      end,
      timeout: :infinity
    )
  end

  defp load_existing(controller_id, actor) do
    AwxHostMembership
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(controller_id == ^controller_id)
    |> Ash.read(actor: actor)
    |> unwrap_page()
  end

  defp resolve_links(aggregate, actor) do
    controller_id = aggregate.controller_id

    query =
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: false}, actor: actor)
      |> Ash.Query.filter(is_nil(source_retired_at))
      |> Ash.Query.filter(
        metadata["awx"]["controller_id"] == ^controller_id or
          fragment(
            "jsonb_typeof(? -> 'awx_memberships') = 'object' AND EXISTS (SELECT 1 FROM jsonb_each(? -> 'awx_memberships') AS e WHERE e.value ->> 'controller_id' = ?)",
            metadata,
            metadata,
            ^controller_id
          )
      )

    # Streams, and detects overflow by taking one row past the ceiling.
    #
    # This previously requested @max_hosts_per_aggregate as a single page and used
    # `more?: true` as the overflow signal. Both halves were broken. Ash clamps a
    # requested page down to the action's `max_page_size`, so the read returned at
    # most that many rows rather than the ceiling; and Ash computes `more?` against
    # the *requested* limit, which a clamped page can never exceed. The guard
    # clause was therefore unreachable, and any controller with more hosts than one
    # page had its evidence silently truncated with the remainder treated as
    # absent -- which for a membership reconciler means removing real members.
    evidence =
      query
      |> Ash.stream!(actor: actor, batch_size: @awx_evidence_batch_size)
      |> Enum.take(@max_hosts_per_aggregate + 1)

    if length(evidence) > @max_hosts_per_aggregate do
      {:error, {:too_many_awx_device_evidence_rows, @max_hosts_per_aggregate}}
    else
      {:ok, device_evidence_index(evidence)}
    end
  rescue
    exception -> {:error, exception}
  end

  defp upsert_membership(attrs, actor) do
    condition =
      Ash.Expr.expr(
        source_generation < upsert_conflict(:source_generation) or
          (source_generation == upsert_conflict(:source_generation) and
             source_fingerprint == upsert_conflict(:source_fingerprint) and
             host_name == upsert_conflict(:host_name) and
             enabled == upsert_conflict(:enabled) and current == upsert_conflict(:current) and
             link_disposition == upsert_conflict(:link_disposition) and
             link_evidence == upsert_conflict(:link_evidence) and
             ((is_nil(quarantine_reason) and is_nil(upsert_conflict(:quarantine_reason))) or
                quarantine_reason == upsert_conflict(:quarantine_reason)) and
             ((is_nil(quarantined_at) and is_nil(upsert_conflict(:quarantined_at))) or
                quarantined_at == upsert_conflict(:quarantined_at)) and
             ((is_nil(ansible_host) and is_nil(upsert_conflict(:ansible_host))) or
                ansible_host == upsert_conflict(:ansible_host)) and
             ((is_nil(canonical_device_uid) and
                 is_nil(upsert_conflict(:canonical_device_uid))) or
                canonical_device_uid == upsert_conflict(:canonical_device_uid)) and
             ((is_nil(expired_at) and is_nil(upsert_conflict(:expired_at))) or
                expired_at == upsert_conflict(:expired_at)))
      )

    AwxHostMembership
    |> Ash.Changeset.for_create(:upsert_from_sync, attrs, actor: actor)
    |> Ash.create(actor: actor, upsert_condition: condition, return_notifications?: true)
  end

  defp expire_membership(membership, attrs, actor) do
    membership
    |> Ash.Changeset.for_update(:expire, attrs, actor: actor)
    |> Ash.Changeset.filter(
      Ash.Expr.expr(source_generation <= ^attrs.source_generation and current == true)
    )
    |> Ash.update(actor: actor, return_notifications?: true)
  end

  defp unwrap_page({:ok, page}), do: {:ok, page_results(page)}
  defp unwrap_page({:error, reason}), do: {:error, reason}

  defp page_results(%Keyset{results: results}), do: results
  defp page_results(%Ash.Page.Offset{results: results}), do: results
  defp page_results(results) when is_list(results), do: results

  defp parse_envelope(envelope) do
    metadata = map_value(envelope, "metadata") || %{}

    if Enum.any?(@contract_keys, &Map.has_key?(stringify_keys(metadata), &1)) do
      parse_versioned_envelope(envelope, metadata)
    else
      :legacy
    end
  end

  defp parse_versioned_envelope(envelope, metadata) do
    with {:ok, devices} <- exact_device_list(envelope),
         :ok <- validate_host_bound(devices),
         {:ok, controller_id} <- canonical_uuid(value(metadata, "controller_id")),
         {:ok, source_generation} <- positive_generation(value(metadata, "source_generation")),
         {:ok, source_fingerprint} <- source_fingerprint(value(metadata, "source_fingerprint")),
         {:ok, complete} <- exact_boolean(value(metadata, "complete")),
         {:ok, observed_at} <- observed_at(value(envelope, "observed_at")),
         {:ok, hosts} <-
           parse_hosts(devices, controller_id, source_generation, source_fingerprint),
         :ok <- validate_unique_host_tuples(hosts, controller_id) do
      {:ok,
       %{
         controller_id: controller_id,
         source_generation: source_generation,
         source_fingerprint: source_fingerprint,
         complete: complete,
         observed_at: observed_at,
         collection_id: bounded_string(value(envelope, "collection_id"), 512),
         hosts: hosts
       }}
    else
      {:error, reason} -> {:error, {:invalid_awx_membership_aggregate, reason}}
    end
  end

  defp validate_host_bound(devices) when length(devices) <= @max_hosts_per_aggregate, do: :ok

  defp validate_host_bound(devices) do
    {:error, {:too_many_hosts, length(devices), @max_hosts_per_aggregate}}
  end

  defp exact_device_list(envelope) do
    case value(envelope, "devices") do
      devices when is_list(devices) ->
        if Enum.all?(devices, &is_map/1),
          do: {:ok, devices},
          else: {:error, :invalid_devices}

      _ ->
        {:error, :invalid_devices}
    end
  end

  defp parse_hosts(devices, controller_id, source_generation, source_fingerprint) do
    devices
    |> Enum.reduce_while({:ok, []}, fn device, {:ok, hosts} ->
      case parse_host(device, controller_id, source_generation, source_fingerprint) do
        {:ok, host} -> {:cont, {:ok, [host | hosts]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, hosts} -> {:ok, Enum.reverse(hosts)}
      error -> error
    end
  end

  defp parse_host(device, controller_id, source_generation, source_fingerprint) do
    with metadata when is_map(metadata) <- map_value(device, "metadata"),
         awx when is_map(awx) <- map_value(metadata, "awx"),
         {:ok, ^controller_id} <- canonical_uuid(value(awx, "controller_id")),
         {:ok, inventory_id} <- positive_integer(value(awx, "inventory_id")),
         {:ok, awx_host_id} <- positive_integer(value(awx, "host_id")),
         {:ok, host_name} <-
           required_bounded_string(value(awx, "host_name"), @max_host_name_bytes),
         {:ok, enabled} <- exact_boolean(value(device, "is_available")),
         :ok <- optional_generation_matches(awx, source_generation),
         :ok <- optional_fingerprint_matches(awx, source_fingerprint) do
      {:ok,
       %{
         inventory_id: inventory_id,
         awx_host_id: awx_host_id,
         host_name: host_name,
         ansible_host: ansible_host(awx),
         enabled: enabled,
         metadata: %{
           "inventory_name" => bounded_string(value(awx, "inventory_name"), 512),
           "collection_source" => @source
         }
       }}
    else
      {:ok, other_controller} -> {:error, {:controller_mismatch, other_controller, controller_id}}
      nil -> {:error, :missing_awx_host_metadata}
      {:error, reason} -> {:error, reason}
    end
  end

  defp optional_generation_matches(awx, source_generation) do
    case value(awx, "source_generation") do
      nil ->
        :ok

      value ->
        if positive_generation(value) == {:ok, source_generation},
          do: :ok,
          else: {:error, :host_generation_mismatch}
    end
  end

  defp optional_fingerprint_matches(awx, source_fingerprint) do
    case value(awx, "source_fingerprint") do
      nil -> :ok
      ^source_fingerprint -> :ok
      _ -> {:error, :host_fingerprint_mismatch}
    end
  end

  defp ansible_host(awx) do
    direct = bounded_string(value(awx, "ansible_host"), @max_ansible_host_bytes)

    direct ||
      awx
      |> value("variables")
      |> ansible_host_from_variables()
      |> bounded_string(@max_ansible_host_bytes)
  end

  @doc false
  def ansible_host_from_variables(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    case Jason.decode(trimmed) do
      {:ok, decoded} when is_map(decoded) ->
        bounded_string(
          value(decoded, "ansible_host") || value(decoded, "ansible_ssh_host"),
          @max_ansible_host_bytes
        )

      _ ->
        yaml_ansible_host(trimmed)
    end
  end

  def ansible_host_from_variables(_raw), do: nil

  defp yaml_ansible_host(raw) do
    raw
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      line = String.trim(line)

      Enum.find_value(["ansible_host:", "ansible_ssh_host:"], fn prefix ->
        if String.starts_with?(line, prefix) do
          line
          |> String.replace_prefix(prefix, "")
          |> String.trim()
          |> yaml_scalar()
          |> bounded_string(@max_ansible_host_bytes)
        end
      end)
    end)
  end

  defp yaml_scalar(<<mark, rest::binary>>) when mark in [?", ?'] do
    case String.split(rest, <<mark>>, parts: 2) do
      [value, _tail] -> value
      _ -> nil
    end
  end

  defp yaml_scalar(value), do: value |> String.split("#", parts: 2) |> List.first()

  defp validate_unique_controllers(aggregates) do
    controllers = Enum.map(aggregates, & &1.controller_id)

    if length(controllers) == length(Enum.uniq(controllers)) do
      {:ok, aggregates}
    else
      {:error, :duplicate_awx_controller_aggregate}
    end
  end

  defp validate_unique_host_tuples(hosts, controller_id) do
    tuples = Enum.map(hosts, &host_tuple(controller_id, &1))

    if length(tuples) == length(Enum.uniq(tuples)) do
      :ok
    else
      {:error, :duplicate_awx_host_source_tuple}
    end
  end

  defp canonical_uuid(value) when is_binary(value) do
    case Ecto.UUID.cast(String.trim(value)) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_controller_id}
    end
  end

  defp canonical_uuid(_value), do: {:error, :invalid_controller_id}

  defp positive_integer(value) when is_integer(value) and value > 0, do: {:ok, value}
  defp positive_integer(_value), do: {:error, :invalid_positive_integer}

  defp positive_generation(value)
       when is_integer(value) and value > 0 and value <= @max_generation, do: {:ok, value}

  defp positive_generation(_value), do: {:error, :invalid_source_generation}

  defp source_fingerprint(value) when is_binary(value) do
    value = String.trim(value)

    if Regex.match?(@fingerprint_regex, value),
      do: {:ok, value},
      else: {:error, :invalid_source_fingerprint}
  end

  defp source_fingerprint(_value), do: {:error, :invalid_source_fingerprint}

  defp exact_boolean(value) when is_boolean(value), do: {:ok, value}
  defp exact_boolean(_value), do: {:error, :invalid_boolean}

  defp observed_at(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, observed_at, _offset} -> {:ok, observed_at}
      {:error, _reason} -> {:error, :invalid_observed_at}
    end
  end

  defp observed_at(_value), do: {:error, :invalid_observed_at}

  defp required_bounded_string(value, max_bytes) do
    case bounded_string(value, max_bytes) do
      nil -> {:error, :missing_required_string}
      string -> {:ok, string}
    end
  end

  defp bounded_string(value, max_bytes) when is_binary(value) do
    value = String.trim(value)

    if value != "" and byte_size(value) <= max_bytes, do: value
  end

  defp bounded_string(_value, _max_bytes), do: nil

  defp discovery_envelopes(payload) when is_list(payload) do
    payload |> Enum.flat_map(&discovery_envelopes/1) |> Enum.filter(&awx_envelope?/1)
  end

  defp discovery_envelopes(payload) when is_map(payload) do
    direct = if awx_envelope?(payload), do: [payload], else: []

    nested =
      ["device_discovery", "deviceDiscovery", "discoveries"]
      |> Enum.flat_map(&list_value(payload, &1))
      |> Enum.filter(&awx_envelope?/1)

    direct ++ nested
  end

  defp discovery_envelopes(_payload), do: []

  defp awx_envelope?(envelope) do
    value(envelope, "schema") == @schema and value(envelope, "source") == @source
  end

  defp membership_tuple(membership) do
    {
      field(membership, :controller_id),
      field(membership, :inventory_id),
      field(membership, :awx_host_id)
    }
  end

  defp host_tuple(controller_id, host), do: {controller_id, host.inventory_id, host.awx_host_id}

  # Device/membership rows from Ash can arrive as nil when an optional
  # association is missing; fail closed to nil instead of FunctionClauseError
  # so one bad row cannot abort the whole inventory membership reconcile.
  defp field(nil, _key), do: nil
  defp field(struct_or_map, key) when is_map(struct_or_map), do: Map.get(struct_or_map, key)
  defp field(_other, _key), do: nil

  defp value(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, found} ->
        found

      :error ->
        map
        |> Enum.find_value(fn {candidate, found} ->
          if is_atom(candidate) and Atom.to_string(candidate) == key,
            do: {:found, found}
        end)
        |> case do
          {:found, found} -> found
          nil -> nil
        end
    end
  end

  defp value(_map, _key), do: nil

  defp map_value(map, key) do
    case value(map, key) do
      nested when is_map(nested) -> nested
      _ -> nil
    end
  end

  defp list_value(map, key) do
    case value(map, key) do
      values when is_list(values) -> Enum.filter(values, &is_map/1)
      _ -> []
    end
  end

  defp stringify_keys(map) do
    Map.new(map, fn {key, val} -> {to_string(key), val} end)
  end

  defp normalize_map(map) when is_map(map), do: map
  defp normalize_map(_map), do: %{}
end

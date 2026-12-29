defmodule ServiceRadar.Edge.SweepProjection do
  @moduledoc """
  Projects a scheduled ICMP/TCP sweep into the ordinary sweep and inventory tables.

  EventWriter calls this only for a newly claimed primary event, inside its ledger
  transaction. Authority refusals return `{:error, reason}`; an ingest failure
  raises so the caller rolls back and the delivery is redelivered. The persisted
  slot supplies the expected host count; an individual microbatch never claims
  that the whole execution completed. A lock on the slot
  serializes batches of one execution, including the first batch before its domain
  execution exists. The assignment lock keeps a concurrent fence change from
  authorizing a stale domain write. Signed range digests authorize the persisted
  plan's actual targets and checks, not caller-supplied replacements for them.
  """

  import Ecto.Query

  alias Palisade.NetworkAddressPolicy
  alias ServiceRadar.Edge.HashGrammar
  alias ServiceRadar.Edge.PlanValidate
  alias Serviceradar.Edge.V1.ScheduledPlanHeaderV1
  alias Serviceradar.Edge.V1.SweepHostObservationV1
  alias Serviceradar.Edge.V1.SweepMode
  alias Serviceradar.Edge.V1.SweepObservationBatchV1
  alias Serviceradar.Edge.V1.TransportProtocol
  alias ServiceRadar.Edge.WireDecode
  alias ServiceRadar.Infrastructure.Partition
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.SweepJobs.SweepExecutionSlot
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepHostResult
  alias ServiceRadar.SweepJobs.SweepProducerAssignment
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  # A missed slot is still this execution. A batch that commits after the mark
  # reopens it, because the record is judged by event time. A dropped slot
  # was withdrawn, and a refused slot is the agent's own report that it did
  # not run it; both stay closed.
  @committable_slot_states [:scheduled, :missed_offline, :missed_exhausted]

  @doc """
  Project a correlated scheduled batch in the caller's database transaction.

  When `opts[:late_primary?]` is `true`, core's verified signed late-admission grant replaces
  the check that the sweep assignment is active at the record's epoch; slot, lease, plan, range,
  and missed-slot reopen checks still apply. When `opts[:apply_current_state?]` is `false`,
  host results are written as history without updating current inventory state.

  Returns the execution's progress after the batch: its agent, partition, sweep group and
  execution, the targets the plan holds (`total_hosts`), the hosts swept so far and how many of
  them were available, whether the execution is complete, and the batch's observation time.
  """
  def project(repo, record, batch, opts \\ []) do
    execution_id = Ecto.UUID.cast!(batch.execution_id)
    late_primary? = Keyword.get(opts, :late_primary?, false)
    apply_current_state? = Keyword.get(opts, :apply_current_state?, true)

    with :ok <- terminal_window(batch),
         :ok <- maybe_current_assignment(repo, record, late_primary?),
         slot =
           repo.one(
             from(s in SweepExecutionSlot, where: s.id == ^execution_id, lock: "FOR UPDATE")
           ),
         :ok <- slot_matches(slot, record, batch),
         :ok <- reopen_missed_slot(repo, slot),
         %Partition{slug: partition} <- repo.get(Partition, slot.network_scope_id),
         {:ok, header} <- authorized_plan(slot, record, batch) do
      results = results(batch)

      ingest_opts = [
        sweep_group_id: slot.sweep_group_id,
        agent_id: slot.agent_id,
        authenticated_agent_id: slot.agent_id,
        authenticated_partition_id: partition,
        expected_total_hosts: header.total_target_count,
        is_final: false,
        current_state: apply_current_state?
      ]

      ingest!(results, execution_id, ingest_opts)
      {swept, available} = finish_if_complete(repo, execution_id, header, ingest_opts)

      {:ok,
       %{
         agent_id: slot.agent_id,
         partition: partition,
         sweep_group_id: slot.sweep_group_id,
         execution_id: execution_id,
         total_hosts: header.total_target_count,
         swept_hosts: swept,
         available_hosts: available,
         completed: swept == header.total_target_count,
         observed_at: DateTime.from_unix!(batch.observed_at_unix_nano, :nanosecond)
       }}
    else
      nil -> {:error, :sweep_partition_not_found}
      {:error, _} = error -> error
    end
  end

  defp authorized_plan(slot, record, batch) do
    with {:ok, header} <- WireDecode.decode_plan_header(slot.plan_header),
         {:ok, pages} <- decode_pages(slot.plan_pages),
         {:ok, _windows} <- PlanValidate.validate(header, pages),
         :ok <- plan_matches(header, slot, record, batch),
         range when not is_nil(range) <- PlanValidate.find_range(pages, batch.target_range_id),
         :ok <- range_matches(range, batch) do
      {:ok, header}
    else
      nil -> {:error, :sweep_range_not_found}
      {:error, _} = error -> error
    end
  end

  defp decode_pages(bytes) do
    bytes
    |> Enum.reduce_while({:ok, []}, fn bytes, {:ok, pages} ->
      case WireDecode.decode_plan_page(bytes) do
        {:ok, page} -> {:cont, {:ok, [page | pages]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, pages} -> {:ok, Enum.reverse(pages)}
      {:error, _} = error -> error
    end
  end

  defp plan_matches(header, slot, record, batch) do
    checks =
      Enum.map(batch.tested_checks, fn check ->
        {SweepMode.value(check.mode), TransportProtocol.value(check.protocol), check.port}
      end)

    cond do
      header.execution_plan_sha256 != slot.plan_sha256 or
        header.execution_plan_id != batch.execution_plan_id or
        header.network_scope_id != record.network_scope_id or
          header.availability_policy_id != batch.availability_policy_id ->
        {:error, :sweep_plan_mismatch}

      header.check_set_sha256 != slot.check_set_sha256 or
          HashGrammar.check_set_digest(checks) != header.check_set_sha256 ->
        {:error, :sweep_check_set_mismatch}

      true ->
        :ok
    end
  end

  defp range_matches(range, batch) do
    cond do
      range.range_sha256 != batch.target_range_sha256 ->
        {:error, :sweep_range_mismatch}

      not Enum.all?(batch.hosts, fn host ->
        NetworkAddressPolicy.cidr_contains?(address_tuple(host.address), range.cidr)
      end) ->
        {:error, :sweep_target_outside_range}

      true ->
        :ok
    end
  end

  defp slot_matches(nil, _record, _batch), do: {:error, :sweep_slot_not_found}

  defp slot_matches(slot, record, batch) do
    context = record.producer_context

    if slot.state in @committable_slot_states and
         Ecto.UUID.dump!(slot.sweep_group_id) == batch.sweep_group_id and
         slot.agent_id == context.origin_principal_id and
         Ecto.UUID.dump!(slot.network_scope_id) == record.network_scope_id and
         Ecto.UUID.dump!(slot.producer_assignment_id) == context.producer_assignment_id and
         Ecto.UUID.dump!(slot.lease_id) == context.run_id and
         Ecto.UUID.dump!(slot.plan_id) == batch.execution_plan_id and
         slot.plan_sha256 == batch.execution_plan_sha256 and
         slot.authority_epoch == batch.assignment_epoch do
      :ok
    else
      {:error, :sweep_slot_mismatch}
    end
  end

  defp reopen_missed_slot(_repo, %{state: :scheduled}), do: :ok

  defp reopen_missed_slot(repo, %{id: id, state: state})
       when state in [:missed_offline, :missed_exhausted] do
    %{num_rows: 1} =
      repo.query!(
        """
        UPDATE platform.sweep_execution_slots
        SET state = 'scheduled', updated_at = now()
        WHERE id = $1::uuid
          AND state IN ('missed_offline', 'missed_exhausted')
        """,
        [Ecto.UUID.dump!(id)]
      )

    :ok
  end

  defp maybe_current_assignment(_repo, _record, true), do: :ok
  defp maybe_current_assignment(repo, record, false), do: current_assignment(repo, record)

  defp current_assignment(repo, record) do
    context = record.producer_context
    assignment_id = Ecto.UUID.cast!(context.producer_assignment_id)

    assignment =
      repo.one(
        from(a in SweepProducerAssignment,
          where: a.id == ^assignment_id,
          lock: "FOR SHARE"
        )
      )

    case assignment do
      %{state: :active, authority_epoch: epoch, run_shard: shard}
      when epoch == context.authority_epoch and shard == context.run_shard ->
        :ok

      _ ->
        {:error, :sweep_assignment_fenced}
    end
  end

  defp finish_if_complete(repo, execution_id, %ScheduledPlanHeaderV1{} = header, opts) do
    {count, available} =
      repo.one(
        from(h in SweepHostResult,
          where: h.execution_id == ^execution_id,
          select: {count(h.id), filter(count(h.id), h.status == :available)}
        )
      )

    # A terminal window can be republished with a new event id. Domain host rows
    # upsert by execution/IP, so progress must count those rows, not publications.
    repo.update_all(from(e in SweepGroupExecution, where: e.id == ^execution_id),
      set: [hosts_available: available, hosts_failed: count - available]
    )

    if count == header.total_target_count and
         repo.get!(SweepGroupExecution, execution_id).status != :completed do
      ingest!([], execution_id, Keyword.put(opts, :is_final, true))
    end

    {count, available}
  end

  defp ingest!(results, execution_id, opts) do
    case SweepResultsIngestor.ingest_results(results, execution_id, opts) do
      {:ok, _stats} -> :ok
      {:error, reason} -> raise "sweep result ingest failed: #{inspect(reason)}"
    end
  end

  # The first scheduled producer publishes complete ICMP/TCP windows. Reject
  # partial-mode/MTR windows instead of presenting them as completed hosts.
  defp terminal_window(batch) do
    if batch.availability_policy_id == "any-success-v1" and
         batch.configured_mode_bits in 1..7 and
         Enum.all?(batch.hosts, &(&1.result_mode_bits == batch.configured_mode_bits)) do
      :ok
    else
      {:error, :unsupported_sweep_host_window}
    end
  end

  @doc """
  The host results of a batch, one map per host, as `SweepResultsIngestor.ingest_results/3`
  takes them. `"mac"` is present only when the agent reported the hardware address of a host
  on its own network: 12 uppercase hex digits (`ServiceRadar.Inventory.Identity.Mac`).
  """
  @spec results(SweepObservationBatchV1.t()) :: [map()]
  def results(%SweepObservationBatchV1{} = batch) do
    checks = List.to_tuple(batch.tested_checks)

    ports =
      for check <- batch.tested_checks, check.protocol == :TRANSPORT_PROTOCOL_TCP, do: check.port

    Enum.map(batch.hosts, fn host ->
      open_ports = Enum.map(host.open_ports, &elem(checks, &1.tested_check_index).port)

      result = %{
        "host_ip" => host_address(host),
        "hostname" => host.hostname,
        "available" => host_available?(host),
        "icmp_status" => icmp_status(host.icmp),
        "icmp_response_time_ns" => icmp_response_time(host.icmp),
        "tcp_ports_open" => open_ports,
        "port_results" => Enum.map(ports, &%{"port" => &1, "available" => &1 in open_ports}),
        "sweep_modes" => modes(host),
        "last_sweep_time" =>
          DateTime.to_iso8601(
            DateTime.from_unix!(
              batch.observed_at_unix_nano + host.observed_at_delta_nano,
              :nanosecond
            )
          )
      }

      put_mac(result, host.mac)
    end)
  end

  defp put_mac(result, <<_::binary-size(6)>> = bytes) do
    mac = bytes |> Base.encode16() |> Mac.normalize_mac()

    if is_nil(mac) or Mac.multicast_mac?(mac), do: result, else: Map.put(result, "mac", mac)
  end

  defp put_mac(result, _unknown), do: result

  @doc """
  The host's address as a string: the `host_ip` its projected result is stored under.
  """
  @spec host_address(SweepHostObservationV1.t()) :: String.t()
  def host_address(%SweepHostObservationV1{address: bytes}),
    do: bytes |> address_tuple() |> :inet.ntoa() |> to_string()

  @doc """
  Whether a host observation counts as available under the `any-success-v1` policy the
  projection accepts: the ICMP target was reached or any tested TCP port is open. The
  projected result and the per-host gauges core derives for a leased sweep
  (`ServiceRadar.Edge.SweepHostMetrics`) both use this rule.
  """
  @spec host_available?(SweepHostObservationV1.t()) :: boolean()
  def host_available?(%SweepHostObservationV1{icmp: icmp, open_ports: open_ports}),
    do: icmp_available?(icmp) or open_ports != []

  defp address_tuple(<<a, b, c, d>>), do: {a, b, c, d}

  defp address_tuple(<<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>),
    do: {a, b, c, d, e, f, g, h}

  defp icmp_available?(nil), do: false
  defp icmp_available?(icmp), do: icmp.target_reached
  defp icmp_status(nil), do: nil

  defp icmp_status(icmp), do: %{"available" => icmp.target_reached}

  defp icmp_response_time(%{round_trip_micro: value}) when is_integer(value), do: value * 1_000
  defp icmp_response_time(_icmp), do: nil

  defp modes(host) do
    if(host.icmp, do: ["icmp"], else: []) ++ if host.tcp, do: ["tcp"], else: []
  end
end

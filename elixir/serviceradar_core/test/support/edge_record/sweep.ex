defmodule ServiceRadar.TestSupport.EdgeRecord.Sweep do
  @moduledoc false

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Observability.ServiceState
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepHostResult

  require Ecto.Query

  # Bazel compiles test support in a different tree from the test runfiles.
  def fidelity_fixture(name) do
    root =
      case System.get_env("TEST_SRCDIR") do
        nil -> Path.expand("../../../../..", __DIR__)
        dir -> Path.join(dir, System.get_env("TEST_WORKSPACE", "_main"))
      end

    Path.join([root, "proto/edge/v1/testdata", name])
  end

  # Runs one path in a transaction it rolls back, returning the rows it wrote, so both paths
  # start from the same database.
  def fidelity_rows(frame, ingest) do
    {:error, {:rows, rows}} =
      Repo.transaction(fn ->
        ingest.()
        Repo.rollback({:rows, fidelity_snapshot(frame)})
      end)

    rows
  end

  defp fidelity_snapshot(frame) do
    execution_id = frame.execution_id
    partition = frame.partition_slug
    agent_id = frame.agent_id

    %{
      hosts:
        Repo.all(
          Ecto.Query.from(h in SweepHostResult,
            where: h.execution_id == ^execution_id,
            order_by: h.ip,
            select:
              map(h, [
                :ip,
                :hostname,
                :status,
                :response_time_ms,
                :open_ports,
                :scanned_ports,
                :sweep_modes_results,
                :agent_id,
                :sweep_group_id,
                :error_message
              ])
          )
        ),
      devices:
        Repo.all(
          Ecto.Query.from(d in Device,
            where: d.partition == ^partition and d.ip != "198.51.100.254",
            order_by: d.ip,
            select: map(d, [:ip, :hostname, :is_available, :discovery_sources])
          )
        ),
      availability:
        Repo.all(
          Ecto.Query.from(a in DeviceAgentAvailability,
            join: d in Device,
            on: d.uid == a.device_uid,
            where: a.agent_id == ^agent_id,
            order_by: d.ip,
            select: %{
              ip: d.ip,
              is_available: a.is_available,
              response_time_ms: a.response_time_ms,
              open_ports: a.open_ports,
              sweep_modes_results: a.sweep_modes_results,
              sweep_group_id: a.sweep_group_id,
              execution_id: a.execution_id
            }
          )
        ),
      execution:
        Repo.one(
          Ecto.Query.from(e in SweepGroupExecution,
            where: e.id == ^execution_id,
            select:
              map(e, [
                :status,
                :hosts_total,
                :hosts_available,
                :hosts_failed,
                :error_message,
                :agent_id,
                :sweep_group_id,
                :scanner_metrics,
                :banner_grab_summary
              ])
          )
        ),
      service_states:
        Repo.all(
          Ecto.Query.from(s in ServiceState,
            where: s.agent_id == ^agent_id,
            order_by: [s.service_type, s.service_name],
            select:
              map(s, [
                :agent_id,
                :gateway_id,
                :partition,
                :service_type,
                :service_name,
                :available,
                :message,
                :details,
                :last_observed_at,
                :state
              ])
          )
        )
    }
  end

  def network_sweep_gateway(agent_id) do
    Repo.one(
      Ecto.Query.from(s in ServiceState,
        where:
          s.agent_id == ^agent_id and s.service_type == "sweep" and
            s.service_name == "network_sweep",
        select: s.gateway_id
      )
    )
  end

  def unleased_host_results(execution_id) do
    Repo.all(
      Ecto.Query.from(h in SweepHostResult,
        where: h.execution_id == ^execution_id,
        order_by: h.ip
      )
    )
  end

  # pg_locks splits a bigint advisory key into classid (high 32 bits) and objid (low 32 bits).
  def holds_advisory_xact_lock?(key) do
    %{rows: [[held?]]} =
      Repo.query!(
        """
        SELECT EXISTS (
          SELECT 1
          FROM pg_locks AS l, (SELECT hashtextextended($1, 0) AS k) AS h
          WHERE l.locktype = 'advisory'
            AND l.pid = pg_backend_pid()
            AND l.granted
            AND l.objsubid = 1
            AND l.classid::bigint = ((h.k >> 32) & 4294967295)
            AND l.objid::bigint = (h.k & 4294967295)
        )
        """,
        [key]
      )

    held?
  end
end

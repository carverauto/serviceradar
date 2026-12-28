defmodule ServiceRadar.TestSupport.EdgeRecord.ScheduledMtr do
  @moduledoc false

  alias ServiceRadar.Observability.MtrHop
  alias ServiceRadar.Observability.MtrTrace
  alias ServiceRadar.Observability.ServiceState
  alias ServiceRadar.Repo

  require Ecto.Query

  def mtr_fidelity_rows(frame, ingest) do
    {:error, {:rows, rows}} =
      Repo.transaction(fn ->
        ingest.()
        Repo.rollback({:rows, mtr_fidelity_snapshot(frame)})
      end)

    rows
  end

  defp mtr_fidelity_snapshot(frame) do
    trace_uuid = frame.trace_uuid
    agent_id = frame.agent_id

    %{
      traces: mtr_traces_for(trace_uuid),
      hops: mtr_hops_for(trace_uuid),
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
                :state
              ])
          )
        )
    }
  end

  def mtr_trace_gateway(agent_id) do
    Repo.one(
      Ecto.Query.from(s in ServiceState,
        where:
          s.agent_id == ^agent_id and s.service_type == "mtr" and s.service_name == "mtr_traces",
        select: s.gateway_id
      )
    )
  end

  def mtr_traces_for(trace_uuid) do
    Repo.all(
      Ecto.Query.from(t in MtrTrace,
        where: t.id == ^trace_uuid,
        select:
          map(t, [
            :id,
            :time,
            :agent_id,
            :gateway_id,
            :check_id,
            :check_name,
            :device_id,
            :target,
            :target_ip,
            :target_reached,
            :total_hops,
            :probed_hops,
            :last_responding_hop,
            :protocol,
            :tcp_port,
            :ip_version,
            :packet_size,
            :partition,
            :error,
            :tcp_handshake_ttl,
            :tcp_handshake_attempts,
            :tcp_syn_sent,
            :tcp_synack_received,
            :tcp_rst_received,
            :tcp_syn_unanswered,
            :tcp_syn_drop_pct,
            :tcp_syn_retransmits,
            :tcp_answered_after_retx,
            :tcp_ack_mismatch,
            :tcp_synack_duplicates,
            :tcp_handshake_rtt_min_us,
            :tcp_handshake_rtt_avg_us,
            :tcp_handshake_rtt_max_us,
            :tcp_server_response_us
          ])
      )
    )
  end

  def mtr_hops_for(trace_uuid) do
    Repo.all(
      Ecto.Query.from(h in MtrHop,
        where: h.trace_id == ^trace_uuid,
        order_by: h.hop_number,
        select:
          map(h, [
            :id,
            :time,
            :trace_id,
            :target_ip,
            :device_id,
            :hop_number,
            :addr,
            :hostname,
            :ecmp_addrs,
            :asn,
            :asn_org,
            :mpls_labels,
            :sent,
            :received,
            :loss_pct,
            :last_us,
            :avg_us,
            :min_us,
            :max_us,
            :stddev_us,
            :jitter_us,
            :jitter_worst_us,
            :jitter_interarrival_us,
            :unreachable_code,
            :reply_time_exceeded,
            :reply_unreachable,
            :reply_synack,
            :reply_rst
          ])
      )
    )
  end
end

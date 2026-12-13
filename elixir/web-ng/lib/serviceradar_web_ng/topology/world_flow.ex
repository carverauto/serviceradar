defmodule ServiceRadarWebNG.Topology.WorldFlow do
  @moduledoc "Attributes measured interface rates to topology tile bundles and individual detail page links."

  @packet_families ["unicast_packets", "multicast_packets", "broadcast_packets"]
  @max_request_bytes 1_048_576

  @doc "Builds an exact-pair request without truncating identities that exceed the byte budget."
  def request(relations, now, settings) do
    window = %{
      since: DateTime.shift(now, second: -settings.window_seconds),
      until: now,
      fresh_after: DateTime.shift(now, second: -settings.freshness_seconds)
    }

    candidates = relations |> Enum.flat_map(&pairs/1) |> Enum.uniq()
    overhead = byte_size(Jason.encode!(Map.put(window, :pairs, [])))

    {selected, _bytes} =
      Enum.reduce(candidates, {[], overhead}, fn {id, index} = pair, {selected, bytes} ->
        size = byte_size(Jason.encode!(%{device_id: id, if_index: index})) + if(selected == [], do: 0, else: 1)

        if length(selected) < 512 and bytes + size <= @max_request_bytes,
          do: {[pair | selected], bytes + size},
          else: {selected, bytes}
      end)

    Map.merge(window, %{
      pairs: Enum.reverse(selected),
      requested_pairs: length(candidates),
      omitted_pairs: length(candidates) - length(selected),
      window_seconds: settings.window_seconds,
      freshness_seconds: settings.freshness_seconds,
      timeout_ms: settings.timeout_ms
    })
  end

  @doc "Combines one bounded relation page and current rates; partial bundle totals remain unknown."
  def summarize(edges, page, rows, request) do
    rates = Map.new(rows, &{{&1["device_id"], &1["if_index"], &1["direction"], &1["family"]}, &1})
    grouped = Enum.group_by(page.relations, & &1.rendered_edge_id)

    %{
      edges: Enum.map(edges, &edge_summary(&1, Map.get(grouped, &1.id, []), rates, request)),
      coverage: %{
        rendered_relations: page.total_rendered_relations,
        selected_relations: length(page.relations),
        candidates_examined: page.candidates,
        scan_complete: is_nil(page.next_cursor),
        requested_pairs: request.requested_pairs,
        queried_pairs: length(request.pairs),
        omitted_pairs: request.omitted_pairs
      },
      query: Map.take(request, [:since, :until, :fresh_after, :window_seconds, :freshness_seconds, :timeout_ms])
    }
  end

  @doc "Projects detail rows with the Unix millisecond at which each observed rate leaves the freshness window."
  def scene_rates(%{edges: edges, query: %{freshness_seconds: seconds}}) do
    measurements =
      Enum.map(edges, fn %{forward: forward, reverse: reverse} ->
        [
          {forward.observed_packets_per_second, forward.packet_interval},
          {reverse.observed_packets_per_second, reverse.packet_interval},
          {forward.observed_octets_per_second, forward.octet_interval},
          {reverse.observed_octets_per_second, reverse.octet_interval}
        ]
      end)

    %{
      rates: Enum.map(measurements, fn row -> Enum.map(row, &elem(&1, 0)) end),
      fresh_until: Enum.map(measurements, fn row -> Enum.map(row, &fresh_until(&1, seconds)) end)
    }
  end

  defp fresh_until({nil, _interval}, _seconds), do: nil

  defp fresh_until({_rate, %{earliest_observed_at: at}}, seconds),
    do: at |> DateTime.shift(second: seconds) |> DateTime.to_unix(:millisecond)

  defp edge_summary(edge, relations, rates, request) do
    values = Enum.map(relations, &relation_rates(&1, rates, request))

    %{
      id: edge.id,
      total_relations: edge.count,
      selected_relations: length(relations),
      eligibility:
        relations |> Enum.frequencies_by(&eligibility/1) |> Map.put(:unselected, edge.count - length(relations)),
      forward: direction_summary(values, :forward, edge.count, length(relations) == edge.count),
      reverse: direction_summary(values, :reverse, edge.count, length(relations) == edge.count)
    }
  end

  defp relation_rates(relation, rates, request) do
    {source, target} = endpoints(relation)
    forward = directional_rates(source, target, rates, request)
    reverse = directional_rates(target, source, rates, request)

    if relation.reversed,
      do: %{forward: reverse, reverse: forward},
      else: %{forward: forward, reverse: reverse}
  end

  defp directional_rates(source, target, rates, request) do
    %{
      packets: choose(source, target, rates, :packets, request),
      octets: choose(source, target, rates, ["octets"], request)
    }
  end

  # One endpoint observes a direction. The opposite endpoint is a fallback,
  # never an additional contribution to the same relation. Ambiguity is not
  # resolved by choosing another producer or hiding it behind that fallback.
  defp choose(source, target, rates, families, request) do
    case endpoint(source, "out", rates, families, request) do
      :unknown -> endpoint(target, "in", rates, families, request)
      result -> result
    end
  end

  defp endpoint(nil, _direction, _rates, _families, _request), do: :unknown

  # A directional total already includes every packet class.
  defp endpoint(pair, direction, rates, :packets, request) do
    case endpoint(pair, direction, rates, ["packets"], request) do
      :unknown -> endpoint(pair, direction, rates, @packet_families, request)
      result -> result
    end
  end

  defp endpoint({id, index}, direction, rates, families, request) do
    rows = Enum.map(families, &Map.get(rates, {id, index, direction, &1}))
    measured = Enum.filter(rows, &measured?(&1, request))

    cond do
      Enum.any?(rows, &match?(%{"status" => "ambiguous"}, &1)) ->
        :ambiguous

      measured != [] ->
        case producer(measured) do
          :ok -> measurement(measured, length(measured) == length(families))
          unknown -> unknown
        end

      true ->
        :unknown
    end
  end

  defp measurement(rows, complete) do
    %{
      complete: complete,
      rate: Enum.reduce(rows, 0, &(&1["rate"] + &2)),
      observed_at: Enum.max_by(rows, & &1["observed_at"], DateTime)["observed_at"],
      earliest_observed_at: Enum.min_by(rows, & &1["observed_at"], DateTime)["observed_at"],
      previous_observed_at: Enum.min_by(rows, & &1["previous_observed_at"], DateTime)["previous_observed_at"]
    }
  end

  # A single uniquely selected family needs no cross-family identity proof.
  # The writer permits absent producer metadata, including a gateway sentinel;
  # matching missing values do not establish a common packet-counter producer.
  defp producer([_single]), do: :ok

  defp producer(rows) do
    identities = Enum.map(rows, &{&1["gateway_id"], &1["agent_id"]})

    cond do
      !Enum.all?(identities, fn {gateway, agent} -> identified?(gateway) and identified?(agent) end) -> :unknown
      length(Enum.uniq(identities)) != 1 -> :ambiguous
      true -> :ok
    end
  end

  defp identified?(value) when is_binary(value), do: String.downcase(String.trim(value)) not in ["", "unknown"]
  defp identified?(_value), do: false

  defp measured?(
         %{
           "status" => "measured",
           "rate" => rate,
           "observed_at" => %DateTime{} = at,
           "previous_observed_at" => %DateTime{} = previous
         },
         request
       )
       when is_number(rate) and rate >= 0 do
    DateTime.compare(at, request.fresh_after) != :lt and
      DateTime.compare(at, request.until) != :gt and DateTime.before?(previous, at)
  end

  defp measured?(_row, _request), do: false

  defp direction_summary(values, direction, total, selected_complete) do
    packets = values |> Enum.map(& &1[direction].packets) |> observed()
    octets = values |> Enum.map(& &1[direction].octets) |> observed()
    packets_covered = total > 0 and length(packets) == total
    packets_complete = packets_covered and Enum.all?(packets, & &1.complete)
    octets_complete = total > 0 and length(octets) == total
    observed_pps = if selected_complete and packets != [], do: sum(packets)
    observed_octets = if selected_complete and octets != [], do: sum(octets)
    octets_per_second = if octets_complete, do: sum(octets)

    %{
      status: packet_status(selected_complete and packets != [], packets_complete),
      animate: positive?(observed_pps) or positive?(observed_octets),
      packets_per_second: if(packets_complete, do: observed_pps),
      observed_packets_per_second: observed_pps,
      observed_octets_per_second: observed_octets,
      octets_per_second: octets_per_second,
      packet_observed_relations: length(packets),
      octet_observed_relations: length(octets),
      packet_interval: interval(packets),
      octet_interval: interval(octets)
    }
  end

  defp packet_status(_covered, true), do: :measured
  defp packet_status(true, false), do: :partial
  defp packet_status(false, false), do: :unknown

  defp positive?(rate), do: is_number(rate) and rate > 0

  defp observed(values), do: Enum.filter(values, &is_map/1)
  defp sum(values), do: Enum.reduce(values, 0, &(&1.rate + &2))
  defp interval([]), do: nil

  defp interval(values) do
    %{
      previous_observed_at: Enum.min_by(values, & &1.previous_observed_at, DateTime).previous_observed_at,
      earliest_observed_at: Enum.min_by(values, & &1.earliest_observed_at, DateTime).earliest_observed_at,
      observed_at: Enum.max_by(values, & &1.observed_at, DateTime).observed_at
    }
  end

  defp pairs(relation) do
    {source, target} = endpoints(relation)
    Enum.reject([source, target], &is_nil/1)
  end

  defp endpoints(relation) do
    case eligibility(relation) do
      :physical -> {endpoint_pair(relation, :source), endpoint_pair(relation, :target)}
      _excluded -> {nil, nil}
    end
  end

  # The SRTO v1 physical count represents admitted interface measurements.
  # A dedicated port qualifies only on the side verified by the publisher.
  defp eligibility(
         %{
           kind: "CANONICAL_TOPOLOGY",
           evidence_class: "direct-logical",
           role: "wireguard",
           telemetry_eligible: true,
           dedicated_endpoint: :both
         } = relation
       ) do
    if endpoint_pair(relation, :source) && endpoint_pair(relation, :target), do: :physical, else: :shared_interface
  end

  defp eligibility(%{telemetry_eligible: true, dedicated_endpoint: side} = relation) when side in [:source, :target] do
    cond do
      not dedicated?(relation) -> :ineligible
      is_nil(endpoint_pair(relation, side)) -> :shared_interface
      true -> :physical
    end
  end

  defp eligibility(relation) do
    cond do
      Map.get(relation, :telemetry_eligible) != true ->
        :ineligible

      admitted_kind?(relation) == false ->
        :ineligible

      relation.evidence_class not in ["direct-physical", "direct"] ->
        :not_physical_evidence

      relation.role not in [nil, ""] ->
        :excluded_role

      is_nil(pair(relation.source_id, relation.source_if_index)) and
          is_nil(pair(relation.target_id, relation.target_if_index)) ->
        :missing_interface_binding

      is_nil(endpoint_pair(relation, :source)) and is_nil(endpoint_pair(relation, :target)) ->
        :shared_interface

      true ->
        :physical
    end
  end

  defp dedicated?(%{kind: "ATTACHED_TO", evidence_class: "direct-physical", dedicated_endpoint: :target}), do: true
  defp dedicated?(%{kind: "HOSTED_ON", evidence_class: "hosted-virtual", dedicated_endpoint: :target}), do: true
  defp dedicated?(%{kind: "EGRESSES_TO", evidence_class: "external-egress", dedicated_endpoint: :source}), do: true
  defp dedicated?(_relation), do: false

  defp endpoint_pair(%{dedicated_endpoint: :target}, :source), do: nil
  defp endpoint_pair(%{dedicated_endpoint: :source}, :target), do: nil

  # Degree is computed across the complete immutable world by the native
  # metadata index. A page-local duplicate check cannot prove exclusivity.
  defp endpoint_pair(%{source_interface_degree: 1} = relation, :source),
    do: pair(relation.source_id, relation.source_if_index)

  defp endpoint_pair(%{target_interface_degree: 1} = relation, :target),
    do: pair(relation.target_id, relation.target_if_index)

  defp endpoint_pair(_relation, _endpoint), do: nil

  defp admitted_kind?(%{kind: kind}) when is_binary(kind) and kind != "" and kind != "CANONICAL_TOPOLOGY", do: false

  defp admitted_kind?(_relation), do: true

  defp pair(id, index) when is_binary(id) and byte_size(id) > 0 and is_integer(index) and index > 0, do: {id, index}

  defp pair(_id, _index), do: nil
end

defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.DgraphPersist do
  @moduledoc false

  import Bitwise

  alias ServiceRadar.Dgraph
  alias ServiceRadar.Inventory.Identity.Address
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.Projection
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.Store

  require Logger

  @doc """
  Project mapper interface payloads. One Dgraph request writes each device once
  together with all of its interfaces, one mutation per device, however many
  interfaces it reports.

  Returns `{:error, reason}` when the request fails, so the projection job
  retries it; a device skipped as ambiguous is logged and does not fail the
  batch.
  """
  @spec upsert_interfaces([map()]) :: :ok | {:error, term()}
  def upsert_interfaces([]), do: :ok

  def upsert_interfaces(payloads) when is_list(payloads) do
    devices = Enum.map(payloads, &%{id: &1.device_id})

    interfaces =
      Enum.map(payloads, fn payload ->
        interface_write(
          payload.interface_id,
          payload.device_id,
          payload.if_name,
          payload.if_index
        )
      end)

    persist(fn ->
      with :ok <- upsert_device_graphs(devices, interfaces) do
        upsert_interface_prefixes(payloads)
      end
    end)
  end

  @doc false
  @spec extract_interface_prefixes([map()]) :: %{
          prefixes: [%{cidr: String.t(), family: String.t()}],
          attachments: [{String.t(), String.t()}]
        }
  def extract_interface_prefixes(payloads) when is_list(payloads) do
    {prefixes_rev, _prefix_seen, attachments_rev, _attach_seen} =
      Enum.reduce(payloads, {[], MapSet.new(), [], MapSet.new()}, fn payload, acc ->
        interface_id = payload[:interface_id] || payload["interface_id"]

        if is_binary(interface_id) and interface_id != "" do
          payload
          |> raw_ip_candidates()
          |> Enum.reduce(acc, fn raw, {p_acc, p_seen, a_acc, a_seen} ->
            case normalize_routable_cidr(raw) do
              {:ok, %{cidr: cidr} = prefix} ->
                {p_acc, p_seen} =
                  if MapSet.member?(p_seen, cidr) do
                    {p_acc, p_seen}
                  else
                    {[prefix | p_acc], MapSet.put(p_seen, cidr)}
                  end

                pair = {interface_id, cidr}

                {a_acc, a_seen} =
                  if MapSet.member?(a_seen, pair) do
                    {a_acc, a_seen}
                  else
                    {[pair | a_acc], MapSet.put(a_seen, pair)}
                  end

                {p_acc, p_seen, a_acc, a_seen}

              :skip ->
                {p_acc, p_seen, a_acc, a_seen}
            end
          end)
        else
          acc
        end
      end)

    %{
      prefixes: Enum.reverse(prefixes_rev),
      attachments: Enum.reverse(attachments_rev)
    }
  end

  @doc false
  @spec normalize_routable_cidr(term()) ::
          {:ok, %{cidr: String.t(), family: String.t()}} | :skip
  def normalize_routable_cidr(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      :skip
    else
      {ip_part, prefix_len} = split_ip_and_len(trimmed)
      clean_ip = ip_part |> String.split("%", parts: 2) |> hd() |> String.trim()

      with true <- Address.classify(clean_ip) in [:global, :private, :unique_local],
           {:ok, parsed} <- :inet.parse_address(String.to_charlist(clean_ip)),
           {:ok, family, normalized_ip, effective_len} <-
             canonical_ip_and_len(parsed, prefix_len) do
        {:ok, %{cidr: mask_cidr(normalized_ip, family, effective_len), family: family}}
      else
        _ -> :skip
      end
    end
  end

  def normalize_routable_cidr(_), do: :skip

  defp upsert_interface_prefixes(payloads) do
    %{prefixes: prefixes, attachments: attachments} = extract_interface_prefixes(payloads)

    if prefixes == [] do
      :ok
    else
      with :ok <- upsert_prefixes_batch(prefixes) do
        attach_prefixes_batch(attachments)
      end
    end
  end

  defp upsert_prefixes_batch(prefixes) do
    Enum.reduce_while(prefixes, :ok, fn prefix, :ok ->
      case Dgraph.upsert_prefix(prefix) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp attach_prefixes_batch(attachments) do
    Enum.reduce_while(attachments, :ok, fn {interface_id, cidr}, :ok ->
      case Dgraph.attach_prefix(interface_id, cidr) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp raw_ip_candidates(payload) do
    ips =
      case payload[:ip_addresses] || payload["ip_addresses"] do
        list when is_list(list) -> list
        _ -> []
      end

    cidrs =
      case payload[:ip_cidrs] || payload["ip_cidrs"] do
        list when is_list(list) -> list
        str when is_binary(str) -> String.split(str, ",", trim: true)
        _ -> []
      end

    ips ++ cidrs
  end

  defp split_ip_and_len(value) do
    case String.split(value, "/", parts: 2) do
      [ip] -> {ip, nil}
      [ip, len_str] -> {ip, parse_prefix_len(len_str)}
    end
  end

  defp parse_prefix_len(len_str) do
    case Integer.parse(String.trim(len_str)) do
      {n, ""} -> n
      _ -> :invalid
    end
  end

  defp canonical_ip_and_len({0, 0, 0, 0, 0, 0xFFFF, gh, ij}, len) do
    v4 = {gh >>> 8, gh &&& 0xFF, ij >>> 8, ij &&& 0xFF}
    canonical_ip_and_len(v4, len)
  end

  defp canonical_ip_and_len({_a, _b, _c, _d} = v4, nil), do: {:ok, "ipv4", v4, 32}

  defp canonical_ip_and_len({_a, _b, _c, _d} = v4, len)
       when is_integer(len) and len >= 1 and len <= 32,
       do: {:ok, "ipv4", v4, len}

  defp canonical_ip_and_len(v6, nil) when tuple_size(v6) == 8, do: {:ok, "ipv6", v6, 128}

  defp canonical_ip_and_len(v6, len)
       when tuple_size(v6) == 8 and is_integer(len) and len >= 1 and len <= 128,
       do: {:ok, "ipv6", v6, len}

  defp canonical_ip_and_len(_ip, _len), do: :error

  defp mask_cidr({a, b, c, d}, "ipv4", len) do
    int32 = a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d
    mask = bnot((1 <<< (32 - len)) - 1) &&& 0xFFFF_FFFF
    net = int32 &&& mask

    masked =
      {net >>> 24 &&& 0xFF, net >>> 16 &&& 0xFF, net >>> 8 &&& 0xFF, net &&& 0xFF}

    "#{:inet.ntoa(masked)}/#{len}"
  end

  defp mask_cidr(v6, "ipv6", len) do
    int128 =
      v6
      |> Tuple.to_list()
      |> Enum.reduce(0, fn word, acc -> acc <<< 16 ||| word end)

    all_ones = (1 <<< 128) - 1
    mask = bnot((1 <<< (128 - len)) - 1) &&& all_ones
    net = int128 &&& mask

    for_result =
      for shift <- [112, 96, 80, 64, 48, 32, 16, 0] do
        net >>> shift &&& 0xFFFF
      end

    masked = List.to_tuple(for_result)

    "#{:inet.ntoa(masked)}/#{len}"
  end

  @doc """
  Project config-declared interface and Prefix facts. Does not upsert
  canonical or CONNECTS_TO edges, so mapper `direct-physical` backbone
  is left untouched.
  """
  @spec project_config_facts(map()) :: :ok
  def project_config_facts(payloads) when is_map(payloads) do
    maybe(fn ->
      device_uid = payloads[:device_uid] || payloads[:device_id]
      revision_id = payloads[:revision_id]

      with :ok <-
             Dgraph.upsert_device(%{
               id: device_uid,
               config_revision_id: revision_id && to_string(revision_id)
             }),
           :ok <- upsert_config_interfaces(payloads[:interfaces] || []) do
        upsert_config_prefixes(payloads[:prefixes] || [])
      end
    end)
  end

  @doc """
  Project classified mapper links, each a `{payload, relation}` pair. Two
  Dgraph requests cover the whole batch: one writes every endpoint device once
  with the interfaces the links name, and one writes every edge.

  Returns `{:error, reason}` when a request fails, so the projection job
  retries it. A device or edge skipped because its identity is missing or
  ambiguous is logged and does not fail the batch.
  """
  @spec upsert_links([{map(), String.t()}]) :: :ok | {:error, term()}
  def upsert_links([]), do: :ok

  def upsert_links(projected) when is_list(projected) do
    payloads = Enum.map(projected, &elem(&1, 0))

    devices =
      Enum.flat_map(payloads, fn payload ->
        [
          %{id: payload.local_device_id, ip: payload.local_device_ip},
          %{
            id: payload.neighbor_device_id,
            ip: payload.neighbor_ip,
            hostname: payload.neighbor_name
          }
        ]
      end)

    interfaces =
      payloads
      |> Enum.flat_map(fn payload ->
        [
          interface_write(
            payload.local_interface_id,
            payload.local_device_id,
            payload.local_if_name,
            payload.local_if_index
          ),
          interface_write(
            payload.neighbor_interface_id,
            payload.neighbor_device_id,
            payload.neighbor_port_name,
            nil
          )
        ]
      end)
      |> Enum.reject(&is_nil(&1.key))

    edges = Enum.map(projected, fn {payload, relation} -> mapper_edge(payload, relation) end)

    persist(fn ->
      with :ok <- upsert_device_graphs(devices, interfaces) do
        report_skipped(Dgraph.upsert_edges(edges), "edges")
      end
    end)
  end

  # Devices and interfaces repeat across a batch (every link of a switch names
  # it). Writing them one call at a time left each field at the last non-nil
  # value written, so merge repeats the same way before the single request.
  defp upsert_device_graphs(devices, interfaces) do
    report_skipped(
      Dgraph.upsert_device_graphs(merge_by(devices, :id), merge_by(interfaces, :key)),
      "devices"
    )
  end

  defp merge_by(writes, key) do
    {merged, order} =
      Enum.reduce(writes, {%{}, []}, fn write, {merged, order} ->
        id = Map.fetch!(write, key)

        case merged do
          %{^id => earlier} -> {Map.put(merged, id, Map.merge(earlier, write, &later/3)), order}
          _ -> {Map.put(merged, id, write), [id | order]}
        end
      end)

    order |> Enum.reverse() |> Enum.map(&Map.fetch!(merged, &1))
  end

  defp later(_field, earlier, nil), do: earlier
  defp later(_field, _earlier, value), do: value

  defp report_skipped({:ok, []}, _what), do: :ok

  defp report_skipped({:ok, skipped}, what) when is_list(skipped) do
    Logger.warning(
      "Dgraph topology projection skipped #{length(skipped)} #{what} whose identity is " <>
        "missing or ambiguous: #{inspect(Enum.take(skipped, 5))}"
    )

    :ok
  end

  defp report_skipped(other, _what), do: other

  defp interface_write(key, device_id, name, index) do
    %{key: key, device_id: device_id, name: name, if_index: int_or_nil(index)}
  end

  defp mapper_edge(payload, relation) do
    %{
      source: payload.local_device_id,
      target: payload.neighbor_device_id,
      kind: edge_kind(relation),
      protocol: payload.protocol || "unknown",
      evidence_class: payload.evidence_class || "direct",
      ingestor: "mapper_topology_v1",
      if_name_ab: payload.local_if_name,
      if_name_ba: payload.neighbor_port_name,
      if_index_ab: int_or_nil(payload.local_if_index),
      if_index_ba: 0,
      confidence_tier: payload.confidence_tier,
      last_seen: normalize_rfc3339_observed_at(payload.observed_at)
    }
  end

  @doc "Project a device's management relationship as `MANAGED_BY` and its inverse `MANAGES`."
  @spec upsert_managed_by(String.t(), String.t()) :: :ok
  def upsert_managed_by(child, mgmt) when is_binary(child) and is_binary(mgmt) do
    observed_at = now_rfc3339()

    maybe(fn ->
      with :ok <- Dgraph.upsert_device(%{id: child}),
           :ok <- Dgraph.upsert_device(%{id: mgmt}),
           :ok <- Dgraph.upsert_edge(management_edge(child, mgmt, :managed_by, observed_at)) do
        Dgraph.upsert_edge(management_edge(mgmt, child, :manages, observed_at))
      end
    end)
  end

  defp management_edge(source, target, kind, observed_at) do
    %{
      source: source,
      target: target,
      kind: kind,
      protocol: "management",
      evidence_class: "managed-by",
      ingestor: "management_device_v1",
      telemetry_eligible: false,
      last_seen: observed_at
    }
  end

  @doc """
  Project a batch of authoritative virtualization guest/host relationships
  (both `HOSTED_ON` and `CONTAINS` twins) to Dgraph.

  All unique endpoint devices are ensured in one `upsert_device_graphs` call
  and the edge pairs are replaced in chunked atomic Dgraph transactions rather
  than six round trips per guest.
  """
  @spec upsert_hosted_containment_links([map()]) :: :ok | {:error, term()}
  def upsert_hosted_containment_links([]), do: :ok

  def upsert_hosted_containment_links(payloads) when is_list(payloads) do
    if Enum.all?(payloads, &valid_hosted_link?/1) do
      devices =
        Enum.flat_map(payloads, fn %{guest_device_id: guest, host_device_id: host} ->
          [%{id: guest}, %{id: host}]
        end)

      edges = Enum.map(payloads, &hosted_edge/1)

      persist(fn ->
        with :ok <- upsert_device_graphs(devices, []) do
          Dgraph.replace_hosted_containment_edges(edges)
        end
      end)
    else
      {:error, :invalid_hosted_link}
    end
  end

  defp valid_hosted_link?(%{guest_device_id: guest, host_device_id: host})
       when is_binary(guest) and is_binary(host) and guest != host, do: true

  defp valid_hosted_link?(_), do: false

  @default_hosted_ingestor "hypervisor_enrichment_v1"
  @default_hosted_protocol "virtualization_inventory"

  defp hosted_edge(%{guest_device_id: guest, host_device_id: host} = payload) do
    %{
      source: guest,
      target: host,
      kind: :hosted_on,
      protocol: payload_string(payload, :protocol, @default_hosted_protocol),
      evidence_class: "hosted-virtual",
      ingestor: payload_string(payload, :ingestor, @default_hosted_ingestor),
      telemetry_eligible: false,
      last_seen: payload[:observed_at]
    }
  end

  defp contained_edge(%{guest_device_id: guest, host_device_id: host} = payload) do
    %{
      source: host,
      target: guest,
      kind: :contains,
      protocol: payload_string(payload, :protocol, @default_hosted_protocol),
      evidence_class: "hosted-virtual",
      ingestor: payload_string(payload, :ingestor, @default_hosted_ingestor),
      telemetry_eligible: false,
      last_seen: payload[:observed_at]
    }
  end

  defp payload_string(payload, key, default) do
    case Map.get(payload, key) do
      value when is_binary(value) and value != "" -> value
      _ -> default
    end
  end

  @doc "Project an authoritative hosted guest/host relationship to Dgraph."
  @spec upsert_hosted_link(map()) :: :ok | {:error, term()}
  def upsert_hosted_link(%{guest_device_id: guest, host_device_id: host} = payload)
      when is_binary(guest) and is_binary(host) and guest != host do
    persist(fn ->
      with :ok <- Dgraph.upsert_device(%{id: guest}),
           :ok <- Dgraph.upsert_device(%{id: host}) do
        Dgraph.replace_hosted_edge(hosted_edge(payload))
      end
    end)
  end

  def upsert_hosted_link(_payload), do: {:error, :invalid_hosted_link}

  def retire_hosted_link(source, target, observed_at, ingestor \\ @default_hosted_ingestor) do
    persist(fn -> Dgraph.retire_hosted_edge(source, target, observed_at, ingestor) end)
  end

  @doc "Project an authoritative hosted containment relationship to Dgraph."
  @spec upsert_contained_link(map()) :: :ok | {:error, term()}
  def upsert_contained_link(%{guest_device_id: guest, host_device_id: host} = payload)
      when is_binary(guest) and is_binary(host) and guest != host do
    persist(fn ->
      with :ok <- Dgraph.upsert_device(%{id: guest}),
           :ok <- Dgraph.upsert_device(%{id: host}) do
        Dgraph.replace_contained_edge(contained_edge(payload))
      end
    end)
  end

  def upsert_contained_link(_payload), do: {:error, :invalid_contained_link}

  def retire_contained_link(source, target, observed_at, ingestor \\ @default_hosted_ingestor) do
    persist(fn -> Dgraph.retire_contained_edge(source, target, observed_at, ingestor) end)
  end

  defp persist(fun) when is_function(fun, 0) do
    if Store.writable?() do
      case fun.() do
        :ok -> :ok
        {:ok, _} -> :ok
        {:error, _reason} = error -> error
        other -> {:error, {:unexpected_dgraph_result, other}}
      end
    else
      :ok
    end
  rescue
    exception -> {:error, exception}
  end

  @spec upsert_risk_summary(String.t(), map()) :: :ok
  def upsert_risk_summary(device_uid, summary) when is_binary(device_uid) and is_map(summary) do
    maybe(fn ->
      Dgraph.upsert_device(%{
        id: device_uid,
        pkg_worst_severity: summary[:pkg_worst_severity] || summary["pkg_worst_severity"],
        pkg_critical_count: summary[:pkg_critical_count] || summary["pkg_critical_count"],
        pkg_kev_count: summary[:pkg_kev_count] || summary["pkg_kev_count"],
        pkg_has_unpatched_rce:
          summary[:pkg_has_unpatched_rce] || summary["pkg_has_unpatched_rce"],
        pkg_risk_summary_at: summary[:pkg_risk_summary_at] || summary["pkg_risk_summary_at"]
      })
    end)
  end

  @doc """
  Delete Dgraph edges of `kinds` last seen before `cutoff`.

  Each caller owns its kind set: the mapper evidence prune and the MTR path
  prune delete different relationship types on different schedules.
  """
  @spec prune_stale(String.t(), [String.t()]) :: :ok
  def prune_stale(cutoff, kinds) when is_binary(cutoff) and is_list(kinds) do
    maybe(fn ->
      case Dgraph.prune_stale(cutoff, kinds) do
        {:ok, _count} -> :ok
        other -> other
      end
    end)
  end

  @spec upsert_mtr_path(map()) :: :ok
  def upsert_mtr_path(attrs) when is_map(attrs) do
    maybe(fn ->
      source = Map.fetch!(attrs, :from_id)
      target = Map.fetch!(attrs, :to_id)
      from_kind = Map.get(attrs, :from_kind, :device)
      to_kind = Map.get(attrs, :to_kind, :device)

      with :ok <- upsert_mtr_node(from_kind, source),
           :ok <- upsert_mtr_node(to_kind, target) do
        Dgraph.upsert_mtr_path(%{
          source: source,
          target: target,
          kind: :mtr_path,
          protocol: "mtr",
          evidence_class: "path",
          ingestor: "mtr_path_v1",
          agent_id: Map.get(attrs, :agent_id),
          last_seen: normalize_rfc3339_observed_at(Map.get(attrs, :observed_at)),
          mtr: Map.get(attrs, :mtr)
        })
      end
    end)
  end

  @spec projection_relation(map()) :: String.t()
  def projection_relation(payload) when is_map(payload) do
    Projection.evidence_relation_type(payload)
  end

  defp normalize_rfc3339_observed_at(%DateTime{} = dt) do
    dt
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  defp normalize_rfc3339_observed_at(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, dt, _} ->
        dt
        |> DateTime.truncate(:second)
        |> DateTime.to_iso8601()

      _ ->
        now_rfc3339()
    end
  end

  defp normalize_rfc3339_observed_at(_), do: now_rfc3339()

  defp now_rfc3339 do
    DateTime.utc_now()
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  defp upsert_mtr_node(:hop, ip) when is_binary(ip), do: Dgraph.upsert_hop(%{ip: ip})
  defp upsert_mtr_node(_, id) when is_binary(id), do: Dgraph.upsert_device(%{id: id})
  defp upsert_mtr_node(_, _), do: :ok

  defp edge_kind("CONNECTS_TO"), do: :connects_to
  defp edge_kind("CANONICAL_TOPOLOGY"), do: :canonical_topology
  defp edge_kind("LOGICAL_PEER"), do: :logical_peer
  defp edge_kind("HOSTED_ON"), do: :hosted_on
  defp edge_kind("CONTAINS"), do: :contains
  defp edge_kind("INFERRED_TO"), do: :inferred_to
  defp edge_kind("ATTACHED_TO"), do: :attached_to
  defp edge_kind("OBSERVED_TO"), do: :observed_to
  defp edge_kind("MTR_PATH"), do: :mtr_path
  defp edge_kind("CONFIG_DECLARED"), do: :config_declared
  defp edge_kind("MANAGED_BY"), do: :managed_by
  defp edge_kind("MANAGES"), do: :manages
  defp edge_kind(_), do: :inferred_to

  defp int_or_nil(value) when is_integer(value), do: value

  defp int_or_nil(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, _} -> int
      :error -> nil
    end
  end

  defp int_or_nil(_), do: nil

  defp upsert_config_interfaces(interfaces) do
    Enum.reduce_while(interfaces, :ok, fn iface, :ok ->
      result =
        Dgraph.upsert_interface(%{
          key: iface.interface_id,
          device_id: iface.device_id,
          name: iface.if_name,
          if_index: int_or_nil(iface[:if_index])
        })

      case result do
        :ok -> {:cont, :ok}
        other -> {:halt, other}
      end
    end)
  end

  defp upsert_config_prefixes(prefixes) do
    Enum.reduce_while(prefixes, :ok, fn prefix, :ok ->
      result =
        with :ok <- Dgraph.upsert_prefix(%{cidr: prefix.cidr, family: prefix.family}) do
          Dgraph.attach_prefix(prefix.interface_id, prefix.cidr)
        end

      case result do
        :ok -> {:cont, :ok}
        other -> {:halt, other}
      end
    end)
  end

  defp maybe(fun) when is_function(fun, 0) do
    if Store.writable?() do
      try do
        case fun.() do
          :ok ->
            :ok

          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("Dgraph topology persist failed: #{inspect(reason)}")
            :ok
        end
      rescue
        exception ->
          Logger.warning("Dgraph topology persist raised: #{inspect(exception)}")
          :ok
      end
    else
      :ok
    end
  end
end

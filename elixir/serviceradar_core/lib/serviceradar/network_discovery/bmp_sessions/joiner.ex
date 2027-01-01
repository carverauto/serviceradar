defmodule ServiceRadar.NetworkDiscovery.BmpSessions.Joiner do
  @moduledoc """
  Joins BMP peer sessions to inventory devices and egress interfaces.

  - Router address (`router_ip`) joins to the unique active (`deleted_at IS NULL`)
    device owning that IP (via `ocsf_devices.ip` or a discovered interface address).
    When more than one active device owns `router_ip`, the join records
    `interface_join_status = "router_ambiguous"` and the sorted candidate
    `device_uid`s rather than guessing.
  - Peer address (`peer_ip`) joins to the unique interface on that device whose
    configured subnet CIDR contains `peer_ip`. When more than one interface subnet
    contains `peer_ip`, the join records `interface_join_status = "ambiguous"` and
    the sorted candidate `interface_uid`s rather than guessing.
  """

  import Bitwise
  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.NetworkDiscovery.BmpSessions.PeerSession
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Projector
  alias ServiceRadar.Repo
  alias ServiceRadar.Routing.BgpPrecedence

  require Logger

  @type join_result :: %{
          device_uid: String.t() | nil,
          interface_uid: String.t() | nil,
          interface_join_status: String.t(),
          interface_join_candidates: [String.t()]
        }

  @type interface_info :: %{
          required(:interface_uid) => String.t(),
          optional(:ip_addresses) => [String.t()] | nil,
          optional(:metadata) => map() | nil
        }

  @type router_resolution :: {:ok, String.t()} | {:ambiguous, [String.t()]} | :not_found

  @type router_join_context ::
          {:ok, String.t(), [interface_info()]} | {:ambiguous, [String.t()]} | :not_found

  @doc """
  Canonicalizes an IP address string, unwrapping IPv4-mapped IPv6 (`::ffff:a.b.c.d`)
  to canonical IPv4 and stripping zone identifiers or prefix suffixes.
  """
  @spec canonical_ip(term()) :: String.t() | nil
  def canonical_ip(value) when is_binary(value) do
    bare =
      value
      |> String.trim()
      |> String.split("%", parts: 2)
      |> hd()
      |> String.split("/", parts: 2)
      |> hd()
      |> String.trim()

    case parse_ip_tuple(bare) do
      {:ok, tuple} -> tuple |> :inet.ntoa() |> to_string()
      :error -> nil
    end
  end

  def canonical_ip(_), do: nil

  @doc """
  Extracts explicit IPv4 and IPv6 subnet CIDRs from a single interface's
  `ip_addresses` list and `metadata` map (`"ip_cidrs"`, `"cidr"`, `"subnet"`).

  Prefix length `/0` is excluded so a default route never matches every peer.
  """
  @spec interface_subnets(interface_info()) :: [String.t()]
  def interface_subnets(interface) when is_map(interface) do
    ips = List.wrap(Map.get(interface, :ip_addresses) || Map.get(interface, "ip_addresses"))
    meta = Map.get(interface, :metadata) || Map.get(interface, "metadata") || %{}

    raw_tokens =
      Enum.flat_map(ips, &split_cidr_tokens/1) ++
        explicit_cidrs_from_metadata(meta)

    raw_tokens
    |> Enum.filter(&valid_subnet_cidr?/1)
    |> Enum.uniq()
  end

  def interface_subnets(_), do: []

  @doc """
  Returns `true` when `cidr` is a valid non-`/0` IPv4 or IPv6 subnet CIDR
  whose address range contains `peer_ip`.
  """
  @spec cidr_contains_ip?(String.t(), String.t()) :: boolean()
  def cidr_contains_ip?(cidr, peer_ip) when is_binary(cidr) and is_binary(peer_ip) do
    with {:ok, cidr_family, net_int, prefix_len, bits} <- parse_cidr_int(cidr),
         {:ok, ip_family, ip_int, ^bits} <- parse_ip_int(peer_ip),
         true <- cidr_family == ip_family do
      shift = bits - prefix_len
      ip_int >>> shift == net_int >>> shift
    else
      _ -> false
    end
  end

  def cidr_contains_ip?(_, _), do: false

  @doc """
  Pure interface subnet join for a single `peer_ip` against a device's interfaces.

  Returns:
  - `%{interface_uid: uid, interface_join_status: "matched", interface_join_candidates: []}`
    when exactly one interface carries a subnet containing `peer_ip`;
  - `%{interface_uid: nil, interface_join_status: "ambiguous", interface_join_candidates: uids}`
    when more than one interface matches (never guesses);
  - `%{interface_uid: nil, interface_join_status: "unmatched", interface_join_candidates: []}`
    when no interface matches.
  """
  @spec match_peer_interface(String.t() | nil, [interface_info()]) :: %{
          interface_uid: String.t() | nil,
          interface_join_status: String.t(),
          interface_join_candidates: [String.t()]
        }
  def match_peer_interface(peer_ip, interfaces) when is_binary(peer_ip) and is_list(interfaces) do
    case canonical_ip(peer_ip) do
      nil ->
        unmatched_interface()

      clean_peer ->
        matches =
          interfaces
          |> Enum.filter(fn iface ->
            iface
            |> interface_subnets()
            |> Enum.any?(&cidr_contains_ip?(&1, clean_peer))
          end)
          |> Enum.map(&(Map.get(&1, :interface_uid) || Map.get(&1, "interface_uid")))
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()
          |> Enum.sort()

        case matches do
          [] ->
            unmatched_interface()

          [uid] ->
            %{
              interface_uid: uid,
              interface_join_status: "matched",
              interface_join_candidates: []
            }

          candidates ->
            %{
              interface_uid: nil,
              interface_join_status: "ambiguous",
              interface_join_candidates: candidates
            }
        end
    end
  end

  def match_peer_interface(_, _), do: unmatched_interface()

  @doc """
  Resolves a BMP session's `(router_ip, peer_ip)` against current CNPG inventory.
  """
  @spec resolve_join(String.t(), String.t()) :: join_result()
  def resolve_join(router_ip, peer_ip) when is_binary(router_ip) and is_binary(peer_ip) do
    router_ip
    |> load_router_join_context()
    |> join_with_context(peer_ip)
  end

  def resolve_join(_, _), do: unmatched_join()

  @doc """
  Loads the resolved router device (or ambiguity candidates) and its discovered
  interfaces once so multiple peer events for the same router can be joined
  without repeated DB lookups.
  """
  @spec load_router_join_context(String.t()) :: router_join_context()
  def load_router_join_context(router_ip) when is_binary(router_ip) do
    case resolve_router_device(router_ip) do
      {:ok, device_uid} -> {:ok, device_uid, load_device_interfaces(device_uid)}
      {:ambiguous, candidates} -> {:ambiguous, candidates}
      :not_found -> :not_found
    end
  end

  def load_router_join_context(_), do: :not_found

  @doc """
  Computes the peer interface join using a previously loaded router join context.
  """
  @spec join_with_context(router_join_context(), String.t()) :: join_result()
  def join_with_context({:ok, device_uid, interfaces}, peer_ip)
      when is_binary(device_uid) and is_list(interfaces) and is_binary(peer_ip) do
    Map.put(match_peer_interface(peer_ip, interfaces), :device_uid, device_uid)
  end

  def join_with_context({:ambiguous, candidates}, _peer_ip) when is_list(candidates) do
    %{
      device_uid: nil,
      interface_uid: nil,
      interface_join_status: "router_ambiguous",
      interface_join_candidates: candidates
    }
  end

  def join_with_context(_, _), do: unmatched_join()

  @doc """
  Resolves `router_ip` to active (`deleted_at IS NULL`) inventory devices.

  Returns `{:ok, uid}` when unique, `{:ambiguous, sorted_uids}` when multiple
  active devices own `router_ip`, or `:not_found` when none match.
  """
  @spec resolve_router_device(String.t()) :: router_resolution()
  def resolve_router_device(router_ip) when is_binary(router_ip) do
    case canonical_ip(router_ip) do
      nil ->
        :not_found

      clean_ip ->
        case query_device_uids_by_primary_ip(clean_ip) do
          {:ok, uid} -> {:ok, uid}
          {:ambiguous, candidates} -> {:ambiguous, candidates}
          :not_found -> query_device_uids_by_interface_ip(clean_ip)
        end
    end
  end

  def resolve_router_device(_), do: :not_found

  @doc """
  Loads the current discovered interfaces for a single device UID.
  """
  @spec load_device_interfaces(String.t()) :: [interface_info()]
  def load_device_interfaces(device_uid) when is_binary(device_uid) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT DISTINCT ON (interface_uid)
          interface_uid,
          COALESCE(ip_addresses, ARRAY[]::text[]),
          COALESCE(metadata, '{}'::jsonb)
        FROM platform.discovered_interfaces
        WHERE device_id = $1
        ORDER BY interface_uid, timestamp DESC
        """,
        [device_uid]
      )

    Enum.map(rows, fn [interface_uid, ip_addresses, metadata] ->
      %{
        interface_uid: interface_uid,
        ip_addresses: ip_addresses || [],
        metadata: metadata || %{}
      }
    end)
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @doc """
  Re-joins stored BMP peer sessions that belong to any device in `device_uids`
  or whose `router_ip` matches an address owned by those devices.

  Triggers egress stitch reconciliation after commit for any device whose
  `(device_uid, interface_uid, peer_asn)` edge set changed.
  """
  @spec reconcile_for_devices([String.t()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def reconcile_for_devices(device_uids, opts \\ [])
      when is_list(device_uids) and is_list(opts) do
    uids =
      device_uids
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    if uids == [] or Process.whereis(Repo) == nil do
      {:ok, 0}
    else
      reconcile_sessions(
        fn ->
          device_ips = load_device_ips(uids)
          sessions_for_devices_query(uids, device_ips)
        end,
        opts
      )
    end
  end

  @doc """
  Re-joins all stored BMP peer sessions that currently lack a matched device or
  interface join, or still reference a merged device tombstone.
  """
  @spec reconcile_unmatched(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def reconcile_unmatched(opts \\ []) when is_list(opts) do
    query =
      from(s in PeerSession,
        where:
          is_nil(s.device_uid) or
            s.interface_join_status != "matched" or
            fragment(
              """
              EXISTS (
                SELECT 1 FROM platform.ocsf_devices d
                WHERE d.uid = ? AND d.deleted_at IS NOT NULL AND d.deleted_reason = 'merged'
              )
              """,
              s.device_uid
            )
      )

    reconcile_sessions(fn -> query end, opts)
  end

  defp reconcile_sessions(query_fun, opts) when is_function(query_fun, 0) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()

    result =
      Repo.transaction(fn ->
        initial_sessions = Repo.all(query_fun.())

        if initial_sessions == [] do
          {0, []}
        else
          router_ips = Enum.map(initial_sessions, & &1.router_ip)
          session_ids = Enum.map(initial_sessions, & &1.id)
          Projector.lock_routers(router_ips)

          sessions =
            Repo.all(
              from(s in PeerSession,
                where: s.id in ^session_ids,
                order_by: [asc: s.router_ip, asc: s.id]
              )
            )

          if sessions == [] do
            {0, []}
          else
            reconcile_session_list(sessions, now)
          end
        end
      end)

    case result do
      {:ok, {updated_count, devices_to_reconcile}} ->
        Projector.dispatch_egress_reconciles(devices_to_reconcile, opts)
        {:ok, updated_count}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error ->
      Logger.debug("BMP session inventory re-join skipped: #{Exception.message(error)}")
      {:error, error}
  end

  defp sessions_for_devices_query(uids, []) do
    from(s in PeerSession,
      where:
        s.device_uid in ^uids or
          (s.interface_join_status == "router_ambiguous" and
             fragment("? && ?::text[]", s.interface_join_candidates, ^uids))
    )
  end

  defp sessions_for_devices_query(uids, device_ips) do
    from(s in PeerSession,
      where:
        s.device_uid in ^uids or
          s.router_ip in ^device_ips or
          (s.interface_join_status == "router_ambiguous" and
             fragment("? && ?::text[]", s.interface_join_candidates, ^uids))
    )
  end

  defp load_device_ips(uids) do
    primary_ips =
      case Repo.query(
             """
             SELECT ip
             FROM platform.ocsf_devices
             WHERE uid = ANY($1) AND deleted_at IS NULL AND ip IS NOT NULL
             """,
             [uids]
           ) do
        {:ok, %{rows: rows}} -> Enum.map(rows, fn [ip] -> ip end)
        _ -> []
      end

    interface_ips =
      case Repo.query(
             """
             SELECT device_ip, COALESCE(ip_addresses, ARRAY[]::text[])
             FROM platform.discovered_interfaces
             WHERE device_id = ANY($1)
             """,
             [uids]
           ) do
        {:ok, %{rows: rows}} ->
          Enum.flat_map(rows, fn [device_ip, ip_addresses] ->
            [device_ip | List.wrap(ip_addresses)]
          end)

        _ ->
          []
      end

    (primary_ips ++ interface_ips)
    |> Enum.flat_map(&extract_canonical_ips/1)
    |> Enum.uniq()
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp extract_canonical_ips(value) when is_binary(value) do
    value
    |> String.split([",", " "], trim: true)
    |> Enum.map(&canonical_ip/1)
    |> Enum.reject(&is_nil/1)
  end

  defp extract_canonical_ips(_), do: []

  defp reconcile_session_list(sessions, now) do
    router_cache =
      sessions
      |> Enum.map(& &1.router_ip)
      |> Enum.uniq()
      |> Map.new(&{&1, resolve_router_device(&1)})

    interface_cache =
      router_cache
      |> Map.values()
      |> Enum.flat_map(fn
        {:ok, device_uid} -> [device_uid]
        _ -> []
      end)
      |> Enum.uniq()
      |> Map.new(&{&1, load_device_interfaces(&1)})

    {updated_count, changed_edges, changed_canonical_identities} =
      Enum.reduce(sessions, {0, [], []}, fn session, {count, edges_acc, canonical_acc} ->
        new_join = compute_cached_join(session, router_cache, interface_cache)

        if join_changed?(session, new_join) do
          Repo.update_all(from(s in PeerSession, where: s.id == ^session.id),
            set: [
              device_uid: new_join.device_uid,
              interface_uid: new_join.interface_uid,
              interface_join_status: new_join.interface_join_status,
              interface_join_candidates: new_join.interface_join_candidates,
              updated_at: now
            ]
          )

          old_edge = edge_tuple(session.device_uid, session.interface_uid, session.peer_asn)
          new_edge = edge_tuple(new_join.device_uid, new_join.interface_uid, session.peer_asn)

          next_edges =
            if old_edge == new_edge do
              edges_acc
            else
              [old_edge, new_edge]
              |> Enum.reject(&is_nil/1)
              |> Kernel.++(edges_acc)
            end

          old_dev = canonical_bmp_device_uid(session.device_uid, session.router_ip)
          new_dev = canonical_bmp_device_uid(new_join.device_uid, session.router_ip)

          next_canonical =
            if old_dev == new_dev do
              canonical_acc
            else
              vrf = BgpPrecedence.bmp_vrf(session.peer_distinguisher)
              [{old_dev, vrf, session.peer_ip}, {new_dev, vrf, session.peer_ip} | canonical_acc]
            end

          {count + 1, next_edges, next_canonical}
        else
          {count, edges_acc, canonical_acc}
        end
      end)

    case BgpPrecedence.reconcile_bmp_identities(changed_canonical_identities,
           repo: Repo,
           now: now
         ) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end

    devices =
      changed_edges
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()

    {updated_count, devices}
  end

  defp canonical_bmp_device_uid(device_uid, _router_ip)
       when is_binary(device_uid) and device_uid != "", do: device_uid

  defp canonical_bmp_device_uid(_device_uid, router_ip), do: router_ip

  defp compute_cached_join(session, router_cache, interface_cache) do
    case Map.get(router_cache, session.router_ip) do
      {:ok, device_uid} ->
        interfaces = Map.get(interface_cache, device_uid, [])
        join_with_context({:ok, device_uid, interfaces}, session.peer_ip)

      {:ambiguous, candidates} ->
        join_with_context({:ambiguous, candidates}, session.peer_ip)

      _ ->
        unmatched_join()
    end
  end

  defp join_changed?(session, new_join) do
    session.device_uid != new_join.device_uid or
      session.interface_uid != new_join.interface_uid or
      session.interface_join_status != new_join.interface_join_status or
      session.interface_join_candidates != new_join.interface_join_candidates
  end

  defp edge_tuple(device_uid, interface_uid, peer_asn)
       when is_binary(device_uid) and device_uid != "" and is_binary(interface_uid) and
              interface_uid != "" and
              is_integer(peer_asn) do
    {device_uid, interface_uid, peer_asn}
  end

  defp edge_tuple(_, _, _), do: nil

  defp query_device_uids_by_primary_ip(ip) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT uid
        FROM platform.ocsf_devices
        WHERE deleted_at IS NULL AND ip = $1
        ORDER BY uid ASC
        """,
        [ip]
      )

    classify_router_candidates(rows)
  rescue
    _ -> :not_found
  catch
    :exit, _ -> :not_found
  end

  defp query_device_uids_by_interface_ip(ip) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT DISTINCT i.device_id
        FROM platform.discovered_interfaces i
        JOIN platform.ocsf_devices d ON d.uid = i.device_id AND d.deleted_at IS NULL
        WHERE i.device_ip = $1
           OR EXISTS (
             SELECT 1
             FROM unnest(COALESCE(i.ip_addresses, ARRAY[]::text[])) AS addr
             WHERE split_part(split_part(btrim(addr), '%', 1), '/', 1) = $1
           )
        ORDER BY i.device_id ASC
        """,
        [ip]
      )

    classify_router_candidates(rows)
  rescue
    _ -> :not_found
  catch
    :exit, _ -> :not_found
  end

  defp classify_router_candidates(rows) do
    uids =
      rows
      |> Enum.map(fn [uid] -> uid end)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.sort()

    case uids do
      [] -> :not_found
      [uid] -> {:ok, uid}
      candidates -> {:ambiguous, candidates}
    end
  end

  defp unmatched_join do
    %{
      device_uid: nil,
      interface_uid: nil,
      interface_join_status: "unmatched",
      interface_join_candidates: []
    }
  end

  defp unmatched_interface do
    %{
      interface_uid: nil,
      interface_join_status: "unmatched",
      interface_join_candidates: []
    }
  end

  defp explicit_cidrs_from_metadata(metadata) when is_map(metadata) do
    Enum.flat_map(["ip_cidrs", :ip_cidrs, "cidr", :cidr, "subnet", :subnet], fn key ->
      case Map.get(metadata, key) do
        value when is_binary(value) -> split_cidr_tokens(value)
        value when is_list(value) -> Enum.flat_map(value, &split_cidr_tokens/1)
        _ -> []
      end
    end)
  end

  defp explicit_cidrs_from_metadata(_), do: []

  defp split_cidr_tokens(value) when is_binary(value) do
    value
    |> String.split([",", " "], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&String.contains?(&1, "/"))
  end

  defp split_cidr_tokens(_), do: []

  defp valid_subnet_cidr?(token), do: match?({:ok, _, _, _, _}, parse_cidr_int(token))

  defp parse_cidr_int(cidr) when is_binary(cidr) do
    without_zone =
      cidr
      |> String.trim()
      |> String.split("%", parts: 2)
      |> hd()

    with [ip_part, len_part] <- String.split(without_zone, "/", parts: 2),
         {raw_len, ""} <- Integer.parse(String.trim(len_part)),
         {:ok, family, ip_int, bits, mapped?} <- parse_ip_int_with_mapped(ip_part),
         {:ok, len} <- normalize_prefix_len(raw_len, bits, mapped?),
         true <- len >= 1 and len <= bits do
      all_ones = (1 <<< bits) - 1
      mask = bnot((1 <<< (bits - len)) - 1) &&& all_ones
      {:ok, family, ip_int &&& mask, len, bits}
    else
      _ -> :error
    end
  end

  defp parse_cidr_int(_), do: :error

  defp normalize_prefix_len(len, 32, true) when is_integer(len) and len >= 96 and len <= 128,
    do: {:ok, len - 96}

  defp normalize_prefix_len(len, bits, _mapped?)
       when is_integer(len) and len >= 1 and len <= bits, do: {:ok, len}

  defp normalize_prefix_len(_, _, _), do: :error

  defp parse_ip_int(ip_str) when is_binary(ip_str) do
    case parse_ip_int_with_mapped(ip_str) do
      {:ok, family, ip_int, bits, _mapped?} -> {:ok, family, ip_int, bits}
      :error -> :error
    end
  end

  defp parse_ip_int_with_mapped(ip_str) when is_binary(ip_str) do
    bare =
      ip_str
      |> String.trim()
      |> String.split("%", parts: 2)
      |> hd()
      |> String.split("/", parts: 2)
      |> hd()
      |> String.trim()

    case :inet.parse_address(String.to_charlist(bare)) do
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, gh, ij}} ->
        v4 =
          (gh >>> 8) <<< 24 ||| (gh &&& 0xFF) <<< 16 ||| (ij >>> 8) <<< 8 ||| (ij &&& 0xFF)

        {:ok, :ipv4, v4, 32, true}

      {:ok, {a, b, c, d}} ->
        {:ok, :ipv4, a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d, 32, false}

      {:ok, v6} when tuple_size(v6) == 8 ->
        v6_int =
          v6
          |> Tuple.to_list()
          |> Enum.reduce(0, fn word, acc -> acc <<< 16 ||| word end)

        {:ok, :ipv6, v6_int, 128, false}

      _ ->
        :error
    end
  end

  defp parse_ip_tuple(ip_str) when is_binary(ip_str) and ip_str != "" do
    case :inet.parse_address(String.to_charlist(ip_str)) do
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, gh, ij}} ->
        {:ok, {gh >>> 8, gh &&& 0xFF, ij >>> 8, ij &&& 0xFF}}

      {:ok, tuple} ->
        {:ok, tuple}

      _ ->
        :error
    end
  end

  defp parse_ip_tuple(_), do: :error
end

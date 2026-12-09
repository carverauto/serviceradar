defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.ExternalPruneSweep do
  @moduledoc """
  Recurring, throttled, membership-checked online prune sweep for out-of-set
  external Horizon entities (`ext.*` nodes, `prefix.*` records + `iface.prefixes`
  attachments, and external `topo.*` edges).

  Implements Decision 6 and the Online Prune requirement of
  `openspec/changes/narrow-horizon-egress-topology`:

  - Gated on `EgressRolloutGate.prune_sweep_enabled?/1` (requires every serving
    `core` and `web-ng` replica to serve MCP via Horizon AND every serving
    `core` replica to run the egress-only projector).
  - Scans Dgraph in bounded UID-ordered pages across three phases:
    `"external_edges"` -> `"prefixes"` -> `"external_nodes"`.
  - Re-checks egress-set membership at delete time (after reading a page) so an
    entity that becomes eligible mid-pass is never deleted.
  - Defers any lookup-dependent delete (prefixes, prefix attachments, and
    non-upstream ASNs) while the deployment has egress addresses and the Horizon
    egress status lookup has not succeeded for the current inputs.
  - Paces deletes by a configurable per-step delete budget (`:delete_budget`).
  - Persists its watermark in `platform.runtime_topology_projection_meta` under
    `projection_name = "horizon_egress_online_prune"` so a restart resumes the
    in-progress pass without re-scanning deleted ranges.
  - Logs a single summary line at the completion of each pass.
  """

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Dgraph.ExternalTopology
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.EgressRolloutGate
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.HorizonEgressLookup
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.Store
  alias ServiceRadar.Repo

  require Logger

  @projection_name "horizon_egress_online_prune"
  @phases ["external_edges", "prefixes", "external_nodes"]
  @always_out_of_set_node_kinds MapSet.new([
                                  "Vantage",
                                  "TransitRouter",
                                  "IXP",
                                  "Facility",
                                  "AnycastPop",
                                  "SaasTarget"
                                ])
  @always_out_of_set_edge_kinds MapSet.new([
                                  "TRACEROUTE_HOP",
                                  "AS_REL_PROVIDER",
                                  "AS_REL_PEER",
                                  "IXP_MEMBER",
                                  "ANYCAST_SERVES"
                                ])

  @default_page_size 100
  @default_delete_budget 100
  @max_page_size 500

  @type watermark :: %{
          pass_id: pos_integer(),
          phase: String.t(),
          after_uid: non_neg_integer(),
          started_at_ms: integer(),
          scanned: non_neg_integer(),
          deleted_edges: non_neg_integer(),
          deleted_prefixes: non_neg_integer(),
          deleted_nodes: non_neg_integer(),
          kept: non_neg_integer(),
          deferred: non_neg_integer()
        }

  @type step_result ::
          {:in_progress, watermark()}
          | {:pass_complete, map()}
          | {:skipped, :rollout_gate_closed | :graph_store_unavailable}
          | {:error, term()}

  @doc """
  Runs a single bounded, throttled step of the online prune sweep.

  Options:
  - `:page_size` - max items scanned per step (default `#{@default_page_size}`, max `#{@max_page_size}`)
  - `:delete_budget` - max items deleted per step (default `#{@default_delete_budget}`)
  - `:prune_sweep_enabled?` - explicit boolean override for `EgressRolloutGate.prune_sweep_enabled?/1`
  - `:egress_set_loader` - zero-arity function returning `{:ok, egress_set} | {:error, term()}`
  - `:scan_page_fun` - `(phase, after_uid, page_size) -> {:ok, page} | {:error, term()}`
  - `:delete_items_fun` - `(phase, uids) -> {:ok, non_neg_integer()} | {:error, term()}`
  - `:watermark_store` - `%{load: (-> watermark | nil), save: (watermark -> :ok)}`
  - `:force` - bypass `Store.writable?/0` when custom scan/delete functions are injected
  """
  @spec run_step(keyword()) :: step_result()
  def run_step(opts \\ []) when is_list(opts) do
    custom_store? =
      Keyword.has_key?(opts, :scan_page_fun) or Keyword.has_key?(opts, :delete_items_fun)

    cond do
      not EgressRolloutGate.prune_sweep_enabled?(opts) ->
        {:skipped, :rollout_gate_closed}

      not custom_store? and not Keyword.get(opts, :force, false) and not Store.writable?() ->
        {:skipped, :graph_store_unavailable}

      true ->
        execute_step(opts)
    end
  end

  @doc """
  Runs steps until the current pass completes (or `max_steps` is reached).
  Useful for tests and manual verification; background scheduling calls
  `run_step/1` one paced step at a time.
  """
  @spec run_pass(keyword()) ::
          {:pass_complete, map()} | {:in_progress, watermark()} | step_result()
  def run_pass(opts \\ []) when is_list(opts) do
    max_steps = Keyword.get(opts, :max_steps, 1_000)
    do_run_pass(opts, max_steps)
  end

  @doc """
  Classifies a single scanned external prune item against the current egress set
  at delete time (`:keep`, `:delete`, or `:defer`).
  """
  @spec classify_item(map(), map()) :: :keep | :delete | :defer
  def classify_item(item, egress_set) when is_map(item) and is_map(egress_set) do
    phase = get_str(item, :phase)
    kind = get_str(item, :kind)

    case phase do
      "external_edges" -> classify_edge(item, kind, egress_set)
      "prefixes" -> classify_prefix(get_str(item, :entity_id), egress_set)
      "external_nodes" -> classify_node(item, kind, egress_set)
      _ -> :keep
    end
  end

  @doc "Returns a fresh watermark at the start of `pass_id`."
  @spec initial_watermark(pos_integer()) :: watermark()
  def initial_watermark(pass_id \\ 1) when is_integer(pass_id) and pass_id > 0 do
    %{
      pass_id: pass_id,
      phase: "external_edges",
      after_uid: 0,
      started_at_ms: System.system_time(:millisecond),
      scanned: 0,
      deleted_edges: 0,
      deleted_prefixes: 0,
      deleted_nodes: 0,
      kept: 0,
      deferred: 0
    }
  end

  defp do_run_pass(_opts, remaining) when remaining <= 0 do
    {:error, :max_steps_exceeded}
  end

  defp do_run_pass(opts, remaining) do
    case run_step(opts) do
      {:in_progress, _wm} -> do_run_pass(opts, remaining - 1)
      other -> other
    end
  end

  defp execute_step(opts) do
    page_size = opts |> Keyword.get(:page_size, @default_page_size) |> clamp_pos(@max_page_size)
    delete_budget = opts |> Keyword.get(:delete_budget, @default_delete_budget) |> max(1)
    watermark = load_watermark(opts) || initial_watermark(1)
    scan_fun = Keyword.get(opts, :scan_page_fun, &ExternalTopology.scan_external_prune_page/3)

    delete_fun =
      Keyword.get(opts, :delete_items_fun, &ExternalTopology.delete_external_prune_items/2)

    with {:ok, page} <- scan_fun.(watermark.phase, watermark.after_uid, page_size),
         # Re-check egress-set membership at delete time AFTER reading the page.
         {:ok, egress_set} <- load_egress_set(opts) do
      items = page |> get_field(:items, []) |> List.wrap()
      has_more? = get_field(page, :has_more, false) == true
      page_next_uid = get_int(page, :next_after_uid) || watermark.after_uid

      {to_delete, counts, last_processed_uid, truncated_by_budget?} =
        partition_page(items, egress_set, delete_budget, watermark.after_uid)

      case delete_selected(delete_fun, watermark.phase, to_delete) do
        {:ok, deleted_count} ->
          updated = apply_counts(watermark, counts, deleted_count)

          advance_watermark(
            updated,
            page_next_uid,
            last_processed_uid,
            has_more?,
            truncated_by_budget?,
            opts
          )

        {:error, reason} ->
          Logger.warning(
            "Horizon egress online prune delete failed in phase=#{watermark.phase} after_uid=#{watermark.after_uid}: #{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  end

  defp partition_page(items, egress_set, delete_budget, fallback_uid) do
    {to_delete_rev, counts, last_uid, truncated?} =
      Enum.reduce_while(
        items,
        {[], %{scanned: 0, kept: 0, deferred: 0, deletes: 0}, fallback_uid, false},
        fn item, {del_acc, c, prev_uid, _trunc} ->
          uid = get_str(item, :uid)
          uid_num = get_int(item, :uid_num) || parse_uid_num(uid) || prev_uid

          case classify_item(item, egress_set) do
            :delete when c.deletes >= delete_budget ->
              {:halt, {del_acc, c, prev_uid, true}}

            :delete when is_binary(uid) ->
              next_c = %{c | scanned: c.scanned + 1, deletes: c.deletes + 1}
              {:cont, {[uid | del_acc], next_c, uid_num, false}}

            :delete ->
              next_c = %{c | scanned: c.scanned + 1, kept: c.kept + 1}
              {:cont, {del_acc, next_c, uid_num, false}}

            :defer ->
              next_c = %{c | scanned: c.scanned + 1, deferred: c.deferred + 1}
              {:cont, {del_acc, next_c, uid_num, false}}

            :keep ->
              next_c = %{c | scanned: c.scanned + 1, kept: c.kept + 1}
              {:cont, {del_acc, next_c, uid_num, false}}
          end
        end
      )

    {Enum.reverse(to_delete_rev), counts, last_uid, truncated?}
  end

  defp delete_selected(_delete_fun, _phase, []), do: {:ok, 0}

  defp delete_selected(delete_fun, phase, uids) do
    delete_fun.(phase, uids)
  end

  defp apply_counts(watermark, counts, deleted_count) do
    watermark = %{
      watermark
      | scanned: watermark.scanned + counts.scanned,
        kept: watermark.kept + counts.kept,
        deferred: watermark.deferred + counts.deferred
    }

    case watermark.phase do
      "external_edges" -> %{watermark | deleted_edges: watermark.deleted_edges + deleted_count}
      "prefixes" -> %{watermark | deleted_prefixes: watermark.deleted_prefixes + deleted_count}
      "external_nodes" -> %{watermark | deleted_nodes: watermark.deleted_nodes + deleted_count}
      _ -> watermark
    end
  end

  defp advance_watermark(
         watermark,
         page_next_uid,
         last_processed_uid,
         has_more?,
         truncated_by_budget?,
         opts
       ) do
    cond do
      truncated_by_budget? ->
        next_wm = %{watermark | after_uid: last_processed_uid}
        save_watermark(next_wm, opts)
        {:in_progress, next_wm}

      has_more? ->
        next_wm = %{watermark | after_uid: max(page_next_uid, last_processed_uid)}
        save_watermark(next_wm, opts)
        {:in_progress, next_wm}

      true ->
        case next_phase(watermark.phase) do
          {:next, phase_name} ->
            next_wm = %{watermark | phase: phase_name, after_uid: 0}
            save_watermark(next_wm, opts)
            {:in_progress, next_wm}

          :done ->
            duration_ms = max(System.system_time(:millisecond) - watermark.started_at_ms, 0)

            summary = %{
              pass_id: watermark.pass_id,
              scanned: watermark.scanned,
              deleted_edges: watermark.deleted_edges,
              deleted_prefixes: watermark.deleted_prefixes,
              deleted_nodes: watermark.deleted_nodes,
              kept: watermark.kept,
              deferred: watermark.deferred,
              duration_ms: duration_ms
            }

            Logger.info(
              "Horizon egress online prune pass complete: pass_id=#{summary.pass_id} " <>
                "scanned=#{summary.scanned} deleted_edges=#{summary.deleted_edges} " <>
                "deleted_prefixes=#{summary.deleted_prefixes} deleted_nodes=#{summary.deleted_nodes} " <>
                "kept=#{summary.kept} deferred=#{summary.deferred} duration_ms=#{summary.duration_ms}"
            )

            next_pass_wm = initial_watermark(watermark.pass_id + 1)
            save_watermark(next_pass_wm, opts)
            {:pass_complete, summary}
        end
    end
  end

  defp next_phase("external_edges"), do: {:next, "prefixes"}
  defp next_phase("prefixes"), do: {:next, "external_nodes"}
  defp next_phase("external_nodes"), do: :done
  defp next_phase(_), do: :done

  defp classify_edge(item, kind, egress_set) do
    cond do
      is_binary(kind) and MapSet.member?(@always_out_of_set_edge_kinds, kind) ->
        :delete

      kind in ["EGRESSES_TO", "BORDER_HANDOFF"] ->
        classify_egress_edge(item, egress_set)

      true ->
        :keep
    end
  end

  defp classify_egress_edge(item, egress_set) do
    src_internal? = get_field(item, :src_is_internal) == true
    dst_kind = get_str(item, :dst_kind)

    cond do
      not src_internal? ->
        :delete

      dst_kind == "ASN" ->
        target_asn =
          get_int(item, :dst_asn) || get_int(item, :asn) || parse_asn_id(get_str(item, :dst_id))

        cond do
          not (is_integer(target_asn) and target_asn > 0) -> :delete
          MapSet.member?(eligible_asns(egress_set), target_asn) -> :keep
          lookup_dependent_defer?(egress_set) -> :defer
          true -> :delete
        end

      dst_kind == "Prefix" ->
        case get_str(item, :dst_id) do
          cidr when is_binary(cidr) -> classify_prefix(cidr, egress_set)
          nil -> :delete
        end

      true ->
        :delete
    end
  end

  defp classify_prefix(cidr, egress_set) when is_binary(cidr) do
    cond do
      MapSet.member?(eligible_prefixes(egress_set), String.trim(cidr)) -> :keep
      lookup_dependent_defer?(egress_set) -> :defer
      true -> :delete
    end
  end

  defp classify_prefix(_cidr, egress_set) do
    if lookup_dependent_defer?(egress_set), do: :defer, else: :delete
  end

  defp classify_node(item, kind, egress_set) do
    cond do
      is_binary(kind) and MapSet.member?(@always_out_of_set_node_kinds, kind) ->
        :delete

      kind == "ASN" ->
        asn = get_int(item, :asn) || parse_asn_id(get_str(item, :entity_id))

        cond do
          is_integer(asn) and MapSet.member?(eligible_asns(egress_set), asn) -> :keep
          lookup_dependent_defer?(egress_set) -> :defer
          true -> :delete
        end

      kind == "Prefix" ->
        classify_prefix(get_str(item, :entity_id), egress_set)

      true ->
        :keep
    end
  end

  defp lookup_dependent_defer?(egress_set) do
    has_addrs? = Map.get(egress_set, :has_egress_addresses?, false) == true
    fresh? = Map.get(egress_set, :lookup_fresh?, false) == true
    has_addrs? and not fresh?
  end

  defp eligible_asns(egress_set), do: Map.get(egress_set, :eligible_asns, MapSet.new())
  defp eligible_prefixes(egress_set), do: Map.get(egress_set, :eligible_prefixes, MapSet.new())

  defp load_egress_set(opts) do
    case Keyword.get(opts, :egress_set_loader) do
      fun when is_function(fun, 0) -> fun.()
      _ -> HorizonEgressLookup.current_egress_set(opts)
    end
  end

  defp load_watermark(opts) do
    case Keyword.get(opts, :watermark_store) do
      %{load: load_fun} when is_function(load_fun, 0) ->
        normalize_watermark(load_fun.())

      _ ->
        load_watermark_from_cnpg()
    end
  end

  defp save_watermark(watermark, opts) do
    case Keyword.get(opts, :watermark_store) do
      %{save: save_fun} when is_function(save_fun, 1) ->
        save_fun.(watermark)

      _ ->
        save_watermark_to_cnpg(watermark)
    end
  end

  defp load_watermark_from_cnpg do
    if Process.whereis(Repo) == nil do
      nil
    else
      projection_name = @projection_name

      query =
        from(m in "runtime_topology_projection_meta",
          prefix: "platform",
          where: m.projection_name == ^projection_name,
          select: m.input_hash
        )

      case Repo.one(query) do
        raw when is_binary(raw) and raw != "" ->
          case Jason.decode(raw) do
            {:ok, decoded} when is_map(decoded) -> normalize_watermark(decoded)
            _ -> nil
          end

        _ ->
          nil
      end
    end
  rescue
    error ->
      Logger.debug("ExternalPruneSweep watermark load skipped: #{Exception.message(error)}")
      nil
  end

  defp save_watermark_to_cnpg(watermark) do
    if Process.whereis(Repo) == nil do
      :ok
    else
      now = DateTime.utc_now()
      encoded = Jason.encode!(watermark)

      attrs = %{
        projection_name: @projection_name,
        input_hash: encoded,
        input_hashed_at: now,
        row_count: watermark.deleted_edges + watermark.deleted_prefixes + watermark.deleted_nodes,
        refreshed_at: now,
        inserted_at: now,
        updated_at: now
      }

      Repo.insert_all("runtime_topology_projection_meta", [attrs],
        prefix: "platform",
        conflict_target: [:projection_name],
        on_conflict:
          {:replace, [:input_hash, :input_hashed_at, :row_count, :refreshed_at, :updated_at]}
      )

      :ok
    end
  rescue
    error ->
      Logger.warning("ExternalPruneSweep watermark save failed: #{Exception.message(error)}")
      :ok
  end

  defp normalize_watermark(nil), do: nil

  defp normalize_watermark(map) when is_map(map) do
    phase = get_str(map, :phase)

    if phase in @phases do
      %{
        pass_id: max(get_int(map, :pass_id) || 1, 1),
        phase: phase,
        after_uid: max(get_int(map, :after_uid) || 0, 0),
        started_at_ms: get_int(map, :started_at_ms) || System.system_time(:millisecond),
        scanned: max(get_int(map, :scanned) || 0, 0),
        deleted_edges: max(get_int(map, :deleted_edges) || 0, 0),
        deleted_prefixes: max(get_int(map, :deleted_prefixes) || 0, 0),
        deleted_nodes: max(get_int(map, :deleted_nodes) || 0, 0),
        kept: max(get_int(map, :kept) || 0, 0),
        deferred: max(get_int(map, :deferred) || 0, 0)
      }
    end
  end

  defp normalize_watermark(_), do: nil

  defp parse_asn_id(id) when is_binary(id) do
    case id |> String.trim() |> String.downcase() do
      "asn:" <> rest -> parse_pos_int(rest)
      "as" <> rest -> parse_pos_int(rest)
      _ -> nil
    end
  end

  defp parse_asn_id(_), do: nil

  defp parse_uid_num("0x" <> hex), do: parse_hex(hex)
  defp parse_uid_num("0X" <> hex), do: parse_hex(hex)
  defp parse_uid_num(_), do: nil

  defp parse_hex(hex) do
    case Integer.parse(hex, 16) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp get_field(map, key, default \\ nil) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end

  defp get_str(map, key) do
    case get_field(map, key) do
      val when is_binary(val) ->
        trimmed = String.trim(val)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  defp get_int(map, key) do
    case get_field(map, key) do
      n when is_integer(n) -> n
      s when is_binary(s) -> parse_int(s)
      _ -> nil
    end
  end

  defp parse_int(s) do
    case Integer.parse(String.trim(s)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp parse_pos_int(s) do
    case parse_int(s) do
      n when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  defp clamp_pos(n, max_val) when is_integer(n) and n > 0, do: min(n, max_val)
  defp clamp_pos(_, _max_val), do: @default_page_size
end

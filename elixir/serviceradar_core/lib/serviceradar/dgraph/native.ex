defmodule ServiceRadar.Dgraph.Native do
  @moduledoc """
  Rustler NIF bindings for `dgraph_topology`.

  The BEAM-visible seam for Dgraph. Typed topology reads and writes cross the ABI
  as `NifMap` structs; the read-only DQL hatch returns JSON. Callers should use
  `ServiceRadar.Dgraph`, which supplies the connection URL and deadline, refuses
  mutations before they reach this module, and waits for the reply.

  Every operation is asynchronous and runs on a normal scheduler: it returns
  `{:ok, ref, handle}` at once (or `{:error, reason}` for input rejected without
  contacting Dgraph), and the result arrives later as
  `{:dgraph_nif_reply, ref, result, {kind, queue_wait_us, elapsed_us}}`. The
  last argument is the call deadline in milliseconds. See
  `ServiceRadar.Dgraph.Call` for the reply protocol and `cancel/1`.
  """

  use Rustler,
    otp_app: :serviceradar_core,
    crate: "dgraph_nif",
    # Mix builds path dependencies in :prod, so Rustler compiles this crate in
    # release mode, where the workspace profile sets panic = "abort". Scope
    # unwinding to this Cargo invocation, as the Bazel build does with
    # -Cpanic=unwind: the crate refuses to compile with panic=abort.
    env: [{"CARGO_PROFILE_RELEASE_PANIC", "unwind"}]

  @type url :: String.t()
  @type deadline_ms :: non_neg_integer()
  @type submission :: {:ok, reference(), reference()} | {:error, String.t()}

  @doc "Cancel an in-flight call: `:cancelled` (no reply will arrive) or `:replying`."
  @spec cancel(reference()) :: :cancelled | :replying
  def cancel(_handle), do: :erlang.nif_error(:nif_not_loaded)

  @spec upsert_device(url(), map(), deadline_ms()) :: submission()
  def upsert_device(_url, _device, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec upsert_interface(url(), map(), deadline_ms()) :: submission()
  def upsert_interface(_url, _iface, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Upsert devices and the interfaces they own in one request, one conditional
  mutation per device. Replies `{:ok, skipped_device_ids}`.
  """
  @spec upsert_device_graphs(url(), [map()], [map()], deadline_ms()) :: submission()
  def upsert_device_graphs(_url, _devices, _interfaces, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec upsert_prefix(url(), map(), deadline_ms()) :: submission()
  def upsert_prefix(_url, _prefix, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec attach_prefix(url(), String.t(), String.t(), deadline_ms()) :: submission()
  def attach_prefix(_url, _iface_key, _cidr, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec upsert_change(url(), map(), deadline_ms()) :: submission()
  def upsert_change(_url, _change, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec upsert_hop(url(), map(), deadline_ms()) :: submission()
  def upsert_hop(_url, _hop, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec upsert_edge(url(), map(), deadline_ms()) :: submission()
  def upsert_edge(_url, _edge, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Upsert edges in one transaction. Replies `{:ok, skipped_link_keys}`."
  @spec upsert_edges(url(), [map()], deadline_ms()) :: submission()
  def upsert_edges(_url, _edges, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec retire_hosted_edge(url(), String.t(), String.t(), String.t(), deadline_ms()) ::
          submission()
  def retire_hosted_edge(_url, _source, _target, _observed_at, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec retire_hosted_edge_for_ingestor(
          url(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          deadline_ms()
        ) :: submission()
  def retire_hosted_edge_for_ingestor(
        _url,
        _source,
        _target,
        _observed_at,
        _ingestor,
        _deadline_ms
      ),
      do: :erlang.nif_error(:nif_not_loaded)

  @spec replace_hosted_edge(url(), map(), deadline_ms()) :: submission()
  def replace_hosted_edge(_url, _edge, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec retire_contained_edge(url(), String.t(), String.t(), String.t(), deadline_ms()) ::
          submission()
  def retire_contained_edge(_url, _source, _target, _observed_at, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec retire_contained_edge_for_ingestor(
          url(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          deadline_ms()
        ) :: submission()
  def retire_contained_edge_for_ingestor(
        _url,
        _source,
        _target,
        _observed_at,
        _ingestor,
        _deadline_ms
      ),
      do: :erlang.nif_error(:nif_not_loaded)

  @spec replace_contained_edge(url(), map(), deadline_ms()) :: submission()
  def replace_contained_edge(_url, _edge, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Replace a batch of `HOSTED_ON` edges and their `CONTAINS` twins in chunked
  atomic transactions.
  """
  @spec replace_hosted_containment_edges(url(), [map()], deadline_ms()) :: submission()
  def replace_hosted_containment_edges(_url, _edges, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec upsert_canonical_edge(url(), map(), deadline_ms()) :: submission()
  def upsert_canonical_edge(_url, _edge, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec update_canonical_edge_telemetry(url(), map(), deadline_ms()) :: submission()
  def update_canonical_edge_telemetry(_url, _edge, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec upsert_mtr_path(url(), map(), deadline_ms()) :: submission()
  def upsert_mtr_path(_url, _edge, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec prune_stale(url(), String.t(), [String.t()], deadline_ms()) :: submission()
  def prune_stale(_url, _cutoff, _kinds, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Upsert one chunk of canonical edges in a single transaction (idempotent)."
  @spec upsert_canonical_edges(url(), [map()], deadline_ms()) :: submission()
  def upsert_canonical_edges(_url, _edges, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Link keys of stored canonical edges outside `edges` (a whole-graph read)."
  @spec stale_canonical_keys(url(), [map()], deadline_ms()) :: submission()
  def stale_canonical_keys(_url, _edges, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Delete one chunk of canonical edges by link key in a single transaction (idempotent)."
  @spec delete_canonical_edges(url(), [String.t()], deadline_ms()) :: submission()
  def delete_canonical_edges(_url, _link_keys, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec query_canonical_edges(url(), deadline_ms()) :: submission()
  def query_canonical_edges(_url, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec query_canonical_graph(url(), deadline_ms()) :: submission()
  def query_canonical_graph(_url, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @doc "The canonical rebuild's input rows as JSON, read in bounded pages from one snapshot."
  @spec query_rebuild_inputs(url(), deadline_ms()) :: submission()
  def query_rebuild_inputs(_url, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @doc "The Interface vertices carrying `keys` as JSON, read in bounded chunks."
  @spec query_interfaces_by_key(url(), [String.t()], deadline_ms()) :: submission()
  def query_interfaces_by_key(_url, _keys, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec downstream_of(url(), [String.t()], [String.t()], deadline_ms()) :: submission()
  def downstream_of(_url, _from_ids, _to_ids, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec query_mtr_paths(url(), pos_integer(), deadline_ms()) :: submission()
  def query_mtr_paths(_url, _limit, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec query_neighbourhood(url(), String.t(), deadline_ms()) :: submission()
  def query_neighbourhood(_url, _device_id, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec query_device_neighborhood(url(), String.t(), boolean(), deadline_ms()) :: submission()
  def query_device_neighborhood(_url, _device_id, _include_topology, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec query_graph_dql(url(), String.t(), deadline_ms()) :: submission()
  def query_graph_dql(_url, _dql, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec query_dql(url(), String.t(), deadline_ms()) :: submission()
  def query_dql(_url, _dql, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec upsert_external_topology(url(), map(), deadline_ms()) :: submission()
  def upsert_external_topology(_url, _snapshot, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec upsert_external_status(url(), map(), deadline_ms()) :: submission()
  def upsert_external_status(_url, _patch, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec prune_stale_external(url(), String.t(), deadline_ms()) :: submission()
  def prune_stale_external(_url, _cutoff, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)

  @spec query_blast_radius(url(), String.t(), non_neg_integer(), pos_integer(), deadline_ms()) ::
          submission()
  def query_blast_radius(_url, _seed_id, _max_hops, _limit, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec query_multi_hop_trace(
          url(),
          String.t(),
          String.t() | nil,
          non_neg_integer(),
          pos_integer(),
          deadline_ms()
        ) :: submission()
  def query_multi_hop_trace(_url, _src_id, _dst_id, _max_hops, _limit, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec query_egress_topology(url(), non_neg_integer(), pos_integer(), deadline_ms()) ::
          submission()
  def query_egress_topology(_url, _max_hops, _limit, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec query_external_egress_targets(url(), pos_integer(), deadline_ms()) :: submission()
  def query_external_egress_targets(_url, _limit, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec reconcile_egress_edges(url(), [String.t()], [String.t()], deadline_ms()) :: submission()
  def reconcile_egress_edges(_url, _device_ids, _keep_link_keys, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec scan_external_prune_page(
          url(),
          String.t(),
          non_neg_integer(),
          pos_integer(),
          deadline_ms()
        ) ::
          submission()
  def scan_external_prune_page(_url, _phase, _after_uid, _page_size, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  @spec delete_external_prune_items(url(), String.t(), [String.t()], deadline_ms()) ::
          submission()
  def delete_external_prune_items(_url, _phase, _uids, _deadline_ms),
    do: :erlang.nif_error(:nif_not_loaded)
end

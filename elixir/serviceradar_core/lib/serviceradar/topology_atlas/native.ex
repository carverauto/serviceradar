defmodule ServiceRadar.TopologyAtlas.Native do
  @moduledoc false

  use Rustler,
    otp_app: :serviceradar_core,
    crate: "topology_atlas_nif",
    # Mix builds path dependencies in :prod, so Rustler compiles this crate in
    # release mode, where the workspace profile sets panic = "abort". Scope
    # unwinding to this Cargo invocation, as the Bazel build does with
    # -Cpanic=unwind: the crate refuses to compile with panic=abort.
    env: [{"CARGO_PROFILE_RELEASE_PANIC", "unwind"}]

  def algorithm_version, do: :erlang.nif_error(:nif_not_loaded)

  def new_builder(_layout_version, _zmax), do: :erlang.nif_error(:nif_not_loaded)
  def add_positions(_builder, _rows), do: :erlang.nif_error(:nif_not_loaded)
  def add_relations(_builder, _rows), do: :erlang.nif_error(:nif_not_loaded)
  def add_bindings(_builder, _rows), do: :erlang.nif_error(:nif_not_loaded)
  def add_inventory(_builder, _rows), do: :erlang.nif_error(:nif_not_loaded)
  def finish_world(_builder), do: :erlang.nif_error(:nif_not_loaded)
  # Asynchronous: `{:ok, ref, handle}` now, the graph later as a
  # `:dgraph_nif_reply` message (see ServiceRadar.Dgraph.Call).
  def read_graph(_url, _stale_cutoff, _deadline_ms), do: :erlang.nif_error(:nif_not_loaded)
  def cancel_read(_handle), do: :erlang.nif_error(:nif_not_loaded)
  def reconcile(_builder, _graph), do: :erlang.nif_error(:nif_not_loaded)
  def candidate_info(_candidate), do: :erlang.nif_error(:nif_not_loaded)
  def world_info(_world), do: :erlang.nif_error(:nif_not_loaded)
  def tile(_world, _z, _x, _y, _budget), do: :erlang.nif_error(:nif_not_loaded)
  def aggregate_selection(_world, _selection, _glyph_id), do: :erlang.nif_error(:nif_not_loaded)
  def aggregate_info(_aggregate), do: :erlang.nif_error(:nif_not_loaded)
  def relation(_world, _id), do: :erlang.nif_error(:nif_not_loaded)
  def detail(_world, _scope, _cursor), do: :erlang.nif_error(:nif_not_loaded)
  def bundle_info(_world, _selection, _id), do: :erlang.nif_error(:nif_not_loaded)
  def bundle_detail(_world, _selection, _id, _cursor), do: :erlang.nif_error(:nif_not_loaded)
  def tile_relations(_world, _selection, _cursor, _limit), do: :erlang.nif_error(:nif_not_loaded)
  def new_health(_world, _epoch), do: :erlang.nif_error(:nif_not_loaded)

  def rebase_health(_old_world, _old_health, _new_world, _epoch),
    do: :erlang.nif_error(:nif_not_loaded)

  def device_ids_page(_world, _cursor, _limit), do: :erlang.nif_error(:nif_not_loaded)
  def apply_health(_world, _health, _sequence, _rows), do: :erlang.nif_error(:nif_not_loaded)
  def tile_health(_world, _health, _selection), do: :erlang.nif_error(:nif_not_loaded)
  def health_info(_world, _health), do: :erlang.nif_error(:nif_not_loaded)
  def new_ordinals(_world, _dictionary_epoch), do: :erlang.nif_error(:nif_not_loaded)
  def release_ordinals(_mapping), do: :erlang.nif_error(:nif_not_loaded)
  def apply_ordinals(_world, _mapping, _rows), do: :erlang.nif_error(:nif_not_loaded)
  def seal_ordinals(_world, _mapping), do: :erlang.nif_error(:nif_not_loaded)
  def ordinal_info(_world, _mapping), do: :erlang.nif_error(:nif_not_loaded)
  def device_ordinals(_world, _mapping, _ids), do: :erlang.nif_error(:nif_not_loaded)
  def tile_device_ordinals(_world, _mapping, _selection), do: :erlang.nif_error(:nif_not_loaded)

  def tile_relation_ordinals(_world, _mapping, _selection, _cursor),
    do: :erlang.nif_error(:nif_not_loaded)

  def aggregate_ordinals(_world, _mapping, _aggregate, _max_bytes, _timeout_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  def search(_world, _id), do: :erlang.nif_error(:nif_not_loaded)
  def positions_page(_candidate, _cursor, _limit), do: :erlang.nif_error(:nif_not_loaded)
  def relations_page(_candidate, _cursor, _limit), do: :erlang.nif_error(:nif_not_loaded)
  def delta_page(_candidate, _operation, _cursor, _limit), do: :erlang.nif_error(:nif_not_loaded)
end

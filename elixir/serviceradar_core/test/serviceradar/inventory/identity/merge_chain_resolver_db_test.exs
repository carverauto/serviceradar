defmodule ServiceRadar.Inventory.Identity.MergeChainResolverDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Identity.MergeChainResolver
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, actor: SystemActor.system(:merge_chain_resolver_test)}
  end

  test "resolves a multi-hop chain of merged tombstones to the live canonical device", %{
    actor: actor
  } do
    a = create_device(actor, "a")
    b = create_device(actor, "b")
    c = create_device(actor, "c")

    tombstone_device(a, "merged", actor)
    tombstone_device(b, "merged", actor)
    insert_merge(a.uid, b.uid)
    insert_merge(b.uid, c.uid)

    assert {:ok, target, %{status: :live, hops: 2, path: path}} =
             MergeChainResolver.resolve(a.uid)

    assert target == c.uid
    assert path == [a.uid, b.uid, c.uid]
  end

  test "ignores reversed merges and live unmerged devices", %{actor: actor} do
    a = create_device(actor, "unmerged-a")
    b = create_device(actor, "unmerged-b")

    event_id = insert_merge(a.uid, b.uid)
    insert_unmerge(b.uid, a.uid, event_id)

    assert :unchanged = MergeChainResolver.resolve(a.uid)
    assert :unchanged = MergeChainResolver.resolve(b.uid)
  end

  test "follows purged intermediate devices and respects unmerged newest row on purged UIDs", %{
    actor: actor
  } do
    purged_a = synthetic_uid("purged-a")
    merged_b = create_device(actor, "purged-mid-b")
    live_c = create_device(actor, "purged-live-c")

    tombstone_device(merged_b, "merged", actor)
    insert_merge(purged_a, merged_b.uid)
    insert_merge(merged_b.uid, live_c.uid)

    assert {:ok, target, %{status: :live, hops: 2, path: path}} =
             MergeChainResolver.resolve(purged_a)

    assert target == live_c.uid
    assert path == [purged_a, merged_b.uid, live_c.uid]

    # Newer merge reversed must NOT fall back to an older unreversed merge.
    purged_reversed = synthetic_uid("purged-rev")
    older_target = synthetic_uid("older-target")
    newer_target = synthetic_uid("newer-target")
    t1 = ~U[2026-06-01 10:00:00Z]
    t2 = ~U[2026-06-01 10:01:00Z]

    _older_event = insert_merge(purged_reversed, older_target, created_at: t1)
    newer_event = insert_merge(purged_reversed, newer_target, created_at: t2)
    insert_unmerge(newer_target, purged_reversed, newer_event, created_at: t2)

    assert :unchanged = MergeChainResolver.resolve(purged_reversed)

    # Same-second tie prefers the unreversed merge over the reversed one.
    purged_tie = synthetic_uid("purged-tie")
    tie_time = ~U[2026-06-01 10:02:00Z]
    reversed_event = insert_merge(purged_tie, older_target, created_at: tie_time)
    insert_unmerge(older_target, purged_tie, reversed_event, created_at: tie_time)
    insert_merge(purged_tie, live_c.uid, created_at: tie_time)

    assert {:ok, tie_target, %{status: :live, hops: 1, path: [^purged_tie, tie_end]}} =
             MergeChainResolver.resolve(purged_tie)

    assert tie_target == live_c.uid
    assert tie_end == live_c.uid
  end

  test "never follows a non-merged tombstone even with a stale merge_audit row", %{actor: actor} do
    a = create_device(actor, "tomb-a")
    b = create_device(actor, "tomb-b")
    c = create_device(actor, "tomb-c")

    tombstone_device(a, "merged", actor)
    tombstone_device(b, "ui_delete", actor)
    insert_merge(a.uid, b.uid)
    insert_merge(b.uid, c.uid)

    assert :unchanged = MergeChainResolver.resolve(b.uid)

    assert {:ok, target, %{status: :tombstoned, hops: 1, path: path}} =
             MergeChainResolver.resolve(a.uid)

    assert target == b.uid
    assert path == [a.uid, b.uid]
  end

  test "reports purged status when terminal UID is absent from ocsf_devices", %{actor: actor} do
    a = create_device(actor, "term-a")
    purged_terminal = synthetic_uid("term-purged")

    tombstone_device(a, "merged", actor)
    insert_merge(a.uid, purged_terminal)

    assert {:ok, ^purged_terminal, %{status: :purged, hops: 1, path: path}} =
             MergeChainResolver.resolve(a.uid)

    assert path == [a.uid, purged_terminal]
  end

  test "detects cycles and enforces max_depth on merge_audit chains", %{actor: actor} do
    cyc_a = create_device(actor, "cyc-a")
    cyc_b = create_device(actor, "cyc-b")

    tombstone_device(cyc_a, "merged", actor)
    tombstone_device(cyc_b, "merged", actor)
    insert_merge(cyc_a.uid, cyc_b.uid)
    insert_merge(cyc_b.uid, cyc_a.uid)

    assert {:error, {:cycle_detected, path}} = MergeChainResolver.resolve(cyc_a.uid)
    assert path == [cyc_a.uid, cyc_b.uid, cyc_a.uid]

    d0 = create_device(actor, "d0")
    d1 = create_device(actor, "d1")
    d2 = create_device(actor, "d2")
    d3 = create_device(actor, "d3")

    for d <- [d0, d1, d2], do: tombstone_device(d, "merged", actor)
    insert_merge(d0.uid, d1.uid)
    insert_merge(d1.uid, d2.uid)
    insert_merge(d2.uid, d3.uid)

    assert {:error, {:max_depth_exceeded, depth_path}} =
             MergeChainResolver.resolve(d0.uid, max_depth: 2)

    assert depth_path == [d0.uid, d1.uid, d2.uid, d3.uid]
  end

  test "resolve_batch handles empty input and mixed chains in one call", %{actor: actor} do
    assert {:ok, %{}} = MergeChainResolver.resolve_batch([])

    live = create_device(actor, "batch-live")
    m1 = create_device(actor, "batch-m1")
    m2 = create_device(actor, "batch-m2")
    side = create_device(actor, "batch-side")
    survivor = create_device(actor, "batch-survivor")
    rev = create_device(actor, "batch-rev")
    cyc_a = create_device(actor, "batch-cyc-a")
    cyc_b = create_device(actor, "batch-cyc-b")

    for d <- [m1, m2, side, cyc_a, cyc_b], do: tombstone_device(d, "merged", actor)
    insert_merge(m1.uid, m2.uid)
    insert_merge(side.uid, m2.uid)
    insert_merge(m2.uid, survivor.uid)

    rev_event = insert_merge(rev.uid, survivor.uid)
    insert_unmerge(survivor.uid, rev.uid, rev_event)

    insert_merge(cyc_a.uid, cyc_b.uid)
    insert_merge(cyc_b.uid, cyc_a.uid)

    uids = [live.uid, m1.uid, side.uid, rev.uid, cyc_a.uid]
    assert {:ok, results} = MergeChainResolver.resolve_batch(uids)

    assert results[live.uid] == :unchanged
    assert results[rev.uid] == :unchanged

    assert results[m1.uid] ==
             {:ok, survivor.uid, %{status: :live, hops: 2, path: [m1.uid, m2.uid, survivor.uid]}}

    assert results[side.uid] ==
             {:ok, survivor.uid,
              %{status: :live, hops: 2, path: [side.uid, m2.uid, survivor.uid]}}

    assert results[cyc_a.uid] == {:error, {:cycle_detected, [cyc_a.uid, cyc_b.uid, cyc_a.uid]}}
  end

  defp synthetic_uid(label), do: "sr:chain-#{label}-#{Ecto.UUID.generate()}"

  defp create_device(actor, label) do
    Device
    |> Ash.Changeset.for_create(:create, %{
      uid: synthetic_uid(label),
      hostname: "chain-test-#{label}",
      ip: TestSupport.unique_device_ip()
    })
    |> Ash.create!(actor: actor)
  end

  defp tombstone_device(%Device{} = device, reason, actor) do
    device
    |> Ash.Changeset.for_update(:soft_delete, %{
      deleted_reason: reason,
      deleted_by: "merge_chain_resolver_test"
    })
    |> Ash.update!(actor: actor)
  end

  defp insert_merge(from_uid, to_uid, opts \\ []) do
    event_id = Ecto.UUID.generate()
    created_at = Keyword.get(opts, :created_at, DateTime.utc_now())

    Repo.query!(
      """
      INSERT INTO platform.merge_audit
        (event_id, from_device_id, to_device_id, reason, source, details, created_at)
      VALUES ($1::uuid, $2, $3, 'manual_merge', 'test', '{}'::jsonb, $4)
      """,
      [Ecto.UUID.dump!(event_id), from_uid, to_uid, created_at]
    )

    event_id
  end

  defp insert_unmerge(from_uid, to_uid, original_event_id, opts \\ []) do
    event_id = Ecto.UUID.generate()
    created_at = Keyword.get(opts, :created_at, DateTime.utc_now())

    Repo.query!(
      """
      INSERT INTO platform.merge_audit
        (event_id, from_device_id, to_device_id, reason, source, details, created_at)
      VALUES ($1::uuid, $2, $3, 'unmerge', 'test',
              jsonb_build_object('original_merge_event_id', $4::text), $5)
      """,
      [Ecto.UUID.dump!(event_id), from_uid, to_uid, original_event_id, created_at]
    )

    event_id
  end
end

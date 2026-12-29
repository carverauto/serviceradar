defmodule ServiceRadar.Inventory.SyncIngestorActiveIpCrossHandoffTest do
  @moduledoc """
  Unboxed concurrent cross-handoff coverage for active-IP release locking.

  Shared sandbox cannot model independent transaction locks. This suite runs
  under `@tag sandbox: :unboxed` so two ingest tasks take real FOR UPDATE /
  insert_all locks — the interaction that previously deadlocked under
  concurrent opposite-order handoffs (#4796 / PR #4898).
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration
  @moduletag sandbox: :unboxed

  # Large enough to exercise lock ordering across many pairs without making CI
  # pathologically slow. The original independent reproduction used 120 pairs.
  @pair_count 48

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    actor = SystemActor.system(:sync_ingestor_active_ip_cross_handoff_test)
    {:ok, actor: actor}
  end

  test "concurrent opposite-order IP swaps succeed without dual holders", %{actor: actor} do
    pairs = seed_pairs!(actor)

    # Task 1 swaps A↔B in ascending pair order; task 2 swaps in reverse.
    # That is the lock-order pattern that previously 40P01'd when only release
    # owners were locked before insert_all.
    forward_updates =
      Enum.flat_map(pairs, fn p ->
        [
          integration_update(p.a_id, p.ip_b, "a-swap-fwd"),
          integration_update(p.b_id, p.ip_a, "b-swap-fwd")
        ]
      end)

    reverse_updates =
      pairs
      |> Enum.reverse()
      |> Enum.flat_map(fn p ->
        [
          integration_update(p.a_id, p.ip_b, "a-swap-rev"),
          integration_update(p.b_id, p.ip_a, "b-swap-rev")
        ]
      end)

    task_fwd =
      Task.async(fn ->
        SyncIngestor.ingest_updates(forward_updates, actor: actor)
      end)

    task_rev =
      Task.async(fn ->
        SyncIngestor.ingest_updates(reverse_updates, actor: actor)
      end)

    assert :ok = Task.await(task_fwd, 120_000)
    assert :ok = Task.await(task_rev, 120_000)

    # Compare the full list, including any extra holders of a contested IP.
    expected = Enum.flat_map(pairs, fn p -> [{p.ip_a, p.b_uid}, {p.ip_b, p.a_uid}] end)
    assert_owners(expected, actor)
  end

  defp seed_pairs!(actor) do
    pairs =
      for i <- 1..@pair_count do
        %{
          a_id: "xhandoff-a-#{i}-#{Ecto.UUID.generate()}",
          b_id: "xhandoff-b-#{i}-#{Ecto.UUID.generate()}",
          ip_a: unique_test_ip(),
          ip_b: unique_test_ip()
        }
      end

    ids = Enum.flat_map(pairs, fn p -> [p.a_id, p.b_id] end)

    # Resolve any committed rows even if the seed fails. Once both sides are
    # known, retain their exact UIDs for cleanup independently of the swap.
    on_exit(:devices, fn -> cleanup_devices!(identifiers(ids, actor)) end)

    updates =
      Enum.flat_map(Enum.with_index(pairs, 1), fn {p, i} ->
        [
          integration_update(p.a_id, p.ip_a, "a-#{i}"),
          integration_update(p.b_id, p.ip_b, "b-#{i}")
        ]
      end)

    assert :ok = SyncIngestor.ingest_updates(updates, actor: actor)
    seeded = identifiers(ids, actor)
    on_exit(:devices, fn -> cleanup_devices!(seeded) end)

    assert Enum.sort(Enum.map(seeded, & &1.identifier_value)) == Enum.sort(ids)
    by_id = Map.new(seeded, &{&1.identifier_value, &1.device_id})
    assert length(Enum.uniq(Map.values(by_id))) == length(ids)

    pairs =
      Enum.map(pairs, fn p ->
        Map.merge(p, %{a_uid: Map.fetch!(by_id, p.a_id), b_uid: Map.fetch!(by_id, p.b_id)})
      end)

    initial = Enum.flat_map(pairs, fn p -> [{p.ip_a, p.a_uid}, {p.ip_b, p.b_uid}] end)
    assert_owners(initial, actor)
    pairs
  end

  defp integration_update(integration_id, ip, hostname) do
    %{
      "ip" => ip,
      "hostname" => hostname,
      "source" => "integration-test",
      "metadata" => %{
        "integration_type" => "test-integration",
        "integration_id" => integration_id
      }
    }
  end

  defp identifiers(ids, actor) do
    DeviceIdentifier
    |> Ash.Query.filter(identifier_type == :integration_id and identifier_value in ^ids)
    |> Ash.Query.select([:identifier_value, :device_id])
    |> Ash.read!(actor: actor)
  end

  defp assert_owners(expected, actor) do
    ips = Enum.map(expected, &elem(&1, 0))

    owners =
      Device
      |> Ash.Query.filter(ip in ^ips and is_nil(deleted_at))
      |> Ash.Query.select([:uid, :ip])
      |> ServiceRadar.Ash.Page.stream!(actor: actor)
      |> Enum.map(&{&1.ip, &1.uid})

    assert Enum.sort(owners) == Enum.sort(expected)
  end

  defp cleanup_devices!(identifiers) do
    uids = Enum.map(identifiers, & &1.device_id)

    Repo.query!("DELETE FROM platform.device_identifiers WHERE device_id = ANY($1::text[])", [
      uids
    ])

    TestSupport.delete_device_fixtures!(uids)
  end

  # Actually unique, which the hash-of-a-UUID version only claimed to be: it was a random
  # draw from 250x250 addresses, and this test takes 96 of them. That is a ~7% birthday
  # collision per run, and a collision is indistinguishable from the bug under test --
  # device_writes drops a contested IP from BOTH claimants by design, so the swap this
  # asserts never completes and `b.ip` comes back nil.
  #
  # A monotonic counter cannot repeat within the VM, and 254x254 is far more than any shard
  # allocates.
  defp unique_test_ip do
    n = System.unique_integer([:positive, :monotonic])
    "100.125.#{rem(div(n, 254), 254) + 1}.#{rem(n, 254) + 1}"
  end
end

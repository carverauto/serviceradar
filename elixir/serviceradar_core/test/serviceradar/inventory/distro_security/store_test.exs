defmodule ServiceRadar.Inventory.DistroSecurity.StoreTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Inventory.DistroSecurity.Record
  alias ServiceRadar.Inventory.DistroSecurity.Store
  alias ServiceRadar.Repo

  @moduletag :integration

  setup do
    {:ok, feed_key: "fixture-feed-#{System.unique_integer([:positive])}"}
  end

  defp record(package_name, fixed, release \\ "bookworm") do
    Record.new("debian", release, package_name, [
      %{cve: "CVE-2099-0001", status: :affected, fixed: fixed}
    ])
  end

  # xmin changes whenever PostgreSQL writes a row again.
  defp rows(feed_key) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT package_name, entries -> 0 ->> 'fixed', xmin::text || ':' || ctid::text
        FROM platform.distro_security_packages WHERE feed_key = $1 ORDER BY package_name
        """,
        [feed_key]
      )

    rows
  end

  test "a later run writes only what changed and removes what is gone", %{feed_key: feed_key} do
    assert {:ok, %{written: 3, deleted: 0}} =
             Store.replace(feed_key, "deb", for(n <- 1..3, do: record("starforge#{n}", "1.0-1")))

    [[_, _, first_version], _, _] = rows(feed_key)

    assert {:ok, %{records: 3, written: 2, deleted: 1}} =
             Store.replace(feed_key, "deb", [
               record("starforge1", "1.0-1"),
               record("starforge2", "1.0-2"),
               record("starforge4", "1.0-1")
             ])

    assert [
             ["starforge1", "1.0-1", ^first_version],
             ["starforge2", "1.0-2", _],
             ["starforge4", "1.0-1", _]
           ] = rows(feed_key)

    stored = rows(feed_key)

    assert {:ok, %{written: 0, deleted: 0}} =
             Store.replace(feed_key, "deb", [
               record("starforge4", "1.0-1"),
               record("starforge2", "1.0-2"),
               record("starforge1", "1.0-1")
             ])

    assert rows(feed_key) == stored
  end

  test "a release that loses many packages at once is refused", %{feed_key: feed_key} do
    records = for n <- 1..300, do: record("starforge#{n}", "1.0-1")
    trixie = for n <- 1..300, do: record("starforge#{n}", "1.0-1", "trixie")
    assert {:ok, _result} = Store.replace(feed_key, "deb", records ++ trixie)
    stored = rows(feed_key)

    # The total alone would hide it: the other release is complete.
    assert {:error, {:incomplete_export, %{release: "bookworm", stored: 300, received: 199}}} =
             Store.replace(feed_key, "deb", Enum.take(records, 199) ++ trixie)

    assert {:error, {:incomplete_export, _details}} = Store.replace(feed_key, "deb", [])
    assert rows(feed_key) == stored

    assert {:ok, %{deleted: 100}} =
             Store.replace(feed_key, "deb", Enum.take(records, 200) ++ trixie)
  end

  test "a release the source no longer lists keeps its last data", %{feed_key: feed_key} do
    old = record("starforge", "1.0-1", "bullseye")
    current = record("starforge", "2.0-1", "trixie")
    assert {:ok, _result} = Store.replace(feed_key, "deb", [old, current])

    assert {:ok, %{written: 0, deleted: 0}} = Store.replace(feed_key, "deb", [current])
    assert [["starforge", _, _], ["starforge", _, _]] = rows(feed_key)
  end

  test "a run leaves other feeds and releases alone", %{feed_key: feed_key} do
    other_feed = feed_key <> "-other"
    assert {:ok, _result} = Store.replace(other_feed, "deb", [record("starforge", "9.0-1")])

    assert {:ok, %{written: 2}} =
             Store.replace(feed_key, "deb", [
               record("starforge", "1.0-1"),
               record("starforge", "2.0-1", "trixie")
             ])

    assert [["starforge", "9.0-1", _]] = rows(other_feed)
    assert [_, _] = rows(feed_key)
  end
end

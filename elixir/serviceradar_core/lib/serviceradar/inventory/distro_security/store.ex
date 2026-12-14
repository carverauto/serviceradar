defmodule ServiceRadar.Inventory.DistroSecurity.Store do
  @moduledoc """
  Stores the records of one distribution feed.

  A run replaces the data of every release it lists, in one transaction: changed
  records are written, records the source no longer lists are deleted, and
  unchanged records are left alone. A run that is cut off therefore changes
  nothing.

  A release that is missing from the export keeps its last data. Distributions
  drop a release from their export when support ends, and a host that still runs
  it did not become safe that day.

  Devices that have an affected package installed are queued for matching in the
  same transaction, through the lookup keys the matcher records for each
  package.
  """

  alias ServiceRadar.Inventory.DistroSecurity.Record
  alias ServiceRadar.Inventory.EndpointVulnerabilityMatcher
  alias ServiceRadar.Repo

  @batch_size 500
  @transaction_timeout_ms 600_000
  # A release that suddenly lists much less is more likely a broken export than
  # a distribution that withdrew a tenth of its advisories. Small releases may
  # lose a few packages.
  @accepted_loss_percent 10
  @accepted_loss 100

  @type result :: %{
          records: non_neg_integer(),
          written: non_neg_integer(),
          deleted: non_neg_integer(),
          devices_queued: non_neg_integer()
        }

  @doc """
  Makes `records` the complete data of `feed_key` for the releases they cover.

  `package_type` is the PURL type of the feed's packages.
  """
  @spec replace(String.t(), String.t(), [Record.t()]) ::
          {:ok, result()} | {:error, {:incomplete_export, map()}}
  def replace(_feed_key, _package_type, []), do: {:error, {:incomplete_export, %{received: 0}}}

  def replace(feed_key, package_type, records) do
    Repo.transaction(
      fn ->
        # One writer per feed: a second run would compare against rows the
        # first has not committed yet.
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
          "serviceradar:distro-security:" <> feed_key
        ])

        releases = MapSet.new(records, &{&1.namespace, &1.release})

        stored =
          feed_key
          |> stored_hashes()
          |> Map.filter(fn {key, _hash} -> MapSet.member?(releases, release(key)) end)

        reject_contraction!(stored, records)

        changed = Enum.reject(records, &(Map.get(stored, key(&1)) == &1.content_hash))
        listed = MapSet.new(records, &key/1)
        removed = stored |> Map.keys() |> Enum.reject(&MapSet.member?(listed, &1))

        changed |> Enum.chunk_every(@batch_size) |> Enum.each(&write(feed_key, &1))
        removed |> Enum.chunk_every(@batch_size) |> Enum.each(&delete(feed_key, &1))

        %{
          records: length(records),
          written: length(changed),
          deleted: length(removed),
          devices_queued: queue_devices(package_type, Enum.map(changed, &key/1) ++ removed)
        }
      end,
      timeout: @transaction_timeout_ms
    )
  end

  defp key(%Record{} = record), do: {record.namespace, record.release, record.package_name}

  defp release({namespace, release, _package_name}), do: {namespace, release}

  defp stored_hashes(feed_key) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT namespace, release, package_name, content_hash
        FROM platform.distro_security_packages
        WHERE feed_key = $1
        """,
        [feed_key]
      )

    Map.new(rows, fn [namespace, release, package_name, hash] ->
      {{namespace, release, package_name}, hash}
    end)
  end

  defp reject_contraction!(stored, records) do
    received = Enum.frequencies_by(records, &release(key(&1)))

    stored
    |> Map.keys()
    |> Enum.frequencies_by(&release/1)
    |> Enum.each(fn {{namespace, release} = key, stored_count} ->
      received_count = Map.fetch!(received, key)
      accepted_loss = max(@accepted_loss, div(stored_count * @accepted_loss_percent, 100))

      if stored_count - received_count > accepted_loss,
        do:
          Repo.rollback(
            {:incomplete_export,
             %{
               namespace: namespace,
               release: release,
               stored: stored_count,
               received: received_count
             }}
          )
    end)
  end

  defp write(feed_key, records) do
    Repo.query!(
      """
      INSERT INTO platform.distro_security_packages AS stored
        (feed_key, namespace, release, package_name, entries, entry_count, content_hash)
      SELECT $1, incoming.namespace, incoming.release, incoming.package_name,
             incoming.entries::jsonb, incoming.entry_count, incoming.content_hash
      FROM unnest($2::text[], $3::text[], $4::text[], $5::text[], $6::int[], $7::bytea[])
        AS incoming(namespace, release, package_name, entries, entry_count, content_hash)
      ON CONFLICT (feed_key, namespace, release, package_name) DO UPDATE
      SET entries = EXCLUDED.entries,
          entry_count = EXCLUDED.entry_count,
          content_hash = EXCLUDED.content_hash,
          updated_at = EXCLUDED.updated_at
      """,
      [
        feed_key,
        Enum.map(records, & &1.namespace),
        Enum.map(records, & &1.release),
        Enum.map(records, & &1.package_name),
        Enum.map(records, & &1.entries),
        Enum.map(records, & &1.entry_count),
        Enum.map(records, & &1.content_hash)
      ]
    )
  end

  defp delete(feed_key, keys) do
    Repo.query!(
      """
      DELETE FROM platform.distro_security_packages AS stored
      USING unnest($2::text[], $3::text[], $4::text[])
        AS removed(namespace, release, package_name)
      WHERE stored.feed_key = $1
        AND stored.namespace = removed.namespace
        AND stored.release = removed.release
        AND stored.package_name = removed.package_name
      """,
      [
        feed_key,
        Enum.map(keys, &elem(&1, 0)),
        Enum.map(keys, &elem(&1, 1)),
        Enum.map(keys, &elem(&1, 2))
      ]
    )
  end

  defp queue_devices(package_type, keys) do
    keys
    |> Enum.map(fn {namespace, release, package_name} ->
      {package_type, namespace, release, package_name}
    end)
    |> EndpointVulnerabilityMatcher.queue_devices_with_source_scopes()
  end
end

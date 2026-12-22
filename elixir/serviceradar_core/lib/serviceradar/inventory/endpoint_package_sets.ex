defmodule ServiceRadar.Inventory.EndpointPackageSets do
  @moduledoc """
  The packages of a scan, stored as one shared list of package numbers.

  `endpoint_packages` has one row per distinct package version and origin with a
  number that is never reused. A package set is the sorted list of the numbers a
  scan found.
  Sets are immutable and identified by a hash of that list, so hosts with the same
  packages share one row, and a package list that is already known writes nothing.
  """

  import Ecto.Query

  alias ServiceRadar.EventWriter.BulkInsert
  alias ServiceRadar.Inventory.EndpointInventoryPackageSet
  alias ServiceRadar.Repo

  @prefix "platform"
  @packages "endpoint_packages"
  @sets "endpoint_package_sets"

  # What hosts report about a package version. The last reported value is kept.
  @described [
    :primary_cpe,
    :cpes,
    :package_manager,
    :name,
    :version,
    :architecture,
    :ecosystem,
    :metadata,
    :purl,
    :supplier,
    :license,
    :source,
    :evidence,
    :component_metadata
  ]

  @default_build_limit 5_000
  @default_prune_batch_size 500
  @query_timeout_ms 120_000

  @type stored :: %{set_ref: binary(), package_refs: %{String.t() => binary()}}

  @doc """
  Stores the set of the normalized `packages` and returns it with the id of each
  package by its coordinate key. Runs in the caller's transaction.
  """
  @spec store([map()], DateTime.t()) :: stored()
  def store(packages, now) do
    rows =
      packages
      |> Enum.map(&package_row(&1, now))
      |> Enum.uniq_by(& &1.coordinate_key)
      # Scans of other hosts write the same rows. One order prevents deadlocks.
      |> Enum.sort_by(& &1.coordinate_key)

    known = load_numbers(Enum.map(rows, & &1.coordinate_key))
    {present, missing} = Enum.split_with(rows, &Map.has_key?(known, &1.coordinate_key))
    numbers = Map.merge(known, insert_missing(missing))
    ordinals = numbers |> Map.values() |> Enum.map(& &1.ordinal) |> Enum.sort()

    %{
      set_ref: find_set(ordinals) || store_new_set(ordinals, present, known, now),
      package_refs: Map.new(numbers, fn {coordinate_key, %{id: id}} -> {coordinate_key, id} end)
    }
  end

  @doc """
  Builds the set of up to `:limit` current scans that have none, from their rows
  in `endpoint_inventory_packages`. These are the scans that were stored before
  sets existed and the hosts that stopped reporting. Returns how many were built.
  """
  @spec build_missing(keyword()) :: {:ok, non_neg_integer()}
  def build_missing(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    scan_refs =
      Repo.all(
        from(s in "endpoint_inventory_scans",
          where: s.current and is_nil(s.package_set_ref),
          order_by: s.id,
          limit: ^Keyword.get(opts, :limit, @default_build_limit),
          select: s.id
        ),
        prefix: @prefix
      )

    {:ok, Enum.count(scan_refs, &build_scan_set(&1, now))}
  end

  @doc """
  Deletes the sets that no scan refers to, `:batch_size` at a time, and returns
  how many were deleted.
  """
  @spec prune_unused(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def prune_unused(opts \\ []) do
    prune_batches(Keyword.get(opts, :batch_size, @default_prune_batch_size), 0)
  end

  defp package_row(package, now) do
    package
    |> EndpointInventoryPackageSet.endpoint_package_row(now)
    |> Map.merge(%{
      purl: package.purl,
      supplier: package.supplier,
      license: package.license,
      source: package.source,
      # Where a library was found belongs to the host and not to the package.
      evidence: Map.delete(package.evidence || %{}, "paths"),
      component_metadata: package.metadata || %{}
    })
  end

  defp load_numbers([]), do: %{}

  defp load_numbers(coordinate_keys) do
    from(p in @packages,
      where: p.coordinate_key in ^coordinate_keys,
      select: %{coordinate_key: p.coordinate_key, id: p.id, ordinal: p.ordinal}
    )
    |> Repo.all(prefix: @prefix)
    |> Map.new(&{&1.coordinate_key, &1})
  end

  defp insert_missing(rows) do
    {_count, inserted} =
      BulkInsert.insert_all(@packages, rows,
        prefix: @prefix,
        on_conflict: :nothing,
        conflict_target: [:coordinate_key],
        returning: [:id, :ordinal, :coordinate_key]
      )

    inserted = Map.new(inserted, &{&1.coordinate_key, &1})

    # Another scan stored these between the lookup and the insert.
    rows
    |> Enum.map(& &1.coordinate_key)
    |> Enum.reject(&Map.has_key?(inserted, &1))
    |> load_numbers()
    |> Map.merge(inserted)
  end

  defp store_new_set(ordinals, present, known, now) do
    refresh_descriptions(present, known)

    insert_set(ordinals, now)
  end

  # A conflict is the same set, stored by another scan in the meantime. Retention
  # can delete that set before it is locked here, and then it is inserted again.
  defp insert_set(ordinals, now) do
    row = %{hash: hash(ordinals), ordinals: ordinals, inserted_at: now}

    case Repo.insert_all(@sets, [row],
           prefix: @prefix,
           on_conflict: :nothing,
           conflict_target: [:hash],
           returning: [:id]
         ) do
      {1, [%{id: id}]} -> id
      {0, []} -> find_set(ordinals) || insert_set(ordinals, now)
    end
  end

  # The lock keeps retention from deleting the set before the scan refers to it.
  defp find_set(ordinals) do
    Repo.one(
      from(s in @sets, where: s.hash == ^hash(ordinals), select: s.id, lock: "FOR KEY SHARE"),
      prefix: @prefix
    )
  end

  defp hash(ordinals),
    do: :crypto.hash(:sha256, for(ordinal <- ordinals, into: <<>>, do: <<ordinal::32>>))

  defp refresh_descriptions(rows, known) do
    stored = load_descriptions(rows)

    changed =
      rows
      |> Enum.reject(&(Map.take(&1, @described) == Map.get(stored, &1.coordinate_key)))
      # The row exists, so giving its number keeps the sequence from advancing.
      |> Enum.map(&Map.merge(&1, Map.fetch!(known, &1.coordinate_key)))

    BulkInsert.insert_all(@packages, changed,
      prefix: @prefix,
      on_conflict: {:replace, [:updated_at | @described]},
      conflict_target: [:coordinate_key]
    )
  end

  defp load_descriptions([]), do: %{}

  defp load_descriptions(rows) do
    coordinate_keys = Enum.map(rows, & &1.coordinate_key)

    from(p in @packages,
      where: p.coordinate_key in ^coordinate_keys,
      select: {p.coordinate_key, map(p, ^@described)}
    )
    |> Repo.all(prefix: @prefix)
    |> Map.new()
  end

  # Locks packages, then the set, then the scan, in the order a report does, so
  # the two cannot deadlock. A newer scan can have replaced this one since it was
  # selected. Then nothing of the work is kept.
  defp build_scan_set(scan_ref, now) do
    result =
      Repo.transaction(
        fn ->
          describe_reported_packages(scan_ref)
          ordinals = reported_ordinals(scan_ref)
          set_ref = find_set(ordinals) || insert_set(ordinals, now)

          {updated, _} =
            Repo.update_all(
              from(s in "endpoint_inventory_scans",
                where: s.id == ^scan_ref and s.current and is_nil(s.package_set_ref)
              ),
              [set: [package_set_ref: set_ref]],
              prefix: @prefix
            )

          if updated == 0, do: Repo.rollback(:scan_replaced)
        end,
        timeout: @query_timeout_ms
      )

    case result do
      {:ok, _} -> true
      {:error, :scan_replaced} -> false
    end
  end

  defp reported_ordinals(scan_ref) do
    Repo.all(
      from(reported in "endpoint_inventory_packages",
        join: package in @packages,
        on: package.id == reported.endpoint_package_ref,
        where: reported.scan_ref == ^scan_ref,
        distinct: true,
        order_by: package.ordinal,
        select: package.ordinal
      ),
      prefix: @prefix
    )
  end

  defp describe_reported_packages(scan_ref) do
    Repo.query!(
      """
      WITH reported AS (
        SELECT DISTINCT ON (endpoint_package_ref) *
        FROM platform.endpoint_inventory_packages
        WHERE scan_ref = $1
      ), undescribed AS MATERIALIZED (
        SELECT package.id
        FROM platform.endpoint_packages AS package
        JOIN reported ON reported.endpoint_package_ref = package.id
        WHERE package.evidence IS NULL
        ORDER BY package.coordinate_key COLLATE "C"
        FOR NO KEY UPDATE OF package
      )
      UPDATE platform.endpoint_packages AS package
      SET purl = reported.purl,
          supplier = reported.supplier,
          license = reported.license,
          source = reported.source,
          evidence = reported.evidence - 'paths',
          component_metadata = reported.metadata
      FROM undescribed
      JOIN reported ON reported.endpoint_package_ref = undescribed.id
      WHERE package.id = undescribed.id
      """,
      [scan_ref],
      timeout: @query_timeout_ms
    )
  end

  defp prune_batches(batch_size, deleted) do
    case Repo.transaction(fn -> prune_batch(batch_size) end, timeout: @query_timeout_ms) do
      {:ok, {selected, count}} when selected < batch_size -> {:ok, deleted + count}
      {:ok, {_selected, count}} -> prune_batches(batch_size, deleted + count)
      {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} -> {:ok, deleted}
      {:error, reason} -> {:error, reason}
    end
  end

  # The delete looks for references again, because a scan can have referred to the
  # set until this transaction locked it.
  defp prune_batch(batch_size) do
    selected =
      prune_query(
        """
        SELECT package_set.id
        FROM platform.endpoint_package_sets AS package_set
        WHERE #{unused("package_set")}
        LIMIT $1
        FOR UPDATE SKIP LOCKED
        """,
        [batch_size]
      )

    {selected.num_rows, delete_unused(List.flatten(selected.rows))}
  end

  defp delete_unused([]), do: 0

  defp delete_unused(set_refs) do
    prune_query(
      """
      DELETE FROM platform.endpoint_package_sets AS package_set
      WHERE package_set.id = ANY($1::uuid[]) AND #{unused("package_set")}
      """,
      [set_refs]
    ).num_rows
  end

  defp prune_query(sql, params) do
    case Repo.query(sql, params, timeout: @query_timeout_ms) do
      {:ok, result} -> result
      {:error, error} -> Repo.rollback(error)
    end
  end

  defp unused(set) do
    """
    NOT EXISTS (
      SELECT 1 FROM platform.endpoint_inventory_scans AS scan
      WHERE scan.package_set_ref = #{set}.id
    )
    """
  end
end

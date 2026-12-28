defmodule ServiceRadar.SNMP.ShippedCatalogSeeder do
  @moduledoc """
  Idempotently seeds the shipped SNMP MIB catalog metadata (`detail.jsonl.gz` or
  `detail.jsonl`) into `platform.snmp_mib_catalogs`, `platform.snmp_mib_modules`,
  and `platform.snmp_mib_objects` so the MIB Browser and search work out of the box.

  Runs once per coordinator boot in a temporary task (never blocking startup)
  using three phases so PgBouncer transaction pooling (`POOL_SIZE=10`) is never
  pinned during a cold 1.29M-row seed:

  1. Short claim transaction under a PostgreSQL advisory lock: skip if an active
     row matches `catalog.bin`'s SHA-256 (`:unchanged`) or a fresh staged row is
     already in progress (`:in_progress`); otherwise remove stale/failed staged
     rows and insert a new `status = 'staged'` row.
  2. Per-batch `Repo.insert_all/3` commits (2,000 rows per batch,
     `on_conflict: :nothing`) outside any long transaction. On failure, the
     staged catalog row is deleted (`ON DELETE CASCADE`).
  3. Short promote transaction under the advisory lock: supersede older active
     `shipped` rows and mark the new row `status = 'active', is_active = true`.
  """

  alias ServiceRadar.Repo
  alias ServiceRadar.SNMP.MibCatalogLoader

  require Logger

  @default_detail_path "/usr/share/serviceradar/mibs/detail.jsonl.gz"
  @advisory_lock_key "serviceradar.snmp_mib_shipped_catalog"
  @batch_size 2_000
  @stale_staged_minutes 15
  @valid_kinds ~w(node scalar table row column notification enterprise)

  @type result ::
          {:ok, :unchanged | :in_progress | :missing_files}
          | {:ok, %{sha256: String.t(), modules: non_neg_integer(), oids: non_neg_integer()}}
          | {:error, term()}

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {Task, :start_link, [fn -> run(opts) end]},
      restart: :temporary
    }
  end

  @doc "Returns the configured or default shipped detail JSONL path."
  @spec shipped_detail_path() :: String.t()
  def shipped_detail_path do
    Application.get_env(:serviceradar_core, :snmp_mib_shipped_detail_path) ||
      System.get_env("SERVICERADAR_SNMP_MIB_DETAIL") ||
      @default_detail_path
  end

  @doc """
  Seeds the shipped catalog into CNPG if both `catalog.bin` and the detail file
  exist and no active `shipped` row already matches `catalog.bin`'s SHA-256.
  """
  @spec run(keyword()) :: result()
  def run(opts \\ []) do
    catalog_path = Keyword.get(opts, :catalog_path) || MibCatalogLoader.shipped_catalog_path()
    detail_path = Keyword.get(opts, :detail_path) || shipped_detail_path()

    if File.regular?(catalog_path) and File.regular?(detail_path) do
      seed_files(catalog_path, detail_path)
    else
      Logger.debug(
        "Shipped SNMP MIB catalog files absent; skipping DB seed " <>
          "(catalog=#{catalog_path}, detail=#{detail_path})"
      )

      {:ok, :missing_files}
    end
  end

  @doc """
  Returns a line stream for a `detail.jsonl.gz` (compressed) or `detail.jsonl` file.
  """
  @spec detail_stream(Path.t()) :: Enumerable.t()
  def detail_stream(detail_path) do
    modes = if String.ends_with?(detail_path, ".gz"), do: [:compressed], else: []
    File.stream!(detail_path, :line, modes)
  end

  @doc """
  Converts a decoded `detail.jsonl` line into a `{:module, map}` or `{:oid, map}`
  row suitable for `Repo.insert_all/3`, or `:skip` for unrecognized entries.
  """
  @spec build_row(map(), binary(), DateTime.t()) ::
          {:module, map()} | {:oid, map()} | :skip
  def build_row(%{"type" => "module"} = line, catalog_id, now) do
    pack = clean_text(Map.get(line, "pack"))
    name = clean_text(Map.get(line, "module") || Map.get(line, "name"))

    if pack == "" or name == "" do
      :skip
    else
      {:module,
       %{
         id: Ecto.UUID.bingenerate(),
         catalog_id: catalog_id,
         pack: pack,
         name: name,
         file: clean_text(Map.get(line, "file")),
         file_sha256: clean_text(Map.get(line, "file_sha256")),
         revision: clean_text(Map.get(line, "revision")),
         organization: clean_text(Map.get(line, "organization")),
         contact: clean_text(Map.get(line, "contact")),
         description: clean_text(Map.get(line, "description")),
         imports: clean_string_list(Map.get(line, "imports")),
         inserted_at: now,
         updated_at: now
       }}
    end
  end

  def build_row(%{"type" => "oid"} = line, catalog_id, now) do
    oid = clean_text(Map.get(line, "oid"))
    name = clean_text(Map.get(line, "name"))

    if oid == "" or name == "" do
      :skip
    else
      {:oid,
       %{
         id: Ecto.UUID.bingenerate(),
         catalog_id: catalog_id,
         oid: oid,
         parent_oid: clean_optional_text(Map.get(line, "parent")),
         name: name,
         module_name: clean_text(Map.get(line, "module")),
         pack: clean_text(Map.get(line, "pack")),
         kind: normalize_kind(Map.get(line, "kind")),
         status: clean_text(Map.get(line, "status")),
         access: clean_text(Map.get(line, "access")),
         syntax: clean_text(Map.get(line, "syntax")),
         index_names: clean_string_list(Map.get(line, "index")),
         description: clean_text(Map.get(line, "description")),
         reference: clean_text(Map.get(line, "reference")),
         severity: clean_optional_text(Map.get(line, "severity")),
         display_hint: clean_optional_text(Map.get(line, "display_hint")),
         units: clean_optional_text(Map.get(line, "units")),
         enumerations: normalize_map(Map.get(line, "enumerations")),
         notification_objects: normalize_map_list(Map.get(line, "notification_objects")),
         inserted_at: now,
         updated_at: now
       }}
    end
  end

  def build_row(_, _catalog_id, _now), do: :skip

  # --- Internal --------------------------------------------------------------

  defp seed_files(catalog_path, detail_path) do
    {catalog_sha, catalog_size} = file_sha256_and_size(catalog_path)
    {detail_sha, _detail_size} = file_sha256_and_size(detail_path)

    case claim_staged_catalog(catalog_path, detail_path, catalog_sha, catalog_size, detail_sha) do
      {:ok, :unchanged} ->
        {:ok, :unchanged}

      {:ok, :in_progress} ->
        Logger.info("Shipped SNMP MIB catalog seed already in progress sha256=#{catalog_sha}")
        {:ok, :in_progress}

      {:ok, {:claimed, catalog_id, now}} ->
        ingest_and_promote(detail_path, catalog_id, catalog_sha, now)

      {:error, reason} ->
        Logger.warning("Failed to claim shipped SNMP MIB catalog seed: #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    error ->
      Logger.warning("Failed to seed shipped SNMP MIB catalog: #{Exception.message(error)}")
      {:error, Exception.message(error)}
  end

  defp claim_staged_catalog(catalog_path, detail_path, catalog_sha, catalog_size, detail_sha) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [@advisory_lock_key])

      cond do
        active_matches?(catalog_sha) ->
          :unchanged

        fresh_staged_exists?(catalog_sha) ->
          :in_progress

        true ->
          now = DateTime.utc_now()
          catalog_id = Ecto.UUID.bingenerate()

          Repo.query!(
            """
            DELETE FROM platform.snmp_mib_catalogs
            WHERE layer = 'shipped' AND status IN ('staged', 'failed') AND is_active = false
            """,
            []
          )

          Repo.insert_all(
            "snmp_mib_catalogs",
            [
              %{
                id: catalog_id,
                layer: "shipped",
                version: "sha256:" <> String.slice(catalog_sha, 0, 12),
                sha256: catalog_sha,
                detail_sha256: detail_sha,
                module_count: 0,
                oid_count: 0,
                byte_size: catalog_size,
                status: "staged",
                is_active: false,
                metadata: %{
                  "catalog_path" => catalog_path,
                  "detail_path" => detail_path
                },
                inserted_at: now,
                updated_at: now
              }
            ],
            prefix: "platform"
          )

          {:claimed, catalog_id, now}
      end
    end)
  end

  defp active_matches?(catalog_sha) do
    match?(
      %{rows: [[^catalog_sha]]},
      Repo.query!(
        "SELECT sha256 FROM platform.snmp_mib_catalogs WHERE layer = 'shipped' AND is_active = true LIMIT 1",
        []
      )
    )
  end

  defp fresh_staged_exists?(catalog_sha) do
    cutoff = DateTime.shift(DateTime.utc_now(), minute: -@stale_staged_minutes)

    match?(
      %{rows: [[_]]},
      Repo.query!(
        """
        SELECT 1 FROM platform.snmp_mib_catalogs
        WHERE layer = 'shipped'
          AND status = 'staged'
          AND is_active = false
          AND sha256 = $1
          AND updated_at >= $2
        LIMIT 1
        """,
        [catalog_sha, cutoff]
      )
    )
  end

  defp ingest_and_promote(detail_path, catalog_id, catalog_sha, now) do
    %{modules: module_count, oids: oid_count} =
      ingest_detail_stream(detail_path, catalog_id, now)

    case promote_staged_catalog(catalog_id, module_count, oid_count) do
      {:ok, :promoted} ->
        Logger.info(
          "Seeded shipped SNMP MIB catalog sha256=#{catalog_sha} " <>
            "modules=#{module_count} oids=#{oid_count}"
        )

        _ = MibCatalogLoader.broadcast_reload(%{layer: "shipped", sha256: catalog_sha})
        {:ok, %{sha256: catalog_sha, modules: module_count, oids: oid_count}}

      {:error, reason} ->
        cleanup_staged_catalog(catalog_id)
        Logger.warning("Failed to promote shipped SNMP MIB catalog: #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    error ->
      cleanup_staged_catalog(catalog_id)
      Logger.warning("Failed to seed shipped SNMP MIB catalog: #{Exception.message(error)}")
      {:error, Exception.message(error)}
  end

  defp promote_staged_catalog(catalog_id, module_count, oid_count) do
    Repo.transaction(fn ->
      now = DateTime.utc_now()
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [@advisory_lock_key])

      Repo.query!(
        """
        UPDATE platform.snmp_mib_catalogs
        SET is_active = false, status = 'superseded', updated_at = $1
        WHERE layer = 'shipped' AND is_active = true
        """,
        [now]
      )

      Repo.query!(
        """
        UPDATE platform.snmp_mib_catalogs
        SET module_count = $2,
            oid_count = $3,
            status = 'active',
            is_active = true,
            activated_at = $4,
            updated_at = $4
        WHERE id = $1 AND status = 'staged'
        """,
        [catalog_id, module_count, oid_count, now]
      )

      :promoted
    end)
  end

  defp cleanup_staged_catalog(catalog_id) do
    Repo.query(
      "DELETE FROM platform.snmp_mib_catalogs WHERE id = $1 AND is_active = false",
      [catalog_id]
    )

    :ok
  rescue
    _ -> :ok
  end

  defp ingest_detail_stream(detail_path, catalog_id, now) do
    initial = %{mod_buf: [], oid_buf: [], modules: 0, oids: 0}

    state =
      detail_path
      |> detail_stream()
      |> Stream.map(&String.trim/1)
      |> Stream.reject(&(&1 == ""))
      |> Enum.reduce(initial, fn raw_line, acc ->
        case Jason.decode(raw_line) do
          {:ok, %{} = line} ->
            accumulate_row(build_row(line, catalog_id, now), acc)

          {:ok, _} ->
            acc

          {:error, reason} ->
            raise "invalid detail.jsonl line: #{inspect(reason)}"
        end
      end)

    state
    |> flush_modules()
    |> flush_oids()
    |> Map.take([:modules, :oids])
  end

  defp accumulate_row(:skip, acc), do: acc

  defp accumulate_row({:module, row}, acc) do
    next = %{acc | mod_buf: [row | acc.mod_buf]}
    if length(next.mod_buf) >= @batch_size, do: flush_modules(next), else: next
  end

  defp accumulate_row({:oid, row}, acc) do
    next = %{acc | oid_buf: [row | acc.oid_buf]}
    if length(next.oid_buf) >= @batch_size, do: flush_oids(next), else: next
  end

  defp flush_modules(%{mod_buf: []} = acc), do: acc

  defp flush_modules(%{mod_buf: rows, modules: count} = acc) do
    {inserted, _} =
      Repo.insert_all("snmp_mib_modules", Enum.reverse(rows),
        prefix: "platform",
        on_conflict: :nothing,
        conflict_target: [:catalog_id, :pack, :name]
      )

    %{acc | mod_buf: [], modules: count + inserted}
  end

  defp flush_oids(%{oid_buf: []} = acc), do: acc

  defp flush_oids(%{oid_buf: rows, oids: count} = acc) do
    {inserted, _} =
      Repo.insert_all("snmp_mib_objects", Enum.reverse(rows),
        prefix: "platform",
        on_conflict: :nothing,
        conflict_target: [:catalog_id, :oid]
      )

    %{acc | oid_buf: [], oids: count + inserted}
  end

  defp file_sha256_and_size(path) do
    {hash, size} =
      path
      |> File.stream!(65_536, [])
      |> Enum.reduce({:crypto.hash_init(:sha256), 0}, fn chunk, {ctx, total} ->
        {:crypto.hash_update(ctx, chunk), total + byte_size(chunk)}
      end)

    digest = hash |> :crypto.hash_final() |> Base.encode16(case: :lower)
    {digest, size}
  end

  defp normalize_kind(kind) when is_binary(kind) do
    lowered = kind |> String.trim() |> String.downcase()
    if lowered in @valid_kinds, do: lowered, else: "node"
  end

  defp normalize_kind(_), do: "node"

  defp clean_text(nil), do: ""

  defp clean_text(value) when is_binary(value) do
    value |> String.replace(<<0>>, "") |> String.trim()
  end

  defp clean_text(value), do: value |> to_string() |> clean_text()

  defp clean_optional_text(nil), do: nil

  defp clean_optional_text(value) do
    case clean_text(value) do
      "" -> nil
      cleaned -> cleaned
    end
  end

  defp clean_string_list(list) when is_list(list) do
    list
    |> Enum.map(&clean_text/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp clean_string_list(_), do: []

  defp normalize_map(map) when is_map(map), do: map
  defp normalize_map(_), do: %{}

  defp normalize_map_list(list) when is_list(list), do: Enum.filter(list, &is_map/1)
  defp normalize_map_list(_), do: []
end

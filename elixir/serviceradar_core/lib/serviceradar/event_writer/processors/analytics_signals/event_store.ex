defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.EventStore do
  @moduledoc false

  alias ServiceRadar.EventWriter.BulkInsert
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.DatabaseErrors
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Rows

  require Logger

  def table_name, do: "ocsf_events"

  def normalize_existing_time(%DateTime{} = time), do: time

  def normalize_existing_time(%NaiveDateTime{} = time), do: DateTime.from_naive!(time, "Etc/UTC")

  def normalize_existing_time(time), do: time
  def align_existing_ocsf_event_times(rows, repo \\ ServiceRadar.Repo)

  def align_existing_ocsf_event_times(rows, repo) when is_map(rows) do
    rows
    |> Map.values()
    |> align_existing_ocsf_event_times(repo)
  end

  def align_existing_ocsf_event_times([], _repo), do: []

  def align_existing_ocsf_event_times(rows, repo) when is_list(rows) do
    {rows, _existing_id_keys} = align_existing_ocsf_event_times_with_existing_ids(rows, repo)
    rows
  end

  def align_existing_ocsf_event_times_with_existing_ids(rows, repo \\ ServiceRadar.Repo)

  def align_existing_ocsf_event_times_with_existing_ids([], _repo), do: {[], MapSet.new()}

  def align_existing_ocsf_event_times_with_existing_ids(rows, repo) when is_list(rows) do
    ids =
      rows
      |> Enum.map(&ocsf_event_id_key/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    {aligned_rows, existing_id_keys} =
      case existing_ocsf_event_times(repo, ids) do
        {:ok, existing_times} when map_size(existing_times) > 0 ->
          aligned =
            Enum.map(rows, fn row ->
              case Map.get(existing_times, ocsf_event_id_key(row)) do
                %DateTime{} = existing_time -> %{row | time: existing_time}
                _ -> row
              end
            end)

          {aligned, MapSet.new(Map.keys(existing_times))}

        _ ->
          {rows, MapSet.new()}
      end

    {dedupe_rows_by_conflict_key(aligned_rows, &ocsf_event_id_key/1), existing_id_keys}
  end

  defp existing_ocsf_event_times(_repo, []), do: {:ok, %{}}

  defp existing_ocsf_event_times(repo, ids) when is_list(ids) do
    # `ids` arrive as canonical UUID strings (via `uuid_conflict_value/1`), but
    # Postgrex encodes a `uuid[]` bind as 16-byte binaries, so dump them back to
    # binary before the query — otherwise the bind fails with an EncodeError.
    binary_ids = ids |> Enum.map(&uuid_to_binary/1) |> Enum.reject(&is_nil/1)

    if binary_ids == [] do
      {:ok, %{}}
    else
      sql = """
      SELECT id::text, min(time)
      FROM platform.ocsf_events
      WHERE id = ANY($1::uuid[])
      GROUP BY id
      """

      case repo.query(sql, [binary_ids]) do
        {:ok, %{rows: rows}} ->
          {:ok, Map.new(rows, &existing_ocsf_time_row/1)}

        {:error, reason} = error ->
          DatabaseErrors.record_statement_error(reason, sql)

          Logger.warning("Failed to load existing OCSF event times",
            reason: inspect(reason),
            sqlstate: DatabaseErrors.extract_sqlstate(reason),
            count: length(binary_ids)
          )

          error
      end
    end
  end

  def recordable_ocsf_row?(%{id: <<_::128>>, time: %DateTime{}}), do: true

  def recordable_ocsf_row?(%{id: id, time: %DateTime{}}) when is_binary(id) do
    match?({:ok, _uuid}, Ecto.UUID.cast(id))
  end

  def recordable_ocsf_row?(_row), do: false

  defp existing_ocsf_time_row([id, %DateTime{} = time]), do: {uuid_conflict_value(id), time}

  defp existing_ocsf_time_row([id, %NaiveDateTime{} = time]) do
    {uuid_conflict_value(id), DateTime.from_naive!(time, "Etc/UTC")}
  end

  defp existing_ocsf_time_row([id, time]), do: {uuid_conflict_value(id), time}

  def ocsf_event_id_key(%{id: id}), do: uuid_conflict_value(id)
  def ocsf_event_id_key(%{"id" => id}), do: uuid_conflict_value(id)
  def ocsf_event_id_key(_row), do: nil

  def ocsf_event_conflict_key(%{id: id, time: time}),
    do: {time_conflict_value(time), uuid_conflict_value(id)}

  def ocsf_event_conflict_key(%{"id" => id, "time" => time}),
    do: {time_conflict_value(time), uuid_conflict_value(id)}

  def ocsf_event_conflict_key(_row), do: nil

  def uuid_conflict_value(<<_::128>> = id) do
    case Ecto.UUID.load(id) do
      {:ok, uuid} -> uuid
      :error -> id
    end
  end

  def uuid_conflict_value(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> id
    end
  end

  def uuid_conflict_value(id), do: id

  # Inverse of `uuid_conflict_value/1` for query binds: canonical UUID string -> 16-byte binary.
  def uuid_to_binary(<<_::128>> = id), do: id

  def uuid_to_binary(id) when is_binary(id) do
    case Ecto.UUID.dump(id) do
      {:ok, binary} -> binary
      :error -> nil
    end
  end

  def uuid_to_binary(_), do: nil

  def time_conflict_value(%DateTime{} = time), do: DateTime.to_unix(time, :microsecond)

  def time_conflict_value(%NaiveDateTime{} = time) do
    time
    |> DateTime.from_naive!("Etc/UTC")
    |> DateTime.to_unix(:microsecond)
  end

  def time_conflict_value(time), do: time

  def dedupe_rows_by_conflict_key(rows, key_fun) when is_list(rows) and is_function(key_fun, 1) do
    rows
    |> Enum.reduce(%{}, fn row, acc ->
      Map.put(acc, key_fun.(row), row)
    end)
    |> Map.values()
    |> Enum.sort_by(&ocsf_event_conflict_key/1)
  end

  def insert_ocsf_rows(rows, opts) do
    BulkInsert.insert_all(
      table_name(),
      Enum.map(rows, &Map.drop(&1, Rows.admission_keys())),
      opts
    )
  end
end

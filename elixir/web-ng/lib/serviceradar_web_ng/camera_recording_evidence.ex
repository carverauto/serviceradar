defmodule ServiceRadarWebNG.CameraRecordingEvidence do
  @moduledoc """
  Optional receipt coverage for recordings the viewer can already see.

  The connector gets exact catalog identities, never a camera search or date
  range. A reply is useful only for the ordered request whose bytes it names.
  Receipt coverage says nothing about unrecorded intervals or live frames.
  """

  alias ServiceRadar.Camera.RecordingCatalogEntry
  alias ServiceRadar.NATS.Connection

  require Ash.Query

  @schema "integrity.evidence.coverage.v1"
  @subject "integrity.rpc.evidence.capabilities.v1"
  @fields [
    :camera_source_id,
    :stream_profile_id,
    :recording_block_id,
    :descriptor_sha256,
    :timeline_start_us,
    :timeline_end_us
  ]
  @batch_size 512
  @max_blocks 8192

  defstruct state: :unavailable,
            profile: "production",
            total: 0,
            covered: 0,
            entries: MapSet.new(),
            latest: MapSet.new(),
            bands: []

  def enabled?, do: Application.get_env(:serviceradar_web_ng, :recording_evidence_enabled, false) == true

  @doc """
  Returns true when the evidence summary confirms at least one receipted block.
  """
  def covered?(%__MODULE__{state: state, covered: count})
      when state in [:secured, :partial, :test] and is_integer(count) and count > 0, do: true

  def covered?(_evidence), do: false

  @doc """
  Returns true when a clip's catalog entry has a confirmed receipt in the evidence summary.
  """
  def clip_covered?(%__MODULE__{entries: %MapSet{} = entries}, %{catalog_entry_id: id}) when is_binary(id) and id != "" do
    MapSet.member?(entries, id)
  end

  def clip_covered?(_evidence, _clip), do: false

  # Keep the LiveView task payload independent of playlists, hold details and media.
  def window(coverage) do
    %{
      blocks: Enum.map(coverage.blocks, &Map.take(&1, [:id, :copy_state | @fields])),
      from_us: coverage.from_us,
      to_us: coverage.to_us,
      gaps: Enum.map(Map.get(coverage, :gaps, []), &Map.take(&1, [:start_us, :effective_end_us]))
    }
  end

  def fetch(coverage, other_camera_ids, scope, opts \\ []) do
    request = Keyword.get(opts, :request, &request/1)

    profile =
      Keyword.get(opts, :profile, Application.get_env(:serviceradar_web_ng, :recording_evidence_profile, "production"))

    blocks = coverage.blocks

    if length(blocks) > @max_blocks do
      %__MODULE__{state: :too_large}
    else
      others = latest_blocks(other_camera_ids, scope)

      candidates =
        blocks
        |> Enum.filter(&playable?/1)
        |> Enum.concat(others)
        |> Enum.filter(&valid?/1)

      case query(candidates, request, profile) do
        {:ok, receipts} -> summarize(coverage, others, receipts, profile)
        :error -> %__MODULE__{}
      end
    end
  end

  # The switcher contains just one authorized page. Use one scoped query
  # for its newest sealed blocks, independently of the active time window.
  defp latest_blocks([], _scope), do: []

  defp latest_blocks(ids, scope) do
    RecordingCatalogEntry
    |> Ash.Query.filter(
      camera_source_id in ^ids and not is_nil(recording_block_id) and
        is_nil(quarantine_reason) and local_state != :quarantined and
        (local_state == :present or archive_state == :verified) and timeline_start_us < timeline_end_us
    )
    |> Ash.Query.select([:id | @fields])
    |> Ash.Query.distinct(:camera_source_id)
    |> Ash.Query.distinct_sort(timeline_end_us: :desc, id: :desc)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, rows} -> rows
      {:error, _} -> []
    end
  end

  defp playable?(%{copy_state: state}) do
    state in [:local_only, :local_only_after_archive, :pending_archive, :local_and_archived, :archive_only]
  end

  defp playable?(_), do: false

  defp valid?(%{
         id: id,
         camera_source_id: camera,
         stream_profile_id: profile,
         recording_block_id: block,
         descriptor_sha256: digest,
         timeline_start_us: first,
         timeline_end_us: last
       })
       when is_binary(id) and is_binary(camera) and is_binary(profile) and is_binary(block) and is_binary(digest) and
              is_integer(first) and is_integer(last) and first < last do
    Enum.all?([camera, profile, block], &Regex.match?(~r/\A[a-zA-Z0-9_-]{1,128}\z/, &1)) and
      Regex.match?(~r/\A[0-9a-f]{64}\z/, digest)
  end

  defp valid?(_), do: false

  defp query(_, _, profile) when profile not in ["production", "test"], do: :error

  defp query(rows, request, profile) do
    rows
    |> Enum.chunk_every(@batch_size)
    |> Enum.reduce_while({:ok, MapSet.new()}, fn batch, {:ok, seen} ->
      body = Jason.encode!(%{schema: @schema, profile: profile, blocks: Enum.map(batch, &Map.take(&1, @fields))})
      hash = :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)
      ids = batch |> Enum.map(& &1.id) |> List.to_tuple()

      with {:ok, response} when is_binary(response) and byte_size(response) <= 8192 <- request.(body),
           {:ok, %{"schema" => @schema, "profile" => ^profile, "request_sha256" => ^hash, "covered" => covered}}
           when is_list(covered) <-
             Jason.decode(response),
           true <- valid_indices?(covered, tuple_size(ids)) do
        {:cont, {:ok, Enum.reduce(covered, seen, &MapSet.put(&2, elem(ids, &1)))}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp valid_indices?(indices, size) do
    Enum.all?(indices, &(is_integer(&1) and &1 >= 0 and &1 < size)) and
      Enum.uniq(indices) == indices
  end

  defp request(body) do
    # A dedicated reply subject keeps this grant separate from general inbox traffic.
    reply = "integrity.replies.coverage.v1." <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

    with {:ok, conn} <- Connection.get(),
         {:ok, sid} <- Gnat.sub(conn, self(), reply) do
      try do
        with :ok <- Gnat.pub(conn, @subject, body, reply_to: reply) do
          receive do
            {:msg, %{topic: ^reply, body: data}} -> {:ok, data}
          after
            1_500 -> {:error, :timeout}
          end
        end
      after
        Gnat.unsub(conn, sid)
      end
    end
  catch
    :exit, _ -> {:error, :disconnected}
  end

  defp summarize(coverage, others, receipts, profile) do
    covered = Enum.filter(coverage.blocks, &MapSet.member?(receipts, Map.get(&1, :id)))
    total = length(coverage.blocks)
    count = length(covered)

    state =
      cond do
        total == 0 -> :empty
        count == 0 -> :none
        profile == "test" -> :test
        count == total -> :secured
        true -> :partial
      end

    %__MODULE__{
      state: state,
      profile: profile,
      total: total,
      covered: count,
      entries: MapSet.new(covered, & &1.id),
      latest: others |> Enum.filter(&MapSet.member?(receipts, &1.id)) |> MapSet.new(& &1.camera_source_id),
      bands: bands(coverage, receipts)
    }
  end

  # A time range can include multiple profiles. Show a mark only where a
  # receipted block is present and no gap or unconfirmed block overlaps it.
  defp bands(%{from_us: first, to_us: last} = coverage, receipts)
       when is_integer(first) and is_integer(last) and first < last do
    events =
      Enum.flat_map(coverage.blocks, fn block ->
        kind = if MapSet.member?(receipts, Map.get(block, :id)), do: :sealed, else: :exclude
        boundaries(block[:timeline_start_us], block[:timeline_end_us], first, last, kind)
      end)

    gaps =
      Enum.flat_map(Map.get(coverage, :gaps, []), fn gap ->
        boundaries(gap[:start_us], gap[:effective_end_us] || last, first, last, :exclude)
      end)

    {_, _, _, intervals} =
      (events ++ gaps)
      |> Enum.sort()
      |> Enum.reduce({first, 0, 0, []}, fn {at, signed, excluded}, {prev, count, blockers, acc} ->
        next = if count > 0 and blockers == 0 and prev < at, do: extend(acc, prev, at), else: acc
        {at, count + signed, blockers + excluded, next}
      end)

    Enum.map(intervals, fn {a, b} ->
      %{top: (last - b) * 100 / (last - first), height: (b - a) * 100 / (last - first)}
    end)
  end

  defp bands(_, _), do: []

  defp boundaries(a, b, first, last, kind) when is_integer(a) and is_integer(b) and a < last and b > first and a < b do
    if kind == :sealed do
      [{max(a, first), 1, 0}, {min(b, last), -1, 0}]
    else
      [{max(a, first), 0, 1}, {min(b, last), 0, -1}]
    end
  end

  defp boundaries(_, _, _, _, _), do: []

  defp extend([{start, a} | rest], a, b), do: [{start, b} | rest]
  defp extend(rest, a, b), do: [{a, b} | rest]
end

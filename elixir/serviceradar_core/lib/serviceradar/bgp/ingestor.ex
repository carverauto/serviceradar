defmodule ServiceRadar.BGP.Ingestor do
  @moduledoc """
  BGP observation ingestion with protocol-agnostic interface.

  Handles upsert logic for BGP observations with deduplication and aggregation.
  Supports multiple data sources (NetFlow, sFlow, BMP) writing to common schema.

  ## Usage

      # Single observation
      {:ok, observation_id} = Ingestor.upsert_observation(%{
        timestamp: ~U[2026-02-15 12:00:00Z],
        source_protocol: "netflow",
        as_path: [64512, 64513, 8075],
        bgp_communities: [6553800, 4294967041],
        src_ip: "192.168.1.100",
        dst_ip: "8.8.8.8",
        bytes: 1500,
        packets: 1,
        metadata: %{sampler_address: "10.0.1.1"}
      })

      # Batch observations
      {:ok, observation_ids} = Ingestor.batch_upsert_observations([...])

  ## Deduplication

  Observations are deduplicated on (time_bucket(1 minute), source_protocol,
  as_path, communities, src_ip, dst_ip). Multiple observations with the same
  key increment aggregation columns (total_bytes, total_packets, flow_count).

  ## PubSub Notifications

  Broadcasts to Phoenix.PubSub "bgp:observations" topic on create/update:
  - `{:bgp_observation, :created, observation_id, metadata}`
  - `{:bgp_observation, :updated, observation_id, metadata}`
  """

  alias ServiceRadar.Repo

  require Logger

  @max_batch_size 1000

  @upsert_sql """
  INSERT INTO platform.bgp_routing_info (
    id,
    timestamp,
    source_protocol,
    as_path,
    bgp_communities,
    src_ip,
    dst_ip,
    total_bytes,
    total_packets,
    flow_count,
    metadata,
    created_at
  ) VALUES (
    $11::uuid,
    $1,
    $2,
    $3,
    $4,
    ($5::text)::inet,
    ($6::text)::inet,
    $7,
    $8,
    $9,
    $10,
    NOW()
  )
  ON CONFLICT (
    timestamp,
    source_protocol,
    as_path,
    COALESCE(bgp_communities, ARRAY[]::integer[]),
    COALESCE(src_ip::text, ''),
    COALESCE(dst_ip::text, '')
  )
  DO UPDATE SET
    total_bytes = bgp_routing_info.total_bytes + EXCLUDED.total_bytes,
    total_packets = bgp_routing_info.total_packets + EXCLUDED.total_packets,
    flow_count = bgp_routing_info.flow_count + EXCLUDED.flow_count
  RETURNING id
  """

  @idempotent_upsert_sql """
  WITH receipt AS (
    INSERT INTO platform.bgp_observation_receipts (
      idempotency_key,
      bucket_timestamp,
      created_at
    ) VALUES (
      $12,
      $1,
      NOW()
    )
    ON CONFLICT (idempotency_key, bucket_timestamp) DO NOTHING
    RETURNING 1
  )
  INSERT INTO platform.bgp_routing_info (
    id,
    timestamp,
    source_protocol,
    as_path,
    bgp_communities,
    src_ip,
    dst_ip,
    total_bytes,
    total_packets,
    flow_count,
    metadata,
    created_at
  )
  SELECT
    $11::uuid,
    $1,
    $2,
    $3,
    $4,
    ($5::text)::inet,
    ($6::text)::inet,
    $7,
    $8,
    $9,
    $10,
    NOW()
  WHERE EXISTS (SELECT 1 FROM receipt)
  ON CONFLICT (
    timestamp,
    source_protocol,
    as_path,
    COALESCE(bgp_communities, ARRAY[]::integer[]),
    COALESCE(src_ip::text, ''),
    COALESCE(dst_ip::text, '')
  )
  DO UPDATE SET
    total_bytes = bgp_routing_info.total_bytes + EXCLUDED.total_bytes,
    total_packets = bgp_routing_info.total_packets + EXCLUDED.total_packets,
    flow_count = bgp_routing_info.flow_count + EXCLUDED.flow_count
  RETURNING id
  """

  @lookup_existing_id_sql """
  SELECT id
  FROM platform.bgp_routing_info
  WHERE timestamp = $1
    AND source_protocol = $2
    AND as_path = $3
    AND COALESCE(bgp_communities, ARRAY[]::integer[]) = COALESCE($4::integer[], ARRAY[]::integer[])
    AND COALESCE(src_ip::text, '') = COALESCE((($5::text)::inet)::text, '')
    AND COALESCE(dst_ip::text, '') = COALESCE((($6::text)::inet)::text, '')
  LIMIT 1
  """

  @doc """
  Upsert a single BGP observation.

  ## Parameters
    * `attrs` - Map with observation attributes:
      - `timestamp` (required) - DateTime
      - `source_protocol` (required) - "netflow" | "sflow" | "bgp_peering"
      - `as_path` (required) - List of AS numbers [integer]
      - `bgp_communities` (optional) - List of community values [integer]
      - `src_ip` (optional) - Source IP address string
      - `dst_ip` (optional) - Destination IP address string
      - `bytes` (optional) - Bytes for this observation (default: 0)
      - `packets` (optional) - Packets for this observation (default: 0)
      - `idempotency_key` (optional) - Stable key for redelivery deduplication
      - `metadata` (optional) - Additional context map

  ## Returns
    * `{:ok, observation_id}` - UUID of created/updated observation
    * `{:error, reason}` - Validation or database error

  ## Examples

      iex> upsert_observation(%{
      ...>   timestamp: ~U[2026-02-15 12:00:00Z],
      ...>   source_protocol: "netflow",
      ...>   as_path: [64512, 8075],
      ...>   bytes: 1000
      ...> })
      {:ok, "550e8400-e29b-41d4-a716-446655440000"}
  """
  def upsert_observation(attrs) do
    with {:ok, prepared} <- prepare_observation(attrs),
         {:ok, observation_id, status} <- do_upsert(prepared) do
      if status == :applied do
        broadcast_observation(:created, observation_id, prepared)
      end

      {:ok, observation_id}
    end
  end

  @doc """
  Batch upsert multiple BGP observations.

  Processes up to #{@max_batch_size} observations per transaction.
  Larger batches are automatically split.

  ## Parameters
    * `observations` - List of observation attribute maps

  ## Returns
    * `{:ok, [observation_ids]}` - List of UUIDs
    * `{:error, reason}` - If batch fails

  ## Examples

      iex> batch_upsert_observations([
      ...>   %{timestamp: ~U[...], source_protocol: "netflow", as_path: [64512, 8075]},
      ...>   %{timestamp: ~U[...], source_protocol: "netflow", as_path: [64512, 15169]}
      ...> ])
      {:ok, ["uuid1", "uuid2"]}
  """
  def batch_upsert_observations(observations) when is_list(observations) do
    with {:ok, prepared} <- prepare_batch(observations) do
      upsert_prepared_batch(prepared)
    end
  end

  @doc false
  def upsert_prepared_batch(prepared) do
    prepared
    |> Enum.chunk_every(@max_batch_size)
    |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc_ids} ->
      case process_batch(batch) do
        {:ok, results} ->
          Enum.each(results, fn
            {id, attrs, :applied} when not is_nil(id) ->
              broadcast_observation(:created, id, attrs)

            _ ->
              :ok
          end)

          ids = Enum.map(results, fn {id, _attrs, _status} -> id end)
          {:cont, {:ok, acc_ids ++ ids}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  @doc false
  def prepare_batch(observations) when is_list(observations) do
    observations
    |> Enum.reduce_while({:ok, []}, fn attrs, {:ok, acc} ->
      case prepare_observation(attrs) do
        {:ok, prepared} -> {:cont, {:ok, [prepared | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} ->
        prepared =
          reversed
          |> Enum.reverse()
          |> dedup_by_idempotency_key()
          |> Enum.sort_by(&lock_order_key/1)

        {:ok, prepared}

      {:error, _} = error ->
        error
    end
  end

  @doc false
  def conflict_key(attrs) do
    {
      DateTime.to_unix(attrs[:timestamp], :microsecond),
      attrs[:source_protocol],
      attrs[:as_path] || [],
      attrs[:bgp_communities] || [],
      normalize_ip(attrs[:src_ip]) || "",
      normalize_ip(attrs[:dst_ip]) || ""
    }
  end

  # Private functions

  defp prepare_observation(attrs) do
    with :ok <- validate_observation(attrs),
         {:ok, bucketed_attrs} <- bucket_timestamp(attrs) do
      {:ok,
       Map.put(
         bucketed_attrs,
         :idempotency_key,
         normalize_idempotency_key(attrs[:idempotency_key])
       )}
    end
  end

  defp validate_observation(attrs) do
    with :ok <- validate_source_protocol(attrs[:source_protocol]),
         :ok <- validate_as_path(attrs[:as_path]),
         :ok <- validate_bgp_communities(attrs[:bgp_communities]) do
      validate_idempotency_key(attrs[:idempotency_key])
    end
  end

  defp validate_source_protocol(protocol) when protocol in ["netflow", "sflow", "bgp_peering"],
    do: :ok

  defp validate_source_protocol(nil), do: {:error, "source_protocol is required"}

  defp validate_source_protocol(protocol),
    do: {:error, "Invalid source_protocol: #{protocol}. Must be netflow, sflow, or bgp_peering"}

  defp validate_as_path([_ | _] = as_path) do
    if Enum.all?(as_path, &valid_as_number?/1) do
      :ok
    else
      {:error, "AS path contains invalid AS numbers (must be 1-4294967295)"}
    end
  end

  defp validate_as_path([]), do: {:error, "AS path cannot be empty"}
  defp validate_as_path(nil), do: {:error, "AS path is required"}
  defp validate_as_path(_), do: {:error, "AS path must be a list of integers"}

  defp validate_bgp_communities(nil), do: :ok
  defp validate_bgp_communities([]), do: :ok

  defp validate_bgp_communities(communities) when is_list(communities) do
    if Enum.all?(communities, &valid_community?/1) do
      :ok
    else
      {:error, "BGP communities contain invalid values (must be 0-4294967295)"}
    end
  end

  defp validate_bgp_communities(_), do: {:error, "BGP communities must be a list of integers"}

  defp valid_as_number?(as) when is_integer(as) and as >= 1 and as <= 4_294_967_295, do: true
  defp valid_as_number?(_), do: false

  defp valid_community?(c) when is_integer(c) and c >= 0 and c <= 4_294_967_295, do: true
  defp valid_community?(_), do: false

  defp validate_idempotency_key(nil), do: :ok
  defp validate_idempotency_key(key) when is_binary(key), do: :ok
  defp validate_idempotency_key(_), do: {:error, "idempotency_key must be a string"}

  defp normalize_idempotency_key(nil), do: nil

  defp normalize_idempotency_key(key) when is_binary(key) do
    case String.trim(key) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp dedup_by_idempotency_key(observations) do
    {deduped, _seen} =
      Enum.reduce(observations, {[], MapSet.new()}, fn obs, {acc, seen} ->
        case obs[:idempotency_key] do
          nil ->
            {[obs | acc], seen}

          key ->
            receipt_key = {key, DateTime.to_unix(obs[:timestamp], :microsecond)}

            if MapSet.member?(seen, receipt_key) do
              {acc, seen}
            else
              {[obs | acc], MapSet.put(seen, receipt_key)}
            end
        end
      end)

    Enum.reverse(deduped)
  end

  defp lock_order_key(attrs) do
    {conflict_key(attrs), attrs[:idempotency_key] || ""}
  end

  defp bucket_timestamp(attrs) do
    timestamp = attrs[:timestamp] || DateTime.utc_now()

    # Bucket to 1-minute intervals
    bucketed =
      timestamp
      |> DateTime.truncate(:second)
      |> then(fn dt ->
        %{dt | second: 0, microsecond: {0, 6}}
      end)

    {:ok, Map.put(attrs, :timestamp, bucketed)}
  end

  defp do_upsert(attrs) do
    base_params = [
      attrs[:timestamp],
      attrs[:source_protocol],
      attrs[:as_path],
      attrs[:bgp_communities] || [],
      normalize_ip(attrs[:src_ip]),
      normalize_ip(attrs[:dst_ip]),
      attrs[:bytes] || 0,
      attrs[:packets] || 0,
      1,
      attrs[:metadata] || %{},
      Ecto.UUID.dump!(Ash.UUIDv7.generate())
    ]

    case attrs[:idempotency_key] do
      nil ->
        case Repo.query(@upsert_sql, base_params) do
          {:ok, %{rows: [[id]]}} -> {:ok, id, :applied}
          {:error, error} -> handle_query_error(error)
        end

      idempotency_key ->
        case Repo.query(@idempotent_upsert_sql, base_params ++ [idempotency_key]) do
          {:ok, %{rows: [[id]]}} -> {:ok, id, :applied}
          {:ok, %{rows: []}} -> lookup_existing_id(attrs)
          {:error, error} -> handle_query_error(error)
        end
    end
  end

  defp lookup_existing_id(attrs) do
    params = [
      attrs[:timestamp],
      attrs[:source_protocol],
      attrs[:as_path],
      attrs[:bgp_communities] || [],
      normalize_ip(attrs[:src_ip]),
      normalize_ip(attrs[:dst_ip])
    ]

    case Repo.query(@lookup_existing_id_sql, params) do
      {:ok, %{rows: [[id]]}} -> {:ok, id, :duplicate}
      {:ok, %{rows: []}} -> {:ok, nil, :duplicate}
      {:error, error} -> handle_query_error(error)
    end
  end

  defp handle_query_error(%Postgrex.Error{} = error) do
    Logger.error("BGP observation upsert failed: #{inspect(error)}")
    {:error, :database_error}
  end

  defp handle_query_error(reason) do
    Logger.error("BGP observation upsert failed: #{inspect(reason)}")
    {:error, reason}
  end

  defp normalize_ip(nil), do: nil
  defp normalize_ip(""), do: nil
  defp normalize_ip(ip) when is_binary(ip), do: ip

  defp normalize_ip(%Postgrex.INET{address: address}) do
    address |> :inet.ntoa() |> to_string()
  end

  defp process_batch(observations) do
    Repo.transaction(fn ->
      Enum.map(observations, fn obs ->
        case do_upsert(obs) do
          {:ok, id, status} -> {id, obs, status}
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end)
  end

  defp broadcast_observation(action, observation_id, attrs) do
    metadata = %{
      observation_id: observation_id,
      source_protocol: attrs[:source_protocol],
      as_path: attrs[:as_path],
      added_bytes: attrs[:bytes] || 0
    }

    Phoenix.PubSub.broadcast(
      ServiceRadarWebNG.PubSub,
      "bgp:observations",
      {:bgp_observation, action, observation_id, metadata}
    )
  rescue
    error ->
      Logger.warning("Failed to broadcast BGP observation: #{inspect(error)}")
      :ok
  end
end

defmodule ServiceRadar.Gnmi.DesiredStateBucket do
  @moduledoc """
  The NATS key-value bucket carrying compiled gNMI desired target assignments
  (`serviceradar-gnmi-desired`, stream `KV_serviceradar-gnmi-desired`).

  Hub Core writes `serviceradar.gnmi.desired_target.v1` documents keyed by
  `pool.<pool_id>.target.<b64url(device_uid)>` and pool metadata keyed by
  `pool.<pool_id>.meta`. Edge NATS leaf servers mirror this stream locally on
  `edge_<site_id>` so edge gNMI collectors continue reading desired state across
  WAN disconnects without direct Core or CNPG access.
  """

  alias Gnat.Jetstream.API.KV
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.NATS.StateBucketSizing

  @bucket "serviceradar-gnmi-desired"
  @stream "KV_" <> @bucket
  @lease_bucket "gnmi_block_leases"
  @lease_stream "KV_" <> @lease_bucket
  @default_max_bytes 4_194_304
  @default_lease_max_bytes 1_048_576
  @default_replicas 1
  @request_timeout_ms 5_000
  @keys_timeout_ms 10_000
  @duplicate_window_ns 120_000_000_000
  @task_supervisor ServiceRadar.Reload.TaskSupervisor

  @virtual_partition_count 1024
  @block_count 128
  @partitions_per_block div(@virtual_partition_count, @block_count)

  @doc "The NATS KV bucket name."
  @spec bucket() :: String.t()
  def bucket, do: @bucket

  @doc "The underlying JetStream stream name."
  @spec stream_name() :: String.t()
  def stream_name, do: @stream

  @doc "The hub gNMI block-lease NATS KV bucket name."
  @spec lease_bucket() :: String.t()
  def lease_bucket, do: @lease_bucket

  @doc "The underlying JetStream stream name for hub gNMI block leases."
  @spec lease_stream_name() :: String.t()
  def lease_stream_name, do: @lease_stream

  @doc "Default bucket max_bytes when not overridden by env."
  @spec default_max_bytes() :: pos_integer()
  def default_max_bytes, do: @default_max_bytes

  @doc "Default hub lease bucket max_bytes when not overridden by env."
  @spec default_lease_max_bytes() :: pos_integer()
  def default_lease_max_bytes, do: @default_lease_max_bytes

  @doc "Default bucket replica count when not overridden by env."
  @spec default_replicas() :: pos_integer()
  def default_replicas, do: @default_replicas

  @doc """
  Computes the frozen `v1` 128-block partition (`0..127`) for `device_uid`,
  matching `serviceradar_telemetry_proto::partition::block_for_key`.
  """
  @spec block_for_key(String.t()) :: 0..127
  def block_for_key(device_uid) when is_binary(device_uid) do
    <<head::unsigned-big-integer-64, _rest::binary>> =
      :crypto.hash(:sha256, "v1\0" <> device_uid)

    vp = rem(head, @virtual_partition_count)
    div(vp, @partitions_per_block)
  end

  @doc "Canonical NATS KV key for a target device in a collector pool."
  @spec target_key(String.t(), String.t()) :: String.t()
  def target_key(pool_id, device_uid) when is_binary(pool_id) and is_binary(device_uid) do
    encoded_uid = Base.url_encode64(device_uid, padding: false)
    "pool.#{sanitize_token(pool_id)}.target.#{encoded_uid}"
  end

  @doc "Canonical NATS KV key for pool-level metadata."
  @spec pool_meta_key(String.t()) :: String.t()
  def pool_meta_key(pool_id) when is_binary(pool_id) do
    "pool.#{sanitize_token(pool_id)}.meta"
  end

  @doc """
  Creates the desired-state and hub block-lease KV buckets when missing or
  reconciles their max_bytes.
  """
  @spec ensure((String.t(), binary() -> {:ok, map()} | {:error, term()}) | nil) ::
          :ok | {:error, term()}
  def ensure(request_fun \\ nil) do
    ensure_with = fn request ->
      with {:ok, _outcome} <-
             StateBucketSizing.ensure(request, @stream, stream_config(), max_bytes()),
           {:ok, _lease_outcome} <-
             StateBucketSizing.ensure(
               request,
               @lease_stream,
               lease_stream_config(),
               lease_max_bytes()
             ) do
        :ok
      end
    end

    if is_function(request_fun, 2) do
      ensure_with.(request_fun)
    else
      with_connection(fn conn ->
        ensure_with.(fn subject, payload -> jetstream_request(conn, subject, payload) end)
      end)
    end
  end

  @doc "Writes a JSON payload under `key` and waits for PubAck."
  @spec put(String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def put(key, payload, opts \\ []) when is_binary(key) and is_binary(payload) do
    publish_opts = Keyword.put_new(opts, :timeout, @request_timeout_ms)

    case JetStreamPublish.publish_acked("$KV.#{@bucket}.#{key}", payload, publish_opts) do
      {:ok, %{stream: @stream, seq: seq}} when seq > 0 -> :ok
      {:ok, %{stream: stream}} -> {:error, {:stored_by_other_stream, stream}}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:nats_connection_died, reason}}
  end

  @doc "Writes a KV delete tombstone marker under `key` (compatible with deny_delete: true)."
  @spec delete_key(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_key(key, opts \\ []) when is_binary(key) do
    put(key, "", Keyword.put(opts, :headers, [{"KV-Operation", "DEL"}]))
  end

  @doc "Lists keys currently stored in the desired-state bucket."
  @spec keys() :: {:ok, [String.t()]} | {:error, term()}
  def keys do
    task =
      Task.Supervisor.async_nolink(@task_supervisor, fn ->
        with_connection(&KV.keys(&1, @bucket))
      end)

    case Task.yield(task, @keys_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, {:keys_failed, reason}}
      nil -> {:error, :timeout}
    end
  catch
    :exit, reason -> {:error, {:keys_failed, reason}}
  end

  @doc "JetStream stream configuration for `KV_serviceradar-gnmi-desired`."
  @spec stream_config() :: map()
  def stream_config do
    %{
      name: @stream,
      subjects: ["$KV.#{@bucket}.>"],
      description: "Compiled gNMI desired target state and scoped credential grants",
      max_msgs_per_subject: 1,
      discard: :new,
      deny_delete: true,
      allow_rollup_hdrs: true,
      allow_direct: true,
      max_age: 0,
      max_msg_size: -1,
      max_msgs: -1,
      max_consumers: -1,
      num_replicas: replicas(),
      retention: :limits,
      storage: :file,
      duplicate_window: @duplicate_window_ns
    }
  end

  @doc "JetStream stream configuration for `KV_gnmi_block_leases` on the hub."
  @spec lease_stream_config() :: map()
  def lease_stream_config do
    %{
      name: @lease_stream,
      subjects: ["$KV.#{@lease_bucket}.>"],
      description: "128-block fenced leases for hub gNMI collector HA pools",
      max_msgs_per_subject: 1,
      discard: :new,
      deny_delete: false,
      allow_rollup_hdrs: true,
      allow_direct: true,
      max_age: 0,
      max_msg_size: -1,
      max_msgs: -1,
      max_consumers: -1,
      num_replicas: replicas(),
      retention: :limits,
      storage: :file,
      duplicate_window: @duplicate_window_ns
    }
  end

  defp sanitize_token(token) do
    token
    |> String.trim()
    |> String.replace(~r/[^a-zA-Z0-9_-]/, "_")
  end

  defp max_bytes do
    env = System.get_env("SERVICERADAR_JS_KV_SERVICERADAR_GNMI_DESIRED_MAX_BYTES")

    StateBucketSizing.parse_bytes!(
      env,
      "SERVICERADAR_JS_KV_SERVICERADAR_GNMI_DESIRED_MAX_BYTES",
      configured_max_bytes()
    )
  end

  defp lease_max_bytes do
    env = System.get_env("SERVICERADAR_JS_KV_GNMI_BLOCK_LEASES_MAX_BYTES")

    StateBucketSizing.parse_bytes!(
      env,
      "SERVICERADAR_JS_KV_GNMI_BLOCK_LEASES_MAX_BYTES",
      configured_lease_max_bytes()
    )
  end

  defp replicas do
    env = System.get_env("SERVICERADAR_JS_KV_SERVICERADAR_GNMI_DESIRED_REPLICAS")

    StateBucketSizing.parse_replicas!(
      env,
      "SERVICERADAR_JS_KV_SERVICERADAR_GNMI_DESIRED_REPLICAS",
      configured_replicas()
    )
  end

  defp configured_max_bytes, do: Keyword.get(config(), :max_bytes, @default_max_bytes)

  defp configured_lease_max_bytes,
    do: Keyword.get(config(), :lease_max_bytes, @default_lease_max_bytes)

  defp configured_replicas, do: Keyword.get(config(), :replicas, @default_replicas)
  defp config, do: Application.get_env(:serviceradar_core, __MODULE__, [])

  defp jetstream_request(conn, subject, payload) do
    with {:ok, %{body: body}} <-
           Gnat.request(conn, subject, payload, receive_timeout: @request_timeout_ms),
         {:ok, decoded} <- Jason.decode(body) do
      case decoded do
        %{"error" => error} -> {:error, error}
        reply -> {:ok, reply}
      end
    end
  end

  defp with_connection(fun) do
    case Connection.get() do
      {:ok, conn} ->
        try do
          fun.(conn)
        catch
          :exit, reason -> {:error, {:nats_connection_died, reason}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end

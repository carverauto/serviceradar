defmodule ServiceRadar.TelemetryWriter.SnapshotPublisher do
  @moduledoc """
  Publishes the versioned snapshots and manifests consumed by
  `rust/snapshot-client` (add-rust-telemetry-writer task 6.1 and the optional
  `"anomaly_config"` snapshot for `serviceradar-anomaly-scorer`).

  Small payloads (`<= 512 KiB`) are stored in NATS JetStream KV bucket
  `SERVICERADAR_WRITER_SNAPSHOTS`. Larger payloads are stored in Object Store
  bucket `SERVICERADAR_WRITER_PAYLOADS`. Each manifest uses the exact JSON
  schema expected by `rust/snapshot-client/src/manifest.rs`, including the
  `"kind"` storage tag (`"kv"` or `"object_store"`) and lower-case hex
  SHA-256 digest.
  """

  alias Gnat.Jetstream.API.Object
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.NATS.StateBucketSizing
  alias ServiceRadar.Observability.AnomalyDetectionConfig
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.SnapshotSyncWorker.ManifestKV

  require Logger

  @manifest_bucket "SERVICERADAR_WRITER_SNAPSHOTS"
  @payload_bucket "SERVICERADAR_WRITER_PAYLOADS"
  @inline_threshold_bytes 524_288
  @default_kv_max_bytes 67_108_864
  @default_obj_max_bytes 536_870_912
  @default_timeout_ms 5_000

  @rule_set_lists [:promotion_rules, :event_rules, :metric_rules, :log_rules]

  @snapshot_names ~w(
    settings
    rule_set
    zen_bundle
    device_attribution
    oui_table
    flow_app_rules
    network_tries
    axis_mqtt
    edge_grants
    anomaly_config
  )

  @doc "Canonical D8 snapshot names in publication order."
  @spec snapshot_names() :: [String.t()]
  def snapshot_names, do: @snapshot_names

  @doc "NATS JetStream KV bucket holding snapshot manifests and small payloads."
  @spec manifest_bucket() :: String.t()
  def manifest_bucket, do: @manifest_bucket

  @doc "NATS JetStream Object Store bucket holding large snapshot payloads."
  @spec payload_bucket() :: String.t()
  def payload_bucket, do: @payload_bucket

  @doc "Byte threshold above which snapshot payloads move to Object Store."
  @spec inline_threshold_bytes() :: pos_integer()
  def inline_threshold_bytes, do: @inline_threshold_bytes

  @doc "Lower-case 64-character hex SHA-256 digest matching `rust/snapshot-client`."
  @spec sha256_hex(binary()) :: String.t()
  def sha256_hex(payload) when is_binary(payload) do
    :sha256
    |> :crypto.hash(payload)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Selects KV vs Object Store storage matching `SnapshotStorage` serde format
  (`%{"kind" => "kv" | "object_store", ...}`).
  """
  @spec storage_for(String.t(), non_neg_integer(), binary(), keyword()) :: map()
  def storage_for(name, version, payload, opts \\ [])
      when is_binary(name) and is_integer(version) and version >= 0 and is_binary(payload) do
    threshold = Keyword.get(opts, :inline_threshold_bytes, @inline_threshold_bytes)
    manifest_bucket = Keyword.get(opts, :manifest_bucket, @manifest_bucket)
    payload_bucket = Keyword.get(opts, :payload_bucket, @payload_bucket)

    if byte_size(payload) <= threshold do
      %{
        "kind" => "kv",
        "bucket" => manifest_bucket,
        "key" => "#{name}.v#{version}.#{sha256_hex(payload)}.payload"
      }
    else
      digest = sha256_hex(payload)

      %{
        "kind" => "object_store",
        "bucket" => payload_bucket,
        "object" => "#{name}/v#{version}/#{digest}"
      }
    end
  end

  @doc """
  Builds a verified manifest map matching `rust/snapshot-client`'s
  `SnapshotManifest` JSON wire format.
  """
  @spec build_manifest(String.t(), non_neg_integer(), binary(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def build_manifest(name, version, payload, opts \\ [])

  def build_manifest(name, version, payload, opts)
      when is_binary(name) and is_integer(version) and version >= 0 and is_binary(payload) do
    if name in @snapshot_names do
      published_at_ns =
        Keyword.get_lazy(opts, :published_at_ns, fn -> System.system_time(:nanosecond) end)

      storage =
        Keyword.get_lazy(opts, :storage, fn ->
          storage_for(name, version, payload, opts)
        end)

      {:ok,
       %{
         "name" => name,
         "version" => version,
         "sha256" => sha256_hex(payload),
         "published_at_ns" => published_at_ns,
         "storage" => storage
       }}
    else
      {:error, {:unknown_snapshot, name}}
    end
  end

  def build_manifest(name, version, _payload, _opts) do
    {:error, {:invalid_manifest_args, name, version}}
  end

  @doc "Reads the authoritative manifest entry for `name` from the NATS KV bucket."
  @spec fetch_manifest(String.t(), keyword()) ::
          {:ok,
           %{
             manifest: map(),
             version: non_neg_integer(),
             sha256: String.t(),
             revision: pos_integer()
           }
           | nil}
          | {:error, term()}
  def fetch_manifest(name, opts \\ []) when is_binary(name) do
    ManifestKV.fetch_manifest(manifest_bucket(opts), name, opts)
  end

  @spec publish_with_revision(String.t(), non_neg_integer(), binary(), keyword()) ::
          {:ok, map(), pos_integer()} | {:error, term()}
  def publish_with_revision(name, version, payload, opts) do
    expected = Keyword.fetch!(opts, :expected_revision)
    kv_put = Keyword.get(opts, :kv_put, &default_kv_put/3)
    object_put = Keyword.get(opts, :object_put, &default_object_put/3)
    bucket = manifest_bucket(opts)

    with {:ok, manifest} <- build_manifest(name, version, payload, opts),
         :ok <- write_payload(manifest["storage"], payload, kv_put, object_put),
         prior = Keyword.get(opts, :previous),
         manifest = Map.put(manifest, "previous_storage", prior && prior["storage"]),
         {:ok, manifest_json} <- Jason.encode(manifest),
         {:ok, revision} <- ManifestKV.write_manifest(bucket, name, manifest_json, expected, opts) do
      if prior && prior["previous_storage"] do
        reclaim(name, prior["version"] - 1, prior["previous_storage"], opts)
      end

      {:ok, manifest, revision}
    end
  end

  def reclaim(name, version, storage, opts) do
    if !Keyword.has_key?(opts, :kv_put) do
      with {:ok, conn} <- connect(opts) do
        ManifestKV.reclaim(
          conn,
          name,
          version,
          storage,
          manifest_bucket(opts),
          Keyword.get(opts, :payload_bucket, @payload_bucket)
        )
      end
    end
  catch
    :exit, _ -> :error
  end

  @doc """
  Purges orphaned metadata and chunk subjects from `OBJ_SERVICERADAR_WRITER_PAYLOADS`
  that are not referenced by any live manifest in `KV_SERVICERADAR_WRITER_SNAPSHOTS`.
  """
  @spec gc_orphaned_payloads(keyword()) ::
          {:ok, %{purged_subjects: non_neg_integer(), purged_messages: non_neg_integer()}}
          | {:error, term()}
  def gc_orphaned_payloads(opts \\ []) do
    manifest = manifest_bucket(opts)
    payload = Keyword.get(opts, :payload_bucket, @payload_bucket)

    with {:ok, conn} <- connect(opts) do
      ManifestKV.gc_orphaned_objects(conn, manifest, payload, @snapshot_names, opts)
    end
  catch
    :exit, reason -> {:error, {:nats_connection_died, reason}}
  end

  @doc """
  Ensures `KV_SERVICERADAR_WRITER_SNAPSHOTS` and `OBJ_SERVICERADAR_WRITER_PAYLOADS`
  exist with explicit `max_bytes` caps using `StateBucketSizing`.

  If an existing `OBJ_SERVICERADAR_WRITER_PAYLOADS` stream is uncapped (or has a
  different cap) and currently stores at least `object_max_bytes`, runs orphan GC
  before attempting to apply the cap so a leaked `discard: "new"` bucket can be
  reclaimed and capped without poisoning `StateBucketSizing` memoization.
  """
  @spec ensure_buckets(keyword()) :: :ok | {:error, term()}
  def ensure_buckets(opts \\ []) do
    manifest = manifest_bucket(opts)
    payload = Keyword.get(opts, :payload_bucket, @payload_bucket)
    kv_max = Keyword.get(opts, :kv_max_bytes, @default_kv_max_bytes)
    obj_max = Keyword.get(opts, :object_max_bytes, @default_obj_max_bytes)
    replicas = Keyword.get(opts, :replicas, 1)

    with {:ok, conn} <- connect(opts) do
      request =
        Keyword.get(opts, :request_fun) ||
          fn subject, body -> jetstream_request(conn, subject, body) end

      kv_cfg = %{
        name: "KV_#{manifest}",
        subjects: ["$KV.#{manifest}.>"],
        retention: "limits",
        discard: "new",
        storage: "file",
        num_replicas: replicas,
        max_msgs_per_subject: 1,
        max_bytes: kv_max,
        allow_direct: true,
        deny_delete: true,
        allow_rollup_hdrs: true
      }

      with {:ok, _} <- StateBucketSizing.ensure(request, "KV_#{manifest}", kv_cfg, kv_max),
           {:ok, _} <-
             ensure_object_bucket(conn, request, manifest, payload, obj_max, replicas, opts) do
        :ok
      end
    end
  end

  defp jetstream_request(conn, subject, body) do
    with {:ok, %{body: resp}} <-
           Gnat.request(conn, subject, body, receive_timeout: @default_timeout_ms),
         {:ok, decoded} <- Jason.decode(resp) do
      case decoded do
        %{"error" => error} -> {:error, error}
        reply -> {:ok, reply}
      end
    end
  end

  @spec default_kv_put(String.t(), String.t(), binary()) :: :ok | {:error, term()}
  defp default_kv_put(bucket, key, payload)
       when is_binary(bucket) and is_binary(key) and is_binary(payload) do
    case JetStreamPublish.publish_acked("$KV.#{bucket}.#{key}", payload,
           timeout: @default_timeout_ms
         ) do
      {:ok, %{seq: seq}} when seq > 0 -> :ok
      {:ok, other} -> {:error, {:invalid_kv_ack, other}}
      {:error, _} = error -> error
    end
  catch
    :exit, reason -> {:error, {:nats_connection_died, reason}}
  end

  @doc "Default NATS JetStream Object Store put callback."
  @spec default_object_put(String.t(), String.t(), binary()) :: :ok | {:error, term()}
  def default_object_put(bucket, object, payload)
      when is_binary(bucket) and is_binary(object) and is_binary(payload) do
    with {:ok, conn} <- Connection.get(),
         {:ok, io} <- StringIO.open(payload) do
      try do
        case Object.put(conn, bucket, object, io) do
          {:ok, _meta} -> :ok
          {:error, _} = error -> error
        end
      after
        StringIO.close(io)
      end
    end
  catch
    :exit, reason -> {:error, {:nats_connection_died, reason}}
  end

  defp ensure_object_bucket(conn, request, manifest, bucket, max_bytes, replicas, opts) do
    stream_name = "OBJ_#{bucket}"

    obj_cfg = %{
      name: stream_name,
      subjects: ["$O.#{bucket}.C.>", "$O.#{bucket}.M.>"],
      retention: "limits",
      discard: "new",
      storage: "file",
      num_replicas: replicas,
      max_msgs_per_subject: -1,
      max_bytes: max_bytes,
      allow_rollup_hdrs: true,
      allow_direct: true
    }

    case request.("$JS.API.STREAM.INFO.#{stream_name}", "") do
      {:ok, %{"config" => config, "state" => %{"bytes" => stored}}}
      when is_map(config) and is_integer(stored) and stored >= 0 ->
        current = Map.get(config, "max_bytes")

        if current != max_bytes and stored >= max_bytes do
          gc_and_cap_object_bucket(
            conn,
            request,
            manifest,
            bucket,
            obj_cfg,
            current,
            max_bytes,
            opts
          )
        else
          StateBucketSizing.ensure(request, stream_name, obj_cfg, max_bytes)
        end

      {:error, %{"code" => 404}} ->
        StateBucketSizing.ensure(request, stream_name, obj_cfg, max_bytes)

      {:error, _} = err ->
        err

      _other ->
        StateBucketSizing.ensure(request, stream_name, obj_cfg, max_bytes)
    end
  end

  defp gc_and_cap_object_bucket(
         conn,
         request,
         manifest,
         bucket,
         obj_cfg,
         current,
         max_bytes,
         opts
       ) do
    stream_name = obj_cfg.name

    case ManifestKV.gc_orphaned_objects(conn, manifest, bucket, @snapshot_names, opts) do
      {:ok, %{purged_subjects: purged_subjects, purged_messages: purged_messages}}
      when purged_subjects > 0 ->
        Logger.info(
          "Purged orphaned JetStream object store payloads before capping #{stream_name}",
          purged_subjects: purged_subjects,
          purged_messages: purged_messages
        )

      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Orphan GC failed before capping #{stream_name}",
          reason: inspect(reason)
        )
    end

    case request.("$JS.API.STREAM.INFO.#{stream_name}", "") do
      {:ok, %{"state" => %{"bytes" => new_stored}}}
      when is_integer(new_stored) and new_stored >= 0 and new_stored < max_bytes ->
        StateBucketSizing.ensure(request, stream_name, obj_cfg, max_bytes)

      {:ok, %{"state" => %{"bytes" => new_stored}}} when is_integer(new_stored) ->
        hold = StateBucketSizing.plan(current, new_stored, max_bytes)

        Logger.warning(
          "JetStream state bucket #{stream_name} max_bytes left unchanged after orphan GC: " <>
            "stored bytes remain at or above cap " <>
            "(configured=#{max_bytes} stored=#{new_stored} current=#{inspect(current)})"
        )

        {:ok, hold}

      {:error, _} = err ->
        err

      other ->
        {:error, {:unexpected_stream_info_response, other}}
    end
  end

  defp connect(opts) do
    case Keyword.get(opts, :connect_fun) do
      fun when is_function(fun, 0) -> fun.()
      _ -> Connection.get()
    end
  end

  @doc """
  Builds a transactional-outbox descriptor for a snapshot change event so core
  can commit the snapshot notification atomically with its domain write.
  """
  @spec outbox_event(String.t(), non_neg_integer(), binary(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def outbox_event(name, version, payload, opts \\ []) do
    with {:ok, manifest} <- build_manifest(name, version, payload, opts) do
      {:ok,
       %{
         event_type: "telemetry_writer.snapshot.published",
         snapshot_name: name,
         version: version,
         sha256: manifest["sha256"],
         storage_kind: manifest["storage"]["kind"],
         manifest: manifest
       }}
    end
  end

  @doc "Encodes `Settings` into JSON matching `TelemetryWriterSettingsSnapshot`."
  @spec encode_settings_snapshot(Settings.t() | map()) :: binary()
  def encode_settings_snapshot(settings),
    do:
      encode_settings_snapshot(
        settings,
        ServiceRadar.TelemetryWriter.OtlpLogSubjects.configured()
      )

  def encode_settings_snapshot(%{} = settings, subjects) do
    settings
    |> Settings.to_snapshot_map()
    |> Map.put("otlp_log_subjects", subjects.logs)
    |> Map.put("otlp_prefixes", subjects.prefixes)
    |> Jason.encode!()
  end

  @doc """
  Encodes the `rule_set` snapshot: `version`,
  `promotion_rules`, `event_rules`, `metric_rules` and `log_rules`. Every
  rule list is always present (empty when absent) so the writer can tell an
  empty rule family from one it was not sent.
  """
  @spec encode_rule_set_snapshot(map()) :: binary()
  def encode_rule_set_snapshot(%{} = rule_set) do
    rules =
      Map.new(@rule_set_lists, fn key ->
        {Atom.to_string(key), rule_set |> get_list(key) |> Enum.filter(&is_map/1)}
      end)

    rules
    |> Map.put("version", fetch(rule_set, :revision, 0) || 0)
    |> Jason.encode!()
  end

  @doc """
  Encodes device attribution data into JSON matching
  `RawDeviceAttributionSnapshot`.

  Only confirmed device addresses (`confirmed == true`) are emitted so
  unconfirmed addresses never enter the writer's attribution index.
  """
  @spec encode_device_attribution_snapshot(map()) :: binary()
  def encode_device_attribution_snapshot(%{} = data) do
    addresses =
      data
      |> get_list(:addresses)
      |> Enum.filter(&confirmed_entry?/1)
      |> Enum.map(fn entry ->
        %{
          "partition" => to_string(fetch(entry, :partition, "default")),
          "ip" => to_string(fetch(entry, :ip, "")),
          "device_uid" => to_string(fetch(entry, :device_uid, "")),
          "confirmed" => true
        }
      end)

    agents =
      data
      |> get_list(:agents)
      |> Enum.map(fn entry ->
        %{
          "agent_id" => to_string(fetch(entry, :agent_id, "")),
          "device_uid" => to_string(fetch(entry, :device_uid, ""))
        }
      end)

    interfaces =
      data
      |> get_list(:interfaces)
      |> Enum.map(fn entry ->
        %{
          "device_uid" => to_string(fetch(entry, :device_uid, "")),
          "if_index" => fetch(entry, :if_index, 0),
          "if_name" => fetch(entry, :if_name, nil),
          "recent" => fetch(entry, :recent, false),
          "if_descr" => fetch(entry, :if_descr, nil),
          "if_alias" => fetch(entry, :if_alias, nil),
          "speed_bps" => fetch(entry, :speed_bps, nil),
          "mac" => fetch(entry, :mac, nil)
        }
      end)

    plugin_assignments =
      data
      |> get_list(:plugin_assignments)
      |> Enum.map(fn entry ->
        %{
          "assignment_id" => to_string(fetch(entry, :assignment_id, "")),
          "agent_id" => to_string(fetch(entry, :agent_id, "")),
          "device_uid" => fetch(entry, :device_uid, nil),
          "partition" => fetch(entry, :partition, ""),
          "sources" => get_list(entry, :sources),
          "plugin_name" => to_string(fetch(entry, :plugin_name, ""))
        }
      end)

    Jason.encode!(%{
      "addresses" => addresses,
      "agents" => agents,
      "interfaces" => interfaces,
      "identifiers" => fetch(data, :identifiers, %{}),
      "plugin_assignments" => plugin_assignments
    })
  end

  @doc "Encodes an OUI prefix-to-vendor map into JSON matching `RawOuiTableSnapshot`."
  @spec encode_oui_snapshot(map()) :: binary()
  def encode_oui_snapshot(%{} = oui_entries) do
    entries =
      oui_entries
      |> Map.get(:entries, Map.get(oui_entries, "entries", oui_entries))
      |> Map.new(fn {prefix, vendor} -> {to_string(prefix), to_string(vendor)} end)

    Jason.encode!(%{"entries" => entries})
  end

  @spec encode_edge_grants_snapshot([map()], map()) :: binary()
  def encode_edge_grants_snapshot(revoked_intervals, partitions)
      when is_list(revoked_intervals) and is_map(partitions) do
    encoded_revocations =
      Enum.map(revoked_intervals, fn interval ->
        %{
          "revocation_id" => to_string(fetch(interval, :revocation_id, "")),
          "agent_id" => to_string(fetch(interval, :agent_id, "")),
          "partition" => to_string(fetch(interval, :partition, "default")),
          "spool_id" => fetch(interval, :spool_id, nil),
          "start_ns" => fetch(interval, :start_ns, 0),
          "end_ns" => fetch(interval, :end_ns, 0),
          "reason" => fetch(interval, :reason, nil)
        }
      end)

    Jason.encode!(%{
      "grants" => [],
      "partitions" => partitions,
      "revoked_intervals" => encoded_revocations
    })
  end

  @doc """
  Encodes `AnomalyDetectionConfig` into JSON matching the optional
  `"anomaly_config"` snapshot consumed by `rust/snapshot-client`.
  """
  @spec encode_anomaly_config_snapshot(AnomalyDetectionConfig.t() | map(), keyword()) :: binary()
  def encode_anomaly_config_snapshot(%{} = config, opts \\ []) do
    overrides =
      config
      |> fetch(:metric_class_overrides, %{})
      |> normalize_anomaly_class_overrides()

    denylist =
      config
      |> fetch(:metric_denylist, [])
      |> normalize_string_list()

    emission =
      config
      |> fetch(:emission, %{})
      |> normalize_string_key_map()

    payload = %{
      "n_sigma" => fetch(config, :n_sigma, 3.0),
      "window_size" => fetch(config, :window_size, 300),
      "min_samples" => fetch(config, :min_samples, 30),
      "confirm_slots" => fetch(config, :confirm_slots, 5),
      "metric_class_overrides" => overrides,
      "metric_denylist" => denylist,
      "emission" => emission
    }

    eval_interval_ns =
      positive_int(
        Keyword.get(opts, :evaluation_interval_ns) ||
          fetch(config, :evaluation_interval_ns, nil)
      )

    payload =
      if is_integer(eval_interval_ns) do
        Map.put(payload, "evaluation_interval_ns", eval_interval_ns)
      else
        payload
      end

    Jason.encode!(payload)
  end

  defp write_payload(%{"kind" => "kv", "bucket" => bucket, "key" => key}, payload, kv_put, _obj) do
    kv_put.(bucket, key, payload)
  end

  defp write_payload(
         %{"kind" => "object_store", "bucket" => bucket, "object" => object},
         payload,
         _kv,
         object_put
       ) do
    object_put.(bucket, object, payload)
  end

  defp manifest_bucket(opts), do: Keyword.get(opts, :manifest_bucket, @manifest_bucket)

  defp confirmed_entry?(entry) when is_map(entry), do: fetch(entry, :confirmed, false) == true
  defp confirmed_entry?(_), do: false

  defp get_list(map, key) do
    case fetch(map, key, []) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp fetch(map, key, default) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end

  defp normalize_anomaly_class_overrides(overrides) when is_map(overrides) do
    Map.new(overrides, fn {class, values} ->
      {to_string(class), normalize_anomaly_class_values(values)}
    end)
  end

  defp normalize_anomaly_class_overrides(_), do: %{}

  defp normalize_anomaly_class_values(values) when is_map(values) do
    values
    |> Enum.flat_map(fn {key, value} ->
      key = to_string(key)

      case {key, value} do
        {"drift_mode", false} -> [{key, "off"}]
        {"drift_mode", true} -> []
        {_key, nil} -> []
        {key, value} -> [{key, normalize_snapshot_value(value)}]
      end
    end)
    |> Map.new()
  end

  defp normalize_anomaly_class_values(_), do: %{}

  defp normalize_string_key_map(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), normalize_snapshot_value(value)} end)
  end

  defp normalize_string_key_map(_), do: %{}

  defp normalize_snapshot_value(value) when is_map(value), do: normalize_string_key_map(value)

  defp normalize_snapshot_value(value) when is_list(value),
    do: Enum.map(value, &normalize_snapshot_value/1)

  defp normalize_snapshot_value(value) when is_boolean(value), do: value
  defp normalize_snapshot_value(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_snapshot_value(value), do: value

  defp normalize_string_list(list) when is_list(list) do
    list
    |> Enum.flat_map(fn
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: [], else: [trimmed]

      _ ->
        []
    end)
    |> Enum.uniq()
  end

  defp normalize_string_list(_), do: []

  defp positive_int(value) when is_integer(value) and value > 0, do: value
  defp positive_int(_), do: nil
end

defmodule ServiceRadar.TelemetryWriter.SnapshotPublisher do
  @moduledoc """
  Publishes the nine D8 versioned snapshots and manifests consumed by
  `rust/snapshot-client` (add-rust-telemetry-writer task 6.1).

  Small payloads (`<= 512 KiB`) are stored in NATS JetStream KV bucket
  `SERVICERADAR_WRITER_SNAPSHOTS`. Larger payloads are stored in Object Store
  bucket `SERVICERADAR_WRITER_PAYLOADS`. Each manifest uses the exact JSON
  schema expected by `rust/snapshot-client/src/manifest.rs`, including the
  `"kind"` storage tag (`"kv"` or `"object_store"`) and lower-case hex
  SHA-256 digest.
  """

  alias ServiceRadar.TelemetryWriter.Settings

  @manifest_bucket "SERVICERADAR_WRITER_SNAPSHOTS"
  @payload_bucket "SERVICERADAR_WRITER_PAYLOADS"
  @inline_threshold_bytes 524_288

  @rule_set_lists [:stateful_rules, :promotion_rules, :event_rules, :metric_rules, :log_rules]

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
        "key" => "#{name}.v#{version}.payload"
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

  @doc """
  Publishes payload bytes first, then writes the manifest JSON under the
  canonical snapshot key in `SERVICERADAR_WRITER_SNAPSHOTS`.

  Callers supply `:kv_put` (`(bucket, key, binary) -> :ok | {:error, term()}`)
  and `:object_put` (`(bucket, object, binary) -> :ok | {:error, term()}`).
  """
  @spec publish(String.t(), non_neg_integer(), binary(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def publish(name, version, payload, opts \\ []) do
    kv_put = Keyword.fetch!(opts, :kv_put)
    object_put = Keyword.fetch!(opts, :object_put)

    with {:ok, manifest} <- build_manifest(name, version, payload, opts),
         :ok <- write_payload(manifest["storage"], payload, kv_put, object_put),
         {:ok, manifest_json} <- Jason.encode(manifest),
         :ok <- kv_put.(manifest_bucket(opts), name, manifest_json) do
      {:ok, manifest}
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
  def encode_settings_snapshot(%{} = settings) do
    settings
    |> Settings.to_snapshot_map()
    |> Jason.encode!()
  end

  @doc """
  Encodes the `rule_set` snapshot: `revision`, `stateful_rules`,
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

    revision =
      case fetch(rule_set, :revision, nil) do
        nil -> nil
        value -> to_string(value)
      end

    rules
    |> Map.put("revision", revision)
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
          "plugin_name" => to_string(fetch(entry, :plugin_name, ""))
        }
      end)

    Jason.encode!(%{
      "addresses" => addresses,
      "agents" => agents,
      "interfaces" => interfaces,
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

  @doc """
  Encodes active edge late-admission grants and revoked intervals into JSON
  matching `RawEdgeGrantsSnapshot`.
  """
  @spec encode_edge_grants_snapshot([map()], [map()]) :: binary()
  def encode_edge_grants_snapshot(grants, revoked_intervals \\ [])
      when is_list(grants) and is_list(revoked_intervals) do
    encoded_grants =
      Enum.map(grants, fn grant ->
        %{
          "grant_id" => to_string(fetch(grant, :grant_id, "")),
          "agent_id" => to_string(fetch(grant, :agent_id, "")),
          "partition" => to_string(fetch(grant, :partition, "default")),
          "spool_id" => to_string(fetch(grant, :spool_id, "")),
          "seq_start" => fetch(grant, :seq_start, 0),
          "seq_end" => fetch(grant, :seq_end, 0),
          "not_before_ns" => fetch(grant, :not_before_ns, 0),
          "expires_at_ns" => fetch(grant, :expires_at_ns, 0),
          "signature" => to_string(fetch(grant, :signature, ""))
        }
      end)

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
      "grants" => encoded_grants,
      "revoked_intervals" => encoded_revocations
    })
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
end

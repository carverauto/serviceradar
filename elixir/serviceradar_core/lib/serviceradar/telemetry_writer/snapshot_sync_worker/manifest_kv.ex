defmodule ServiceRadar.TelemetryWriter.SnapshotSyncWorker.ManifestKV do
  @moduledoc """
  NATS JetStream KV manifest read and compare-and-swap (CAS) helpers for
  `ServiceRadar.TelemetryWriter.SnapshotPublisher`.

  Uses `$JS.API.STREAM.MSG.GET.KV_<bucket>` (`last_by_subj`) so authoritative
  manifest reads work regardless of whether `allow_direct` is enabled on the
  bucket, and `Nats-Expected-Last-Subject-Sequence` so concurrent Core replicas
  cannot overwrite each other at the same snapshot version.
  """

  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetStreamPublish

  @default_timeout_ms 5_000

  @doc """
  Reads the authoritative manifest entry for `name` from the NATS KV bucket.

  Returns `{:ok, %{manifest: map(), version: non_neg_integer(), sha256: String.t(), revision: pos_integer()}}`,
  `{:ok, nil}` when absent or deleted/purged, or `{:error, reason}` on failure.
  """
  @spec fetch_manifest(String.t(), String.t(), keyword()) ::
          {:ok,
           %{
             manifest: map(),
             version: non_neg_integer(),
             sha256: String.t(),
             revision: pos_integer()
           }
           | nil}
          | {:error, term()}
  def fetch_manifest(bucket, name, opts \\ []) when is_binary(bucket) and is_binary(name) do
    kv_get = Keyword.get(opts, :kv_get, &default_kv_get/2)

    case kv_get.(bucket, name) do
      {:ok, entry} -> decode_manifest_entry(name, entry)
      :not_found -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  @spec write_manifest(String.t(), String.t(), binary(), non_neg_integer(), keyword()) ::
          {:ok, pos_integer()} | {:error, term()}
  def write_manifest(bucket, name, manifest_json, expected, opts)
      when is_integer(expected) and expected >= 0 do
    cas_fun = Keyword.get(opts, :kv_put_cas, &default_kv_put_cas/4)

    case cas_fun.(bucket, name, manifest_json, expected) do
      {:ok, rev} when is_integer(rev) and rev > 0 -> {:ok, rev}
      {:error, :conflict} -> {:error, {:cas_conflict, :conflict}}
      {:error, _} = error -> error
    end
  end

  @doc "Default NATS JetStream KV get returning `{value, seq}` or `nil` when absent/deleted."
  @spec default_kv_get(String.t(), String.t()) ::
          {:ok, {binary(), pos_integer()} | nil} | {:error, term()}
  def default_kv_get(bucket, key) when is_binary(bucket) and is_binary(key) do
    body = Jason.encode!(%{"last_by_subj" => "$KV.#{bucket}.#{key}"})

    with {:ok, conn} <- Connection.get(),
         {:ok, %{body: resp}} <-
           Gnat.request(conn, "$JS.API.STREAM.MSG.GET.KV_#{bucket}", body,
             receive_timeout: @default_timeout_ms
           ),
         {:ok, decoded} <- Jason.decode(resp) do
      decode_stream_msg_get(decoded)
    end
  catch
    :exit, reason -> {:error, {:nats_connection_died, reason}}
  end

  @doc "Default NATS JetStream KV put with `Nats-Expected-Last-Subject-Sequence` CAS."
  @spec default_kv_put_cas(String.t(), String.t(), binary(), non_neg_integer()) ::
          {:ok, pos_integer()} | {:error, term()}
  def default_kv_put_cas(bucket, key, payload, expected_revision)
      when is_binary(bucket) and is_binary(key) and is_binary(payload) and
             is_integer(expected_revision) and
             expected_revision >= 0 do
    headers = [{"Nats-Expected-Last-Subject-Sequence", Integer.to_string(expected_revision)}]

    case JetStreamPublish.publish_acked("$KV.#{bucket}.#{key}", payload,
           timeout: @default_timeout_ms,
           headers: headers
         ) do
      {:ok, %{seq: seq}} when seq > 0 ->
        {:ok, seq}

      {:ok, other} ->
        {:error, {:invalid_kv_ack, other}}

      {:error, {:jetstream, %{"err_code" => 10_071} = error}} ->
        {:error, {:cas_conflict, error}}

      {:error, _} = error ->
        error
    end
  catch
    :exit, reason -> {:error, {:nats_connection_died, reason}}
  end

  def reclaim(conn, name, version, storage, kv, obj) do
    key_prefix = "#{name}.v#{version}."
    object_prefix = "#{name}/v#{version}/"

    case storage do
      %{"kind" => "kv", "bucket" => ^kv, "key" => key} when is_binary(key) ->
        if String.starts_with?(key, key_prefix) and Regex.match?(~r/^[a-z0-9_.]+$/, key) do
          purge(conn, "KV_#{kv}", "$KV.#{kv}.#{key}")
        end

      %{"kind" => "object_store", "bucket" => ^obj, "object" => object} when is_binary(object) ->
        if String.starts_with?(object, object_prefix) do
          Gnat.Jetstream.API.Object.delete(conn, obj, object)
          purge(conn, "OBJ_#{obj}", "$O.#{obj}.M.#{Base.url_encode64(object)}")
        end

      _ ->
        :ok
    end
  end

  @doc """
  Purges orphaned metadata (`$O.<bucket>.M.*`) and chunk (`$O.<bucket>.C.*`)
  subjects from `OBJ_<payload_bucket>` that are not referenced by any live
  manifest (`storage` or `previous_storage`) in `KV_<manifest_bucket>`.

  Aborts safely without purging anything if any manifest read, active object
  metadata read, or stream subject listing fails.
  """
  @spec gc_orphaned_objects(term(), String.t(), String.t(), [String.t()], keyword()) ::
          {:ok, %{purged_subjects: non_neg_integer(), purged_messages: non_neg_integer()}}
          | {:error, term()}
  def gc_orphaned_objects(conn, manifest_bucket, payload_bucket, snapshot_names, opts \\ [])
      when is_binary(manifest_bucket) and is_binary(payload_bucket) and is_list(snapshot_names) do
    request =
      Keyword.get(opts, :request_fun) ||
        fn subject, body -> default_js_request(conn, subject, body) end

    kv_get = Keyword.get(opts, :kv_get, fn b, k -> kv_get_with_request(request, b, k) end)

    with {:ok, live_refs} <-
           collect_live_object_refs(manifest_bucket, payload_bucket, snapshot_names, kv_get),
         {:ok, live_subjects} <- resolve_live_subjects(request, payload_bucket, live_refs),
         {:ok, all_subjects} <- list_stream_subjects(request, payload_bucket) do
      m_prefix = "$O.#{payload_bucket}.M."
      c_prefix = "$O.#{payload_bucket}.C."

      orphans =
        all_subjects
        |> Enum.filter(fn {subject, _count} ->
          (String.starts_with?(subject, m_prefix) or String.starts_with?(subject, c_prefix)) and
            not MapSet.member?(live_subjects, subject)
        end)
        |> Enum.sort_by(&elem(&1, 0))

      purge_orphans(request, "OBJ_#{payload_bucket}", orphans)
    end
  end

  defp collect_live_object_refs(manifest_bucket, payload_bucket, snapshot_names, kv_get) do
    Enum.reduce_while(snapshot_names, {:ok, %{}}, fn name, {:ok, refs} ->
      case fetch_manifest(manifest_bucket, name, kv_get: kv_get) do
        {:ok, nil} ->
          {:cont, {:ok, refs}}

        {:ok, %{manifest: manifest}} ->
          case extract_manifest_objects(name, manifest, payload_bucket, refs) do
            {:ok, next_refs} -> {:cont, {:ok, next_refs}}
            {:error, _} = err -> {:halt, err}
          end

        {:error, reason} ->
          {:halt, {:error, {:manifest_fetch_failed, name, reason}}}
      end
    end)
  end

  defp extract_manifest_objects(name, manifest, payload_bucket, refs) do
    entries = [
      {:current, Map.get(manifest, "storage")},
      {:previous, Map.get(manifest, "previous_storage")}
    ]

    Enum.reduce_while(entries, {:ok, refs}, fn
      {_kind, nil}, {:ok, acc} ->
        {:cont, {:ok, acc}}

      {kind, %{"kind" => "object_store", "bucket" => ^payload_bucket, "object" => object}},
      {:ok, acc}
      when is_binary(object) and object != "" ->
        {:cont, {:ok, record_object_ref(acc, object, kind)}}

      {_kind, %{"kind" => "object_store", "bucket" => ^payload_bucket} = bad}, _acc ->
        {:halt, {:error, {:invalid_object_storage, name, bad}}}

      {_kind, _other_storage}, {:ok, acc} ->
        {:cont, {:ok, acc}}
    end)
  end

  defp record_object_ref(refs, object, kind) do
    Map.update(refs, object, kind, fn
      :current -> :current
      :previous -> kind
    end)
  end

  defp resolve_live_subjects(request, payload_bucket, live_refs) do
    Enum.reduce_while(live_refs, {:ok, MapSet.new()}, fn {object, kind}, {:ok, live} ->
      m_subject = "$O.#{payload_bucket}.M.#{Base.url_encode64(object)}"
      live = MapSet.put(live, m_subject)

      case fetch_object_chunk_subject(request, payload_bucket, m_subject, kind) do
        {:ok, nil} -> {:cont, {:ok, live}}
        {:ok, c_subject} -> {:cont, {:ok, MapSet.put(live, c_subject)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp fetch_object_chunk_subject(request, payload_bucket, m_subject, kind) do
    body = Jason.encode!(%{"last_by_subj" => m_subject})

    result =
      case request.("$JS.API.STREAM.MSG.GET.OBJ_#{payload_bucket}", body) do
        {:ok, reply} -> decode_stream_msg_get(reply)
        {:error, %{"err_code" => 10_037}} -> {:ok, nil}
        {:error, %{"code" => 404}} -> {:ok, nil}
        {:error, _} = err -> err
      end

    case result do
      {:ok, nil} when kind == :previous ->
        {:ok, nil}

      {:ok, nil} ->
        {:error, {:missing_live_object_meta, m_subject}}

      {:ok, {raw_meta, _seq}} ->
        case Jason.decode(raw_meta) do
          {:ok, %{"nuid" => nuid}} when is_binary(nuid) and nuid != "" ->
            {:ok, "$O.#{payload_bucket}.C.#{nuid}"}

          _ ->
            {:error, {:invalid_object_meta, m_subject}}
        end

      {:error, reason} ->
        {:error, {:object_meta_fetch_failed, m_subject, reason}}
    end
  end

  defp list_stream_subjects(request, payload_bucket) do
    body = Jason.encode!(%{subjects_filter: ">"})

    case request.("$JS.API.STREAM.INFO.OBJ_#{payload_bucket}", body) do
      {:ok, %{"state" => %{"subjects" => subjects}}} when is_map(subjects) ->
        {:ok, subjects}

      {:ok, %{"state" => %{"messages" => 0}}} ->
        {:ok, %{}}

      {:ok, other} ->
        {:error, {:missing_stream_subjects, payload_bucket, other}}

      {:error, reason} ->
        {:error, {:stream_info_failed, payload_bucket, reason}}
    end
  end

  defp purge_orphans(request, stream, orphans) do
    Enum.reduce_while(orphans, {:ok, %{purged_subjects: 0, purged_messages: 0}}, fn
      {subject, count}, {:ok, acc} ->
        body = Jason.encode!(%{filter: subject})

        case request.("$JS.API.STREAM.PURGE.#{stream}", body) do
          {:ok, reply} ->
            purged =
              case reply do
                %{"purged" => n} when is_integer(n) and n >= 0 -> n
                _ when is_integer(count) and count >= 0 -> count
                _ -> 0
              end

            {:cont,
             {:ok,
              %{
                purged_subjects: acc.purged_subjects + 1,
                purged_messages: acc.purged_messages + purged
              }}}

          {:error, reason} ->
            {:halt, {:error, {:purge_failed, subject, reason}}}
        end
    end)
  end

  defp kv_get_with_request(request, bucket, key) do
    body = Jason.encode!(%{"last_by_subj" => "$KV.#{bucket}.#{key}"})

    case request.("$JS.API.STREAM.MSG.GET.KV_#{bucket}", body) do
      {:ok, reply} -> decode_stream_msg_get(reply)
      {:error, %{"err_code" => 10_037}} -> {:ok, nil}
      {:error, %{"code" => 404}} -> {:ok, nil}
      {:error, _} = err -> err
    end
  end

  defp default_js_request(conn, subject, body) do
    with {:ok, %{body: resp}} <-
           Gnat.request(conn, subject, body, receive_timeout: @default_timeout_ms),
         {:ok, decoded} <- Jason.decode(resp) do
      case decoded do
        %{"error" => error} -> {:error, error}
        reply -> {:ok, reply}
      end
    end
  catch
    :exit, reason -> {:error, {:nats_connection_died, reason}}
  end

  defp purge(conn, stream, subject) do
    Gnat.request(conn, "$JS.API.STREAM.PURGE.#{stream}", Jason.encode!(%{filter: subject}),
      receive_timeout: @default_timeout_ms
    )
  end

  defp decode_stream_msg_get(%{"error" => %{"err_code" => 10_037}}), do: {:ok, nil}
  defp decode_stream_msg_get(%{"error" => %{"code" => 404}}), do: {:ok, nil}
  defp decode_stream_msg_get(%{"error" => error}), do: {:error, {:jetstream, error}}

  defp decode_stream_msg_get(%{"message" => %{"seq" => seq} = msg}) when is_integer(seq) do
    if tombstone_headers?(msg["hdrs"]) do
      {:ok, nil}
    else
      case msg["data"] do
        data when is_binary(data) ->
          with {:ok, raw} <- Base.decode64(data), do: {:ok, {raw, seq}}

        nil ->
          {:ok, nil}
      end
    end
  end

  defp decode_stream_msg_get(other), do: {:error, {:invalid_kv_get_response, other}}

  defp tombstone_headers?(hdrs) when is_binary(hdrs) do
    case Base.decode64(hdrs) do
      {:ok, decoded} ->
        decoded =~ "KV-Operation: DEL" or decoded =~ "KV-Operation: PURGE"

      :error ->
        false
    end
  end

  defp tombstone_headers?(_), do: false

  defp decode_manifest_entry(_name, nil), do: {:ok, nil}

  defp decode_manifest_entry(name, {raw_json, revision})
       when is_binary(raw_json) and is_integer(revision) and revision > 0 do
    case Jason.decode(raw_json) do
      {:ok, %{"version" => version, "sha256" => sha256} = manifest}
      when is_integer(version) and version >= 0 and is_binary(sha256) ->
        {:ok, %{manifest: manifest, version: version, sha256: sha256, revision: revision}}

      {:ok, other} ->
        {:error, {:invalid_manifest, name, other}}

      {:error, reason} ->
        {:error, {:invalid_manifest_json, name, reason}}
    end
  end

  defp decode_manifest_entry(name, other), do: {:error, {:invalid_manifest_entry, name, other}}
end

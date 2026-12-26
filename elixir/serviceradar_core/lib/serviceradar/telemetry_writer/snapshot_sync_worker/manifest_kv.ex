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

  @doc "Writes a manifest JSON string unconditionally or with CAS when `:expected_revision` is set."
  @spec write_manifest(
          String.t(),
          String.t(),
          binary(),
          (String.t(), String.t(), binary() -> term()),
          keyword()
        ) ::
          {:ok, pos_integer() | nil} | {:error, term()}
  def write_manifest(bucket, name, manifest_json, kv_put, opts) do
    case Keyword.get(opts, :expected_revision) do
      expected when is_integer(expected) and expected >= 0 ->
        cas_fun =
          case Keyword.get(opts, :kv_put_cas) do
            fun when is_function(fun, 4) -> fun
            _ -> &default_kv_put_cas/4
          end

        case cas_fun.(bucket, name, manifest_json, expected) do
          {:ok, rev} when is_integer(rev) and rev > 0 -> {:ok, rev}
          :ok -> {:ok, nil}
          {:error, :conflict} -> {:error, {:cas_conflict, :conflict}}
          {:error, _} = error -> error
        end

      nil ->
        with :ok <- kv_put.(bucket, name, manifest_json), do: {:ok, nil}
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

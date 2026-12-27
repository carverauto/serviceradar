defmodule ServiceRadarWebNG.ObjectStoreWrite do
  @moduledoc """
  Writes an object-store object so that the object previously stored under the
  same name stays readable until its replacement is complete.

  The new chunks are published under a fresh chunk id, then the metadata naming
  that id. Only after the metadata is stored are the previous chunks removed.

  Each publish is stored (the stream acknowledged it), rejected (the stream
  returned an error acknowledgement) or unknown (no answer arrived, or the
  connection exited during the call).
  A chunk that is not stored ends the write and the attempt's chunks are
  removed. Rejected metadata removes the attempt's chunks and leaves the
  previous object as it was. Unknown metadata is settled by reading the object
  once: if it names the new chunk id the write took effect. Otherwise the
  attempt's chunks are removed and the previous object's are kept, so metadata
  that lands later names chunks that no longer exist and the object reads as
  damaged or incomplete instead of returning bytes other than the ones the
  caller kept on record. A package whose object reads as damaged is imported or
  uploaded again; keeping the previous object readable in that case would need
  a separate object name per content.

  `store` supplies the store operations, so the same order applies to the
  JetStream object store and to the test stand-in. The two publishes return
  what `ServiceRadar.NATS.JetStreamPublish.publish_acked/3` returns:

    * `info.(name)` -> `{:ok, %{nuid: id}}`, `{:error, reason}`
    * `publish_chunk.(id, chunk)` -> `{:ok, ack}` or `{:error, reason}`
    * `publish_meta.(name, id, chunks, size, digest)` -> `{:ok, ack}` or `{:error, reason}`
    * `purge_chunks.(id)` -> `:ok` or `{:error, reason}`
  """

  require Logger

  @chunk_size 128 * 1024

  @type store :: %{
          info: (String.t() -> {:ok, map()} | {:error, term()}),
          publish_chunk: (String.t(), binary() -> {:ok, term()} | {:error, term()}),
          publish_meta: (String.t(), String.t(), non_neg_integer(), non_neg_integer(), binary() ->
                           {:ok, term()} | {:error, term()}),
          purge_chunks: (String.t() -> :ok | {:error, term()})
        }

  @spec put(store(), String.t(), binary()) :: :ok | {:error, term()}
  def put(store, name, payload) when is_binary(payload) do
    nuid = new_nuid()

    with {:ok, previous} <- current_nuid(store, name) do
      case publish(store, name, nuid, payload) do
        :stored ->
          purge(store, previous, name)
          :ok

        {:rejected, reason} ->
          purge(store, nuid, name)
          {:error, reason}

        {:unknown, reason} ->
          with {:error, purge_error} <- call(store.purge_chunks, [nuid]) do
            Logger.error(
              "Object metadata outcome unknown and its chunks could not be removed; the stored bytes " <>
                "may change, import the package again name=#{name} chunk_id=#{nuid} error=#{inspect(purge_error)}"
            )
          end

          {:error, reason}
      end
    end
  end

  defp current_nuid(store, name) do
    case call(store.info, [name]) do
      {:ok, %{nuid: nuid}} when is_binary(nuid) -> {:ok, nuid}
      {:ok, _meta} -> {:ok, nil}
      {:error, %{"code" => 404}} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp publish(store, name, nuid, payload) do
    case publish_chunks(store, nuid, payload) do
      {:ok, chunks, size, digest} ->
        meta_result = call(store.publish_meta, [name, nuid, chunks, size, digest])
        settle_meta(outcome(meta_result), store, name, nuid)

      {:error, reason} ->
        {:rejected, reason}
    end
  end

  defp settle_meta({:unknown, reason}, store, name, nuid) do
    case current_nuid(store, name) do
      {:ok, ^nuid} -> :stored
      _ -> {:unknown, reason}
    end
  end

  defp settle_meta(outcome, _store, _name, _nuid), do: outcome

  defp outcome({:ok, _ack}), do: :stored
  defp outcome({:error, {:jetstream, _error} = reason}), do: {:rejected, reason}
  defp outcome({:error, reason}), do: {:unknown, reason}

  defp publish_chunks(store, nuid, payload) do
    payload
    |> chunk_binary([])
    |> Enum.reduce_while({:ok, 0, 0, :crypto.hash_init(:sha256)}, fn chunk, {:ok, chunks, size, sha} ->
      case call(store.publish_chunk, [nuid, chunk]) do
        {:ok, _} -> {:cont, {:ok, chunks + 1, size + byte_size(chunk), :crypto.hash_update(sha, chunk)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, chunks, size, sha} -> {:ok, chunks, size, :crypto.hash_final(sha)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp call(fun, args) do
    apply(fun, args)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp purge(_store, nil, _name), do: :ok

  defp purge(store, nuid, name) do
    with {:error, reason} <- call(store.purge_chunks, [nuid]) do
      Logger.warning("Could not remove object chunks name=#{name} chunk_id=#{nuid} error=#{inspect(reason)}")
      :ok
    end
  end

  defp chunk_binary(<<chunk::binary-size(@chunk_size), rest::binary>>, acc) when rest != <<>>,
    do: chunk_binary(rest, [chunk | acc])

  defp chunk_binary(chunk, acc), do: Enum.reverse([chunk | acc])

  defp new_nuid do
    18
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end
end

defmodule ServiceRadarWebNG.PluginStorageTestClient do
  @moduledoc false

  # Behaves as the JetStream object store does: chunks are kept per chunk id,
  # an object's metadata names the chunk id it reads from and is replaced by the
  # last publish, and chunks are removed by chunk id. Publishes answer as the
  # broker does and are read through `JetStreamPublish.publish_acked/3`; writes
  # go through `ObjectStoreWrite`, the order production uses.

  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadarWebNG.ObjectStoreWrite

  @stream "OBJ_plugin_storage_test"

  def start_link(name) when is_atom(name) do
    Agent.start_link(
      fn -> %{chunks: %{}, meta: %{}, failures: %{}, seq: 0, meta_attempted?: false, purge_failure: nil} end,
      name: name
    )
  end

  @doc "The next metadata publish fails with `{:error, reason}` and stores nothing."
  def fail_next_put(reason), do: fail_next(:meta, {:transport, reason})

  @doc "The `n`th chunk (1-based) of the next write fails with `{:error, reason}` and is not stored."
  def fail_next_chunk(n, reason) when is_integer(n) and n > 0, do: fail_next({:chunk, n}, {:transport, reason})

  @doc "The stream answers the next metadata publish with an error acknowledgement."
  def reject_next_put, do: fail_next(:meta, :error_ack)

  @doc "The stream answers the `n`th chunk (1-based) of the next write with an error acknowledgement."
  def reject_next_chunk(n) when is_integer(n) and n > 0, do: fail_next({:chunk, n}, :error_ack)

  @doc "The next metadata publish is stored, but its answer is lost (`{:error, :timeout}`)."
  def lose_next_put_reply, do: fail_next(:meta, :stored_then_timeout)

  def delay_next_put, do: fail_next(:meta, :delayed)

  def finish_delayed_put do
    Agent.update(store(), fn state ->
      {{name, metadata}, state} = Map.pop!(state, :pending)
      put_meta(state, name, metadata)
    end)
  end

  def metadata(key), do: Agent.get(store(), &Map.fetch!(&1.meta, key))

  @doc "The next chunk removal fails with `{:error, reason}` and removes nothing."
  def fail_next_purge(reason), do: Agent.update(store(), &%{&1 | purge_failure: reason})

  @doc "The connection exits while the next metadata publish is in flight; nothing is stored."
  def exit_next_put, do: fail_next(:meta, :exit)

  @doc "The connection exits while the `n`th chunk (1-based) of the next write is in flight."
  def exit_next_chunk(n) when is_integer(n) and n > 0, do: fail_next({:chunk, n}, :exit)

  @doc "The read of an object's information after a metadata publish fails with `reason`."
  def fail_info_after_put(reason), do: fail_next(:info_after_meta, reason)

  def put_blob(object_key, payload) when is_binary(object_key) and is_binary(payload) do
    store = store()
    Agent.update(store, &%{&1 | meta_attempted?: false})
    ObjectStoreWrite.put(object_store(store), object_key, payload)
  end

  def put_blob_file(object_key, source_path) when is_binary(source_path) do
    with {:ok, payload} <- File.read(source_path) do
      put_blob(object_key, payload)
    end
  end

  def fetch_blob(object_key) when is_binary(object_key) do
    Agent.get(store(), fn state ->
      case Map.fetch(state.meta, object_key) do
        {:ok, meta} ->
          chunks = Map.get(state.chunks, meta.nuid, [])
          payload = chunks |> Enum.reverse() |> IO.iodata_to_binary()

          cond do
            length(chunks) < meta.chunks -> {:error, :timeout_waiting_for_messages}
            length(chunks) != meta.chunks or byte_size(payload) != meta.size -> {:error, :size_mismatch}
            :crypto.hash(:sha256, payload) != meta.digest -> {:error, :digest_mismatch}
            true -> {:ok, {:binary, payload}}
          end

        :error ->
          {:error, :not_found}
      end
    end)
  end

  def delete_blob(object_key) when is_binary(object_key) do
    Agent.update(store(), fn state ->
      {%{nuid: nuid}, meta} = Map.pop(state.meta, object_key, %{nuid: nil})
      %{state | meta: meta, chunks: Map.delete(state.chunks, nuid)}
    end)
  end

  def blob_exists?(object_key) when is_binary(object_key) do
    Agent.get(store(), &Map.has_key?(&1.meta, object_key))
  end

  @doc "Every chunk id that currently holds chunks."
  def chunk_ids, do: Agent.get(store(), &Map.keys(&1.chunks))

  defp object_store(store) do
    %{
      info: fn name -> store |> Agent.get_and_update(&info(&1, name)) |> connection_exit() end,
      publish_chunk: fn nuid, chunk ->
        JetStreamPublish.publish_acked("$O.test.C.#{nuid}", chunk,
          request: fn _subject, _body, _opts ->
            store |> Agent.get_and_update(&publish_chunk(&1, nuid, chunk)) |> connection_exit()
          end
        )
      end,
      publish_meta: fn name, nuid, chunks, size, digest ->
        metadata = %{nuid: nuid, chunks: chunks, size: size, digest: digest}

        JetStreamPublish.publish_acked("$O.test.M.#{name}", nuid,
          request: fn _subject, _body, _opts ->
            store |> Agent.get_and_update(&publish_meta(&1, name, metadata)) |> connection_exit()
          end
        )
      end,
      purge_chunks: fn nuid -> Agent.get_and_update(store, &purge(&1, nuid)) end
    }
  end

  defp connection_exit({:error, :exit}), do: exit({:shutdown, :connection_closed})
  defp connection_exit(result), do: result

  defp purge(%{purge_failure: nil} = state, nuid), do: {:ok, %{state | chunks: Map.delete(state.chunks, nuid)}}
  defp purge(%{purge_failure: reason} = state, _nuid), do: {{:error, reason}, %{state | purge_failure: nil}}

  defp info(%{meta_attempted?: true, failures: %{info_after_meta: reason} = failures} = state, _name) do
    {{:error, reason}, %{state | failures: Map.delete(failures, :info_after_meta)}}
  end

  defp info(state, name) do
    case Map.fetch(state.meta, name) do
      {:ok, metadata} -> {{:ok, metadata}, state}
      :error -> {{:error, %{"code" => 404, "description" => "no message found"}}, state}
    end
  end

  defp publish_chunk(state, nuid, chunk) do
    index = length(Map.get(state.chunks, nuid, [])) + 1
    {failure, failures} = Map.pop(state.failures, {:chunk, index})
    state = %{state | failures: failures}

    case failure do
      nil -> store_chunk(state, nuid, chunk)
      failure -> refuse(state, failure)
    end
  end

  defp store_chunk(state, nuid, chunk) do
    state
    |> Map.update!(:chunks, &Map.update(&1, nuid, [chunk], fn chunks -> [chunk | chunks] end))
    |> acknowledge()
  end

  defp publish_meta(state, name, metadata) do
    {failure, failures} = Map.pop(state.failures, :meta)
    state = %{state | failures: failures, meta_attempted?: true}

    case failure do
      nil ->
        state |> put_meta(name, metadata) |> acknowledge()

      :delayed ->
        {{:error, :timeout}, Map.put(state, :pending, {name, metadata})}

      :stored_then_timeout ->
        {{:error, :timeout}, put_meta(state, name, metadata)}

      failure ->
        refuse(state, failure)
    end
  end

  defp put_meta(state, name, metadata), do: %{state | meta: Map.put(state.meta, name, metadata)}

  defp acknowledge(state) do
    seq = state.seq + 1
    {{:ok, %{body: Jason.encode!(%{"stream" => @stream, "seq" => seq})}}, %{state | seq: seq}}
  end

  defp refuse(state, :error_ack) do
    body = %{"stream" => @stream, "seq" => 0, "error" => %{"code" => 503, "description" => "maximum bytes exceeded"}}
    {{:ok, %{body: Jason.encode!(body)}}, state}
  end

  defp refuse(state, {:transport, reason}), do: {{:error, reason}, state}
  defp refuse(state, :exit), do: {{:error, :exit}, state}

  defp fail_next(kind, failure), do: Agent.update(store(), &%{&1 | failures: Map.put(&1.failures, kind, failure)})

  defp store do
    :serviceradar_web_ng
    |> Application.fetch_env!(:plugin_storage)
    |> Keyword.fetch!(:test_store)
  end
end

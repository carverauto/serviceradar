defmodule ServiceRadar.YAMLDocument do
  @moduledoc """
  Decodes YAML within memory, time and size limits.

  The time and memory a document needs do not follow from its length, and an alias
  repeats the value it names. So the decode runs in an unlinked, monitored process
  with a bounded heap, and the decoded document is measured there before it is sent
  back: strings are kept outside the heap, and sending a value writes out every
  repeat in full. The process ends with the caller, whatever the time limit.
  """

  @type limits :: [
          max_heap_words: pos_integer(),
          timeout_ms: pos_integer(),
          max_decoded_bytes: pos_integer()
        ]

  @doc """
  Decodes the last document in `binary`. All limits are required.

  Returns `{:error, :bounded}` when a limit is reached, and `{:error, reason}` when
  the input is not valid YAML. `:max_decoded_bytes` counts one byte for each value
  plus the bytes of each string, once for every place the value appears.
  """
  @spec decode(binary(), limits()) :: {:ok, term()} | {:error, :bounded | term()}
  def decode(binary, limits) when is_binary(binary) do
    max_heap_words = Keyword.fetch!(limits, :max_heap_words)
    timeout_ms = Keyword.fetch!(limits, :timeout_ms)
    max_decoded_bytes = Keyword.fetch!(limits, :max_decoded_bytes)

    ensure_yaml_runtime()
    parent = self()
    token = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        end_with(parent)
        Process.flag(:max_heap_size, %{size: max_heap_words, kill: true, error_logger: false})
        send(parent, {token, read(binary, max_decoded_bytes)})
      end)

    receive do
      {^token, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, :killed} ->
        {:error, :bounded}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, reason}
    after
      timeout_ms ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])
        {:error, :bounded}
    end
  end

  # A link would also carry the decode's exit to the caller, and a process that is busy
  # decoding cannot act on a monitor message. So a second process watches both and stops
  # this one. A caller that is already gone is reported at once.
  defp end_with(caller) do
    decoder = self()

    spawn(fn ->
      caller_monitor = Process.monitor(caller)
      decoder_monitor = Process.monitor(decoder)

      receive do
        {:DOWN, ^caller_monitor, :process, _pid, _reason} -> Process.exit(decoder, :kill)
        {:DOWN, ^decoder_monitor, :process, _pid, _reason} -> :ok
      end
    end)
  end

  defp read(binary, max_decoded_bytes) do
    case YamlElixir.read_from_string(binary) do
      {:ok, document} ->
        if remaining(document, max_decoded_bytes) < 0,
          do: {:error, :bounded},
          else: {:ok, document}

      {:error, %YamlElixir.ParsingError{type: :max_nodes_exceeded}} ->
        {:error, :bounded}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Stops descending once the budget is spent.
  defp remaining(_value, left) when left < 0, do: left
  defp remaining(value, left) when is_binary(value), do: left - 1 - byte_size(value)
  defp remaining(value, left) when is_integer(value), do: left - :erlang.external_size(value)
  defp remaining(value, left) when is_list(value), do: Enum.reduce(value, left - 1, &remaining/2)

  defp remaining(value, left) when is_map(value) do
    Enum.reduce(value, left - 1, fn {key, item}, left -> remaining(item, remaining(key, left)) end)
  end

  # A mapping used as a key is left in the parser's own tuple form.
  defp remaining(value, left) when is_tuple(value),
    do: value |> Tuple.to_list() |> remaining(left)

  defp remaining(_value, left), do: left - 1

  # `YamlElixir.read_from_string/1` calls `Application.start(:yamerl)`, which
  # blocks on `application_controller` and preloads core schema modules through
  # `code_server` on a cold VM. Run that one-time boot outside the per-document
  # timeout so cold-start contention cannot fail a valid document.
  defp ensure_yaml_runtime do
    if is_nil(Process.whereis(:yamerl_sup)) do
      _ = Application.ensure_all_started(:yamerl)
    end

    _ = Code.ensure_loaded?(YamlElixir)
    _ = Code.ensure_loaded?(YamlElixir.Mapper)
    :ok
  end
end

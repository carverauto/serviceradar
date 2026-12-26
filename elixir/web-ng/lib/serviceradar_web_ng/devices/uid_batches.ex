defmodule ServiceRadarWebNG.Devices.UidBatches do
  @moduledoc """
  Walks a device uid selection in fixed-size batches.
  """

  @uid_write_batch 200

  @doc """
  Apply `fun` to every uid, #{@uid_write_batch} at a time.

  `fun` returns `{:ok, count}`, `{:ok, count, extra}`, or `:ok` for a batch.
  The default is to keep going after a failed batch. Pass `on_error: :halt`
  only when the operator asked to stop at the first error.

  A finished walk is `{:ok, summary}`. A halted walk is `{:error, summary}`.
  `summary` carries `:applied`, `:failed`, `:total`, `:errors`, and `:extras`.
  """
  def each(uids, fun, opts \\ []) when is_list(uids) and is_function(fun, 1) do
    on_error = Keyword.get(opts, :on_error, :continue)

    empty = %{applied: 0, failed: 0, total: length(uids), errors: [], extras: []}

    uids
    |> Enum.chunk_every(@uid_write_batch)
    |> Enum.reduce_while({:ok, empty}, fn batch, {:ok, acc} ->
      case fun.(batch) do
        {:ok, count, extra} when is_integer(count) ->
          {:cont, {:ok, add_batch(acc, count, extra)}}

        {:ok, count} when is_integer(count) ->
          {:cont, {:ok, add_batch(acc, count, nil)}}

        :ok ->
          {:cont, {:ok, add_batch(acc, length(batch), nil)}}

        {:error, reason} ->
          acc = %{acc | failed: acc.failed + length(batch), errors: [reason | acc.errors]}

          if on_error == :halt do
            {:halt, {:error, acc}}
          else
            {:cont, {:ok, acc}}
          end
      end
    end)
    |> normalize_batch_summary()
  end

  defp add_batch(acc, count, nil), do: %{acc | applied: acc.applied + count}

  defp add_batch(acc, count, extra) do
    %{acc | applied: acc.applied + count, extras: [extra | acc.extras]}
  end

  defp normalize_batch_summary({status, acc}) do
    {status, %{acc | errors: Enum.reverse(acc.errors), extras: Enum.reverse(acc.extras)}}
  end
end

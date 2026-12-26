defmodule ServiceRadar.TelemetryWriter.StateOwners.BlockLease do
  @moduledoc """
  Fenced block lease verification for block-leased `STATE_V1` families.

  Rejects:
    * missing lease (`:missing_block_lease`)
    * out-of-range block (`{:invalid_block, block}`)
    * non-positive fencing token (`:invalid_fencing_token`)
    * blank holder (`:missing_lease_holder`)
    * stale fencing token (`incoming_token != current_token`)
    * mismatched holder when tokens are equal (`:lease_holder_mismatch`)
    * missing current lease (`:no_active_lease`)
  """

  @valid_blocks 0..127

  @doc """
  Verifies `lease` against the current lease, read from `:lease_lookup_fn`
  (`fn family, block -> lease | nil end`) or `:current_lease`.
  """
  @spec verify(map() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def verify(lease, opts \\ [])

  def verify(nil, _opts), do: {:error, :missing_block_lease}

  def verify(lease, opts) when is_map(lease) do
    family = get_field(lease, :family)
    block = get_field(lease, :block)
    token = get_field(lease, :fencing_token)
    holder = get_field(lease, :holder_id)

    cond do
      block not in @valid_blocks ->
        {:error, {:invalid_block, block}}

      not (is_integer(token) and token > 0) ->
        {:error, :invalid_fencing_token}

      not (is_binary(holder) and String.trim(holder) != "") ->
        {:error, :missing_lease_holder}

      true ->
        check_fence(
          %{family: family, block: block, fencing_token: token, holder_id: holder},
          current_lease(family, block, opts)
        )
    end
  end

  def verify(_lease, _opts), do: {:error, :missing_block_lease}

  defp current_lease(family, block, opts) do
    case Keyword.get(opts, :lease_lookup_fn) do
      fun when is_function(fun, 2) -> fun.(family, block)
      _ -> Keyword.get(opts, :current_lease)
    end
  end

  defp check_fence(_incoming, current) when not is_map(current), do: {:error, :no_active_lease}

  defp check_fence(incoming, current) when is_map(current) do
    current_token = get_field(current, :fencing_token)
    current_holder = get_field(current, :holder_id)

    cond do
      get_field(current, :block) not in [nil, incoming.block] ->
        {:error, :no_active_lease}

      incoming.fencing_token !== current_token ->
        {:error,
         {:stale_fencing_token, %{incoming: incoming.fencing_token, current: current_token}}}

      incoming.holder_id != current_holder ->
        {:error,
         {:lease_holder_mismatch, %{incoming: incoming.holder_id, current: current_holder}}}

      true ->
        {:ok, incoming}
    end
  end

  defp get_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end

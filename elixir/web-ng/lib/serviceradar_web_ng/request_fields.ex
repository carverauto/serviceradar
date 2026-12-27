defmodule ServiceRadarWebNG.RequestFields do
  @moduledoc """
  Strict request-field checks shared by the operator action APIs and their
  domain services.
  """

  @spec reject_unknown_keys(map(), [String.t()]) :: :ok | {:error, {:unknown_fields, [String.t()]}}
  def reject_unknown_keys(params, allowed) when is_map(params) do
    case params |> Map.keys() |> Enum.reject(&(&1 in allowed)) |> Enum.sort() do
      [] -> :ok
      unknown -> {:error, {:unknown_fields, unknown}}
    end
  end

  @spec cast_uuid(term()) :: {:ok, Ecto.UUID.t()} | :error
  def cast_uuid(value) when is_binary(value) and byte_size(value) == 36, do: Ecto.UUID.cast(value)
  def cast_uuid(_value), do: :error

  @spec cast_uuid_list([term()]) :: {:ok, [Ecto.UUID.t()]} | :error
  def cast_uuid_list(values) when is_list(values) do
    values
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
      case cast_uuid(value) do
        {:ok, uuid} -> {:cont, {:ok, [uuid | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, uuids} -> {:ok, uuids |> Enum.reverse() |> Enum.uniq()}
      :error -> :error
    end
  end
end

defmodule ServiceRadar.Accounting.BackboneCapacityGroup.Validations.MembersPorts do
  @moduledoc false
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def validate(changeset, _opts, _context) do
    case fetch_proposed(changeset, :members) do
      :unchanged -> :ok
      {:ok, members} -> validate_members(members)
    end
  end

  @impl true
  def atomic(changeset, opts, context) do
    case validate(changeset, opts, context) do
      :ok -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp fetch_proposed(changeset, attr) do
    case Ash.Changeset.fetch_change(changeset, attr) do
      {:ok, value} ->
        {:ok, value}

      :error ->
        case Map.fetch(changeset.atomics || %{}, attr) do
          {:ok, value} -> {:ok, value}
          :error -> :unchanged
        end
    end
  end

  defp validate_members(members) when not is_map(members) do
    {:error,
     InvalidAttribute.exception(field: :members, message: "must be a map with a ports list")}
  end

  defp validate_members(members) do
    case Map.fetch(members, "ports") do
      {:ok, ports} when is_list(ports) ->
        validate_ports(ports)

      :error ->
        if Map.has_key?(members, :ports) and is_list(members[:ports]) do
          validate_ports(members[:ports])
        else
          {:error,
           InvalidAttribute.exception(field: :members, message: "must contain a ports list")}
        end

      _ ->
        {:error, InvalidAttribute.exception(field: :members, message: "ports must be a list")}
    end
  end

  defp validate_ports(ports) do
    ports
    |> Enum.reduce_while({:ok, MapSet.new()}, fn port, {:ok, seen} ->
      case validate_port(port) do
        {:ok, identity} ->
          if MapSet.member?(seen, identity) do
            {:halt,
             {:error,
              InvalidAttribute.exception(
                field: :members,
                message:
                  "contains duplicate port identity #{elem(identity, 0)}:#{elem(identity, 1)}"
              )}}
          else
            {:cont, {:ok, MapSet.put(seen, identity)}}
          end

        {:error, message} ->
          {:halt, {:error, InvalidAttribute.exception(field: :members, message: message)}}
      end
    end)
    |> case do
      {:ok, _seen} -> :ok
      {:error, err} -> {:error, err}
    end
  end

  defp validate_port(port) when not is_map(port) do
    {:error, "each port entry must be a map with device_uid and interface_uid"}
  end

  defp validate_port(port) do
    dev = Map.get(port, "device_uid", Map.get(port, :device_uid))
    iface = Map.get(port, "interface_uid", Map.get(port, :interface_uid))
    if_idx = Map.get(port, "if_index", Map.get(port, :if_index))

    cond do
      not non_empty_string?(dev) ->
        {:error, "each port entry requires a non-empty device_uid string"}

      not non_empty_string?(iface) ->
        {:error, "each port entry requires a non-empty interface_uid string"}

      not (is_nil(if_idx) or (is_integer(if_idx) and if_idx >= 0)) ->
        {:error, "port if_index must be nil or a non-negative integer"}

      true ->
        {:ok, {String.trim(dev), String.trim(iface)}}
    end
  end

  defp non_empty_string?(val), do: is_binary(val) and String.trim(val) != ""
end

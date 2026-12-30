defmodule ServiceRadar.NetworkDiscovery.WorldInventory do
  @moduledoc "Bounded inventory projection for persistent topology labels and semantic visibility."

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Identity.Address
  alias ServiceRadar.Inventory.Identity.Mac

  require Ash.Query

  @batch_size 500
  @infrastructure_types ~w(switch switchl2 hub firewall loadbalancer accesspoint ap apbridge wirelesscontroller wlc hypervisor ids ips)

  @doc "Feeds minimal live inventory to a native world builder in bounded batches."
  def stream(accumulator, callback) when is_function(callback, 2) do
    Device
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(is_nil(deleted_at))
    |> Ash.Query.select([:uid, :type_id, :type, :name, :hostname, :ip, :mac])
    |> Ash.Query.load([:device_role])
    |> Page.stream!(actor: SystemActor.system(:topology_world), batch_size: @batch_size)
    |> Stream.map(&project/1)
    |> Stream.chunk_every(@batch_size)
    |> Enum.reduce_while({:ok, accumulator}, fn rows, {:ok, acc} ->
      case callback.(rows, acc) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @doc "Projects stored device classification; display names never determine importance."
  def project(%{uid: id} = device) do
    %{
      id: id,
      label: label(device, id),
      importance:
        importance(
          Map.get(device, :type_id),
          Map.get(device, :type),
          device_role(device)
        )
    }
  end

  defp importance(12, _type, _role), do: 0
  defp importance(type_id, _type, _role) when type_id in [9, 10, 11, 13, 14, 15], do: 1

  defp importance(type_id, type, role) when type_id in [nil, 0, 99] do
    case classify_type_string(type) do
      nil -> classify_type_string(role) || 2
      level -> level
    end
  end

  defp importance(_type_id, _type, _role), do: 2

  defp classify_type_string(value) when is_binary(value) do
    case value |> String.downcase() |> String.replace(~r/[\s_-]+/u, "") do
      "router" -> 0
      normalized when normalized in @infrastructure_types -> 1
      _ -> nil
    end
  end

  defp classify_type_string(_value), do: nil

  defp device_role(device) do
    case Map.get(device, :device_role) do
      role when is_binary(role) and role != "" ->
        role

      _ ->
        case Map.get(device, :metadata) do
          %{"device_role" => role} when is_binary(role) and role != "" -> role
          _ -> nil
        end
    end
  end

  defp label(device, id) do
    name = trim_non_empty(Map.get(device, :name))
    hostname = trim_non_empty(Map.get(device, :hostname))

    preferred =
      cond do
        non_ip_label?(name) -> name
        non_ip_label?(hostname) -> hostname
        true -> address_label(device, name, hostname) || trim_non_empty(id) || to_string(id)
      end

    bounded_label(preferred)
  end

  defp address_label(device, name, hostname) do
    # Discovery can leave the first observed IP in the name after a better
    # primary arrives. Apply inventory's address preference and tie breaker.
    ip = trim_non_empty(Map.get(device, :ip))
    Address.best([ip, name, hostname], ip) || mac_label(Map.get(device, :mac))
  end

  defp mac_label(address) do
    case Mac.normalize_mac(address) do
      nil -> nil
      mac -> Enum.join(for(<<octet::binary-size(2) <- mac>>, do: octet), ":")
    end
  end

  defp trim_non_empty(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_non_empty(_value), do: nil

  defp non_ip_label?(value) when is_binary(value), do: Address.classify(value) == :invalid
  defp non_ip_label?(_value), do: false

  defp bounded_label(value) when byte_size(value) <= 256, do: value
  defp bounded_label(value), do: value |> binary_part(0, 256) |> complete_utf8()

  defp complete_utf8(value) do
    if String.valid?(value) do
      value
    else
      value |> binary_part(0, byte_size(value) - 1) |> complete_utf8()
    end
  end
end

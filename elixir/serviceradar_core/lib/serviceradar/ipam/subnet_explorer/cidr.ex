defmodule ServiceRadar.IPAM.SubnetExplorer.Cidr do
  @moduledoc false

  import Bitwise

  @type cidr_info :: %{
          cidr: String.t(),
          family: 4 | 6,
          prefix_len: non_neg_integer(),
          network_address: String.t(),
          broadcast_address: String.t() | nil,
          first_host: String.t(),
          last_host: String.t(),
          total_addresses: non_neg_integer(),
          usable_hosts: non_neg_integer(),
          network_bits: String.t(),
          netmask: String.t() | nil
        }

  @spec calculate_cidr(String.t()) :: {:ok, cidr_info()} | {:error, :invalid_cidr}
  def calculate_cidr(raw) when is_binary(raw) do
    with [ip_str, len_str] <- raw |> String.trim() |> String.split("/", parts: 2),
         {:ok, ip_tuple} <- :inet.parse_address(String.to_charlist(ip_str)),
         {prefix_len, ""} <- Integer.parse(len_str) do
      case ip_tuple do
        {_, _, _, _} when prefix_len in 0..32 ->
          {:ok, ipv4_cidr_info(ip_tuple, prefix_len)}

        {_, _, _, _, _, _, _, _} when prefix_len in 0..128 ->
          {:ok, ipv6_cidr_info(ip_tuple, prefix_len)}

        _ ->
          {:error, :invalid_cidr}
      end
    else
      _ -> {:error, :invalid_cidr}
    end
  end

  def calculate_cidr(_), do: {:error, :invalid_cidr}

  @spec ip_in_cidr?(String.t(), String.t()) :: boolean()
  def ip_in_cidr?(ip_str, cidr_str) when is_binary(ip_str) and is_binary(cidr_str) do
    with [net_str, len_str] <- cidr_str |> String.trim() |> String.split("/", parts: 2),
         {:ok, ip_tuple} <- :inet.parse_address(String.to_charlist(String.trim(ip_str))),
         {:ok, net_tuple} <- :inet.parse_address(String.to_charlist(String.trim(net_str))),
         {prefix_len, ""} <- Integer.parse(len_str),
         true <- tuple_size(ip_tuple) == tuple_size(net_tuple) do
      bits = if tuple_size(ip_tuple) == 4, do: 32, else: 128

      if prefix_len in 0..bits do
        mask = mask_int(bits, prefix_len)
        (tuple_to_int(ip_tuple) &&& mask) == (tuple_to_int(net_tuple) &&& mask)
      else
        false
      end
    else
      _ -> false
    end
  end

  def ip_in_cidr?(_, _), do: false

  @spec canonical_ip(term()) :: String.t() | nil
  def canonical_ip(ip_str) when is_binary(ip_str) do
    case :inet.parse_address(String.to_charlist(String.trim(ip_str))) do
      {:ok, tuple} -> tuple |> :inet.ntoa() |> List.to_string()
      _ -> nil
    end
  end

  def canonical_ip(_), do: nil

  def usable_host_address?(ip, %{
        family: 4,
        prefix_len: len,
        network_address: net,
        broadcast_address: bcast,
        cidr: cidr
      })
      when is_binary(ip) and len < 31 do
    case canonical_ip(ip) do
      nil -> false
      canon -> canon != net and canon != bcast and ip_in_cidr?(canon, cidr)
    end
  end

  def usable_host_address?(ip, %{cidr: cidr}) when is_binary(ip), do: ip_in_cidr?(ip, cidr)
  def usable_host_address?(_ip, _info), do: false

  def mac_search_hex(raw) when is_binary(raw) do
    trimmed = raw |> String.trim() |> String.downcase()

    cond do
      trimmed == "" ->
        nil

      String.contains?(trimmed, "/") ->
        nil

      String.contains?(trimmed, ".") and not (trimmed =~ ~r/^[0-9a-f]{4}(\.[0-9a-f]{1,4}){1,2}$/) ->
        nil

      true ->
        hex = String.replace(trimmed, [":", "-", "."], "")

        if hex != "" and hex =~ ~r/^[0-9a-f]+$/ and String.length(hex) <= 12 do
          hex
        end
    end
  end

  def mac_search_hex(_), do: nil

  defp ipv4_cidr_info(ip_tuple, prefix_len) do
    mask = mask_int(32, prefix_len)
    ip_int = tuple_to_int(ip_tuple)
    net_int = ip_int &&& mask
    host_mask = bxor(mask, 0xFFFFFFFF)
    bcast_int = net_int ||| host_mask
    total = 1 <<< (32 - prefix_len)

    {first_int, last_int, usable} =
      cond do
        prefix_len == 32 -> {net_int, net_int, 1}
        prefix_len == 31 -> {net_int, bcast_int, 2}
        true -> {net_int + 1, bcast_int - 1, max(total - 2, 0)}
      end

    net_str = format_ipv4(net_int)

    %{
      cidr: "#{net_str}/#{prefix_len}",
      family: 4,
      prefix_len: prefix_len,
      network_address: net_str,
      broadcast_address: format_ipv4(bcast_int),
      first_host: format_ipv4(first_int),
      last_host: format_ipv4(last_int),
      total_addresses: total,
      usable_hosts: usable,
      network_bits: format_ipv4_binary(net_int),
      netmask: format_ipv4(mask)
    }
  end

  defp ipv6_cidr_info(ip_tuple, prefix_len) do
    mask = mask_int(128, prefix_len)
    ip_int = tuple_to_int(ip_tuple)
    net_int = ip_int &&& mask
    host_mask = bxor(mask, (1 <<< 128) - 1)
    last_int = net_int ||| host_mask
    total = 1 <<< (128 - prefix_len)
    net_str = format_ipv6(net_int)

    %{
      cidr: "#{net_str}/#{prefix_len}",
      family: 6,
      prefix_len: prefix_len,
      network_address: net_str,
      broadcast_address: nil,
      first_host: net_str,
      last_host: format_ipv6(last_int),
      total_addresses: total,
      usable_hosts: total,
      network_bits: net_int |> Integer.to_string(2) |> String.pad_leading(128, "0"),
      netmask: nil
    }
  end

  defp mask_int(_bits, 0), do: 0
  defp mask_int(bits, prefix_len), do: ((1 <<< prefix_len) - 1) <<< (bits - prefix_len)

  defp tuple_to_int({a, b, c, d}) do
    a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d
  end

  defp tuple_to_int({a, b, c, d, e, f, g, h}) do
    a <<< 112 ||| b <<< 96 ||| c <<< 80 ||| d <<< 64 |||
      e <<< 48 ||| f <<< 32 ||| g <<< 16 ||| h
  end

  defp format_ipv4(int) do
    {int >>> 24 &&& 0xFF, int >>> 16 &&& 0xFF, int >>> 8 &&& 0xFF, int &&& 0xFF}
    |> :inet.ntoa()
    |> List.to_string()
  end

  defp format_ipv4_binary(int) do
    Enum.map_join([24, 16, 8, 0], ".", fn shift ->
      (int >>> shift &&& 0xFF) |> Integer.to_string(2) |> String.pad_leading(8, "0")
    end)
  end

  defp format_ipv6(int) do
    [112, 96, 80, 64, 48, 32, 16, 0]
    |> Enum.map(fn shift -> int >>> shift &&& 0xFFFF end)
    |> List.to_tuple()
    |> :inet.ntoa()
    |> List.to_string()
  end
end

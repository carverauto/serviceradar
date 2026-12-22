defmodule ServiceRadar.Integrations.PublicHttpsUrl do
  @moduledoc """
  Checks the address of an external HTTPS service that an operator enters.

  Requires `https://` and a host name. Refuses user info, query, fragment and
  control characters, and localhost, metadata, loopback, link-local, private,
  CGNAT, ULA, multicast and reserved literal addresses.
  """

  import Bitwise

  @forbidden_hosts MapSet.new([
                     "localhost",
                     "localhost.localdomain",
                     "metadata.google.internal",
                     "metadata.goog",
                     "instance-data"
                   ])

  @spec valid?(term()) :: boolean()
  def valid?(url) when is_binary(url) do
    not Regex.match?(~r/[\x00-\x1f\x7f]/, url) and
      case URI.new(String.trim(url)) do
        {:ok,
         %URI{scheme: scheme, host: host, port: port, userinfo: nil, query: nil, fragment: nil}}
        when is_binary(scheme) and is_binary(host) and host != "" ->
          String.downcase(scheme) == "https" and valid_port?(port) and valid_public_host?(host)

        _ ->
          false
      end
  end

  def valid?(_), do: false

  defp valid_port?(nil), do: true
  defp valid_port?(port) when is_integer(port) and port > 0 and port <= 65_535, do: true
  defp valid_port?(_), do: false

  defp valid_public_host?(host) when is_binary(host) do
    host_down = String.downcase(host)
    has_trailing_dot = String.ends_with?(host_down, ".")
    normalized = String.trim_trailing(host_down, ".")

    cond do
      not Regex.match?(~r/\A[A-Za-z0-9._:-]+\z/, host) ->
        false

      normalized == "" or String.starts_with?(host_down, ".") or String.contains?(host_down, "..") ->
        false

      MapSet.member?(@forbidden_hosts, normalized) or String.ends_with?(normalized, ".localhost") ->
        false

      true ->
        validate_host_literal(normalized, has_trailing_dot)
    end
  end

  defp validate_host_literal(host, has_trailing_dot) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, _ip} when has_trailing_dot -> false
      {:ok, ip} -> not forbidden_literal_ip?(ip)
      {:error, _} -> not String.contains?(host, ":")
    end
  end

  # Unspecified (0.0.0.0/8)
  defp forbidden_literal_ip?({0, _, _, _}), do: true
  # RFC1918 10.0.0.0/8
  defp forbidden_literal_ip?({10, _, _, _}), do: true
  # CGNAT 100.64.0.0/10
  defp forbidden_literal_ip?({100, b, _, _}) when b >= 64 and b <= 127, do: true
  # Loopback 127.0.0.0/8
  defp forbidden_literal_ip?({127, _, _, _}), do: true
  # Link-local / metadata 169.254.0.0/16
  defp forbidden_literal_ip?({169, 254, _, _}), do: true
  # RFC1918 172.16.0.0/12
  defp forbidden_literal_ip?({172, b, _, _}) when b >= 16 and b <= 31, do: true
  # RFC1918 192.168.0.0/16
  defp forbidden_literal_ip?({192, 168, _, _}), do: true
  # Multicast (224.0.0.0/4) and Reserved (240.0.0.0/4)
  defp forbidden_literal_ip?({a, _, _, _}) when a >= 224, do: true
  defp forbidden_literal_ip?({_, _, _, _}), do: false

  # IPv6 unspecified & loopback
  defp forbidden_literal_ip?({0, 0, 0, 0, 0, 0, 0, 0}), do: true
  defp forbidden_literal_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  # IPv4-compatible (::/96)
  defp forbidden_literal_ip?({0, 0, 0, 0, 0, 0, high, low}),
    do: embedded_ipv4_forbidden?(high, low)

  # IPv4-mapped (::ffff:0:0/96)
  defp forbidden_literal_ip?({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: embedded_ipv4_forbidden?(high, low)

  # IPv4-translated (::ffff:0:0:0/96)
  defp forbidden_literal_ip?({0, 0, 0, 0, 0xFFFF, 0, high, low}),
    do: embedded_ipv4_forbidden?(high, low)

  # NAT64 well-known prefix (64:ff9b::/96)
  defp forbidden_literal_ip?({0x0064, 0xFF9B, 0, 0, 0, 0, high, low}),
    do: embedded_ipv4_forbidden?(high, low)

  # 6to4 (2002::/16)
  defp forbidden_literal_ip?({0x2002, high, low, _, _, _, _, _}),
    do: embedded_ipv4_forbidden?(high, low)

  # ULA fc00::/7
  defp forbidden_literal_ip?({w1, _, _, _, _, _, _, _}) when (w1 &&& 0xFE00) == 0xFC00, do: true
  # Link-local fe80::/10
  defp forbidden_literal_ip?({w1, _, _, _, _, _, _, _}) when (w1 &&& 0xFFC0) == 0xFE80, do: true
  # Multicast ff00::/8
  defp forbidden_literal_ip?({w1, _, _, _, _, _, _, _}) when (w1 &&& 0xFF00) == 0xFF00, do: true
  defp forbidden_literal_ip?({_, _, _, _, _, _, _, _}), do: false
  defp forbidden_literal_ip?(_), do: true

  defp embedded_ipv4_forbidden?(high, low) do
    forbidden_literal_ip?({high >>> 8, high &&& 0xFF, low >>> 8, low &&& 0xFF})
  end
end

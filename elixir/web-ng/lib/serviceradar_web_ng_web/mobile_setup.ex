defmodule ServiceRadarWebNGWeb.MobileSetup do
  @moduledoc """
  The address of this installation, for an interactive user adding a phone.
  This operation never creates a device, session or authorization grant.
  """

  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Endpoint

  @max_bytes 1024
  @label ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  @segment ~r/\A[A-Za-z0-9._~-]+\z/

  def fetch(scope) do
    with {:ok, _scope} <- RBAC.authorize_current(scope, []),
         :ok <- available(),
         {:ok, url} <- address(Application.get_env(:serviceradar_web_ng, Endpoint, [])[:url]) do
      {:ok, %{server_url: url}}
    end
  end

  def available do
    case ConfigCache.fetch_passive_proxy() do
      {:ok, false} -> :ok
      {:ok, true} -> {:error, :passive_proxy}
      {:error, _} -> {:error, :temporarily_unavailable}
    end
  end

  @doc "Build a plain HTTPS base address exclusively from the public endpoint configuration."
  def address(opts) when is_list(opts) do
    with "https" <- opts[:scheme],
         {:ok, host} <- host(opts[:host]),
         port when is_integer(port) and port in 1..65_535 <- Keyword.get(opts, :port, 443),
         {:ok, prefix} <- prefix(Keyword.get(opts, :path, "/")),
         url = "https://" <> host <> port_suffix(port) <> prefix,
         true <- byte_size(url) <= @max_bytes do
      {:ok, url}
    else
      _ -> {:error, :invalid_server_url}
    end
  end

  def address(_), do: {:error, :invalid_server_url}

  defp port_suffix(443), do: ""
  defp port_suffix(port), do: ":" <> Integer.to_string(port)

  defp host("[" <> rest) do
    with true <- String.ends_with?(rest, "]"),
         address = binary_part(rest, 0, byte_size(rest) - 1),
         {:ok, ip} <- :inet.parse_ipv6strict_address(String.to_charlist(address)) do
      {:ok, "[#{:inet.ntoa(ip)}]"}
    end
  end

  defp host(value) when is_binary(value) and byte_size(value) in 1..253 do
    value = String.downcase(value, :ascii)

    case :inet.parse_strict_address(String.to_charlist(value)) do
      {:ok, ip} when tuple_size(ip) == 8 ->
        {:ok, "[#{:inet.ntoa(ip)}]"}

      {:ok, ip} ->
        {:ok, to_string(:inet.ntoa(ip))}

      _ ->
        labels = String.split(value, ".")

        if Enum.all?(labels, &Regex.match?(@label, &1)) and
             not Regex.match?(~r/\A(?:[0-9]+|0x[a-f0-9]*)\z/, List.last(labels)) do
          {:ok, value}
        end
    end
  end

  defp host(_), do: :error

  defp prefix(path) when path in ["", "/"], do: {:ok, ""}

  defp prefix("/" <> path) do
    segments = path |> String.replace_suffix("/", "") |> String.split("/")

    if Enum.all?(segments, &(&1 not in [".", ".."] and Regex.match?(@segment, &1))) do
      {:ok, "/" <> Enum.join(segments, "/")}
    end
  end

  defp prefix(_), do: :error
end

defmodule ServiceRadarWebNGWeb.Observability.ThreatIntelLinks do
  @moduledoc false

  @spec device_path(term(), term()) :: String.t()
  def device_path(ip, device_uid \\ nil)

  def device_path(_ip, device_uid) when is_binary(device_uid) and device_uid != "" do
    "/devices/" <> URI.encode(device_uid, &URI.char_unreserved?/1)
  end

  def device_path(ip, _device_uid) do
    "/devices?" <> URI.encode_query(%{"q" => ~s(in:devices ip:"#{escape_srql_value(ip)}")})
  end

  @day_seconds 86_400

  @spec netflow_path(term()) :: String.t()
  def netflow_path(ip), do: flow_path(ip)

  @spec flow_path(term(), term()) :: String.t()
  def flow_path(ip, seen_at \\ nil) do
    "/observability/netflows?" <>
      URI.encode_query(%{
        "view" => "explorer",
        "q" => threat_flow_query("in:flows", ip, seen_at)
      })
  end

  @spec attributed_flow_path(term(), term()) :: String.t()
  def attributed_flow_path(ip, seen_at \\ nil) do
    "/observability/flows/attributed?" <>
      URI.encode_query(%{"q" => threat_flow_query("in:attributed_flows", ip, seen_at)})
  end

  defp threat_flow_query(entity, ip, seen_at) do
    window = threat_flow_time_window(seen_at)
    ~s(#{entity} threat_observed_ip:"#{escape_srql_value(ip)}" time:#{window} sort:time:desc)
  end

  defp threat_flow_time_window(seen_at) do
    case parse_seen_at(seen_at) do
      {:ok, dt} ->
        age_seconds = DateTime.diff(DateTime.utc_now(), dt, :second)

        cond do
          age_seconds <= @day_seconds -> "last_24h"
          age_seconds <= 7 * @day_seconds -> "last_7d"
          age_seconds <= 30 * @day_seconds -> "last_30d"
          true -> "last_90d"
        end

      :error ->
        "last_24h"
    end
  end

  defp parse_seen_at(%DateTime{} = dt), do: {:ok, dt}
  defp parse_seen_at(%NaiveDateTime{} = naive), do: {:ok, DateTime.from_naive!(naive, "Etc/UTC")}

  defp parse_seen_at(value) when is_binary(value) do
    trimmed = String.trim(value)

    case DateTime.from_iso8601(trimmed) do
      {:ok, dt, _offset} ->
        {:ok, dt}

      {:error, :missing_offset} ->
        case NaiveDateTime.from_iso8601(trimmed) do
          {:ok, naive} -> {:ok, DateTime.from_naive!(naive, "Etc/UTC")}
          {:error, _} -> :error
        end

      {:error, _} ->
        :error
    end
  end

  defp parse_seen_at(_), do: :error

  @doc """
  True when an SRQL flow query is narrowed to flows with a current IOC match.
  """
  @spec threat_matched?(term()) :: boolean()
  def threat_matched?(query) when is_binary(query) do
    Regex.match?(~r/(?:^|\s)threat_matched:"?(?:true|t|yes|1)"?(?=\s|$)/i, query)
  end

  def threat_matched?(_query), do: false

  @doc """
  Adds `threat_matched:true` to an SRQL flow query, or removes every
  `threat_matched` token when the query is already narrowed to IOC matches.
  """
  @spec toggle_threat_matched(term()) :: String.t()
  def toggle_threat_matched(query) do
    query = to_string(query || "")

    stripped =
      ~r/(?:^|\s)threat_matched:(?:"[^"]*"|\S+)/i
      |> Regex.replace(query, "")
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    if threat_matched?(query), do: stripped, else: String.trim(stripped <> " threat_matched:true")
  end

  @spec investigation_path(keyword()) :: String.t()
  def investigation_path(params \\ []) do
    query =
      params
      |> Enum.filter(fn {_key, value} -> present?(value) end)
      |> Map.new(fn {key, value} -> {to_string(key), to_string(value)} end)

    if query == %{} do
      "/security/threat-intel"
    else
      "/security/threat-intel?" <> URI.encode_query(query)
    end
  end

  @spec settings_path() :: String.t()
  def settings_path, do: "/settings/networks/threat-intel"

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value) when is_integer(value), do: true
  defp present?(value) when is_boolean(value), do: true
  defp present?(_), do: false

  defp escape_srql_value(value) do
    value
    |> to_string()
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end
end

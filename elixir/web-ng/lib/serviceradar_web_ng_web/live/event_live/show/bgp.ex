defmodule ServiceRadarWebNGWeb.EventLive.Show.Bgp do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.EventLive.Show.Anomaly
  alias ServiceRadarWebNGWeb.EventLive.Show.Payload
  alias ServiceRadarWebNGWeb.EventLive.Show.Presentation

  attr(:event, :map, required: true)

  @doc false
  def horizon_bgp_summary(assigns) do
    bgp = horizon_bgp_facts(assigns.event)
    eyebrow = if bgp.has_pathsense?, do: "Horizon PathSense", else: "Horizon BGP"

    assigns =
      assigns
      |> assign(:bgp, bgp)
      |> assign(:eyebrow, eyebrow)

    ~H"""
    <div
      id="horizon-bgp-summary"
      class="overflow-hidden rounded-sr-surface border border-sky-500/25 bg-sky-500/5 shadow-sr-surface"
    >
      <div class="flex items-start justify-between gap-4 border-b border-sky-500/15 px-4 py-3 sm:px-5">
        <div class="min-w-0">
          <span class="font-sans text-xs font-medium uppercase tracking-wide text-sky-600 dark:text-sky-400 block mb-1">
            {@eyebrow}
          </span>
          <h2 class="text-base font-semibold leading-tight text-sr-ink sm:text-lg">
            {@bgp.prefix || Map.get(@event, "message") || "Horizon BGP event"}
          </h2>
        </div>
        <div class="flex shrink-0 items-center gap-2">
          <ServiceRadarWebNGWeb.SRQLComponents.pathsense_band_badge
            :if={not Presentation.blank?(@bgp.pathsense_band)}
            value={@bgp.pathsense_band}
          />
          <Presentation.severity_badge value={Map.get(@event, "severity")} />
        </div>
      </div>

      <div class="grid grid-cols-1 gap-4 p-4 sm:grid-cols-2 sm:p-5">
        <Anomaly.finding_fact label="PathSense Band" value={@bgp.pathsense_band} />
        <Anomaly.finding_fact label="PathSense Score" value={@bgp.pathsense_score} mono />
        <Anomaly.finding_fact label="Model Date" value={@bgp.pathsense_model_date} mono />
        <Anomaly.finding_fact label="Prefix" value={@bgp.prefix} mono />
        <Anomaly.finding_fact label="Origin ASN" value={@bgp.origin_asn} mono />
        <Anomaly.finding_fact label="RPKI Status" value={@bgp.rpki_status} />
        <Anomaly.finding_fact label="Leak Inference" value={@bgp.leak_inference} />
        <Anomaly.finding_fact
          :if={not Presentation.blank?(@bgp.as_path)}
          label="AS Path"
          value={@bgp.as_path}
          mono
        />
        <Anomaly.finding_fact
          :if={not Presentation.blank?(@bgp.watchlist_id)}
          label="Watchlist"
          value={@bgp.watchlist_id}
          mono
        />
        <Anomaly.finding_fact
          :if={not Presentation.blank?(@bgp.client_label)}
          label="Client Label"
          value={@bgp.client_label}
        />
      </div>
    </div>
    """
  end

  @doc false
  def horizon_bgp_event?(event) when is_map(event) do
    Payload.map_value(event, "log_name") in ["horizon.bgp_anomaly", "horizon.bgp_watchlist"]
  end

  def horizon_bgp_event?(_), do: false

  @doc false
  def horizon_bgp_facts(event) when is_map(event) do
    unmapped = decode_json_map(Payload.map_value(event, "unmapped"))
    raw = decode_json_map(Payload.map_value(event, "raw_data"))
    maps = [unmapped, raw]

    {prefix_keys, origin_asn_keys, as_path_keys} =
      horizon_bgp_route_keys(Payload.map_value(event, "log_name"))

    pathsense_band = first_bgp_string(maps, ["pathsense_band"])

    pathsense_score =
      ServiceRadarWebNGWeb.SRQLComponents.format_pathsense_score(first_bgp_value(maps, ["pathsense_score"]))

    pathsense_model_date = first_bgp_string(maps, ["pathsense_model_date"])

    %{
      prefix: first_bgp_string(maps, prefix_keys),
      origin_asn: format_bgp_asn(first_bgp_value(maps, origin_asn_keys)),
      as_path: format_bgp_as_path(first_bgp_value(maps, as_path_keys)),
      rpki_status: first_bgp_string(maps, ["rpki_status"]),
      leak_inference: first_bgp_string(maps, ["caida_leak_inference"]),
      watchlist_id: first_bgp_string(maps, ["watchlist_id"]),
      client_label: first_bgp_string(maps, ["label", "client_label"]),
      pathsense_band: pathsense_band,
      pathsense_score: pathsense_score,
      pathsense_model_date: pathsense_model_date,
      has_pathsense?:
        not Presentation.blank?(pathsense_band) or not Presentation.blank?(pathsense_score) or
          not Presentation.blank?(pathsense_model_date)
    }
  end

  defp horizon_bgp_route_keys("horizon.bgp_watchlist") do
    {["observed_prefix"], ["observed_origin_asn"], ["observed_as_path"]}
  end

  defp horizon_bgp_route_keys(_log_name) do
    {["covering_prefix", "prefix"], ["origin_asn"], ["as_path"]}
  end

  defp decode_json_map(%{} = map), do: map

  defp decode_json_map(raw) when is_binary(raw) do
    case Jason.decode(String.trim(raw)) do
      {:ok, %{} = decoded} -> decoded
      _ -> %{}
    end
  end

  defp decode_json_map(_), do: %{}

  defp first_bgp_value(maps, keys) do
    Enum.find_value(maps, fn payload ->
      Enum.find_value(keys, fn key ->
        val = Payload.map_value(payload, key)
        if blank_bgp_value?(val), do: nil, else: val
      end)
    end)
  end

  defp blank_bgp_value?(val) when is_binary(val), do: String.trim(val) == ""
  defp blank_bgp_value?(val), do: val in [nil, []]

  defp first_bgp_string(maps, keys) do
    case first_bgp_value(maps, keys) do
      val when is_binary(val) ->
        trimmed = String.trim(val)
        if trimmed == "", do: nil, else: trimmed

      val when is_number(val) ->
        to_string(val)

      _ ->
        nil
    end
  end

  defp format_bgp_asn(val) when is_integer(val), do: "AS#{val}"

  defp format_bgp_asn(val) when is_binary(val) do
    trimmed = String.trim(val)

    cond do
      trimmed == "" -> nil
      String.starts_with?(String.upcase(trimmed), "AS") -> String.upcase(trimmed)
      true -> "AS#{trimmed}"
    end
  end

  defp format_bgp_asn(_), do: nil

  defp format_bgp_as_path(path) when is_list(path) and path != [] do
    case Enum.flat_map(path, &format_bgp_as_hop/1) do
      [] -> nil
      hops -> Enum.join(hops, " → ")
    end
  end

  defp format_bgp_as_path(_), do: nil

  defp format_bgp_as_hop(hop) when is_integer(hop), do: [Integer.to_string(hop)]

  defp format_bgp_as_hop(hop) when is_binary(hop) do
    trimmed = String.trim(hop)
    if trimmed == "", do: [], else: [trimmed]
  end

  defp format_bgp_as_hop(%{} = hop) do
    case first_bgp_value([hop], ["asn", "as"]) do
      asn when is_integer(asn) -> [Integer.to_string(asn)]
      asn when is_binary(asn) -> format_bgp_as_hop(asn)
      _ -> []
    end
  end

  defp format_bgp_as_hop(_), do: []
end

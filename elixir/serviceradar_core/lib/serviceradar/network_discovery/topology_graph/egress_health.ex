defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.EgressHealth do
  @moduledoc """
  Pure egress edge health computation for Atlas.

  Combines live BMP peer sessions behind an `(interface, upstream ASN)` edge
  with optional Horizon upstream ASN and egress prefix status according to
  the egress health decision table:

  | Live BMP sessions | Horizon upstream status                                | Edge health |
  | ----------------- | ------------------------------------------------------ | ----------- |
  | up                | no active outage, no adverse prefix state              | healthy     |
  | up                | active outage, RTBH on prefix, or RPKI-invalid prefix  | degraded    |
  | partial           | any                                                    | degraded    |
  | down              | any                                                    | down        |
  | none              | active outage                                          | degraded    |
  | none              | no active outage                                       | unknown     |
  """

  @active_outage_states MapSet.new([
                          "confirmed_outage",
                          "active",
                          "outage",
                          "critical",
                          "down",
                          "major",
                          "degraded",
                          "warning",
                          "partial"
                        ])

  @type health :: String.t()
  @type bmp_state :: String.t()

  @type result :: %{
          health: health(),
          bmp_state: bmp_state(),
          has_bmp_session_data: boolean(),
          live_session_count: non_neg_integer(),
          total_session_count: non_neg_integer(),
          up_session_count: non_neg_integer(),
          down_session_count: non_neg_integer(),
          last_transition_at: String.t() | nil,
          health_sources: [map()]
        }

  @doc """
  Computes an egress edge's health and structured health sources from its BMP
  peer sessions and optional Horizon status.
  """
  @spec compute([map()], map() | nil) :: result()
  def compute(sessions, horizon_status \\ nil) when is_list(sessions) do
    live_sessions =
      Enum.filter(sessions, fn session ->
        norm_lower(get_field(session, :confidence)) == "live"
      end)

    up_count = Enum.count(live_sessions, &(norm_lower(get_field(&1, :state)) == "up"))
    down_count = Enum.count(live_sessions, &(norm_lower(get_field(&1, :state)) == "down"))
    live_count = up_count + down_count
    total_count = length(sessions)

    bmp_state =
      cond do
        live_count == 0 -> "none"
        down_count == 0 -> "up"
        up_count == 0 -> "down"
        true -> "partial"
      end

    horizon = parse_horizon_status(horizon_status)

    health =
      case bmp_state do
        "down" ->
          "down"

        "partial" ->
          "degraded"

        "up" ->
          if horizon.active_outage? or horizon.adverse_prefix? do
            "degraded"
          else
            "healthy"
          end

        "none" ->
          if horizon.active_outage?, do: "degraded", else: "unknown"
      end

    last_transition_at =
      case latest_transition_iso(live_sessions) do
        nil -> latest_transition_iso(sessions)
        iso -> iso
      end

    health_sources =
      build_health_sources(
        bmp_state,
        live_count,
        up_count,
        down_count,
        total_count,
        last_transition_at,
        horizon
      )

    %{
      health: health,
      bmp_state: bmp_state,
      has_bmp_session_data: live_count > 0,
      live_session_count: live_count,
      total_session_count: total_count,
      up_session_count: up_count,
      down_session_count: down_count,
      last_transition_at: last_transition_at,
      health_sources: health_sources
    }
  end

  @doc """
  Aggregates edge health strings into a summary health value for an upstream
  ASN node (`down > degraded > healthy > unknown`).
  """
  @spec aggregate_health([String.t() | nil]) :: health()
  def aggregate_health(values) when is_list(values) do
    Enum.reduce(values, "unknown", fn candidate, acc ->
      if health_rank(candidate) > health_rank(acc), do: candidate, else: acc
    end)
  end

  defp health_rank("down"), do: 3
  defp health_rank("degraded"), do: 2
  defp health_rank("healthy"), do: 1
  defp health_rank(_), do: 0

  defp parse_horizon_status(nil) do
    %{
      outage_state: nil,
      active_outage?: false,
      rtbh_active?: false,
      rpki_invalid?: false,
      adverse_prefix?: false,
      adverse_prefixes: []
    }
  end

  defp parse_horizon_status(status) when is_map(status) do
    outage_state = norm_lower(get_field(status, :outage_state))

    active_outage? =
      is_binary(outage_state) and MapSet.member?(@active_outage_states, outage_state)

    top_rtbh? = get_field(status, :rtbh_active) == true
    top_rpki_invalid? = norm_lower(get_field(status, :rpki_state)) == "invalid"

    prefixes = status |> get_field(:prefixes) |> List.wrap()

    {pfx_rtbh?, pfx_rpki_invalid?, adverse_prefixes} =
      Enum.reduce(prefixes, {false, false, []}, fn pfx, {rtbh_acc, rpki_acc, ids} ->
        if is_map(pfx) do
          p_rtbh? = get_field(pfx, :rtbh_active) == true
          p_rpki_invalid? = norm_lower(get_field(pfx, :rpki_state)) == "invalid"

          next_ids =
            if p_rtbh? or p_rpki_invalid? do
              case non_blank(get_field(pfx, :cidr) || get_field(pfx, :id)) do
                nil -> ids
                id -> [id | ids]
              end
            else
              ids
            end

          {rtbh_acc or p_rtbh?, rpki_acc or p_rpki_invalid?, next_ids}
        else
          {rtbh_acc, rpki_acc, ids}
        end
      end)

    rtbh_active? = top_rtbh? or pfx_rtbh?
    rpki_invalid? = top_rpki_invalid? or pfx_rpki_invalid?

    %{
      outage_state: outage_state,
      active_outage?: active_outage?,
      rtbh_active?: rtbh_active?,
      rpki_invalid?: rpki_invalid?,
      adverse_prefix?: rtbh_active? or rpki_invalid?,
      adverse_prefixes: adverse_prefixes |> Enum.uniq() |> Enum.sort()
    }
  end

  defp parse_horizon_status(_), do: parse_horizon_status(nil)

  defp build_health_sources(
         bmp_state,
         live_count,
         up_count,
         down_count,
         total_count,
         last_transition_at,
         horizon
       ) do
    sources = []

    sources =
      if total_count > 0 do
        [
          %{
            kind: "bmp",
            state: if(live_count > 0, do: bmp_state, else: "unknown"),
            live_count: live_count,
            up_count: up_count,
            down_count: down_count,
            total_count: total_count,
            last_transition_at: last_transition_at
          }
          | sources
        ]
      else
        sources
      end

    sources =
      if horizon.active_outage? do
        [%{kind: "horizon_outage", state: horizon.outage_state} | sources]
      else
        sources
      end

    sources =
      if horizon.adverse_prefix? do
        [
          %{
            kind: "horizon_prefix",
            rtbh_active: horizon.rtbh_active?,
            rpki_invalid: horizon.rpki_invalid?,
            prefixes: horizon.adverse_prefixes
          }
          | sources
        ]
      else
        sources
      end

    Enum.reverse(sources)
  end

  defp latest_transition_iso(sessions) do
    sessions
    |> Enum.flat_map(fn session ->
      case parse_datetime(get_field(session, :last_transition_at)) do
        {:ok, dt} -> [dt]
        :error -> []
      end
    end)
    |> Enum.max(DateTime, fn -> nil end)
    |> case do
      nil -> nil
      %DateTime{} = dt -> DateTime.to_iso8601(dt)
    end
  end

  defp parse_datetime(%DateTime{} = dt), do: {:ok, dt}

  defp parse_datetime(raw) when is_binary(raw) do
    case DateTime.from_iso8601(String.trim(raw)) do
      {:ok, dt, _offset} -> {:ok, dt}
      _ -> :error
    end
  end

  defp parse_datetime(_), do: :error

  defp get_field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp get_field(_, _), do: nil

  defp non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_), do: nil

  defp norm_lower(val) when is_binary(val) do
    case non_blank(val) do
      nil -> nil
      str -> String.downcase(str)
    end
  end

  defp norm_lower(val) when is_atom(val) and not is_nil(val) do
    val |> Atom.to_string() |> String.downcase()
  end

  defp norm_lower(_), do: nil
end

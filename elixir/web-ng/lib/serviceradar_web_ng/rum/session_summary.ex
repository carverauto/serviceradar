defmodule ServiceRadarWebNG.Rum.SessionSummary do
  @moduledoc """
  Fixed server-side RUM session summary builder for the scoped
  `POST /api/v1/rum/session-summary` endpoint.

  Executes a fixed `in:rum` query constrained to a single bound `WebProperty`
  and the last 24 hours, deduplicates beacons per page view, caps output to 50
  page views, and constructs an allowlisted privacy-safe summary with no IP,
  geo, ASN, user agent, full URL/query string, trace ID, or timing fields.

  A page view is a distinct navigation. Beacons carry the navigation start as
  `observed_at`, so every navigation beacon with the same start belongs to one
  view, while a reload of the same path starts another. Supplementary beacons
  (XHR, interaction, error, unload) never open a view of their own.

  Unknown and malformed session IDs execute the same fixed query path (using an
  impossible nil-UUID sentinel for malformed input so untrusted strings never
  reach the query parser) and return the identical empty summary payload.
  """

  alias ServiceRadar.Inventory.WebProperty

  require Logger

  @max_pages 50
  @beacon_page_size 250
  @max_beacon_pages 40
  @max_dwell_seconds 1_800
  @max_path_length 512
  @sentinel_session_id "00000000-0000-0000-0000-000000000000-0"
  @navigation_initiators ~w(document spa_hard spa bfcache)
  @device_types ~w(desktop mobile tablet tv console bot)

  # Boomerang rt.si format: UUID + "-" + base36(round(session.start / 1000))
  @session_id_regex ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}-[0-9a-zA-Z]{1,16}\z/

  @doc """
  Validates the Boomerang `rt.si` session ID format (`UUID-base36`). The
  nil-UUID sentinel is reserved for malformed input and is never valid.
  """
  @spec valid_session_id?(term()) :: boolean()
  def valid_session_id?(@sentinel_session_id), do: false

  def valid_session_id?(value) when is_binary(value) do
    Regex.match?(@session_id_regex, value)
  end

  def valid_session_id?(_), do: false

  @doc "Returns the canonical empty session summary payload."
  @spec empty_summary() :: map()
  def empty_summary do
    %{
      "session_started_at" => nil,
      "page_count" => 0,
      "device_type" => nil,
      "entry_referrer_origin" => nil,
      "pages" => []
    }
  end

  @doc """
  Fetches and summarizes the last-24h RUM journey for a bound web property and
  visitor `session_id`.

  Never logs `session_id`.
  """
  @spec fetch(WebProperty.t() | %{id: Ecto.UUID.t()}, term(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def fetch(%{id: raw_web_property_id}, raw_session_id, opts \\ []) do
    with {:ok, web_property_id} <- cast_uuid(raw_web_property_id) do
      valid? = valid_session_id?(raw_session_id)
      query_session_id = if valid?, do: raw_session_id, else: @sentinel_session_id
      query = fixed_query(web_property_id, query_session_id)

      request = %{
        "query" => query,
        "limit" => @beacon_page_size,
        "scope" => internal_rum_scope()
      }

      case collect_beacons(srql_module(opts), request, [], @max_beacon_pages) do
        {:ok, beacons} ->
          {:ok, if(valid?, do: build_summary(beacons), else: empty_summary())}

        {:error, reason} ->
          Logger.warning("RUM session summary query failed web_property_id=#{web_property_id} reason=#{inspect(reason)}")

          {:error, reason}
      end
    end
  end

  @doc """
  Reduces raw RUM beacon rows into the privacy-safe allowlisted session summary.
  """
  @spec summarize([map()]) :: map()
  def summarize(rows) when is_list(rows) do
    rows |> normalize_rows() |> build_summary()
  end

  def summarize(_), do: empty_summary()

  @doc """
  Reduces a referrer URL to its `scheme://host[:port]` origin for `http` and
  `https` URLs, stripping paths, query strings, fragments, and userinfo.
  """
  @spec referrer_origin(term()) :: String.t() | nil
  def referrer_origin(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed == "" do
      nil
    else
      case URI.parse(trimmed) do
        %URI{scheme: scheme, host: host, port: port}
        when is_binary(scheme) and is_binary(host) and host != "" ->
          format_origin(String.downcase(scheme), String.downcase(host), port)

        _ ->
          nil
      end
    end
  end

  def referrer_origin(_), do: nil

  defp format_origin("http", host, port) when port in [nil, 80], do: "http://#{host}"
  defp format_origin("https", host, port) when port in [nil, 443], do: "https://#{host}"

  defp format_origin(scheme, host, port)
       when scheme in ["http", "https"] and is_integer(port) and port > 0 and port <= 65_535 do
    "#{scheme}://#{host}:#{port}"
  end

  defp format_origin(_, _, _), do: nil

  defp collect_beacons(srql, request, collected, pages_left) do
    case srql.query_request(request) do
      {:ok, %{"results" => rows} = response} when is_list(rows) ->
        beacons = collected ++ normalize_rows(rows)
        next_cursor = get_in(response, ["pagination", "next_cursor"])

        if is_nil(next_cursor) or pages_left == 1 or length(page_views(beacons)) >= @max_pages do
          {:ok, beacons}
        else
          collect_beacons(srql, Map.put(request, "cursor", next_cursor), beacons, pages_left - 1)
        end

      {:ok, _other} ->
        {:ok, collected}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_summary(beacons) do
    case beacons |> page_views() |> Enum.take(@max_pages) do
      [] ->
        empty_summary()

      [entry | _] = views ->
        %{
          "session_started_at" => format_timestamp(entry.first_seen_at),
          "page_count" => length(views),
          "device_type" => first_device_type(beacons),
          "entry_referrer_origin" => entry_referrer_origin(entry),
          "pages" => build_pages(views)
        }
    end
  end

  defp fixed_query(web_property_id, session_id) do
    "in:rum web_property_id:#{web_property_id} session_id:#{session_id} time:last_24h sort:observed_at:asc"
  end

  # Internal server-side execution scope used strictly for the hardcoded
  # per-property `in:rum` query after `RumSessionSummaryAuth` has verified the
  # bound OAuth client. Never exposed to the caller or user RBAC.
  defp internal_rum_scope do
    %{permissions: MapSet.new(["observability.metrics.view"])}
  end

  defp srql_module(opts) do
    Keyword.get_lazy(opts, :srql_module, fn ->
      Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
    end)
  end

  defp normalize_rows(rows) do
    rows
    |> Enum.map(&normalize_row/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_row(row) when is_map(row) do
    with {:ok, observed_at} <- parse_observed_at(fetch_field(row, "observed_at", :observed_at)),
         path when is_binary(path) <- sanitize_path(fetch_field(row, "path", :path)) do
      %{
        observed_at: observed_at,
        path: path,
        initiator: normalize_initiator(fetch_field(row, "initiator", :initiator)),
        device_type: sanitize_device_type(fetch_field(row, "device_type", :device_type)),
        referrer: fetch_field(row, "referrer", :referrer)
      }
    else
      _ -> nil
    end
  end

  defp normalize_row(_), do: nil

  defp normalize_initiator(value) when value in [nil, ""], do: "document"
  defp normalize_initiator(value), do: value

  defp page_views(beacons) do
    beacons
    |> Enum.sort_by(&{DateTime.to_unix(&1.observed_at, :microsecond), &1.initiator != "spa_hard", &1.path})
    |> Enum.reduce([], fn beacon, views ->
      navigation? = beacon.initiator in @navigation_initiators

      case views do
        [current | rest] ->
          cond do
            same_view?(current, beacon, navigation?) ->
              [%{current | referrers: [beacon.referrer | current.referrers]} | rest]

            navigation? ->
              [new_view(beacon) | views]

            true ->
              views
          end

        [] ->
          if navigation?, do: [new_view(beacon)], else: []
      end
    end)
    |> Enum.reverse()
  end

  defp same_view?(view, beacon, true), do: DateTime.compare(view.first_seen_at, beacon.observed_at) == :eq
  defp same_view?(view, beacon, false), do: view.path == beacon.path

  defp new_view(beacon) do
    %{path: beacon.path, first_seen_at: beacon.observed_at, referrers: [beacon.referrer]}
  end

  defp build_pages(views) do
    views
    |> Enum.with_index()
    |> Enum.map(fn {view, idx} ->
      dwell_seconds =
        case Enum.at(views, idx + 1) do
          nil ->
            nil

          next_view ->
            next_view.first_seen_at
            |> DateTime.diff(view.first_seen_at, :second)
            |> max(0)
            |> min(@max_dwell_seconds)
        end

      %{
        "path" => view.path,
        "first_seen_at" => format_timestamp(view.first_seen_at),
        "dwell_seconds" => dwell_seconds
      }
    end)
  end

  defp entry_referrer_origin(view) do
    view.referrers
    |> Enum.reverse()
    |> Enum.find_value(&referrer_origin/1)
  end

  defp first_device_type(beacons) do
    beacons
    |> Enum.sort_by(& &1.observed_at, DateTime)
    |> Enum.find_value(& &1.device_type)
  end

  defp format_timestamp(%DateTime{} = value) do
    DateTime.to_iso8601(DateTime.truncate(value, :second))
  end

  defp sanitize_path(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed == "" do
      nil
    else
      raw_path =
        if String.contains?(trimmed, "://") do
          case URI.parse(trimmed) do
            %URI{path: path} when is_binary(path) and path != "" -> path
            %URI{} -> "/"
          end
        else
          trimmed
        end

      cleaned =
        raw_path
        |> String.split(~r/[?#]/, parts: 2)
        |> List.first()
        |> to_string()
        |> String.trim()

      cond do
        cleaned == "" -> nil
        String.starts_with?(cleaned, "/") -> String.slice(cleaned, 0, @max_path_length)
        true -> String.slice("/" <> cleaned, 0, @max_path_length)
      end
    end
  end

  defp sanitize_path(_), do: nil

  defp sanitize_device_type(value) when is_binary(value) do
    device_type = value |> String.trim() |> String.downcase()
    if device_type in @device_types, do: device_type
  end

  defp sanitize_device_type(_), do: nil

  defp parse_observed_at(%DateTime{} = dt), do: {:ok, dt}
  defp parse_observed_at(%NaiveDateTime{} = ndt), do: DateTime.from_naive(ndt, "Etc/UTC")

  defp parse_observed_at(value) when is_binary(value) do
    trimmed = String.trim(value)

    case DateTime.from_iso8601(trimmed) do
      {:ok, dt, _offset} ->
        {:ok, dt}

      {:error, _} ->
        with {:ok, ndt} <- NaiveDateTime.from_iso8601(trimmed) do
          DateTime.from_naive(ndt, "Etc/UTC")
        end
    end
  end

  defp parse_observed_at(_), do: :error

  defp fetch_field(map, string_key, atom_key) do
    case Map.fetch(map, string_key) do
      {:ok, val} -> val
      :error -> Map.get(map, atom_key)
    end
  end

  defp cast_uuid(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_web_property_id}
    end
  end

  defp cast_uuid(_), do: {:error, :invalid_web_property_id}
end

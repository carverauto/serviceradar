defmodule ServiceRadarWebNG.Rum.SessionSummary do
  @moduledoc """
  Fixed server-side RUM session summary builder for the scoped
  `POST /api/v1/rum/session-summary` endpoint.

  Executes a fixed `in:rum` query constrained to a single bound `WebProperty`
  and the last 24 hours, deduplicates beacons per page view, caps output to 50
  page views, and constructs an allowlisted privacy-safe summary with no IP,
  geo, ASN, user agent, full URL/query string, trace ID, or timing fields.

  Unknown and malformed session IDs execute the same fixed query path (using an
  impossible nil-UUID sentinel for malformed input so untrusted strings never
  reach the query parser) and return the identical empty summary payload.
  """

  alias ServiceRadar.Inventory.WebProperty

  require Logger

  @max_pages 50
  @max_beacon_rows 250
  @max_dwell_seconds 1_800
  @max_path_length 512
  @sentinel_session_id "00000000-0000-0000-0000-000000000000-0"

  # Boomerang rt.si format: UUID + "-" + base36(round(session.start / 1000))
  @session_id_regex ~r/^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}-[0-9a-zA-Z]{1,16}$/

  @doc "Maximum number of distinct page views returned in a session summary."
  @spec max_pages() :: pos_integer()
  def max_pages, do: @max_pages

  @doc "Maximum estimated dwell time in seconds for any single page view."
  @spec max_dwell_seconds() :: pos_integer()
  def max_dwell_seconds, do: @max_dwell_seconds

  @doc "Validates the Boomerang `rt.si` session ID format (`UUID-base36`)."
  @spec valid_session_id?(term()) :: boolean()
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
        "limit" => @max_beacon_rows,
        "scope" => internal_rum_scope()
      }

      case srql_module(opts).query_request(request) do
        {:ok, %{"results" => rows}} when is_list(rows) ->
          if valid? do
            {:ok, summarize(rows)}
          else
            {:ok, empty_summary()}
          end

        {:ok, _other} ->
          {:ok, empty_summary()}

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
    normalized =
      rows
      |> Enum.map(&normalize_row/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.sort_by(fn row ->
        {DateTime.to_unix(row.observed_at, :microsecond), row.path}
      end)

    case normalized do
      [] ->
        empty_summary()

      sorted ->
        device_type = first_non_empty_device_type(sorted)
        collapsed = collapse_beacons(sorted)
        entry_referrer_origin = extract_entry_referrer_origin(collapsed)
        capped = Enum.take(collapsed, @max_pages)
        pages = build_pages(capped)
        session_started_at = capped |> List.first() |> then(&DateTime.to_iso8601(&1.first_seen_at))

        %{
          "session_started_at" => session_started_at,
          "page_count" => length(pages),
          "device_type" => device_type,
          "entry_referrer_origin" => entry_referrer_origin,
          "pages" => pages
        }
    end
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

  defp normalize_row(row) when is_map(row) do
    with {:ok, observed_at} <- parse_observed_at(fetch_field(row, "observed_at", :observed_at)),
         path when is_binary(path) <- sanitize_path(fetch_field(row, "path", :path)) do
      %{
        observed_at: observed_at,
        path: path,
        device_type: sanitize_device_type(fetch_field(row, "device_type", :device_type)),
        referrer: fetch_field(row, "referrer", :referrer)
      }
    else
      _ -> nil
    end
  end

  defp normalize_row(_), do: nil

  defp collapse_beacons(sorted_rows) do
    sorted_rows
    |> Enum.reduce([], fn row, acc ->
      case acc do
        [%{path: same_path} = current | rest] when same_path == row.path ->
          updated = %{current | referrers: [row.referrer | current.referrers]}
          [updated | rest]

        _ ->
          [
            %{
              path: row.path,
              first_seen_at: row.observed_at,
              referrers: [row.referrer]
            }
            | acc
          ]
      end
    end)
    |> Enum.reverse()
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
        "first_seen_at" => DateTime.to_iso8601(view.first_seen_at),
        "dwell_seconds" => dwell_seconds
      }
    end)
  end

  defp extract_entry_referrer_origin([first_view | _]) do
    first_view.referrers
    |> Enum.reverse()
    |> Enum.find_value(&referrer_origin/1)
  end

  defp extract_entry_referrer_origin([]), do: nil

  defp first_non_empty_device_type(rows) do
    Enum.find_value(rows, & &1.device_type)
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
    case String.trim(value) do
      "" -> nil
      trimmed -> String.slice(trimmed, 0, 64)
    end
  end

  defp sanitize_device_type(_), do: nil

  defp parse_observed_at(%DateTime{} = dt), do: {:ok, DateTime.truncate(dt, :second)}

  defp parse_observed_at(%NaiveDateTime{} = ndt) do
    with {:ok, dt} <- DateTime.from_naive(ndt, "Etc/UTC") do
      {:ok, DateTime.truncate(dt, :second)}
    end
  end

  defp parse_observed_at(value) when is_binary(value) do
    trimmed = String.trim(value)

    case DateTime.from_iso8601(trimmed) do
      {:ok, dt, _offset} ->
        {:ok, DateTime.truncate(dt, :second)}

      {:error, _} ->
        case NaiveDateTime.from_iso8601(trimmed) do
          {:ok, ndt} ->
            with {:ok, dt} <- DateTime.from_naive(ndt, "Etc/UTC") do
              {:ok, DateTime.truncate(dt, :second)}
            end

          {:error, _} ->
            :error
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

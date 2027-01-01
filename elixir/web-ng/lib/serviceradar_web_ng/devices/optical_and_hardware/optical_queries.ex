defmodule ServiceRadarWebNG.Devices.OpticalAndHardware.OpticalQueries do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Inventory.Transceiver
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Devices.OpticalAndHardware.Support

  def list_transceivers(scope, params \\ %{}, opts \\ []) do
    triage_args = build_triage_args(params)
    srql_module = Keyword.get(opts, :srql_module, Support.default_srql_module())
    include_sparklines? = Keyword.get(opts, :include_sparklines, true)

    with {:ok, scope} <- Support.authorize_view(scope),
         {:ok, summary} <- query_fleet_summary(),
         {:ok, rows} <-
           Transceiver
           |> Ash.Query.for_read(:triage, triage_args, scope: scope)
           |> Support.read_list(scope) do
      sparklines =
        if include_sparklines? and rows != [] do
          load_rx_sparklines_24h(srql_module, scope, rows)
        else
          %{}
        end

      items =
        Enum.map(rows, fn row ->
          points = Map.get(sparklines, {row.device_uid, row.if_name}, [])
          Support.serialize_transceiver(row, points)
        end)

      grouped = %{
        alert: Enum.filter(items, &(&1.health == "alert")),
        warning: Enum.filter(items, &(&1.health == "warning")),
        no_readings: Enum.filter(items, &(&1.health == "no_readings")),
        ok: Enum.filter(items, &(&1.health == "ok"))
      }

      {:ok, %{summary: summary, items: items, grouped: grouped}}
    end
  end

  def get_transceiver(scope, id, opts \\ []) when is_binary(id) do
    srql_module = Keyword.get(opts, :srql_module, Support.default_srql_module())
    history_days = opts |> Keyword.get(:history_days, 90) |> Support.parse_days(90)

    with {:ok, scope} <- Support.authorize_view(scope),
         {:ok, %Transceiver{} = row} <- Ash.get(Transceiver, id, scope: scope) do
      history =
        case transceiver_history(scope, row.device_uid, row.if_name,
               transceiver: row,
               days: history_days,
               srql_module: srql_module
             ) do
          {:ok, data} -> data
          {:error, _} -> %{days: history_days, points: [], series: []}
        end

      {:ok,
       row
       |> Support.serialize_transceiver([])
       |> Map.put(:history, history)}
    end
  end

  def device_optical_health(scope, device_uid, params \\ %{}, opts \\ []) when is_binary(device_uid) do
    srql_module = Keyword.get(opts, :srql_module, Support.default_srql_module())
    history_days = Support.parse_days(params["history_days"] || params[:history_days] || 90, 90)
    include_history? = Support.parse_bool_param(params["include_history"], true)

    with {:ok, scope} <- Support.authorize_view(scope),
         {:ok, rows} <-
           Transceiver
           |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
           |> Support.read_list(scope) do
      filtered = filter_device_transceivers(rows, params)

      sparklines =
        if include_history? and filtered != [] do
          load_rx_sparklines_24h(srql_module, scope, filtered)
        else
          %{}
        end

      history_by_if =
        if include_history? and filtered != [] do
          load_device_rx_history(srql_module, scope, filtered, history_days)
        else
          %{}
        end

      items =
        Enum.map(filtered, fn row ->
          pts_24h = Map.get(sparklines, {row.device_uid, row.if_name}, [])
          hist = Map.get(history_by_if, row.if_name, [])

          row
          |> Support.serialize_transceiver(pts_24h)
          |> Map.put(:rx_history, hist)
          |> Map.put(:rx_history_points, Enum.map(hist, & &1.value))
        end)

      {:ok,
       %{
         device_uid: device_uid,
         history_days: history_days,
         summary: summarize_transceivers(rows),
         items: items
       }}
    end
  end

  def transceivers_by_interface(scope, device_uid) when is_binary(device_uid) do
    with {:ok, scope} <- Support.authorize_view(scope),
         {:ok, rows} <-
           Transceiver
           |> Ash.Query.for_read(:by_device, %{device_uid: device_uid}, scope: scope)
           |> Support.read_list(scope) do
      serialized =
        rows
        |> Enum.map(&Support.serialize_transceiver_string_keys/1)
        |> Enum.sort_by(&(&1["last_observed_at"] || ""), :asc)

      by_name = Map.new(serialized, fn t -> {t["if_name"], t} end)

      by_index =
        serialized
        |> Enum.filter(&is_integer(&1["if_index"]))
        |> Map.new(fn t -> {t["if_index"], t} end)

      %{by_name: by_name, by_index: by_index}
    else
      _ -> %{by_name: %{}, by_index: %{}}
    end
  end

  def transceivers_by_interface(_scope, _device_uid), do: %{by_name: %{}, by_index: %{}}

  def transceiver_history(scope, device_uid, if_name, opts \\ []) when is_binary(device_uid) and is_binary(if_name) do
    with {:ok, scope} <- Support.authorize_view(scope) do
      days = opts |> Keyword.get(:days, 90) |> Support.parse_days(90)
      srql_module = Keyword.get(opts, :srql_module, Support.default_srql_module())
      as_of = Keyword.get_lazy(opts, :as_of, &DateTime.utc_now/0)
      start_dt = DateTime.shift(as_of, second: -(days * 86_400))

      row = Keyword.get(opts, :transceiver, %{device_uid: device_uid, if_name: if_name})
      window = "time:[#{Support.iso8601(start_dt)},#{Support.iso8601(as_of)}] bucket:1d"
      page_limit = min(Support.optical_history_page_size(), days + 2)

      with {:ok, by_if} <- fetch_optical_series(srql_module, scope, [row], window, page_limit) do
        series = Map.get(by_if, {device_uid, if_name}, [])

        {:ok,
         %{
           device_uid: device_uid,
           if_name: if_name,
           days: days,
           series: series,
           points: Enum.map(series, & &1.value)
         }}
      end
    end
  end

  def filter_transceivers(rows, params) when is_list(rows) and is_map(params) do
    health = Support.blank_to_nil(params["health"] || params[:health])
    device_uid = Support.blank_to_nil(params["device_uid"] || params[:device_uid])
    vendor = Support.blank_to_nil(params["vendor"] || params[:vendor])
    part = Support.blank_to_nil(params["part_number"] || params[:part_number])
    serial = Support.blank_to_nil(params["serial_number"] || params[:serial_number])
    form_factor = Support.blank_to_nil(params["form_factor"] || params[:form_factor])
    margin_flag = Support.blank_to_nil(params["margin_flag"] || params[:margin_flag])

    Enum.filter(rows, fn row ->
      Support.matches_exact?(Support.field(row, :health), health) and
        Support.matches_contains?(Support.field(row, :device_uid), device_uid) and
        Support.matches_contains?(Support.field(row, :vendor), vendor) and
        Support.matches_contains?(Support.field(row, :part_number), part) and
        Support.matches_contains?(Support.field(row, :serial_number), serial) and
        Support.matches_contains?(Support.field(row, :form_factor), form_factor) and
        Support.matches_margin_flag?(row, margin_flag)
    end)
  end

  def summarize_transceivers(rows) when is_list(rows) do
    %{
      total: length(rows),
      alert: Enum.count(rows, &(Support.field(&1, :health) == "alert")),
      warning: Enum.count(rows, &(Support.field(&1, :health) == "warning")),
      no_readings: Enum.count(rows, &(Support.field(&1, :health) == "no_readings")),
      ok: Enum.count(rows, &(Support.field(&1, :health) == "ok")),
      rx_low_margin: Enum.count(rows, &(Support.field(&1, :rx_low_margin) == true)),
      rx_high_margin: Enum.count(rows, &(Support.field(&1, :rx_high_margin) == true)),
      tx_low_margin: Enum.count(rows, &(Support.field(&1, :tx_low_margin) == true)),
      tx_high_margin: Enum.count(rows, &(Support.field(&1, :tx_high_margin) == true))
    }
  end

  defp query_fleet_summary do
    query =
      from(t in Transceiver,
        select: %{
          total: count(t.id),
          alert: filter(count(t.id), t.health == "alert"),
          warning: filter(count(t.id), t.health == "warning"),
          no_readings: filter(count(t.id), t.health == "no_readings"),
          ok: filter(count(t.id), t.health == "ok"),
          rx_low_margin: filter(count(t.id), t.rx_low_margin == true),
          rx_high_margin: filter(count(t.id), t.rx_high_margin == true),
          tx_low_margin: filter(count(t.id), t.tx_low_margin == true),
          tx_high_margin: filter(count(t.id), t.tx_high_margin == true)
        }
      )

    case Repo.one(query) do
      %{} = counts -> {:ok, counts}
      nil -> {:ok, empty_summary()}
    end
  rescue
    error -> {:error, error}
  end

  defp empty_summary do
    %{
      total: 0,
      alert: 0,
      warning: 0,
      no_readings: 0,
      ok: 0,
      rx_low_margin: 0,
      rx_high_margin: 0,
      tx_low_margin: 0,
      tx_high_margin: 0
    }
  end

  defp build_triage_args(params) when is_map(params) do
    %{
      health: Support.blank_to_nil(params["health"] || params[:health]),
      device_uid: Support.blank_to_nil(params["device_uid"] || params[:device_uid]),
      vendor: Support.blank_to_nil(params["vendor"] || params[:vendor]),
      part_number: Support.blank_to_nil(params["part_number"] || params[:part_number]),
      serial_number: Support.blank_to_nil(params["serial_number"] || params[:serial_number]),
      form_factor: Support.blank_to_nil(params["form_factor"] || params[:form_factor]),
      margin_flag: Support.blank_to_nil(params["margin_flag"] || params[:margin_flag]),
      limit: Support.parse_limit(params["limit"] || params[:limit])
    }
  end

  defp build_triage_args(_), do: %{limit: Support.default_triage_limit()}

  defp filter_device_transceivers(rows, params) when is_map(params) do
    if_name = Support.blank_to_nil(params["if_name"] || params[:if_name])

    rows
    |> filter_transceivers(Map.drop(params, ["device_uid", :device_uid]))
    |> Enum.filter(&Support.matches_contains?(Support.field(&1, :if_name), if_name))
  end

  defp filter_device_transceivers(rows, _), do: rows

  defp load_rx_sparklines_24h(srql_module, scope, rows) do
    srql_module
    |> optical_history_by_port(
      scope,
      rows,
      "time:last_24h bucket:1h",
      Support.optical_history_page_size()
    )
    |> Map.new(fn {key, points} -> {key, Enum.map(points, & &1.value)} end)
  end

  defp load_device_rx_history(srql_module, scope, rows, days) do
    srql_module
    |> optical_history_by_port(
      scope,
      rows,
      "time:last_#{days}d bucket:1d",
      Support.optical_history_page_size()
    )
    |> Map.new(fn {{_uid, if_name}, points} -> {if_name, points} end)
  end

  defp optical_history_by_port(srql_module, scope, rows, window, page_limit) do
    rows
    |> Enum.group_by(fn row -> {row.device_uid, optical_dimension(row)} end)
    |> Enum.reduce(%{}, fn {_key, ports}, acc ->
      case fetch_optical_series(srql_module, scope, ports, window, page_limit) do
        {:ok, series} -> Map.merge(acc, series)
        {:error, _} -> acc
      end
    end)
  end

  # Downsampling returns only timestamp, series and value. Group before averaging
  # so that ports on the same device never contribute to each other's readings.
  defp optical_dimension(%{source: "gnmi"}), do: "tags.component"
  defp optical_dimension(%{if_index: index}) when is_integer(index), do: "if_index"
  defp optical_dimension(_), do: "tags.component"

  defp optical_series_key(row, "if_index"), do: to_string(row.if_index)
  defp optical_series_key(row, _), do: Map.get(row, :component_name) || row.if_name

  defp fetch_optical_series(srql_module, scope, [first | _] = ports, window, page_limit) do
    dimension = optical_dimension(first)
    names = Map.new(ports, &{optical_series_key(&1, dimension), &1.if_name})

    {metric, filter} =
      case dimension do
        "if_index" ->
          {"transceiver.rx_power_dbm", "if_index:#{first.if_index}"}

        "tags.component" ->
          component = Support.escape_srql(optical_series_key(first, dimension))
          {"gnmi.transceiver.rx_power", ~s(tags.component:"#{component}")}
      end

    port_filter = if match?([_], ports), do: filter, else: ""

    query =
      ~s(in:timeseries_metrics device_id:"#{Support.escape_srql(first.device_uid)}" ) <>
        "metric_name:#{metric} #{port_filter} #{window} agg:avg series:#{dimension} sort:timestamp:asc limit:#{page_limit}"

    with {:ok, rows} <-
           Support.paginate_optical_series(
             srql_module,
             query,
             %{scope: scope},
             [],
             Support.max_optical_history_pages()
           ) do
      points =
        for row <- rows,
            name = names[to_string(row["series"])],
            value = Support.numeric_value(row["value"]),
            do: {{first.device_uid, name}, %{timestamp: row["timestamp"], value: value}}

      {:ok, Enum.group_by(points, &elem(&1, 0), &elem(&1, 1))}
    end
  end
end

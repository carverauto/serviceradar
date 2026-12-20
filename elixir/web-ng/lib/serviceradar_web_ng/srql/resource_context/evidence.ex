defmodule ServiceRadarWebNG.SRQL.ResourceContext.Evidence do
  @moduledoc """
  Page-wide reads for the resolved device at check time. Each row has its own
  exclusive lower bound. These observations establish neither cause nor impact.
  """

  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNG.SRQL.ResourceContext.Batch
  alias ServiceRadarWebNG.SRQL.ResourceContext.Reference

  @families [
    {"transitions", "device_availability_history",
     "authority_class:active_probe sort:changed_at:desc,device_uid:desc,to_state:desc"},
    {"alerts", "alerts", "sort:triggered_at:desc,id:desc"},
    {"anomaly_episodes", "anomaly_episodes", "sort:last_seen_at:desc"}
  ]
  @times %{"transitions" => "changed_at", "alerts" => "triggered_at", "anomaly_episodes" => "last_seen_at"}
  @states ~w(available unavailable unknown)
  @limit 200
  @episode_uid_bytes 512

  # DateTime truncates to microseconds. Keep the rest for comparisons and
  # pivots, including when the input carries a nonzero UTC offset.
  def timestamp(value) when is_binary(value) and byte_size(value) <= 40 do
    with [_, fraction | zone] <-
           Regex.run(~r/\A\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d((?:\.\d{1,9})?)(Z|[+-]\d\d:\d\d)?\z/, value),
         {:ok, dt, _} <- DateTime.from_iso8601(if(zone == [], do: value <> "Z", else: value)) do
      base = dt |> DateTime.truncate(:second) |> SRQL.encode_result_value() |> String.slice(0, 19)
      base <> fraction <> "Z"
    else
      _ -> nil
    end
  end

  def timestamp(_), do: nil

  defp nanos(utc) do
    {:ok, dt, _} = DateTime.from_iso8601(utc)
    trailing = if byte_size(utc) > 27, do: String.slice(utc, 26..-2//1), else: ""
    DateTime.to_unix(dt, :microsecond) * 1000 + String.to_integer(String.pad_trailing(trailing, 3, "0"))
  end

  def attach(contexts, rows, page) do
    through = SRQL.encode_result_value(page.checked)
    floor = SRQL.encode_result_value(DateTime.shift(page.checked, hour: -1))
    windows = Enum.map(contexts, &window(&1, floor, through))
    targets = for %{uid: uid} <- windows, uniq: true, do: uid
    start = windows |> Enum.filter(&is_map/1) |> Enum.min_by(& &1.lower, fn -> nil end)

    Enum.reduce(@families, contexts, fn {key, entity, options}, acc ->
      if EntityAccess.authorize("in:#{entity}", page.scope) == :ok do
        result = fetch(key, entity, options, targets, start, page)

        merge_family(acc, windows, rows, page.entity, key, result)
      else
        acc
      end
    end)
  end

  defp merge_family(contexts, windows, rows, source, key, result) do
    Enum.zip_with([contexts, windows, rows], fn
      [context, nil, _] ->
        context

      [context, window, row] ->
        event = if source == "events", do: Reference.uuid(row["id"])
        family = summarize(window, result, event)
        Map.update(context, "evidence", %{key => family}, &Map.put(&1, key, family))
    end)
  end

  defp window(%{"subject" => %{"uid" => uid}, "source_at" => source}, floor, through) do
    cond do
      is_nil(source) ->
        :missing_time

      nanos(source) > nanos(through) ->
        :future_time

      true ->
        clipped = nanos(source) < nanos(floor)
        from = if clipped, do: floor, else: source

        %{
          uid: uid,
          lower: nanos(from),
          upper: nanos(through),
          clipped: clipped,
          bounds: %{"from_exclusive" => from, "through" => through}
        }
    end
  end

  defp window(_, _, _), do: nil

  defp fetch(_, _, _, [], _, _), do: nil

  defp fetch(key, entity, options, targets, start, page) do
    # Round down for the inclusive database predicate. Compare at source precision below.
    lower = start.lower |> Integer.floor_div(1000) |> DateTime.from_unix!(:microsecond) |> SRQL.encode_result_value()

    statement =
      "in:#{entity} device_uid:(#{Enum.join(targets, ",")}) time:[#{lower},#{start.bounds["through"]}] #{options} limit:#{@limit}"

    case Batch.read(statement, page) do
      {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => cursor}}}
      when is_list(rows) and length(rows) <= @limit ->
        if Enum.all?(rows, &(is_map(&1) and Reference.device?(&1["device_uid"]))) do
          grouped = Enum.group_by(rows, & &1["device_uid"], &candidate(key, entity, &1))
          {grouped, length(rows) == @limit or not is_nil(cursor)}
        else
          :reader_error
        end

      {:error, :deadline} ->
        :deadline

      _ ->
        :reader_error
    end
  end

  defp candidate(key, entity, row) do
    case timestamp(row[@times[key]]) do
      nil ->
        :invalid

      time ->
        parent = if key == "alerts", do: Reference.uuid(row["event_id"])

        case pivot(key, row, time) do
          %{"id" => id} = pivot when is_binary(id) ->
            item =
              Map.merge(pivot, %{
                "entity" => entity,
                "relationship" => "same_device",
                "correlation" => "current_identity",
                "time" => time
              })

            {nanos(time), id, parent, item}

          _ ->
            {nanos(time), :invalid, parent, nil}
        end
    end
  end

  defp pivot("alerts", row, _), do: %{"id" => Reference.uuid(row["id"])}

  defp pivot("anomaly_episodes", %{"episode_uid" => uid}, _)
       when is_binary(uid) and byte_size(uid) <= @episode_uid_bytes do
    if String.valid?(uid) and String.trim(uid) != "", do: %{"id" => uid}
  end

  defp pivot(
         "transitions",
         %{
           "authority_class" => "active_probe",
           "to_state" => state,
           "from_state" => previous,
           "conflict" => conflict,
           "device_uid" => uid
         },
         time
       )
       when state in @states and previous in @states and conflict in [true, false, 0, 1] do
    %{
      "id" => "#{uid}/#{time}/#{state}",
      "previous_state" => previous,
      "state" => state,
      "conflict" => conflict in [true, 1]
    }
  end

  defp pivot(_, _, _), do: nil

  defp summarize(reason, _, _) when is_atom(reason), do: unavailable(reason)
  defp summarize(window, reason, _) when is_atom(reason), do: Map.merge(window.bounds, unavailable(reason))

  defp summarize(window, {groups, capped}, event) do
    candidates = Map.get(groups, window.uid, [])

    matches =
      for {at, _, parent, _} = entry <- candidates,
          at > window.lower,
          at <= window.upper,
          is_nil(event) or parent != event,
          do: entry

    if :invalid in candidates or Enum.any?(matches, &(elem(&1, 1) == :invalid)) do
      Map.merge(window.bounds, unavailable(:reader_error))
    else
      items = matches |> Enum.sort(:desc) |> Enum.uniq_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 3))

      reasons =
        for {true, reason} <- [
              {window.clipped, "window_clipped"},
              {capped, "candidate_limit"},
              {length(items) > 3, "item_limit"},
              {conflicted?(matches), "conflict"}
            ],
            do: reason

      Map.merge(window.bounds, %{
        "coverage" => if(reasons == [], do: "complete", else: "partial"),
        "items" => Enum.take(items, 3),
        "reasons" => reasons
      })
    end
  end

  defp conflicted?(matches) do
    probes = for {at, _, _, %{"conflict" => _} = item} <- matches, do: {at, item}

    Enum.any?(probes, fn {_, item} -> item["conflict"] end) or
      length(Enum.uniq_by(probes, &elem(&1, 0))) != length(probes)
  end

  defp unavailable(reason), do: %{"coverage" => "unavailable", "items" => [], "reasons" => [Atom.to_string(reason)]}
end

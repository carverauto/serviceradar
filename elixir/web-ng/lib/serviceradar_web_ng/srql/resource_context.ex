defmodule ServiceRadarWebNG.SRQL.ResourceContext do
  @moduledoc """
  Scoped JSON projection for one translated source page. Source SQL, backend,
  order and cursors belong to SRQL. Inventory describes current identity only.
  """

  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNG.SRQL.FleetQuery
  alias ServiceRadarWebNG.SRQL.ResourceContext.Batch
  alias ServiceRadarWebNG.SRQL.ResourceContext.Evidence
  alias ServiceRadarWebNG.SRQL.ResourceContext.Guests
  alias ServiceRadarWebNG.SRQL.ResourceContext.OriginatingAlerts
  alias ServiceRadarWebNG.SRQL.ResourceContext.Reference

  @time_keys %{"events" => "time", "logs" => "timestamp", "alerts" => "triggered_at"}

  # The lookups of a page may take this long, within the deadline of its query.
  @budget_ms 2000

  @doc """
  Runs the source query and adds a context to every row. The deadline and `budget_ms` are
  milliseconds, the deadline absolute monotonic; either can be `:infinity`.
  """
  def execute(
        translation,
        run_source,
        query \\ &SRQL.query/2,
        assignments \\ &FleetQuery.assignments/2,
        budget_ms \\ @budget_ms
      )

  def execute(
        %{
          "read_model" => %{
            "version" => 1,
            "kind" => "resource_context",
            "entity" => entity,
            "source" => %{"sql" => sql, "params" => params}
          },
          "_scope" => scope,
          "_deadline" => deadline,
          "sql" => "",
          "pagination" => %{"limit" => limit}
        } = translation,
        run_source,
        query,
        assignments,
        budget_ms
      )
      when is_map_key(@time_keys, entity) and is_binary(sql) and sql != "" and is_list(params) and limit in 1..20 do
    source = translation |> Map.delete("read_model") |> Map.put("sql", sql) |> Map.put("params", params)

    with :ok <- EntityAccess.authorize("in:#{entity} context:resource", scope),
         {:ok, response} <- run_source.(source) do
      page = %{
        entity: entity,
        scope: scope,
        query: query,
        assignments: assignments,
        checked: DateTime.utc_now(),
        deadline: min(deadline, Batch.deadline(budget_ms))
      }

      enrich(response, page, limit)
    end
  end

  def execute(_, _, _, _, _), do: {:error, :unsupported_read_model}

  defp enrich(%{"results" => rows, "schema" => %{"columns" => columns}} = response, page, limit)
       when length(rows) <= limit do
    started = System.monotonic_time()
    refs = rows |> Enum.map(&Reference.extract(page.entity, &1)) |> follow_events(page) |> Guests.attest(page)
    guests = Guests.lookup(refs, page)
    devices = lookup(refs ++ Guests.devices(guests), :device, page)

    links =
      if page.entity == "events", do: OriginatingAlerts.fetch(rows, page.scope, page.deadline, page.query), else: %{}

    contexts =
      Enum.zip_with(rows, refs, fn row, ref ->
        ref = Map.get(guests, ref, ref)

        devices
        |> resolve(ref, page.checked)
        |> Map.merge(%{
          "version" => 1,
          "checked_at" => SRQL.encode_result_value(page.checked),
          "source_at" => Evidence.timestamp(row[@time_keys[page.entity]])
        })
        |> attach(links[Reference.uuid(row["id"])])
      end)

    contexts = contexts |> Evidence.attach(rows, page) |> bounded()

    coverage =
      for context <- contexts,
          {key, family} <- Map.get(context, "evidence", %{}),
          do: {key, family["coverage"], family["reasons"]}

    :telemetry.execute(
      [:serviceradar, :srql, :resource_context],
      %{duration: System.monotonic_time() - started, rows: length(rows)},
      %{
        entity: page.entity,
        evidence: Enum.frequencies(coverage),
        outcomes: Enum.frequencies_by(contexts, &(&1["reason"] || &1["resolution"]))
      }
    )

    results = Enum.zip_with(rows, contexts, &Map.put(&1, "resource_context", &2))
    {:ok, %{response | "results" => results, "schema" => %{"columns" => Enum.uniq(columns ++ ["resource_context"])}}}
  end

  defp enrich(_, _, _), do: {:error, :invalid_resource_page}

  defp bounded(contexts) do
    if byte_size(Jason.encode!(contexts)) <= 65_536 do
      contexts
    else
      # Reserve an equal share for every row, including array separators.
      allowance = div(65_534, length(contexts)) - 1
      Enum.map(contexts, &compact(&1, allowance))
    end
  end

  defp compact(context, allowance) do
    if byte_size(Jason.encode!(context)) <= allowance do
      context
    else
      # Drop the oldest reference from the largest remaining list. Identity
      # and coverage alone fit even at the maximum page size.
      paths =
        for group <- ~w(evidence source_links),
            {key, %{"items" => [_ | _] = items}} <- Map.get(context, group, %{}),
            do: {length(items), [group, key]}

      {_, path} = Enum.max(paths)

      context
      |> update_in(path, fn family ->
        %{
          family
          | "items" => Enum.drop(family["items"], -1),
            "coverage" => "partial",
            "reasons" => Enum.uniq(["byte_limit" | family["reasons"]])
        }
      end)
      |> compact(allowance)
    end
  end

  defp attach(context, nil), do: context
  defp attach(context, family), do: Map.put(context, "source_links", %{"alerts" => family})

  defp follow_events(refs, %{entity: "alerts"} = page) do
    events =
      case EntityAccess.authorize("in:events", page.scope) do
        :ok -> lookup(refs, :event, page)
        _ -> %{}
      end

    Enum.map(refs, fn
      {:event, id} ->
        case match_one(events, id) do
          {:found, row} -> Reference.extract("events", row)
          gap -> gap
        end

      other ->
        other
    end)
  end

  defp follow_events(refs, _), do: refs

  defp lookup(refs, kind, page) do
    ids = for {^kind, id} <- refs, uniq: true, do: id

    if ids == [] do
      %{}
    else
      case Batch.read(statement(kind, Enum.join(ids, ","), page.checked), page) do
        {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => nil}}} when length(rows) <= 200 ->
          Enum.group_by(rows, &key(kind, &1))

        {:ok, %{"pagination" => %{"next_cursor" => next}}} when is_binary(next) ->
          {:incomplete, "truncated_inventory"}

        {:error, :deadline} ->
          {:incomplete, "deadline"}

        _ ->
          {:incomplete, "inventory_unavailable"}
      end
    end
  end

  defp statement(:device, ids, _checked), do: "in:devices uid:(#{ids}) limit:200"

  defp statement(:event, ids, checked) do
    upper = DateTime.truncate(checked, :second)
    lower = DateTime.shift(upper, day: -1)
    "in:events id:(#{ids}) time:[#{SRQL.encode_result_value(lower)},#{SRQL.encode_result_value(upper)}] limit:200"
  end

  defp key(:device, row), do: row["uid"]
  defp key(:event, row), do: Reference.uuid(row["id"])

  defp match_one({:incomplete, _} = gap, _), do: gap

  defp match_one(records, id) do
    case Map.get(records, id, []) do
      [] -> {:unresolved, "no_match"}
      [row] -> {:found, row}
      _ -> {:ambiguous, "multiple_matches"}
    end
  end

  defp resolve(devices, {:placement, target, result}, checked) do
    case resolve(devices, {:device, target}, checked) do
      %{"resolution" => "resolved", "identity_observed_at" => collected} ->
        result
        |> Guests.context(collected, checked, &resolve(devices, {:device, &1}, checked))
        |> Map.put("collection_target", %{"uid" => target})

      gap ->
        gap
    end
  end

  defp resolve(devices, {:device, uid}, checked) do
    case match_one(devices, uid) do
      {:found, device} -> bind(device, checked)
      {resolution, reason} -> gap(resolution, reason)
    end
  end

  defp resolve(_, {resolution, reason}, _), do: gap(resolution, reason)
  defp gap(resolution, reason), do: %{"resolution" => Atom.to_string(resolution), "reason" => reason}

  defp bind(device, checked) do
    with %{"is_active" => true, "last_seen_time" => seen} <- device,
         nil <- device["deleted_at"] || device["source_retired_at"],
         {:ok, at} <- observed(seen, checked) do
      subject = %{"kind" => "device", "uid" => device["uid"]}

      %{
        "resolution" => "resolved",
        "basis" => "direct_device",
        "identity_observed_at" => at,
        "identity_observations" => %{"subject_last_seen_at" => at},
        "subject" => availability(subject, device, checked)
      }
    else
      _ -> gap(:incomplete, "inventory_unavailable")
    end
  end

  defp availability(subject, device, checked) do
    with %{"availability_conflict" => false, "availability_state" => state} <- device,
         true <- state in ~w(available unavailable),
         {:ok, at} <- observed(device["availability_changed_at"], checked) do
      Map.merge(subject, %{"available" => state == "available", "observed_at" => at})
    else
      _ -> subject
    end
  end

  defp observed(value, checked) when is_binary(value) do
    with {:ok, at, _} <- DateTime.from_iso8601(value), true <- DateTime.compare(at, checked) != :gt do
      {:ok, SRQL.encode_result_value(at)}
    end
  end

  defp observed(_, _), do: :error
end

defmodule ServiceRadar.TelemetryWriter.OtlpLogSubjects do
  @moduledoc false

  alias ServiceRadar.Edge.DirectLeafScope
  alias ServiceRadar.Edge.Projectors.OtlpRelay
  alias ServiceRadar.EventWriter.Config

  @sql """
  SELECT DISTINCT params #> '{nats,subject}', params #> '{nats,logs_subject}'
  FROM platform.addon_assignments
  WHERE enabled AND addon_id = 'otel-collector' AND params #>> '{output,backend}' = 'jetstream'
    AND COALESCE(params #>> '{nats,stream}', 'events') = 'events'
  ORDER BY 1, 2
  """

  def load(query \\ &ServiceRadar.Repo.query/2) do
    with {:ok, %{rows: rows}} <- query.(@sql, []) do
      direct =
        for [prefix, logs] <- rows,
            {:ok, base, name} <- [DirectLeafScope.subjects(prefix, logs)],
            do: {base, name}

      {:ok, configured(direct)}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  def configured(extra \\ []) do
    sources = for s <- Config.load().streams, s.name == "LOGS", do: s.subject
    {prefixes, logs} = Enum.unzip(extra)
    names =
      for value <- [System.get_env("OTEL_LOGS_SUBJECT"), OtlpRelay.logs_subject()] ++ sources ++ logs,
          is_binary(value),
          name = String.trim(value),
          DirectLeafScope.valid_subject_name?(name),
          uniq: true,
          do: name

    %{logs: names, prefixes: Enum.uniq(prefixes)}
  end

  def filters(%{logs: logs, prefixes: prefixes}) do
    signals =
      for prefix <- prefixes, prefix != "otel",
          suffix <- ~w(traces.raw metrics.raw metrics.derived),
          do: "#{prefix}.#{suffix}"

    (Enum.map(logs, &{&1, "logs"}) ++ Enum.map(signals, &{&1, "events"}))
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.group_by(fn
      {"events." <> _, _} -> "events"
      {"logs." <> _, _} -> "logs"
      {_, family} -> family
    end, &elem(&1, 0))
  end
end

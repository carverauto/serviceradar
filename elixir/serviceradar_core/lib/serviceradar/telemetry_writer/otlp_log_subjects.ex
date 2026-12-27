defmodule ServiceRadar.TelemetryWriter.OtlpLogSubjects do
  @moduledoc false

  alias ServiceRadar.Edge.DirectLeafScope
  alias ServiceRadar.Edge.Projectors.OtlpRelay
  alias ServiceRadar.EventWriter.Config

  require Logger

  @sql """
  SELECT DISTINCT params #> '{nats,subject}', params #> '{nats,logs_subject}'
  FROM platform.addon_assignments
  WHERE addon_id = 'otel-collector' AND params #>> '{output,backend}' = 'jetstream'
    AND COALESCE(params #>> '{nats,stream}', 'events') = 'events'
  ORDER BY 1, 2
  """

  def load(query \\ &ServiceRadar.Repo.query/2) do
    with {:ok, %{rows: rows}} <- query.(@sql, []) do
      patterns = DirectLeafScope.competing_subjects()

      direct =
        Enum.flat_map(rows, fn [prefix, logs] ->
          case DirectLeafScope.subjects(prefix, logs, patterns) do
            {:ok, base, name} ->
              [{base, name}]

            {:error, reason} ->
              Logger.warning("Skipping invalid collector routing scope", reason: reason)
              []
          end
        end)

      {:ok, configured(direct)}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  def configured(extra \\ []) do
    patterns = DirectLeafScope.competing_subjects()
    sources = for s <- Config.load().streams, s.name == "LOGS", do: s.subject
    {prefixes, logs} = Enum.unzip(extra)

    names =
      for value <-
            [System.get_env("OTEL_LOGS_SUBJECT"), OtlpRelay.logs_subject()] ++ sources ++ logs,
          is_binary(value),
          name = String.trim(value),
          DirectLeafScope.available?(name, patterns),
          uniq: true,
          do: name

    %{logs: names, prefixes: Enum.uniq(prefixes)}
  end

  def filters(%{logs: logs, prefixes: prefixes}) do
    patterns = DirectLeafScope.competing_subjects()
    signals = Enum.flat_map(prefixes, &DirectLeafScope.custom_signals/1)

    (Enum.map(logs, &{&1, "logs"}) ++ Enum.map(signals, &{&1, "events"}))
    |> Enum.filter(fn {name, _} -> DirectLeafScope.available?(name, patterns) end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.group_by(
      fn
        {"events." <> _, _} -> "events"
        {"logs." <> _, _} -> "logs"
        {_, family} -> family
      end,
      &elem(&1, 0)
    )
  end
end

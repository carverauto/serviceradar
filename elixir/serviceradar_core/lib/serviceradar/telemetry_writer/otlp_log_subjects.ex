defmodule ServiceRadar.TelemetryWriter.OtlpLogSubjects do
  @moduledoc false

  alias ServiceRadar.Edge.DirectLeafScope
  alias ServiceRadar.Edge.Projectors.OtlpRelay
  alias ServiceRadar.EventWriter.Config

  @sql """
  SELECT DISTINCT params #>> '{nats,subject}', params #>> '{nats,logs_subject}'
  FROM platform.addon_assignments
  WHERE enabled AND addon_id = 'otel-collector' AND params #>> '{output,backend}' = 'jetstream'
  ORDER BY 1, 2
  """

  def load(query \\ &ServiceRadar.Repo.query/2) do
    with {:ok, %{rows: rows}} <- query.(@sql, []) do
      direct =
        for [prefix, logs] <- rows,
            {:ok, _, name} = DirectLeafScope.subjects(prefix, logs),
            do: name

      {:ok, configured(direct)}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  def configured(extra \\ []) do
    sources = for s <- Config.load().streams, s.name == "LOGS", do: s.subject
    for value <- [System.get_env("OTEL_LOGS_SUBJECT"), OtlpRelay.logs_subject()] ++ sources ++ extra,
        is_binary(value),
        name = String.trim(value),
        Regex.match?(~r/\A[a-zA-Z0-9_-]+(?:\.[a-zA-Z0-9_-]+)+\z/, name),
        uniq: true,
        do: name
  end
end

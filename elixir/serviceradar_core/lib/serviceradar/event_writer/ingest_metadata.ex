defmodule ServiceRadar.EventWriter.IngestMetadata do
  @moduledoc """
  The ingest metadata EventWriter records on a stored log: the subject the log
  was delivered on, when it arrived and what kind of source that subject means.

  It is stored in the log's attributes under `serviceradar.ingest`. That key,
  and every key below it (`serviceradar.ingest.*`), is reserved: only
  EventWriter writes it, and `put/2` drops whatever a record carries there.
  Rules decide by the subject, so read it with `subject/1`, which looks only
  where EventWriter writes it.
  """

  @key "serviceradar.ingest"
  @reserved_prefix @key <> "."

  @doc """
  Records `ingest` as the ingest metadata in a log's `attributes`, replacing
  everything the record carried under the reserved key. With an empty `ingest`
  the attributes hold no ingest metadata.
  """
  @spec put(map(), map()) :: map()
  def put(attributes, ingest) when is_map(attributes) and is_map(ingest) do
    attributes = Map.reject(attributes, fn {key, _value} -> reserved?(key) end)

    if map_size(ingest) == 0, do: attributes, else: Map.put(attributes, @key, ingest)
  end

  @doc """
  The subject a log was delivered on, or `nil` when EventWriter recorded none.
  """
  @spec subject(map()) :: String.t() | nil
  def subject(%{attributes: %{@key => %{"subject" => subject}}}) when is_binary(subject),
    do: subject

  def subject(_log), do: nil

  defp reserved?(key), do: key == @key or String.starts_with?(key, @reserved_prefix)
end

defmodule ServiceRadar.Inventory.SourceObservationWrites do
  @moduledoc """
  Stores the observations of one source collection.

  A collection holds up to 100,000 observations, and they are stored in the
  transaction that also locks their devices. Before the transaction opens,
  `prepare/1` builds each statement and its parameters. For each column,
  `upsert!/2` binds either a shared value or an array of per-row values.
  """

  alias ServiceRadar.Repo

  # Keeps one statement well below a server-side `statement_timeout`.
  @rows_per_statement 5_000

  @key [:partition, :source, :source_instance, :source_object_id]
  @first_write_only [:first_observed_at]
  @columns [
    device_id: "text",
    partition: "text",
    source: "text",
    source_instance: "text",
    source_object_id: "text",
    source_integration_id: "text",
    collection_id: "text",
    content_hash: "text",
    query_hash: "text",
    present: "boolean",
    first_observed_at: "timestamp",
    last_observed_at: "timestamp",
    absent_since: "timestamp",
    hostname: "text",
    ip: "text",
    mac: "text",
    serial_number: "text",
    vendor_name: "text",
    model: "text",
    device_type: "text",
    site_name: "text",
    management_status: "text",
    metadata: "jsonb"
  ]

  @names Keyword.keys(@columns)
  @replaced (@names -- @key) -- @first_write_only

  @opaque batch :: {String.t(), [term()]}

  @doc """
  Turns observations into statements. Each source object must occur only once. A
  column that an observation does not have is stored as NULL.
  """
  @spec prepare([map()]) :: [batch()]
  def prepare(observations) do
    observations
    |> Enum.chunk_every(@rows_per_statement)
    |> Enum.map(&prepare_batch/1)
  end

  @doc """
  Inserts the prepared observations, and replaces the ones that are stored already
  except for the time of their first observation.
  """
  @spec upsert!([batch()], DateTime.t()) :: :ok
  def upsert!(batches, now) do
    Enum.each(batches, fn {statement, parameters} ->
      Repo.query!(statement, [now | parameters])
    end)
  end

  # Keep source_object_id as an array even for a single row so unnest always
  # has an input that determines the number of rows.
  defp prepare_batch(observations) do
    columns =
      for {{name, type}, position} <- Enum.with_index(@columns, 2) do
        [first | rest] = values = Enum.map(observations, &Map.get(&1, name))

        if name != :source_object_id and Enum.all?(rest, &(&1 === first)),
          do: {name, "$#{position}::#{type}", nil, first},
          else: {name, "r.#{name}", "$#{position}::#{type}[]", values}
      end

    {statement(columns), Enum.map(columns, &elem(&1, 3))}
  end

  defp statement(columns) do
    selected = Enum.map_join(columns, ", ", &elem(&1, 1))
    arrays = for {name, _selected, array, _values} <- columns, array, do: {name, array}
    replaced = Enum.map_join(@replaced, ", ", &"#{&1} = EXCLUDED.#{&1}")

    """
    INSERT INTO platform.device_source_observations
      (#{Enum.join(@names, ", ")}, inserted_at, updated_at)
    SELECT #{selected}, $1::timestamp, $1::timestamp
    FROM unnest(#{Enum.map_join(arrays, ", ", &elem(&1, 1))})
      AS r(#{Enum.map_join(arrays, ", ", &elem(&1, 0))})
    ON CONFLICT (#{Enum.join(@key, ", ")})
    DO UPDATE SET #{replaced}, updated_at = EXCLUDED.updated_at
    """
  end
end

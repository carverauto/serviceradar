defmodule ServiceRadar.Observability.WarehouseOnlyAttributes do
  @moduledoc """
  Serves attributes only the warehouse table stores on a telemetry
  `api_index` action.

  Such an attribute is `select_by_default? false`, so a CNPG read never asks
  for a column CNPG does not have. When the dataset reads the warehouse, this
  preparation selects it, and `TelemetryIndexRead` serves `nil` for a column
  the table's layout does not store; when it reads CNPG, the unselected value
  is served as `nil` rather than `%Ash.NotLoaded{}`, which the JSON:API
  serializer cannot encode.

  Options: `:table` (the `TelemetryIndexRead` table) and `:attributes`.
  """

  use Ash.Resource.Preparation

  alias ServiceRadar.Observability.TelemetryIndexRead

  @impl true
  def prepare(query, opts, _context) do
    attributes = Keyword.fetch!(opts, :attributes)

    case TelemetryIndexRead.mode(query.resource, table: Keyword.fetch!(opts, :table)) do
      {:starrocks, _table} ->
        Ash.Query.ensure_selected(query, attributes)

      :cnpg ->
        Ash.Query.after_action(query, fn _query, records ->
          {:ok, Enum.map(records, &unloaded_to_nil(&1, attributes))}
        end)
    end
  end

  defp unloaded_to_nil(record, attributes) do
    Enum.reduce(attributes, record, fn attribute, record ->
      case Map.get(record, attribute) do
        %Ash.NotLoaded{} -> Map.put(record, attribute, nil)
        _value -> record
      end
    end)
  end
end

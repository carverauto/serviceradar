defmodule ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.OidRows do
  @moduledoc """
  Form rows shared by the SNMP template and target editors.

  A row has the fields of a stored OID, with the scale as text, and a `key` that names its
  inputs. The inputs belong to the form of the editor, so each change of the form has the
  values of every row.
  """

  alias ServiceRadar.SNMP.MibCatalogLoader
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.Templates

  @type row :: %{String.t() => term()}

  # `max_rows` and `walk_timeout_seconds` have no input.
  @fields ~w(oid name data_type scale delta mode max_rows walk_timeout_seconds)
  @text_inputs ~w(oid name data_type scale mode)

  @new %{"oid" => "", "name" => "", "data_type" => "gauge", "scale" => 1.0, "delta" => false, "mode" => "get"}

  @doc "A row for a stored OID, which has text or atom keys, or an empty row."
  @spec new(map()) :: row()
  def new(oid \\ %{}) do
    stored = for {field, value} <- oid, not is_nil(value), into: %{}, do: {to_string(field), value}
    row = Map.merge(@new, Map.take(stored, @fields))

    Map.merge(row, %{
      "catalog_entry" => lookup(row["oid"]),
      "key" => Integer.to_string(System.unique_integer([:positive])),
      "data_type" => to_string(row["data_type"]),
      "mode" => to_string(row["mode"]),
      "delta" => row["delta"] in [true, "true"],
      "scale" => to_string(row["scale"])
    })
  end

  @doc "The rows with the values of a form event, which has them under the key of each row."
  @spec put_inputs([row()], term()) :: [row()]
  def put_inputs(rows, %{} = inputs) do
    Enum.map(rows, fn row ->
      case inputs[row["key"]] do
        %{} = input -> row |> merge_inputs(input) |> put_delta(input)
        _none -> row
      end
    end)
  end

  def put_inputs(rows, _inputs), do: rows

  @spec remove([row()], String.t()) :: [row()]
  def remove(rows, key), do: Enum.reject(rows, &(&1["key"] == key))

  @doc "The OIDs to store. A row without an OID is left out."
  @spec to_store([row()]) :: [map()]
  def to_store(rows) do
    for %{"oid" => oid} = row when oid != "" <- rows,
        do: row |> Map.take(@fields) |> Map.update!("scale", &Templates.parse_float/1)
  end

  @doc "Whether a catalog match resolves the OID itself rather than only an ancestor prefix."
  @spec resolved?(map() | nil) :: boolean()
  def resolved?(%{kind: "column", instance: instance}) when is_list(instance), do: true
  def resolved?(%{kind: "scalar", instance: instance}) when instance in [[], [0]], do: true
  def resolved?(%{kind: kind, instance: []}) when kind in ~w(node table row notification), do: true
  def resolved?(_entry), do: false

  defp merge_inputs(row, input) do
    fields = for {key, value} when key in @text_inputs and is_binary(value) <- input, into: %{}, do: {key, value}
    updated = Map.merge(row, fields)

    if updated["oid"] == row["oid"], do: updated, else: Map.put(updated, "catalog_entry", lookup(updated["oid"]))
  end

  # Keep only the display fields in the form. The operator's name remains independent.
  defp lookup(""), do: nil

  defp lookup(oid) when is_binary(oid) do
    case MibCatalogLoader.lookup_oid(oid) do
      {:ok, %{} = entry} -> Map.take(entry, [:module, :name, :instance, :kind])
      _ -> nil
    end
  end

  defp lookup(_), do: nil

  defp put_delta(row, %{"delta" => delta}), do: Map.put(row, "delta", delta == "true")
  defp put_delta(row, _input), do: row
end

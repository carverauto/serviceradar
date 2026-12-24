defmodule ServiceRadarWebNG.Dashboards.PanelData.Fields do
  @moduledoc "Finds which field of a query's answer a dashboard panel shows, and names it."

  @status_names ~w(status state health result severity severity_label)
  @availability_names ~w(is_available available availability)

  @doc "The field bound to the first of `keys` that is set, or nil."
  @spec bound(map(), [String.t()]) :: String.t() | nil
  def bound(panel, keys) do
    binding = Map.get(panel, :data_binding) || %{}
    Enum.find_value(keys, &present(binding[&1]))
  end

  @doc "A text setting of the panel's display, or `fallback`."
  @spec display(map(), String.t(), term()) :: term()
  def display(panel, key, fallback) do
    present((Map.get(panel, :display_config) || %{})[key]) || fallback
  end

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil

  def name(%{name: name}), do: to_string(name)
  def name(%{"name" => name}), do: to_string(name)
  def name(field) when is_binary(field), do: field
  def name(_field), do: ""

  def type(%{type: type}) when is_atom(type), do: type
  def type(%{type: type}) when is_binary(type), do: type(type)
  def type(%{"type" => type}) when is_binary(type), do: type(type)
  def type("number"), do: :number
  def type("integer"), do: :integer
  def type("datetime"), do: :datetime
  def type("boolean"), do: :boolean
  def type("string"), do: :string
  def type(_field), do: :string

  @doc "The type of the field called `name`; a field that is not there is a string."
  def type_for(fields, name) do
    fields |> Enum.find(&(name(&1) == to_string(name))) |> type()
  end

  def first_of_type(fields, type) do
    Enum.find_value(fields, fn field -> if type(field) == type, do: name(field) end)
  end

  @doc "The first field whose name is in `names`."
  def first_named(fields, names) do
    Enum.find_value(fields, fn field ->
      name = name(field)
      if name in names, do: name
    end)
  end

  def status(fields), do: first_named(fields, @status_names)
  def availability(fields), do: first_named(fields, @availability_names)

  @doc "Whether a field named `name` says if something is available."
  def availability?(name), do: String.downcase(name || "") in @availability_names

  @doc "A field name as a heading."
  def humanize(nil), do: ""
  def humanize(name), do: name |> to_string() |> String.replace("_", " ") |> String.capitalize()
end

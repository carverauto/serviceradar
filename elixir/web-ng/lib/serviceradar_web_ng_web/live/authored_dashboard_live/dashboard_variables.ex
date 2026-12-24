defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.DashboardVariables do
  @moduledoc false

  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.SourceQueries

  @name_pattern ~r/^[a-zA-Z][a-zA-Z0-9_-]*$/
  @name_char ~r/^[a-zA-Z0-9_-]$/

  @doc """
  The dashboard's variables, with values inherited from its folder chain
  (`resolved_folder_variables`, when loaded) replacing their defaults and adding
  plain string variables for folder names the dashboard does not define.

  The nearest folder's value for a name is ignored, and the dashboard's own
  default stands, when it does not fit the type of the dashboard's variable.
  """
  def list(%{variables: _variables} = dashboard) do
    dashboard
    |> own_variables()
    |> overlay_folder_values(folder_values(dashboard))
  end

  def list(_dashboard), do: []

  defp own_variables(%{variables: variables}) when is_map(variables) do
    variables
    |> Enum.map(fn {name, config} -> variable(name, config) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(& &1.name)
  end

  defp own_variables(%{variables: variables}) when is_list(variables) do
    variables
    |> Enum.map(fn
      %{"name" => name} = config -> variable(name, config)
      %{name: name} = config -> variable(name, config)
      name when is_binary(name) -> variable(name, %{})
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp own_variables(_dashboard), do: []

  defp folder_values(%{resolved_folder_variables: values}) when is_map(values) and not is_struct(values), do: values
  defp folder_values(_dashboard), do: %{}

  defp overlay_folder_values(variables, values) when values == %{}, do: variables

  defp overlay_folder_values(variables, values) do
    defined = MapSet.new(variables, & &1.name)

    overlaid =
      Enum.map(variables, fn variable ->
        case Map.fetch(values, variable.name) do
          {:ok, value} -> folder_default(variable, value)
          :error -> variable
        end
      end)

    inherited =
      values
      |> Enum.reject(fn {name, _value} -> MapSet.member?(defined, name) end)
      |> Enum.sort()
      |> Enum.map(fn {name, value} -> variable(name, %{"default" => value}) end)
      |> Enum.reject(&is_nil/1)

    overlaid ++ inherited
  end

  # A folder value is the dashboard's default at that folder; when the dashboard
  # restricts its options, the folder's value joins them so it stays selectable.
  defp folder_default(variable, value) do
    cond do
      not typed_value_valid?(to_string(value), variable.type) -> variable
      variable.options == [] -> %{variable | default: value}
      value in variable.options -> %{variable | default: value}
      true -> %{variable | default: value, options: variable.options ++ [value]}
    end
  end

  @doc """
  The value of each variable: the current one, else the default, else the first
  option. An empty value counts as missing where the variable does not accept it,
  unless `keep_empty: true` says that empty means "no filter".
  """
  def values(variables_or_dashboard, current_values, opts \\ [])

  def values(variables, current_values, opts) when is_list(variables) do
    current_values = current_values || %{}
    keep_empty? = Keyword.get(opts, :keep_empty, false)

    accept = fn
      "", _variable when keep_empty? -> ""
      value, variable -> normalize_value(value, variable)
    end

    Map.new(variables, fn variable ->
      requested = Map.get(current_values, variable.name)
      value = accept.(requested, variable) || accept.(variable.default, variable) || List.first(variable.options) || ""

      {variable.name, to_string(value)}
    end)
  end

  def values(dashboard, current_values, opts) do
    dashboard
    |> list()
    |> values(current_values, opts)
  end

  @doc "The SRQL literal for the value of the variable stored as `name`, or nil when the value is empty or the view has no such variable."
  @spec literal(String.t(), map(), [map()]) :: String.t() | nil
  def literal(name, values, variables) do
    name = normalize_name(name)

    if Map.get(values, name, "") != "" do
      replacement_value(name, values, Map.new(variables, &{&1.name, &1}))
    end
  end

  def substitute(query, values) when is_binary(query) and is_map(values) do
    substitute(query, values, [])
  end

  def substitute(query, _values), do: query

  def substitute(query, values, variables) when is_binary(query) and is_map(values) do
    variable_map =
      variables
      |> List.wrap()
      |> Map.new(fn variable -> {variable.name, variable} end)

    query
    |> String.graphemes()
    |> substitute_tokens(values, variable_map, nil, [])
    |> IO.iodata_to_binary()
  end

  def substitute(query, _values, _variables), do: query

  defp substitute_tokens([], _values, _variable_map, _quote, acc), do: Enum.reverse(acc)

  defp substitute_tokens(["\\" = slash, next | rest], values, variable_map, quote, acc) when not is_nil(quote) do
    substitute_tokens(rest, values, variable_map, quote, [next, slash | acc])
  end

  defp substitute_tokens([quote | rest], values, variable_map, quote, acc) when quote in ["\"", "'", "`"] do
    substitute_tokens(rest, values, variable_map, nil, [quote | acc])
  end

  defp substitute_tokens([quote | rest], values, variable_map, nil, acc) when quote in ["\"", "'", "`"] do
    substitute_tokens(rest, values, variable_map, quote, [quote | acc])
  end

  defp substitute_tokens(["$", "{" | rest], values, variable_map, quote, acc) do
    case take_variable_name(rest, []) do
      {:ok, name, remaining} ->
        replacement = replacement(name, values, variable_map, quote)
        substitute_tokens(remaining, values, variable_map, quote, [replacement | acc])

      :error ->
        substitute_tokens(rest, values, variable_map, quote, ["{", "$" | acc])
    end
  end

  defp substitute_tokens(["$" | rest], values, variable_map, quote, acc) do
    {chars, remaining} = Enum.split_while(rest, &(&1 =~ @name_char))
    name = Enum.join(chars)

    if name =~ @name_pattern and Map.has_key?(values, name) do
      replacement = replacement(name, values, variable_map, quote)
      substitute_tokens(remaining, values, variable_map, quote, [replacement | acc])
    else
      substitute_tokens(rest, values, variable_map, quote, ["$" | acc])
    end
  end

  defp substitute_tokens([char | rest], values, variable_map, quote, acc) do
    substitute_tokens(rest, values, variable_map, quote, [char | acc])
  end

  defp replacement(name, values, variable_map, nil), do: replacement_value(name, values, variable_map)
  defp replacement(name, values, _variable_map, quote), do: escaped_string_content(Map.get(values, name, ""), quote)

  defp take_variable_name(["}" | rest], chars) do
    name = chars |> Enum.reverse() |> IO.iodata_to_binary()

    if Regex.match?(@name_pattern, name) do
      {:ok, name, rest}
    else
      :error
    end
  end

  defp take_variable_name([char | rest], chars) when char != "}" do
    take_variable_name(rest, [char | chars])
  end

  defp take_variable_name([], _chars), do: :error

  defp variable(name, config) when is_binary(name) do
    normalized = normalize_name(name)

    if normalized == "" do
      nil
    else
      config = if is_map(config), do: config, else: %{}
      options = options(config)
      default = default(config, options)

      %{
        name: normalized,
        label: config["label"] || config[:label] || SourceQueries.humanize_field(normalized),
        options: options,
        default: default,
        type: variable_type(config)
      }
    end
  end

  defp variable(_name, _config), do: nil

  defp options(config) do
    options = config["options"] || config[:options] || []

    options
    |> List.wrap()
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp default(config, options) do
    # Only nil is no default: false is a value.
    [config["default"], config[:default], List.first(options)]
    |> Enum.find("", &(not is_nil(&1)))
    |> to_string()
  end

  defp variable_type(config) do
    case config["type"] || config[:type] || "string" do
      value when value in ["integer", :integer, "int", :int] -> :integer
      value when value in ["number", :number, "float", :float] -> :number
      value when value in ["boolean", :boolean, "bool", :bool] -> :boolean
      _ -> :string
    end
  end

  defp normalize_value(nil, _variable), do: nil

  defp normalize_value(value, variable) do
    value = to_string(value)

    cond do
      variable.options != [] and value not in variable.options ->
        nil

      typed_value_valid?(value, variable.type) ->
        value

      true ->
        nil
    end
  end

  defp typed_value_valid?(value, :integer), do: match?({_number, ""}, Integer.parse(value))

  defp typed_value_valid?(value, :number),
    do: match?({_number, ""}, Float.parse(value)) or typed_value_valid?(value, :integer)

  defp typed_value_valid?(value, :boolean), do: String.downcase(value) in ["true", "false"]
  defp typed_value_valid?(_value, :string), do: true
  defp typed_value_valid?(_value, _type), do: false

  defp replacement_value(name, values, variable_map) do
    value = Map.get(values, name, "")
    variable = Map.get(variable_map, name)

    case variable && variable.type do
      :integer -> numeric_literal(value, :integer)
      :number -> numeric_literal(value, :number)
      :boolean -> boolean_literal(value)
      _ -> string_literal(value)
    end
  end

  defp numeric_literal(value, :integer) do
    case Integer.parse(to_string(value)) do
      {number, ""} -> Integer.to_string(number)
      _ -> "0"
    end
  end

  defp numeric_literal(value, :number) do
    value = to_string(value)

    cond do
      match?({_number, ""}, Float.parse(value)) -> value
      match?({_number, ""}, Integer.parse(value)) -> value
      true -> "0"
    end
  end

  defp boolean_literal(value) do
    if String.downcase(to_string(value)) == "true", do: "true", else: "false"
  end

  @doc "`value` as a quoted SRQL string."
  @spec string_literal(term()) :: String.t()
  def string_literal(value) do
    ~s("#{escaped_string_content(value, "\"")}")
  end

  defp escaped_string_content(value, quote) do
    value
    |> to_string()
    |> String.replace(~r/[\r\n\t]+/, " ")
    |> String.replace("\\", "\\\\")
    |> String.replace(quote, "\\#{quote}")
  end

  defp normalize_name(value) do
    value
    |> to_string()
    |> String.trim()
    |> String.replace(~r/[^a-zA-Z0-9_-]+/, "_")
  end
end

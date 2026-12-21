defmodule ServiceRadar.Dashboards.FolderVariables do
  @moduledoc """
  Folder variable inheritance (add-camera-walls-and-dashboard-catalog, D4).

  A folder's `variables` map (`name => value`) is inherited by every folder and
  dashboard below it; along a chain, the nearer folder's value wins. A
  dashboard's own variable *definitions* (label, options, type, default) stay
  with the dashboard; the resolved folder values replace their defaults and add
  plain string variables for names the dashboard does not define. A value the
  viewer picks in the variable bar still wins over both.
  """

  @name_pattern ~r/^[a-zA-Z][a-zA-Z0-9_-]*$/

  @doc """
  Merges a chain of folder variable maps given nearest first; a nearer
  folder's value replaces a farther one's for the same name.
  """
  @spec merge_chain([map()]) :: %{String.t() => String.t()}
  def merge_chain(chain) when is_list(chain) do
    chain
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn variables, acc -> Map.merge(acc, normalize(variables)) end)
  end

  @doc """
  Normalizes a folder `variables` map: string names matching the dashboard
  variable grammar, scalar values rendered as strings. Anything else is dropped.
  """
  @spec normalize(term()) :: %{String.t() => String.t()}
  def normalize(variables) when is_map(variables) do
    variables
    |> Enum.flat_map(fn {name, value} ->
      name = to_string(name)

      if Regex.match?(@name_pattern, name) and scalar?(value),
        do: [{name, to_string(value)}],
        else: []
    end)
    |> Map.new()
  end

  def normalize(_variables), do: %{}

  @doc "Whether `name` is a valid variable name."
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name) when is_binary(name), do: Regex.match?(@name_pattern, name)
  def valid_name?(_name), do: false

  defp scalar?(value), do: is_binary(value) or is_number(value) or is_boolean(value)
end

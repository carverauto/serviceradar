defmodule ServiceRadarWebNG.Dashboards.Authored.PanelConfig do
  @moduledoc """
  Shape rules for a panel's `display_config` and `visual_config`: table columns
  (null or absent means none) are objects naming a field, with a string label
  when they have one, and every field reference is a field name.

  `fields` is the query's preview field list, so the builder also checks that
  each named field exists. A definition is validated without running its
  query, so it passes `:any`, which keeps the shape rules and accepts any name.
  """

  @type fields :: [%{name: String.t()}] | :any

  @spec validate_display_config(term(), fields()) :: :ok | {:error, term()}
  def validate_display_config(config, fields) when is_map(config) do
    config
    |> Map.get("table_columns", [])
    |> validate_table_columns(fields)
  end

  def validate_display_config(config, _fields), do: {:error, {:invalid_display_config, config}}

  @spec validate_visual_config(term(), fields()) :: :ok | {:error, term()}
  def validate_visual_config(config, fields) when is_map(config) do
    config
    |> visual_config_field_refs()
    |> Enum.reduce_while(:ok, fn {key, field}, :ok ->
      case validate_field_name(fields, field, {:missing_visual_config_field, key, field}) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def validate_visual_config(config, _fields), do: {:error, {:invalid_visual_config, config}}

  @spec validate_field_name(fields(), term(), term()) :: :ok | {:error, term()}
  def validate_field_name(_fields, nil, _reason), do: :ok
  def validate_field_name(_fields, "", _reason), do: :ok
  def validate_field_name(:any, field, _reason) when is_binary(field), do: :ok

  def validate_field_name(fields, field, reason) when is_binary(field) do
    if Enum.any?(fields, &(&1.name == field)), do: :ok, else: {:error, reason}
  end

  def validate_field_name(_fields, field, _reason), do: {:error, {:invalid_field_reference, field}}

  defp visual_config_field_refs(config) do
    top_level =
      config
      |> Enum.filter(fn {key, value} ->
        String.ends_with?(to_string(key), "_field") and is_binary(value) and value != ""
      end)
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)

    threshold_refs =
      config
      |> Map.get("thresholds", [])
      |> case do
        thresholds when is_list(thresholds) ->
          thresholds
          |> Enum.filter(&is_map/1)
          |> Enum.flat_map(fn threshold ->
            case Map.get(threshold, "field") || Map.get(threshold, :field) do
              field when is_binary(field) and field != "" -> [{"thresholds.field", field}]
              _ -> []
            end
          end)

        _ ->
          []
      end

    top_level ++ threshold_refs
  end

  defp validate_table_columns([], _fields), do: :ok
  defp validate_table_columns(nil, _fields), do: :ok

  defp validate_table_columns(columns, fields) when is_list(columns) do
    Enum.reduce_while(columns, :ok, fn
      %{} = column, :ok ->
        field = Map.get(column, "field") || Map.get(column, :field)
        label = Map.get(column, "label") || Map.get(column, :label)

        with :ok <- validate_label(label),
             :ok <- validate_field_name(fields, field, {:missing_table_column_field, field}) do
          {:cont, :ok}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end

      column, :ok ->
        {:halt, {:error, {:invalid_table_column, column}}}
    end)
  end

  defp validate_table_columns(columns, _fields), do: {:error, {:invalid_table_columns, columns}}

  defp validate_label(label) when is_nil(label) or is_binary(label), do: :ok
  defp validate_label(label), do: {:error, {:invalid_table_column_label, label}}
end

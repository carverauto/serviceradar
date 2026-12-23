defmodule ServiceRadarWebNG.Dashboards.Authored.PanelConfig do
  @moduledoc """
  Shape rules for a panel's `display_config`, `visual_config`, `data_binding`
  and `layout`: table columns (null or absent means none) are objects naming
  a field, with a string label when they have one, every field reference
  (including each `*_field` binding entry) is a field name, null or empty, each
  key in `@scalar_keys`, which the editor and renderer print as text, is a
  string or number when present, and a layout's `x`, `y`, `w` and `h` are
  integers when present. Both the panel write path and definition import call
  these rules.

  `fields` is the query's preview field list, so the builder also checks that
  each named field exists. A definition is validated without running its
  query, so it passes `:any`, which keeps the shape rules and accepts any name.
  """

  alias ServiceRadar.Dashboards.CameraGrid

  @type fields :: [%{name: String.t()}] | :any

  @scalar_keys %{
    "data_binding" => ~w(aggregate empty_value),
    "display_config" => ~w(label unit caption),
    "visual_config" => ~w(trend_mode trend_lookback_days trend_query)
  }

  @layout_keys ~w(x y w h)a

  @spec validate_data_binding(term()) :: :ok | {:error, term()}
  def validate_data_binding(binding) when is_map(binding) do
    with :ok <- validate_scalars(binding, "data_binding") do
      Enum.find_value(binding, :ok, fn {key, value} ->
        if String.ends_with?(to_string(key), "_field") and not (is_nil(value) or is_binary(value)),
          do: {:error, {:invalid_field_reference, "data_binding.#{key}", value}}
      end)
    end
  end

  def validate_data_binding(binding), do: {:error, {:invalid_data_binding, binding}}

  @spec validate_layout(term()) :: :ok | {:error, term()}
  def validate_layout(nil), do: :ok

  def validate_layout(layout) when is_map(layout) do
    Enum.find_value(@layout_keys, :ok, fn key ->
      value = column_value(layout, key)
      if not (is_nil(value) or is_integer(value)), do: {:error, {:non_integer_layout, "layout.#{key}", value}}
    end)
  end

  def validate_layout(layout), do: {:error, {:invalid_layout, layout}}

  @spec validate_display_config(term(), fields()) :: :ok | {:error, term()}
  def validate_display_config(config, fields) when is_map(config) do
    with :ok <- validate_scalars(config, "display_config") do
      config
      |> Map.get("table_columns", [])
      |> validate_table_columns(fields)
    end
  end

  def validate_display_config(config, _fields), do: {:error, {:invalid_display_config, config}}

  @spec validate_visual_config(term(), fields()) :: :ok | {:error, term()}
  def validate_visual_config(config, fields) when is_map(config) do
    with :ok <- validate_scalars(config, "visual_config") do
      config
      |> visual_config_field_refs()
      |> Enum.reduce_while(:ok, fn {key, field}, :ok ->
        case validate_field_name(fields, field, {:missing_visual_config_field, key, field}) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  def validate_visual_config(config, _fields), do: {:error, {:invalid_visual_config, config}}

  @doc "The options of the visual types that have rules of their own."
  @spec validate_visual_options(atom(), term(), term()) :: :ok | {:error, term()}
  def validate_visual_options(:camera_grid, query, config), do: CameraGrid.validate(query, config)
  def validate_visual_options(_visual_type, _query, _config), do: :ok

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
            case column_value(threshold, :field) do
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
        field = column_value(column, :field)
        label = column_value(column, :label)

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

  defp column_value(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  defp validate_scalars(config, section) do
    @scalar_keys
    |> Map.fetch!(section)
    |> Enum.find_value(:ok, fn key ->
      value = Map.get(config, key)

      if is_nil(value) or is_binary(value) or is_number(value),
        do: nil,
        else: {:error, {:invalid_scalar, "#{section}.#{key}", value}}
    end)
  end
end

defmodule ServiceRadarWebNG.SRQL.Provider.Schema do
  @moduledoc "Closed v1 capabilities and row validation for scoped SRQL reads."

  @required ~w(id case_id revision updated_at)
  @shared @required ++ ~w(status priority coverage sources device_uid)
  @fields %{
    "cases" => @shared ++ ~w(title summary),
    "recommendations" =>
      @shared ++
        ~w(action disposition confidence basis follow_up verdict reasons shadow model_version)
  }

  def declarations(%{"version" => 1, "entities" => entities} = caps) when map_size(caps) == 2 and is_map(entities) do
    if Enum.all?(entities, &valid_declaration?/1),
      do: {:ok, entities},
      else: {:error, :provider_unavailable}
  end

  def declarations(_), do: {:error, :provider_unavailable}

  defp valid_declaration?({entity, %{"fields" => fields, "history" => history} = declaration})
       when is_map_key(@fields, entity) and is_list(fields) and is_boolean(history) and map_size(declaration) == 2 do
    @required -- fields == [] and fields -- Map.fetch!(@fields, entity) == []
  end

  defp valid_declaration?(_), do: false

  def select_fields(entities, %{"entity" => entity, "history" => history, "filters" => filters, "aggregate" => aggregate}) do
    with %{"fields" => fields, "history" => supported} <- entities[entity],
         true <- not history or supported,
         true <- Enum.all?(filters, &(required_field(&1["field"]) in fields)),
         true <- is_nil(aggregate) or aggregate["group_by"] in fields do
      {:ok, fields}
    else
      _ -> {:error, :provider_unsupported}
    end
  end

  defp required_field(field) when field in ["source_kind", "source_id"], do: "sources"
  defp required_field(field), do: field

  def validate_page(
        %{"version" => 1, "rows" => rows, "snapshot" => snapshot, "has_more" => more} = page,
        %{"limit" => limit, "aggregate" => aggregate},
        fields
      )
      when map_size(page) == 4 and is_list(rows) and is_boolean(more) and length(rows) <= limit do
    if id?(snapshot) and (not more or length(rows) == limit) and
         Enum.all?(rows, &valid_row?(&1, aggregate, fields)),
       do: {:ok, page},
       else: {:error, :invalid_provider_response}
  end

  def validate_page(_, _, _), do: {:error, :invalid_provider_response}

  defp valid_row?(row, nil, fields) when is_map(row) do
    Map.keys(row) -- fields == [] and Enum.all?(@required, &Map.has_key?(row, &1)) and
      Enum.all?(row, fn {key, value} -> valid_value?(key, value) end)
  end

  defp valid_row?(row, %{"group_by" => group, "alias" => key}, _) when map_size(row) == 2 do
    Map.has_key?(row, group) and valid_value?(group, row[group]) and is_integer(row[key]) and
      row[key] in 0..9_223_372_036_854_775_807
  end

  defp valid_row?(_, _, _), do: false

  defp valid_value?(field, nil), do: field not in @required
  defp valid_value?(field, value) when field in ["id", "case_id", "device_uid"], do: id?(value)
  defp valid_value?("revision", value), do: revision?(value)
  defp valid_value?("confidence", value), do: is_number(value) and value >= 0 and value <= 1
  defp valid_value?("shadow", value), do: is_boolean(value)

  defp valid_value?("updated_at", value), do: text?(value, 40) and match?({:ok, _, 0}, DateTime.from_iso8601(value))

  defp valid_value?("sources", value), do: is_list(value) and length(value) <= 32 and Enum.all?(value, &source?/1)

  defp valid_value?("reasons", value), do: is_list(value) and length(value) <= 16 and Enum.all?(value, &text?(&1, 1024))

  defp valid_value?(key, value) when key in ["summary", "basis", "follow_up"], do: text?(value, 4096)

  defp valid_value?(_, value), do: text?(value, 256)

  defp source?(%{"source_kind" => kind, "source_id" => id, "source_revision" => revision} = source)
       when map_size(source) == 3, do: id?(kind) and id?(id) and revision?(revision)

  defp source?(_), do: false

  defp id?(id), do: is_binary(id) and byte_size(id) in 1..256 and Regex.match?(~r/\A[!-~]+\z/, id)
  defp revision?(value), do: is_integer(value) and value in 1..9_223_372_036_854_775_807

  defp text?(value, max), do: is_binary(value) and byte_size(value) <= max and String.valid?(value)
end

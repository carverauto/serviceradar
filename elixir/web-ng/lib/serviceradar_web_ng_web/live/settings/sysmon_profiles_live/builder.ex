defmodule ServiceRadarWebNGWeb.Settings.SysmonProfilesLive.Builder do
  @moduledoc false

  alias ServiceRadar.Inventory.DeviceHostnameRdns
  alias ServiceRadar.SysmonProfiles.Targeting

  # Offer only scalar comparisons the compiler enforces. More complex
  # selectors (e.g. lists and tag keys) remain editable as plain SRQL.
  @fields ~w(hostname ip uid mac gateway_id agent_id vendor_name type type_id
             is_active is_managed is_available is_compliant is_trusted source_retired)
  @contains_fields ~w(hostname ip)

  def fields, do: @fields
  def contains?(field), do: field in @contains_fields
  def empty_filter, do: %{"field" => "hostname", "op" => "contains", "value" => ""}
  def default_builder_state, do: %{"filters" => [empty_filter()]}

  def parse_target_query_to_builder(nil), do: {default_builder_state(), true}

  def parse_target_query_to_builder(query) when is_binary(query) do
    if String.trim(query) == "" do
      {default_builder_state(), true}
    else
      parse_selector(query)
    end
  end

  defp parse_selector(query) do
    with {:ok, normalized} <- Targeting.validate(query),
         ["in:devices" | tokens] when tokens != [] <- DeviceHostnameRdns.srql_tokens(normalized),
         filters = Enum.map(tokens, &parse_filter/1),
         false <- Enum.any?(filters, &is_nil/1) do
      {%{"filters" => filters}, true}
    else
      _ -> {default_builder_state(), false}
    end
  end

  defp parse_filter(token) do
    case String.split(token, ":", parts: 2) do
      [field, value] when field in @fields ->
        scalar_filter(field, value)

      _ ->
        nil
    end
  end

  defp scalar_filter(field, value) do
    cond do
      String.starts_with?(value, ["(", "["]) ->
        nil

      String.contains?(value, "%") and not contains?(field) ->
        nil

      String.starts_with?(value, "%") and String.ends_with?(value, "%") ->
        %{"field" => field, "op" => "contains", "value" => String.trim(value, "%")}

      true ->
        %{"field" => field, "op" => "equals", "value" => value}
    end
  end

  def update_builder(builder, params) do
    filters =
      params
      |> Map.get("filters", builder["filters"])
      |> ordered_filters()
      |> Enum.map(&normalize_filter/1)

    Map.put(builder, "filters", filters)
  end

  defp ordered_filters(filters) when is_list(filters), do: filters

  defp ordered_filters(filters) when is_map(filters) do
    filters
    |> Enum.sort_by(fn {index, _} -> Integer.parse(to_string(index)) end)
    |> Enum.map(&elem(&1, 1))
  end

  defp normalize_filter(filter) do
    field = filter["field"]
    op = if contains?(field) and filter["op"] == "contains", do: "contains", else: "equals"
    %{"field" => field, "op" => op, "value" => filter["value"] || ""}
  end

  def build_target_query(builder) do
    builder
    |> Map.fetch!("filters")
    |> Enum.map(&build_filter_token/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp build_filter_token(%{"field" => field, "op" => op, "value" => value}) do
    case String.trim(value) do
      "" -> nil
      text when op == "contains" -> "#{field}:#{quote_spaces("%#{text}%")}"
      text -> "#{field}:#{quote_spaces(text)}"
    end
  end

  defp quote_spaces(value) do
    if String.contains?(value, " ") and not String.starts_with?(value, ["\"", "'"]) do
      Jason.encode!(value)
    else
      value
    end
  end
end

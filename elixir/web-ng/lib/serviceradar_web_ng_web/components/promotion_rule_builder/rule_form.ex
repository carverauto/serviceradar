defmodule ServiceRadarWebNGWeb.Components.PromotionRuleBuilder.RuleForm do
  @moduledoc false
  import Phoenix.Component, only: [to_form: 2]

  def build_form(params) do
    data = %{
      "name" => params["name"] || "",
      "body_contains" => params["body_contains"] || "",
      "body_contains_enabled" => to_boolean(params["body_contains_enabled"], false),
      "severity_text" => params["severity_text"] || "",
      "severity_enabled" => to_boolean(params["severity_enabled"], false),
      "service_name" => params["service_name"] || "",
      "service_name_enabled" => to_boolean(params["service_name_enabled"], false),
      "attribute_key" => params["attribute_key"] || "",
      "attribute_value" => params["attribute_value"] || "",
      "attribute_enabled" => to_boolean(params["attribute_enabled"], false),
      "auto_alert" => to_boolean(params["auto_alert"], false),
      "parsed_attributes" => params["parsed_attributes"] || %{}
    }

    to_form(data, as: :rule)
  end

  def form_to_map(form) do
    %{
      "name" => form[:name].value,
      "body_contains" => form[:body_contains].value,
      "body_contains_enabled" => form[:body_contains_enabled].value,
      "severity_text" => form[:severity_text].value,
      "severity_enabled" => form[:severity_enabled].value,
      "service_name" => form[:service_name].value,
      "service_name_enabled" => form[:service_name_enabled].value,
      "attribute_key" => form[:attribute_key].value,
      "attribute_value" => form[:attribute_value].value,
      "attribute_enabled" => form[:attribute_enabled].value,
      "auto_alert" => form[:auto_alert].value,
      "parsed_attributes" => form[:parsed_attributes].value
    }
  end

  def normalize_checkbox_params(params, existing_form) do
    # Checkboxes only send values when checked, so we need to handle unchecked state
    %{
      "name" => params["name"] || "",
      "body_contains" => params["body_contains"] || "",
      "body_contains_enabled" => params["body_contains_enabled"] == "true",
      "severity_text" => params["severity_text"] || "",
      "severity_enabled" => params["severity_enabled"] == "true",
      "service_name" => params["service_name"] || "",
      "service_name_enabled" => params["service_name_enabled"] == "true",
      "attribute_key" => params["attribute_key"] || "",
      "attribute_value" => params["attribute_value"] || "",
      "attribute_enabled" => params["attribute_enabled"] == "true",
      "auto_alert" => params["auto_alert"] == "true",
      "parsed_attributes" => existing_form[:parsed_attributes].value
    }
  end

  defp to_boolean(true, _default), do: true
  defp to_boolean(false, _default), do: false
  defp to_boolean("true", _default), do: true
  defp to_boolean("false", _default), do: false
  defp to_boolean(_, default), do: default

  def has_enabled_condition?(params) do
    params["body_contains_enabled"] or
      params["severity_enabled"] or
      params["service_name_enabled"] or
      params["attribute_enabled"]
  end

  def build_match_map(params) do
    %{}
    |> maybe_add_body_contains(params)
    |> maybe_add_severity(params)
    |> maybe_add_service_name(params)
    |> maybe_add_attribute_equals(params)
  end

  defp maybe_add_body_contains(match, params) do
    if params["body_contains_enabled"] and has_value?(params["body_contains"]) do
      Map.put(match, "body_contains", params["body_contains"])
    else
      match
    end
  end

  defp maybe_add_severity(match, params) do
    if params["severity_enabled"] and has_value?(params["severity_text"]) do
      Map.put(match, "severity_text", params["severity_text"])
    else
      match
    end
  end

  defp maybe_add_service_name(match, params) do
    if params["service_name_enabled"] and has_value?(params["service_name"]) do
      Map.put(match, "service_name", params["service_name"])
    else
      match
    end
  end

  defp maybe_add_attribute_equals(match, params) do
    if params["attribute_enabled"] and has_value?(params["attribute_key"]) and
         has_value?(params["attribute_value"]) do
      Map.put(match, "attribute_equals", %{params["attribute_key"] => params["attribute_value"]})
    else
      match
    end
  end

  defp has_value?(nil), do: false
  defp has_value?(value) when is_binary(value), do: String.trim(value) != ""
  defp has_value?(_), do: false

  def build_event_map(params) do
    if params["auto_alert"] do
      %{"alert" => true}
    else
      %{}
    end
  end

  def build_preview_query(form) do
    filters = []

    filters =
      if form[:body_contains_enabled].value and
           String.trim(form[:body_contains].value || "") != "" do
        escaped = escape_srql_value(form[:body_contains].value)
        ["body:\"%#{escaped}%\"" | filters]
      else
        filters
      end

    filters =
      if form[:severity_enabled].value and String.trim(form[:severity_text].value || "") != "" do
        escaped = escape_srql_value(form[:severity_text].value)
        ["severity_text:\"%#{escaped}%\"" | filters]
      else
        filters
      end

    filters =
      if form[:service_name_enabled].value and String.trim(form[:service_name].value || "") != "" do
        escaped = escape_srql_value(form[:service_name].value)
        ["service_name:\"#{escaped}\"" | filters]
      else
        filters
      end

    base = "in:logs"
    time_filter = "time:last_1h"

    [base, time_filter | filters]
    |> Enum.join(" ")
    |> Kernel.<>(" limit:10")
  end

  defp escape_srql_value(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end

  defp escape_srql_value(other), do: to_string(other)

  def stringify(value) when is_binary(value), do: value
  def stringify(value) when is_number(value), do: to_string(value)
  def stringify(value) when is_boolean(value), do: to_string(value)
  def stringify(value), do: inspect(value)
end

defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Form do
  @moduledoc false
  import Phoenix.Component

  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Predicate

  # A LiveView form posts indexed rows as a map keyed by string index; ordering
  # is restored numerically rather than trusting map order.
  def indexed_rows(nil, current), do: current

  def indexed_rows(rows, _current) when is_map(rows) do
    rows
    |> Enum.sort_by(fn {index, _row} -> integer_or_nil(index) || 0 end)
    |> Enum.map(fn {_index, row} -> normalize_row(row) end)
  end

  def indexed_rows(rows, _current) when is_list(rows), do: Enum.map(rows, &normalize_row/1)
  def indexed_rows(_rows, current), do: current

  defp normalize_row(%{} = row) do
    %{
      "field" => to_string(Map.get(row, "field", "")),
      "operator" => to_string(Map.get(row, "operator", "equals")),
      "value" => to_string(Map.get(row, "value", ""))
    }
  end

  defp normalize_row(_row), do: Predicate.blank_row()

  def update_rows(socket, fun) do
    cond do
      socket.assigns.route_form ->
        assign(socket, :route_form, Map.update!(socket.assigns.route_form, :rows, fun))

      socket.assigns.silence_form ->
        assign(socket, :silence_form, Map.update!(socket.assigns.silence_form, :rows, fun))

      true ->
        socket
    end
  end

  def predicate_error({:unknown_field, field}) do
    "#{field} is not a matchable field. Only the published route field set resolves at dispatch time."
  end

  def predicate_error({:unknown_operator, operator}) do
    "#{operator} is not a supported operator."
  end

  def predicate_error(:invalid_combinator), do: "Choose ALL or ANY to combine the conditions."
  def predicate_error(reason), do: error_message(reason)

  def scope_user_id(%{user: %{id: id}}), do: id
  def scope_user_id(_scope), do: nil

  def scope_user_label(%{user: %{email: email}}) when is_binary(email), do: email
  def scope_user_label(_scope), do: nil

  def put_if(map, _key, nil), do: map
  def put_if(map, key, value), do: Map.put(map, key, value)

  def blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def blank_to_nil(value), do: value

  def integer_or_nil(value) when is_integer(value), do: value

  def integer_or_nil(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> int
      _other -> nil
    end
  end

  def integer_or_nil(_value), do: nil

  def integer_or_default(value, default), do: integer_or_nil(value) || default

  def stringify(nil), do: ""
  def stringify(value) when is_binary(value), do: value
  def stringify(value), do: to_string(value)

  def truthy?(value), do: value in [true, "true", "1", "on", "yes"]

  def error_message(%Ash.Error.Invalid{} = error) do
    error
    |> Map.get(:errors, [])
    |> Enum.map_join("; ", &ash_error_message/1)
    |> case do
      "" -> "the change was rejected"
      message -> message
    end
  end

  def error_message(%Ash.Error.Forbidden{}), do: "you are not authorized to make that change"
  def error_message(reason) when is_binary(reason), do: reason

  def error_message(reason) when is_atom(reason), do: reason |> to_string() |> String.replace("_", " ")

  def error_message(reason), do: inspect(reason)

  defp ash_error_message(%{field: field, message: message}) when not is_nil(field) do
    "#{field} #{message}"
  end

  defp ash_error_message(%{message: message}) when is_binary(message), do: message

  defp ash_error_message(error) do
    if is_exception(error), do: Exception.message(error), else: inspect(error)
  end
end

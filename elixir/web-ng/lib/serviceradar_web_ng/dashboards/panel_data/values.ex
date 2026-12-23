defmodule ServiceRadarWebNG.Dashboards.PanelData.Values do
  @moduledoc "Reads, orders and prints the values in a dashboard panel's rows."

  @missing "\u2014"
  @success ~w(ok up true healthy online available ready success)
  @warning ~w(warn warning degraded partial)
  @error ~w(fail failed false down critical error offline unavailable)

  @doc "`value` as a number, or nil."
  @spec numeric(term()) :: float() | nil
  def numeric(value) when is_integer(value), do: value * 1.0
  def numeric(value) when is_float(value), do: value

  def numeric(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {number, ""} -> number
      _ -> nil
    end
  end

  def numeric(_value), do: nil

  @doc """
  The sample a chart draws for `field` in `row`. A null is `{:ok, nil}`; no
  field, a field the row lacks, or a value that is not a number is `:error`.
  """
  @spec sample(map(), String.t() | nil) :: {:ok, float() | nil} | :error
  def sample(_row, nil), do: :error

  def sample(row, field) do
    case Map.fetch(row, field) do
      {:ok, value} when value in [nil, ""] -> {:ok, nil}
      {:ok, value} when is_boolean(value) -> {:ok, if(value, do: 1.0, else: 0.0)}
      {:ok, value} -> value |> numeric() |> sample_result()
      :error -> :error
    end
  end

  defp sample_result(nil), do: :error
  defp sample_result(number), do: {:ok, number}

  @doc "The text of a value in a stat or a table."
  @spec format(term()) :: String.t()
  def format(%DateTime{} = value), do: DateTime.to_iso8601(value)
  def format(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  def format(value) when is_binary(value), do: value
  def format(value) when is_integer(value), do: Integer.to_string(value)
  def format(value) when is_float(value), do: :erlang.float_to_binary(value, decimals: 2)
  def format(value) when is_boolean(value), do: to_string(value)
  def format(nil), do: ""
  def format(value), do: inspect(value)

  @doc "The text of a value in a chart: whole numbers without decimals, a dash when there is none."
  @spec label(term()) :: String.t()
  def label(value) when value in [nil, ""], do: @missing
  def label(value) when is_number(value), do: value |> whole() |> format()

  def label(value), do: value |> plain() |> format()

  @doc "A float without a fraction as an integer; other numbers and nil unchanged."
  @spec whole(number() | nil) :: number() | nil
  def whole(value) when is_float(value) and value == trunc(value), do: trunc(value)
  def whole(value), do: value

  @doc "A value as a single JSON string, number, boolean or null."
  @spec plain(term()) :: String.t() | number() | boolean() | nil
  def plain(value) when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value), do: value

  def plain(value) when is_struct(value, DateTime) or is_struct(value, NaiveDateTime), do: instant(value)
  def plain(value) when is_struct(value), do: format(value)
  def plain(value) when is_map(value) or is_list(value), do: json(value)
  def plain(value), do: format(value)

  @spec json(map() | list()) :: String.t()
  def json(value) do
    case Jason.encode(value) do
      {:ok, encoded} -> encoded
      _ -> inspect(value)
    end
  end

  @doc "`value` as an ISO-8601 UTC instant, or nil when it is not a time. Times without a zone are UTC."
  @spec instant(term()) :: String.t() | nil
  def instant(%DateTime{} = value), do: value |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601()
  def instant(%NaiveDateTime{} = value), do: value |> DateTime.from_naive!("Etc/UTC") |> instant()
  def instant(%Date{} = value), do: value |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> instant()

  def instant(value) when is_binary(value) do
    case parse_time(value) do
      nil -> nil
      time -> instant(time)
    end
  end

  def instant(_value), do: nil

  @doc "Orders times of any shape; what is not a time comes last."
  @spec time_order(term()) :: {0 | 1, term()}
  def time_order(%DateTime{} = value), do: {0, DateTime.to_unix(value, :microsecond)}
  def time_order(%NaiveDateTime{} = value), do: value |> DateTime.from_naive!("Etc/UTC") |> time_order()
  def time_order(%Date{} = value), do: value |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> time_order()
  def time_order(value) when is_number(value), do: {0, value}

  def time_order(value) when is_binary(value) do
    case parse_time(value) do
      nil -> {1, 0}
      time -> time_order(time)
    end
  end

  def time_order(_value), do: {1, 0}

  defp parse_time(value) do
    with {:error, _reason} <- DateTime.from_iso8601(value),
         {:error, _reason} <- NaiveDateTime.from_iso8601(value),
         {:error, _reason} <- Date.from_iso8601(value) do
      nil
    else
      {:ok, datetime, _offset} -> datetime
      {:ok, time} -> time
    end
  end

  @doc "What a status word means, such as `:error` for \"down\"."
  @spec status_tone(term()) :: :success | :warning | :error | :neutral
  def status_tone(value) do
    word = value |> format() |> String.downcase()

    cond do
      word in @success -> :success
      word in @warning -> :warning
      word in @error -> :error
      true -> :neutral
    end
  end
end

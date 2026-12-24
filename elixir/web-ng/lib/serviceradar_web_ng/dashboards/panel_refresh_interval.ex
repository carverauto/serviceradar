defmodule ServiceRadarWebNG.Dashboards.PanelRefreshInterval do
  @moduledoc """
  A panel's refresh interval in seconds: 0 for none, else 5 seconds to a day.

  Panels stored before the minimum existed may hold less. They are not refused:
  they reload at the minimum, and the panel editor shows them that way.
  """

  @min_seconds 5
  @max_seconds 86_400

  @spec min_seconds() :: pos_integer()
  def min_seconds, do: @min_seconds

  @spec max_seconds() :: pos_integer()
  def max_seconds, do: @max_seconds

  @doc """
  The interval a panel reloads at, 0 for none. A camera grid has none: it reads
  its own pages.
  """
  @spec for_panel(map()) :: non_neg_integer()
  def for_panel(%{visual_type: visual_type}) when visual_type in [:camera_grid, "camera_grid"], do: 0
  def for_panel(panel), do: panel |> Map.get(:refresh_interval_seconds) |> effective()

  @doc "A stored value as an interval that is allowed; 0 for one that is no interval."
  @spec effective(term()) :: non_neg_integer()
  def effective(seconds) when is_integer(seconds) and seconds > 0,
    do: seconds |> max(@min_seconds) |> min(@max_seconds)

  def effective(_seconds), do: 0

  @doc """
  A submitted value as an integer, 0 when empty. What is not a whole number is
  returned unchanged, so that `validate/1` refuses it.
  """
  @spec parse(term()) :: term()
  def parse(value) when is_binary(value) do
    value = String.trim(value)

    case Integer.parse(value) do
      {seconds, ""} -> seconds
      _ -> if value == "", do: 0, else: value
    end
  end

  def parse(value), do: value

  @spec validate(term()) :: :ok | {:error, {:invalid_refresh_interval_seconds, term(), pos_integer(), pos_integer()}}
  def validate(0), do: :ok
  def validate(value) when is_integer(value) and value in @min_seconds..@max_seconds, do: :ok
  def validate(value), do: {:error, {:invalid_refresh_interval_seconds, value, @min_seconds, @max_seconds}}
end

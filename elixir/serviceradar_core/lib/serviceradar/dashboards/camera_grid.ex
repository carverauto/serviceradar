defmodule ServiceRadar.Dashboards.CameraGrid do
  @moduledoc """
  The options of a `camera_grid` dashboard panel.

  The panel's query selects the cameras and must read `in:cameras`. Its
  `visual_config` holds the rest, every key optional:

    * `page_size` - tiles per page, one of `page_sizes/0`
    * `pinned_camera_ids` - ordered camera ids shown before the query's cameras,
      whether or not the query selects them
    * `tour_interval_seconds` - moves to the next page after this long; absent
      means no tour
    * `show_offline` - whether offline cameras occupy tiles

  The panel editor, definition import and solution packs all validate with
  `validate/2`.
  """

  @page_sizes [1, 2, 4, 8, 9, 16, 25, 32, 36, 49, 64]
  @default_page_size 16
  @tour_seconds 10..3600
  # SRQL accepts at most this many values in one list filter.
  @max_pins 200
  @entities ~w(camera cameras camera_source camera_sources)

  # One token: quoted spans and parenthesised lists keep their whitespace.
  @token ~r/(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\((?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^)])*\)|\S)+/su

  @type settings :: %{
          page_size: pos_integer(),
          pinned_camera_ids: [String.t()],
          tour_interval_seconds: pos_integer() | nil,
          show_offline: boolean()
        }

  @spec page_sizes() :: [pos_integer()]
  def page_sizes, do: @page_sizes

  @doc "The shortest and longest tour interval, in seconds."
  @spec tour_seconds() :: Range.t()
  def tour_seconds, do: @tour_seconds

  @doc "The options of a valid `visual_config`, with defaults filled in."
  @spec settings(map()) :: settings()
  def settings(config) when is_map(config) do
    %{
      page_size: Map.get(config, "page_size") || @default_page_size,
      pinned_camera_ids: Map.get(config, "pinned_camera_ids") || [],
      tour_interval_seconds: Map.get(config, "tour_interval_seconds"),
      show_offline: Map.get(config, "show_offline") != false
    }
  end

  @doc "Checks a panel's query and `visual_config`; the error is a readable message."
  @spec validate(term(), term()) :: :ok | {:error, String.t()}
  def validate(query, config) when is_binary(query) do
    with :ok <- validate_query(query), do: validate_config(config || %{})
  end

  def validate(_query, _config), do: {:error, "a camera grid needs an in:cameras query"}

  @doc "Whether `query` reads cameras."
  @spec camera_query?(term()) :: boolean()
  def camera_query?(query) when is_binary(query) do
    case for {key, entity} <- tokens(query), String.downcase(key) == "in", do: entity do
      [entity] -> String.downcase(entity) in @entities
      _none_or_several -> false
    end
  end

  def camera_query?(_query), do: false

  @doc "The query's `key:value` tokens in order, keys and values as written."
  @spec tokens(String.t()) :: [{String.t(), String.t()}]
  def tokens(query) do
    @token
    |> Regex.scan(query)
    |> Enum.map(fn [token] ->
      case String.split(token, ":", parts: 2) do
        [key, value] -> {key, value}
        [word] -> {word, ""}
      end
    end)
  end

  defp validate_query(query) do
    cond do
      not camera_query?(query) ->
        {:error, "a camera grid's query must be in:cameras"}

      Enum.any?(tokens(query), fn {key, _value} ->
        String.downcase(key) in ["stats", "rollup_stats"]
      end) ->
        {:error, "a camera grid's query must select cameras, not statistics"}

      true ->
        :ok
    end
  end

  defp validate_config(config) when is_map(config) do
    with :ok <- validate_page_size(config["page_size"]),
         :ok <- validate_pins(config["pinned_camera_ids"]),
         :ok <- validate_tour(config["tour_interval_seconds"]) do
      validate_show_offline(config["show_offline"])
    end
  end

  defp validate_config(_config), do: {:error, "camera grid options must be an object"}

  defp validate_page_size(size) when is_nil(size) or size in @page_sizes, do: :ok

  defp validate_page_size(_size),
    do: {:error, "page_size must be one of #{Enum.join(@page_sizes, ", ")}"}

  defp validate_pins(nil), do: :ok

  defp validate_pins(ids) when is_list(ids) do
    cond do
      length(ids) > @max_pins ->
        {:error, "pinned_camera_ids holds at most #{@max_pins} cameras"}

      not Enum.all?(ids, &camera_id?/1) ->
        {:error, "pinned_camera_ids must be camera ids"}

      Enum.uniq(ids) != ids ->
        {:error, "pinned_camera_ids names a camera twice"}

      true ->
        :ok
    end
  end

  defp validate_pins(_ids), do: {:error, "pinned_camera_ids must be a list of camera ids"}

  # Only the canonical form, which is how SRQL returns and compares ids.
  defp camera_id?(id), do: is_binary(id) and Ecto.UUID.cast(id) == {:ok, id}

  defp validate_tour(nil), do: :ok
  defp validate_tour(seconds) when is_integer(seconds) and seconds in @tour_seconds, do: :ok

  defp validate_tour(_seconds) do
    first..last//_ = @tour_seconds
    {:error, "tour_interval_seconds must be a whole number from #{first} to #{last}"}
  end

  defp validate_show_offline(value) when is_nil(value) or is_boolean(value), do: :ok
  defp validate_show_offline(_value), do: {:error, "show_offline must be true or false"}
end

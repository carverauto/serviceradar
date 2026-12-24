defmodule ServiceRadarWebNGWeb.CameraGrid.Pager do
  @moduledoc """
  Reads a camera grid one page at a time through SRQL, as the viewer.

  Pinned cameras come first, in the panel's order, followed by the query's other
  cameras in the query's order. The pins are excluded from the query itself, so
  no camera is on two pages, and SRQL leaves out every camera the viewer may not
  view, pinned or not. A page costs one query for its own cameras; the first
  page, and any later page that shows pins, also reads which pins the viewer may
  see now.

  Later pages follow SRQL's opaque cursors. The cursor of each page reached so
  far is kept, so the grid can go back and can read its current page again.
  """

  alias ServiceRadar.Dashboards.CameraGrid

  @unavailable_statuses "offline,unavailable,disabled,missing"

  defstruct [:query, :settings, pins: [], cursors: %{}]

  @type t :: %__MODULE__{
          query: String.t(),
          settings: CameraGrid.settings(),
          pins: [String.t()],
          cursors: %{non_neg_integer() => String.t()}
        }
  @type page :: %{index: non_neg_integer(), camera_ids: [String.t()], more?: boolean()}

  @spec new(String.t(), CameraGrid.settings()) :: t()
  def new(query, settings), do: %__MODULE__{query: query, settings: settings}

  @doc """
  Reads page `index`, which must be the first page or at most one past a page
  already read. A page past the last camera is the first page: that is how a
  tour wraps. A changed list of pins moves every later page, so the cursors read
  with the old list are dropped. `more?` says whether another page may follow.
  """
  @spec load(t(), non_neg_integer(), term()) :: {:ok, t(), page()} | {:error, term()}
  def load(%__MODULE__{} = pager, 0, scope) do
    with {:ok, pins} <- viewable_pins(pager, scope), do: read_page(%{pager | pins: pins, cursors: %{}}, 0, scope)
  end

  def load(%__MODULE__{} = pager, index, scope) when index > 0 do
    with {:ok, pager} <- refresh_pins(pager, index, scope),
         {:ok, pager, %{camera_ids: []}} <- read_page(pager, index, scope) do
      load(pager, 0, scope)
    end
  end

  defp refresh_pins(%{pins: pins, settings: %{page_size: size}} = pager, index, scope) do
    if index * size < length(pins) do
      case viewable_pins(pager, scope) do
        {:ok, ^pins} -> {:ok, pager}
        {:ok, changed} -> {:ok, %{pager | pins: changed, cursors: %{}}}
        {:error, reason} -> {:error, reason}
      end
    else
      {:ok, pager}
    end
  end

  defp read_page(%{pins: pins, settings: %{page_size: size}} = pager, index, scope) do
    pinned = Enum.slice(pins, index * size, size)
    first_unpinned_page = div(length(pins), size)

    cond do
      index < first_unpinned_page ->
        {:ok, pager, %{index: index, camera_ids: pinned, more?: true}}

      index > first_unpinned_page and not is_map_key(pager.cursors, index) ->
        {:ok, pager, %{index: index, camera_ids: [], more?: false}}

      true ->
        opts = %{limit: size - length(pinned), cursor: pager.cursors[index]}

        with {:ok, ids, next} <- run(unpinned_query(pager), opts, scope) do
          cursors = if next, do: Map.put(pager.cursors, index + 1, next), else: Map.delete(pager.cursors, index + 1)
          {:ok, %{pager | cursors: cursors}, %{index: index, camera_ids: pinned ++ ids, more?: next != nil}}
        end
    end
  end

  defp viewable_pins(%{settings: %{pinned_camera_ids: []}}, _scope), do: {:ok, []}

  defp viewable_pins(%{settings: %{pinned_camera_ids: ids} = settings}, scope) do
    query = Enum.join(["in:cameras", "id:(#{Enum.join(ids, ",")})" | availability_filter(settings)], " ")

    with {:ok, found, _next} <- run(query, %{limit: length(ids)}, scope) do
      {:ok, Enum.filter(ids, &(&1 in found))}
    end
  end

  # The grid's own filters go first, so an unclosed quote in the panel's query
  # cannot swallow them. A limit in it means nothing here: the page sets it.
  defp unpinned_query(%{query: query, pins: pins, settings: settings}) do
    tokens =
      for {key, _value} = token <- CameraGrid.tokens(query), String.downcase(key) not in ["in", "limit"], do: token

    not_pinned = if pins == [], do: [], else: ["!id:(#{Enum.join(pins, ",")})"]

    ["in:cameras"]
    |> Enum.concat(not_pinned)
    |> Enum.concat(availability_filter(settings))
    |> Enum.concat(for {key, value} <- tokens, do: "#{key}:#{value}")
    |> Enum.concat(sort_tie_breaker(tokens))
    |> Enum.join(" ")
  end

  defp availability_filter(%{show_offline: true}), do: []
  defp availability_filter(%{show_offline: false}), do: ["!availability_status:(#{@unavailable_statuses})"]

  # SRQL's default camera order ends with the id. A sort in the query does not,
  # and cameras that compare equal could then repeat on, or miss, the next page.
  defp sort_tie_breaker(tokens) do
    fields =
      for {key, value} <- tokens,
          String.downcase(key) in ["sort", "order"],
          clause <- String.split(value, ","),
          do: clause |> String.split(":", parts: 2) |> hd() |> String.trim() |> String.downcase()

    if fields == [] or "id" in fields, do: [], else: ["sort:id:asc"]
  end

  defp run(query, opts, scope) do
    srql = Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)

    case srql.query(query, Map.put(opts, :scope, scope)) do
      {:ok, %{"results" => rows} = response} ->
        {:ok, for(%{"id" => id} <- rows, do: id), get_in(response, ["pagination", "next_cursor"])}

      {:ok, _response} ->
        {:error, :unexpected_response}

      {:error, reason} ->
        {:error, reason}
    end
  end
end

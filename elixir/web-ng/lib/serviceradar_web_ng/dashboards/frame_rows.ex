defmodule ServiceRadarWebNG.Dashboards.FrameRows do
  @moduledoc """
  The rows of one package frame for the mobile apps.

  The frame runs through the JSON path of `FrameRunner` even when the web version
  asks for Arrow: only that path unwraps, projects and pages the rows.
  """

  alias ServiceRadarWebNG.Dashboards.FrameRunner
  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNG.SRQL.Provider

  @error_codes %{
    "forbidden" => :forbidden,
    "starrocks_required" => :starrocks_required,
    "query_failed" => :query_failed
  }

  @provider_max_rows 100

  @type t :: %{rows: [map()], truncated: boolean(), viz: map() | nil}
  @type error :: :forbidden | :starrocks_required | :query_failed

  @doc """
  Runs `frame`, whose query already has its filters and time range.

  `truncated` says that the frame has more rows than its limit, or that not all
  of them could be read. `opts` are those of `FrameRunner.run/3`.
  """
  @spec load(map(), term(), keyword()) :: {:ok, t()} | {:error, error()}
  def load(frame, scope, opts \\ []) do
    limit = frame["limit"] || FrameRunner.default_limit()
    provider? = frame["query"] |> EntityAccess.extract_entity() |> Provider.entity?()
    # One row more than the limit shows whether rows are missing. A provider refuses more
    # than 100 rows, but its next cursor says the same.
    asked = if provider?, do: min(limit, @provider_max_rows), else: limit + 1
    frame = Map.merge(frame, %{"encoding" => "json_rows", "limit" => asked})

    case FrameRunner.run([frame], scope, opts) do
      [%{"status" => "error", "error_code" => code}] ->
        {:error, Map.fetch!(@error_codes, code)}

      # The answer was not a list of rows.
      [%{"raw" => _response}] ->
        {:error, :query_failed}

      [%{"results" => rows} = result] ->
        more? = provider? and is_binary(result["pagination"]["next_cursor"])

        {:ok,
         %{
           rows: Enum.take(rows, limit),
           truncated: more? or length(rows) > limit or result["truncated"] == true,
           viz: result["viz"]
         }}
    end
  end
end

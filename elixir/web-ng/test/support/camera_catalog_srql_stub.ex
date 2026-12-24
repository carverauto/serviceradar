defmodule ServiceRadarWebNG.TestSupport.CameraCatalogSRQLStub do
  @moduledoc """
  An SRQL module over an invented camera list, for tests of code that pages
  `in:cameras`. It answers the id and availability filters and pages by an
  opaque cursor, as SRQL does: `next_cursor` is present whenever a page is full.

  `install/1` registers it and the cameras the caller may view, and sends every
  query to the calling test as `{:srql, query, opts}`.
  """

  def install(cameras) do
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__)
    Application.put_env(:serviceradar_web_ng, :camera_catalog_srql_stub, {self(), cameras})
  end

  @doc "`count` cameras in name order; `offline` lists the numbers of the offline ones."
  def cameras(count, offline \\ []) do
    for n <- 1..count//1 do
      %{
        "id" => camera_id(n),
        "display_name" => "Camera #{n}",
        "availability_status" => if(n in offline, do: "offline", else: "available")
      }
    end
  end

  def camera_id(n), do: "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")

  def query(query, opts) do
    {test, cameras} = Application.fetch_env!(:serviceradar_web_ng, :camera_catalog_srql_stub)
    send(test, {:srql, query, opts})

    offset = if cursor = opts[:cursor], do: cursor |> String.trim_leading("cursor-") |> String.to_integer(), else: 0
    rows = cameras |> Enum.filter(&selected?(&1, query)) |> Enum.slice(offset, opts.limit)
    next = if length(rows) == opts.limit, do: "cursor-#{offset + opts.limit}"

    {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => next}}}
  end

  defp selected?(camera, query) do
    wanted = list(query, ~r/(?:^|\s)id:\(([^)]*)\)/)
    unwanted = list(query, ~r/\s!id:\(([^)]*)\)/) || []
    hidden = list(query, ~r/\s!availability_status:\(([^)]*)\)/) || []

    (is_nil(wanted) or camera["id"] in wanted) and camera["id"] not in unwanted and
      camera["availability_status"] not in hidden
  end

  defp list(query, pattern) do
    case Regex.run(pattern, query) do
      [_match, values] -> String.split(values, ",")
      nil -> nil
    end
  end
end

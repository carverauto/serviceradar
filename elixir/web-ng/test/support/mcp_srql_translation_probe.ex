defmodule ServiceRadarWebNG.TestSupport.McpSRQLTranslationProbe do
  @moduledoc false

  @behaviour ServiceRadarWebNG.SRQLBehaviour

  alias ServiceRadarSRQL.Native

  @projected_row %{
    "id" => "00000000-0000-4000-8000-000000000001",
    "message" => "synthetic projected row",
    "resource_context" => %{
      "version" => 1,
      "resolution" => "resolved",
      "subject" => %{"kind" => "device", "uid" => "sr:host01", "binding" => "direct"},
      "evidence" => %{
        "alerts" => %{"coverage" => "partial", "items" => [], "reasons" => ["deadline_exceeded"]}
      }
    }
  }

  def projected_row, do: @projected_row

  @impl true
  def query_request(%{"query" => query} = request) when is_binary(query) do
    with {:ok, json} <- Native.translate(query, request["limit"], request["cursor"], nil, nil),
         {:ok, %{"pagination" => pagination} = translation} <- Jason.decode(json) do
      results = if get_in(translation, ["read_model", "kind"]) == "resource_context", do: [@projected_row], else: []
      {:ok, %{"results" => results, "pagination" => pagination, "error" => nil}}
    end
  end

  def query_request(_request), do: {:error, :invalid_request}
end

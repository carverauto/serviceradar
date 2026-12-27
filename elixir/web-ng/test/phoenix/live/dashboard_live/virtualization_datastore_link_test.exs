defmodule ServiceRadarWebNGWeb.DashboardLive.VirtualizationDatastoreLinkTest do
  # Not async: the SRQL module is global application env.
  use ExUnit.Case, async: false

  alias ServiceRadarWebNGWeb.DashboardLive.Data

  @moduletag :db_free

  defmodule SRQLStub do
    @moduledoc false
    def query("in:virtualization_datastores", _opts) do
      {:ok,
       %{
         "results" => [
           %{"name" => "Lab A&B #2 + 100% spare", "used_bytes" => 95, "total_bytes" => 100},
           %{"name" => "<unassigned>", "used_bytes" => 90, "total_bytes" => 100}
         ]
       }}
    end

    def query(_query, _opts), do: {:ok, %{"results" => []}}
  end

  setup do
    previous = Application.fetch_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, SRQLStub)

    on_exit(fn ->
      case previous do
        {:ok, module} -> Application.put_env(:serviceradar_web_ng, :srql_module, module)
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)
  end

  test "a full datastore without a device links to a search for exactly its name" do
    %{virtualization_summary: %{pressure_items: items}} = Data.load_virtualization(nil)

    # Fullest first.
    assert Enum.map(items, &search_params(&1.href)) == [
             %{"q" => ~S|in:virtualization_datastores storage:("Lab A&B #2 + 100% spare")|},
             %{"q" => ~S|in:virtualization_datastores storage:("<unassigned>")|}
           ]
  end

  defp search_params(href) do
    assert %URI{path: "/devices", query: query, fragment: nil} = URI.parse(href)
    Plug.Conn.Query.decode(query)
  end
end

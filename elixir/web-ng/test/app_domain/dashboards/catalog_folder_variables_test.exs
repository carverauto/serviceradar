defmodule ServiceRadarWebNG.Dashboards.CatalogFolderVariablesTest do
  @moduledoc """
  The folder editor shows variables as `name=value` lines; whatever it renders
  must read back unchanged, or saving a renamed folder rewrites its values.
  """
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards.Catalog.Folders

  @moduletag :db_free

  test "the editor text reads back every value an import can store" do
    variables = %{
      "site" => "ORD",
      "padded" => "  T1 ",
      "lines" => "gate\nB12",
      "quoted" => ~s("west"),
      "empty" => ""
    }

    assert {:ok, ^variables} = variables |> Folders.format_variables() |> Folders.parse_variables()
  end

  test "typed lines keep their trimmed values" do
    assert {:ok, %{"site" => "ORD", "gate" => "B12"}} = Folders.parse_variables("site = ORD\n\n gate=B12 ")
  end
end

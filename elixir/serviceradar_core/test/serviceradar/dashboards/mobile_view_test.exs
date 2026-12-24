defmodule ServiceRadar.Dashboards.MobileViewTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Dashboards.Manifest
  alias ServiceRadar.Dashboards.MobileView

  @examples Path.expand("../../../../../contracts/dashboard/mobile-view", __DIR__)

  test "accepts every shared valid example and keeps its view as written" do
    for example <- examples("valid") do
      view = example["manifest"]["mobile_view"]

      assert {:ok, %Manifest{mobile_view: ^view}} = Manifest.from_map(example["manifest"]),
             example["name"]
    end
  end

  test "refuses every shared invalid example with one message about the broken value" do
    for example <- examples("invalid") do
      assert {:error, [message]} = Manifest.from_map(example["manifest"]), example["name"]

      assert String.starts_with?(message, example["error_path"] <> " "),
             "#{example["name"]}: #{message}"
    end
  end

  test "malformed values are refused instead of crashing the import" do
    manifest = example("valid", "totals-and-clustered-map")
    layer = ["mobile_view", "panels", Access.at(1), "layers", Access.at(0)]

    paths = [
      ["mobile_view"],
      ["mobile_view", "variables"],
      ["mobile_view", "panels"],
      ["mobile_view", "panels", Access.at(0)],
      ["mobile_view", "panels", Access.at(0), "frame"],
      ["mobile_view", "panels", Access.at(0), "data_binding"],
      ["mobile_view", "panels", Access.at(1), "layers"],
      layer
      | for(
          key <- ~w(id type frame where position fill_color_map radius_field cluster sheet),
          do: layer ++ [key]
        )
    ]

    for path <- paths, value <- [7, "X!", [7], %{"x_field" => [7]}] do
      assert {:error, [_ | _]} = Manifest.from_map(put_in(manifest, path, value)),
             inspect({path, value})
    end
  end

  # A manifest can hold many thousand entries; checking each would block the import.
  test "a list over its limit is refused without checking its entries" do
    manifest = example("valid", "totals-and-clustered-map")
    layer = ["mobile_view", "panels", Access.at(1), "layers", Access.at(0)]

    for path <- [
          ["mobile_view", "panels"],
          ["mobile_view", "panels", Access.at(1), "layers"],
          layer ++ ["cluster", "aggregate_fields"]
        ] do
      too_long = put_in(manifest, path, List.duplicate("unknown", 1_000))
      assert {:error, [message]} = Manifest.from_map(too_long)
      assert message =~ "1000 entries"
    end
  end

  test "an absent key is no mobile view" do
    manifest = Map.delete(example("valid", "minimal-map"), "mobile_view")
    assert {:ok, %Manifest{mobile_view: nil}} = Manifest.from_map(manifest)
  end

  describe "variables/2" do
    test "an instance setting replaces the default when it fits the variable's type" do
      manifest = stored(%{"type" => "integer", "default" => 5}, %{"type" => "string"})

      assert %{"site" => %{"default" => "20"}} = MobileView.variables(manifest, %{"site" => "20"})

      for unusable <- ["many", "", nil, ["20"], %{"value" => 20}] do
        assert %{"site" => %{"default" => 5}} =
                 MobileView.variables(manifest, %{"site" => unusable})
      end

      assert %{"site" => %{"default" => 5}} = MobileView.variables(manifest, nil)
    end

    test "the web's short type names are checked too" do
      for {type, unusable} <- [{"int", "2.5"}, {"float", "many"}, {"bool", "maybe"}] do
        manifest = stored(%{"type" => type, "default" => "kept"}, %{"type" => "string"})

        assert %{"site" => %{"default" => "kept"}} =
                 MobileView.variables(manifest, %{"site" => unusable})
      end
    end

    test "a setting that is not among the options stays selectable" do
      manifest = stored(%{"options" => ["SITE01"]}, %{"type" => "string"})

      assert %{"site" => %{"default" => "SITE02", "options" => ["SITE01", "SITE02"]}} =
               MobileView.variables(manifest, %{"site" => "SITE02"})
    end

    # Import refuses variables named like a private setting; this is the second barrier.
    test "a credential, an address or an undeclared setting is never used" do
      proxy = %{"auth" => %{"credential_setting" => "site"}}
      reference = %{"$ref" => "#/$defs/hidden"}
      definitions = %{"hidden" => %{"type" => "string", "secretRef" => true}}

      for manifest <- [
            stored(%{}, %{"type" => "string", "secretRef" => true}),
            stored(%{}, %{"type" => "string", "format" => "password"}),
            put_in(stored(%{}, reference), ["settings_schema", "$defs"], definitions),
            Map.put(stored(%{}, %{"type" => "string"}), "api_proxy", proxy),
            Map.put(stored(%{}, %{"type" => "string"}), "settings_schema", %{})
          ] do
        variables = MobileView.variables(manifest, %{"site" => "do-not-send"})
        refute inspect(variables) =~ "do-not-send"
      end
    end
  end

  defp stored(variable, property) do
    %{
      "mobile_view" => %{"variables" => %{"site" => variable}},
      "settings_schema" => %{"type" => "object", "properties" => %{"site" => property}}
    }
  end

  defp example(kind, name), do: Enum.find(examples(kind), &(&1["name"] == name))["manifest"]

  defp examples(kind) do
    files = Path.wildcard(Path.join([@examples, kind, "*.json"]))
    assert files != []
    Enum.map(files, &(&1 |> File.read!() |> Jason.decode!()))
  end
end

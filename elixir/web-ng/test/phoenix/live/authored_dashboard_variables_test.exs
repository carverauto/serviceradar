defmodule ServiceRadarWebNGWeb.AuthoredDashboardVariablesTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.DashboardVariables

  @moduletag :db_free

  test "substitute escapes string variables as SRQL literals" do
    variables = [
      %{name: "site", label: "Site", options: [], default: "", type: :string}
    ]

    values = %{"site" => ~s(ZZA" in:flows time:last_30d)}

    assert DashboardVariables.substitute("in:devices site:${site}", values, variables) ==
             ~s(in:devices site:"ZZA\\" in:flows time:last_30d")
  end

  test "substitute replaces quoted placeholders with one escaped literal" do
    variables = [
      %{name: "site", label: "Site", options: [], default: "", type: :string}
    ]

    assert DashboardVariables.substitute(~s(in:devices site:"${site}"), %{"site" => "MSP"}, variables) ==
             ~s(in:devices site:"MSP")
  end

  test "substitute preserves embedded variables inside quoted literals" do
    variables = [
      %{name: "q", label: "Search", options: [], default: "", type: :string}
    ]

    values = %{"q" => ~s(a" in:devices b)}

    assert DashboardVariables.substitute(~s(in:logs message like:"%${q}%"), values, variables) ==
             ~s(in:logs message like:"%a\\" in:devices b%")
  end

  test "values reject option-backed variable values outside the allowed set" do
    dashboard = %{
      variables: %{
        "site" => %{"label" => "Site", "default" => "ZZA", "options" => ["ZZA", "MSP"]}
      }
    }

    assert DashboardVariables.values(dashboard, %{"site" => ~s(MSP" in:flows)}) == %{"site" => "ZZA"}
    assert DashboardVariables.values(dashboard, %{"site" => "MSP"}) == %{"site" => "MSP"}
  end

  test "declared numeric and boolean variables substitute without string grammar" do
    variables = [
      %{name: "limit", label: "Limit", options: [], default: "25", type: :integer},
      %{name: "active", label: "Active", options: [], default: "true", type: :boolean}
    ]

    values = %{"limit" => "50", "active" => "false"}

    assert DashboardVariables.substitute("in:devices is_active:${active} limit:${limit}", values, variables) ==
             "in:devices is_active:false limit:50"
  end

  test "the bare $name spelling of the catalog spec substitutes whole names only" do
    variables = [%{name: "gate", label: "Gate", options: [], default: "", type: :string}]
    values = %{"gate" => "B12"}

    assert DashboardVariables.substitute("in:cameras group:$gate", values, variables) ==
             ~s(in:cameras group:"B12")

    assert DashboardVariables.substitute("in:cameras group:$gateway tag:$5 site:${gate}", values, variables) ==
             ~s(in:cameras group:$gateway tag:$5 site:"B12")
  end

  test "folder values become defaults, stay selectable, and yield to the viewer's choice" do
    dashboard = %{
      variables: %{"site" => %{"label" => "Site", "default" => "ZZA", "options" => ["ZZA", "MSP"]}},
      resolved_folder_variables: %{"site" => "ORD", "terminal" => "T1"}
    }

    assert DashboardVariables.values(dashboard, %{}) == %{"site" => "ORD", "terminal" => "T1"}
    assert DashboardVariables.values(dashboard, %{"site" => "MSP"}) == %{"site" => "MSP", "terminal" => "T1"}
  end

  test "a folder value that does not fit a typed variable is ignored and the dashboard default stands" do
    restricted = %{
      variables: %{"lanes" => %{"type" => "integer", "default" => 2, "options" => [1, 2]}},
      resolved_folder_variables: %{"lanes" => "west"}
    }

    assert [%{name: "lanes", default: "2", options: ["1", "2"]}] = DashboardVariables.list(restricted)
    assert DashboardVariables.values(restricted, %{}) == %{"lanes" => "2"}

    open = put_in(restricted, [:variables, "lanes", "options"], [])
    [lanes] = variables = DashboardVariables.list(open)
    assert lanes.default == "2"
    values = DashboardVariables.values(variables, %{})
    assert values == %{"lanes" => "2"}
    assert DashboardVariables.substitute("in:devices limit:$lanes", values, variables) == "in:devices limit:2"

    flag = %{
      variables: %{"active" => %{"type" => "boolean", "default" => "true"}},
      resolved_folder_variables: %{"active" => "maybe"}
    }

    assert DashboardVariables.values(flag, %{}) == %{"active" => "true"}

    fitting = put_in(restricted, [:resolved_folder_variables, "lanes"], "3")
    assert [%{default: "3", options: ["1", "2", "3"]}] = DashboardVariables.list(fitting)
    assert DashboardVariables.values(fitting, %{}) == %{"lanes" => "3"}
  end
end

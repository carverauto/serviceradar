defmodule ServiceRadar.Ash.ErrorsTest do
  use ExUnit.Case, async: true

  alias Ash.Error.Forbidden
  alias Ash.Error.Invalid
  alias Ash.Error.Query.NotFound
  alias Ash.Error.Query.Required
  alias ServiceRadar.Ash.Errors

  @cases [
    {"a bare NotFound", %NotFound{}, true},
    {"an Invalid holding a NotFound", %Invalid{errors: [%Required{field: :id}, %NotFound{}]},
     true},
    {"a Forbidden", %Forbidden{errors: [%Forbidden.Policy{}]}, false},
    {"an Invalid with other errors", %Invalid{errors: [%Required{field: :id}]}, false},
    {"a plain map with an errors list", %{errors: [%NotFound{}]}, false},
    {"a string", "not found", false}
  ]

  for {label, error, expected} <- @cases do
    test "not_found?/1 is #{expected} for #{label}" do
      assert Errors.not_found?(unquote(Macro.escape(error))) == unquote(expected)
    end
  end
end

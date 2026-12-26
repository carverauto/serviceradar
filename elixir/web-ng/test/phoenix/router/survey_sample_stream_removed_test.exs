defmodule ServiceRadarWebNGWeb.Router.SurveySampleStreamRemovedTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  # Survey data is ingested through the /v1/field-survey streams only.
  test "the former survey sample stream is not routed and answers 404" do
    error =
      assert_raise Phoenix.Router.NoRouteError, fn ->
        "GET"
        |> Plug.Test.conn("/v1/stream/survey-1")
        |> Router.call(Router.init([]))
      end

    assert Plug.Exception.status(error) == 404
  end
end

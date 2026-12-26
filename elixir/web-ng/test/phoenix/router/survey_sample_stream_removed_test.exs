defmodule ServiceRadarWebNGWeb.Router.SurveySampleStreamRemovedTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Spatial.SurveySample
  alias ServiceRadarWebNG.Topology.Native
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

  test "removes the legacy survey stream handler, NIF entrypoint, and bulk insert action" do
    refute Code.ensure_loaded?(ServiceRadarWebNGWeb.Api.StreamController)
    refute Code.ensure_loaded?(ServiceRadarWebNGWeb.Channels.ArrowStreamHandler)
    refute function_exported?(Native, :decode_arrow_payload, 1)
    assert Ash.Resource.Info.action(SurveySample, :bulk_insert) == nil
  end
end

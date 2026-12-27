defmodule ServiceRadarWebNGWeb.Api.InboundWebhookControllerTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias ServiceRadarWebNGWeb.Api.InboundWebhookController
  alias ServiceRadarWebNGWeb.Plugs.SafeParsers

  @moduletag :db_free

  test "the endpoint parser leaves signed bytes intact and other JSON requests still parse" do
    opts = SafeParsers.init(parsers: [:json], pass: ["*/*"], json_decoder: Jason)
    body = ~s({"ref": "refs/heads/main"}\n)

    request = fn path ->
      :post
      |> conn(path, body)
      |> put_req_header("content-type", "application/json")
      |> SafeParsers.call(opts)
    end

    assert {:ok, ^body, _} = read_body(request.("/api/webhooks/v1/#{Ecto.UUID.generate()}"))
    assert %{"ref" => "refs/heads/main"} = request.("/api/example").body_params
  end

  test "an untrusted cleartext connection cannot assert TLS through forwarding headers" do
    request =
      :post
      |> conn("/api/webhooks/v1/#{Ecto.UUID.generate()}", "")
      |> put_req_header("x-forwarded-proto", "https")
      |> Map.put(:remote_ip, {192, 0, 2, 44})

    assert %{status: 403} = InboundWebhookController.create(request, %{})
  end
end

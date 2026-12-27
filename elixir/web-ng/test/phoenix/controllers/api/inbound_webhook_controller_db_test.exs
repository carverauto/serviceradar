defmodule ServiceRadarWebNGWeb.Api.InboundWebhookControllerDbTest do
  use ServiceRadarWebNG.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Webhooks.Endpoint
  alias ServiceRadar.Webhooks.Receipt
  alias ServiceRadarWebNGWeb.Api.InboundWebhookController

  @moduletag :web_ng_shared_fixture_db

  test "malformed JSON parameters reject a signed push before publication" do
    actor = SystemActor.system(:webhook_media_test)
    key = "synthetic-signing-key"

    {:ok, secret} =
      NetworkCredentialSecret.create_secret(
        %{
          name: "webhook-#{Ecto.UUID.generate()}",
          provider: "github-webhook",
          credential_kind: :opaque,
          source_type: :internal_encrypted,
          secret_payload: key
        },
        actor: actor
      )

    endpoint =
      Ash.create!(
        Endpoint,
        %{name: secret.name, enabled: true, credential_id: secret.id, subscriptions: ["push"]},
        action: :create,
        actor: actor
      )

    body = ~s({"hook_id":7,"repository":{"id":42,"full_name":"example/widget"},"ref":"refs/heads/main","after":"abc123"})
    signature = Base.encode16(:crypto.mac(:hmac, :sha256, key, body), case: :lower)
    delivery = Ecto.UUID.generate()

    request = fn type, event ->
      :post
      |> conn("https://hooks.example.com/api/webhooks/v1/#{endpoint.id}", body)
      |> Map.put(:path_params, %{"id" => endpoint.id})
      |> put_req_header("content-type", type)
      |> put_req_header("x-github-event", event)
      |> put_req_header("x-github-delivery", delivery)
      |> put_req_header("x-hub-signature-256", "sha256=" <> signature)
      |> InboundWebhookController.create(%{})
    end

    for type <- ["application/json; charset", "application/json; charset=utf-8; q=", ~s(application/json; x="open)] do
      assert %{status: 400} = request.(type, "push")
    end

    # Every publication attempt, including one without a PubAck, leaves a receipt.
    receipts = from(r in Receipt, prefix: "platform", where: r.endpoint_id == ^endpoint.id)
    refute ServiceRadar.Repo.exists?(receipts)

    assert %{status: 200} = request.(~s(application/json; charset="utf-8"), "ping")
  end
end

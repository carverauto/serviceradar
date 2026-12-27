defmodule ServiceRadarWebNGWeb.Settings.NotificationsTestSendTest do
  @moduledoc """
  Test-send payload assembly for secretRef providers.

  Discord (and Slack) persist `webhook_url` as a credential reference. The
  editor test path used to drop a just-typed URL into `Request.secrets` and
  then call `validate_config/1` on the remaining document, which reports
  "webhook_url is required" even though the operator just typed one.
  """

  use ExUnit.Case, async: true

  alias ServiceRadar.Notifications.ProviderSeeder
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.TestSend

  @moduletag :db_free

  @public_webhook "https://93.184.216.34/api/webhooks/1234567890/abcdefghijklmnopqrstuvwxyz012345"
  @loopback_webhook "https://127.0.0.1/api/webhooks/1234567890/abcdefghijklmnopqrstuvwxyz012345"
  @stored_ref "credentialref:network-credential-secret:cred-123"

  defp discord_provider do
    ProviderSeeder.default_providers()
    |> Enum.find(&(&1.provider_key == "discord"))
    |> Map.put(:definition_version, 1)
  end

  test "a just-typed Discord webhook is not rejected as a missing credential reference" do
    assert {:error, outcome} =
             TestSend.run(discord_provider(), %{}, %{"webhook_url" => @loopback_webhook})

    refute outcome.detail =~ "is required"
    refute outcome.headline == "Configuration is not valid"
    assert outcome.headline == "Outbound URL refused"
    assert outcome.detail =~ "webhook_url: the host is not allowed"
  end

  test "a stored credential reference is not treated as an outbound URL" do
    # public_base_url/0 falls back to Endpoint.url/0. That raises when the
    # endpoint is not started; bazel unit_tests_phoenix_live runs --no-start.
    assert {:error, outcome} =
             TestSend.run(discord_provider(), %{"webhook_url" => @stored_ref}, %{})

    refute outcome.headline == "Outbound URL refused"
    refute outcome.headline == "Configuration is not valid"
    refute outcome.headline == "The test notification could not be rendered"
    assert outcome.detail =~ "webhook_url"
  end

  test "a public typed webhook is posted to Discord and reported delivered" do
    assert {:ok, outcome} =
             TestSend.run(discord_provider(), %{}, %{"webhook_url" => @public_webhook},
               transport_opts: [req_options: [plug: capture(200, %{"id" => "1122334455667788"})]]
             )

    assert outcome.status == :ok
    assert_receive {:request, request}
    assert request.method == "POST"
    assert request.host == "93.184.216.34"
    assert request.path == "/api/webhooks/1234567890/abcdefghijklmnopqrstuvwxyz012345"
    assert [%{"title" => "ServiceRadar test notification"}] = request.body["embeds"]
  end

  test "a declarative request renders the snapshot namespace the dispatcher supplies" do
    provider = %{
      provider_key: "snapshot_hook",
      provider_type: :declarative,
      payload_formats: [:plain],
      supported_routes: [:control_plane],
      definition_version: 1,
      definition: %{
        "schema_version" => 1,
        "key" => "snapshot_hook",
        "display_name" => "Snapshot Hook",
        "capabilities" => ["send", "test"],
        "payload_formats" => ["plain"],
        "routes" => ["control_plane"],
        "config_schema" => %{"type" => "object", "properties" => %{}},
        "request" => %{
          "method" => "POST",
          "url" => "https://93.184.216.34/alerts/{{ snapshot.id }}/{{ delivery.id }}/{{ channel.id }}",
          "body_format" => "json",
          "body" => %{
            "text" => "{{ snapshot.title }}",
            "status" => "{{ alert.status }}",
            "message" => "{{ snapshot.message }}",
            "event_action" => "{{ delivery.event_action }}",
            "dedupe_key" => "{{ delivery.dedupe_key }}",
            "state" => "{{ delivery.state }}",
            "attempt_count" => "{{ delivery.attempt_count }}",
            "lifecycle_reason" => "{{ delivery.lifecycle_reason }}",
            "queued_at" => "{{ delivery.queued_at }}",
            "started_at" => "{{ delivery.started_at | default: \"unstarted\" }}"
          }
        },
        "success" => %{"status" => [200]},
        "failure" => %{"retryable_status" => [429, "500-599"]}
      }
    }

    assert {:ok, %{status: :ok}} =
             TestSend.run(provider, %{}, %{}, transport_opts: [req_options: [plug: capture(200, %{})]])

    assert_receive {:request, request}

    assert ["", "alerts", "00000000-0000-0000-0000-000000000000", delivery_id, channel_id] =
             String.split(request.path, "/")

    assert {:ok, _uuid} = Ecto.UUID.cast(delivery_id)
    assert {:ok, _uuid} = Ecto.UUID.cast(channel_id)
    assert request.body["text"] == "ServiceRadar test notification"
    assert request.body["status"] == "pending"
    assert request.body["message"] =~ "test notification from ServiceRadar"
    assert request.body["event_action"] == "trigger"
    assert request.body["dedupe_key"] == "test-send:" <> delivery_id
    assert request.body["state"] == "pending"
    assert request.body["attempt_count"] == "0"
    assert request.body["lifecycle_reason"] == "fire"
    assert {:ok, _queued_at, 0} = DateTime.from_iso8601(request.body["queued_at"])
    assert request.body["started_at"] == "unstarted"
  end

  defp capture(status, response) do
    parent = self()

    fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)

      send(
        parent,
        {:request, %{method: conn.method, host: conn.host, path: conn.request_path, body: Jason.decode!(raw)}}
      )

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(response))
    end
  end
end

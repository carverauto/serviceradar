defmodule ServiceRadarWebNGWeb.Plugs.RequireCameraMediaTicketTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest, only: [build_conn: 3, json_response: 2]
  import Plug.Conn

  alias Guardian.Token.Jwt
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNGWeb.CameraMediaTicket
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free
  @moduletag :capture_log

  @camera_id "00000000-0000-4000-8000-0000000000c1"
  @other_camera_id "00000000-0000-4000-8000-0000000000c2"
  @entry_id "00000000-0000-4000-8000-000000000101"
  @grant_id "00000000-0000-4000-8000-0000000000a1"
  @paths ["playlist.m3u8", "blocks/#{@entry_id}/init", "blocks/#{@entry_id}/fragments/0"]

  setup_all do
    user = %User{id: "00000000-0000-4000-8000-000000000001", role: :viewer}
    window = %{camera_source_id: @camera_id, stream_profile_id: nil, from_us: 1_000_000, to_us: 2_000_000}

    {:ok, issued, _expires_at} = CameraMediaTicket.issue(user, @grant_id, window)
    # Without these two a ticket is valid but needs no revocation lookup in the database.
    claims = issued |> Guardian.peek() |> Map.fetch!(:claims) |> Map.drop(["jti", "iat"])

    %{user: user, claims: claims, ticket: sign(claims), issued: issued}
  end

  test "a ticket whose sign-in cannot be read is not called refused", %{ticket: ticket, issued: issued} do
    # The rows are out of reach here: for `issued` already those of ended sign-ins, for
    # `ticket` the grant. So the tickets refused below fail for their own reason.
    for ticket <- [ticket, issued], path <- @paths do
      assert ticket |> request(path) |> json_response(503) == %{"error" => "recording_read_unavailable"}
    end
  end

  test "a ticket that is not good for the request always gets the same answer", context do
    %{user: user, claims: claims, ticket: ticket} = context
    [header, _payload, signature] = String.split(ticket, ".")
    wider = claims |> Map.put("to_us", 9_000_000) |> Jason.encode!() |> Base.url_encode64(padding: false)
    {:ok, app_token, _claims} = Guardian.create_api_token(user, claims: %{"camera" => @camera_id})

    refused = [
      {"missing", nil},
      {"not a ticket", "x"},
      {"altered", Enum.join([header, wider, signature], ".")},
      # Guardian is configured to allow a minute of clock drift.
      {"expired", sign(%{claims | "exp" => System.system_time(:second) - 120})},
      {"of another camera", sign(%{claims | "camera" => @other_camera_id})},
      {"without a sign-in", sign(Map.delete(claims, "grant_id"))},
      {"of no user", sign(claims |> Map.delete("grant_id") |> Map.put("sub", "oauth_client:" <> @grant_id))},
      {"the app's own token", app_token}
    ]

    for {name, ticket} <- refused, path <- @paths do
      conn = request(ticket, path)

      assert {name, conn.status, conn.resp_body} == {name, 403, ~s({"error":"media_ticket_refused"})}
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    end
  end

  test "a ticket is refused as the token of any other route", %{ticket: ticket} do
    assert Guardian.verify_token(ticket) == {:error, :invalid_token_type}
    assert Guardian.verify_token(ticket, token_type: "access") == {:error, :invalid_token_type}
  end

  test "a request's logs do not contain its ticket", %{ticket: ticket} do
    incoming = build_conn(:get, address("playlist.m3u8", ticket) <> "&source=auto", nil)

    # What the server's crash reports hold: the request as it arrived.
    report = %{level: :error, msg: {:string, inspect(incoming)}, meta: %{conn: incoming}}
    everything = [limit: :infinity, printable_limit: :infinity]
    assert inspect(report, everything) =~ ticket
    refute report |> SecretRedaction.redact_log_event() |> inspect(everything) =~ ticket

    # What Phoenix logs for each request.
    logged =
      Phoenix.Logger.filter_values(%{"media_token" => ticket}, Application.fetch_env!(:phoenix, :filter_parameters))

    assert logged == %{"media_token" => "[FILTERED]"}

    # What anything after the ticket check can see.
    answered = request(ticket, "playlist.m3u8")
    refute inspect({answered.params, answered.query_params, answered.query_string, answered.resp_body}) =~ ticket
  end

  defp request(ticket, path), do: :get |> build_conn(address(path, ticket), nil) |> Router.call(Router.init([]))

  defp address(path, nil), do: "/api/mobile/v1/media/cameras/#{@camera_id}/#{path}"
  defp address(path, ticket), do: address(path, nil) <> "?media_token=" <> ticket

  defp sign(claims) do
    {:ok, ticket} = Jwt.create_token(Guardian, claims)
    ticket
  end
end

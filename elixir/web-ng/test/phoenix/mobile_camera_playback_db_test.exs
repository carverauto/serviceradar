defmodule ServiceRadarWebNGWeb.MobileCameraPlaybackDbTest do
  @moduledoc "Recorded video as a signed-in phone and its player fetch it."
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadar.Test.CameraAccessFixtures, only: [assign!: 3, camera!: 1, grant!: 3, group!: 0, user!: 1]
  import ServiceRadarWebNGWeb.MobileOAuthHelpers
  import ServiceRadarWebNGWeb.SignInPolicyHelpers

  alias Guardian.Token.Jwt
  alias ServiceRadar.Camera.RecordingAccessAudit
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNGWeb.CameraMediaTicket

  @moduletag :web_ng_shared_fixture_db

  @storage_id "00000000-0000-4000-8000-0000000000f3"
  @base_us 1_781_258_400_000_000
  @init "synthetic-init"
  @fragment "synthetic-fragment"
  @refused ~s({"error":"media_ticket_refused"})

  setup do
    camera = camera!([])
    user = user!(["devices.view", "devices.cameras.recordings.view"])
    {grant, tokens} = sign_in(user, installation())

    blocks = [block(camera, 0), block(camera, 60)]
    %{camera: camera, user: user, grant: grant, token: tokens.access_token, blocks: blocks}
  end

  test "a phone gets an address, and its player plays the window with nothing else", context do
    %{camera: camera, user: user, blocks: [block, _later]} = context
    path = playlist_path(context)
    ticket = URI.decode_query(URI.parse(path).query)["media_token"]

    # Asking for the address is not watching; fetching the playlist is.
    assert audits(camera) == []

    playlist = context |> player() |> get(path)
    assert ["application/vnd.apple.mpegurl" <> _] = get_resp_header(playlist, "content-type")
    playlist = response(playlist, 200)

    [init] = Regex.run(~r/MAP:URI="([^"]+)"/, playlist, capture: :all_but_first)
    [fragment] = Regex.run(~r/^blocks\/.+$/m, playlist)
    assert init =~ block.id

    assert context |> player() |> get(relative(path, init)) |> response(200) == @init
    # A player that resumes asks for the rest, and gets the whole verified object.
    resumed = context |> player() |> put_req_header("range", "bytes=4-") |> get(relative(path, fragment))
    assert response(resumed, 200) == @fragment

    assert [audit] = audits(camera)
    assert {audit.actor_id, audit.event_kind, audit.segment_count} == {user.id, :playlist_window, 1}
    refute inspect(audit, limit: :infinity, printable_limit: :infinity) =~ ticket
  end

  test "the player gets no block outside the window of its ticket", %{blocks: [_block, later]} = context do
    path = playlist_path(context)

    # A block that does not exist gets the same answer.
    for id <- [later.id, Ecto.UUID.generate()], object <- ["init", "fragments/0"] do
      assert context |> player() |> get(relative(path, "blocks/#{id}/#{object}#{query(path)}")) |> response(403) ==
               @refused
    end
  end

  test "a window with nothing to play is refused before the player starts", context do
    assert context |> ask(%{from_us: at(20), to_us: at(40)}) |> json_response(409) == %{
             "error" => "recording_unavailable"
           }

    assert context |> ask(%{from_us: at(20)}) |> json_response(400) == %{"error" => "invalid_request"}

    assert context |> ask(%{from_us: at(0), to_us: at(3601)}) |> json_response(416) ==
             %{"error" => "recording_window_not_satisfiable"}
  end

  test "an issued address stops working when the sign-in ends", %{grant: grant} = context do
    path = playlist_path(context)
    Server.revoke_grant(grant)
    assert_refused(context, path)
  end

  test "an issued address of a password sign-in stops working when the account must use SSO", %{user: user} = context do
    restore_sign_in_policy_on_exit()
    put_auth_mode(:password_only)
    {_grant, tokens} = sign_in(user, installation(), sso(idp_sid: "sid-1"))
    path = playlist_path(context)
    sso_path = playlist_path(%{context | token: tokens.access_token})
    assert context |> player() |> get(path) |> response(200)

    put_auth_mode(:active_sso)
    put_local_login(user, false)
    assert_refused(context, path)
    assert context |> player() |> get(sso_path) |> response(200)
  end

  test "a ticket of an active sign-in that names no user is refused", %{grant: grant} = context do
    path = playlist_path(context)
    %{"media_token" => ticket} = query = URI.decode_query(URI.parse(path).query)
    claims = ticket |> Guardian.peek() |> Map.fetch!(:claims)

    with_claims = fn claims ->
      URI.parse(path).path <> "?" <> URI.encode_query(%{query | "media_token" => sign(claims)})
    end

    assert context |> player() |> get(with_claims.(claims)) |> response(200)

    no_user = with_claims.(%{claims | "sub" => "oauth_client:" <> grant.id})
    assert context |> player() |> get(no_user) |> response(403) == @refused
  end

  test "an issued address stops working when the user is disabled", %{user: user} = context do
    path = playlist_path(context)
    scope = Scope.for_user(admin_user_fixture())
    user |> Ash.Changeset.for_update(:deactivate, %{}, scope: scope) |> Ash.update!(scope: scope)
    assert_refused(context, path)
  end

  test "an issued address stops working when the user may no longer see recordings", %{user: user} = context do
    path = playlist_path(context)

    RoleProfile
    |> Ash.get!(user.role_profile_id, actor: system_actor())
    |> Ash.Changeset.for_update(:update, %{permissions: ["devices.view", "devices.cameras.view"]},
      actor: system_actor(),
      context: %{privilege_boundary_owned: true}
    )
    |> Ash.update!()

    assert_refused(context, path)
    assert context |> ask() |> json_response(403)
  end

  test "an issued address stops working when the camera leaves the user's device group", context do
    on_exit(&RBAC.invalidate_all_caches/0)
    group = group!()
    camera = camera!([group])
    user = user!(["devices.view"])
    grant!(user, group, ["devices.cameras.recordings.view"])
    {_grant, tokens} = sign_in(user, installation())
    context = %{context | camera: camera, user: user, token: tokens.access_token, blocks: [block(camera, 0)]}

    path = playlist_path(context)
    assert context |> player() |> get(path) |> response(200)

    assign!(camera.device_uid, [], [group])
    assert_refused(context, path)
  end

  test "only a phone's sign-in gets an address", %{camera: camera, user: user} = context do
    {:ok, session_token, _claims} = Guardian.create_access_token(user)
    {:ok, client_token, _claims} = Guardian.create_api_token(user, scopes: [:write], claims: %{"scope" => "write"})

    for token <- [session_token, client_token] do
      assert %{"error" => "forbidden"} = %{context | token: token} |> ask() |> json_response(403)
    end

    browser =
      context |> player() |> log_in_user(user) |> get("/api/cameras/#{camera.id}/timeline?from=#{at(0)}&to=#{at(12)}")

    assert json_response(browser, 200)
  end

  test "a session or bearer token does not open the media routes, and a ticket opens no other", context do
    %{camera: camera, user: user, token: token} = context
    path = playlist_path(context)
    bare = URI.parse(path).path

    assert context |> player() |> log_in_user(user) |> get(bare) |> response(403) == @refused
    assert context |> player() |> bearer(token) |> get(bare) |> response(403) == @refused

    ticket = URI.decode_query(URI.parse(path).query)["media_token"]
    assert {:ok, _user, _window} = CameraMediaTicket.verify(ticket, camera.id)
    assert context |> player() |> bearer(ticket) |> get("/api/mobile/v1/bootstrap") |> json_response(401)
    assert context |> player() |> get("/api/cameras/#{camera.id}/timeline#{query(path)}") |> json_response(401)
  end

  test "the phone's token reaches the listed camera routes only", %{camera: camera, token: token} = context do
    window = "?from=#{at(0)}&to=#{at(12)}"

    assert context
           |> player()
           |> bearer(token)
           |> get("/api/cameras/#{camera.id}/timeline#{window}")
           |> json_response(200)

    for path <- [
          "/api/cameras/#{camera.id}/timeline/playlist.m3u8#{window}",
          "/api/cameras/#{camera.id}/timeline/blocks/#{Ecto.UUID.generate()}/init",
          "/api/cameras/#{camera.id}/recordings",
          "/v1/camera-relay-sessions/#{Ecto.UUID.generate()}/stream"
        ] do
      assert %{"error" => "insufficient_scope"} = context |> player() |> bearer(token) |> get(path) |> json_response(403)
    end
  end

  test "two people behind one address do not use up each other's requests", context do
    colleague = user!(["devices.view", "devices.cameras.recordings.view"])
    {_grant, tokens} = sign_in(colleague, installation())
    path = playlist_path(context)
    colleagues_path = playlist_path(%{context | user: colleague, token: tokens.access_token})
    allow_one_more_request()

    assert context |> player() |> get(path) |> response(200)
    assert context |> player() |> get(path) |> response(429)
    assert context |> player() |> get(colleagues_path) |> response(200)
  end

  # Asking for the address took one request of each budget already.
  defp allow_one_more_request do
    previous = Application.get_env(:serviceradar_core, RateLimiter)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_core, RateLimiter, previous),
        else: Application.delete_env(:serviceradar_core, RateLimiter)
    end)

    buckets = Map.put((previous || [])[:buckets] || %{}, :api_user, limit: 2, window_seconds: 60)
    Application.put_env(:serviceradar_core, RateLimiter, Keyword.put(previous || [], :buckets, buckets))
  end

  defp assert_refused(context, path) do
    assert context |> player() |> get(path) |> response(403) == @refused
    [block | _] = context.blocks
    fragment = relative(path, "blocks/#{block.id}/fragments/0#{query(path)}")
    assert context |> player() |> get(fragment) |> response(403) == @refused
  end

  defp playlist_path(context) do
    %{"data" => data} = context |> ask() |> json_response(201)
    assert {data["from_us"], data["to_us"]} == {at(0), at(12)}
    assert {:ok, expires_at, 0} = DateTime.from_iso8601(data["expires_at"])
    assert_in_delta DateTime.diff(expires_at, DateTime.utc_now()), 15 * 60, 30
    data["playlist_path"]
  end

  defp ask(%{camera: camera, token: token} = context, window \\ %{from_us: at(0), to_us: at(12)}) do
    context
    |> player()
    |> bearer(token)
    |> put_req_header("content-type", "application/json")
    |> post("/api/mobile/v1/cameras/#{camera.id}/playback", Jason.encode!(window))
  end

  # A request without any credential, on a server whose recorder holds `blocks`.
  defp player(%{blocks: blocks}) do
    loaders = %{catalog_loader: fn -> {:ok, blocks} end, registered_storage_ids: [@storage_id]}

    build_conn()
    |> put_private(:camera_timeline_core_opts, loaders: loaders)
    |> put_private(:camera_timeline_readers, %{
      local: fn plan, _deadline -> {:ok, if(plan.expected_sha256 == sha256(@init), do: @init, else: @fragment)} end
    })
  end

  defp sign(claims) do
    {:ok, ticket} = Jwt.create_token(Guardian, claims)
    ticket
  end

  defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer #{token}")

  # As a player resolves an address of the playlist.
  defp relative(playlist_path, address) do
    uri = "https://host01.example.com" |> URI.merge(playlist_path) |> URI.merge(address)
    uri.path <> "?" <> uri.query
  end

  defp query(path), do: "?" <> URI.parse(path).query

  defp audits(camera) do
    {:ok, audits} = RecordingAccessAudit.list_for_camera(camera.id, actor: system_actor())
    audits
  end

  defp at(seconds), do: @base_us + seconds * 1_000_000

  defp block(camera, start_s) do
    %{
      id: Ecto.UUID.generate(),
      recording_block_id: Ecto.UUID.generate(),
      camera_source_id: camera.id,
      stream_profile_id: camera.profile.id,
      storage_id: @storage_id,
      block_key: sha256("block-#{start_s}"),
      timeline_start_us: at(start_s),
      timeline_end_us: at(start_s + 4),
      media_start_ns: 0,
      media_end_ns: 4_000_000_000,
      fragment_count: 1,
      media_bytes: byte_size(@fragment),
      init_sha256: sha256(@init),
      local_state: :present,
      archive_state: :not_required,
      time_basis: :received,
      frozen_descriptor: %{
        "version" => 1,
        "init" => %{"length" => byte_size(@init), "sha256" => sha256(@init)},
        "media" => %{"length" => byte_size(@fragment), "sha256" => sha256(@fragment)},
        "fragments" => [
          %{
            "sequence" => 0,
            "offset" => 0,
            "length" => byte_size(@fragment),
            "start_ns" => 0,
            "duration_ns" => 4_000_000_000,
            "sha256" => sha256(@fragment)
          }
        ]
      }
    }
  end

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
end

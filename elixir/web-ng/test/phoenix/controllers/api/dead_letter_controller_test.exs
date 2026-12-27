defmodule ServiceRadarWebNGWeb.Api.DeadLetterControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.ApiToken

  @moduletag :web_ng_shared_fixture_db

  defmodule DeadLettersStub do
    @moduledoc false
    def inventory do
      case Application.get_env(:serviceradar_web_ng, :dead_letters_stub_mode, :ok) do
        :no_coordinator ->
          {:error, :no_coordinator}

        :ok ->
          {:ok,
           %{
             through_sequence: 100,
             scanned: 2,
             complete: true,
             groups: [
               %{
                 contract: "serviceradar.sync.page.batch/1",
                 reason: "decode_failed",
                 count: 2,
                 agents: ["agent-01"],
                 agent_count: 1,
                 first_stored_at: "2026-01-01T00:00:00Z",
                 last_stored_at: "2026-01-01T00:01:00Z",
                 reason_detail: "invalid payload"
               }
             ]
           }}
      end
    end

    def replay(group, actor) do
      notify({:replay, group, actor})
      {:ok, %{action: :replay, done: 2, kept: 0, failed: 0, errors: [], complete: true, error: nil}}
    end

    def purge(group, actor) do
      notify({:purge, group, actor})
      {:ok, %{action: :purge, done: 2, kept: 0, failed: 0, errors: [], complete: true, error: nil}}
    end

    defp notify(msg) do
      if pid = Application.get_env(:serviceradar_web_ng, :dead_letters_api_test_pid) do
        send(pid, msg)
      end
    end
  end

  setup do
    prev_mod = Application.get_env(:serviceradar_web_ng, :edge_dead_letters_module)
    prev_mode = Application.get_env(:serviceradar_web_ng, :dead_letters_stub_mode)
    Application.put_env(:serviceradar_web_ng, :edge_dead_letters_module, DeadLettersStub)
    Application.put_env(:serviceradar_web_ng, :dead_letters_api_test_pid, self())

    on_exit(fn ->
      restore_env(:edge_dead_letters_module, prev_mod)
      restore_env(:dead_letters_stub_mode, prev_mode)
      Application.delete_env(:serviceradar_web_ng, :dead_letters_api_test_pid)
    end)

    :ok
  end

  test "unauthenticated, static API keys, read-only keys on mutations, and operators are rejected" do
    prev_api_auth = Application.get_env(:serviceradar_web_ng, :api_auth)
    Application.put_env(:serviceradar_web_ng, :api_auth, api_keys: ["static-dlq-key"])
    on_exit(fn -> restore_env(:api_auth, prev_api_auth) end)

    assert json_response(get(build_conn(), ~p"/api/admin/edge/dead-letters"), 401)

    assert build_conn()
           |> put_req_header("x-api-key", "static-dlq-key")
           |> post(~p"/api/admin/edge/dead-letters/replay", %{"all" => true})
           |> json_response(401)

    admin = admin_user_fixture()
    {_rec, read_key} = api_key(admin, "read")

    assert build_conn()
           |> put_req_header("x-api-key", read_key)
           |> get(~p"/api/admin/edge/dead-letters")
           |> json_response(200)

    assert build_conn()
           |> put_req_header("x-api-key", read_key)
           |> post(~p"/api/admin/edge/dead-letters/purge", %{"all" => true})
           |> json_response(403)
           |> Map.get("error") == "insufficient_scope"

    operator = operator_user_fixture()

    assert build_conn()
           |> log_in_api_user(operator)
           |> get(~p"/api/admin/edge/dead-letters")
           |> json_response(403)
  end

  test "admin inspects dead letters, replays missing-contract groups, purges all, and sees 503 when coordinator unavailable" do
    admin = admin_user_fixture()
    base_conn = log_in_api_user(build_conn(), admin)
    conn = put_req_header(base_conn, "content-type", "application/json")

    inv = conn |> get(~p"/api/admin/edge/dead-letters") |> json_response(200)
    assert inv["data"]["through_sequence"] == 100

    for ct <- ["application/x-www-form-urlencoded", "multipart/form-data; boundary=xyz"] do
      resp =
        base_conn
        |> put_req_header("content-type", ct)
        |> post(~p"/api/admin/edge/dead-letters/purge", %{"all" => true, "through_sequence" => 100})

      assert resp.status in 400..499
    end

    refute_received {:purge, _, _}

    # Empty selector rejected cleanly
    assert conn |> post(~p"/api/admin/edge/dead-letters/replay", %{}) |> json_response(400)

    for {path, body} <- [
          {~p"/api/admin/edge/dead-letters/purge", %{"all" => true}},
          {~p"/api/admin/edge/dead-letters/replay", %{"contract" => nil, "reason" => "decode_failed"}},
          {~p"/api/admin/edge/dead-letters/purge", %{"all" => "true", "through_sequence" => 100}},
          {~p"/api/admin/edge/dead-letters/purge", %{"all" => nil, "contract" => "x", "through_sequence" => 100}},
          {~p"/api/admin/edge/dead-letters/purge", %{"all" => true, "contract" => "x", "through_sequence" => 100}},
          {~p"/api/admin/edge/dead-letters/replay", %{"all" => false, "through_sequence" => 100}},
          {~p"/api/admin/edge/dead-letters/replay", %{"reason" => "decode_failed", "through_sequence" => "100"}},
          {~p"/api/admin/edge/dead-letters/replay", %{"contract" => "", "through_sequence" => 100}},
          {~p"/api/admin/edge/dead-letters/replay", %{"contract" => "   ", "through_sequence" => 100}},
          {~p"/api/admin/edge/dead-letters/purge", %{"reason" => "", "through_sequence" => 100}},
          {~p"/api/admin/edge/dead-letters/purge", %{"contract" => "x", "reas0n" => "y", "through_sequence" => 100}},
          {~p"/api/admin/edge/dead-letters/replay", %{"all" => true, "through_sequence" => 100, "limit" => 5}},
          {"/api/admin/edge/dead-letters/purge?all=true&through_sequence=100", %{}}
        ] do
      assert conn |> post(path, body) |> json_response(400) |> Map.get("error") == "invalid_request"
    end

    assert conn
           |> post(~p"/api/admin/edge/dead-letters/purge", "[]")
           |> json_response(400)
           |> Map.get("error") == "invalid_request"

    refute_received {:purge, _, _}
    refute_received {:replay, _, _}

    # Explicit null contract preserves `:contract => nil` for DeadLetters.filters/1
    replayed =
      conn
      |> post(~p"/api/admin/edge/dead-letters/replay", %{
        "contract" => nil,
        "reason" => "decode_failed",
        "through_sequence" => 100
      })
      |> json_response(200)

    assert replayed["data"]["action"] == "replay"
    assert replayed["data"]["done"] == 2
    assert_received {:replay, %{contract: nil, reason: "decode_failed", through_sequence: 100}, actor}
    assert actor.id == admin.id

    purged =
      conn
      |> post(~p"/api/admin/edge/dead-letters/purge", %{"all" => true, "through_sequence" => 100})
      |> json_response(200)

    assert purged["data"]["action"] == "purge"
    assert_received {:purge, %{through_sequence: 100}, _actor}

    Application.put_env(:serviceradar_web_ng, :dead_letters_stub_mode, :no_coordinator)
    unavail = conn |> get(~p"/api/admin/edge/dead-letters") |> json_response(503)
    assert unavail["error"] == "no_coordinator"
  end

  defp api_key(user, scope) do
    token =
      "sr_dlq_#{System.unique_integer([:positive])}_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    record =
      ApiToken
      |> Ash.Changeset.for_create(:create, %{name: "DLQ Key", user_id: user.id, scope: scope, token: token},
        actor: SystemActor.system(:dead_letter_api_test)
      )
      |> Ash.create!(actor: SystemActor.system(:dead_letter_api_test))

    {record, token}
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)
end

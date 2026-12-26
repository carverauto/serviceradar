defmodule ServiceRadarWebNGWeb.Auth.PasswordSignInLimitsDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.Lockouts
  alias ServiceRadar.Security.RateLimiter

  @moduletag :web_ng_shared_fixture_db

  @address "192.0.2.10"
  @password "test_password_123!"
  @forms ["/auth/sign-in", "/auth/local/sign-in"]

  setup do
    %{email: to_string(user_fixture().email)}
  end

  test "a locked account cannot sign in on either form or with the OAuth password grant", %{email: email} do
    # The same account in another spelling, and two lockouts opened at the same moment.
    for _ <- 1..2, do: lock(String.upcase(email))

    for spelling <- [email, " " <> String.upcase(email) <> " "] do
      # Both spellings share 5 attempts a minute, and a refused one counts.
      :ets.delete_all_objects(RateLimiter.__table__())

      for form <- @forms do
        conn = sign_in(form, spelling, @password)

        assert redirected_to(conn, 303) == "/users/log-in"
        assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "locked"
        assert is_nil(get_session(conn, "user_token"))
      end

      assert json_response(grant(spelling, @password), 423)["error"] == "account_locked"
    end
  end

  test "the twentieth failure locks the account before the others are stored", %{email: email} do
    for n <- 1..19, do: assert(:ok = Lockouts.record_failed_login(email, %{ip: "198.51.100.#{n}"}))
    refute Lockouts.active_lockout(email)

    assert {:locked, _lockout} = Lockouts.record_failed_login(email, %{ip: @address})
    assert Lockouts.active_lockout(email)
  end

  test "a failure stored while it is being counted counts once", %{email: email} do
    # Whenever this process has queried the database, everything recorded so far is stored.
    handler = "store-failures-#{email}"
    query = [:service_radar, :repo, :query]
    :ok = :telemetry.attach(handler, query, &__MODULE__.store_recorded/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    for n <- 1..19, do: assert(:ok = Lockouts.record_failed_login(email, %{ip: "198.51.100.#{n}"}))

    assert {:locked, _lockout} = Lockouts.record_failed_login(email, %{ip: @address})
  end

  test "stored failures lock the account when the limiter has lost its count", %{email: email} do
    for n <- 1..19, do: Lockouts.record_failed_login(email, %{ip: "198.51.100.#{n}"})
    Events.flush()
    :ets.delete_all_objects(RateLimiter.__table__())

    assert {:locked, _lockout} = Lockouts.record_failed_login(email, %{ip: @address})
  end

  test "failures from before an unlock do not lock the account again", %{email: email} do
    for n <- 1..20, do: Lockouts.record_failed_login(email, %{ip: "198.51.100.#{n}"})
    Events.flush()
    assert {:ok, _lockout} = email |> Lockouts.active_lockout() |> Lockouts.unlock("test")

    assert :ok = Lockouts.record_failed_login(email, %{ip: @address})
    refute Lockouts.active_lockout(email)
  end

  test "an account that does not exist answers like one that does", %{email: email} do
    unknown = "nobody-#{System.unique_integer([:positive])}@example.com"

    answers =
      for account <- [email, unknown] do
        attempts = for _ <- 1..2, form <- @forms, do: answer(sign_in(form, account, "wrong"))
        attempts ++ [answer(grant(account, "wrong")), answer(sign_in("/auth/sign-in", account, "wrong"))]
      end

    assert [known, known] = answers
    assert {303, _flash, _body} = List.last(known)
  end

  test "a sign-in that succeeds uses up nothing and clears the account's failures", %{email: email} do
    for _ <- 1..4, do: sign_in("/auth/sign-in", email, "wrong")

    for form <- @forms do
      conn = sign_in(form, email, @password)
      assert get_session(conn, "user_token")
    end

    assert json_response(grant(email, @password), 200)["access_token"]
    {limit, _window} = RateLimiter.resolve_bucket(:auth_password_address)
    assert RateLimiter.remaining(:auth_password_address, @address) == limit - 4

    for _ <- 1..5, do: assert(json_response(grant(email, "wrong"), 401)["error"] == "invalid_grant")
    assert json_response(grant(email, "wrong"), 429)["error"] == "slow_down"
  end

  def store_recorded(_event, _measurements, _metadata, test_process) do
    if self() == test_process, do: Events.flush()
  end

  defp sign_in(form, email, password) do
    from_address()
    |> put_req_header("accept", "text/html")
    |> post(form, %{"user" => %{"email" => email, "password" => password}})
  end

  defp grant(username, password),
    do:
      post(from_address(), "/oauth/token", %{"grant_type" => "password", "username" => username, "password" => password})

  defp from_address, do: %{build_conn() | remote_ip: {192, 0, 2, 10}}

  # What a client can see, without the seconds left to wait.
  defp answer(conn) do
    flash = conn.assigns |> Map.get(:flash, %{}) |> Phoenix.Flash.get(:error)
    {conn.status, flash && String.replace(flash, ~r/\d+/, "n"), conn.resp_body}
  end

  defp lock(account) do
    expires_at = DateTime.shift(DateTime.utc_now(), hour: 1)
    AuthLockout.lock_actor!(%{actor_id: account, reason: "test", expires_at: expires_at}, actor: system_actor())
  end
end

defmodule ServiceRadar.Security.LockoutFailureCountTest do
  @moduledoc "Runs without the database, so no failure is ever stored."

  use ExUnit.Case, async: false

  alias ServiceRadar.Security.Lockouts
  alias ServiceRadar.Security.RateLimiter

  setup_all do
    if is_nil(Process.whereis(RateLimiter)), do: start_supervised!(RateLimiter)
    :ok
  end

  setup do
    clear = fn ->
      :ets.whereis(RateLimiter.__table__()) != :undefined &&
        :ets.delete_all_objects(RateLimiter.__table__())
    end

    clear.()
    on_exit(clear)
  end

  test "the twentieth failure locks although no earlier one is stored" do
    for n <- 1..19 do
      assert :ok = Lockouts.record_failed_login("alice@example.com", %{ip: "198.51.100.#{n}"})
    end

    assert :ok = Lockouts.record_failed_login("bob@example.com")

    # Opening a lockout needs the database: that it fails shows that it was tried.
    assert_raise Ash.Error.Unknown, fn ->
      Lockouts.record_failed_login("Alice@example.com")
    end

    refute inspect(:ets.tab2list(RateLimiter.__table__())) =~ "alice"
  end

  test "failures of a known browser do not count" do
    for _ <- 1..20, do: assert(:ok = Lockouts.record_known_browser_failure("alice@example.com"))

    assert :ok = Lockouts.record_failed_login("alice@example.com")

    assert RateLimiter.remaining(
             :auth_account_lockout,
             Lockouts.account_digest("alice@example.com")
           ) == 19
  end
end

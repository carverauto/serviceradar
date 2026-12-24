defmodule ServiceRadarWebNG.Auth.TokenRevocationTest do
  @moduledoc """
  Tests for token revocation service.

  Run with: mix test test/phoenix/auth/token_revocation_test.exs
  """

  use ServiceRadarWebNG.DataCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Identity.RevokedToken
  alias ServiceRadarWebNG.Auth.TokenRevocation

  @moduletag :web_ng_shared_fixture_db

  setup do
    # Generate unique JTI for each test to avoid collisions. Revocations carry
    # a foreign key to ng_users, so the user must really exist.
    jti = "test_jti_#{System.unique_integer([:positive])}"
    user = user_fixture()
    {:ok, jti: jti, user_id: user.id}
  end

  describe "revoke_token/2" do
    test "revokes a token by JTI", %{jti: jti, user_id: user_id} do
      assert :ok = TokenRevocation.revoke_token(jti, user_id: user_id, reason: :test)
    end

    test "accepts different reasons", %{jti: jti} do
      assert :ok = TokenRevocation.revoke_token(jti, reason: :user_logout)
      assert :ok = TokenRevocation.revoke_token(jti <> "_2", reason: :password_changed)
      assert :ok = TokenRevocation.revoke_token(jti <> "_3", reason: :admin_action)
    end
  end

  describe "check_revoked/1" do
    test "returns :ok for non-revoked token", %{jti: jti} do
      assert :ok = TokenRevocation.check_revoked(jti)
    end

    test "returns {:error, :revoked} for revoked token", %{jti: jti} do
      TokenRevocation.revoke_token(jti)
      assert {:error, :revoked} = TokenRevocation.check_revoked(jti)
    end

    test "returns :ok for nil JTI" do
      assert :ok = TokenRevocation.check_revoked(nil)
    end
  end

  describe "revoke_all_for_user/2" do
    test "revokes all tokens for a user", %{user_id: user_id} do
      assert :ok = TokenRevocation.revoke_all_for_user(user_id, reason: :password_changed)
    end

    test "creates a marker for user-wide revocation", %{user_id: user_id} do
      TokenRevocation.revoke_all_for_user(user_id)

      # The marker JTI should be revoked
      marker_jti = "user:#{user_id}:all"
      assert {:error, :revoked} = TokenRevocation.check_revoked(marker_jti)
    end

    @tag :web_ng_shared_fixture_db
    test "keeps the user marker beyond the longest configurable token lifetime" do
      email = "token-revocation-#{System.unique_integer([:positive])}@example.test"
      user = ServiceRadarWebNG.AccountsFixtures.user_fixture(%{email: email})
      user_id = user.id

      on_exit(fn ->
        ServiceRadar.Repo.delete_all(
          from(r in "token_revocations",
            prefix: "platform",
            where: r.user_id == ^Ecto.UUID.dump!(user_id)
          )
        )

        ServiceRadar.Repo.delete_all(from(u in "ng_users", prefix: "platform", where: u.email == ^email))
      end)

      assert :ok = TokenRevocation.revoke_all_for_user(user_id)
      assert {:ok, marker} = TokenRevocation.get_revocation_info("user:#{user_id}:all")

      assert DateTime.diff(marker.expires_at, marker.revoked_at, :day) >= 366
    end
  end

  describe "check_user_tokens_revoked/2" do
    test "returns :ok when user has no revocation", %{user_id: user_id} do
      # Token issued now
      issued_at = DateTime.utc_now()
      assert :ok = TokenRevocation.check_user_tokens_revoked(user_id, issued_at)
    end

    test "returns {:error, :revoked} for tokens issued before revocation", %{user_id: user_id} do
      # Token issued 1 hour ago
      issued_at = DateTime.shift(DateTime.utc_now(), hour: -1)

      # Revoke all user tokens now
      TokenRevocation.revoke_all_for_user(user_id)

      # Token issued before revocation should be rejected
      assert {:error, :user_revoked} = TokenRevocation.check_user_tokens_revoked(user_id, issued_at)
    end

    test "returns :ok for tokens issued after revocation", %{user_id: user_id} do
      # Revoke all user tokens
      TokenRevocation.revoke_all_for_user(user_id)

      # Small delay to ensure token is issued after revocation
      Process.sleep(10)

      # Token issued after revocation should be accepted
      issued_at = DateTime.utc_now()
      assert :ok = TokenRevocation.check_user_tokens_revoked(user_id, issued_at)
    end

    test "a marker another node wrote later counts at once", %{user_id: user_id} do
      assert :ok = TokenRevocation.revoke_all_for_user(user_id)
      issued_at = DateTime.utc_now()
      assert :ok = TokenRevocation.check_user_tokens_revoked(user_id, issued_at)

      RevokedToken.revoke_user!(user_id, "password_changed", actor: system_actor())

      assert {:error, :user_revoked} = TokenRevocation.check_user_tokens_revoked(user_id, issued_at)
    end

    test "accepts unix timestamp for issued_at", %{user_id: user_id} do
      # Token issued 1 hour ago as unix timestamp
      issued_at = System.system_time(:second) - 3600

      # Revoke all user tokens now
      TokenRevocation.revoke_all_for_user(user_id)

      # Token issued before revocation should be rejected
      assert {:error, :user_revoked} = TokenRevocation.check_user_tokens_revoked(user_id, issued_at)
    end
  end

  describe "persistence across restart" do
    test "reloads revoked entries from the durable store", %{jti: jti} do
      assert :ok = TokenRevocation.revoke_token(jti, reason: :test)
      assert {:error, :revoked} = TokenRevocation.check_revoked(jti)

      pid = Process.whereis(TokenRevocation)
      ref = Process.monitor(pid)
      GenServer.stop(pid, :normal)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      restarted_pid = await_restart(pid)

      assert is_pid(restarted_pid)
      refute restarted_pid == pid
      assert {:error, :revoked} = TokenRevocation.check_revoked(jti)
    end
  end

  # Polls for up to five seconds until the supervisor registers a new process.
  defp await_restart(old_pid) do
    poll_restart(old_pid, System.monotonic_time(:millisecond) + 5_000)
  end

  defp poll_restart(old_pid, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    case Process.whereis(TokenRevocation) do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ when remaining > 0 ->
        Process.sleep(min(10, remaining))
        poll_restart(old_pid, deadline)

      other ->
        other
    end
  end

  describe "get_revocation_info/1" do
    test "returns :not_found for non-revoked token", %{jti: jti} do
      assert :not_found = TokenRevocation.get_revocation_info(jti)
    end

    test "returns revocation info for revoked token", %{jti: jti, user_id: user_id} do
      TokenRevocation.revoke_token(jti, user_id: user_id, reason: :test_reason)

      assert {:ok, info} = TokenRevocation.get_revocation_info(jti)
      assert info.jti == jti
      assert info.user_id == user_id
      assert info.reason == :test_reason
      assert %DateTime{} = info.revoked_at
    end
  end

  describe "clear_revocation/1" do
    test "removes revocation for a token", %{jti: jti} do
      TokenRevocation.revoke_token(jti)
      assert {:error, :revoked} = TokenRevocation.check_revoked(jti)

      TokenRevocation.clear_revocation(jti)
      assert :ok = TokenRevocation.check_revoked(jti)
    end
  end
end

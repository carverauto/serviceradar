defmodule ServiceRadarWebNGWeb.Auth.PasskeySerializationDbTest do
  use ServiceRadarWebNG.DataCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Identity.Passkeys
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Auth.Passkeys.WebAuthn

  @moduletag :web_ng_shared_fixture_db
  # Independent database connections model separate web replicas.
  @moduletag sandbox: :unboxed

  test "exactly one of two independent claimants gets the saved challenge" do
    browser = :crypto.strong_rand_bytes(32)
    {:ok, rp} = WebAuthn.relying_party(scheme: "https", host: "monitor.example.org")
    {:ok, _, expected} = WebAuthn.authentication_options(rp)

    on_exit(fn ->
      Repo.query!("DELETE FROM platform.passkey_challenges WHERE session_digest = $1", [:crypto.hash(:sha256, browser)])
    end)

    assert {:ok, _} = Passkeys.start(browser, :authentication, expected)
    parent = self()

    actions =
      for _ <- 1..2 do
        Task.async(fn ->
          Repo.transaction(fn ->
            send(parent, {:ready, self()})
            assert_receive :claim, 10_000
            Passkeys.consume(browser, :authentication)
          end)
        end)
      end

    for %{pid: pid} <- actions, do: assert_receive({:ready, ^pid}, 10_000)
    for %{pid: pid} <- actions, do: send(pid, :claim)
    results = Task.await_many(actions, 10_000)
    assert Enum.count(results, &match?({:ok, {:ok, %{expected: ^expected}}}, &1)) == 1
    assert Enum.count(results, &match?({:ok, {:error, :expired}}, &1)) == 1
  end

  test "an account writer cannot pass an in-progress enrollment or assertion" do
    user = user_fixture()
    parent = self()

    lock =
      Task.async(fn ->
        Passkeys.locked(user.id, fn _user ->
          send(parent, :locked)
          assert_receive :done, 10_000
          :done
        end)
      end)

    assert_receive :locked, 10_000
    sql = "SELECT id FROM platform.ng_users WHERE id = $1 FOR NO KEY UPDATE NOWAIT"
    id = Ecto.UUID.dump!(user.id)
    assert {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} = Repo.query(sql, [id])
    send(lock.pid, :done)
    assert Task.await(lock, 10_000) == {:ok, :done}
    assert {:ok, %{rows: [[^id]]}} = Repo.query(sql, [id])
  end
end

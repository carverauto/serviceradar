defmodule ServiceRadar.Security.LockoutAccountKeyTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadar.Security.Lockouts

  test "one account has one key, however it is typed" do
    assert Lockouts.account_key(" Alice@Example.COM ") ==
             Lockouts.account_key("alice@example.com")

    refute Lockouts.account_key("bob@example.com") == Lockouts.account_key("alice@example.com")
  end

  test "a letter the database may read as a plain i is not another account" do
    # Capital I with a dot, as one character and as the letter with a combining dot.
    for spelling <- ["adm\u0130n@example.com", "admi\u0307n@example.com"] do
      assert Lockouts.account_key(spelling) == Lockouts.account_key("admin@example.com")
    end
  end

  test "a name too long for a lockout row can still be locked" do
    long = String.duplicate("a", 5_000)

    changeset =
      Ash.Changeset.for_create(AuthLockout, :lock, %{actor_id: Lockouts.account_key(long)},
        authorize?: false
      )

    assert changeset.valid?
    refute Lockouts.account_key(long) == Lockouts.account_key(long <> "b")
  end

  test "a name with a NUL byte, which PostgreSQL text cannot hold, has a key without one" do
    key = Lockouts.account_key("alice\0@example.com")

    refute String.contains?(key, <<0>>)
    refute key == Lockouts.account_key("alice@example.com")
  end

  test "a lockout added under another spelling is stored under the account's key" do
    changeset =
      Ash.Changeset.for_create(AuthLockout, :lock, %{actor_id: "Alice@Example.com"},
        authorize?: false
      )

    assert Ash.Changeset.get_attribute(changeset, :actor_id) ==
             Lockouts.account_key("alice@example.com")
  end
end

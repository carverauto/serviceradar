defmodule ServiceRadarWebNGWeb.PasskeyFixtures do
  @moduledoc "Database fixtures and observations for passkey ceremonies."

  import ExUnit.Assertions
  import ServiceRadarWebNG.AshTestHelpers, only: [system_actor: 0]

  alias ServiceRadar.Identity.Passkey
  alias ServiceRadar.Identity.PasskeyChallenge
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserAuthEvent
  alias ServiceRadar.Repo
  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNGWeb.Auth.PasswordReset

  require Ash.Query

  def assert_no_login(user) do
    current = Ash.get!(User, user.id, actor: system_actor())
    assert {current.last_login_at, current.last_auth_method, current.authenticated_at} == {nil, nil, nil}
    assert [] == login_events(user.id)
  end

  def replace_password(:reset, owner, _password) do
    {:ok, token, _} = Guardian.create_access_token(owner, token_type: "reset")
    PasswordReset.complete(token, "test_replacement_123!")
  end

  def replace_password(:change, owner, password) do
    fields = %{
      current_password: password,
      password: "test_replacement_123!",
      password_confirmation: "test_replacement_123!"
    }

    User.change_password(owner, fields, actor: system_actor())
  end

  def replace_password(:replace, owner, _password),
    do: User.admin_set_password(owner, %{password: "test_replacement_123!"}, actor: system_actor())

  def keys(user_id), do: Passkey |> Ash.Query.filter(user_id == ^user_id) |> Ash.read!(actor: system_actor())

  def challenges(user_id),
    do: PasskeyChallenge |> Ash.Query.filter(user_id == ^user_id) |> Ash.read!(actor: system_actor())

  def login_events(user_id) do
    UserAuthEvent
    |> Ash.Query.filter(user_id == ^user_id and event_type == "login")
    |> Ash.read!(actor: system_actor())
  end

  def expire_enrollment(id) do
    Repo.query!("UPDATE platform.passkey_challenges SET expires_at = now() WHERE user_id = $1", [Ecto.UUID.dump!(id)])
  end

  def lock(user) do
    AuthLockout.lock_actor!(
      %{actor_id: to_string(user.email), reason: "test", expires_at: DateTime.shift(DateTime.utc_now(), hour: 1)},
      actor: system_actor()
    )
  end
end

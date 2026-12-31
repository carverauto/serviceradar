defmodule ServiceRadarWebNG.Auth.LocalPolicy do
  @moduledoc "Persisted permission to use a local password, independent of emergency access."

  def password_only?(%{is_enabled: false}), do: true
  def password_only?(%{mode: :password_only}), do: true
  def password_only?(_settings), do: false

  def allowed?(%{hashed_password: hash} = user, settings) when not is_nil(hash) do
    password_only?(settings) or Map.get(user, :local_login_enabled) == true
  end

  def allowed?(_user, _settings), do: false
end

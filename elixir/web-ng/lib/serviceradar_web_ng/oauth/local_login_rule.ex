defmodule ServiceRadarWebNG.OAuth.LocalLoginRule do
  @moduledoc "What the authorization server needs from the rule on who may sign in with a password."

  alias ServiceRadar.Identity.User

  @type settings :: {:ok, map() | struct()} | {:error, term()}
  @type decision :: :allow | :deny | :undecided

  @doc "Reads the authentication settings to decide with."
  @callback settings() :: settings()

  @doc "Decides for an account. `:undecided` means it depends on settings that could not be read."
  @callback decide(User.t(), settings()) :: decision()
end

defmodule ServiceRadarWebNG.TestSupport.WebTestEnv do
  @moduledoc "Temporary Web-NG settings for serial tests."

  import ExUnit.Callbacks, only: [on_exit: 1]

  def put_env!(key, value), do: put_env!(:serviceradar_web_ng, key, value)

  def put_env!(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(app, key, previous)
        :error -> Application.delete_env(app, key)
      end
    end)
  end
end

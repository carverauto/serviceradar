defmodule ServiceRadarWebNG.TestSupport.WebTestEnv do
  @moduledoc "Temporary Web-NG settings for serial tests."

  import ExUnit.Callbacks, only: [on_exit: 1]

  def put_env!(key, value) do
    previous = Application.fetch_env(:serviceradar_web_ng, key)
    Application.put_env(:serviceradar_web_ng, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:serviceradar_web_ng, key, previous)
        :error -> Application.delete_env(:serviceradar_web_ng, key)
      end
    end)
  end
end

defmodule ServiceRadarWebNGWeb.AppScript do
  @moduledoc """
  The script chunks `app.js` imports statically.

  A browser finds them only after downloading `app.js`, so the root layout
  preloads them. `assets/esbuild.config.mjs` writes the list for production
  builds. Without it (development) nothing is preloaded and pages still work.
  """

  @doc "URLs of the chunks to preload with `app.js`."
  @spec preload_urls() :: [String.t()]
  def preload_urls do
    :serviceradar_web_ng
    |> Application.app_dir("priv/static/assets/js/app_preload.json")
    |> File.read()
    |> case do
      {:ok, json} -> Jason.decode!(json)
      {:error, :enoent} -> []
    end
  end
end

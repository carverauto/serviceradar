defmodule ServiceRadarWebNGWeb.AppScriptTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import Plug.Test

  alias ServiceRadarWebNGWeb.AppScript
  alias ServiceRadarWebNGWeb.Endpoint

  @moduletag :db_free

  test "the root layout preloads the listed chunks ahead of the app.js module" do
    url = "/assets/js/chunks/chunk-LAYOUT01.js"
    replace_static!("app_preload.json", Jason.encode!([url]))

    html =
      %{inner_content: "", flash: %{}, __changed__: nil}
      |> ServiceRadarWebNGWeb.Layouts.root()
      |> rendered_to_string()

    assert [preload] = Regex.run(~r/<link[^>]*rel="modulepreload"[^>]*>/, html)
    assert preload =~ ~s(href="#{url}")
    assert [script] = Regex.run(~r/<script[^>]*app\.js[^>]*>/, html)
    assert script =~ ~s(type="module")
    assert :binary.match(html, preload) < :binary.match(html, script)

    assert [theme] = Regex.run(~r/<script[^>]*theme_init\.js[^>]*>/, html)
    refute theme =~ ~r/type="module"|defer|async/
  end

  test "nothing is preloaded without a built list" do
    replace_static!("app_preload.json", nil)
    assert AppScript.preload_urls() == []
  end

  test "chunks are cached for good" do
    replace_static!("chunks/chunk-SERVED01.js", "export{};")

    served = :get |> conn("/assets/js/chunks/chunk-SERVED01.js") |> Endpoint.call(Endpoint.init([]))

    assert served.status == 200
    assert Plug.Conn.get_resp_header(served, "cache-control") == ["public, max-age=31536000, immutable"]
  end

  # Puts back whatever a local asset build had left there.
  defp replace_static!(name, content) do
    path = Application.app_dir(:serviceradar_web_ng, "priv/static/assets/js/#{name}")
    original = File.read(path)
    put_static!(path, content)

    on_exit(fn ->
      case original do
        {:ok, built} -> File.write!(path, built)
        {:error, :enoent} -> put_static!(path, nil)
      end
    end)
  end

  defp put_static!(path, nil), do: File.rm(path)

  defp put_static!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end
end

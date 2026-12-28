defmodule ServiceRadarWebNGWeb.Components.PluginResultsTest do
  @moduledoc false

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.PluginResults

  @moduletag :unit
  @moduletag :db_free

  test "renders stat card widget" do
    html =
      render_component(&PluginResults.plugin_results/1, %{
        display: [%{"widget" => "stat_card", "label" => "Latency", "value" => "42ms"}]
      })

    assert html =~ "Latency"
    assert html =~ "42ms"
  end

  test "ignores unsupported widgets" do
    html =
      render_component(&PluginResults.plugin_results/1, %{
        display: [%{"widget" => "nope", "label" => "Hidden"}]
      })

    refute html =~ "Hidden"
  end

  test "preserves Markdown structure and literal code text" do
    document =
      LazyHTML.from_fragment(
        render_component(&PluginResults.markdown/1, %{
          content: """
          # Release notes

          `a < b && c`

          ```
          a > b & d
          &lt; stays literal
          ```

              a < b && c

          > Warning

          [Details](https://example.com/notes?a=1&b=2)
          """
        })
      )

    assert document |> LazyHTML.query("h1") |> LazyHTML.text() == "Release notes"
    assert document |> LazyHTML.query("p > code") |> LazyHTML.text() == "a < b && c"

    assert document |> LazyHTML.query("pre > code") |> Enum.map(&LazyHTML.text/1) == [
             "a > b & d\n&lt; stays literal\n",
             "a < b && c\n"
           ]

    assert document |> LazyHTML.query("blockquote p") |> LazyHTML.text() == "Warning"

    assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == [
             "https://example.com/notes?a=1&b=2"
           ]
  end

  test "renders release notes without loading a native Markdown library" do
    assert :code.which(MDExNative.Native) == :non_existing

    content = """
    ~~old~~
    <https://example.org/notes>

    - [x] ready
    - [ ] pending

    | Name | State |
    | ---- | ----- |
    | Agent | Ready |
    """

    document =
      LazyHTML.from_fragment(render_component(&PluginResults.markdown/1, %{content: content}))

    assert LazyHTML.text(LazyHTML.query(document, "del")) == "old"
    assert LazyHTML.attribute(LazyHTML.query(document, "a"), "href") == ["https://example.org/notes"]
    assert LazyHTML.text(LazyHTML.query(document, "p")) == "oldhttps://example.org/notes"
    assert [_] = Enum.to_list(LazyHTML.query(document, "p br"))
    assert [_] = Enum.to_list(LazyHTML.query(document, "input[disabled][checked]"))
    assert [_] = Enum.to_list(LazyHTML.query(document, "input[disabled]:not([checked])"))
    assert LazyHTML.text(LazyHTML.query(document, "table tbody td:last-child")) == "Ready"
  end

  test "renders email autolinks while escaping email-like raw HTML" do
    content = """
    Contact <support@example.org> or <ops+alerts@sub.example.org> or <mailto:alerts@example.org>.

    Literal code `<support@example.org>`.

    <a href="mailto:support@example.org" onclick="alert(1)">mail</a>

    <img/src=x@y.z>
    """

    document =
      LazyHTML.from_fragment(render_component(&PluginResults.markdown/1, %{content: content}))

    assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == [
             "mailto:support@example.org",
             "mailto:ops+alerts@sub.example.org",
             "mailto:alerts@example.org"
           ]

    assert document |> LazyHTML.query("a") |> Enum.map(&LazyHTML.text/1) == [
             "support@example.org",
             "ops+alerts@sub.example.org",
             "alerts@example.org"
           ]

    assert document |> LazyHTML.query("code") |> LazyHTML.text() == "<support@example.org>"
    assert Enum.empty?(LazyHTML.query(document, "img, [onclick]"))
    assert LazyHTML.text(document) =~ ~s{<a href="mailto:support@example.org" onclick="alert(1)">mail</a>}
    assert LazyHTML.text(document) =~ "<img/src=x@y.z>"
  end

  test "renders checkboxes for both tight and loose task lists" do
    content = """
    - [X] **tight done**
    - [ ] tight pending

    ---

    - [x] loose ready

      Extra detail.

    - [ ] loose pending
    """

    document =
      LazyHTML.from_fragment(render_component(&PluginResults.markdown/1, %{content: content}))

    assert [_] = Enum.to_list(LazyHTML.query(document, "li > input[type='checkbox'][disabled][checked]"))
    assert [_] = Enum.to_list(LazyHTML.query(document, "li > input[type='checkbox'][disabled]:not([checked])"))
    assert [_] = Enum.to_list(LazyHTML.query(document, "li > p > input[type='checkbox'][disabled][checked]"))
    assert [_] = Enum.to_list(LazyHTML.query(document, "li > p > input[type='checkbox'][disabled]:not([checked])"))
    assert document |> LazyHTML.query("li strong") |> LazyHTML.text() == "tight done"

    text = LazyHTML.text(document)
    refute text =~ "[x]"
    refute text =~ "[X]"
    refute text =~ "[ ]"
    assert text =~ "loose ready"
    assert text =~ "Extra detail."
    assert text =~ "loose pending"
  end

  test "preserves numeric start attribute on ordered lists while stripping invalid attributes" do
    content = """
    3. Restart the agent
    4. Verify status

    ---

    1. First step
    2. Second step

    ---

    1. Hardened step
    {: start="bad" onclick="alert(1)"}
    """

    document =
      LazyHTML.from_fragment(render_component(&PluginResults.markdown/1, %{content: content}))

    lists = Enum.to_list(LazyHTML.query(document, "ol"))
    assert length(lists) == 3

    [started_list, default_list, hardened_list] = lists

    assert LazyHTML.attribute(started_list, "start") == ["3"]

    assert started_list |> LazyHTML.query("li") |> Enum.map(&LazyHTML.text/1) == [
             "Restart the agent",
             "Verify status"
           ]

    assert LazyHTML.attribute(default_list, "start") == []
    assert LazyHTML.attribute(hardened_list, "start") == []
    assert Enum.empty?(LazyHTML.query(document, "[onclick]"))
  end

  test "escapes raw HTML in Markdown content" do
    content = """
    <script>alert(1)</script>

    <img src='icon.svg' onerror='fallback()'>
    """

    document =
      LazyHTML.from_fragment(render_component(&PluginResults.markdown/1, %{content: content}))

    assert Enum.empty?(LazyHTML.query(document, "script, img, [onerror]"))
    assert LazyHTML.text(document) =~ "<script>alert(1)</script>"
    assert LazyHTML.text(document) =~ "<img src='icon.svg' onerror='fallback()'>"
  end

  test "preserves attribute-like text in code and prose" do
    for literal <- [
          "<img src='icon.svg' onerror='fallback()'>",
          "<a href='javascript:alert(1)' onclick='fallback()'>Example</a>",
          "href='notes' src='icon.svg' onload='ready()'"
        ] do
      content = "`#{literal}`\n\n```\n#{literal}\n```\n\n    #{literal}\n"

      document =
        LazyHTML.from_fragment(render_component(&PluginResults.markdown/1, %{content: content}))

      assert document
             |> LazyHTML.query("code")
             |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim())) ==
               [literal, literal, literal]
    end

    prose = "Use href='notes' src='icon.svg' onload='ready()' as an example."

    document =
      LazyHTML.from_fragment(render_component(&PluginResults.markdown/1, %{content: prose}))

    assert document |> LazyHTML.query("p") |> LazyHTML.text() == prose

    title = "href='notes' src='icon.svg' onerror='fallback()'"

    document =
      LazyHTML.from_fragment(
        render_component(&PluginResults.markdown/1, %{
          content: "[Details](https://example.com/notes \"#{title}\")"
        })
      )

    assert document |> LazyHTML.query("a") |> LazyHTML.attribute("title") == [title]

    assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == [
             "https://example.com/notes"
           ]
  end

  test "sanitizes javascript links in markdown widget content" do
    html =
      render_component(&PluginResults.plugin_results/1, %{
        display: [%{"widget" => "markdown", "content" => "[click](javascript:alert(1))"}]
      })

    refute html =~ "javascript:alert(1)"
    assert html =~ ~s(href="#")
  end

  test "sanitizes dangerous src protocols in markdown widget content" do
    html =
      render_component(&PluginResults.plugin_results/1, %{
        display: [%{"widget" => "markdown", "content" => "![x](javascript:alert(1))"}]
      })

    refute html =~ "javascript:alert(1)"
    assert html =~ ~s(src="")
  end
end

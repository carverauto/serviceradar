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

  test "renders email and tel autolinks across both callers while escaping raw HTML and disallowed schemes" do
    content = """
    Contact <support@example.org>, <o'brien@example.org>, <ops+alerts@sub.example.org>,
    <mailto:alerts@example.org>, or <tel:+15550100>.

    Literal code `<o'brien@example.org>` and `<tel:+15550100>`.

    ```
    <o'brien@example.org>
    <tel:+15550100>
    ```

        <tel:+15550100>

    Disallowed <javascript:alert(1)> and <ftp://example.org/file>.

    <a href="mailto:support@example.org" onclick="alert(1)">mail</a>

    <img/src=x@y.z>
    """

    for document <- render_both(content) do
      assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == [
               "mailto:support@example.org",
               "mailto:o'brien@example.org",
               "mailto:ops+alerts@sub.example.org",
               "mailto:alerts@example.org",
               "tel:+15550100"
             ]

      assert document |> LazyHTML.query("a") |> Enum.map(&LazyHTML.text/1) == [
               "support@example.org",
               "o'brien@example.org",
               "ops+alerts@sub.example.org",
               "mailto:alerts@example.org",
               "tel:+15550100"
             ]

      assert document |> LazyHTML.query("p > code") |> Enum.map(&LazyHTML.text/1) == [
               "<o'brien@example.org>",
               "<tel:+15550100>"
             ]

      assert document |> LazyHTML.query("pre > code") |> Enum.map(&LazyHTML.text/1) == [
               "<o'brien@example.org>\n<tel:+15550100>\n",
               "<tel:+15550100>\n"
             ]

      assert Enum.empty?(LazyHTML.query(document, "img, [onclick]"))
      text = LazyHTML.text(document)
      assert text =~ "<javascript:alert(1)>"
      assert text =~ "<ftp://example.org/file>"
      assert text =~ ~s{<a href="mailto:support@example.org" onclick="alert(1)">mail</a>}
      assert text =~ "<img/src=x@y.z>"
    end
  end

  test "escapes raw HTML without activating Markdown syntax inside tags, comments, or raw elements" do
    content = """
    <div title="![status](/status.svg)">

    <div title="[click](https://example.org/hidden)">

    <span data-note="*em* **strong** ~~del~~ `code`">plain</span>

    <div title=![unquoted](/unquoted.svg)>

    <!-- ![comment](/comment.svg) [hidden](https://example.org/comment) **bold** -->

    <script>const img = "![script](/script.svg)";</script>

    Inline <div title="![inline](/inline.svg)"> with **real** [docs](https://example.org/docs).
    """

    for document <- render_both(content) do
      assert Enum.empty?(LazyHTML.query(document, "img, script, em, del, code"))
      assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == ["https://example.org/docs"]
      assert document |> LazyHTML.query("strong") |> Enum.map(&LazyHTML.text/1) == ["real"]

      text = LazyHTML.text(document)
      assert text =~ ~s{<div title="![status](/status.svg)">}
      assert text =~ ~s{<div title="[click](https://example.org/hidden)">}
      assert text =~ ~s{<span data-note="*em* **strong** ~~del~~ `code`">plain</span>}
      assert text =~ "<div title=![unquoted](/unquoted.svg)>"
      assert text =~ "<!-- ![comment](/comment.svg) [hidden](https://example.org/comment) **bold** -->"
      assert text =~ ~s{<script>const img = "![script](/script.svg)";</script>}
      assert text =~ ~s{<div title="![inline](/inline.svg)">}
    end
  end

  test "recognizes quoted attributes, multiline raw tags, and multiline code spans once" do
    content = """
    Example <span title="<!-- draft -->">

    <script
     type="text/plain">

    ![hidden](/hidden.svg)

    </script>

    Use `foo
    <!--` here.

    # Upgrade

    [Docs](https://example.org/docs)

    -->
    """

    for document <- render_both(content) do
      assert Enum.empty?(LazyHTML.query(document, "img, script, span"))
      assert document |> LazyHTML.query("h1") |> Enum.map(&LazyHTML.text/1) == ["Upgrade"]
      assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == ["https://example.org/docs"]
      assert document |> LazyHTML.query("code") |> LazyHTML.text() == "foo <!--"

      text = LazyHTML.text(document)
      refute text =~ "SRMD"
      assert text =~ ~s{Example <span title="<!-- draft -->">}
      assert text =~ ~s{type="text/plain">}
      assert text =~ "![hidden](/hidden.svg)"
    end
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

  test "indented examples cannot swallow later Markdown" do
    for {code, closer} <- [
          {"<!-- example", "-->"},
          {"<![CDATA[", "]]>"},
          {"<?xml", "?>"},
          {"<script>", "</script>"}
        ],
        document <-
          render_both("    #{code}\n\n# Upgrade\n\n [One](/one)\n\n  [Docs](/docs)\n\n   - [x] ready\n\n  #{closer}") do
      assert document |> LazyHTML.query("pre > code") |> LazyHTML.text() == code <> "\n"
      assert document |> LazyHTML.query("h1") |> LazyHTML.text() == "Upgrade"
      assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == ["/one", "/docs"]
      assert [_] = Enum.to_list(LazyHTML.query(document, "li input[disabled][checked]"))
    end
  end

  test "preserves complete multiline HTML comments, CDATA, PIs, and raw elements across blank lines" do
    content = """
    Notes <!-- draft

    ```
    code
    ```

    - [x] fake task

    > fake quote

    | A | B |
    | - | - |

    # ![hidden](/hidden.svg) --> **after** [Docs](https://example.org/docs)

    <![CDATA[ example

    # ![cdata](/cdata.svg) ]]>

    <?xml example

    - ![pi](/pi.svg) ?>

    <script>
    const a = "![script-a](/a.svg)";

    # ![script-b](/b.svg) </script>

    # Upgrade

    - [x] ready
    """

    for document <- render_both(content) do
      assert Enum.empty?(LazyHTML.query(document, "img, script, pre, table, blockquote"))
      assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == ["https://example.org/docs"]
      assert document |> LazyHTML.query("strong") |> Enum.map(&LazyHTML.text/1) == ["after"]
      assert document |> LazyHTML.query("h1") |> Enum.map(&LazyHTML.text/1) == ["Upgrade"]
      assert [_] = Enum.to_list(LazyHTML.query(document, "li input[disabled][checked]"))

      text = LazyHTML.text(document)

      for expected <- [
            "Notes <!-- draft",
            "```",
            "- [x] fake task",
            "> fake quote",
            "| A | B |",
            "# ![hidden](/hidden.svg) -->",
            "# ![cdata](/cdata.svg) ]]>",
            "- ![pi](/pi.svg) ?>",
            ~s{const a = "![script-a](/a.svg)";},
            "# ![script-b](/b.svg) </script>"
          ] do
        assert text =~ expected
      end
    end
  end

  test "preserves multiline raw HTML tags and comments inside blockquotes without activating attributes" do
    content = """
    > <span
    > title="![hidden](/hidden.svg)">Label</span>

    > > <span
    > > title="[hidden](https://example.org/hidden)">Nested</span>

    - > <span
      > title="![bullet](/bullet.svg)">Bullet</span>

    1. > <span
       > title="[ordered](https://example.org/ordered)">Ordered</span>

    - outer
      - > > <span
        > > title="![nested](/nested.svg)">Deep</span>

    > <!-- note
    >
    > ![quoted](/quoted.svg)
    >
    > -->
    >
    > # Quoted
    >
    > - [x] verified
    >
    > [Ref](https://example.org/ref)
    > <https://example.org/notes>
    > <o'brien@example.org>
    > <tel:+15550100>
    """

    for document <- render_both(content) do
      assert Enum.empty?(LazyHTML.query(document, "img"))

      assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == [
               "https://example.org/ref",
               "https://example.org/notes",
               "mailto:o'brien@example.org",
               "tel:+15550100"
             ]

      assert document |> LazyHTML.query("blockquote h1") |> LazyHTML.text() == "Quoted"
      assert [_] = Enum.to_list(LazyHTML.query(document, "blockquote li input[disabled][checked]"))

      text = LazyHTML.text(document)

      for expected <- [
            ~s{title="![hidden](/hidden.svg)">Label</span>},
            ~s{title="[hidden](https://example.org/hidden)">Nested</span>},
            ~s{title="![bullet](/bullet.svg)">Bullet</span>},
            ~s{title="[ordered](https://example.org/ordered)">Ordered</span>},
            ~s{title="![nested](/nested.svg)">Deep</span>},
            "![quoted](/quoted.svg)"
          ] do
        assert text =~ expected
      end
    end
  end

  test "angle-delimited Markdown destinations retain their URLs and pass through the URL policy" do
    content = """
    [Notes](</notes> "Open notes") ![Status](</status.svg>) [Details]( <#changes> )
    [Mail](<mailto:support@example.org>) [Call](<tel:+15550100>)
    [Contact](<support@example.org>) ![Contact](<support@example.org>)
    [Blocked](<javascript:alert(1)>) ![Blocked](<javascript:alert(2)>) [Ftp](<ftp://example.org/file>)

    Standalone <support@example.org>.
    """

    for document <- render_both(content) do
      assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == [
               "/notes",
               "#changes",
               "mailto:support@example.org",
               "tel:+15550100",
               "#",
               "#",
               "#",
               "mailto:support@example.org"
             ]

      assert document |> LazyHTML.query("a[title]") |> LazyHTML.attribute("title") == ["Open notes"]
      assert document |> LazyHTML.query("img") |> LazyHTML.attribute("src") == ["/status.svg", "", ""]
    end
  end

  test "indented list prose keeps raw attributes literal" do
    for {indent, space} <- [{"    ", " "}, {"    ", "\n    "}, {"    ", "\n  "}, {"  ", "\n    "}, {"\t", "\n  "}],
        document <- render_both("- Item\n\n#{indent}<span#{space}title=\"![hidden](/hidden.svg)\">Label</span>") do
      assert Enum.empty?(LazyHTML.query(document, "img"))
      assert LazyHTML.text(document) =~ ~s{title="![hidden](/hidden.svg)">Label</span>}
    end
  end

  test "multiline indented code blocks preserve de-indented HTML lines" do
    content = "    <span\n    title=\"example\">\n      body\n    </span>\n\n# Upgrade\n\n- [x] ready\n"

    for document <- render_both(content) do
      expected = "<span\ntitle=\"example\">\n  body\n</span>\n"
      assert document |> LazyHTML.query("pre > code") |> LazyHTML.text() == expected
      assert document |> LazyHTML.query("h1") |> LazyHTML.text() == "Upgrade"
      assert [_] = Enum.to_list(LazyHTML.query(document, "li input[disabled][checked]"))
    end
  end

  defp render_both(content) do
    Enum.map(
      [
        render_component(&PluginResults.markdown/1, %{content: content}),
        render_component(&PluginResults.plugin_results/1, %{display: [%{"widget" => "markdown", "content" => content}]})
      ],
      &LazyHTML.from_fragment/1
    )
  end
end

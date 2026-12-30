defmodule ServiceRadarWebNGWeb.Components.PluginResultsTest do
  @moduledoc false

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.PluginResults

  @moduletag :unit
  @moduletag :db_free

  test "renders stat card widget" do
    html = render_widget(%{"widget" => "stat_card", "label" => "Latency", "value" => "42ms"})
    assert html =~ "Latency"
    assert html =~ "42ms"
  end

  test "ignores unsupported widgets" do
    refute render_widget(%{"widget" => "nope", "label" => "Hidden"}) =~ "Hidden"
  end

  test "preserves Markdown structure and literal code text" do
    document =
      render_md("""
      # Release notes

      `a < b && c`

      ```
      a > b & d
      &lt; stays literal
      ```

          a < b && c

      > Warning

      [Details](https://example.com/notes?a=1&b=2)
      """)

    assert document |> LazyHTML.query("h1") |> LazyHTML.text() == "Release notes"
    assert document |> LazyHTML.query("p > code") |> LazyHTML.text() == "a < b && c"

    assert document |> LazyHTML.query("pre > code") |> Enum.map(&LazyHTML.text/1) ==
             ["a > b & d\n&lt; stays literal\n", "a < b && c\n"]

    assert document |> LazyHTML.query("blockquote p") |> LazyHTML.text() == "Warning"
    assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == ["https://example.com/notes?a=1&b=2"]
  end

  test "renders release notes without loading a native Markdown library" do
    assert :code.which(MDExNative.Native) == :non_existing

    document =
      render_md("""
      ~~old~~
      <https://example.org/notes>

      - [x] ready
      - [ ] pending

      | Name | State |
      | ---- | ----- |
      | Agent | Ready |
      """)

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
    <ops@localhost>, <mailto:alerts@example.org>, or <tel:+15550100>.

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
               "mailto:ops@localhost",
               "mailto:alerts@example.org",
               "tel:+15550100"
             ]

      assert document |> LazyHTML.query("a") |> Enum.map(&LazyHTML.text/1) == [
               "support@example.org",
               "o'brien@example.org",
               "ops+alerts@sub.example.org",
               "ops@localhost",
               "mailto:alerts@example.org",
               "tel:+15550100"
             ]

      assert document |> LazyHTML.query("p > code") |> Enum.map(&LazyHTML.text/1) ==
               ["<o'brien@example.org>", "<tel:+15550100>"]

      assert document |> LazyHTML.query("pre > code") |> Enum.map(&LazyHTML.text/1) ==
               ["<o'brien@example.org>\n<tel:+15550100>\n", "<tel:+15550100>\n"]

      assert Enum.empty?(LazyHTML.query(document, "img, [onclick]"))
      text = LazyHTML.text(document)

      for expected <- [
            "<javascript:alert(1)>",
            "<ftp://example.org/file>",
            ~s{<a href="mailto:support@example.org" onclick="alert(1)">mail</a>},
            "<img/src=x@y.z>"
          ] do
        assert text =~ expected
      end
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

    <pre>![pre](/pre.svg) [pre-link](https://example.org/pre)</pre>

    <span title="first

    ![blank-prose](/blank-prose.svg) [blank-link](https://example.org/blank)">BlankProse</span>

    Inline <div title="![inline](/inline.svg)"> with **real** [docs](https://example.org/docs).
    """

    for document <- render_both(content) do
      assert Enum.empty?(LazyHTML.query(document, "img, script, pre, em, del, code"))
      assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == ["https://example.org/docs"]
      assert document |> LazyHTML.query("strong") |> Enum.map(&LazyHTML.text/1) == ["real"]
      text = LazyHTML.text(document)

      for expected <- [
            ~s{<div title="![status](/status.svg)">},
            ~s{<div title="[click](https://example.org/hidden)">},
            ~s{<span data-note="*em* **strong** ~~del~~ `code`">plain</span>},
            "<div title=![unquoted](/unquoted.svg)>",
            "<!-- ![comment](/comment.svg) [hidden](https://example.org/comment) **bold** -->",
            ~s{<script>const img = "![script](/script.svg)";</script>},
            "<pre>![pre](/pre.svg) [pre-link](https://example.org/pre)</pre>",
            ~s{<span title="first},
            ~s{![blank-prose](/blank-prose.svg) [blank-link](https://example.org/blank)">BlankProse</span>},
            ~s{<div title="![inline](/inline.svg)">}
          ] do
        assert text =~ expected
      end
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
    document =
      render_md(
        "- [X] **tight done**\n- [ ] tight pending\n\n---\n\n" <>
          "- [x] loose ready\n\n  Extra detail.\n\n- [ ] loose pending\n"
      )

    for selector <- [
          "li > input[type='checkbox'][disabled][checked]",
          "li > input[type='checkbox'][disabled]:not([checked])",
          "li > p > input[type='checkbox'][disabled][checked]",
          "li > p > input[type='checkbox'][disabled]:not([checked])"
        ] do
      assert [_] = Enum.to_list(LazyHTML.query(document, selector))
    end

    assert document |> LazyHTML.query("li strong") |> LazyHTML.text() == "tight done"
    text = LazyHTML.text(document)
    for absent <- ["[x]", "[X]", "[ ]"], do: refute(text =~ absent)
    for present <- ["loose ready", "Extra detail.", "loose pending"], do: assert(text =~ present)
  end

  test "preserves numeric start attribute on ordered lists while stripping invalid attributes" do
    document =
      render_md(
        "3. Restart the agent\n4. Verify status\n\n---\n\n" <>
          "1. First step\n2. Second step\n\n---\n\n" <>
          ~s|1. Hardened step\n{: start="bad" onclick="alert(1)"}\n|
      )

    [started_list, default_list, hardened_list] = Enum.to_list(LazyHTML.query(document, "ol"))
    assert LazyHTML.attribute(started_list, "start") == ["3"]
    assert started_list |> LazyHTML.query("li") |> Enum.map(&LazyHTML.text/1) == ["Restart the agent", "Verify status"]
    assert LazyHTML.attribute(default_list, "start") == []
    assert LazyHTML.attribute(hardened_list, "start") == []
    assert Enum.empty?(LazyHTML.query(document, "[onclick]"))
  end

  test "escapes raw HTML in Markdown content" do
    document = render_md("<script>alert(1)</script>\n\n<img src='icon.svg' onerror='fallback()'>\n")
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
      document = render_md("`#{literal}`\n\n```\n#{literal}\n```\n\n    #{literal}\n")
      codes = document |> LazyHTML.query("code") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      assert codes == [literal, literal, literal]
    end

    prose = "Use href='notes' src='icon.svg' onload='ready()' as an example."
    assert prose |> render_md() |> LazyHTML.query("p") |> LazyHTML.text() == prose

    title = "href='notes' src='icon.svg' onerror='fallback()'"
    document = render_md("[Details](https://example.com/notes \"#{title}\")")
    assert document |> LazyHTML.query("a") |> LazyHTML.attribute("title") == [title]
    assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") == ["https://example.com/notes"]
  end

  test "sanitizes javascript links in markdown widget content" do
    html = render_widget(%{"widget" => "markdown", "content" => "[click](javascript:alert(1))"})
    refute html =~ "javascript:alert(1)"
    assert html =~ ~s(href="#")
  end

  test "sanitizes dangerous src protocols in markdown widget content" do
    html = render_widget(%{"widget" => "markdown", "content" => "![x](javascript:alert(1))"})
    refute html =~ "javascript:alert(1)"
    assert html =~ ~s(src="")
  end

  test "indented examples cannot swallow later Markdown" do
    for {code, closer} <- [{"<!-- example", "-->"}, {"<![CDATA[", "]]>"}, {"<?xml", "?>"}, {"<script>", "</script>"}],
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

    > - > <span
    > > title="![alt-compact](/alt-compact.svg)">AltCompact</span>

    > 1. > <span
    >    > title="![alt-ordered](/alt-ordered.svg)">AltOrdered</span>

    > <span
    > title="a > b">First</span>
    > <span
    > title="![pair](/pair.svg)">Second</span>

    > <span title="first
    >
    > ![blank-quote](/blank-quote.svg) [blank-qlink](https://example.org/blank-q)">BlankQuote</span>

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

    > <span title="draft
    >
    # AfterQuote
    - [x] outside
    Use `">`
    """

    for document <- render_both(content) do
      assert Enum.empty?(LazyHTML.query(document, "img"))

      assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") ==
               ["https://example.org/ref", "https://example.org/notes", "mailto:o'brien@example.org", "tel:+15550100"]

      assert document |> LazyHTML.query("blockquote h1") |> LazyHTML.text() == "Quoted"
      assert document |> LazyHTML.query("h1") |> Enum.map(&LazyHTML.text/1) == ["Quoted", "AfterQuote"]
      assert [_] = Enum.to_list(LazyHTML.query(document, "blockquote li input[disabled][checked]"))
      assert [_, _] = Enum.to_list(LazyHTML.query(document, "li input[disabled][checked]"))

      text = LazyHTML.text(document)

      for expected <- [
            ~s{title="![hidden](/hidden.svg)">Label</span>},
            ~s{title="[hidden](https://example.org/hidden)">Nested</span>},
            ~s{title="![bullet](/bullet.svg)">Bullet</span>},
            ~s{title="[ordered](https://example.org/ordered)">Ordered</span>},
            ~s{title="![nested](/nested.svg)">Deep</span>},
            ~s{title="![alt-compact](/alt-compact.svg)">AltCompact</span>},
            ~s{title="![alt-ordered](/alt-ordered.svg)">AltOrdered</span>},
            ~s{title="a > b">First</span>},
            ~s{title="![pair](/pair.svg)">Second</span>},
            ~s{![blank-quote](/blank-quote.svg) [blank-qlink](https://example.org/blank-q)">BlankQuote</span>},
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
      assert document |> LazyHTML.query("a") |> LazyHTML.attribute("href") ==
               ["/notes", "#changes", "mailto:support@example.org", "tel:+15550100"] ++
                 ["#", "#", "#", "mailto:support@example.org"]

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

  defp render_md(content), do: LazyHTML.from_fragment(render_component(&PluginResults.markdown/1, %{content: content}))
  defp render_widget(widget), do: render_component(&PluginResults.plugin_results/1, %{display: [widget]})

  defp render_both(content) do
    [render_md(content), LazyHTML.from_fragment(render_widget(%{"widget" => "markdown", "content" => content}))]
  end
end

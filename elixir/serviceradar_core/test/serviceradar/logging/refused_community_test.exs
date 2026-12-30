defmodule ServiceRadar.Logging.RefusedCommunityTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.SecretRedaction

  # Every value below is invented.

  test "masks a refused SNMP community that a device reports" do
    for label <- ["community name or user name : ", "Community Name: ", "community string="],
        value <- [
          "example-community",
          "#example,value",
          ~s("example value"),
          "'example value'",
          "[REDACTED]"
        ] do
      redacted = SecretRedaction.redact_text("SNMP request refused, #{label}#{value} on host01")
      marker = marker(value)
      assert redacted == "SNMP request refused, #{label}#{marker} on host01"
      assert SecretRedaction.redact_text(redacted) == redacted
    end

    for behind <- [", request refused", ". Request refused", "; refused", " (refused)", ".", "?!"],
        value <- ["example-value", "example,value.1", ~s(example"value), ~S(example\"value)] do
      assert SecretRedaction.redact_text("community name: #{value}#{behind}") ==
               "community name: [REDACTED]#{behind}"
    end
  end

  test "masks a name whose closing quote is missing, up to the end of its line or text" do
    for {value, marker} <- [
          {~s("example-value of...), ~s("[REDACTED]")},
          {~s("example-value\nnext line), ~s("[REDACTED]"\nnext line)},
          {~S(\"example-value\"} up), ~S(\"[REDACTED]\"} up)},
          {~S(\"example-val), ~S(\"[REDACTED]\")},
          {~s(" example value of...), ~s("[REDACTED]")},
          {~s(",example value of...), ~s("[REDACTED]")},
          {~s("example value\nunit "7" up), ~s("[REDACTED]"\nunit "7" up)},
          {"' example value of...", "'[REDACTED]'"},
          {"'example value\nunit '7' up", "'[REDACTED]'\nunit '7' up"},
          {"'example\\'s value of...", "'[REDACTED]'"},
          {"'example value of...", "'[REDACTED]'"},
          {"'example value\nnext line", "'[REDACTED]'\nnext line"},
          {~s('example "value" team), "'[REDACTED]'"},
          {~s('example value"} team), "'[REDACTED]'"}
        ] do
      redacted = SecretRedaction.redact_text("community name: " <> value)
      assert redacted == "community name: " <> marker
      assert SecretRedaction.redact_text(redacted) == redacted
    end
  end

  test "ends a cut name where the text around it ends" do
    for {before, behind} <- [
          {~s({"msg":"), ~s("} up)},
          {~S({\"msg\":\"), ~S(\",\n  \"next\":1} up)}
        ],
        name <- ["'example value", ~s('example "inner" value)] do
      name = if before =~ "\\", do: name |> escape() |> escape(), else: escape(name)
      text = before <> "community name: " <> name <> behind

      assert SecretRedaction.redact_text(text) ==
               before <> "community name: '[REDACTED]'" <> behind
    end
  end

  test "ends a name in front of the next label" do
    # A line break or a tab can stand in serialized JSON.
    for line_break <- ["\n", "\r\n", ~S(\n), ~S(\\n), ~S(\n\t), ~S(\\r\\n\\t), ";", ", "],
        {first, clean} <- [{"", ""}, {" ", " "}, {" example-one", " [REDACTED]"}] do
      text = &"community name:#{&1}#{line_break}community string: #{&2} on host01"

      assert SecretRedaction.redact_text(text.(first, "example-two")) ==
               text.(clean, "[REDACTED]")
    end

    assert SecretRedaction.redact_text("community name: \nnext line") ==
             "community name: \nnext line"
  end

  test "keeps a text that names no community" do
    # No name was reported, and the quote ends the text around it.
    assert SecretRedaction.redact_text(~s(event {"msg":"community name: "})) ==
             ~s(event {"msg":"community name: "})

    for behind <- [~s(", "next":"up"}), ~s(" ,"next":["up"]}), ~s("}]), ~s("\nnext "line")] do
      text = ~s([{"msg":"community name: ) <> behind
      assert SecretRedaction.redact_text(text) == text
    end

    for text <- ["community name changed", "community names: a, b", "route community: 64500:100"] do
      assert SecretRedaction.redact_text(text) == text
    end
  end

  test "masks a name that begins with a marker" do
    for name <- ["[REDACTED]-example", "[redacted],example", ~s([REDACTED]"example)] do
      assert SecretRedaction.redact_text("community name: #{name}, refused") ==
               "community name: [REDACTED], refused"
    end

    for marker <- ["[REDACTED]", "[redacted]"], behind <- ["", ", refused", ". Refused"] do
      text = "community name: " <> marker <> behind
      assert SecretRedaction.redact_text(text) == text
    end
  end

  test "takes a quote for the end of a text only when the text around the name is quoted" do
    for name <- [
          ~s("] example"),
          ~s("}, example"),
          ~s(",7] example"),
          "'] example'",
          "', 7] example'"
        ],
        before <- ["", ~s(unit "7" up, ), ~s(it's 5" wide, )] do
      marker = marker(name)

      assert SecretRedaction.redact_text(before <> "community name: " <> name <> " up") ==
               before <> "community name: " <> marker <> " up"
    end
  end

  test "keeps what stands behind the text in a document" do
    for name <- ["example", "'example", ~s("example value")],
        document <- [&[&1, 7], &[&1, -1.5e3], &[&1, true, "up"], &[&1, nil], &[&1], &%{&1 => 1}],
        encode <- [&Jason.encode!/1, &(&1 |> Jason.encode!() |> Jason.encode!())] do
      marker = marker(name)

      assert SecretRedaction.redact_text(
               "event " <> encode.(document.("community name: " <> name))
             ) ==
               "event " <> encode.(document.("community name: " <> marker))
    end

    assert SecretRedaction.redact_text("%{'msg' => 'x', 'n': ['community name: ',7]}") ==
             "%{'msg' => 'x', 'n': ['community name: ',7]}"
  end

  test "leaves a document readable, however often it was encoded" do
    names = [
      "example-value",
      ~s(example"value),
      ~s("example value"),
      ~s("example \\"inner\\" value"),
      ~s("example \\\\ value"),
      "'example value'",
      "'example \\'inner\\' value'",
      ~s('example "inner"} value'),
      ~s("example value of),
      "'example's value of"
    ]

    for name <- names, layers <- 0..3 do
      encode = fn text ->
        Enum.reduce(1..layers//1, text, &Jason.encode!(%{"msg" => &2, "next#{&1}" => "up"}))
      end

      decode = fn text ->
        Enum.reduce(1..layers//1, text, fn _layer, text -> Jason.decode!(text)["msg"] end)
      end

      marker = marker(name)
      redacted = SecretRedaction.redact_text("event " <> encode.("community name: " <> name))
      assert "event " <> document = redacted
      assert decode.(document) == "community name: " <> marker
      assert SecretRedaction.redact_text(redacted) == redacted
    end
  end

  defp marker("\"" <> _name), do: ~s("[REDACTED]")
  defp marker("'" <> _name), do: "'[REDACTED]'"
  defp marker(_name), do: "[REDACTED]"

  defp escape(text), do: text |> Jason.encode!() |> String.slice(1..-2//1)
end

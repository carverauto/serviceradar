defmodule ServiceRadar.Observability.SnmpCommunityScrubWarehouseTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Observability.SnmpCommunityScrub.Filter
  alias ServiceRadar.Observability.SnmpCommunityScrub.Warehouse
  alias ServiceRadar.Observability.SnmpCommunityScrub.WarehouseMask

  test "copy searches use the longest unchanged fragment across serialized text and JSON columns" do
    for {words, fragment} <- [
          {~s("down"), "down"},
          {"via\\router/3", "router"},
          {"up\e[1m\ncafé", "café"},
          {"50%_[a]", "50%_[a]"}
        ],
        type <- [:text, :jsonb, :json_text, :jsonb_array] do
      assert Filter.stored_words(words, type) == [fragment]
    end
  end

  test "escaped punctuation and controls alone still select the copy without matching empty text" do
    for words <- ["\"", "\\", "/", "\e", "\v\"\\", "\n/\t"] do
      assert Enum.any?(Filter.stored_words(words, :text), &String.contains?(words, &1))

      Enum.reduce(1..4, words, fn _, text ->
        document = Jason.encode!(%{"message" => [text]})

        for type <- [:text, :jsonb, :json_text, :jsonb_array] do
          fragments = Filter.stored_words(words, type)
          refute "" in fragments
          assert Enum.any?(fragments, &String.contains?(document, &1))
        end

        document
      end)
    end
  end

  test "an error of the warehouse itself is not taken for a refused row" do
    for message <- [
          "Failed to load data into tablet 1, because of too many versions, limit: 1000",
          "Memory of query_pool exceed limit. try consume:1 Used: 2, Limit: 1.",
          "Backend node not found. Check if any backend node is down.",
          "Getting analyzing error. Detail message: Tablet lost replicas. Check if any backend is down or not.",
          "killed manually: kill query 1",
          "Access denied; you need (at least one of) the UPDATE privilege(s) on TABLE logs for this operation."
        ] do
      assert Warehouse.error_kind("(1064) " <> message) == :unavailable, message
    end

    assert Warehouse.error_kind("(5024) Query reached its timeout of 120 seconds") == :too_long

    for message <- [
          "Insert has filtered data, txn_id = 1, tracking sql = select tracking_log",
          "Getting analyzing error. Detail message: Column 'a' cannot be resolved."
        ] do
      assert Warehouse.error_kind("(1064) " <> message) == :refused, message
    end
  end

  test "a mask uses Unicode code points and never sends the surrounding text to the server" do
    original = "a\u0301🌠 team-one: north/south"
    clean = "a\u0301🌠 [REDACTED]: [REDACTED]/south"
    assert {:ok, sql} = WarehouseMask.expression("body", original, clean, :text)

    assert sql ==
             "concat(substr(`body`, 1, 4), '[REDACTED]', substr(`body`, 13, 2), " <>
               "'[REDACTED]', substr(`body`, 20, 6))"
  end

  test "the mask must fit the column in bytes even with multibyte text" do
    prefix = String.duplicate("é", 524_283)
    clean = prefix <> "[REDACTED]"
    assert byte_size(clean) == 1_048_576
    assert {:ok, _} = WarehouseMask.expression("body", prefix <> "abc", clean, :text)

    assert :refused =
             WarehouseMask.expression("body", "x" <> prefix <> "abc", "x" <> clean, :text)
  end

  test "keeps JSON order, escapes and large fractional numbers while deleting raw varbinds" do
    unchanged = ~S("note": "keep \"this\"", "fraction": 0.1234567890123456789)

    for raw <- [~S({"raw":"octets","value":"sample"}), ~S({"value":"sample", "raw":"octets"})] do
      original = "{#{unchanged}, \"binds\":[#{raw}]}"
      clean = ~s({"binds":[{"value":"[REDACTED]"}],#{unchanged}})
      assert {:ok, sql} = WarehouseMask.expression("attributes", original, clean, :json_text)
      refute sql =~ "sample"
      refute sql =~ "octets"

      assert sql |> apply_slices(original) |> Jason.decode!(floats: :decimals) ==
               Jason.decode!(clean, floats: :decimals)
    end
  end

  test "edits an escaped JSON string without rewriting its other Unicode characters" do
    original = ~S({"note":"caf\u00e9 \/ \ud83d\udca1 sample \\done"})
    clean = Jason.encode!(%{"note" => "café / 💡 [REDACTED] \\done"})
    assert {:ok, sql} = WarehouseMask.expression("attributes", original, clean, :json_text)
    assert apply_slices(sql, original) == String.replace(original, "sample", "[REDACTED]")
  end

  test "refuses an unrelated edit or an unreadable document instead of emitting literal data" do
    for {text, clean, type} <- [
          {"one", "two", :text},
          {"aXb", "c[REDACTED]b", :text},
          {"one", "[REDACTED]two", :text},
          {"{", "{}", :json_text},
          {~s({"a":"b"}), ~s({"x":"[REDACTED]"}), :json_text}
        ] do
      assert :refused = WarehouseMask.expression("attributes", text, clean, type)
    end
  end

  defp apply_slices(sql, original) do
    ~r/substr\(`attributes`, (\d+), (\d+)\)|'\[REDACTED\]'/
    |> Regex.scan(sql)
    |> Enum.map_join(fn
      ["'[REDACTED]'"] ->
        "[REDACTED]"

      [_, from, count] ->
        original
        |> String.codepoints()
        |> Enum.slice(String.to_integer(from) - 1, String.to_integer(count))
        |> Enum.join()
    end)
  end
end

defmodule ServiceRadar.Logging.SnmpTrapCopiesTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpTrapCopies
  alias ServiceRadar.Logging.StoredTrapRedaction
  alias ServiceRadar.Notifications.Dedupe
  alias ServiceRadar.Notifications.Grouping
  alias ServiceRadar.Observability.EventTitle

  # Every value below is invented.
  @name "SNMP trap 1.3.6.1.4.1.99999.0.1"
  @head @name <> " from 192.0.2.10: "
  @community "example value of host01"

  test "enclosing attributes identify escaped JSON text and the plain messages copied from it" do
    for value <- [~s(example"secret), ~S(example\secret), "example-plain"],
        key <- ["message", "body"] do
      message = "unit 7 sent #{value} today"
      masked = "unit 7 sent [REDACTED] today"
      attrs = %{"snmp" => %{"community" => value, "varbinds" => []}}

      others =
        if key == "message", do: %{}, else: %{"note" => value, "bgp" => %{"community" => value}}

      body = Jason.encode!(Map.put(others, key, message))
      expected = Jason.encode!(Map.put(others, key, masked))
      log = %{"body" => body, "attributes" => Jason.encode!(attrs)}

      assert {clean, [_ | _] = forms} = StoredTrapRedaction.redact(log, ["attributes"])
      assert clean["body"] == expected
      assert StoredTrapRedaction.checked?(clean, ["attributes"], "snmp")
      assert SecretRedaction.redact_log_text(log, body) == expected

      event = %{"message" => body, "unmapped" => %{"log_attributes" => attrs}}
      row = %{"input_values" => Jason.encode!(%{"event" => event, "note" => message})}

      assert {action, [_ | _]} = StoredTrapRedaction.redact_traps(row, ["input_values"])

      assert %{"event" => %{"message" => ^expected}, "note" => ^masked} =
               Jason.decode!(action["input_values"])

      copies = %{"title" => "Fired: #{message}", "group_key" => "body=#{body}|site=SITE01"}

      assert StoredTrapRedaction.redact_copies(copies, [], forms) == %{
               "title" => "Fired: #{masked}",
               "group_key" => "body=#{expected}|site=SITE01"
             }

      words = SnmpTrapCopies.copy_words(forms)
      assert Enum.any?(words, &String.contains?(body, &1))
      assert Enum.any?(words, &String.contains?(message, &1))
      refute Enum.any?(words, &String.contains?(&1, "example"))
    end

    for {community, raw_value} <- [
          {"example/value", ~S(example\/value)},
          {"example-value", ~S(\u0065xample-value)}
        ] do
      attrs = %{"snmp" => %{"community" => community, "varbinds" => []}}
      body = ~s({"bgp":{"community":"#{raw_value}"},"message":"unit 7 sent #{raw_value} today"})
      expected = ~s({"bgp":{"community":"#{raw_value}"},"message":"unit 7 sent [REDACTED] today"})
      plain = "unit 7 sent #{community} today"
      masked_plain = "unit 7 sent [REDACTED] today"
      log = %{"body" => body, "attributes" => Jason.encode!(attrs)}

      assert {clean, [_ | _] = forms} = StoredTrapRedaction.redact(log, ["attributes"])
      assert clean["body"] == expected
      assert StoredTrapRedaction.checked?(clean, ["attributes"], "snmp")
      assert SecretRedaction.redact_log_text(log, body) == expected

      assert SecretRedaction.redact_snmp_trap(%{
               "body" => body,
               "attributes" => attrs
             })["body"] == expected

      copies = %{"title" => "Fired: #{plain}", "group_key" => "body=#{body}|site=SITE01"}

      assert StoredTrapRedaction.redact_copies(copies, [], forms) == %{
               "title" => "Fired: #{masked_plain}",
               "group_key" => "body=#{expected}|site=SITE01"
             }
    end
  end

  test "community matches in serialized messages never consume JSON escape syntax" do
    forwarded = %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: pair n"}
    attrs = %{"snmp" => %{"community" => "n", "varbinds" => [forwarded]}}

    for {input, expected} <- [
          {~S(unit n\n next), ~S(unit [REDACTED]\n next)},
          {~S(unit\n next), ~S(unit\n next)},
          {~S(unit pair n\n next), ~S(unit [REDACTED]\n next)},
          {~S(unit n then n again), ~S(unit [REDACTED] then [REDACTED] again)},
          {~S(unit n n), ~S(unit [REDACTED] [REDACTED])},
          {~S(unit n\u0020n), ~S(unit [REDACTED]\u0020[REDACTED])},
          {~S(unit [REDACTED] n\nn), ~S(unit [REDACTED] [REDACTED]\n[REDACTED])}
        ] do
      body = ~s({"message":"#{input}"})
      clean = ~s({"message":"#{expected}"})
      log = %{"body" => body, "attributes" => Jason.encode!(attrs)}

      assert {stored, _} = StoredTrapRedaction.redact(log, ["attributes"])
      assert stored["body"] == clean
      assert SecretRedaction.redact_log_text(log, body) == clean
    end

    body = ~S({"body":"unit n\n next","bgp":{"community":"n"},"note":"n"})
    clean = ~S({"body":"unit [REDACTED]\n next","bgp":{"community":"n"},"note":"n"})
    log = %{"body" => "n #{body} n", "attributes" => Jason.encode!(attrs)}
    expected = "[REDACTED] #{clean} [REDACTED]"
    assert {stored, forms} = StoredTrapRedaction.redact(log, ["attributes"])
    assert stored["body"] == expected

    assert StoredTrapRedaction.redact_copies(%{"title" => "Fired: " <> log["body"]}, [], forms) ==
             %{"title" => "Fired: " <> expected}
  end

  test "communities spanning or equaling JSON-looking substrings are masked without corrupting JSON" do
    for community <- ["example[123]", ~s(example{"a":1}), "[123]", ~s({"a":1})] do
      attrs = %{"snmp" => %{"community" => community, "varbinds" => []}}
      plain = "unit 7 sent #{community} today"
      masked = "unit 7 sent [REDACTED] today"
      log = %{"body" => plain, "attributes" => Jason.encode!(attrs)}

      assert {clean, [_ | _] = forms} = StoredTrapRedaction.redact(log, ["attributes"])
      assert clean["body"] == masked
      assert StoredTrapRedaction.checked?(clean, ["attributes"], "snmp")
      assert SecretRedaction.redact_log_text(log, plain) == masked

      assert StoredTrapRedaction.redact_copies(%{"title" => "Fired: " <> plain}, [], forms) ==
               %{"title" => "Fired: " <> masked}

      wrapped = Jason.encode!(%{"bgp" => %{"community" => community}, "message" => plain})
      expected = Jason.encode!(%{"bgp" => %{"community" => community}, "message" => masked})
      assert SecretRedaction.redact_log_text(log, wrapped) == expected
      assert StoredTrapRedaction.redact_copies(%{"t" => wrapped}, [], forms)["t"] == expected
    end

    for brace <- ["{", "}"] do
      attrs = %{"snmp" => %{"community" => brace, "varbinds" => []}}
      body = ~s({"bgp":{"community":"keep"},"message":"unit 7 ok"})
      log = %{"body" => body, "attributes" => Jason.encode!(attrs)}
      assert {clean, _} = StoredTrapRedaction.redact(log, ["attributes"])
      assert clean["body"] == body
    end
  end

  describe "a trap's text that was cut" do
    test "in a deduplication key" do
      for field <- ["body=" <> @head, "snmp.detail=", "snmp.community="], shown <- [1, 11, 23] do
        # A key keeps its first 495 bytes, of which the last `shown` are of the community.
        begin = &"site=#{String.duplicate("s", &1)}|#{field}"
        padding = 496 - shown - byte_size(dedupe_key!(begin.(0) <> "x"))
        key = dedupe_key!(begin.(padding) <> @community <> "|zone=" <> String.duplicate("z", 99))
        assert [_text, left] = String.split(key, field)
        assert String.starts_with?(left, String.slice(@community, 0, shown) <> "#")

        redacted = SnmpTrapCopies.redact_copies(key, [{:trap, @community, @name}])
        assert [_text, "[REDACTED]#" <> digest] = String.split(redacted, field)
        assert String.length(digest) == 16
      end
    end

    test "in a grouped notification" do
      # A line keeps 1,000 characters of a description and shows no mark behind them.
      long = @community <> String.duplicate(" long words", 200)

      alerts =
        for id <- ["alert-1", "alert-2"],
            do: %{"id" => id, "title" => "Fired", "description" => @head <> long}

      %{"message" => message} = Grouping.aggregate_snapshots(alerts)
      assert message =~ @head <> "example value"
      redacted = SnmpTrapCopies.redact_copies(message, [{:trap, long, @name}])
      refute redacted =~ "example"
      assert length(String.split(redacted, @head <> "[REDACTED]")) == 3
    end
  end

  test "redacts the rest of a community whose beginning is the community of another trap" do
    for {community, other} <- [
          {"blue", "blue team"},
          {"blue", "blue, team|1"},
          {"blue team", "blue team-1"}
        ],
        {before, behind} <- [
          {@head, ""},
          {@head, " on host01"},
          {"Rule fired: " <> @head, " (1/3 in 300s)"},
          {"site=SITE01|snmp.community=", "|name=host01"}
        ] do
      # The two traps are on different pages, in either order.
      for communities <- [[community, other], [other, community]] do
        redacted =
          Enum.reduce(communities, before <> other <> behind, fn community, text ->
            SnmpTrapCopies.redact_copies(text, [{:trap, community, @name}])
          end)

        assert redacted == before <> "[REDACTED]" <> behind
      end
    end
  end

  test "redacts a community in a text that a template joined to others" do
    for behind <- ["-backup", "_1", ".site01", "/up", ":x"], community <- ["blue", "blue team"] do
      standard = [{:trap, community, @name}]

      assert SnmpTrapCopies.redact_copies("prod-" <> @head <> community <> behind, standard) ==
               "prod-" <> @head <> "[REDACTED]" <> behind

      custom = custom_texts("unit sent " <> community, community)

      assert SnmpTrapCopies.redact_copies("prod-unit sent " <> community <> behind, custom) ==
               "prod-unit sent [REDACTED]" <> behind
    end

    assert SnmpTrapCopies.redact_copies("snmp.community=blue team-backup", [
             {:trap, "blue team", @name}
           ]) == "snmp.community=[REDACTED]-backup"

    for letter <- ["x", "\u00E9"],
        do: refute(SnmpTrapCopies.open_trap_text?(letter <> @head <> "blue"))

    # A letter makes it another word.
    for text <- [
          @head <> "blueberry",
          "unit sent blueberry",
          "x" <> @head <> "blue",
          "\u00E9" <> @head <> "blue",
          "xunit sent blue"
        ],
        texts <- [[{:trap, "blue", @name}], custom_texts("unit sent blue", "blue")],
        do: assert(SnmpTrapCopies.redact_copies(text, texts) == text)
  end

  test "knows the text of a custom rule that begins like the one of a trap" do
    for text <- ["SNMP trap blue", "SNMP trap: blue", "SNMP trap unit: blue"] do
      snmp = %{"community" => "blue", "varbinds" => []}
      redacted = String.replace(text, "blue", "[REDACTED]")

      assert %{"body" => ^redacted} =
               SecretRedaction.redact_snmp_trap(%{
                 "body" => text,
                 "attributes" => %{"snmp" => snmp}
               })

      texts = custom_texts(text, "blue")
      assert SnmpTrapCopies.redact_copies("Fired: " <> text, texts) == "Fired: " <> redacted
      # A statement finds the copy by these words.
      assert [words] = SnmpTrapCopies.copy_words(texts)
      assert words != "" and String.contains?(text, words)
    end

    text = "SNMP trap configuration: blue"
    assert SnmpTrapCopies.redact_copies(text, [{:trap, "blue", @name}]) == text
  end

  test "finds a copy whose words begin inside of the same words" do
    texts = custom_texts("[[blue]]", "blue")
    assert SnmpTrapCopies.redact_copies("[[[blue]]]", texts) == "[[[[REDACTED]]]]"
  end

  test "redacts the whole of a longer community in a group key, and keeps words of a template" do
    for {longer, redacted} <- [
          {"blue-team", "[REDACTED]"},
          {"blue.team|site=SITE01", "[REDACTED]|site=SITE01"},
          {"blue::rule-1", "[REDACTED]::rule-1"}
        ] do
      assert SnmpTrapCopies.redact_copies("snmp.community=" <> longer, [{:trap, "blue", @name}]) ==
               "snmp.community=" <> redacted
    end
  end

  test "redacts the rest of a community in the text of a custom rule" do
    for {before, behind} <- [{"unit sent ", ""}, {"", " down"}, {"unit ", " is up"}],
        {community, other} <- [
          {"blue", "blue team"},
          {"team", "blue team"},
          {"b", "a b c"},
          {"blue", "blue-team"},
          {"team", "blue-team"},
          {"b", "a.b_c"}
        ],
        {in_front, after_it} <- [{"", ""}, {"Fired: ", " (1/3 in 300s)"}] do
      texts =
        for community <- [community, other],
            do: custom_texts(before <> community <> behind, community)

      copy = in_front <> before <> other <> behind <> after_it

      for texts <- [texts, Enum.reverse(texts)] do
        assert Enum.reduce(texts, copy, &SnmpTrapCopies.redact_copies(&2, &1)) ==
                 in_front <> before <> "[REDACTED]" <> behind <> after_it
      end
    end
  end

  test "redacts what the communities of several other traps left of a community" do
    # Every order of three traps, of which two show a part of the third one's community.
    texts = [
      custom_texts("unit sent blue", "blue"),
      custom_texts("team down", "team"),
      custom_texts("unit sent blue green team down", "blue green team")
    ]

    standard = for community <- ["blue", "blue green team"], do: [{:trap, community, @name}]
    team = custom_texts("green team", "team")

    for {copy, texts, expected} <- [
          {"Fired: unit sent blue green team down", texts, "Fired: unit sent [REDACTED] down"},
          {@head <> "blue green team", [team | standard], @head <> "[REDACTED]"}
        ],
        [a, b, c] = texts,
        order <- [[a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a]] do
      assert Enum.reduce(order, copy, &SnmpTrapCopies.redact_copies(&2, &1)) == expected
    end
  end

  test "redacts the rest of a community in the text of a custom rule that was cut" do
    long = "blue team " <> String.duplicate("long words ", 30) <> "end"
    text = "unit sent #{long} and #{long}"
    title = EventTitle.event_title(%{"message" => text})
    assert String.ends_with?(title, "...")

    redacted =
      for texts <- [custom_texts("unit sent blue", "blue"), custom_texts(text, long)],
          reduce: title,
          do: (title -> SnmpTrapCopies.redact_copies(title, texts))

    assert redacted == "unit sent [REDACTED]..."

    # The cut is behind the community, and what is left of that stands in front of it.
    text = "unit sent blue team; " <> String.duplicate("long words ", 30)
    title = EventTitle.event_title(%{"message" => text})
    left = String.replace(title, "blue", "[REDACTED]")

    for title <- [title, left] do
      redacted = SnmpTrapCopies.redact_copies(title, custom_texts(text, "blue team"))
      assert redacted == String.replace(title, ~r/(blue|\[REDACTED\]) team/, "[REDACTED]")
    end
  end

  test "redacts a community that comes first in the text of a custom rule that was cut" do
    community = "example-community"
    text = community <> " sent a notice: " <> String.duplicate("long words ", 120)
    trap_texts = custom_texts(text, community)

    # The words by which a statement finds the copies stand in front of each cut.
    assert "sent a notice:" in SnmpTrapCopies.copy_words(trap_texts)

    for prefix <- ["Fired: ", "Rule example fired for host01: "] do
      title = EventTitle.event_title(%{"message" => prefix <> text})
      assert String.ends_with?(title, "...")

      alerts =
        for id <- ["alert-1", "alert-2"],
            do: %{"id" => id, "title" => "Fired", "description" => prefix <> text}

      key = dedupe_key!("body=" <> prefix <> text)

      for copy <- [title, Grouping.aggregate_snapshots(alerts)["message"], key] do
        redacted = SnmpTrapCopies.redact_copies(copy, trap_texts)
        assert redacted == String.replace(copy, community, "[REDACTED]")
        assert redacted != copy
      end
    end

    # The words can stand on both sides of the community.
    twice = custom_texts("link down link failure detected on port 7", "link")
    assert SnmpTrapCopies.redact_copies("Fired: link down...", twice) == "Fired: link down..."

    assert SnmpTrapCopies.redact_copies("Fired: link down link failure detected o...", twice) ==
             "Fired: [REDACTED] down [REDACTED] failure detected o..."

    # Fewer words can begin any text.
    for copy <- ["Fired: #{community} sent...", "Fired: #{community} sent a notice to host01"],
        do: assert(SnmpTrapCopies.redact_copies(copy, trap_texts) == copy)
  end

  test "keeps a title and a grouped text that show fewer than three words behind a community" do
    for {behind, shown?} <- [
          {String.duplicate("x", 1_200), false},
          {"sent " <> String.duplicate("x", 1_200), false},
          {"sent a notice " <> String.duplicate("x", 1_200), true}
        ] do
      text = "blue " <> behind
      trap_texts = custom_texts(text, "blue")

      for copy <- [EventTitle.event_title(%{"message" => text}), Grouping.member_text(text)] do
        assert byte_size(copy) < byte_size(text)
        redacted = if shown?, do: String.replace(copy, "blue", "[REDACTED]"), else: copy
        assert SnmpTrapCopies.redact_copies(copy, trap_texts) == redacted
      end
    end
  end

  test "redacts the rest of a community where a grouped notification cut the text behind it" do
    text = "unit sent blue team rejected " <> String.duplicate("long words ", 120)

    alerts =
      for id <- ["alert-1", "alert-2"],
          do: %{"id" => id, "title" => "Fired", "description" => "Fired: " <> text}

    %{"message" => message} = Grouping.aggregate_snapshots(alerts)

    # The first redaction changes the length of the lines.
    redacted =
      for trap_texts <- [custom_texts("unit sent blue", "blue"), custom_texts(text, "blue team")],
          reduce: message,
          do: (message -> SnmpTrapCopies.redact_copies(message, trap_texts))

    assert redacted == String.replace(message, "blue team", "[REDACTED]")
  end

  test "redacts a title that shows one field of a custom text" do
    text = "host=host01 msg=login refused for blue team"
    title = EventTitle.event_title(%{"message" => text})
    assert title == "login refused for blue team"

    assert SnmpTrapCopies.redact_copies(title, custom_texts(text, "blue team")) ==
             "login refused for [REDACTED]"

    # The title is cut inside of the community.
    community = "example-community"

    for text <- [
          "host=host01 msg=#{String.duplicate("w ", 86)}#{community} refused",
          "CEF:0|Example|Unit|1|7|#{String.duplicate("w ", 86)}#{community} refused|5|"
        ] do
      title = EventTitle.event_title(%{"message" => text})
      assert String.ends_with?(title, " example-...")

      redacted = SnmpTrapCopies.redact_copies(title, custom_texts(text, community))
      assert redacted == String.replace(title, "example-", "[REDACTED]")
    end
  end

  test "looks for the copies of a custom text by no credential in it" do
    text = "blue login refused, community name: example-refused password=example-two on host01"
    words = SnmpTrapCopies.copy_words(custom_texts(text, "blue"))
    assert words != []
    for words <- words, do: refute(words =~ "example")
    assert Enum.all?(words, &String.contains?(text, &1))
  end

  test "a short custom text is no copy inside of what an operator entered" do
    trap_texts = custom_texts("link down", "link")

    redact = &SnmpTrapCopies.redact_copies(&1, trap_texts, :traps)
    assert redact.(%{"note" => "reset link down now"}) == %{"note" => "reset link down now"}
    assert redact.(%{"note" => "link down"}) == %{"note" => "[REDACTED] down"}
  end

  test "keeps the text behind a redacted community that belongs to no other one" do
    for text <- [@head <> "[REDACTED] on host01", @head <> "[REDACTED]", @head <> "[REDACTED]..."],
        do: assert(SnmpTrapCopies.redact_copies(text, [{:trap, "blue team", @name}]) == text)
  end

  test "keeps a word of another trap's text that is the community of this one" do
    copies = [{:trap, "public", @name}]
    other = "SNMP trap 1.3.6.1.4.1.99999.0.2 from 192.0.2.20: public - port 7 down"
    assert SnmpTrapCopies.redact_copies(other, copies) == other

    # The summary of a grouped notification shows a detail behind the title.
    for head <- [@head, "SNMP trap from 192.0.2.10: "] do
      assert SnmpTrapCopies.redact_copies(head <> "public - port 7 down", copies) ==
               head <> "[REDACTED] - port 7 down"
    end
  end

  test "keeps a word that a varbind shows, also where a title joined its blanks" do
    text = "public sent: SSID  public  down"
    varbind = %{"oid" => "1.3.6.1.4.1.99999.1.1", "value" => "OCTET STRING: SSID  public  down"}
    snmp = %{"community" => "public", "varbinds" => [varbind]}
    trap_texts = SnmpTrapCopies.trap_texts(text, %{"snmp" => snmp})

    assert SnmpTrapCopies.redact_copies(EventTitle.title_text(text), trap_texts) ==
             "[REDACTED] sent: SSID public down"
  end

  defp custom_texts(text, community),
    do: SnmpTrapCopies.trap_texts(text, %{"snmp" => %{"community" => community}})

  defp dedupe_key!(group_key) do
    metadata = %{"incident_rule_id" => "rule-1", "incident_group_key" => group_key}
    {:ok, key} = Dedupe.dedupe_key(%{metadata: metadata})
    key
  end
end

defmodule ServiceRadar.Logging.SnmpGroupKeyTest do
  @moduledoc "How grouped trap alerts retain evaluator identity and mask public copies."
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.SnmpCopyForms
  alias ServiceRadar.Logging.StoredTrapRedaction
  alias ServiceRadar.Observability.StatefulAlertEngine.IncidentGroup
  alias ServiceRadar.Observability.StatefulAlertEngine.Record

  # Every value below is invented.

  @head "SNMP trap 1.3.6.1.4.1.99999.0.1 from 192.0.2.10: "

  # Each of these characters ends a value for text redaction, or stands in front of the next key.
  @characters [" ", ",", ";", "&", "\"", "'", "}", "]", ")", ">", "|"]
  @fired "Stateful rule example triggered for "

  # These hold a quoted part, or what ServiceRadar itself writes behind a group key.
  @odd_communities ["a|b=c", ~s("a" b), "a\nb", "x (1/3 in 3s) y", "x (1/3 in 3s) - y", "x... y"]

  test "rendering a grouped note masks copies inside template values without changing the input" do
    text = "unit n next day"
    masked = "unit [REDACTED] next day"
    snapshot = note_snapshot(text, masked)
    json = ~S({"details":[{"detail":"Received: unit \u006e next day"}],"other":"n","load":1.00})

    expected =
      ~S({"details":[{"detail":"Received: unit [REDACTED] next day"}],"other":"n","load":1.00})

    plain = Jason.encode!(%{"detail" => "Received: " <> text})
    cleaned = Jason.encode!(%{"detail" => "Received: " <> masked})

    for {value, clean} <- [
          {plain, cleaned},
          {json, expected},
          {Jason.encode!([json]), Jason.encode!([expected])}
        ] do
      event = %{attributes: %{"summary" => value}}

      {^snapshot, _, output} =
        IncidentGroup.remember(snapshot, snapshot, %{group_by: ["note"]}, event)

      assert Record.render_template("Alarm: {summary}", output) == "Alarm: " <> clean

      active = %{"input_values" => Jason.encode!(%{"args" => [value]})}
      evidence = [{:text, [], [{text, masked}]}]

      assert StoredTrapRedaction.redact_only_copies(active, ["input_values"], evidence, :traps) ==
               active
    end
  end

  test "two masked words still identify the whole phrase and neither word alone" do
    first = note_snapshot("link down", "[REDACTED] down")
    second = %{first | group_values: %{"note" => "link [REDACTED]"}}
    rule = %{group_by: ["note"]}
    {retained, _, _} = IncidentGroup.remember(first, second, rule, nil)
    masked = "[REDACTED] [REDACTED]"
    assert retained.diagnostics["masked_group_fields"]["note"] == masked

    for phrase <- ["link down", "[REDACTED] down", "link [REDACTED]", masked] do
      event = %{message: "Received: #{phrase}. Check link or down separately."}
      {^retained, _, output} = IncidentGroup.remember(retained, retained, rule, event)
      assert output.message == "Received: #{masked}. Check link or down separately."
    end
  end

  test "combined multiword group masks keep partial boundaries across reload and rollover" do
    raw = "blue team down"
    first = note_snapshot(raw, "blue team [REDACTED]")
    second = %{first | group_values: %{"note" => "[REDACTED] down"}}
    rule = %{group_by: ["note"]}
    masked = "[REDACTED] [REDACTED]"

    second_event = %{attributes: %{"summary" => "Received: [REDACTED] down"}}
    {retained, _, fired} = IncidentGroup.remember(first, second, rule, second_event)
    assert retained.diagnostics["masked_group_fields"]["note"] == masked
    assert Record.render_template("{summary}", fired) == "Received: #{masked}"

    encoded_diag = Jason.encode!(retained.diagnostics)
    refute encoded_diag =~ "blue"
    refute encoded_diag =~ "team"
    refute encoded_diag =~ "down"

    reloaded = %{retained | diagnostics: Jason.decode!(encoded_diag)}
    rolled = roll_snapshot(reloaded)
    phrases = [raw, "[REDACTED] down", "blue team [REDACTED]", "blue [REDACTED] down", masked]

    for snapshot <- [retained, reloaded, rolled], phrase <- phrases do
      plain = "Received: #{phrase}. Keep blue, team, down, blue team, blue [REDACTED]."
      expected = "Received: #{masked}. Keep blue, team, down, blue team, blue [REDACTED]."
      json = Jason.encode!(%{"detail" => "Received: #{phrase}"})
      expected_json = Jason.encode!(%{"detail" => "Received: #{masked}"})

      event = %{message: plain, attributes: %{"summary" => json}}
      {^snapshot, _, output} = IncidentGroup.remember(snapshot, snapshot, rule, event)
      assert output.message == expected
      assert Record.render_template("{summary}", output) == expected_json
    end
  end

  test "overlapping partial group masks still recognize the phrase without matching words alone" do
    raw = "blue team down"
    first = note_snapshot(raw, "[REDACTED] down")
    second = %{first | group_values: %{"note" => "blue [REDACTED]"}}
    rule = %{group_by: ["note"]}

    {retained, _, _} = IncidentGroup.remember(first, second, rule, nil)
    assert retained.diagnostics["masked_group_fields"]["note"] == "[REDACTED]"

    encoded_diag = Jason.encode!(retained.diagnostics)
    reloaded = %{retained | diagnostics: Jason.decode!(encoded_diag)}

    for phrase <- [raw, "[REDACTED] down", "blue [REDACTED]"] do
      event = %{message: "Received: #{phrase}. Keep blue team or team down separately."}
      {^reloaded, _, output} = IncidentGroup.remember(reloaded, reloaded, rule, event)
      assert output.message == "Received: [REDACTED]. Keep blue team or team down separately."
    end
  end

  test "ambiguous pair masking does not guess a first separator" do
    pairs = [{"blue team down", "[REDACTED] [REDACTED]"}]

    text = "Keep blue [REDACTED] and blue team down."

    assert SnmpCopyForms.redact_text(text, [], pairs, :alert) ==
             "Keep blue [REDACTED] and [REDACTED] [REDACTED]."
  end

  test "an ambiguous group still masks complete copies in serialized alert values" do
    raw = "unit blue team blue team today"
    masked = "unit [REDACTED] [REDACTED] today"
    snapshot = note_snapshot(raw, masked)
    source = ~S({"detail":"Received: unit blue team blue team today","load":1.00})
    escaped = String.replace(source, "blue", ~S(\u0062lue))
    expected = String.replace(source, raw, masked)

    for {value, clean} <- [
          {source, expected},
          {escaped, expected},
          {Jason.encode!([escaped]), Jason.encode!([expected])}
        ] do
      event = %{attributes: %{"summary" => value}, message: "Keep blue and team. #{raw}."}
      rule = %{group_by: ["note"]}
      {^snapshot, _, output} = IncidentGroup.remember(snapshot, snapshot, rule, event)
      assert Record.render_template("{summary}", output) == clean
      assert output.message == "Keep blue and team. #{masked}."
    end

    for phrase <- ["unit [REDACTED] blue team today", "unit blue team [REDACTED] today"] do
      event = %{message: "Received: #{phrase}. Keep blue team."}
      rule = %{group_by: ["note"]}
      {^snapshot, _, output} = IncidentGroup.remember(snapshot, snapshot, rule, event)
      assert output.message == "Received: #{masked}. Keep blue team."
    end
  end

  test "different lengths in an ambiguous group only identify the complete serialized copy" do
    raw = "unit blue team down today"
    masked = "unit [REDACTED] [REDACTED] today"
    snapshot = note_snapshot(raw, masked)
    rule = %{group_by: ["note"]}
    message = Jason.encode!(%{"detail" => "Alarm: #{raw}. Keep unit blue [REDACTED] today."})
    {^snapshot, _, output} = IncidentGroup.remember(snapshot, snapshot, rule, %{message: message})
    assert output.message == String.replace(message, raw, masked)
  end

  test "combined masks with unknown spans retain exact-only phrase matching without partial guesses" do
    raw = "unit blue red green today"
    rule = %{group_by: ["note"]}

    for {first_mask, second_mask} <- [
          {"unit [REDACTED] [REDACTED] green today", "unit blue [REDACTED] [REDACTED] today"},
          {"unit [REDACTED] [REDACTED] green today", "unit blue red [REDACTED] today"},
          {"unit blue red [REDACTED] today", "unit [REDACTED] [REDACTED] green today"}
        ] do
      first = note_snapshot(raw, first_mask)
      second = %{first | group_values: %{"note" => second_mask}}
      ev = %{attributes: %{"summary" => Jason.encode!(%{"detail" => "Seen: #{second_mask}"})}}
      {retained, _, fired} = IncidentGroup.remember(first, second, rule, ev)
      assert retained.diagnostics["masked_group_fields"]["note"] == "[REDACTED]"
      seen = Jason.encode!(%{"detail" => "Seen: [REDACTED]"})
      assert Record.render_template("{summary}", fired) == seen
      encoded_diag = Jason.encode!(retained.diagnostics)
      refute encoded_diag =~ "blue" or encoded_diag =~ "red" or encoded_diag =~ "green"
      reloaded = %{retained | diagnostics: Jason.decode!(encoded_diag)}
      rolled = roll_snapshot(reloaded)
      escaped = ~S({"detail":"Received: unit \u0062lue red green today","load":1.00})
      expected_json = ~S({"detail":"Received: [REDACTED]","load":1.00})

      for snapshot <- [retained, reloaded, rolled] do
        plain = "Received: #{raw}. Keep unit [REDACTED], [REDACTED] today, and blue."
        expected = "Received: [REDACTED]. Keep unit [REDACTED], [REDACTED] today, and blue."
        attrs = %{"summary" => escaped, "nested" => Jason.encode!([escaped])}
        ev = %{message: plain, attributes: attrs}
        {^snapshot, _, output} = IncidentGroup.remember(snapshot, snapshot, rule, ev)
        assert output.message == expected
        assert Record.render_template("{summary}", output) == expected_json
        assert Record.render_template("{nested}", output) == Jason.encode!([expected_json])
      end
    end
  end

  test "adjacent markers and unseparated masks still redact complete phrases in serialized alert values" do
    rule = %{group_by: ["note"]}

    for {raw, masked, expected_masked} <- [
          {"unit [REDACTED]blue today", "unit [REDACTED][REDACTED] today",
           "unit [REDACTED][REDACTED] today"},
          {"unit (blue)(red) today", "unit [REDACTED][REDACTED] today", "unit [REDACTED] today"}
        ] do
      snapshot = note_snapshot(raw, masked)
      source = Jason.encode!(%{"detail" => "Received: #{raw}", "keep" => "blue"})
      escaped_raw = String.replace(raw, "blue", ~S(\u0062lue))
      escaped = String.replace(source, raw, escaped_raw)
      expected = Jason.encode!(%{"detail" => "Received: #{expected_masked}", "keep" => "blue"})

      for {value, clean} <- [
            {source, expected},
            {escaped, expected},
            {Jason.encode!([escaped]), Jason.encode!([expected])}
          ] do
        event = %{attributes: %{"summary" => value}}
        {^snapshot, _, output} = IncidentGroup.remember(snapshot, snapshot, rule, event)
        assert Record.render_template("{summary}", output) == clean

        active = %{"input_values" => Jason.encode!(%{"args" => [value]})}
        evidence = [{:text, [], [{raw, masked}]}]

        assert StoredTrapRedaction.redact_only_copies(active, ["input_values"], evidence, :traps) ==
                 active
      end
    end
  end

  test "a shorter group cannot hide a second community from a longer phrase" do
    body = "unit blue red today"
    masked = "unit [REDACTED] [REDACTED] today"
    values = %{"body" => body, "snmp.detail" => "unit blue"}
    fields = %{"body" => masked, "snmp.detail" => "unit [REDACTED]"}

    snapshot = %{
      group_key: "body=#{body}|snmp.detail=unit blue",
      group_values: values,
      diagnostics: %{"masked_group_fields" => fields}
    }

    text = "Received: #{body}. Keep red."
    expected = "Received: #{masked}. Keep red."
    summary = Jason.encode!(%{"detail" => text})
    event = %{message: text, attributes: %{"summary" => summary}}
    rule = %{group_by: ["body", "snmp.detail"]}
    {^snapshot, _, output} = IncidentGroup.remember(snapshot, snapshot, rule, event)
    assert output.message == expected
    assert Record.render_template("{summary}", output) == Jason.encode!(%{"detail" => expected})
  end

  test "only the alert matcher consumes an existing marker adjacent to a new one" do
    raw = "unit requested [REDACTED]blue status today"
    clean = "unit requested [REDACTED][REDACTED] status today"
    pairs = [{raw, clean}]
    input = Jason.encode!(%{"message" => "Received: #{raw}"})

    assert SnmpCopyForms.redact_text(input, [], pairs, :alert) ==
             String.replace(input, raw, clean)

    for scope <- [:all, :traps] do
      assert SnmpCopyForms.redact_text(input, [], pairs, scope) == input
    end
  end

  test "public group values, diagnostics, and template overrides apply the combined projection" do
    detail = "route red today"
    masked = "route [REDACTED] today"
    body = ~s(blue {"detail":"#{detail}"})
    clean = ~s([REDACTED] {"detail":"#{masked}"})
    fields = %{"body" => ~s([REDACTED] {"detail":"#{detail}"}), "snmp.detail" => masked}
    original = %{"body" => body, "snmp.detail" => detail, "extra" => "Seen: #{detail}"}
    want = %{"body" => clean, "snmp.detail" => masked, "extra" => "Seen: #{masked}"}
    want_key = "body=#{clean}|snmp.detail=#{masked}|extra=Seen: #{masked}"
    rule = %{group_by: ["body", "snmp.detail", "extra"]}

    base = %{
      group_key: "body=#{body}|snmp.detail=#{detail}|extra=Seen: #{detail}",
      group_values: original,
      diagnostics: %{"samples" => %{"cmd" => body}}
    }

    first = %{base | group_values: Map.merge(original, fields)}
    {retained, copy1, out1} = IncidentGroup.remember(base, first, rule, %{body: fields["body"]})
    {^retained, copy2, out2} = IncidentGroup.remember(retained, retained, rule, %{body: body})
    assert retained.group_values == original

    for {copy, out} <- [{copy1, out1}, {copy2, out2}] do
      assert copy.group_values == want
      assert copy.group_key == want_key
      assert copy.diagnostics == %{"samples" => %{"cmd" => clean}}
      assert out.body == clean
      assert Record.render_template("{body}|{extra}", out) == "#{clean}|Seen: #{masked}"
    end
  end

  defp roll_snapshot(snap) do
    %{snap | diagnostics: IncidentGroup.reset_samples(snap, %{}, ~U[2026-01-01 00:00:00Z])}
  end

  defp note_snapshot(raw, masked),
    do: %{
      group_key: "note=#{raw}",
      group_values: %{"note" => raw},
      diagnostics: %{"masked_group_fields" => %{"note" => masked}}
    }

  test "redacts the whole community in a group key by the trap that sent it" do
    communities =
      @odd_communities ++
        for character <- @characters,
            community <- ["ex#{character}ample", "#{character}ample"],
            # Text redaction removes this one whole.
            community != " ample",
            do: community

    for community <- communities do
      # The trap's own text does not show the community.
      log = %{
        "body" => @head <> "link down",
        "attributes" => Jason.encode!(%{"snmp" => %{"community" => community}})
      }

      assert {_log, trap_texts} = StoredTrapRedaction.redact(log, ["attributes"])

      for {field, before, behind} <- [
            {"group_key", "", ""},
            {"group_key", "", "|site=SITE01"},
            {"incident_group_key", "site=SITE01|", ""},
            {"dedupe_key", "rule=1|group=site=SITE01|log_attributes.", "|rack=R1"},
            {"correlation_uid", "stateful_rule:1:", "|site=SITE01"},
            {"dedupe_key", "", " on host01"},
            {"title", @fired, " (1/3 in 300s)"},
            {"title", "Rule example triggered for ", " on host01"}
          ],
          # The job can come to the row itself before it knows the trap, or after.
          own_page_first? <- [true, false] do
        copy = before <> "snmp.community=" <> community <> behind
        row = %{field => copy, "metadata" => Jason.encode!(%{"changes" => %{field => copy}})}
        own_page = &elem(StoredTrapRedaction.redact(&1, ["metadata"]), 0)
        sweep = &StoredTrapRedaction.redact_copies(&1, ["metadata"], trap_texts)

        redacted =
          if own_page_first?,
            do: row |> own_page.() |> sweep.(),
            else: row |> sweep.() |> own_page.()

        expected = before <> "snmp.community=[REDACTED]" <> behind
        assert redacted[field] == expected
        assert Jason.decode!(redacted["metadata"]) == %{"changes" => %{field => expected}}
      end
    end
  end

  test "keeps the words of a deduplication template behind the community" do
    for community <- ["blue", "blue team", "blue,team|1"],
        other <- ["blue", "green"],
        name <- ["snmp.community", "log_attributes.snmp.community"] do
      snapshot = fn community, other ->
        alerts =
          for value <- [community, other] do
            values = %{name => value, "site" => "SITE01"}
            %{"metadata" => %{"incident_group_values" => values}}
          end

        Jason.encode!(%{"alerts" => alerts})
      end

      row = %{
        "dedupe_key" => "site=SITE01|#{name}=#{community}::rule-1",
        "alert_snapshot" => snapshot.(community, other)
      }

      # Before any trap is known.
      {redacted, []} = StoredTrapRedaction.redact(row, ["alert_snapshot"])
      assert redacted["dedupe_key"] == "site=SITE01|#{name}=[REDACTED]::rule-1"
      assert redacted["alert_snapshot"] == snapshot.("[REDACTED]", "[REDACTED]")
    end
  end

  test "keeps what stands behind a community that no group key holds" do
    row = %{
      "body" => "poll failed snmp.community=example host=host01 error=timeout|next=30s",
      "message" => "poll failed; group of snmp.community=example host=host01|next=30s"
    }

    assert {redacted, []} = StoredTrapRedaction.redact(row, [])

    assert redacted ==
             Map.new(row, fn {k, v} -> {k, String.replace(v, "example", "[REDACTED]")} end)
  end

  test "keeps what stands behind the count of a rule" do
    text =
      &"#{@fired}site=SITE01|snmp.community=#{&1}|rack=R1 (1/3 in 300s) error=timeout|next=30s"

    assert {%{"message" => redacted}, []} =
             StoredTrapRedaction.redact(%{"message" => text.("example value")}, [])

    assert redacted == text.("[REDACTED]")
  end

  test "redacts a group key beside the trap that explains it" do
    for character <- @characters, community = "ex#{character}ample" do
      row = %{
        "message" => "triggered for snmp.community=#{community} (1/3 in 300s)",
        "unmapped" =>
          Jason.encode!(%{
            "log_attributes" => %{"snmp" => %{"community" => community, "varbinds" => []}},
            "group_key" => "snmp.community=" <> community,
            "group_values" => %{"snmp.community" => community}
          })
      }

      for redact <- [&StoredTrapRedaction.redact/2, &StoredTrapRedaction.redact_traps/2] do
        assert {redacted, _trap_texts} = redact.(row, ["unmapped"])
        assert redacted["message"] == "triggered for snmp.community=[REDACTED] (1/3 in 300s)"

        assert %{
                 "group_key" => "snmp.community=[REDACTED]",
                 "group_values" => %{"snmp.community" => "[REDACTED]"}
               } = Jason.decode!(redacted["unmapped"])

        assert StoredTrapRedaction.checked?(redacted, ["unmapped"], nil)
      end
    end
  end

  test "a row is not shown to be clean by a group key with text behind the redaction that can belong to the community" do
    row =
      &%{
        "group_key" => "snmp.community=" <> &1,
        "title" => @fired <> "snmp.community=" <> &1 <> " (1/3 in 300s)"
      }

    # Older masking stopped at an embedded apostrophe. Current masking consumes the word.
    for {field, text} <- row.("[REDACTED]'ample") do
      refute StoredTrapRedaction.checked?(%{field => text}, [], nil, ["site"]), text
    end

    assert {redacted, []} = StoredTrapRedaction.redact(row.("ex'ample"), [])
    assert redacted == row.("[REDACTED]")
    assert StoredTrapRedaction.checked?(redacted, [], nil, ["site"])

    for community <- @odd_communities ++ Enum.map(@characters -- ["|", "'"], &"ex#{&1}ample"),
        {field, text} <- row.(community) do
      assert {redacted, []} = StoredTrapRedaction.redact(%{field => text}, [])
      refute StoredTrapRedaction.checked?(redacted, [], nil, ["site"]), text
    end

    # Nothing tells here whether the text behind it belongs to the community.
    for text <- [" on host01", "\n- next line", ", retries=3"], quote <- ["", "\""] do
      text = "snmp.community=#{quote}[REDACTED]#{quote}#{text}"
      refute StoredTrapRedaction.checked?(%{"title" => text}, [], nil), text
    end
  end

  test "a group key that ends where a rule ends it is clean" do
    for {field, text} <- [
          {"group_key", "snmp.community=example-value"},
          {"group_key", "snmp.community=example value|site=SITE01"},
          {"group_key", "site=SITE01|snmp.community=example-value"},
          {"dedupe_key", "rule=1|group=snmp.community=example, value|site=SITE01"},
          {"title", @fired <> "snmp.community=example value|site=SITE01 (1/3 in 300s)"},
          {"title", @fired <> "snmp.community=example-value (1/3 in 300s) (+3 grouped)"},
          {"title", @fired <> "snmp.community=example-va... (+3 grouped)"},
          {"title", ~s(snmp.community="example value")},
          {"message",
           "- [WARNING] #{@fired}snmp.community=example-value (1/3 in 300s) - link down\n- next"}
        ] do
      assert {redacted, []} = StoredTrapRedaction.redact(%{field => text}, [])
      assert StoredTrapRedaction.checked?(redacted, [], nil, ["snmp.community", "site"]), text
    end
  end

  test "the group values beside a group key tell its names" do
    metadata = %{
      "incident_group_key" => "snmp.community=[REDACTED]|site=SITE01",
      "incident_group_values" => %{"snmp.community" => "[REDACTED]", "site" => "SITE01"}
    }

    checked? =
      &StoredTrapRedaction.checked?(%{"metadata" => Jason.encode!(&1)}, ["metadata"], nil)

    assert checked?.(metadata)
    refute checked?.(Map.delete(metadata, "incident_group_values"))
  end
end

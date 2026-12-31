defmodule ServiceRadar.Logging.StoredNotificationRedactionTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.SnmpTrapCopies
  alias ServiceRadar.Logging.StoredTrapRedaction
  alias ServiceRadar.Notifications.Dedupe
  alias ServiceRadar.Notifications.Grouping
  alias ServiceRadar.Observability.EventTitle

  # Every value below is invented.

  @log_json ["attributes", "resource_attributes"]
  @name "SNMP trap 1.3.6.1.4.1.99999.0.1"
  @head @name <> " from 192.0.2.10: "

  defp snmp(community) do
    %{
      "version" => "V2C",
      "community" => community,
      "detail" => community,
      "varbinds" => [
        %{"oid" => "1.3.6.1.4.1.99999.1.1", "value" => "OCTET STRING: synthetic notice"},
        %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: " <> community}
      ]
    }
  end

  @trap_json ~s({"event":"trap","snmp":{"community":"example-community"},"password":"example-pass"})
  @bgp_json ~s({ "community": "64500:100", "peer": "192.0.2.1" })

  test "masks serialized trap text in stored alerts, notifications, occurrences and actions" do
    for {column, key} <- [
          {"metadata", "body"},
          {"occurrence", "message"},
          {"alert_snapshot", "title"},
          {"result_summary", "description"}
        ] do
      summary = %{key => @trap_json, "route" => %{"body" => @bgp_json}}
      doc = %{"event_summary" => summary}
      value = if column == "metadata", do: doc, else: %{"items" => [doc]}
      row = %{column => Jason.encode!(value)}

      assert {clean, [_ | _]} = StoredTrapRedaction.redact(row, [column])
      decoded = Jason.decode!(clean[column])
      result = if column == "metadata", do: decoded, else: hd(decoded["items"])
      text = result["event_summary"][key]
      assert is_binary(text)

      assert Jason.decode!(text) == %{
               "event" => "trap",
               "snmp" => %{"community" => "[REDACTED]"},
               "password" => "[REDACTED]"
             }

      assert result["event_summary"]["route"]["body"] == @bgp_json
      assert StoredTrapRedaction.checked?(clean, [column], nil)
      assert StoredTrapRedaction.redact(clean, [column]) == {clean, []}
    end
  end

  test "masks, copies, and verifies rendered message leaves inside serialized JSON trap bodies" do
    body =
      ~s({"bgp":{"community":"example-value"},"snmp":{"community":"example-value"},"message":"unit 7 sent example-value today"})

    log = %{
      "body" => body,
      "attributes" =>
        Jason.encode!(%{"snmp" => %{"community" => "example-value", "varbinds" => []}})
    }

    assert {clean, trap_texts} = StoredTrapRedaction.redact(log, @log_json)

    assert clean["body"] ==
             ~s({"bgp":{"community":"example-value"},"snmp":{"community":"[REDACTED]"},"message":"unit 7 sent [REDACTED] today"})

    assert StoredTrapRedaction.checked?(clean, @log_json, "snmp")

    partial = %{
      "body" =>
        ~s({"bgp":{"community":"example-value"},"snmp":{"community":"[REDACTED]"},"message":"unit 7 sent example-value today"}),
      "attributes" => Jason.encode!(%{"snmp" => %{"community" => "[REDACTED]", "varbinds" => []}})
    }

    refute StoredTrapRedaction.checked?(partial, @log_json, "snmp")

    for alert_title <- [
          body,
          partial["body"],
          "unit 7 sent example-value today"
        ] do
      redacted_alert =
        StoredTrapRedaction.redact_copies(%{"title" => alert_title}, [], trap_texts)

      refute redacted_alert["title"] =~ "unit 7 sent example-value today"
      assert redacted_alert["title"] =~ "unit 7 sent [REDACTED] today"

      if String.contains?(alert_title, "bgp"),
        do: assert(redacted_alert["title"] =~ ~s("bgp":{"community":"example-value"}))
    end
  end

  test "verification rejects balanced and invalid-token undecodable serialized trap documents" do
    for malformed <- [
          ~s({"event":"trap","snmp":{"community":"example-pending"},}),
          ~s([{"event":"trap","snmp":{"community":"example-pending"},}]),
          ~s({"event":"trap","snmp":{"community":"[REDACTED]"},"message":"unit 7 sent example-pending today",}),
          ~s({"event":"trap","snmp":{"community":"[REDACTED]","varbinds":[]},INVALID,"message":"unit 7 sent example-pending today"}),
          ~s({"event":"trap","snmp":{"community":"[REDACTED]","varbinds":[]},INVALID,"body":"unit 7 sent example-pending today"}),
          ~s({"event":"trap","snmp":{"community":"[REDACTED]","varbinds":[]},INVALID,"detail":"example-pending"}),
          ~s({"event":"trap",INVALID,"snmp":{"community":"example-pending"}}),
          ~s({"event":"trap","snmp":{"community":"[REDACTED]"},"note":"wait... - pending",INVALID,"message":"example-pending"}),
          ~s(- [WARNING] Fired - {"event":"trap","snmp":{"community":"[REDACTED]"},"note":"wait... - pending",INVALID,"message":"example-pending"}),
          ~s({"event":"trap","snmp":{"community":"[REDACTED]"},"note":"a\nb","message":"unit 7 sent example-pending today"}),
          ~s({"event":"trap","snmp":{"community":"[REDACTED]","varbinds":[]},INVALID,"message":{"raw":"example-pending"}})
        ] do
      row = %{"payload" => Jason.encode!(%{"body" => malformed})}
      assert StoredTrapRedaction.redact(row, ["payload"]) == {row, []}
      refute StoredTrapRedaction.checked?(row, ["payload"], nil)
    end

    wrapped = %{
      "payload" =>
        Jason.encode!(%{"body" => ~s([{"event":"trap","snmp":{"community":"example-pending"}},])})
    }

    refute StoredTrapRedaction.checked?(wrapped, ["payload"], nil)
    assert {clean_wrapped, [_ | _]} = StoredTrapRedaction.redact(wrapped, ["payload"])
    refute clean_wrapped["payload"] =~ "example-pending"
    assert StoredTrapRedaction.checked?(clean_wrapped, ["payload"], nil)

    for clean_malformed <- [
          ~s({"event":"trap","snmp":{"community":"[REDACTED]"},}),
          ~s({"event":"trap","snmp":{"community":"[REDACTED]","varbinds":[]},INVALID,"message":"unit 7 sent [REDACTED] today"}),
          ~s(- [WARNING] {"event":"trap","snmp":{"community":"[REDACTED]... - {"event":"other","message":"host01 ok"}\n- [WARNING] {"event":"other","message":"host02 ok"})
        ] do
      row = %{"payload" => Jason.encode!(%{"body" => clean_malformed})}
      assert StoredTrapRedaction.checked?(row, ["payload"], nil)
    end
  end

  test "masks, extracts copies from, and verifies nested serialized trap string leaves" do
    inner =
      ~s({"event":"trap","snmp":{"community":"example-inner"},"message":"unit 7 sent example-inner today"})

    bgp = ~s({"community":"64500:100","peer":"192.0.2.1"})
    outer = Jason.encode!(%{"event_summary" => %{"body" => inner, "route" => bgp}})

    clean_inner =
      ~s({"event":"trap","snmp":{"community":"[REDACTED]"},"message":"unit 7 sent [REDACTED] today"})

    clean_outer = Jason.encode!(%{"event_summary" => %{"body" => clean_inner, "route" => bgp}})

    row = %{"message" => outer, "dedupe_key" => "rule=1|body=" <> outer}
    refute StoredTrapRedaction.checked?(row, [], nil)

    assert {clean, [_ | _] = trap_texts} = StoredTrapRedaction.redact(row, [])
    assert clean["message"] == clean_outer
    assert clean["dedupe_key"] == "rule=1|body=" <> clean_outer
    assert StoredTrapRedaction.checked?(clean, [], nil)

    copies = %{
      "title" => "Fired: " <> inner,
      "description" => "unit 7 sent example-inner today",
      "dedupe_key" => "rule=1|body=" <> outer
    }

    assert StoredTrapRedaction.redact_copies(copies, [], trap_texts) == %{
             "title" => "Fired: " <> clean_inner,
             "description" => "unit 7 sent [REDACTED] today",
             "dedupe_key" => "rule=1|body=" <> clean_outer
           }

    unverified_nested =
      Jason.encode!(%{
        "event_summary" => %{
          "body" =>
            ~s({"event":"trap","snmp":{"community":"[REDACTED]"},"message":"unit 7 sent example-inner today"})
        }
      })

    refute StoredTrapRedaction.checked?(%{"message" => unverified_nested}, [], nil)
  end

  test "verification rejects unmasked and unreadable serialized trap text at any depth" do
    for key <- ["body", "message", "title", "description"],
        text <- [@trap_json, String.trim_trailing(@trap_json, "}")] do
      row = %{"metadata" => Jason.encode!(%{"event_summary" => %{key => text}})}
      refute StoredTrapRedaction.checked?(row, ["metadata"], nil)
    end

    row = %{"body" => @trap_json, "attributes" => Jason.encode!(%{"snmp" => %{"varbinds" => []}})}
    refute StoredTrapRedaction.checked?(row, @log_json, "snmp")
  end

  test "a serialized list with only a forwarded community loses both the value and its raw copy" do
    oid = "1.3.6.1.6.3.18.1.4.0"
    varbind = %{"oid" => oid, "value" => "example-forwarded", "raw" => "example-raw"}
    message = Jason.encode!([%{"snmp" => %{"varbinds" => [varbind]}}])
    row = %{"target_snapshots" => Jason.encode!([%{"message" => message}])}
    refute StoredTrapRedaction.checked?(row, ["target_snapshots"], nil)

    assert {clean, [_ | _]} = StoredTrapRedaction.redact(row, ["target_snapshots"])
    assert [%{"message" => text}] = Jason.decode!(clean["target_snapshots"])
    expected = %{"oid" => oid, "value" => "[REDACTED]"}
    assert Jason.decode!(text) == [%{"snmp" => %{"varbinds" => [expected]}}]
    assert StoredTrapRedaction.checked?(clean, ["target_snapshots"], nil)
  end

  test "a serialized BGP community leaves the whole record untouched" do
    doc = %{"event_summary" => %{"body" => @bgp_json}, "token" => "example-token"}
    row = %{"metadata" => Jason.encode!(doc)}
    assert StoredTrapRedaction.redact(row, ["metadata"]) == {row, []}
    assert StoredTrapRedaction.checked?(row, ["metadata"], nil)
  end

  test "masks and verifies embedded serialized trap JSON in group keys, summaries, and truncated copies" do
    body = ~s({"event":"trap","snmp":{"community":"example-value"}})
    clean_body = ~s({"event":"trap","snmp":{"community":"[REDACTED]"}})
    group_key = "body=#{body}|site=SITE01"
    clean_key = "body=#{clean_body}|site=SITE01"

    alerts =
      for id <- ["alert-1", "alert-2"] do
        %{
          "id" => id,
          "severity" => "warning",
          "title" => body,
          "description" => body,
          "metadata" => %{
            "incident_group_key" => group_key,
            "incident_group_values" => %{"body" => body, "site" => "SITE01"}
          }
        }
      end

    snapshot = Grouping.aggregate_snapshots(alerts)

    delivery = %{
      "alert_snapshot" => Jason.encode!(snapshot),
      "dedupe_key" => "rule=1|group=#{group_key}"
    }

    refute StoredTrapRedaction.checked?(delivery, ["alert_snapshot"], nil)
    refute StoredTrapRedaction.checked?(%{"group_key" => group_key}, [], nil)
    refute StoredTrapRedaction.checked?(%{"group_summary" => snapshot["group_summary"]}, [], nil)
    refute StoredTrapRedaction.checked?(%{"title" => snapshot["title"]}, [], nil)

    assert {clean_delivery, [_ | _]} = StoredTrapRedaction.redact(delivery, ["alert_snapshot"])
    decoded = Jason.decode!(clean_delivery["alert_snapshot"])
    assert decoded["title"] == "#{clean_body} (+1 grouped)"
    assert decoded["group_summary"] =~ "- [WARNING] #{clean_body} - #{clean_body}"
    assert decoded["message"] == decoded["group_summary"]
    assert decoded["description"] == decoded["group_summary"]
    assert clean_delivery["dedupe_key"] == "rule=1|group=#{clean_key}"
    refute inspect(clean_delivery) =~ "example-value"
    assert StoredTrapRedaction.checked?(clean_delivery, ["alert_snapshot"], nil)

    assert {clean_history, [_ | _]} = StoredTrapRedaction.redact(%{"group_key" => group_key}, [])
    assert clean_history["group_key"] == clean_key
    assert StoredTrapRedaction.checked?(clean_history, [], nil)

    long_body =
      ~s({"event":"trap","snmp":{"community":"example-value","note":"#{String.duplicate("w", 200)}"}})

    log = %{"body" => long_body, "attributes" => "{}"}
    assert {clean_log, trap_texts} = StoredTrapRedaction.redact(log, @log_json)
    refute clean_log["body"] =~ "example-value"
    assert trap_texts != []

    cut_title = String.slice(long_body, 0, 48) <> "..."
    refute StoredTrapRedaction.checked?(%{"title" => cut_title}, [], nil)
    clean_alert = StoredTrapRedaction.redact_copies(%{"title" => cut_title}, [], trap_texts)
    assert clean_alert["title"] == ~s({"event":"trap","snmp":{"community":"[REDACTED]...)
    assert StoredTrapRedaction.checked?(clean_alert, [], nil)
  end

  test "redacts copies of a trap's text in the forms an alert or a notification gives them" do
    trap_texts = [{:trap, "example  community", @name}]
    other_head = "SNMP trap from 2001:db8::1: "

    for {copy, redacted} <- [
          {@head <> "example  community", @head <> "[REDACTED]"},
          {"Rule fired: " <> @head <> "example community",
           "Rule fired: " <> @head <> "[REDACTED]"},
          {@head <> "example community (+3 grouped)", @head <> "[REDACTED] (+3 grouped)"},
          {@head <> "example community\n- next line", @head <> "[REDACTED]\n- next line"},
          {@head <> "example co...", @head <> "[REDACTED]..."},
          {"body=" <> @head <> "example community|site=SITE01",
           "body=" <> @head <> "[REDACTED]|site=SITE01"},
          {other_head <> "example community", other_head <> "[REDACTED]"},
          # Text behind the copy, as an alert template or an alert rule writes it. The text of a
          # trap with another OID can begin with the same words.
          {@head <> "example community on host01", @head <> "[REDACTED] on host01"},
          {other_head <> "example community on host01",
           other_head <> "example community on host01"},
          {@head <> "example community-2", @head <> "[REDACTED]-2"},
          {@head <> "example community2", @head <> "example community2"},
          {"triggered for snmp.detail=example  community (1/3 in 300s)",
           "triggered for snmp.detail=[REDACTED] (1/3 in 300s)"},
          {"snmp.detail=example  community center", "snmp.detail=example  community center"},
          {@head <> "example of another text", @head <> "example of another text"},
          {"example community", "example community"}
        ] do
      row = %{
        "title" => copy,
        "snapshot" => Jason.encode!(%{"lines" => [%{"text" => copy}], "n" => 1})
      }

      assert %{"title" => ^redacted, "snapshot" => snapshot} =
               StoredTrapRedaction.redact_copies(row, ["snapshot"], trap_texts)

      assert Jason.decode!(snapshot) == %{"lines" => [%{"text" => redacted}], "n" => 1}
    end
  end

  test "a truncated JSON title does not hide a complete trap in the grouped detail" do
    trap = ~s({"event":"trap","snmp":{"community":"example-value"}})
    masked = ~s({"event":"trap","snmp":{"community":"[REDACTED]"}})
    cut = ~s({"note":"cut...)
    long = Jason.encode!(%{"note" => String.duplicate("x", 1_010)})

    for title <- [cut, "host01 - " <> cut, "host01\n" <> cut, long],
        detail <- [trap, "Received: " <> trap],
        heading <- ["", "Alerts: "] do
      alert = %{"severity" => "warning", "title" => title, "description" => detail}
      alerts = for id <- ["alert-1", "alert-2"], do: Map.put(alert, "id", id)

      row = %{"group_summary" => heading <> Grouping.aggregate_snapshots(alerts)["group_summary"]}
      refute StoredTrapRedaction.checked?(row, [], nil)
      assert {clean, [_ | _]} = StoredTrapRedaction.redact(row, [])
      assert clean["group_summary"] == String.replace(row["group_summary"], trap, masked)
      assert StoredTrapRedaction.checked?(clean, [], nil)
    end
  end

  test "redacts both halves of the summary lines of a grouped notification" do
    text = @head <> "example-community"

    alerts =
      for id <- ["alert-1", "alert-2"],
          do: %{"id" => id, "severity" => "warning", "title" => text, "description" => text}

    row = %{"alert_snapshot" => alerts |> Grouping.aggregate_snapshots() |> Jason.encode!()}

    %{"alert_snapshot" => redacted} =
      StoredTrapRedaction.redact_copies(row, ["alert_snapshot"], [
        {:trap, "example-community", @name}
      ])

    refute redacted =~ "example-community"
    assert Jason.decode!(redacted)["title"] == @head <> "[REDACTED] (+1 grouped)"
  end

  test "redacts a long custom text where a grouped notification cuts it" do
    # The cut at 1,000 characters comes behind the community, and inside of it.
    for words <- ["unit 7 sent ", String.duplicate("long ", 198)] do
      text = words <> "example-community today " <> String.duplicate("word ", 260)

      log = %{
        "body" => text,
        "attributes" => Jason.encode!(%{"snmp" => snmp("example-community")})
      }

      assert {_log, trap_texts} = StoredTrapRedaction.redact(log, @log_json)

      alerts =
        for id <- ["alert-1", "alert-2"],
            do: %{"id" => id, "severity" => "warning", "title" => "Fired", "description" => text}

      snapshot = Grouping.aggregate_snapshots(alerts)
      assert snapshot["message"] =~ words <> "example-co"
      row = %{"alert_snapshot" => Jason.encode!(snapshot)}

      %{"alert_snapshot" => redacted} =
        StoredTrapRedaction.redact_copies(row, ["alert_snapshot"], trap_texts)

      refute redacted =~ "example-co"
      assert Jason.decode!(redacted)["message"] =~ " - #{words}[REDACTED]"
    end
  end

  test "redacts a long custom text that is cut behind the words of an alert rule" do
    message = "Link trap received: "

    # The cuts come behind the community, inside of it, and in front of a dot in it.
    for community <- ["example-community", "example.community"], blanks <- [" ", "  "] do
      words = "Trap from 192.0.2.10#{blanks}community "
      text = words <> community <> ": " <> String.duplicate("long words ", 120)

      log = %{"body" => text, "attributes" => Jason.encode!(%{"snmp" => snmp(community)})}
      assert {_log, trap_texts} = StoredTrapRedaction.redact(log, @log_json)

      assert Enum.any?(SnmpTrapCopies.copy_words(trap_texts), &String.contains?(words, &1))

      for shown <- [7, 60] do
        # A title of 180 characters, of which `shown` are left from the community on.
        kept = String.length("Trap from 192.0.2.10 community ") + shown
        rule = String.pad_trailing(message, 179 - kept, "x") <> " "
        title = EventTitle.event_title(%{"message" => rule <> text})

        left = String.slice(community <> ": " <> String.duplicate("long words ", 9), 0, shown)
        assert String.ends_with?(title, "community " <> left <> "...")

        {:ok, key} =
          Dedupe.dedupe_key(%{
            metadata: %{
              "incident_rule_id" => "rule-1",
              "incident_group_key" => "body=" <> String.trim(text)
            }
          })

        alerts =
          for id <- ["alert-1", "alert-2"],
              do: %{"id" => id, "title" => "Fired", "description" => message <> text}

        copy = %{
          "title" => title,
          "dedupe_key" => key,
          "alert_snapshot" => alerts |> Grouping.aggregate_snapshots() |> Jason.encode!()
        }

        redacted = StoredTrapRedaction.redact_copies(copy, ["alert_snapshot"], trap_texts)

        for {column, _text} <- copy do
          assert redacted[column] =~ "community [REDACTED]"
          refute redacted[column] =~ "example"
        end
      end
    end
  end

  test "redacts a community that begins with a blank in the text of an alert" do
    row = %{
      "body" => @head <> " example-value",
      "attributes" => Jason.encode!(%{"snmp" => %{"community" => " example-value"}})
    }

    assert {%{"body" => @head <> "[REDACTED]"}, trap_texts} =
             StoredTrapRedaction.redact(row, @log_json)

    for behind <- ["", " on host01", " (+3 grouped)"] do
      copy = %{"title" => @head <> " example-value" <> behind}
      refute StoredTrapRedaction.checked?(copy, [], nil)

      redacted = StoredTrapRedaction.redact_copies(copy, [], trap_texts)
      assert redacted == %{"title" => @head <> "[REDACTED]" <> behind}
      assert StoredTrapRedaction.checked?(redacted, [], nil)
    end
  end

  test "keeps a text that is too large for a pattern, and reports it" do
    # Longer than what a pattern can read of such names.
    text = "SNMP community: example-value, password " <> String.duplicate("a_", 1_000_000) <> "="
    row = %{"body" => text, "attributes" => "{}"}

    assert {redacted, []} = StoredTrapRedaction.redact(row, @log_json)
    assert StoredTrapRedaction.withheld?(row, redacted)
    refute StoredTrapRedaction.withheld?(row, row)
    refute StoredTrapRedaction.withheld?(redacted, redacted)
  end

  describe "a row that is not shown to be clean" do
    test "has a document that may name an SNMP community and cannot be read" do
      row = &%{"body" => "x", "attributes" => &1}
      cut_off = ~s({"snmp": {"community": "example-comm)

      assert StoredTrapRedaction.redact(row.(cut_off), @log_json) == {row.(cut_off), []}
      refute StoredTrapRedaction.checked?(row.(cut_off), @log_json, nil)

      # A route's community is not a trap's, unless the row came as a trap.
      assert StoredTrapRedaction.checked?(row.("bgp community=64500:100"), @log_json, "bgp")
      refute StoredTrapRedaction.checked?(row.("bgp community=64500:100"), @log_json, "snmp")
      assert StoredTrapRedaction.checked?(row.(~s({"snmp": {"version": "V2)), @log_json, nil)
    end

    test "holds the text of a trap without the varbinds that tell what it is" do
      ingest = %{"serviceradar.ingest" => %{"subject" => "logs.snmp", "source_kind" => "snmp"}}
      varbinds = Map.put(ingest, "snmp", snmp("[REDACTED]"))

      for {body, attributes, origin, checked?} <- [
            {@head <> "example-community", nil, nil, false},
            {@head <> "example-community", ingest, "192.0.2.10:1620", false},
            {"custom text example-community", ingest, "192.0.2.10:1620", false},
            {"custom text example-community", nil, "snmp", false},
            {"custom text", nil, "syslog", true},
            {@head <> "synthetic notice", varbinds, "snmp", true},
            {@head <> "[REDACTED]", nil, "snmp", true},
            {"custom text [REDACTED] received", nil, "snmp", true},
            {"SNMP community: [REDACTED]", nil, "snmp", true},
            # What is redacted here is no trap's community.
            {@head <> "example-value password=[REDACTED]", nil, "snmp", false},
            {@head <> "example-value, community name: [REDACTED]", nil, "snmp", false},
            {"SNMP trap 1.3.6.1.4.1.99999.0.1 from 192.0.2.10", nil, "snmp", true}
          ] do
        row = %{"body" => body, "attributes" => attributes && Jason.encode!(attributes)}
        assert StoredTrapRedaction.checked?(row, @log_json, origin) == checked?, body
      end
    end
  end
end

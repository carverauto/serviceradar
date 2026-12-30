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

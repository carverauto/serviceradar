defmodule ServiceRadar.Logging.SnmpGroupKeyTest do
  @moduledoc "Stored rows that hold the group key of an alert rule that groups by the community."
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.StoredTrapRedaction

  # Every value below is invented.

  @head "SNMP trap 1.3.6.1.4.1.99999.0.1 from 192.0.2.10: "

  # Each of these characters ends a value for text redaction, or stands in front of the next key.
  @characters [" ", ",", ";", "&", "\"", "'", "}", "]", ")", ">", "|"]
  @fired "Stateful rule example triggered for "

  # These hold a quoted part, or what ServiceRadar itself writes behind a group key.
  @odd_communities ["a|b=c", ~s("a" b), "a\nb", "x (1/3 in 3s) y", "x (1/3 in 3s) - y", "x... y"]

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

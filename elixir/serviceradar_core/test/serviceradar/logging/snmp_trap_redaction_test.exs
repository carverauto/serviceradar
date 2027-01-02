defmodule ServiceRadar.Logging.SnmpTrapRedactionTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.StoredTrapRedaction

  # Every value below is invented.

  test "masks the community a stored trap carries as a varbind and keeps the others" do
    description = %{"oid" => "1.3.6.1.2.1.1.1.0", "value" => "OCTET STRING: synthetic notice"}

    for oid <- ["1.3.6.1.6.3.18.1.4.0", ".1.3.6.1.6.3.18.1.4.0"] do
      community = %{"oid" => oid, "value" => "OCTET STRING: example-community"}

      assert SecretRedaction.redact_value([community, description]) ==
               [%{"oid" => oid, "value" => "[REDACTED]"}, description]
    end
  end

  test "masks a forwarded community a stored trap copied into its detail and body" do
    snmp = %{
      "version" => "V2C",
      "detail" => "example-community",
      "varbinds" => [
        %{"oid" => "1.3.6.1.6.3.1.1.4.1.0", "value" => "OBJECT IDENTIFIER: 1.3.6.1.6.3.1.1.5.3"},
        %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: example-community"}
      ]
    }

    record = %{
      "body" => "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.10: example-community",
      "attributes" => %{"snmp" => snmp, "bgp" => %{"community" => "64500:100"}}
    }

    redacted = SecretRedaction.redact_snmp_trap(record)

    assert redacted["body"] == "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.10: [REDACTED]"
    assert redacted["attributes"]["snmp"]["detail"] == "[REDACTED]"
    assert redacted["attributes"]["bgp"] == %{"community" => "64500:100"}

    assert Enum.at(redacted["attributes"]["snmp"]["varbinds"], 1) ==
             %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "[REDACTED]"}

    refute inspect(redacted, limit: :infinity, printable_limit: :infinity) =~ "example-community"

    assert SecretRedaction.redact_value(%{"snmp" => snmp})["snmp"]["detail"] == "[REDACTED]"

    bgp_log = %{
      "body" => "route community: 64500:100",
      "attributes" => %{"community" => "64500:100"}
    }

    assert SecretRedaction.redact_snmp_trap(bgp_log) == bgp_log
  end

  test "masks a forwarded community the stored trap kept with surrounding whitespace" do
    # The earlier trap rule kept the text after the value's type with its trailing
    # whitespace; the trap daemon trimmed it.
    for {value, detail, body_tail} <- [
          {"OCTET STRING: example-community ", "example-community ", "example-community"},
          {"OCTET STRING: example-community ", "example-community ", "example-community "},
          {"OCTET STRING:   example-community", "example-community", "example-community"},
          {" example-community", " example-community", "example-community"}
        ] do
      record = %{
        "body" => "SNMP trap from 192.0.2.10: " <> body_tail,
        "attributes" => %{
          "snmp" => %{
            "community" => "header-community",
            "detail" => detail,
            "varbinds" => [%{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => value}]
          }
        }
      }

      redacted = SecretRedaction.redact_snmp_trap(record)

      assert redacted["body"] == "SNMP trap from 192.0.2.10: [REDACTED]"
      assert redacted["attributes"]["snmp"]["detail"] == "[REDACTED]"
      refute inspect(redacted) =~ "example-community"
    end
  end

  test "masks the whole forwarded community when the header community is part of it" do
    # The header community is a suffix of the forwarded one, then a prefix.
    for {header, forwarded} <- [{"public", "example: public"}, {"example", "example: public"}] do
      record = %{
        "body" => "SNMP trap from 192.0.2.10: " <> forwarded,
        "attributes" => %{
          "snmp" => %{
            "community" => header,
            "detail" => forwarded,
            "varbinds" => [
              %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: " <> forwarded}
            ]
          }
        }
      }

      redacted = SecretRedaction.redact_snmp_trap(record)

      assert redacted["body"] == "SNMP trap from 192.0.2.10: [REDACTED]"
      assert redacted["attributes"]["snmp"]["detail"] == "[REDACTED]"
    end
  end

  test "keeps a word that another varbind of the trap shows, however common the community is" do
    for {community, text} <- [
          {"1", "slot 1 fan 1 failed"},
          {"1", "Gi1/0/1 is down"},
          {"public", "SSID public is down on ge-0/0/1"}
        ] do
      body = "SNMP trap from 192.0.2.10: " <> text
      varbinds = [%{"oid" => "1.3.6.1.4.1.99999.1.1", "value" => "OCTET STRING: " <> text}]
      snmp = %{"community" => community, "detail" => text, "varbinds" => varbinds}

      assert %{"body" => ^body, "attributes" => %{"snmp" => %{"detail" => ^text}}} =
               SecretRedaction.redact_snmp_trap(%{
                 "body" => body,
                 "attributes" => %{"snmp" => snmp}
               })

      # The same word outside the varbind text still identifies the community.
      other = %{"oid" => "1.3.6.1.4.1.99999.1.2", "value" => community}
      log = %{"attributes" => %{"snmp" => %{snmp | "varbinds" => [other | varbinds]}}}

      assert SecretRedaction.redact_log_text(log, "#{body}, sent with #{community} today") ==
               "#{body}, sent with [REDACTED] today"
    end
  end

  test "keeps the last word of a varbind that is the same as the community" do
    head = "SNMP trap 1.3.6.1.4.1.99999.0.1 from 192.0.2.10: "

    record = fn community ->
      %{
        "body" => head <> "SSID: public",
        "attributes" => %{
          "snmp" => %{
            "community" => community,
            "detail" => "SSID: public",
            "varbinds" => [
              %{"oid" => "1.3.6.1.4.1.99999.1", "value" => "OCTET STRING: SSID: public"}
            ]
          }
        }
      }
    end

    assert SecretRedaction.redact_snmp_trap(record.("public")) == record.("[REDACTED]")
  end

  test "masks a community as long as a datagram" do
    community = String.duplicate("example-", 8_000) <> "value"

    payload = %{
      "community" => community,
      "body" => "SNMP trap from 192.0.2.10: " <> community,
      "varbinds" => [
        %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: " <> community}
      ]
    }

    log = %{"attributes" => %{"snmp" => Map.delete(payload, "body")}}

    assert SecretRedaction.redact_log_text(log, payload["body"]) ==
             "SNMP trap from 192.0.2.10: [REDACTED]"
  end

  test "keeps the other fields of a log line that names a community" do
    line = &"poll failed snmp.community=#{&1} host=host01 error=timeout|next=30s"
    assert SecretRedaction.redact_body(line.("example")) == line.("[REDACTED]")

    assert SecretRedaction.redact_value(%{"note" => line.("example")}) == %{
             "note" => line.("[REDACTED]")
           }
  end

  test "keeps a longer word that holds the community, also with letters outside of ASCII" do
    for {community, text, redacted} <- [
          {"caf", "Zugang caf\u00E9 down", "Zugang caf\u00E9 down"},
          {"stra", "Fehler stra\u00DFe", "Fehler stra\u00DFe"},
          {"zug", "\u00DCbergangzug, Bergzug, zug", "\u00DCbergangzug, Bergzug, [REDACTED]"},
          {"cafe", "Zugang cafe\u0301 down", "Zugang cafe\u0301 down"},
          {"one", "1.\u00E9.one one", "1.\u00E9.one [REDACTED]"},
          # Neither quotes nor the letters of a script without spaces belong to the word.
          {"example", "\u201Eexample\u201C received", "\u201E[REDACTED]\u201C received"},
          {"example", "\u53D7\u4FE1example\u3092", "\u53D7\u4FE1[REDACTED]\u3092"},
          {"caf\u00E9", "from caf\u00E9 today", "from [REDACTED] today"},
          {"caf", "ends with \u00E9: caf", "ends with \u00E9: [REDACTED]"}
        ] do
      log = %{"body" => text, "attributes" => %{"snmp" => %{"community" => community}}}
      assert SecretRedaction.redact_snmp_trap(log)["body"] == redacted
    end
  end

  test "leaves nothing of a community with a space or a comma where the trap is known" do
    for character <- [" ", ",", ";", "&", "\"", "'", "}", "]", ")", ">", "|"] do
      community = "ex#{character}ample"
      text = &"grouped by snmp.community=#{&1} (1/3 in 300s), SNMP community: #{&1} received"
      expected = text.("[REDACTED]")
      snmp = %{"community" => community, "varbinds" => []}

      attributes = %{"snmp" => snmp, "group" => "snmp.community=" <> community}
      log = %{"body" => text.(community), "message" => text.(community)}

      assert %{"body" => ^expected, "message" => ^expected, "attributes" => shown} =
               log |> Map.put("attributes", attributes) |> SecretRedaction.redact_snmp_trap()

      assert shown["group"] == "snmp.community=[REDACTED]"
      assert SecretRedaction.redact_body(expected) == expected

      # SRQL returns the attributes of a row in each of these forms.
      for stored <- [attributes, %{"attributes" => attributes}, Jason.encode!(attributes)] do
        assert SecretRedaction.redact_log_text(%{"attributes" => stored}, log["body"]) == expected
      end
    end

    assert SecretRedaction.redact_log_text(%{}, "SNMP community: example-value") ==
             "SNMP community: [REDACTED]"
  end

  test "masks the community of a trap whose attributes are one level deeper, beside others" do
    snmp = %{"community" => "blue", "detail" => "unit sent blue today", "varbinds" => []}
    others = %{"serviceradar.ingest" => %{"subject" => "logs.snmp.processed"}}

    record = fn snmp, text ->
      %{"body" => text, "attributes" => Map.put(others, "attributes", %{"snmp" => snmp})}
    end

    redacted = SecretRedaction.redact_snmp_trap(record.(snmp, "unit sent blue today"))
    text = "unit sent [REDACTED] today"

    assert redacted ==
             record.(%{snmp | "community" => "[REDACTED]", "detail" => text}, text)
  end

  test "masks serialized SNMP trap JSON in plain-text fields while keeping string types and BGP values" do
    trap_json = ~s({"event":"trap","snmp":{"community":"example-community"},"password":"keep"})
    bgp_json = ~s({"community":"64500:100","peer":"192.0.2.1"})

    record = %{
      "body" => trap_json,
      "message" => trap_json,
      "title" => trap_json,
      "description" => trap_json,
      "metadata" => Jason.encode!(%{"event_summary" => %{"body" => trap_json}, "bgp" => bgp_json})
    }

    redacted = SecretRedaction.redact_snmp_trap(record)

    for key <- ["body", "message", "title", "description"] do
      assert is_binary(redacted[key])
      refute redacted[key] =~ "example-community"

      assert Jason.decode!(redacted[key]) == %{
               "event" => "trap",
               "snmp" => %{"community" => "[REDACTED]"},
               "password" => "keep"
             }
    end

    assert is_binary(redacted["metadata"])
    decoded_meta = Jason.decode!(redacted["metadata"])
    assert is_binary(decoded_meta["event_summary"]["body"])

    assert Jason.decode!(decoded_meta["event_summary"]["body"]) == %{
             "event" => "trap",
             "snmp" => %{"community" => "[REDACTED]"},
             "password" => "keep"
           }

    assert decoded_meta["bgp"] == bgp_json

    nested_summary =
      Jason.encode!(%{"event_summary" => %{"body" => trap_json, "bgp" => bgp_json}})

    redacted_nested = SecretRedaction.redact_snmp_trap(%{"message" => nested_summary})
    decoded_nested = Jason.decode!(redacted_nested["message"])
    assert decoded_nested["event_summary"]["bgp"] == bgp_json

    assert Jason.decode!(decoded_nested["event_summary"]["body"]) == %{
             "event" => "trap",
             "snmp" => %{"community" => "[REDACTED]"},
             "password" => "keep"
           }

    bgp_record = %{
      "body" => bgp_json,
      "message" => bgp_json,
      "title" => bgp_json,
      "description" => bgp_json
    }

    assert SecretRedaction.redact_snmp_trap(bgp_record) == bgp_record
  end

  test "masks embedded and truncated serialized trap JSON in group keys and grouped summaries" do
    trap_json = ~s({"event":"trap","snmp":{"community":"example-community"},"password":"keep"})

    long_json =
      ~s({"event":"trap","snmp":{"community":"example-community","note":"#{String.duplicate("x", 180)}"}})

    truncated = String.slice(long_json, 0, 48) <> "..."
    bgp_json = ~s({"community":"64500:100","peer":"192.0.2.1"})

    record = %{
      "title" => "#{trap_json} (+1 grouped)",
      "description" => long_json,
      "summary" => "- [WARNING] #{trap_json} - #{trap_json}",
      "metadata" => %{
        "incident_group_key" => "body=#{trap_json}|site=SITE01",
        "incident_group_values" => %{"body" => trap_json, "site" => "SITE01"},
        "truncated_title" => truncated,
        "bgp_key" => "body=#{bgp_json}|site=SITE01"
      }
    }

    redacted = SecretRedaction.redact_snmp_trap(record)
    clean_json = ~s({"event":"trap","snmp":{"community":"[REDACTED]"},"password":"keep"})

    assert redacted["title"] == "#{clean_json} (+1 grouped)"
    assert redacted["summary"] == "- [WARNING] #{clean_json} - #{clean_json}"
    assert redacted["metadata"]["incident_group_key"] == "body=#{clean_json}|site=SITE01"
    assert redacted["metadata"]["incident_group_values"]["body"] == clean_json

    assert redacted["metadata"]["truncated_title"] ==
             ~s({"event":"trap","snmp":{"community":"[REDACTED]...)

    assert redacted["metadata"]["bgp_key"] == "body=#{bgp_json}|site=SITE01"
    refute inspect(redacted) =~ "example-community"
  end

  test "masks rendered message and body leaves in JSON trap bodies while protecting unrelated leaves" do
    body =
      ~s({"bgp":{"community":"example-value"},"snmp":{"community":"example-value"},"message":"unit 7 sent example-value today"})

    log = %{
      "body" => body,
      "title" => "Fired: unit 7 sent example-value today",
      "attributes" => %{"snmp" => %{"community" => "example-value", "varbinds" => []}}
    }

    redacted = SecretRedaction.redact_snmp_trap(log)

    assert Jason.decode!(redacted["body"]) == %{
             "bgp" => %{"community" => "example-value"},
             "snmp" => %{"community" => "[REDACTED]"},
             "message" => "unit 7 sent [REDACTED] today"
           }

    assert redacted["title"] == "Fired: unit 7 sent [REDACTED] today"
    assert redacted["attributes"]["snmp"]["community"] == "[REDACTED]"

    assert SecretRedaction.redact_log_text(log, body) ==
             ~s({"bgp":{"community":"example-value"},"snmp":{"community":"[REDACTED]"},"message":"unit 7 sent [REDACTED] today"})
  end

  test "rendered JSON arrays match decoded text and leave unrelated array values intact" do
    attrs = Jason.encode!(%{"snmp" => %{"community" => "n", "varbinds" => []}})
    raw = ~S(["unit n\n next"])
    masked = ~S(["unit [REDACTED]\n next"])

    for {body, expected} <- [
          {raw, masked},
          {~s([null,[#{raw}],{"note":["n"]}]), ~s([null,[#{masked}],{"note":["n"]}])},
          {~s({"message":[#{raw}],"note":#{raw}}), ~s({"message":[#{masked}],"note":#{raw}})},
          {~s({"body":#{raw},"bgp":{"community":"n"}}),
           ~s({"body":#{masked},"bgp":{"community":"n"}})}
        ] do
      row = %{"body" => body, "attributes" => attrs}
      assert {clean, forms} = StoredTrapRedaction.redact(row, ["attributes"])
      assert clean["body"] == expected
      assert SecretRedaction.redact_log_text(row, body) == expected

      copy = %{"title" => "Fired: unit n next"}

      assert StoredTrapRedaction.redact_copies(copy, [], forms)["title"] ==
               "Fired: unit [REDACTED] next"
    end

    config = ~s({"configuration":{"snmp":{"community":"n"},"args":["n"]}})
    row = %{"body" => ~s([#{config},#{raw}]), "attributes" => attrs}
    assert {active, _} = StoredTrapRedaction.redact_traps(row, ["attributes"])
    assert active["body"] == ~s([#{config},#{masked}])
  end

  test "copied array messages leave identical BGP and operator fields intact" do
    attrs = Jason.encode!(%{"snmp" => %{"community" => "n", "varbinds" => []}})
    dup = ~s(["unit n next day"])
    bgp = ~s("bgp":{"community":"unit n next day"})
    keep = ~s(#{bgp},"args":#{dup})

    for prefix <- ["", "Received: "] do
      source = ~s(#{prefix}[{#{keep},"message":#{dup}}])
      expected = ~s(#{prefix}[{#{keep},"message":["unit [REDACTED] next day"]}])
      row = %{"body" => source, "attributes" => attrs}
      assert {stored, forms} = StoredTrapRedaction.redact(row, ["attributes"])
      assert {active, _} = StoredTrapRedaction.redact_traps(row, ["attributes"])
      assert stored["body"] == expected and active["body"] == expected
      copy = %{"title" => "Fired: #{source} - unit n next day"}
      out = StoredTrapRedaction.redact_copies(copy, [], forms)["title"]
      assert out == "Fired: #{expected} - unit [REDACTED] next day"
    end

    pw = ~s(["unit n password=[REDACTED] next day"])
    pw_clean = ~s(["unit [REDACTED] password=[REDACTED] next day"])
    obj = ~s(["unit n next day",{"a":1}])
    obj_clean = ~s(["unit [REDACTED] next day",{"a":1}])

    for {body, src, dst} <- [
          {"unit n next day", ~s("unit n next day"), ~s("unit [REDACTED] next day")},
          {dup, dup, ~s(["unit [REDACTED] next day"])},
          {~s({"message":#{dup}}), ~s("unit n next day"), ~s("unit [REDACTED] next day")},
          {obj, obj, obj_clean},
          {~s(["n"]), ~s(["n"]), ~s(["[REDACTED]"])},
          {~s(["unit n password=example-pass next day"]), pw, pw_clean}
        ],
        key <- ["title", "description", "message"] do
      row = %{"body" => body, "attributes" => attrs}
      assert {_, forms} = StoredTrapRedaction.redact(row, ["attributes"])
      action = %{"note" => ~s({#{bgp},"args":#{src},"#{key}":#{src}})}
      clean = ~s({#{bgp},"args":#{src},"#{key}":#{dst}})
      assert StoredTrapRedaction.redact_copies(action, [], forms, :traps)["note"] == clean
    end
  end

  test "self-evidencing serialized traps redact, copy, and verify rendered arrays" do
    for key <- ["message", "body"],
        {comm, leaf, masked} <- [
          {"example-value", "unit 7 sent example-value today", "unit 7 sent [REDACTED] today"},
          {"n", ~S(unit n\n next day), ~S(unit [REDACTED]\n next day)},
          {"example/value", ~S(unit 7 sent example\/value today), "unit 7 sent [REDACTED] today"}
        ] do
      wrap = fn c, v ->
        ~s({"event":"trap","snmp":{"community":"#{c}","varbinds":[]},) <>
          ~s("args":["#{leaf}"],"#{key}":["#{v}"]})
      end

      {doc, expected} = {wrap.(comm, leaf), wrap.("[REDACTED]", masked)}
      row = %{"body" => doc, "attributes" => "{}"}
      refute StoredTrapRedaction.checked?(row, ["attributes"], nil)
      assert {clean, [_ | _] = forms} = StoredTrapRedaction.redact(row, ["attributes"])

      assert clean["body"] == expected and
               StoredTrapRedaction.checked?(clean, ["attributes"], nil)

      assert SecretRedaction.redact_snmp_trap(row)["body"] == expected
      assert SecretRedaction.redact_log_text(row, doc) == expected
      action = %{"input_values" => Jason.encode!(%{"note" => doc})}
      assert {active, [_ | _]} = StoredTrapRedaction.redact_traps(action, ["input_values"])
      assert Jason.decode!(active["input_values"])["note"] == expected
      copy = %{"note" => ~s({"args":["#{leaf}"],"#{key}":["#{leaf}"]})}
      clean_copy = ~s({"args":["#{leaf}"],"#{key}":["#{masked}"]})
      assert StoredTrapRedaction.redact_copies(copy, [], forms, :traps)["note"] == clean_copy
      open = ~s({"event":"trap","snmp":{"community":"[REDACTED]"},"#{key}":["#{leaf}"]})
      refute StoredTrapRedaction.checked?(%{"body" => open}, [], nil)
    end
  end

  test "a partial match across a JSON boundary leaves the whole document intact" do
    body = ~s(prefix [1] {"message":"keep"} [2] suffix)

    for community <- ["prefix [", "prefix [1] {", "} [2] suffix", "] suffix"] do
      log = %{"attributes" => %{"snmp" => %{"community" => community, "varbinds" => []}}}
      assert SecretRedaction.redact_log_text(log, body) == body
    end
  end

  test "masks custom trap copies in sibling attributes and event unmapped fields" do
    {custom, masked} = {"unit 7 sent example-value today", "unit 7 sent [REDACTED] today"}
    snmp = %{"community" => "example-value", "varbinds" => []}
    inner = %{"snmp" => snmp, "inner_note" => custom}
    clean = %{"snmp" => %{snmp | "community" => "[REDACTED]"}, "inner_note" => masked}

    for {rec, want} <- [
          {%{
             "message" => custom,
             "title" => "Fired: " <> custom,
             "unmapped" => %{"log_attributes" => inner, "note" => custom}
           },
           %{
             "message" => masked,
             "title" => "Fired: " <> masked,
             "unmapped" => %{"log_attributes" => clean, "note" => masked}
           }},
          {%{"body" => custom, "attributes" => %{"attributes" => inner, "outer_note" => custom}},
           %{"body" => masked, "attributes" => %{"attributes" => clean, "outer_note" => masked}}}
        ],
        do: assert(SecretRedaction.redact_snmp_trap(rec) == want)
  end

  test "leaves non-SNMP JSON containing community URLs untouched while redacting genuine SNMP JSON" do
    padding = String.duplicate("<span>example row text</span> ", 2_500)

    large_details =
      Jason.encode!(%{
        "description" =>
          padding <> "https://github.com/community-scripts/example?ref=docs&mode=view",
        "status" => "running"
      })

    non_snmp_record = %{
      "service_name" => "example-vm-check",
      "details" => large_details,
      "message" => "healthy"
    }

    assert SecretRedaction.redact_snmp_trap(non_snmp_record) == non_snmp_record

    # Sibling genuine SNMP payloads must still be redacted even alongside large non-SNMP JSON.
    for {field, value, expected_absent, expected_present} <- [
          {"message", ~s({"event":"trap","snmp":{"community":"example-secret"}}),
           "example-secret", "[REDACTED]"},
          {"message", ~s({"note":"SNMP request refused, community name: example-secret"}),
           "example-secret", "[REDACTED]"},
          {"message", ~s({"note":"Community String=example-secret"}), "example-secret",
           "[REDACTED]"},
          {"details", ~s({"snmp_community":"example-secret"}), "example-secret", "[REDACTED]"}
        ] do
      record =
        non_snmp_record
        |> Map.put("extra_details", large_details)
        |> Map.put(field, value)

      redacted = SecretRedaction.redact_snmp_trap(record)
      refute redacted[field] =~ expected_absent
      assert redacted[field] =~ expected_present
      assert redacted["extra_details"] == large_details
    end
  end

  test "hides a text that is too large for a pattern instead of raising" do
    # Longer than what a pattern can read of such names.
    names = "password " <> String.duplicate("a_", 1_000_000) <> "="
    assert SecretRedaction.redact_text(names) == SecretRedaction.withheld_text()
  end
end

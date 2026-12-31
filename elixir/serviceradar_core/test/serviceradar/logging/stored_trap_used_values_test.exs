defmodule ServiceRadar.Logging.StoredTrapUsedValuesTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.SnmpTrapCopies
  alias ServiceRadar.Logging.StoredTrapRedaction
  alias ServiceRadar.Observability.EventTitle
  alias ServiceRadar.Observability.SnmpCommunityScrub.Columns
  alias ServiceRadar.Observability.SnmpCommunityScrub.Target

  # Every value below is invented.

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

  test "masks a serialized trap in active action inputs without changing unrelated credentials" do
    for trap <- [
          %{"event" => "trap", "snmp" => %{"community" => "example-community"}},
          %{"snmp" => snmp("example-community")}
        ] do
      text = Jason.encode!(Map.put(trap, "token", "example-keep"))

      inputs = %{
        "event_summary" => %{"message" => text},
        "extra_vars" => %{"snmp" => %{"community" => "example-operator"}},
        "password" => "example-input"
      }

      row = %{"input_values" => Jason.encode!(inputs)}
      assert {clean, [_ | _]} = StoredTrapRedaction.redact_traps(row, ["input_values"])
      decoded = Jason.decode!(clean["input_values"])
      cleaned = decoded["event_summary"]["message"]
      assert is_binary(cleaned)
      refute cleaned =~ "example-community"
      assert Jason.decode!(cleaned)["snmp"]["community"] == "[REDACTED]"
      assert Jason.decode!(cleaned)["token"] == "example-keep"
      assert Map.delete(decoded, "event_summary") == Map.delete(inputs, "event_summary")
      assert StoredTrapRedaction.checked?(clean, ["input_values"], nil)
      assert StoredTrapRedaction.redact_traps(clean, ["input_values"]) == {clean, []}
    end
  end

  test "an action's own event text preserves operator input alongside a genuine trap" do
    config = ~s(poll {"snmp":{"community":"example-operator"}})
    extra = "poll snmp.community=example-operator"
    attrs = %{"snmp" => snmp("example-trap")}
    event = %{"message" => config, "unmapped" => %{"log_attributes" => attrs}}
    log = %{"body" => extra, "attributes" => attrs}
    rendered = %{"body" => "unit 7 sent example-trap today", "attributes" => attrs}

    targets = for target <- Target.all(false), column <- target.used, do: {target, column}
    assert targets != []

    for {target, column} <- targets do
      plain = %{column => Jason.encode!(log)}
      assert {kept, _, true} = Columns.redact(target, plain, [])
      assert Jason.decode!(kept[column])["body"] == extra
      refute Columns.checked?(target, kept, nil, [])

      row = %{column => Jason.encode!(%{"items" => [event, rendered]})}
      assert {clean, texts, true} = Columns.redact(target, row, [])
      assert {swept, true} = Columns.redact_copies(target, clean, texts, [])
      assert [event, rendered] = Jason.decode!(swept[column])["items"]
      assert event["message"] == config
      assert rendered["body"] == "unit 7 sent [REDACTED] today"
      refute swept[column] =~ "example-trap"
      assert Columns.checked?(target, swept, nil, [])
    end
  end

  test "only explicit trap evidence permits changing a serialized action input" do
    target = Enum.find(Target.all(false), &(&1.table == "northbound_action_invocations"))
    config = %{"snmp" => %{"community" => "example-community"}}
    trap = %{"event" => "trap", "snmp" => %{"community" => "example-community"}}
    text = Jason.encode!(%{"events" => [trap], "configuration" => config})
    row = %{"input_values" => Jason.encode!(%{"body" => text, "title" => Jason.encode!(config)})}
    refute Columns.checked?(target, row, nil, [])
    assert {clean, [_ | _], true} = Columns.redact(target, row, [])
    inputs = Jason.decode!(clean["input_values"])
    assert inputs["title"] == Jason.encode!(config)
    assert %{"events" => [event], "configuration" => ^config} = Jason.decode!(inputs["body"])
    assert event["snmp"]["community"] == "[REDACTED]"
    assert Columns.checked?(target, clean, nil, [])
    refute Columns.checked?(target, %{"result_summary" => clean["input_values"]}, nil, [])

    embedded = %{
      "note" => "body=#{Jason.encode!(trap)}|site=SITE01",
      "operator" => "body=#{Jason.encode!(config)}|site=SITE01"
    }

    embedded_row = %{"input_values" => Jason.encode!(embedded)}
    refute Columns.checked?(target, embedded_row, nil, [])
    assert {clean_embedded, [_ | _], true} = Columns.redact(target, embedded_row, [])
    decoded = Jason.decode!(clean_embedded["input_values"])

    assert decoded["note"] ==
             ~s(body={"event":"trap","snmp":{"community":"[REDACTED]"}}|site=SITE01)

    assert decoded["operator"] == embedded["operator"]
    assert Columns.checked?(target, clean_embedded, nil, [])

    nested_trap = Jason.encode!(%{"event_summary" => %{"body" => Jason.encode!(trap)}})
    nested_config = Jason.encode!(%{"event_summary" => %{"body" => Jason.encode!(config)}})

    nested_row = %{
      "input_values" => Jason.encode!(%{"note" => nested_trap, "cfg" => nested_config})
    }

    refute Columns.checked?(target, nested_row, nil, [])
    assert {clean_nested, [_ | _], true} = Columns.redact(target, nested_row, [])
    decoded_nested = Jason.decode!(clean_nested["input_values"])
    assert decoded_nested["cfg"] == nested_config
    refute decoded_nested["note"] =~ "example-community"
    assert Columns.checked?(target, clean_nested, nil, [])
  end

  test "a serialized copy keeps an identical BGP community and the source formatting" do
    bgp = ~s({"community" : "64500:100"})
    prefix = ~s([ #{bgp}, {"event":"trap", "snmp": { "community": ")
    tail = ~s(" }}, #{bgp} ])
    body = prefix <> "64500:100" <> tail
    masked = prefix <> "[REDACTED]" <> tail

    for scope <- [:all, :traps] do
      row = %{"title" => "Fired: " <> body}

      redact =
        if scope == :all,
          do: &StoredTrapRedaction.redact/2,
          else: &StoredTrapRedaction.redact_traps/2

      assert {clean, [_ | _] = texts} = redact.(row, [])
      assert clean["title"] == "Fired: " <> masked

      cut = %{"note" => "Received: " <> prefix <> "64500..."}
      copy = StoredTrapRedaction.redact_copies(cut, [], texts, scope)
      assert copy["note"] == "Received: " <> prefix <> "[REDACTED]..."
    end
  end

  test "a structured trap uses its JSON paths even when the log text names the same community" do
    bgp = ~s({"community":"64500:100","name":"example-route"})
    prefix = ~s(Fired: 64500:100 body={"bgp":#{bgp}, "snmp":{"community":")
    body = prefix <> ~s(64500:100"}})
    attrs = %{"snmp" => %{"community" => "64500:100", "varbinds" => []}}
    log = %{"body" => body, "attributes" => Jason.encode!(attrs)}

    assert {clean, texts} = StoredTrapRedaction.redact(log, ["attributes"])

    assert clean["body"] ==
             ~s(Fired: [REDACTED] body={"bgp":#{bgp}, "snmp":{"community":"[REDACTED]"}})

    refute Enum.any?(SnmpTrapCopies.copy_words(texts), &String.contains?(&1, "example-route"))
  end

  test "serialized copy forms without explicit trap evidence never mask operational inputs" do
    invocations = Enum.find(Target.all(false), &(&1.table == "northbound_action_invocations"))
    handlers = Enum.find(Target.all(false), &(&1.table == "northbound_action_event_handlers"))

    versions =
      Enum.find(Target.all(false), &(&1.table == "northbound_action_event_handler_versions"))

    config = %{"snmp" => %{"community" => "example-operator"}}
    config_json = Jason.encode!(config)

    mixed = %{
      "configuration" => config,
      "event" => "trap",
      "snmp" => %{"community" => "example-operator"}
    }

    mixed_json = Jason.encode!(mixed)

    row = %{
      "result_summary" => Jason.encode!(%{"config" => config_json, "mixed" => mixed_json}),
      "input_values" => Jason.encode!(%{"config" => config_json, "mixed" => mixed_json})
    }

    assert {clean, trap_texts, true} = Columns.redact(invocations, row, [])
    assert {swept, true} = Columns.redact_copies(invocations, clean, trap_texts, [])

    summary = Jason.decode!(swept["result_summary"])
    assert Jason.decode!(summary["config"]) == %{"snmp" => %{"community" => "[REDACTED]"}}

    assert Jason.decode!(summary["mixed"]) == %{
             "configuration" => %{"snmp" => %{"community" => "[REDACTED]"}},
             "event" => "trap",
             "snmp" => %{"community" => "[REDACTED]"}
           }

    inputs = Jason.decode!(swept["input_values"])
    assert inputs["config"] == config_json

    assert Jason.decode!(inputs["mixed"]) == %{
             "configuration" => config,
             "event" => "trap",
             "snmp" => %{"community" => "[REDACTED]"}
           }

    assert Columns.checked?(invocations, swept, nil, [])

    handler_row = %{"metadata" => Jason.encode!(%{"config" => config_json})}
    assert {^handler_row, true} = Columns.redact_copies(handlers, handler_row, trap_texts, [])

    version_row = %{
      "changes" => Jason.encode!(%{"config" => config_json}),
      "version_action_inputs" => Jason.encode!(%{"config" => config_json})
    }

    assert {^version_row, true} = Columns.redact_copies(versions, version_row, trap_texts, [])

    alert_copy = %{"title" => "Fired: " <> config_json}

    assert StoredTrapRedaction.redact_copies(alert_copy, [], trap_texts, :all) == %{
             "title" => ~s(Fired: {"snmp":{"community":"[REDACTED]"}})
           }
  end

  test "copy search words preserve non-JSON cut and extracted titles beside trailing JSON" do
    padding = String.duplicate("status ok ", 20)

    json =
      ~s({"configuration":{"snmp":{"community":"example-operator"}},"event":"trap","snmp":{"community":"example-value"}})

    body = "unit 7 sent example-value today " <> padding <> json
    attrs = %{"snmp" => %{"community" => "example-value", "varbinds" => []}}

    assert {_clean, trap_texts} =
             StoredTrapRedaction.redact(%{"body" => body, "attributes" => Jason.encode!(attrs)}, [
               "attributes"
             ])

    words = SnmpTrapCopies.copy_words(trap_texts)
    title = EventTitle.event_title(%{"message" => body})
    refute String.contains?(title, "{")
    assert Enum.any?(words, &String.contains?(title, &1))
    refute Enum.any?(words, &String.contains?(&1, "example-"))

    alert = %{"title" => title, "description" => "overridden alert description"}
    redacted_alert = StoredTrapRedaction.redact_copies(alert, [], trap_texts)
    assert redacted_alert["title"] == String.replace(title, "example-value", "[REDACTED]")
    assert redacted_alert["description"] == "overridden alert description"

    extracted_body = ~s(#{json} msg=unit 7 sent example-value today)

    assert {_clean, extracted_texts} =
             StoredTrapRedaction.redact(
               %{"body" => extracted_body, "attributes" => Jason.encode!(attrs)},
               ["attributes"]
             )

    extracted_words = SnmpTrapCopies.copy_words(extracted_texts)
    extracted_title = EventTitle.event_title(%{"message" => extracted_body})
    assert extracted_title == "unit 7 sent example-value today"
    assert Enum.any?(extracted_words, &String.contains?(extracted_title, &1))
    refute Enum.any?(extracted_words, &String.contains?(&1, "example-"))
  end

  test "serialized copy filters find cut messages without carrying operator values into SQL" do
    for suffix <- ["one", "two"] do
      config =
        ~s({"snmp":{"community":"example-operator-#{suffix}"},"label":"example-label-#{suffix}"})

      prefix = ~s({"configuration":#{config},"event":"trap","snmp":{"community":")
      text = prefix <> ~s(example-trap-#{suffix}"},"password":"example-pass-#{suffix}"})
      assert {_, [_ | _] = texts} = StoredTrapRedaction.redact_traps(%{"message" => text}, [])
      words = SnmpTrapCopies.copy_words(texts)
      assert Enum.any?(words, &(&1 != "" and String.contains?(prefix, &1)))
      for word <- words, do: refute(word =~ "example-")
    end
  end

  test "redacts the traps in values that are still used, and no other credential" do
    for text <- [@head <> "example-community", "trap community example-community received"] do
      event = %{
        "message" => text,
        "unmapped" => %{"log_attributes" => %{"snmp" => snmp("example-community")}}
      }

      inputs = %{
        "event" => event,
        "note" => "Seen: " <> text,
        "metadata" => %{
          "correlation_uid" => "stateful_rule:rule-1:snmp.community=example-old|site=SITE01",
          "serviceradar" => %{
            "rule_id" => "rule-1",
            "group_key" => "snmp.community=example-old|site=SITE01"
          },
          "incident_group_key" => "site=SITE01|snmp.community=example, old",
          "incident_group_values" => %{"site" => "SITE01", "snmp.community" => "example, old"}
        },
        "fired" => "Stateful rule Link triggered for snmp.community=example-old (1/3 in 300s)",
        # What an operator entered.
        "command" => "poll snmp.community=example-old|site=SITE01 password=example-two",
        "extra_vars" => %{
          "api_token" => "example-token",
          "snmp" => %{"community" => "example-new"},
          "snmp.community" => "example-new",
          "group_key" => "snmp.community=example-new",
          "group_values" => ["snmp.community"],
          "message" => "example-new",
          "note" => "snmp.community=example-new"
        }
      }

      assert {%{"input_values" => redacted}, [_ | _]} =
               StoredTrapRedaction.redact_traps(%{"input_values" => Jason.encode!(inputs)}, [
                 "input_values"
               ])

      refute redacted =~ "example-community"
      redacted = Jason.decode!(redacted)
      assert redacted["extra_vars"] == inputs["extra_vars"]

      group_key = "snmp.community=[REDACTED]|site=SITE01"

      assert redacted["metadata"] == %{
               "correlation_uid" => "stateful_rule:rule-1:" <> group_key,
               "serviceradar" => %{"rule_id" => "rule-1", "group_key" => group_key},
               "incident_group_key" => "site=SITE01|snmp.community=[REDACTED]",
               "incident_group_values" => %{"site" => "SITE01", "snmp.community" => "[REDACTED]"}
             }

      assert redacted["fired"] ==
               "Stateful rule Link triggered for snmp.community=[REDACTED] (1/3 in 300s)"

      assert redacted["command"] == inputs["command"]
    end
  end

  test "keeps what an operator entered, also when a stored trap shows it" do
    trap_texts = [{:trap, "blue", @name}, {:trap, "blue team", nil}]

    inputs = %{
      "command" => "poll snmp.community=blue host=host01",
      "ticket" => @head <> "link down, poll --snmp-community=example-new",
      "extra_vars" => %{
        "snmp.community" => "blue team",
        "site.snmp.community" => "blue",
        "snmp.detail" => "blue",
        "group_values" => %{"snmp.community" => "blue"}
      }
    }

    alert = %{
      "incident_group_key" => "snmp.detail=blue|site=SITE01",
      "incident_group_values" => %{"snmp.detail" => "blue", "site" => "SITE01"},
      "title" => "Stateful rule Link triggered for snmp.detail=blue (1/3 in 300s)",
      # A template put the operator's words beside the ones of the alert.
      "note" =>
        "Stateful rule Link triggered for site=SITE01|snmp.community=blue (1/3 in 300s) " <>
          "poll snmp.community=blue",
      "correlation" => "stateful_rule:rule-1:snmp.community=blue poll snmp.community=blue"
    }

    row = %{"input_values" => Jason.encode!(Map.put(inputs, "alert", alert))}
    redacted = StoredTrapRedaction.redact_copies(row, ["input_values"], trap_texts, :traps)

    assert Jason.decode!(redacted["input_values"]) ==
             Map.put(inputs, "alert", %{
               "incident_group_key" => "snmp.detail=[REDACTED]|site=SITE01",
               "incident_group_values" => %{"snmp.detail" => "[REDACTED]", "site" => "SITE01"},
               "title" => "Stateful rule Link triggered for snmp.detail=[REDACTED] (1/3 in 300s)",
               "note" =>
                 "Stateful rule Link triggered for site=SITE01|snmp.community=[REDACTED] " <>
                   "(1/3 in 300s) poll snmp.community=blue",
               "correlation" =>
                 "stateful_rule:rule-1:snmp.community=[REDACTED] poll snmp.community=blue"
             })

    # Without a trap, only the group key tells what a community is.
    note = alert["note"]
    row = %{"input_values" => Jason.encode!(%{"note" => note})}
    assert {redacted, []} = StoredTrapRedaction.redact_traps(row, ["input_values"])

    assert Jason.decode!(redacted["input_values"])["note"] ==
             String.replace(note, "snmp.community=blue (", "snmp.community=[REDACTED] (")
  end

  test "redacts what a template joined to other words" do
    copies = [
      @head <> "blue",
      "stateful_rule:rule-1:snmp.community=blue|site=SITE01",
      "Stateful rule Link triggered for snmp.detail=blue (1/3 in 300s)"
    ]

    redact = fn inputs ->
      row = %{"input_values" => Jason.encode!(inputs)}
      trap = {:trap, "blue", @name}
      redacted = StoredTrapRedaction.redact_copies(row, ["input_values"], [trap], :traps)
      Jason.decode!(redacted["input_values"])
    end

    for in_front <- ["prefix_", "prefix-", "prefix.", "note: "] do
      inputs = Enum.map(copies, &(in_front <> &1))
      assert redact.(inputs) == Enum.map(inputs, &String.replace(&1, "blue", "[REDACTED]"))
    end

    # A letter makes it another word.
    for letter <- ["x", "\u00E9"], copy <- Enum.take(copies, 2) do
      assert redact.([letter <> copy]) == [letter <> copy]
    end

    # What the text itself tells needs no trap.
    group_key = "stateful_rule:rule-1:snmp.community=example, old|site=SITE01"
    inputs = ["prefix_" <> @head <> "community name: example-refused", "note-" <> group_key]
    row = %{"input_values" => Jason.encode!(["x" <> group_key | inputs])}

    assert {%{"input_values" => redacted}, []} =
             StoredTrapRedaction.redact_traps(row, ["input_values"])

    assert Jason.decode!(redacted) == [
             "x" <> group_key,
             "prefix_" <> @head <> "community name: [REDACTED]",
             "note-stateful_rule:rule-1:snmp.community=[REDACTED]|site=SITE01"
           ]
  end

  test "withholds a text that is too large for the pattern of a rule's text" do
    text = "snmp.detail=blue Stateful rule " <> String.duplicate("a", 6_000_000)
    row = %{"input_values" => Jason.encode!(%{"note" => text})}
    trap = {:trap, "blue", @name}

    redacted = StoredTrapRedaction.redact_copies(row, ["input_values"], [trap], :traps)
    assert StoredTrapRedaction.withheld?(row, redacted)
  end

  test "redacts a refused name in a trap that an action kept, and in nothing else" do
    refused = "community name: example-refused"

    snmp = %{
      "community" => "example-community",
      "detail" => refused,
      "varbinds" => [
        %{
          "oid" => "1.3.6.1.4.1.99999.1.1",
          "value" => "OCTET STRING: " <> refused,
          "raw" => "example-refused"
        }
      ]
    }

    inputs = %{
      "event" => %{
        "message" => @head <> refused,
        "unmapped" => %{"log_attributes" => %{"snmp" => snmp}}
      },
      "note" => refused
    }

    {%{"input_values" => redacted}, _trap_texts} =
      StoredTrapRedaction.redact_traps(%{"input_values" => Jason.encode!(inputs)}, [
        "input_values"
      ])

    assert %{"event" => event, "note" => ^refused} = Jason.decode!(redacted)
    assert event["message"] == @head <> "community name: [REDACTED]"
    refute inspect(event) =~ "example-refused"
  end

  test "redacts a refused name in the text of a trap that an action got as an input" do
    refused = "community name: example-refused, on port 7"
    # Only the address of a trap says that a text is one.
    entered = "SNMP trap configuration: community string=example-value"
    inputs = %{"note" => "Trap: " <> @head <> refused, "text" => refused, "entered" => entered}

    {%{"input_values" => redacted}, []} =
      StoredTrapRedaction.redact_traps(%{"input_values" => Jason.encode!(inputs)}, [
        "input_values"
      ])

    assert Jason.decode!(redacted) == %{
             "note" => "Trap: " <> @head <> "community name: [REDACTED], on port 7",
             "text" => refused,
             "entered" => entered
           }

    row = %{
      "input_values" => Jason.encode!(["SNMP trap configuration: public", @head <> "public"])
    }

    trap = {:trap, "public", nil}
    redacted = StoredTrapRedaction.redact_copies(row, ["input_values"], [trap], :traps)

    assert Jason.decode!(redacted["input_values"]) ==
             ["SNMP trap configuration: public", @head <> "[REDACTED]"]

    for head <- ["SNMP trap from 192.0.2.10: ", "SNMP trap .1.3.6.1 from 2001:db8::1: "] do
      row = %{"input_values" => Jason.encode!([head <> refused])}

      {%{"input_values" => redacted}, []} =
        StoredTrapRedaction.redact_traps(row, ["input_values"])

      assert Jason.decode!(redacted) == [head <> "community name: [REDACTED], on port 7"]
    end
  end
end

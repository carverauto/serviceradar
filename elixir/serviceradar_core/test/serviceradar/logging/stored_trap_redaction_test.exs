defmodule ServiceRadar.Logging.StoredTrapRedactionTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.StoredTrapRedaction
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

  test "a verified outer trap cannot vouch for a serialized trap in a pending array" do
    attrs = %{"snmp" => %{"community" => "[REDACTED]", "varbinds" => []}}
    event = %{"unmapped" => %{"log_attributes" => attrs}}
    bad = ~s({"event":"trap","snmp":{"community":"example-pending"},})
    masked = ~s({"event":"trap","snmp":{"community":"[REDACTED]"}})

    for {key, outer} <- [{"body", %{"attributes" => attrs}}, {"message", event}],
        wrap <- [& &1, &Jason.encode!(%{"body" => &1}), &%{"title" => &1}, &%{"body" => &1}],
        shape <- [&["ordinary", [nil, wrap.(&1)]], &[%{"nested" => [wrap.(&1)]}], wrap] do
      row = fn text -> %{"payload" => Jason.encode!(Map.put(outer, key, shape.(text)))} end
      refute StoredTrapRedaction.checked?(row.(bad), ["payload"], nil)
      assert StoredTrapRedaction.checked?(row.(masked), ["payload"], nil)
    end

    vb_row = fn text ->
      vb = [%{"oid" => "1.3.6.1.4.1.99999.1.1", "value" => text}]
      snmp = %{attrs["snmp"] | "varbinds" => vb}
      %{"payload" => Jason.encode!(%{"attributes" => %{"snmp" => snmp}})}
    end

    refute StoredTrapRedaction.checked?(vb_row.(bad), ["payload"], nil)
    assert StoredTrapRedaction.checked?(vb_row.(masked), ["payload"], nil)
  end

  test "redacts a trap's log row and names the text that copies repeat" do
    row = %{
      "body" => @head <> "example-community",
      "attributes" => Jason.encode!(%{"snmp" => snmp("example-community")}),
      "resource_attributes" => ~s({ "site" : "SITE01" })
    }

    assert {redacted, [{:trap, "example-community", @name}]} =
             StoredTrapRedaction.redact(row, @log_json)

    assert redacted["body"] == @head <> "[REDACTED]"

    assert Jason.decode!(redacted["attributes"]) == %{
             "snmp" => %{
               "version" => "V2C",
               "community" => "[REDACTED]",
               "detail" => "[REDACTED]",
               "varbinds" => [
                 %{"oid" => "1.3.6.1.4.1.99999.1.1", "value" => "OCTET STRING: synthetic notice"},
                 %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "[REDACTED]"}
               ]
             }
           }

    assert redacted["resource_attributes"] == ~s({ "site" : "SITE01" })
    assert StoredTrapRedaction.redact(redacted, @log_json) == {redacted, []}
  end

  test "redacts an event's message by the log attributes it kept" do
    row = %{
      "message" => @head <> "example-community",
      "metadata" => "{}",
      "unmapped" =>
        Jason.encode!(%{"log_attributes" => %{"snmp" => snmp("example-community")}, "kept" => 1})
    }

    assert {redacted, [{:trap, "example-community", @name}]} =
             StoredTrapRedaction.redact(row, ["metadata", "unmapped"])

    assert redacted["message"] == @head <> "[REDACTED]"
    assert Jason.decode!(redacted["unmapped"])["kept"] == 1
    refute redacted["unmapped"] =~ "example-community"
  end

  test "redacts an accepted alert input, which holds a log or an event as one document" do
    log = %{
      "body" => @head <> "example-community",
      "attributes" => %{"snmp" => snmp("example-community")}
    }

    event = %{
      "message" => @head <> "example-community",
      "unmapped" => %{"log_attributes" => %{"snmp" => snmp("example-community")}}
    }

    for {input, text} <- [{log, "body"}, {event, "message"}] do
      assert {redacted, [{:trap, "example-community", @name}]} =
               StoredTrapRedaction.redact(%{"payload" => Jason.encode!(input)}, ["payload"])

      assert Jason.decode!(redacted["payload"])[text] == @head <> "[REDACTED]"
      refute redacted["payload"] =~ "example-community"
    end
  end

  test "redacts the other credentials of a row only together with a community" do
    row = &%{"body" => &1 <> " password=example-two", "attributes" => ~s({"token": "example"})}

    assert StoredTrapRedaction.redact(row.("link down"), @log_json) == {row.("link down"), []}

    for {text, redacted} <- [
          {"snmp_community=example-value", "snmp_community=[REDACTED]"},
          {"Request refused, community name: example-value",
           "Request refused, community name: [REDACTED]"}
        ] do
      assert {%{"body" => body, "attributes" => attributes}, []} =
               StoredTrapRedaction.redact(row.(text), @log_json)

      assert body == redacted <> " password=[REDACTED]"
      assert Jason.decode!(attributes) == %{"token" => "[REDACTED]"}
    end
  end

  test "leaves the community of a route alone" do
    row = %{
      "body" => "route community 64500:100 accepted by the snmp poller password=example-two",
      "attributes" => ~s({ "bgp" : {"community": "64500:100"}, "community": "64500:200" }),
      "resource_attributes" => nil
    }

    assert StoredTrapRedaction.redact(row, @log_json) == {row, []}
  end

  test "redacts every text that repeats a trap beside its attributes" do
    row = %{
      "target_snapshots" =>
        Jason.encode!([
          %{
            "summary" => "Rule fired: " <> @head <> "example-community",
            "event" => %{"log_attributes" => %{"snmp" => snmp("example-community")}}
          }
        ])
    }

    assert {redacted, [{:trap, "example-community", nil}]} =
             StoredTrapRedaction.redact(row, ["target_snapshots"])

    assert [%{"summary" => "Rule fired: " <> @head <> "[REDACTED]"}] =
             Jason.decode!(redacted["target_snapshots"])
  end

  test "masks a community that a custom trap rule put inside the text" do
    words = "trap from 192.0.2.10 with community "

    row = %{
      "body" => words <> "example-community received",
      "attributes" => Jason.encode!(%{"snmp" => snmp("example-community")})
    }

    assert {%{"body" => body}, trap_texts} = StoredTrapRedaction.redact(row, @log_json)
    assert body == words <> "[REDACTED] received"

    copy = %{
      "title" => "Rule fired: " <> row["body"],
      "description" => "example-community center"
    }

    assert StoredTrapRedaction.redact_copies(copy, [], trap_texts) == %{
             "title" => "Rule fired: " <> body,
             "description" => "example-community center"
           }
  end

  test "masks only whole words, and never the words that name the trap" do
    row = %{
      "body" => "SNMP trap 1.3.6.1.4.1.99999.0.1 from 192.0.2.10: trap on trap-1 of 1.trap.1",
      "attributes" => Jason.encode!(%{"snmp" => %{"community" => "trap"}})
    }

    assert {%{"body" => body}, _trap_texts} = StoredTrapRedaction.redact(row, @log_json)
    assert body == @head <> "[REDACTED] on trap-1 of 1.trap.1"
  end

  test "finds a copy of a custom text only by the whole text" do
    for text <- [
          "trap community example-community, retry with example-community now",
          "trap  from host01  community example-community",
          "example-community sent a trap",
          @head <> "example-community received",
          "trap community example-community " <> String.duplicate("long ", 50)
        ] do
      row = %{
        "body" => text,
        "attributes" => Jason.encode!(%{"snmp" => snmp("example-community")})
      }

      assert {%{"body" => body}, trap_texts} = StoredTrapRedaction.redact(row, @log_json)
      assert body == String.replace(text, "example-community", "[REDACTED]")

      title = EventTitle.event_title(%{"message" => text})

      copy = %{
        "title" => title,
        "description" => "Rule fired: " <> text,
        "other" => "example-community center",
        "metadata" => Jason.encode!(%{"group_key" => "body=#{text}|site=SITE01"})
      }

      assert StoredTrapRedaction.redact_copies(copy, ["metadata"], trap_texts) ==
               %{
                 "title" => String.replace(title, "example-community", "[REDACTED]"),
                 "description" => "Rule fired: " <> body,
                 "other" => "example-community center",
                 "metadata" => Jason.encode!(%{"group_key" => "body=#{body}|site=SITE01"})
               }
    end
  end

  test "masks what is left of a community where a title is cut" do
    words = String.duplicate("long ", 34)

    row = %{
      "body" => words <> "example-community received",
      "attributes" => Jason.encode!(%{"snmp" => snmp("example-community")})
    }

    assert {_row, trap_texts} = StoredTrapRedaction.redact(row, @log_json)

    title = EventTitle.event_title(%{"message" => row["body"]})
    assert title == words <> "example-co..."

    assert StoredTrapRedaction.redact_copies(%{"title" => title}, [], trap_texts) ==
             %{"title" => words <> "[REDACTED]..."}
  end

  test "looks for no copies of a text in which another varbind shows the community's word" do
    row = %{
      "body" => "Interface public down",
      "attributes" =>
        Jason.encode!(%{
          "snmp" => %{
            "community" => "public",
            "varbinds" => [
              %{
                "oid" => "1.3.6.1.4.1.99999.1.1",
                "value" => "OCTET STRING: Interface public down"
              }
            ]
          }
        })
    }

    assert {%{"body" => "Interface public down"}, []} = StoredTrapRedaction.redact(row, @log_json)
  end

  test "leaves unrelated texts that begin like a custom text" do
    row = %{
      "body" => "port 1 down",
      "attributes" => Jason.encode!(%{"snmp" => %{"community" => "1", "varbinds" => []}})
    }

    assert {%{"body" => "port [REDACTED] down"}, trap_texts} =
             StoredTrapRedaction.redact(row, @log_json)

    unrelated = %{
      "body" => "switch02: port 1 is up, port 2 is down",
      "title" => "switch02: support 1... port 1"
    }

    assert StoredTrapRedaction.redact_copies(unrelated, [], trap_texts) == unrelated
  end

  test "the text of a trap is no copy of another trap" do
    row = %{
      "body" => @head <> "public access down",
      "attributes" =>
        Jason.encode!(%{
          "snmp" => %{
            "community" => "example-community",
            "varbinds" => [
              %{"oid" => "1.3.6.1.4.1.99999.1.1", "value" => "OCTET STRING: public access down"}
            ]
          }
        })
    }

    public = [{:trap, "public", @name}]
    assert StoredTrapRedaction.redact_copies(row, @log_json, public) == row

    # Nor after the trap itself was redacted.
    {redacted, _trap_texts} = StoredTrapRedaction.redact(row, @log_json)
    assert redacted["body"] == row["body"]
    assert StoredTrapRedaction.redact_copies(redacted, @log_json, public) == redacted
  end

  test "redacts the other credentials of a row that holds only a copy" do
    log = %{
      "body" => @head <> "example-community",
      "attributes" => Jason.encode!(%{"snmp" => snmp("example-community")})
    }

    alert = %{
      "title" => log["body"],
      "metadata" => Jason.encode!(%{"token" => "example-token", "note" => "kept"})
    }

    {_log, trap_texts} = StoredTrapRedaction.redact(log, @log_json)
    # Nothing in the alert itself tells that it holds a community.
    assert {^alert, []} = StoredTrapRedaction.redact(alert, ["metadata"])

    redacted = StoredTrapRedaction.redact_copies(alert, ["metadata"], trap_texts)
    assert redacted["title"] == @head <> "[REDACTED]"
    assert Jason.decode!(redacted["metadata"]) == %{"token" => "[REDACTED]", "note" => "kept"}

    # An action still needs the other credentials.
    used = StoredTrapRedaction.redact_copies(alert, ["metadata"], trap_texts, :traps)
    assert used == %{alert | "title" => @head <> "[REDACTED]"}
    # A row without a copy stays.
    other = %{alert | "title" => "Interface down"}
    assert StoredTrapRedaction.redact_copies(other, ["metadata"], trap_texts) == other
  end

  test "the community of another trap leaves a trap whole until its own copies are known" do
    for text <- [&(@head <> &1), &("unit sent " <> &1)] do
      row = fn community ->
        %{
          "body" => text.(community),
          "attributes" => Jason.encode!(%{"snmp" => snmp(community), "note" => text.("blue")})
        }
      end

      {_row, blue} = StoredTrapRedaction.redact(row.("blue"), @log_json)
      swept = StoredTrapRedaction.redact_copies(row.("blue team"), @log_json, blue)
      assert swept["body"] == text.("blue team")
      assert Jason.decode!(swept["attributes"])["note"] == text.("[REDACTED]")

      assert {redacted, [_ | _] = trap_texts} = StoredTrapRedaction.redact(swept, @log_json)
      assert redacted["body"] == text.("[REDACTED]")
      refute redacted["attributes"] =~ "blue"

      copy = StoredTrapRedaction.redact_copies(%{"title" => text.("blue team")}, [], blue)

      assert StoredTrapRedaction.redact_copies(copy, [], trap_texts) ==
               %{"title" => text.("[REDACTED]")}
    end
  end

  test "a row with a trap that is known is redacted whole beside a copy of that trap" do
    event = %{
      "message" => @head <> "blue",
      "unmapped" =>
        Jason.encode!(%{
          "log_attributes" => %{
            "snmp" => %{"community" => "blue", "detail" => "blue", "varbinds" => []}
          },
          "rule_match" => %{"attribute_equals" => %{"snmp.community" => "blue"}}
        })
    }

    # The rule can have given the event another text.
    for name <- [@name, nil] do
      redacted =
        StoredTrapRedaction.redact_copies(event, ["unmapped"], [{:trap, "blue", name}])

      assert redacted == elem(StoredTrapRedaction.redact(event, ["unmapped"]), 0)
      refute inspect(redacted) =~ "blue"
    end
  end

  test "a trap without a text tells what the copies of its community are" do
    snmp = %{"community" => "blue team", "varbinds" => []}
    copy = %{"group_key" => "site=SITE01|snmp.community=blue team"}

    for row <- [
          %{"body" => nil, "attributes" => Jason.encode!(%{"snmp" => snmp})},
          %{
            "message" => nil,
            "unmapped" => Jason.encode!(%{"log_attributes" => %{"snmp" => snmp}})
          }
        ] do
      {redacted, trap_texts} = StoredTrapRedaction.redact(row, ["attributes", "unmapped"])
      assert Map.fetch!(redacted, if(is_map_key(row, "body"), do: "body", else: "message")) == nil
      refute inspect(redacted) =~ "blue"

      assert StoredTrapRedaction.redact_copies(copy, [], trap_texts) ==
               %{"group_key" => "site=SITE01|snmp.community=[REDACTED]"}
    end
  end

  test "redacts a trap whose attributes are one level deeper" do
    snmp = %{"community" => "blue", "detail" => "unit sent blue today", "varbinds" => []}

    row = %{
      "body" => "unit sent blue today",
      "attributes" => Jason.encode!(%{"attributes" => %{"snmp" => snmp}})
    }

    {redacted, trap_texts} = StoredTrapRedaction.redact(row, @log_json)
    assert redacted["body"] == "unit sent [REDACTED] today"
    refute redacted["attributes"] =~ "blue"

    copy = %{"title" => "Fired: unit sent blue today"}

    assert StoredTrapRedaction.redact_copies(copy, [], trap_texts) ==
             %{"title" => "Fired: unit sent [REDACTED] today"}
  end

  test "redacts a community that an alert rule took from snmp.detail" do
    row = %{
      "group_key" => "snmp.detail=example-community|site=SITE01",
      "metadata" =>
        Jason.encode!(%{"incident_group_values" => %{"snmp.detail" => "example-community"}})
    }

    refute StoredTrapRedaction.checked?(row, ["metadata"], nil)
    refute StoredTrapRedaction.checked?(Map.delete(row, "group_key"), ["metadata"], nil)

    # The body names no trap, because the trap had neither an OID nor an address.
    log = %{
      "body" => "example-community",
      "attributes" => Jason.encode!(%{"snmp" => snmp("example-community")})
    }

    assert {_log, trap_texts} = StoredTrapRedaction.redact(log, @log_json)
    redacted = StoredTrapRedaction.redact_copies(row, ["metadata"], trap_texts)

    assert redacted["group_key"] == "snmp.detail=[REDACTED]|site=SITE01"

    assert Jason.decode!(redacted["metadata"]) ==
             %{"incident_group_values" => %{"snmp.detail" => "[REDACTED]"}}

    assert StoredTrapRedaction.checked?(redacted, ["metadata"], nil)
  end

  test "keeps every digit of the numbers in a document that changes" do
    unmapped =
      ~s({"ratio":0.12345678901234567891,"count":12345678901234567890,"scale":1.50,) <>
        ~s("log_attributes":{"snmp":{"community":"example-community"}}})

    assert {%{"unmapped" => redacted}, []} =
             StoredTrapRedaction.redact(%{"unmapped" => unmapped}, ["unmapped"])

    refute redacted =~ "example-community"
    assert redacted =~ ~s("ratio":0.12345678901234567891)
    assert redacted =~ ~s("count":12345678901234567890)
    assert redacted =~ ~s("scale":1.50)
  end

  test "varbinds on one trap do not vouch for an unredacted copy in another field or row" do
    mixed_log = %{
      "body" => @head <> "synthetic notice",
      "attributes" =>
        Jason.encode!(%{
          "snmp" => snmp("[REDACTED]"),
          "note" => @head <> "blue"
        })
    }

    refute StoredTrapRedaction.checked?(mixed_log, @log_json, "snmp")

    mixed_event = %{
      "message" => @head <> "synthetic notice",
      "unmapped" =>
        Jason.encode!(%{
          "log_attributes" => %{"snmp" => snmp("[REDACTED]")},
          "note" => @head <> "blue"
        })
    }

    refute StoredTrapRedaction.checked?(mixed_event, ["unmapped"], "logs.snmp")

    stray_varbinds = %{
      "message" => "Rule fired: " <> @head <> "blue",
      "unmapped" => Jason.encode!(%{"varbinds" => []})
    }

    refute StoredTrapRedaction.checked?(stray_varbinds, ["unmapped"], nil)

    clean_event = %{
      "message" => @head <> "synthetic notice",
      "unmapped" =>
        Jason.encode!(%{
          "log_attributes" => %{"snmp" => snmp("[REDACTED]")},
          "note" => @head <> "[REDACTED]"
        })
    }

    assert StoredTrapRedaction.checked?(clean_event, ["unmapped"], "logs.snmp")
  end
end

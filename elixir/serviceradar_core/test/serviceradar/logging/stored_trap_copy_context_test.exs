defmodule ServiceRadar.Logging.StoredTrapCopyContextTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.StoredTrapRedaction
  alias ServiceRadar.Observability.SnmpCommunityScrub.Columns
  alias ServiceRadar.Observability.SnmpCommunityScrub.Target
  alias ServiceRadar.Observability.StatefulAlertEngine.IncidentGroup
  alias ServiceRadar.Observability.StatefulAlertEngine.Record
  alias ServiceRadar.Observability.StatefulAlertEngine.StateMachine

  @text "unit n next day"
  @masked "unit [REDACTED] next day"
  @attributes %{"snmp" => %{"community" => "n", "varbinds" => []}}

  test "a decoded trap summary identifies its copied alert title before the community is erased" do
    text = "unit 7 sent example-value today"
    masked = "unit 7 sent [REDACTED] today"

    for field <- ["message", "body"] do
      summary = %{field => text, "snmp" => %{"community" => "example-value", "varbinds" => []}}
      clean = %{field => masked, "snmp" => %{"community" => "[REDACTED]", "varbinds" => []}}
      alert = %{"title" => text, "metadata" => %{"event_summary" => summary}}
      expected = %{"title" => masked, "metadata" => %{"event_summary" => clean}}
      row = %{alert | "metadata" => Jason.encode!(alert["metadata"])}

      assert {stored, copies} = StoredTrapRedaction.redact(row, ["metadata"])
      refute stored == row
      assert %{stored | "metadata" => Jason.decode!(stored["metadata"])} == expected
      assert StoredTrapRedaction.checked?(stored, ["metadata"], nil)
      assert SecretRedaction.redact_snmp_trap(alert) == expected

      assert_inputs(
        %{"title" => text, "args" => [text]},
        %{"title" => masked, "args" => [text]},
        copies
      )
    end
  end

  test "a trap's own attributes identify nested message text through arbitrary containers" do
    for leaf <- ["body", "message"] do
      wrap = fn text ->
        %{"details" => [%{"inner" => [%{leaf => text}], "count" => 2}, nil], "label" => @text}
      end

      body = Jason.encode!(wrap.(@text))
      masked = Jason.encode!(wrap.(@masked))
      row = %{"attributes" => Jason.encode!(@attributes), "body" => body}

      assert SecretRedaction.redact_snmp_trap(row)["body"] == masked

      assert {%{"body" => ^masked}, [_ | _] = copies} =
               StoredTrapRedaction.redact(row, ["attributes"])

      assert {%{"body" => ^masked}, _} = StoredTrapRedaction.redact_traps(row, ["attributes"])
      assert StoredTrapRedaction.redact_copies(%{"title" => body}, [], copies)["title"] == masked

      # A notification can copy only the message into another document.
      nested = fn text -> Jason.encode!(%{"fields" => [%{"description" => text, "id" => 9}]}) end
      notification = %{"body" => nested.(@text)}

      assert StoredTrapRedaction.redact_copies(notification, [], copies)["body"] ==
               nested.(@masked)

      # The same structure in operator input has no trap attributes.
      inputs = %{"extra_vars" => wrap.(@text), "args" => body, "note" => @text}
      assert_inputs(inputs, %{inputs | "note" => @masked}, copies)
    end
  end

  test "action copies respect the same field in decoded and serialized objects and arrays" do
    for body <- [@text, Jason.encode!([@text]), Jason.encode!(%{"message" => [@text]})] do
      copies = copies(body)

      fields = fn text ->
        %{
          "args" => [@text, %{"message" => @text}],
          "command" => @text,
          "bgp" => %{"community" => @text, "body" => @text},
          "extra_vars" => %{
            "operator" => [[@text], nil],
            "note" => @text,
            "reason" => @text,
            "message" => @text,
            "body" => [@text],
            "title" => @text,
            "description" => [[@text]],
            "group_summary" => [@text],
            "event" => %{"message" => [@text]},
            "items" => [%{"body" => [@text]}],
            "metadata" => %{"dedupe_key" => @text},
            "payload" => Jason.encode!(%{"message" => [@text], "title" => @text})
          },
          "configuration" => %{"snmp" => %{"community" => @text}, "description" => @text},
          "event" => %{"message" => [text]},
          "items" => [%{"body" => [[text], false], "args" => [@text, %{"title" => @text}]}],
          "title" => text,
          "description" => [text],
          "group_summary" => [[text]]
        }
      end

      before = fields.(@text)
      expected = fields.(@masked)
      assert_inputs(before, expected, copies)

      assert_inputs(
        %{"note" => "Seen: " <> @text, "reason" => @text},
        %{"note" => "Seen: " <> @masked, "reason" => @masked},
        copies
      )

      assert_inputs(
        %{"note" => Jason.encode!(before)},
        %{"note" => Jason.encode!(expected)},
        copies
      )
    end
  end

  test "operator-owned fields keep embedded JSON while rendered fields mask nested copies" do
    wrap = fn text ->
      %{
        "args" => Jason.encode!([@text, %{"message" => [@text]}]),
        "outside" => @text <> ~s( {"args":"#{@text}", "message":"#{@text}"}),
        "encoded" => Jason.encode!([@text, %{"message" => [@text]}]),
        "configuration" => %{"command" => @text, "value" => @text, "title" => @text},
        "note" => ~s({"args":"#{@text}", "message":"#{text}"})
      }
    end

    assert_inputs(wrap.(@text), wrap.(@masked), copies(Jason.encode!([@text])))
  end

  test "a trap and its copies beside operator inputs in the same action" do
    inputs = %{
      "args" => [@text, %{"message" => @text}],
      "extra_vars" => %{
        "message" => @text,
        "body" => [@text],
        "title" => @text,
        "description" => @text,
        "group_summary" => [@text],
        "payload" => Jason.encode!(%{"message" => @text})
      },
      "log" => %{"body" => [@text], "attributes" => @attributes},
      "note" => @text
    }

    target = target("northbound_action_invocations")
    row = %{"input_values" => Jason.encode!(inputs)}
    assert {clean, [_ | _] = copies, true} = Columns.redact(target, row, [])
    assert {final, true} = Columns.redact_copies(target, clean, copies, [])
    attrs = put_in(@attributes, ["snmp", "community"], "[REDACTED]")

    assert Jason.decode!(final["input_values"]) == %{
             "args" => inputs["args"],
             "extra_vars" => inputs["extra_vars"],
             "log" => %{"body" => [@masked], "attributes" => attrs},
             "note" => @masked
           }
  end

  test "handlers and versions mask the generated key and leave matching configuration intact" do
    copies = copies(Jason.encode!([@text]))

    metadata = fn text ->
      %{
        "last_dedupe_key" => text,
        "command" => @text,
        "description" => @text,
        "message" => @text,
        "bgp" => %{"community" => @text}
      }
    end

    assert_copies(
      target("northbound_action_event_handlers"),
      "metadata",
      metadata.(@text),
      metadata.(@masked),
      copies
    )

    for column <- ["changes", "version_action_inputs"] do
      version = fn text ->
        %{
          "metadata" => metadata.(text),
          "description" => @text,
          "input_template" => %{"title" => @text, "extra_vars" => %{"message" => @text}},
          "args" => [[@text]]
        }
      end

      assert_copies(
        target("northbound_action_event_handler_versions"),
        column,
        version.(@text),
        version.(@masked),
        copies
      )
    end
  end

  test "short custom messages apply the whole-value rule to decoded and serialized rendered leaves" do
    attrs = %{"snmp" => %{"community" => "link", "varbinds" => []}}
    log = %{"body" => "link down", "attributes" => Jason.encode!(attrs)}
    assert {_, [_ | _] = copies} = StoredTrapRedaction.redact(log, ["attributes"])

    serialized = fn leaf ->
      ~s({"message":["#{leaf}","reset link down now"],"args":["link down"],"title":["#{String.replace(leaf, " ", ~S(\u0020))}","reset link\\u0020down now"]})
    end

    nested = fn leaf ->
      Jason.encode!(%{
        "message" =>
          Jason.encode!(%{
            "message" => [leaf, "reset link down now"],
            "args" => ["link down"],
            "extra_vars" => %{"message" => ["link down"]}
          }),
        "args" => ["link down"],
        "extra_vars" => %{"title" => "link down"}
      })
    end

    extra_vars = %{
      "note" => "link down",
      "args" => ["link down"],
      "message" => "link down",
      "body" => ["link down"],
      "title" => "link down",
      "description" => [["link down"]],
      "group_summary" => "link down",
      "nested" => %{"message" => "link down"},
      "payload" => serialized.("link down")
    }

    inputs = fn leaf ->
      %{
        "note" => serialized.(leaf),
        "reason" => "reset link down now",
        "args" => serialized.("link down"),
        "description" => Jason.encode!([leaf, "reset link down now"]),
        "title" => "reset link down now " <> serialized.(leaf),
        "group_summary" => nested.(leaf),
        "event" => %{"message" => [leaf, "reset link down now"]},
        "extra_vars" => extra_vars
      }
    end

    assert_inputs(inputs.("link down"), inputs.("[REDACTED] down"), copies)

    quoted_log = %{"body" => ~s(link "down"), "attributes" => Jason.encode!(attrs)}
    assert {_, [_ | _] = quoted_copies} = StoredTrapRedaction.redact(quoted_log, ["attributes"])

    ansible_extra_vars = %{
      "message" => ~s(link "down"),
      "body" => ~s(link "down"),
      "title" => ~s(link "down"),
      "description" => [~s(link "down")],
      "group_summary" => [[~s(link "down")]],
      "nested" => %{"message" => ~s(link "down")},
      "payload" => Jason.encode!(%{"message" => ~s(link "down")})
    }

    assert_inputs(
      %{"extra_vars" => ansible_extra_vars},
      %{"extra_vars" => ansible_extra_vars},
      quoted_copies
    )

    pair_log = %{"body" => "link password=example-pass", "attributes" => Jason.encode!(attrs)}
    assert {_, [_ | _] = pair_copies} = StoredTrapRedaction.redact(pair_log, ["attributes"])

    pair_note = fn leaf ->
      Jason.encode!(%{
        "message" => [leaf, "reset link password=[REDACTED] now"],
        "args" => ["link password=[REDACTED]"]
      })
    end

    assert_inputs(
      %{"note" => pair_note.("link password=[REDACTED]")},
      %{"note" => pair_note.("[REDACTED] password=[REDACTED]")},
      pair_copies
    )
  end

  test "rule-state snapshots with masked group fields fail verification until evaluator identity matches" do
    target = target("stateful_alert_rule_states")

    row = fn key, values, diag ->
      %{
        "group_key" => key,
        "group_values" => if(is_binary(values), do: values, else: Jason.encode!(values)),
        "diagnostics" => if(is_binary(diag), do: diag, else: Jason.encode!(diag))
      }
    end

    masked = %{"masked_group_fields" => %{"note" => @masked}}

    refute Columns.checked?(
             target,
             row.("note=#{@text}|site=lab", %{"note" => @text, "site" => "lab"}, masked),
             nil,
             []
           )

    refute Columns.checked?(
             target,
             row.("note=#{@text}|site=lab", %{"note" => @masked, "site" => "lab"}, masked),
             nil,
             []
           )

    refute Columns.checked?(
             target,
             row.("note=#{@masked}|site=lab", %{"site" => "lab"}, masked),
             nil,
             []
           )

    refute Columns.checked?(target, row.("note=#{@masked}|site=lab", "{", masked), nil, [])

    refute Columns.checked?(
             target,
             row.("note=#{@masked}|site=lab", %{"note" => @masked}, ~s({"masked_group_fields":)),
             nil,
             []
           )

    refute Columns.checked?(
             target,
             row.("note=#{@masked}|site=lab", %{"note" => @masked}, %{
               "masked_group_fields" => "bad"
             }),
             nil,
             []
           )

    assert Columns.checked?(
             target,
             row.("note=#{@masked}|site=lab", %{"note" => @masked, "site" => "lab"}, masked),
             nil,
             []
           )

    assert Columns.checked?(
             target,
             row.("note=#{@text}|site=lab", %{"note" => @text, "site" => "lab"}, %{
               "masked_group_fields" => %{}
             }),
             nil,
             []
           )

    pipe_masked = "unit|7 [REDACTED]"
    pipe_diag = %{"masked_group_fields" => %{"note" => pipe_masked}}

    assert Columns.checked?(
             target,
             row.(
               "note=#{pipe_masked}|site=lab",
               %{"note" => pipe_masked, "site" => "lab"},
               pipe_diag
             ),
             nil,
             []
           )

    refute Columns.checked?(
             target,
             row.(
               "note=#{pipe_masked} extra|site=lab",
               %{"note" => pipe_masked, "site" => "lab"},
               pipe_diag
             ),
             nil,
             []
           )
  end

  test "a later log masks complete copies in the body and template fields, never a word alone" do
    original = %{"note" => @text, "snmp.community" => "n"}
    masked = %{"note" => @masked, "snmp.community" => "[REDACTED]"}

    snapshot = %{
      group_key: "note=#{@text}|snmp.community=n",
      group_values: original,
      diagnostics: %{"masked_group_fields" => masked}
    }

    rule = %{group_by: ["note", "snmp.community"]}

    log = %{
      body: "#{@text} / #{@text}.",
      attributes: %{"summary" => "n: #{@text}, unit n next days"},
      unmapped: %{"log_attributes" => %{"snmp" => %{"detail" => "Received: #{@text}, n"}}}
    }

    assert {^snapshot, copy, output} = IncidentGroup.remember(snapshot, snapshot, rule, log)
    assert copy.group_values == masked
    assert output.body == "#{@masked} / #{@masked}."
    assert output.attributes["summary"] == "n: #{@masked}, unit n next days"
    assert Record.render_template("{snmp.detail}", output) == "Received: #{@masked}, n"
  end

  test "combining partial group masks retains surrounding words across later matches" do
    raw = "route public to private today"
    combined = "route [REDACTED] to [REDACTED] today"
    rule = %{group_by: ["note"]}
    base = %{group_key: "note=#{raw}", group_values: %{"note" => raw}, diagnostics: %{}}

    first = %{base | group_values: %{"note" => "route [REDACTED] to private today"}}
    second = %{base | group_values: %{"note" => "route public to [REDACTED] today"}}
    third = %{message: "Received: #{raw}", unmapped: %{"snmp" => %{"detail" => "Seen: #{raw}"}}}

    {snap1, _, _} = IncidentGroup.remember(base, first, rule, %{message: raw})
    {snap2, copy2, _} = IncidentGroup.remember(snap1, second, rule, %{message: raw})
    {^snap2, copy3, output} = IncidentGroup.remember(snap2, snap2, rule, third)

    assert snap2.diagnostics["masked_group_fields"] == %{"note" => combined}
    assert copy2.group_values == %{"note" => combined}
    assert copy3.group_values == %{"note" => combined}
    assert output.message == "Received: #{combined}"
    assert Record.render_template("{snmp.detail}", output) == "Seen: #{combined}"
  end

  test "below-threshold serialized trap retains masked group fields on the rule snapshot" do
    table = :ets.new(:serialized_group_test, [:set, :public])

    try do
      rule = %{
        id: "rule-1",
        signal: :event,
        threshold: 2,
        window_seconds: 300,
        bucket_seconds: 60,
        cooldown_seconds: 3_600,
        renotify_seconds: 60,
        group_by: ["note", "site"],
        match: %{"attribute_equals" => %{"kind" => "trap"}}
      }

      serialized =
        Jason.encode!(%{
          "event" => "trap",
          "snmp" => %{"community" => "n", "varbinds" => []},
          "message" => @text
        })

      event = %{
        id: "evt-1",
        time: ~U[2026-01-01 00:00:00Z],
        message: serialized,
        unmapped: %{"log_attributes" => %{"kind" => "trap", "site" => "lab"}, "note" => @text}
      }

      assert :ok = StateMachine.process_event_rules(event, [rule], %{table: table})
      assert [{_, snapshot}] = :ets.tab2list(table)
      assert is_nil(snapshot.alert_id)
      assert snapshot.group_key == "note=#{@text}|site=lab"
      assert snapshot.diagnostics["masked_group_fields"] == %{"note" => @masked}
    after
      :ets.delete(table)
    end
  end

  defp copies(body) do
    log = %{"body" => body, "attributes" => Jason.encode!(@attributes)}
    assert {_, [_ | _] = copies} = StoredTrapRedaction.redact(log, ["attributes"])
    copies
  end

  defp target(table), do: Enum.find(Target.all(false), &(&1.table == table))

  defp assert_inputs(before, expected, copies) do
    assert_copies(
      target("northbound_action_invocations"),
      "input_values",
      before,
      expected,
      copies
    )
  end

  defp assert_copies(target, column, before, expected, copies) do
    row = %{column => Jason.encode!(before)}
    assert {clean, true} = Columns.redact_copies(target, row, copies, [])
    assert Jason.decode!(clean[column]) == expected
    assert {^clean, true} = Columns.redact_copies(target, clean, copies, [])
  end
end

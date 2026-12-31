defmodule ServiceRadar.Logging.StoredTrapCopyContextTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.StoredTrapRedaction
  alias ServiceRadar.Observability.SnmpCommunityScrub.Columns
  alias ServiceRadar.Observability.SnmpCommunityScrub.Target

  @text "unit n next day"
  @masked "unit [REDACTED] next day"
  @attributes %{"snmp" => %{"community" => "n", "varbinds" => []}}

  test "action copies respect the same field in decoded and serialized objects and arrays" do
    for body <- [@text, Jason.encode!([@text]), Jason.encode!(%{"message" => [@text]})] do
      copies = copies(body)

      fields = fn text ->
        %{
          "args" => [@text],
          "command" => @text,
          "bgp" => %{"community" => @text},
          "extra_vars" => %{"operator" => [[@text], nil], "note" => @text, "reason" => @text},
          "configuration" => %{"snmp" => %{"community" => @text}},
          "event" => %{"message" => [text]},
          "items" => [%{"body" => [[text], false], "args" => [@text]}],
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

  test "operator text may surround a rendered field without becoming a copy itself" do
    wrap = fn text ->
      %{
        "args" => Jason.encode!([@text]),
        "outside" => @text <> ~s( {"args":"#{@text}", "message":"#{text}"}),
        "encoded" => Jason.encode!([@text, %{"message" => [text]}]),
        "configuration" => %{"command" => @text, "value" => @text}
      }
    end

    assert_inputs(wrap.(@text), wrap.(@masked), copies(Jason.encode!([@text])))
  end

  test "a trap and its copies beside operator inputs in the same action" do
    inputs = %{
      "args" => [@text],
      "log" => %{"body" => [@text], "attributes" => @attributes},
      "note" => @text
    }

    target = target("northbound_action_invocations")
    row = %{"input_values" => Jason.encode!(inputs)}
    assert {clean, [_ | _] = copies, true} = Columns.redact(target, row, [])
    assert {final, true} = Columns.redact_copies(target, clean, copies, [])
    attrs = put_in(@attributes, ["snmp", "community"], "[REDACTED]")

    assert Jason.decode!(final["input_values"]) == %{
             "args" => [@text],
             "log" => %{"body" => [@masked], "attributes" => attrs},
             "note" => @masked
           }
  end

  test "handlers and versions mask the generated key and leave matching configuration intact" do
    copies = copies(Jason.encode!([@text]))

    metadata = fn text ->
      %{"last_dedupe_key" => text, "command" => @text, "bgp" => %{"community" => @text}}
    end

    assert_copies(
      target("northbound_action_event_handlers"),
      "metadata",
      metadata.(@text),
      metadata.(@masked),
      copies
    )

    for column <- ["changes", "version_action_inputs"] do
      version = fn text -> %{"metadata" => metadata.(text), "args" => [[@text]]} end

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
          Jason.encode!(%{"message" => [leaf, "reset link down now"], "args" => ["link down"]}),
        "args" => ["link down"]
      })
    end

    inputs = fn leaf ->
      %{
        "note" => serialized.(leaf),
        "reason" => "reset link down now",
        "args" => serialized.(leaf),
        "description" => Jason.encode!([leaf, "reset link down now"]),
        "title" => "reset link down now " <> serialized.(leaf),
        "group_summary" => nested.(leaf),
        "event" => %{"message" => [leaf, "reset link down now"]},
        "extra_vars" => %{"note" => "link down", "args" => ["link down"]}
      }
    end

    assert_inputs(inputs.("link down"), inputs.("[REDACTED] down"), copies)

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

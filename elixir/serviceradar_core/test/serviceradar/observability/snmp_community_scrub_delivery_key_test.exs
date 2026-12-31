defmodule ServiceRadar.Observability.SnmpCommunityScrub.DeliveryKeyTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Notifications.Dedupe
  alias ServiceRadar.Observability.SnmpCommunityScrub.Columns
  alias ServiceRadar.Observability.SnmpCommunityScrub.Target

  # Every value below is invented.
  @head "SNMP trap 1.3.6.1.4.1.99999.0.1 from 192.0.2.10: "
  @templates [
    "{{ alert.group_key | lower }}",
    "{{ alert.group_key | url_encode | lower }}",
    "site-{{ alert.title | upper | truncate: 53 }}-{{ alert.severity }}",
    "{{ alert.title | truncate: 51 }}|{{ alert.metadata.site }}",
    "{{ alert.message }}/{{ alert.group_key | json }}-backup",
    "{{ alert.group_key | truncate: 24 }}-backup|site=SITE01"
  ]

  defp alert(community, id) do
    %{
      id: id,
      title: @head <> community,
      severity: :warning,
      metadata: %{
        "site" => "site01",
        "weight" => 0.00005,
        "incident_rule_id" => "rule-1",
        "incident_group_key" => "snmp.community=#{community}|site=site01"
      }
    }
  end

  # A snapshot also has names that an alert does not have.
  defp snapshot(alert),
    do: Map.merge(alert, %{message: alert.title, group_key: alert.metadata["incident_group_key"]})

  defp key(alert, template) do
    {:ok, key} = Dedupe.dedupe_key(alert, %{dedupe_key_template: template})
    key
  end

  defp target do
    %Target{
      name: "stand-in.deliveries",
      store: nil,
      table: "deliveries",
      columns: [{"alert_snapshot", :jsonb}, {"dedupe_key", :text}],
      copies?: true
    }
  end

  defp redact(key, snapshot, community, templates \\ [nil | @templates]) do
    row = %{"dedupe_key" => key, "alert_snapshot" => Jason.encode!(snapshot)}

    # The delivery is read before the trap, and again when the trap is known.
    {row, _trap_texts, true} = Columns.redact(target(), row, templates)
    trap = {:trap, community, "SNMP trap 1.3.6.1.4.1.99999.0.1"}
    {redacted, true} = Columns.redact_copies(target(), row, [trap], templates)

    # The next pass checks the row again.
    assert {^redacted, _trap_texts, true} = Columns.redact(target(), redacted, templates)
    redacted
  end

  defp scoped_alert(community, id) do
    alert = alert(community, id)

    put_in(
      alert,
      [:metadata, "incident_group_key"],
      "alert=#{id}|" <> alert.metadata["incident_group_key"]
    )
  end

  test "a repeated notification gets the key of the redacted delivery" do
    for community <- ["blue", "blue team"], template <- [nil | @templates] do
      stored = alert(community, "1")
      redacted = redact(key(stored, template), snapshot(stored), community)

      assert redacted["dedupe_key"] == key(scoped_alert("[REDACTED]", "1"), template)
      refute redacted["alert_snapshot"] =~ "blue"
    end
  end

  test "a key that was too long gets the digest of the redacted one" do
    long = &put_in(alert(&1, "1"), [:metadata, "incident_group_key"], long_group_key(&1))

    long_scoped =
      &put_in(alert(&1, "1"), [:metadata, "incident_group_key"], "alert=1|" <> long_group_key(&1))

    # A fraction has to look as it did in the key.
    for template <- [nil, "{{ alert.metadata.weight }}|{{ alert.group_key }}"] do
      stored = key(long.("blue"), template)
      assert stored =~ ~r/#[0-9a-f]{16}\z/

      assert redact(stored, snapshot(long.("blue")), "blue", [template])["dedupe_key"] ==
               key(long_scoped.("[REDACTED]"), template)
    end
  end

  defp long_group_key(community),
    do: "snmp.community=#{community}|site=#{String.duplicate("s", 600)}"

  test "the alert that made the key can be one of a grouped notification" do
    [first, second] = for id <- ["1", "2"], do: alert("blue", id)
    template = Enum.at(@templates, 2)

    grouped =
      first
      |> snapshot()
      |> Map.merge(%{
        title: first.title <> " (+1 grouped)",
        grouped_alerts: [snapshot(first), snapshot(second)]
      })

    assert redact(key(first, template), grouped, "blue")["dedupe_key"] ==
             key(scoped_alert("[REDACTED]", "1"), template)
  end

  test "two active alerts grouped only by snmp.community keep distinct incident and delivery keys" do
    alert_target = %Target{
      name: "stand-in.alerts",
      store: nil,
      table: "alerts",
      columns: [{"title", :text}, {"metadata", :jsonb}],
      copies?: true
    }

    for template <- [nil, "{{ alert.group_key | lower }}"] do
      first = %{
        id: "alert-1",
        title: "notice",
        metadata: %{
          "incident_rule_id" => "rule-1",
          "incident_group_key" => "snmp.community=alpha"
        }
      }

      second = %{
        id: "alert-2",
        title: "notice",
        metadata: %{
          "incident_rule_id" => "rule-1",
          "incident_group_key" => "snmp.community=beta"
        }
      }

      {first_alert, _, true} =
        Columns.redact(
          alert_target,
          %{"title" => first.title, "metadata" => Jason.encode!(first.metadata)},
          [template],
          first.id
        )

      {second_alert, _, true} =
        Columns.redact(
          alert_target,
          %{"title" => second.title, "metadata" => Jason.encode!(second.metadata)},
          [template],
          second.id
        )

      first_delivery = redact(key(first, template), snapshot(first), "alpha", [template])
      second_delivery = redact(key(second, template), snapshot(second), "beta", [template])

      assert first_delivery["dedupe_key"] != second_delivery["dedupe_key"]

      assert first_delivery["dedupe_key"] ==
               key(%{id: first.id, metadata: Jason.decode!(first_alert["metadata"])}, template)

      assert second_delivery["dedupe_key"] ==
               key(%{id: second.id, metadata: Jason.decode!(second_alert["metadata"])}, template)
    end
  end

  test "a snapshot shows a serialized trap as little as the alert does" do
    text = fn community ->
      Jason.encode!(%{"varbinds" => [%{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => community}]})
    end

    [stored, clean] =
      for name <- ["blue", "[REDACTED]"], do: %{alert("x", "1") | title: text.(name)}

    template = "site01:{{ alert.title }}"
    grouped = Map.put(snapshot(stored), :grouped_alerts, [snapshot(stored)])

    redacted = redact(key(stored, template), grouped, "other", [template])
    refute redacted["alert_snapshot"] =~ "blue"
    assert redacted["dedupe_key"] == key(clean, template)
  end

  test "a key of an unknown template is redacted as a text" do
    stored = alert("blue", "1")
    key = "unknown:" <> String.upcase(stored.title)

    assert redact(key, snapshot(stored), "blue")["dedupe_key"] ==
             "unknown:" <> String.upcase(@head) <> "[REDACTED]"

    # The alert says nothing about the community.
    alert = %{"title" => "link down", "metadata" => %{"site" => "site01"}}
    assert redact("other:link", alert, "blue")["dedupe_key"] == "other:link"
  end
end

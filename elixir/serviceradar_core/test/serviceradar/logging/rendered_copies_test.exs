defmodule ServiceRadar.Logging.RenderedCopiesTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.RenderedCopies
  alias ServiceRadar.Logging.StoredTrapRedaction
  alias ServiceRadar.Notifications.Dedupe

  # Every value below is invented.

  @name "SNMP trap 1.3.6.1.4.1.99999.0.1"
  @head @name <> " from 192.0.2.10: "

  test "a deduplication key stays the key of its alert in every form a template gives it" do
    render = fn template, group_key, title ->
      alert = %{
        title: title,
        metadata: %{"incident_rule_id" => "rule-1", "incident_group_key" => group_key}
      }

      {:ok, key} = Dedupe.dedupe_key(alert, %{dedupe_key_template: template})
      key
    end

    snapshot = fn group_key, title ->
      Jason.encode!(%{"metadata" => %{"incident_group_key" => group_key}, "title" => title})
    end

    for community <- ["blue", "blue team"],
        field <- ["group_key", "title"],
        filter <- [
          "",
          " | upper",
          " | lower",
          " | url_encode",
          " | json",
          " | lower | url_encode",
          " | url_encode | lower"
        ],
        {before, behind} <- [{"", ""}, {"", "-backup"}, {"site01.", "_1"}] do
      template = before <> "{{ alert.#{field}#{filter} }}" <> behind
      group_key = &"site=SITE01|snmp.community=#{&1}"
      title = &(@head <> &1)

      row = %{
        "dedupe_key" => render.(template, group_key.(community), title.(community)),
        "alert_snapshot" => snapshot.(group_key.(community), title.(community))
      }

      # The delivery is read before the trap, and again when the trap is known.
      {own_page, _trap_texts} = StoredTrapRedaction.redact(row, ["alert_snapshot"])
      trap_texts = [{:trap, community, @name}]
      redacted = StoredTrapRedaction.redact_copies(own_page, ["alert_snapshot"], trap_texts)

      assert redacted["alert_snapshot"] ==
               snapshot.(group_key.("[REDACTED]"), title.("[REDACTED]"))

      assert redacted["dedupe_key"] ==
               render.(template, group_key.("[REDACTED]"), title.("[REDACTED]"))

      if {before, behind} == {"", ""},
        do: assert(StoredTrapRedaction.checked?(redacted, ["alert_snapshot"], nil, ["site"]))
    end

    # A cut field shows only the beginning of the community, or a part of what follows it.
    for filter <- ["truncate: 34", "truncate: 34 | url_encode", "truncate: 60 | upper"],
        community = "blue-example-team" do
      group_key = &"site=SITE01|snmp.community=#{&1}|rack=#{String.duplicate("r", 60)}"

      row = %{
        "dedupe_key" =>
          render.("{{ alert.group_key | #{filter} }}", group_key.(community), "Link"),
        "alert_snapshot" => snapshot.(group_key.(community), "Link")
      }

      {redacted, _trap_texts} = StoredTrapRedaction.redact(row, ["alert_snapshot"])
      refute String.downcase(redacted["dedupe_key"]) =~ ~r/blu|exam|team/
      assert redacted["dedupe_key"] =~ "REDACTED"
    end

    # A template can show a field whole and cut.
    template = "{{ alert.title | upper }}:{{ alert.title | upper | truncate: 60 }}"
    title = @head <> "blue-example-team"

    row = %{
      "dedupe_key" => render.(template, "site=SITE01", title),
      "alert_snapshot" => snapshot.("site=SITE01", title)
    }

    trap = {:trap, "blue-example-team", @name}
    redacted = StoredTrapRedaction.redact_copies(row, ["alert_snapshot"], [trap])

    refute redacted["dedupe_key"] =~ ~r/BLU|EXAM|TEAM/
    assert length(String.split(redacted["dedupe_key"], "[REDACTED]")) == 3

    # The template can put a cut field behind any words.
    for {title, clean} <- [
          {"unit blue-example failed", "unit [REDACTED] failed"},
          {"blue-example of unit 7 failed", "[REDACTED] of unit 7 failed"},
          {"u... blue-example failed", "u... [REDACTED] failed"}
        ],
        {template, cut} <- [
          {"{{ alert.title | upper | truncate: 13 }}", "..."},
          {"site-{{ alert.title | upper | truncate: 13 }}", "..."},
          {"site_{{ alert.title | upper | truncate: 13 }}", "..."},
          {String.duplicate("k", 485) <> "/{{ alert.title | upper }}#{@head}", "#"}
        ] do
      row = %{
        "dedupe_key" => render.(template, "site=SITE01", title),
        "alert_snapshot" => snapshot.("site=SITE01", title)
      }

      redact = &RenderedCopies.redact(&1, %{"title" => title}, %{"title" => clean})
      assert row["dedupe_key"] =~ "BLU"
      key = redact.(row["dedupe_key"])
      refute key =~ "BL"
      assert key =~ "[REDACTED]" <> cut
      # Words that only begin as the field does are other words when nothing was cut.
      for other <- ["unit b", "unit backup", "blue-exam"], do: assert(redact.(other) == other)
    end
  end
end

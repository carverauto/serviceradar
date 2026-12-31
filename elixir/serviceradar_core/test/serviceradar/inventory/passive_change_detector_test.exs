defmodule ServiceRadar.Inventory.PassiveChangeDetectorTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DevicePassiveBaseline
  alias ServiceRadar.Inventory.PassiveChangeDetector

  @t0 ~U[2026-12-31 08:00:00Z]
  @ja4_a "t13d0000h2_000000000001_000000000002"
  @ja4_b "t13d0000h2_000000000003_000000000004"
  @hassh_a "0123456789abcdef0123456789abcdef"
  @hassh_b "fedcba9876543210fedcba9876543210"

  defp synthetic_device(overrides \\ %{}) do
    base = %{
      uid: "sr:synth-dev-01",
      partition: "lab-a",
      ip: "198.51.100.10",
      hostname: "synth-host-01",
      tags: %{},
      os: %{},
      metadata: %{
        "dpi" => %{
          "tls" => %{
            "count" => 4,
            "confidence" => 0.92,
            "source" => "agent-pve-01",
            "interface" => "vmbr0",
            "uri" => "/internal/secret?token=abc"
          },
          "dns" => %{
            "count" => 2,
            "confidence" => 0.95,
            "source" => "agent-pve-01",
            "interface" => "vmbr0",
            "dns_query" => "private.internal.example"
          }
        },
        "passive_fingerprint" => %{
          "tls" => %{
            "ja4" => @ja4_a,
            "source" => "agent-pve-01",
            "interface" => "vmbr0"
          },
          "ssh" => %{
            "hassh" => @hassh_a,
            "source" => "agent-pve-01",
            "interface" => "vmbr0"
          },
          "os" => %{
            "family" => "Linux",
            "name" => "Linux 6.x"
          },
          "recog" => %{
            "ssh" => %{
              "product" => "OpenSSH",
              "version" => "9.6",
              "os_family" => "Linux"
            }
          }
        },
        "payload" => "secret-raw-bytes"
      },
      last_seen_time: @t0
    }

    Map.merge(base, overrides)
  end

  defp baseline_from_attrs(attrs) do
    struct(DevicePassiveBaseline, attrs)
  end

  @tag :visibility
  test "first observation seeds baseline silently with warmup window and zero events" do
    record = synthetic_device()

    assert {:seed, attrs, []} =
             PassiveChangeDetector.evaluate(nil, record,
               now: @t0,
               warmup_seconds: 900,
               rule_pack_version: "2026.12.1"
             )

    assert attrs.partition_id == "lab-a"
    assert attrs.device_uid == "sr:synth-dev-01"
    assert attrs.observed_protocols == ["dns", "tls"]
    assert attrs.last_ja4 == @ja4_a
    assert attrs.last_hassh == @hassh_a
    assert attrs.last_passive_os_family == "Linux"
    assert attrs.last_passive_os_name == "Linux 6.x"
    assert attrs.seeded_at == @t0
    assert attrs.warmup_until == DateTime.shift(@t0, minute: 15)
    assert attrs.cooldowns == %{}
    assert attrs.last_seen_at == @t0
  end

  @tag :visibility
  test "observations without passive visibility signals return :noop" do
    record = %{
      uid: "sr:synth-dev-02",
      partition: "lab-a",
      ip: "198.51.100.20",
      metadata: %{"sys_descr" => "synthetic switch"}
    }

    assert :noop == PassiveChangeDetector.evaluate(nil, record, now: @t0)
  end

  @tag :visibility
  test "warmup window merges new protocols and fingerprints silently without alerting" do
    {:seed, seed_attrs, []} =
      PassiveChangeDetector.evaluate(nil, synthetic_device(), now: @t0, warmup_seconds: 900)

    baseline = baseline_from_attrs(seed_attrs)
    during_warmup = DateTime.shift(@t0, second: 899)

    updated =
      synthetic_device(%{
        metadata: %{
          "dpi" => %{
            "tls" => %{"count" => 5, "source" => "agent-pve-01", "interface" => "vmbr0"},
            "modbus_tcp" => %{"count" => 1, "source" => "agent-pve-01", "interface" => "vmbr0"}
          },
          "passive_fingerprint" => %{
            "tls" => %{"ja4" => @ja4_b},
            "ssh" => %{"hassh" => @hassh_b},
            "os" => %{"family" => "FreeBSD", "name" => "FreeBSD 14"}
          }
        }
      })

    assert {:update, next_attrs, []} =
             PassiveChangeDetector.evaluate(baseline, updated,
               now: during_warmup,
               warmup_seconds: 900
             )

    assert next_attrs.observed_protocols == ["dns", "modbus_tcp", "tls"]
    assert next_attrs.last_ja4 == @ja4_b
    assert next_attrs.last_hassh == @hassh_b
    assert next_attrs.last_passive_os_family == "FreeBSD"
    assert next_attrs.last_passive_os_name == "FreeBSD 14"
    assert next_attrs.cooldowns == %{}
  end

  @tag :visibility
  test "post-warmup emits OCSF new_protocol and fingerprint_changed events with privacy redaction" do
    {:seed, seed_attrs, []} =
      PassiveChangeDetector.evaluate(nil, synthetic_device(), now: @t0, warmup_seconds: 900)

    baseline = baseline_from_attrs(seed_attrs)
    after_warmup = DateTime.shift(@t0, minute: 15)

    drifted =
      synthetic_device(%{
        metadata: %{
          "dpi" => %{
            "ssh" => %{
              "count" => 3,
              "source" => "agent-pve-01",
              "interface" => "vmbr0",
              "uri" => "/should-never-leak"
            },
            "dns" => %{
              "count" => 2,
              "source" => "agent-pve-01",
              "interface" => "vmbr0",
              "dns_query" => "secret.example.invalid"
            }
          },
          "passive_fingerprint" => %{
            "tls" => %{"ja4" => @ja4_b},
            "ssh" => %{"hassh" => @hassh_b},
            "os" => %{"family" => "Windows", "name" => "Windows Server 2022"},
            "recog" => %{
              "ssh" => %{
                "product" => "OpenSSH",
                "version" => "9.8",
                "os_family" => "Windows",
                "payload" => "raw-banner-bytes"
              }
            }
          },
          "payload" => "raw-packet-bytes"
        }
      })

    assert {:update, next_attrs, events} =
             PassiveChangeDetector.evaluate(baseline, drifted,
               now: after_warmup,
               warmup_seconds: 900,
               cooldown_seconds: 21_600,
               rule_pack_version: "2026.12.1"
             )

    assert "ssh" in next_attrs.observed_protocols
    assert Map.has_key?(next_attrs.cooldowns, "new_protocol:ssh")
    assert Map.has_key?(next_attrs.cooldowns, "fingerprint_changed:ja4")
    assert Map.has_key?(next_attrs.cooldowns, "fingerprint_changed:hassh")
    assert Map.has_key?(next_attrs.cooldowns, "fingerprint_changed:passive_os_family")
    assert Map.has_key?(next_attrs.cooldowns, "fingerprint_changed:passive_os_name")

    by_code = Enum.group_by(events, & &1["log_name"])
    assert [new_proto] = by_code["passive.new_protocol"]
    assert new_proto["class_uid"] == 2004
    assert new_proto["category_uid"] == 2
    assert new_proto["type_uid"] == 200_401
    assert new_proto["log_provider"] == "passive_visibility"
    assert new_proto["status_code"] == "passive.new_protocol"
    assert new_proto["device"]["uid"] == "sr:synth-dev-01"
    assert new_proto["device"]["ip"] == "198.51.100.10"
    assert new_proto["metadata"]["service_radar"]["device_uid"] == "sr:synth-dev-01"
    assert new_proto["metadata"]["service_radar"]["partition_id"] == "lab-a"
    assert new_proto["metadata"]["service_radar"]["rule_pack_version"] == "2026.12.1"
    assert new_proto["metadata"]["event_code"] == "passive.new_protocol"

    new_proto_details = new_proto["unmapped"]["passive_change"]
    assert new_proto_details["protocol"] == "ssh"
    assert new_proto_details["category"] == "management"
    assert new_proto_details["source_agent_id"] == "agent-pve-01"
    assert new_proto_details["interface"] == "vmbr0"
    refute Map.has_key?(new_proto_details, "uri")
    refute Map.has_key?(new_proto_details, "dns_query")
    refute Map.has_key?(new_proto_details, "payload")

    fp_events =
      Map.new(by_code["passive.fingerprint_changed"], fn ev ->
        {ev["unmapped"]["passive_change"]["fingerprint_kind"], ev}
      end)

    assert fp_events["ja4"]["unmapped"]["passive_change"]["previous_value"] == @ja4_a
    assert fp_events["ja4"]["unmapped"]["passive_change"]["new_value"] == @ja4_b
    assert fp_events["hassh"]["unmapped"]["passive_change"]["previous_value"] == @hassh_a
    assert fp_events["hassh"]["unmapped"]["passive_change"]["new_value"] == @hassh_b

    assert fp_events["passive_os_family"]["unmapped"]["passive_change"]["previous_value"] ==
             "Linux"

    assert fp_events["passive_os_family"]["unmapped"]["passive_change"]["new_value"] == "Windows"

    assert fp_events["passive_os_name"]["unmapped"]["passive_change"]["previous_value"] ==
             "Linux 6.x"

    assert fp_events["passive_os_name"]["unmapped"]["passive_change"]["new_value"] ==
             "Windows Server 2022"

    refute Jason.encode!(events) =~ "should-never-leak"
    refute Jason.encode!(events) =~ "secret.example.invalid"
    refute Jason.encode!(events) =~ "raw-packet-bytes"
    refute Jason.encode!(events) =~ "raw-banner-bytes"
  end

  @tag :visibility
  test "segment-aware unexpected_protocol alerts on OT by default and respects OT/management policy" do
    {:seed, seed_attrs, []} =
      PassiveChangeDetector.evaluate(nil, synthetic_device(), now: @t0, warmup_seconds: 900)

    baseline = baseline_from_attrs(seed_attrs)
    after_warmup = DateTime.shift(@t0, second: 1_000)

    ot_record =
      synthetic_device(%{
        metadata: %{
          "dpi" => %{
            "modbus_tcp" => %{"count" => 10, "source" => "agent-pve-01", "interface" => "vmbr0"}
          }
        }
      })

    # Unconfigured default policy disallows OT protocols with High severity.
    assert {:update, _next, events} =
             PassiveChangeDetector.evaluate(baseline, ot_record,
               now: after_warmup,
               warmup_seconds: 900
             )

    assert [unexpected] = Enum.filter(events, &(&1["log_name"] == "passive.unexpected_protocol"))
    assert unexpected["severity"] == "High"
    assert unexpected["severity_id"] == 4
    assert unexpected["unmapped"]["passive_change"]["protocol"] == "modbus_tcp"
    assert unexpected["unmapped"]["passive_change"]["category"] == "ot_ics"
    assert unexpected["unmapped"]["passive_change"]["segment_policy"] == "default_policy"

    # OT-tagged device allows OT protocols.
    ot_tagged = Map.put(ot_record, :tags, %{"segment_role" => "ot"})

    assert {:update, _next, tagged_events} =
             PassiveChangeDetector.evaluate(baseline, ot_tagged,
               now: after_warmup,
               warmup_seconds: 900
             )

    refute Enum.any?(tagged_events, &(&1["log_name"] == "passive.unexpected_protocol"))

    # CIDR policy takes precedence (longest prefix wins) and can disallow management.
    policy = %{
      partitions: %{"lab-a" => %{allowed_categories: ["ot_ics", "management"]}},
      cidrs: [
        {"198.51.100.0/24", %{allowed_categories: ["it", "discovery"]}}
      ]
    }

    mgmt_record =
      synthetic_device(%{
        metadata: %{
          "dpi" => %{
            "gnmi.candidate" => %{
              "count" => 2,
              "source" => "agent-pve-01",
              "interface" => "vmbr0"
            }
          }
        }
      })

    assert {:update, _next, mgmt_events} =
             PassiveChangeDetector.evaluate(baseline, mgmt_record,
               now: after_warmup,
               warmup_seconds: 900,
               segment_policy: policy
             )

    assert [unexpected_mgmt] =
             Enum.filter(mgmt_events, &(&1["log_name"] == "passive.unexpected_protocol"))

    assert unexpected_mgmt["severity"] == "Medium"
    assert unexpected_mgmt["severity_id"] == 3
    assert unexpected_mgmt["unmapped"]["passive_change"]["protocol"] == "gnmi.candidate"

    assert unexpected_mgmt["unmapped"]["passive_change"]["segment_policy"] ==
             "cidr:198.51.100.0/24"
  end

  @tag :visibility
  test "cooldown deduplicates flapping JA4 within 6h and re-emits after expiration" do
    {:seed, seed_attrs, []} =
      PassiveChangeDetector.evaluate(nil, synthetic_device(), now: @t0, warmup_seconds: 900)

    baseline = baseline_from_attrs(seed_attrs)
    t1 = DateTime.shift(@t0, second: 1_000)
    t2 = DateTime.shift(t1, hour: 1)
    t3 = DateTime.shift(t1, second: 21_601)

    ja4_b_record =
      synthetic_device(%{
        metadata: %{"passive_fingerprint" => %{"tls" => %{"ja4" => @ja4_b}}}
      })

    ja4_a_record =
      synthetic_device(%{
        metadata: %{"passive_fingerprint" => %{"tls" => %{"ja4" => @ja4_a}}}
      })

    # First drift emits once.
    assert {:update, attrs1, events1} =
             PassiveChangeDetector.evaluate(baseline, ja4_b_record,
               now: t1,
               cooldown_seconds: 21_600
             )

    assert [ev1] = Enum.filter(events1, &(&1["log_name"] == "passive.fingerprint_changed"))
    assert ev1["unmapped"]["passive_change"]["previous_value"] == @ja4_a
    assert ev1["unmapped"]["passive_change"]["new_value"] == @ja4_b

    # Oscillation back within 6h is suppressed.
    assert {:update, attrs2, events2} =
             PassiveChangeDetector.evaluate(baseline_from_attrs(attrs1), ja4_a_record,
               now: t2,
               cooldown_seconds: 21_600
             )

    assert events2 == []
    assert attrs2.last_ja4 == @ja4_a

    # After cooldown expires, drifting again emits once more.
    assert {:update, _attrs3, events3} =
             PassiveChangeDetector.evaluate(baseline_from_attrs(attrs2), ja4_b_record,
               now: t3,
               cooldown_seconds: 21_600
             )

    assert [ev3] = Enum.filter(events3, &(&1["log_name"] == "passive.fingerprint_changed"))
    assert ev3["unmapped"]["passive_change"]["previous_value"] == @ja4_a
    assert ev3["unmapped"]["passive_change"]["new_value"] == @ja4_b
  end

  @tag :visibility
  test "expired cooldowns are pruned and retained cooldown entries stay bounded at 256" do
    expired_ts = DateTime.to_iso8601(DateTime.shift(@t0, minute: -1))

    active_cooldowns =
      1..270
      |> Map.new(fn idx ->
        {"new_protocol:p_#{idx}", DateTime.to_iso8601(DateTime.shift(@t0, minute: idx))}
      end)
      |> Map.put("new_protocol:expired_proto", expired_ts)

    baseline =
      baseline_from_attrs(%{
        partition_id: "lab-a",
        device_uid: "sr:synth-dev-01",
        observed_protocols: ["tls"],
        seeded_at: DateTime.shift(@t0, hour: -1),
        warmup_until: DateTime.shift(@t0, minute: -30),
        cooldowns: active_cooldowns
      })

    assert {:update, next_attrs, []} =
             PassiveChangeDetector.evaluate(
               baseline,
               synthetic_device(%{metadata: %{"dpi" => %{"tls" => %{"count" => 1}}}}),
               now: @t0
             )

    refute Map.has_key?(next_attrs.cooldowns, "new_protocol:expired_proto")
    assert map_size(next_attrs.cooldowns) == PassiveChangeDetector.max_cooldown_entries()
    assert Map.has_key?(next_attrs.cooldowns, "new_protocol:p_270")
    refute Map.has_key?(next_attrs.cooldowns, "new_protocol:p_1")
  end

  @tag :visibility
  test "publish_events delivers JSON to events.security.passive_visibility and survives errors/raises" do
    parent = self()

    {:seed, seed_attrs, []} =
      PassiveChangeDetector.evaluate(nil, synthetic_device(), now: @t0, warmup_seconds: 900)

    {:update, _attrs, events} =
      PassiveChangeDetector.evaluate(
        baseline_from_attrs(seed_attrs),
        synthetic_device(%{metadata: %{"dpi" => %{"ssh" => %{"count" => 1}}}}),
        now: DateTime.shift(@t0, minute: 15)
      )

    assert events != []

    ok_publisher = fn subject, body, opts ->
      send(parent, {:published, subject, body, opts})
      :ok
    end

    assert :ok == PassiveChangeDetector.publish_events(events, publisher: ok_publisher)
    assert_received {:published, "events.security.passive_visibility", body, [msg_id: msg_id]}
    decoded = Jason.decode!(body)
    assert decoded["id"] == msg_id
    assert decoded["log_provider"] == "passive_visibility"
    assert decoded["log_name"] == "passive.new_protocol"
    assert decoded["device"]["uid"] == "sr:synth-dev-01"

    error_publisher = fn _subject, _body, _opts -> {:error, :jetstream_unavailable} end
    assert :ok == PassiveChangeDetector.publish_events(events, publisher: error_publisher)

    raising_publisher = fn _subject, _body, _opts -> raise "boom" end
    assert :ok == PassiveChangeDetector.publish_events(events, publisher: raising_publisher)

    # emit_events: false suppresses publishing silently.
    assert :ok ==
             PassiveChangeDetector.publish_events(events,
               emit_events: false,
               publisher: ok_publisher
             )

    refute_received {:published, _, _, _}
  end

  @tag :visibility
  test "enqueue_batch returns :ok for non-passive batches and handles missing supervisor cleanly" do
    non_passive = [%{uid: "sr:synth-dev-09", partition: "lab-a", metadata: %{}}]
    assert :ok == PassiveChangeDetector.enqueue_batch(non_passive, %{})
    assert :ok == PassiveChangeDetector.enqueue_batch([synthetic_device()], %{})
  end
end

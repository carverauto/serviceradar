defmodule ServiceRadar.Logging.SnmpTrapRedactionTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Logging.SecretRedaction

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

  test "strips the community from a trap daemon message before trap rules see it" do
    uptime = %{"oid" => "1.3.6.1.2.1.1.3.0", "value" => "TIMETICKS: 100"}

    payload = %{
      "source_ip" => "192.0.2.10",
      "community" => "example-community",
      "body" => "SNMP trap from 192.0.2.10: example-community",
      "varbinds" => [
        uptime,
        %{"oid" => ".1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: example-community"}
      ]
    }

    assert SecretRedaction.strip_snmp_trap_community(payload) == %{
             "source_ip" => "192.0.2.10",
             "body" => "SNMP trap from 192.0.2.10: [REDACTED]",
             "varbinds" => [uptime]
           }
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

      payload = %{
        "community" => header,
        "body" => "SNMP trap from 192.0.2.10: " <> forwarded,
        "varbinds" => [
          %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: " <> forwarded}
        ]
      }

      assert SecretRedaction.strip_snmp_trap_community(payload) == %{
               "body" => "SNMP trap from 192.0.2.10: [REDACTED]",
               "varbinds" => []
             }
    end
  end
end

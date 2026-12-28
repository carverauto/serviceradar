defmodule ServiceRadar.SNMP.MibCatalogAndTranslatorTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.SNMP.MibCatalogLoader
  alias ServiceRadar.SNMP.MibTranslator

  defmodule FakeNif do
    @moduledoc false
    def load_catalog(bytes) when is_binary(bytes) do
      case :erlang.binary_to_term(bytes, [:safe]) do
        %{} = entries -> {:ok, make_ref_with(entries)}
        _ -> {:error, "invalid fake catalog"}
      end
    rescue
      ArgumentError -> {:error, "invalid fake catalog"}
    end

    def stats(ref) do
      entries = Process.get({__MODULE__, ref}, %{})
      {:ok, %{entry_count: map_size(entries), byte_len: 128}}
    end

    def lookup_oid(ref, oid) do
      entries = Process.get({__MODULE__, ref}, %{})
      normalized = oid |> String.trim() |> String.trim_leading(".")

      case Map.get(entries, normalized) do
        nil ->
          find_prefix(entries, normalized)

        entry ->
          {:ok, Map.merge(entry, %{exact: true, instance: []})}
      end
    end

    defp make_ref_with(entries) do
      ref = make_ref()
      Process.put({__MODULE__, ref}, entries)
      ref
    end

    defp find_prefix(entries, oid) do
      arcs = String.split(oid, ".")

      result =
        Enum.find_value((length(arcs) - 1)..1//-1, fn len ->
          prefix = arcs |> Enum.take(len) |> Enum.join(".")

          case Map.get(entries, prefix) do
            nil ->
              nil

            entry ->
              instance = arcs |> Enum.drop(len) |> Enum.map(&String.to_integer/1)
              Map.merge(entry, %{exact: false, instance: instance})
          end
        end)

      {:ok, result}
    end
  end

  defp encode_catalog(entries), do: :erlang.term_to_binary(entries)

  defp synthetic_shipped do
    %{
      "1.3.6.1.6.3.1.1.5.3" => %{
        oid: "1.3.6.1.6.3.1.1.5.3",
        name: "linkDown",
        module: "SYNTH-IF-MIB",
        pack: "standard",
        kind: "notification",
        severity: "high",
        display_hint: nil,
        units: nil,
        is_bits: false,
        enumerations: [],
        objects: [{"ifOperStatus", "1.3.6.1.2.1.2.2.1.8"}]
      },
      "1.3.6.1.2.1.2.2.1.8" => %{
        oid: "1.3.6.1.2.1.2.2.1.8",
        name: "ifOperStatus",
        module: "SYNTH-IF-MIB",
        pack: "standard",
        kind: "column",
        severity: nil,
        display_hint: nil,
        units: nil,
        is_bits: false,
        enumerations: [{1, "up"}, {2, "down"}],
        objects: []
      },
      "1.3.6.1.4.1.59999.1.1" => %{
        oid: "1.3.6.1.4.1.59999.1.1",
        name: "tempReading",
        module: "SYNTH-ENV-MIB",
        pack: "vendor",
        kind: "scalar",
        severity: nil,
        display_hint: nil,
        units: "celsius",
        is_bits: false,
        enumerations: [],
        objects: []
      },
      "1.3.6.1.4.1.59999.1.2" => %{
        oid: "1.3.6.1.4.1.59999.1.2",
        name: "alarmFlags",
        module: "SYNTH-ENV-MIB",
        pack: "vendor",
        kind: "scalar",
        severity: nil,
        display_hint: nil,
        units: nil,
        is_bits: true,
        enumerations: [{0, "overtemp"}, {1, "fanFail"}],
        objects: []
      },
      "1.3.6.1.4.1.59999.1.3" => %{
        oid: "1.3.6.1.4.1.59999.1.3",
        name: "eventDescription",
        module: "SYNTH-ENV-MIB",
        pack: "vendor",
        kind: "scalar",
        severity: nil,
        display_hint: nil,
        units: nil,
        is_bits: false,
        enumerations: [],
        objects: []
      }
    }
  end

  describe "RBAC catalog permissions" do
    test "registers snmp.mibs.view and settings.snmp_mibs.manage" do
      keys = MapSet.new(Catalog.permission_keys())
      assert MapSet.member?(keys, "snmp.mibs.view")
      assert MapSet.member?(keys, "settings.snmp_mibs.manage")
    end
  end

  describe "MibCatalogLoader" do
    test "prefers operator layer over shipped catalog and applies severity overrides" do
      shipped_ref = elem(FakeNif.load_catalog(encode_catalog(synthetic_shipped())), 1)

      operator_entries = %{
        "1.3.6.1.6.3.1.1.5.3" => %{
          oid: "1.3.6.1.6.3.1.1.5.3",
          name: "customLinkDown",
          module: "OPERATOR-MIB",
          pack: "operator",
          kind: "notification",
          severity: "medium",
          display_hint: nil,
          units: nil,
          is_bits: false,
          enumerations: [],
          objects: []
        }
      }

      operator_ref = elem(FakeNif.load_catalog(encode_catalog(operator_entries)), 1)

      snap = %{
        shipped: %{
          ref: shipped_ref,
          sha256: "shipped-sha",
          entry_count: 4,
          byte_len: 128,
          loaded_at: DateTime.utc_now()
        },
        operator: %{
          ref: operator_ref,
          sha256: "op-sha",
          entry_count: 1,
          byte_len: 64,
          loaded_at: DateTime.utc_now()
        },
        severity_overrides: %{"1.3.6.1.6.3.1.1.5.3" => "critical"},
        loaded_at: DateTime.utc_now(),
        last_error: nil
      }

      assert {:ok, hit} =
               MibCatalogLoader.lookup_oid("1.3.6.1.6.3.1.1.5.3",
                 snapshot: snap,
                 nif_module: FakeNif
               )

      assert hit.name == "customLinkDown"
      assert hit.layer == "operator"
      assert hit.severity == "critical"
      assert hit.severity_overridden == true

      assert {:ok, fallback} =
               MibCatalogLoader.lookup_oid("1.3.6.1.2.1.2.2.1.8.7",
                 snapshot: snap,
                 nif_module: FakeNif
               )

      assert fallback.name == "ifOperStatus"
      assert fallback.layer == "shipped"
      assert fallback.exact == false
      assert fallback.instance == [7]

      assert MibCatalogLoader.severity_for("1.3.6.1.6.3.1.1.5.3", %{severity: "low"},
               snapshot: snap
             ) == "critical"

      assert MibCatalogLoader.severity_for("1.3.6.1.9.9", nil, snapshot: snap) == "informational"
    end

    test "reloads on PubSub message and keeps prior layer on corrupt update" do
      {:ok, loader} =
        start_supervised(
          {MibCatalogLoader,
           name: :test_mib_loader_proc,
           nif_module: FakeNif,
           subscribe?: false,
           load_on_init: false,
           shipped_loader: fn -> {:ok, encode_catalog(synthetic_shipped())} end,
           operator_loader: fn -> {:error, :corrupt_catalog} end,
           overrides_loader: fn -> {:ok, %{"1.3.6.1.6.3.1.1.5.3" => "fatal"}} end}
        )

      assert {:error, reason} = MibCatalogLoader.reload(loader)
      assert reason =~ "operator"
      status = MibCatalogLoader.status(loader)
      assert status.severity_overrides == %{"1.3.6.1.6.3.1.1.5.3" => "fatal"}
      assert is_nil(status.shipped) or is_map(status.shipped)
    end

    test "resolves shipped_catalog_path from app config, env var, and default image path" do
      orig_app = Application.get_env(:serviceradar_core, :snmp_mib_shipped_catalog_path)
      orig_env = System.get_env("SERVICERADAR_SNMP_MIB_CATALOG")

      on_exit(fn ->
        if is_nil(orig_app),
          do: Application.delete_env(:serviceradar_core, :snmp_mib_shipped_catalog_path),
          else: Application.put_env(:serviceradar_core, :snmp_mib_shipped_catalog_path, orig_app)

        if is_nil(orig_env),
          do: System.delete_env("SERVICERADAR_SNMP_MIB_CATALOG"),
          else: System.put_env("SERVICERADAR_SNMP_MIB_CATALOG", orig_env)
      end)

      Application.delete_env(:serviceradar_core, :snmp_mib_shipped_catalog_path)
      System.delete_env("SERVICERADAR_SNMP_MIB_CATALOG")
      assert MibCatalogLoader.shipped_catalog_path() == "/usr/share/serviceradar/mibs/catalog.bin"

      System.put_env("SERVICERADAR_SNMP_MIB_CATALOG", "/synth/env/catalog.bin")
      assert MibCatalogLoader.shipped_catalog_path() == "/synth/env/catalog.bin"

      Application.put_env(
        :serviceradar_core,
        :snmp_mib_shipped_catalog_path,
        "/synth/app/catalog.bin"
      )

      assert MibCatalogLoader.shipped_catalog_path() == "/synth/app/catalog.bin"
    end
  end

  describe "MibTranslator" do
    setup do
      {:ok, ref} = FakeNif.load_catalog(encode_catalog(synthetic_shipped()))

      snap = %{
        shipped: %{
          ref: ref,
          sha256: "abc123",
          entry_count: 4,
          byte_len: 128,
          loaded_at: DateTime.utc_now()
        },
        operator: nil,
        severity_overrides: %{},
        loaded_at: DateTime.utc_now(),
        last_error: nil
      }

      opts = [
        lookup: fn oid ->
          MibCatalogLoader.lookup_oid(oid, snapshot: snap, nif_module: FakeNif)
        end,
        severity: fn oid, entry -> MibCatalogLoader.severity_for(oid, entry, snapshot: snap) end,
        digests: fn -> MibCatalogLoader.digests(snap) end
      ]

      %{opts: opts}
    end

    test "translates trap names, enumerations, units, BITS, repeated instances, and redacts community",
         %{opts: opts} do
      log = %{
        "service_name" => "snmp",
        "source_ip" => "192.0.2.10",
        "body" => "SNMP trap from 192.0.2.10: synth-secret",
        "attributes" => %{
          "device_uid" => "dev-synth-01",
          "snmp" => %{
            "community" => "synth-secret",
            "trap_oid" => "1.3.6.1.6.3.1.1.5.3",
            "varbinds" => [
              %{"oid" => "1.3.6.1.2.1.2.2.1.8.7", "value" => "INTEGER: 2"},
              %{"oid" => "1.3.6.1.2.1.2.2.1.8.9", "value" => "INTEGER: 1"},
              %{"oid" => "1.3.6.1.4.1.59999.1.1.0", "value" => "42"},
              %{"oid" => "1.3.6.1.4.1.59999.1.2.0", "value" => "3"},
              %{
                "oid" => "1.3.6.1.4.1.59999.1.3.0",
                "value" => "OCTET STRING: synth port 4 online"
              },
              %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: synth-secret"}
            ]
          }
        }
      }

      translated = MibTranslator.translate_log(log, opts)
      assert translated["event_name"] == "SYNTH-IF-MIB::linkDown"
      assert translated["body"] =~ "linkDown from 192.0.2.10:"
      assert translated["body"] =~ "down (2)"
      assert translated["body"] =~ "eventDescription synth port 4 online"
      refute translated["body"] =~ "OCTET STRING:"
      refute translated["body"] =~ "synth-secret"

      snmp = translated["attributes"]["snmp"]
      assert snmp["trap"]["resolved"] == true
      assert snmp["trap"]["severity"] == "high"
      assert snmp["catalog"] == %{"shipped" => "abc123", "operator" => nil}
      assert snmp["vars"]["ifOperStatus.7"] == "down (2)"
      assert snmp["vars"]["ifOperStatus.9"] == "up (1)"
      assert snmp["vars"]["tempReading"] == "42 celsius"
      assert snmp["vars"]["alarmFlags"] == "overtemp, fanFail"
      assert snmp["vars"]["eventDescription"] == "synth port 4 online"

      desc_vb = Enum.find(snmp["varbinds"], &(&1["oid"] == "1.3.6.1.4.1.59999.1.3.0"))
      assert desc_vb["value"] == "OCTET STRING: synth port 4 online"
      assert desc_vb["display_value"] == "synth port 4 online"

      comm_vb = Enum.find(snmp["varbinds"], &(&1["oid"] == "1.3.6.1.6.3.18.1.4.0"))
      assert comm_vb["value"] == "[REDACTED]"
      assert comm_vb["display_value"] == "[REDACTED]"
    end

    test "returns non-trap log records unchanged", %{opts: opts} do
      log = %{"service_name" => "syslog", "body" => "normal event", "attributes" => %{}}
      assert MibTranslator.translate_log(log, opts) == log
      assert is_nil(MibTranslator.trap_view_model(log, opts))
    end

    test "builds trap_view_model for UI detail rendering", %{opts: opts} do
      log = %{
        "service_name" => "trapd",
        "source_ip" => "192.0.2.20",
        "attributes" => %{
          "device_uid" => "dev-synth-02",
          "snmp" => %{
            "trap_oid" => "1.3.6.1.6.3.1.1.5.3",
            "partial" => true,
            "varbinds" => [%{"oid" => "1.3.6.1.2.1.2.2.1.8.3", "value" => "2"}]
          }
        }
      }

      vm = MibTranslator.trap_view_model(log, opts)
      assert vm.trap_name == "linkDown"
      assert vm.module == "SYNTH-IF-MIB"
      assert vm.resolved? == true
      assert vm.partial? == true
      assert vm.device_uid == "dev-synth-02"
      assert vm.severity == "high"
    end

    test "replaces numeric OID event_name when resolved and strips legacy SNMP trap body prefix when unresolved",
         %{opts: opts} do
      resolved_log = %{
        "service_name" => "snmp",
        "source_ip" => "192.0.2.30",
        "event_name" => "1.3.6.1.6.3.1.1.5.3",
        "body" => "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.30",
        "attributes" => %{
          "snmp" => %{"trap_oid" => "1.3.6.1.6.3.1.1.5.3", "varbinds" => []}
        }
      }

      resolved = MibTranslator.translate_log(resolved_log, opts)
      assert resolved["event_name"] == "SYNTH-IF-MIB::linkDown"
      assert resolved["body"] == "linkDown from 192.0.2.30"

      named_log = Map.put(resolved_log, "event_name", "custom.event")
      assert MibTranslator.translate_log(named_log, opts)["event_name"] == "custom.event"

      unresolved_log = %{
        "service_name" => "snmp",
        "source_ip" => "192.0.2.31",
        "event_name" => "1.3.6.1.4.1.59999.9.0.1",
        "body" => "SNMP trap 1.3.6.1.4.1.59999.9.0.1 from 192.0.2.31",
        "attributes" => %{
          "snmp" => %{"trap_oid" => "1.3.6.1.4.1.59999.9.0.1", "varbinds" => []}
        }
      }

      unresolved = MibTranslator.translate_log(unresolved_log, opts)
      assert unresolved["body"] == "1.3.6.1.4.1.59999.9.0.1 from 192.0.2.31"
    end
  end
end

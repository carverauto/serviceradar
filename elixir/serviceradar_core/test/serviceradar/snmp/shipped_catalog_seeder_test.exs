defmodule ServiceRadar.SNMP.ShippedCatalogSeederTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias ServiceRadar.SNMP.ShippedCatalogSeeder

  describe "shipped_detail_path/0" do
    test "resolves app config, env var, and default image path" do
      orig_app = Application.get_env(:serviceradar_core, :snmp_mib_shipped_detail_path)
      orig_env = System.get_env("SERVICERADAR_SNMP_MIB_DETAIL")

      on_exit(fn ->
        if is_nil(orig_app),
          do: Application.delete_env(:serviceradar_core, :snmp_mib_shipped_detail_path),
          else: Application.put_env(:serviceradar_core, :snmp_mib_shipped_detail_path, orig_app)

        if is_nil(orig_env),
          do: System.delete_env("SERVICERADAR_SNMP_MIB_DETAIL"),
          else: System.put_env("SERVICERADAR_SNMP_MIB_DETAIL", orig_env)
      end)

      Application.delete_env(:serviceradar_core, :snmp_mib_shipped_detail_path)
      System.delete_env("SERVICERADAR_SNMP_MIB_DETAIL")

      assert ShippedCatalogSeeder.shipped_detail_path() ==
               "/usr/share/serviceradar/mibs/detail.jsonl"

      System.put_env("SERVICERADAR_SNMP_MIB_DETAIL", "/synth/env/detail.jsonl")
      assert ShippedCatalogSeeder.shipped_detail_path() == "/synth/env/detail.jsonl"

      Application.put_env(
        :serviceradar_core,
        :snmp_mib_shipped_detail_path,
        "/synth/app/detail.jsonl"
      )

      assert ShippedCatalogSeeder.shipped_detail_path() == "/synth/app/detail.jsonl"
    end
  end

  describe "run/1" do
    test "returns {:ok, :missing_files} when shipped catalog files do not exist" do
      assert {:ok, :missing_files} =
               ShippedCatalogSeeder.run(
                 catalog_path: "/nonexistent/synth/catalog.bin",
                 detail_path: "/nonexistent/synth/detail.jsonl"
               )
    end
  end

  describe "build_row/3" do
    test "maps module and oid detail.jsonl records, strips NUL bytes, and clamps unknown kinds" do
      catalog_id = Ecto.UUID.bingenerate()
      now = DateTime.utc_now()

      {:module, mod} =
        ShippedCatalogSeeder.build_row(
          %{
            "type" => "module",
            "pack" => "standard",
            "module" => "SYNTH-BASE-MIB",
            "file" => "mibs/standard/SYNTH-BASE-MIB.mib",
            "file_sha256" => "deadbeef",
            "revision" => "202601010000Z",
            "organization" => "Synth\0Org",
            "contact" => "noreply@example.com",
            "description" => "Synthetic module\0desc",
            "imports" => ["SNMPv2-SMI", "", "SNMPv2-TC"]
          },
          catalog_id,
          now
        )

      assert mod.catalog_id == catalog_id
      assert mod.pack == "standard"
      assert mod.name == "SYNTH-BASE-MIB"
      assert mod.organization == "SynthOrg"
      assert mod.description == "Synthetic moduledesc"
      assert mod.imports == ["SNMPv2-SMI", "SNMPv2-TC"]

      {:oid, obj} =
        ShippedCatalogSeeder.build_row(
          %{
            "type" => "oid",
            "oid" => "1.3.6.1.2.1.16.9.1.1.2",
            "parent" => "1.3.6.1.2.1.16.9.1.1",
            "name" => "eventDescription",
            "module" => "SYNTH-RMON-MIB",
            "pack" => "standard",
            "kind" => "unknown_kind",
            "status" => "current",
            "access" => "read-create",
            "syntax" => "DisplayString",
            "index" => ["eventIndex"],
            "description" => "Event\0comment"
          },
          catalog_id,
          now
        )

      assert obj.oid == "1.3.6.1.2.1.16.9.1.1.2"
      assert obj.parent_oid == "1.3.6.1.2.1.16.9.1.1"
      assert obj.module_name == "SYNTH-RMON-MIB"
      assert obj.kind == "node"
      assert obj.index_names == ["eventIndex"]
      assert obj.description == "Eventcomment"

      assert :skip = ShippedCatalogSeeder.build_row(%{"type" => "other"}, catalog_id, now)

      assert :skip =
               ShippedCatalogSeeder.build_row(%{"type" => "oid", "oid" => ""}, catalog_id, now)
    end
  end
end

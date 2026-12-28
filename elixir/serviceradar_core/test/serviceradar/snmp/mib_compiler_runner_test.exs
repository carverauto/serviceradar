defmodule ServiceRadar.SNMP.MibCompilerRunnerTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias ServiceRadar.SNMP.MibCompilerRunner

  describe "validate_files/1 and safe_relative_path?/1" do
    test "accepts safe relative paths and rejects traversal, absolute, and oversized entries" do
      assert MibCompilerRunner.safe_relative_path?("SYNTH-MIB.mib")
      assert MibCompilerRunner.safe_relative_path?("vendor/SYNTH-MIB.mib")
      refute MibCompilerRunner.safe_relative_path?("../escape.mib")
      refute MibCompilerRunner.safe_relative_path?("/etc/passwd")
      refute MibCompilerRunner.safe_relative_path?("vendor\\escape.mib")
      refute MibCompilerRunner.safe_relative_path?("")

      assert :ok = MibCompilerRunner.validate_files([%{path: "SYNTH-MIB.mib", content: "DEF"}])
      assert {:error, :no_files} = MibCompilerRunner.validate_files([])

      assert {:error, {:unsafe_path, "../bad.mib"}} =
               MibCompilerRunner.validate_files([%{path: "../bad.mib", content: "DEF"}])

      oversized = String.duplicate("A", 4 * 1024 * 1024 + 1)

      assert {:error, {:file_too_large, "big.mib", _, _}} =
               MibCompilerRunner.validate_files([%{path: "big.mib", content: oversized}])
    end
  end

  describe "manifest, report, and detail parsing" do
    test "builds manifest with operator pack and optional import-only pack" do
      manifest =
        MibCompilerRunner.build_manifest(
          [%{path: "SYNTH-OP.mib", content: ""}],
          import_only_files: [%{"path" => "std/SYNTH-IF.mib", "module" => "SYNTH-IF-MIB"}]
        )

      assert [op, imports] = manifest["packs"]
      assert op["class"] == "operator"
      assert imports["import_only"] == true
    end

    test "parses report.json findings summary and detail.jsonl lines" do
      report_json =
        Jason.encode!(%{
          "version" => 1,
          "modules" => 2,
          "oids" => 15,
          "findings" => [
            %{"kind" => "missing_import", "reason" => "missing"},
            %{"kind" => "missing_import", "reason" => "missing2"},
            %{"kind" => "name_conflict", "reason" => "dup"}
          ]
        })

      assert {:ok, report, summary} = MibCompilerRunner.parse_report(report_json)
      assert report["oids"] == 15
      assert summary == %{"missing_import" => 2, "name_conflict" => 1}

      tmp =
        Path.join(System.tmp_dir!(), "sr_detail_test_#{System.unique_integer([:positive])}.jsonl")

      File.write!(
        tmp,
        ~s({"type":"module","module":"SYNTH-MIB"}\n\n{"type":"oid","oid":"1.3.6.1"}\n)
      )

      on_exit(fn -> File.rm(tmp) end)

      assert {:ok, [mod, oid]} = MibCompilerRunner.parse_detail_jsonl(tmp)
      assert mod["module"] == "SYNTH-MIB"
      assert oid["oid"] == "1.3.6.1"
    end
  end

  describe "operator layer publish and rollback" do
    test "publishes object before pointer, prunes older than previous, and rolls back" do
      {:ok, agent} = Agent.start_link(fn -> %{pointer: nil, objects: %{}, deleted: []} end)

      opts = [
        get_pointer: fn -> {:ok, Agent.get(agent, & &1.pointer)} end,
        put_object: fn _bucket, name, bytes ->
          Agent.update(agent, fn s -> %{s | objects: Map.put(s.objects, name, bytes)} end)
          :ok
        end,
        put_pointer: fn _bucket, _key, pointer ->
          Agent.update(agent, fn s -> %{s | pointer: pointer} end)
          :ok
        end,
        delete_object: fn _bucket, name ->
          Agent.update(agent, fn s ->
            %{s | objects: Map.delete(s.objects, name), deleted: [name | s.deleted]}
          end)

          :ok
        end
      ]

      assert {:ok, p1} = MibCompilerRunner.publish_operator_layer("cat-v1", 1, opts)
      assert {:ok, p2} = MibCompilerRunner.publish_operator_layer("cat-v2", 2, opts)
      assert p2["previous_sha256"] == p1["sha256"]

      assert {:ok, p3} = MibCompilerRunner.publish_operator_layer("cat-v3", 3, opts)
      assert p3["previous_sha256"] == p2["sha256"]

      state = Agent.get(agent, & &1)
      assert state.deleted == [p1["sha256"]]
      assert Map.has_key?(state.objects, p2["sha256"])
      assert Map.has_key?(state.objects, p3["sha256"])

      assert {:ok, rolled} = MibCompilerRunner.rollback_operator_layer(opts)
      assert rolled["sha256"] == p2["sha256"]
      assert rolled["previous_sha256"] == p3["sha256"]

      assert {:error, {:operator_catalog_too_large, 20, 10}} =
               MibCompilerRunner.publish_operator_layer(
                 String.duplicate("x", 20),
                 4,
                 Keyword.put(opts, :max_operator_bytes, 10)
               )
    end

    test "returns :compiler_timeout and terminates a hung compiler process" do
      script =
        Path.join(System.tmp_dir!(), "sr_hang_compile_#{System.unique_integer([:positive])}.sh")

      File.write!(script, "#!/bin/sh\nsleep 10\n")
      File.chmod!(script, 0o755)
      on_exit(fn -> File.rm(script) end)

      assert {:error, :compiler_timeout} =
               MibCompilerRunner.compile([%{path: "SYNTH.mib", content: "DEF"}],
                 compiler_bin: script,
                 timeout_ms: 150
               )
    end
  end

  describe "fetch_operator_layer/1" do
    test "returns :none when pointer is missing or NATS is unavailable" do
      assert :none = MibCompilerRunner.fetch_operator_layer(get_pointer: fn -> {:ok, nil} end)

      assert :none =
               MibCompilerRunner.fetch_operator_layer(
                 get_pointer: fn -> {:error, :not_connected} end
               )

      assert :none =
               MibCompilerRunner.fetch_operator_layer(
                 get_pointer: fn -> {:error, %{"err_code" => 10_059}} end
               )
    end

    test "returns bytes on SHA-256 match and rejects digest mismatch or oversized payloads" do
      bytes = "synth-operator-catalog"
      sha = ServiceRadar.SNMP.MibCatalogLoader.sha256_hex(bytes)

      pointer_ok = fn -> {:ok, %{"sha256" => sha, "object" => sha}} end

      assert {:ok, ^bytes} =
               MibCompilerRunner.fetch_operator_layer(
                 get_pointer: pointer_ok,
                 get_object: fn "serviceradar-snmp-mibs-operator", ^sha -> {:ok, bytes} end
               )

      assert {:error, {:operator_catalog_digest_mismatch, ^sha, _}} =
               MibCompilerRunner.fetch_operator_layer(
                 get_pointer: pointer_ok,
                 get_object: fn _bucket, _name -> {:ok, "tampered-catalog"} end
               )

      assert {:error, {:operator_catalog_too_large, _, 8}} =
               MibCompilerRunner.fetch_operator_layer(
                 get_pointer: pointer_ok,
                 get_object: fn _bucket, _name -> {:ok, bytes} end,
                 max_operator_bytes: 8
               )
    end
  end
end

defmodule ServiceRadar.NetworkConfig.CueEvalPoolTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkConfig.CueEvalPool
  alias ServiceRadar.NetworkConfig.CuePack

  defp start_test_pool(opts \\ []) do
    defaults = [name: nil, advertise: false, pool_size: 1]
    id = {:cue_eval_pool, System.unique_integer([:positive])}
    start_supervised!(Supervisor.child_spec({CueEvalPool, Keyword.merge(defaults, opts)}, id: id))
  end

  defp minimal_pack_files(pack_cue) do
    CuePack.bundle_files(%{"pack.cue" => pack_cue})
  end

  test "executes health RPC against real serviceradar-cue-eval binary" do
    pool = start_test_pool()
    assert CueEvalPool.available?(pool: pool)

    assert {:ok, health} = CueEvalPool.health(pool: pool)
    assert health["status"] == "ok"
    assert is_binary(health["cue_version"]) and health["cue_version"] != ""
  end

  test "recycles worker cleanly after reaching max_evals" do
    pool = start_test_pool(max_evals: 2)

    assert {:ok, %{"status" => "ok"}} = CueEvalPool.health(pool: pool)
    assert {:ok, %{"status" => "ok"}} = CueEvalPool.health(pool: pool)

    # Wait briefly for async exit_status + respawn
    Process.sleep(100)
    stats = CueEvalPool.stats(pool)
    assert stats.worker_restarts >= 1
    assert {:ok, %{"status" => "ok"}} = CueEvalPool.health(pool: pool)
  end

  test "enforces strict deadline, kills hung worker, and respawns replacement" do
    pool = start_test_pool()

    slow_pack = """
    package pack
    import "list"
    import "serviceradar.dev/ncm/schema"

    #Pack: schema.#PackContract & {
      meta: { pack_id: "io.serviceradar.ncm.slow", version: "1.0.0", vendor_syntax: "cisco_ios", syntax_family: "indent", egress_format: "cli" }
      ingest: {
        input_ast: _, context: _
        let _xs = list.Range(0, 900, 1)
        let _heavy = [for i in _xs for j in _xs { i + j }]
        output: {
          ir: { schema_version: "1", metadata: { vendor_syntax: "cisco_ios", syntax_family: "indent" } }
          unmodeled_stanzas: []
          external_dependencies: []
          findings: [{ rule_id: "r", severity: "info", status: "pass", ir_path: "a", message: "\\(len(_heavy))" }]
        }
      }
      constraints: { input_ir: _, context: _, findings: [], cve_rules: [] }
      cve_rules: []
      unify: { observed_ir: _, desired_ir: _, merged_ir: observed_ir, external_dependencies: [] }
      render: { desired: _, observed: _, target_format: "cli", payload_text: "", payload_json: null, commands: [] }
    }
    """

    ast = %{
      "parser_version" => "config_ast_v1",
      "syntax_family" => "indent",
      "content_hash" => String.duplicate("a", 64),
      "node_count" => 1,
      "root" => %{
        "path" => [],
        "tag" => "root",
        "attrs" => %{},
        "line_span" => %{"start_line" => 1, "end_line" => 1},
        "children" => [],
        "raw" => ""
      }
    }

    assert {:error, {:cue_eval_timeout, _msg, _details}} =
             CueEvalPool.project_ast(
               minimal_pack_files(slow_pack),
               ast,
               %{
                 "device_uid" => "dev-1",
                 "vendor_syntax" => "cisco_ios",
                 "config_kind" => "running"
               },
               pool: pool,
               timeout_ms: 100
             )

    assert CueEvalPool.stats(pool).worker_restarts >= 1
    assert {:ok, %{"status" => "ok"}} = CueEvalPool.health(pool: pool)
  end

  test "rejects forbidden tool/* and external imports in sandbox" do
    pool = start_test_pool()

    for imp <- ["tool/exec", "tool/file", "example.com/untrusted/pkg"] do
      bad_pack = """
      package pack
      import "#{imp}"
      #Pack: { meta: { pack_id: "x", version: "1.0.0", vendor_syntax: "cisco_ios", syntax_family: "indent", egress_format: "cli" } }
      """

      assert {:error, {:cue_import_forbidden, _msg, _details}} =
               CueEvalPool.validate_pack(minimal_pack_files(bad_pack), pool: pool)
    end
  end

  test "returns :cue_eval_unavailable when disabled and :cue_eval_overloaded when waiter queue saturates" do
    disabled = start_test_pool(enabled: false)
    refute CueEvalPool.available?(pool: disabled)
    assert {:error, :cue_eval_unavailable} = CueEvalPool.health(pool: disabled)

    saturated = start_test_pool(pool_size: 1, max_waiters: 0)

    slow_pack = """
    package pack
    import "list"
    import "serviceradar.dev/ncm/schema"
    #Pack: schema.#PackContract & {
      meta: { pack_id: "io.serviceradar.ncm.sat", version: "1.0.0", vendor_syntax: "cisco_ios", syntax_family: "indent", egress_format: "cli" }
      ingest: {
        input_ast: _, context: _
        let _xs = list.Range(0, 950, 1)
        let _heavy = [for i in _xs for j in _xs { i + j }]
        output: {
          ir: { schema_version: "1", metadata: { vendor_syntax: "cisco_ios", syntax_family: "indent" } }
          unmodeled_stanzas: []
          external_dependencies: []
          findings: [{ rule_id: "r", severity: "info", status: "pass", ir_path: "a", message: "\\(len(_heavy))" }]
        }
      }
      constraints: { input_ir: _, context: _, findings: [], cve_rules: [] }
      cve_rules: []
      unify: { observed_ir: _, desired_ir: _, merged_ir: observed_ir, external_dependencies: [] }
      render: { desired: _, observed: _, target_format: "cli", payload_text: "", payload_json: null, commands: [] }
    }
    """

    ast = %{
      "parser_version" => "config_ast_v1",
      "syntax_family" => "indent",
      "content_hash" => String.duplicate("b", 64),
      "node_count" => 1,
      "root" => %{
        "path" => [],
        "tag" => "root",
        "attrs" => %{},
        "line_span" => %{"start_line" => 1, "end_line" => 1},
        "children" => [],
        "raw" => ""
      }
    }

    task =
      Task.async(fn ->
        CueEvalPool.project_ast(
          minimal_pack_files(slow_pack),
          ast,
          %{"device_uid" => "dev-1", "vendor_syntax" => "cisco_ios", "config_kind" => "running"},
          pool: saturated,
          timeout_ms: 2_000
        )
      end)

    wait_until_busy(saturated, 200)
    assert {:error, :cue_eval_overloaded} = CueEvalPool.health(pool: saturated)
    _ = Task.await(task, 5_000)
  end

  defp wait_until_busy(_pool, 0), do: flunk("CueEvalPool worker never became busy")

  defp wait_until_busy(pool, attempts) do
    if CueEvalPool.stats(pool).busy > 0 do
      :ok
    else
      Process.sleep(5)
      wait_until_busy(pool, attempts - 1)
    end
  end

  defp wait_until_waiters(_pool, expected, 0),
    do: flunk("CueEvalPool never observed #{expected} queued waiters")

  defp wait_until_waiters(pool, expected, attempts) do
    if CueEvalPool.stats(pool).waiters >= expected do
      :ok
    else
      Process.sleep(5)
      wait_until_waiters(pool, expected, attempts - 1)
    end
  end

  test "0-worker startup stays disabled and oversize queued payload still services subsequent waiters" do
    missing = start_test_pool(binary_path: "/nonexistent/serviceradar-cue-eval-missing")
    refute CueEvalPool.available?(pool: missing)
    assert {:error, :cue_eval_unavailable} = CueEvalPool.health(pool: missing)

    slow_pack = """
    package pack
    import "list"
    import "serviceradar.dev/ncm/schema"
    #Pack: schema.#PackContract & {
      meta: { pack_id: "io.serviceradar.ncm.slow2", version: "1.0.0", vendor_syntax: "cisco_ios", syntax_family: "indent", egress_format: "cli" }
      ingest: {
        input_ast: _, context: _
        let _xs = list.Range(0, 750, 1)
        let _heavy = [for i in _xs for j in _xs { i + j }]
        output: {
          ir: { schema_version: "1", metadata: { vendor_syntax: "cisco_ios", syntax_family: "indent" } }
          unmodeled_stanzas: []
          external_dependencies: []
          findings: [{ rule_id: "r", severity: "info", status: "pass", ir_path: "a", message: "\\(len(_heavy))" }]
        }
      }
      constraints: { input_ir: _, context: _, findings: [], cve_rules: [] }
      cve_rules: []
      unify: { observed_ir: _, desired_ir: _, merged_ir: observed_ir, external_dependencies: [] }
      render: { desired: _, observed: _, target_format: "cli", payload_text: "", payload_json: null, commands: [] }
    }
    """

    slow_bundle = minimal_pack_files(slow_pack)

    ast = %{
      "parser_version" => "config_ast_v1",
      "syntax_family" => "indent",
      "content_hash" => String.duplicate("c", 64),
      "node_count" => 1,
      "root" => %{
        "path" => [],
        "tag" => "root",
        "attrs" => %{},
        "line_span" => %{"start_line" => 1, "end_line" => 1},
        "children" => [],
        "raw" => ""
      }
    }

    slow_ctx = %{
      "device_uid" => "dev-1",
      "vendor_syntax" => "cisco_ios",
      "config_kind" => "running"
    }

    slow_payload_size =
      byte_size(
        Jason.encode!(%{
          "id" => "cue-1",
          "method" => "project_ast",
          "timeout_ms" => 500,
          "params" => %{"pack_files" => slow_bundle, "ast" => ast, "context" => slow_ctx}
        })
      )

    limit = slow_payload_size + 2_048
    pool = start_test_pool(pool_size: 1, max_payload_bytes: limit, max_waiters: 8)

    slow_task =
      Task.async(fn ->
        CueEvalPool.project_ast(
          slow_bundle,
          ast,
          slow_ctx,
          pool: pool,
          timeout_ms: 500
        )
      end)

    wait_until_busy(pool, 200)

    oversize_task =
      Task.async(fn ->
        CueEvalPool.validate_pack(%{"pack.cue" => String.duplicate("x", limit + 4_096)},
          pool: pool
        )
      end)

    wait_until_waiters(pool, 1, 200)

    next_task = Task.async(fn -> CueEvalPool.health(pool: pool) end)

    wait_until_waiters(pool, 2, 200)

    slow_result = Task.await(slow_task, 5_000)
    refute match?({:error, {:cue_payload_too_large, _, _}}, slow_result)

    assert {:error, {:cue_payload_too_large, _, _}} = Task.await(oversize_task, 5_000)
    assert {:ok, %{"status" => "ok"}} = Task.await(next_task, 5_000)
  end

  test "R102: timeout SIGKILLs a SIGSTOPped hung worker OS PID and serves subsequent evals on replacement" do
    pool = start_test_pool(pool_size: 1)
    assert {:ok, %{"status" => "ok"}} = CueEvalPool.health(pool: pool)

    [port] = pool |> :sys.get_state() |> Map.fetch!(:workers) |> Map.keys()
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    pid_str = Integer.to_string(os_pid)

    assert {"", 0} = System.cmd("kill", ["-STOP", pid_str])

    assert {:error, {:cue_eval_timeout, _msg, _details}} =
             CueEvalPool.health(pool: pool, timeout_ms: 150)

    assert :ok = wait_until_pid_dead(pid_str, 40)
    assert CueEvalPool.stats(pool).worker_restarts >= 1
    assert {:ok, %{"status" => "ok"}} = CueEvalPool.health(pool: pool)
  end

  test "validate_pack rejects packs missing cue.mod/module.cue or schema/device_config.cue" do
    pool = start_test_pool(pool_size: 1)

    standalone_pack = """
    package pack
    #Pack: {
      meta: { pack_id: "io.serviceradar.ncm.standalone", version: "1.0.0", vendor_syntax: "cisco_ios", syntax_family: "indent", egress_format: "cli" }
      ingest: { input_ast: _, context: _, output: { ir: {}, unmodeled_stanzas: [], external_dependencies: [], findings: [] } }
      constraints: { input_ir: _, context: _, findings: [], cve_rules: [] }
      cve_rules: []
      unify: { observed_ir: _, desired_ir: _, merged_ir: {}, external_dependencies: [] }
      render: { desired: _, observed: _, target_format: "cli", payload_text: "", payload_json: null, commands: [] }
    }
    """

    assert {:error, {:cue_invalid_request, _, _}} =
             CueEvalPool.validate_pack(%{"pack.cue" => standalone_pack}, pool: pool)

    full = minimal_pack_files(standalone_pack)

    assert {:error, {:cue_invalid_request, _, _}} =
             CueEvalPool.validate_pack(Map.delete(full, "cue.mod/module.cue"), pool: pool)

    assert {:error, {:cue_invalid_request, _, _}} =
             CueEvalPool.validate_pack(Map.delete(full, "schema/device_config.cue"), pool: pool)
  end

  defp wait_until_pid_dead(pid_str, 0),
    do: flunk("timed-out worker OS PID #{pid_str} is still alive after kill_port")

  defp wait_until_pid_dead(pid_str, attempts) do
    case System.cmd("kill", ["-0", pid_str], stderr_to_stdout: true) do
      {_out, 0} ->
        Process.sleep(25)
        wait_until_pid_dead(pid_str, attempts - 1)

      {_out, _nonzero} ->
        :ok
    end
  end
end

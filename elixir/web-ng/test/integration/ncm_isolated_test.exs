ExUnit.start()

defmodule ServiceRadarWebNG.NcmIsolatedTest do
  use ExUnit.Case

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.NetworkConfig.Compliance
  alias ServiceRadar.NetworkConfig.CompliancePack
  alias ServiceRadar.NetworkConfig.Diagnostic
  alias ServiceRadar.NetworkConfig.Ingest
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetDispatcher
  alias ServiceRadar.NetworkConfig.Profile
  alias ServiceRadar.NetworkConfig.ProfileScheduler
  alias ServiceRadar.NetworkConfig.RelayConsumer
  alias ServiceRadar.NetworkConfig.ReturnDispatcher
  alias ServiceRadar.NetworkConfig.Script
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport.ExposureBroker
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Ncm
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNGWeb.Api.NcmController

  if !System.get_env("TEST_TARGET") do
    @moduletag skip: "requires the isolated Bazel service runfiles"
  end

  setup_all do
    dir = String.trim(run("mktemp", ["-d"]))
    on_exit(fn -> run("rm", ["-rf", "--", dir]) end)
    start_postgres(dir)

    for app <- [:postgrex, :ecto_sql, :ash_postgres] do
      {:ok, _} = Application.ensure_all_started(app)
    end

    Application.put_env(:serviceradar_core, :cloak_key, Base.encode64(:crypto.strong_rand_bytes(32)))
    start_supervised!(ServiceRadar.Vault)

    start_supervised!(
      {Repo,
       socket_dir: dir,
       username: "postgres",
       database: "postgres",
       port: 5432,
       ssl: false,
       pool: DBConnection.ConnectionPool,
       log: false}
    )

    Repo.query!("CREATE SCHEMA platform")

    Repo.query!("CREATE OR REPLACE FUNCTION uuid_generate_v7() RETURNS uuid LANGUAGE sql AS 'SELECT uuidv7()'")

    versions = [
      20_260_123_205_147,
      20_260_506_143_000,
      20_260_506_181_000,
      20_260_521_153_000,
      20_260_713_133_500,
      20_260_828_040_000,
      20_260_919_130_000,
      20_260_919_130_100,
      20_261_117_173_000,
      20_261_226_010_000,
      20_261_231_150_000,
      20_270_101_120_000,
      20_270_101_130_000,
      20_270_102_071_500
    ]

    for version <- versions do
      [path] = Path.wildcard("../serviceradar_core/priv/repo/migrations/#{version}_*.exs")
      [{module, _}] = Code.require_file(path)
      :ok = Ecto.Migrator.up(Repo, version, module, prefix: "platform", log: false)
    end

    for table <- ["network_credential_secret_versions", "network_credential_rule_versions"] do
      Repo.query!("""
      ALTER TABLE platform.#{table}
        ADD COLUMN IF NOT EXISTS actor jsonb,
        ADD COLUMN IF NOT EXISTS actor_id text,
        ADD COLUMN IF NOT EXISTS request_id text
      """)
    end

    Repo.query!(
      "ALTER TABLE platform.network_credential_secret_versions ALTER COLUMN version_action_inputs DROP NOT NULL"
    )

    {:ok, _} = Compliance.seed_builtin_packs()
    {:ok, dir: dir}
  end

  test "seven vendors retain verbatim backups, stanzas, drift and compliance behind read access" do
    reader = scope("reader", ["ncm.configs.view"])

    for vendor <- ~w(cisco_ios cisco_nxos cisco_iosxr arista_eos juniper_junos vyos mikrotik_routeros) do
      body =
        case vendor do
          name when name in ["juniper_junos", "vyos"] ->
            "set system host-name edge.example.net\nset service snmp community syntheticsecret\n"

          "mikrotik_routeros" ->
            "/ip service\nset telnet disabled=no\n/snmp community\nadd name=syntheticsecret\n/interface wireguard\nadd name=wg0 private-key=\"syntheticwgkey\"\n/system identity\nset name=edge.example.net\n"

          _ ->
            "hostname edge.example.net\nsnmp-server community syntheticsecret RO\nntp authentication-key 1 md5 syntheticNtpSecret\ntacacs server ISE-1\n key 7 syntheticTacacsKey\ncrypto isakmp key syntheticIkeKey address 192.0.2.20\ncrypto ikev2 keyring KR1\n peer P1\n  address 192.0.2.20\n  pre-shared-key local syntheticIkeV2Key\ninterface GigabitEthernet0/1\n ip ospf message-digest-key 1 md5 7 syntheticOspfDigest\n standby 1 authentication text syntheticHsrpText\n"
        end

      attrs = %{device_uid: "device-#{vendor}", vendor_syntax: vendor, source: "chasm", body: body, config_kind: :running}
      assert {:ok, :created, first, _} = submit_backup(attrs)
      assert {:ok, %{body: ^body}} = Ncm.get_revision(reader, first.id)
      assert {:ok, stanzas} = Ncm.list_stanzas(reader, first.id)
      assert Enum.any?(stanzas, &String.contains?(&1.body, "edge.example.net"))

      assert Enum.all?(stanzas, fn s ->
               not String.contains?(s.stanza_key || "", "syntheticsecret") and
                 not String.contains?(s.parent_stanza_key || "", "syntheticsecret") and
                 not String.contains?(s.stanza_key || "", "syntheticwgkey")
             end)

      assert {:ok, :created, second, _} = submit_backup(%{attrs | body: String.replace(body, "edge.", "core.")})
      assert {:ok, diff} = Ncm.diff_revisions(reader, first.id, second.id)
      assert diff["lines_added"] == 1
      assert diff["lines_removed"] == 1
      assert diff["unified_patch"] =~ "core.example.net"
      assert [%{"lines" => lines}] = diff["hunks"]
      line = if vendor == "mikrotik_routeros", do: 8, else: 1
      assert Enum.any?(lines, &(&1["new_line"] == line and &1["text"] =~ "core.example.net"))

      assert {:ok, results} = Ncm.list_compliance_results(reader, device_uid: attrs.device_uid)
      assert Enum.any?(results, &(&1.revision_id == first.id and &1.status == :non_compliant))
    end

    # Embedded secrets stay verbatim in revisions but are scrubbed from search indexes, snippets, and stanza keys.
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticsecret", target: :revisions)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticsecret", target: :stanzas)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticwgkey", target: :revisions)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticwgkey", target: :stanzas)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticNtpSecret", target: :revisions)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticNtpSecret", target: :stanzas)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticTacacsKey", target: :revisions)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticTacacsKey", target: :stanzas)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticOspfDigest", target: :revisions)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticOspfDigest", target: :stanzas)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticHsrpText", target: :revisions)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticHsrpText", target: :stanzas)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticIkeKey", target: :revisions)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticIkeKey", target: :stanzas)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticIkeV2Key", target: :revisions)
    assert {:ok, []} = Ncm.search_configs(reader, "syntheticIkeV2Key", target: :stanzas)
    assert {:ok, hits} = Ncm.search_configs(reader, "edge.example.net", target: :revisions)
    assert length(hits) == 7
    assert Enum.all?(hits, &(not String.contains?(&1.snippet, "syntheticsecret")))
    assert Enum.all?(hits, &(not String.contains?(&1.snippet, "syntheticwgkey")))
    assert Enum.all?(hits, &(not String.contains?(&1.snippet, "syntheticIkeKey")))
    assert Enum.all?(hits, &(not String.contains?(&1.snippet, "syntheticIkeV2Key")))
    assert Enum.any?(hits, &String.contains?(&1.snippet, "<redacted>"))
    denied = scope("viewer", ["devices.view"])
    assert {:error, :forbidden} = Ncm.search_configs(denied, "edge.example.net")

    assert %{"data" => []} = Phoenix.ConnTest.json_response(search(reader, "syntheticsecret"), 200)
    assert %{"data" => []} = Phoenix.ConnTest.json_response(search(reader, "syntheticwgkey"), 200)
    assert %{"data" => rows} = Phoenix.ConnTest.json_response(search(reader, "edge.example.net"), 200)
    assert rows != []

    assert Enum.all?(rows, fn row ->
             not String.contains?(row["snippet"] || "", "syntheticsecret") and
               not String.contains?(row["stanza_key"] || "", "syntheticsecret") and
               not String.contains?(row["parent_stanza_key"] || "", "syntheticsecret")
           end)

    assert %{"error" => "forbidden"} = Phoenix.ConnTest.json_response(search(denied, "edge.example.net"), 403)

    query = "in:network_config_revisions device_uid:device-cisco_ios"
    assert {:ok, %{"results" => [newest, oldest]}} = SRQL.query(query, %{scope: reader})
    assert {:ok, %{"results" => []}} = SRQL.query(query <> " text:%syntheticsecret%", %{scope: reader})
    assert {:ok, %{"results" => []}} = SRQL.query("in:network_config_revisions text:%syntheticwgkey%", %{scope: reader})

    assert {:ok, %{"results" => []}} =
             SRQL.query("in:network_config_revisions text:%syntheticNtpSecret%", %{scope: reader})

    assert {:ok, %{"results" => []}} =
             SRQL.query("in:network_config_revisions text:%syntheticTacacsKey%", %{scope: reader})

    assert {:ok, %{"results" => []}} =
             SRQL.query("in:network_config_revisions text:%syntheticOspfDigest%", %{scope: reader})

    assert {:ok, %{"results" => []}} =
             SRQL.query("in:network_config_revisions text:%syntheticHsrpText%", %{scope: reader})

    assert {:ok, %{"results" => [_ | _]}} = SRQL.query(query <> " text:%edge.example.net%", %{scope: reader})

    assert {:ok, %{"results" => srql_stanzas}} =
             SRQL.query("in:network_config_stanzas device_uid:device-cisco_ios", %{scope: reader})

    assert srql_stanzas != []

    assert Enum.all?(srql_stanzas, fn row ->
             not String.contains?(row["stanza_key"] || "", "syntheticsecret") and
               not String.contains?(row["parent_stanza_key"] || "", "syntheticsecret")
           end)

    assert {:ok, %{"results" => []}} =
             SRQL.query("in:network_config_stanzas text:%syntheticsecret%", %{scope: reader})

    assert {:ok, %{"results" => []}} =
             SRQL.query("in:network_config_stanzas text:%syntheticwgkey%", %{scope: reader})

    assert {:ok, %{"results" => [asc_first]}} = SRQL.query(query <> " sort:captured_at:asc limit:1", %{scope: reader})
    assert asc_first["id"] == oldest["id"]
    assert asc_first["id"] != newest["id"]
    assert {:error, _} = SRQL.query(query <> " stats:count()", %{scope: reader})
    assert {:error, :forbidden} = SRQL.query(query, %{scope: denied})

    # Startup captures persist facts on their revision without invoking live topology projection.
    parent = self()

    projector = fn uid, rev, facts ->
      send(parent, {:projected, uid, rev.config_kind, length(facts)})
      :ok
    end

    startup_body =
      "hostname edge.example.net\ninterface GigabitEthernet0/1\n ip address 192.0.2.10 255.255.255.0\n no shutdown\n"

    assert {:ok, :created, _startup_rev, [_fact]} =
             Ingest.submit(
               %{
                 device_uid: "device-startup-proj",
                 vendor_syntax: "cisco_ios",
                 source: "chasm",
                 body: startup_body,
                 config_kind: :startup
               },
               projector: projector
             )

    refute_received {:projected, "device-startup-proj", _, _}

    assert {:ok, :created, running_rev, [_fact]} =
             Ingest.submit(
               %{
                 device_uid: "device-startup-proj",
                 vendor_syntax: "cisco_ios",
                 source: "chasm",
                 body: startup_body,
                 config_kind: :running,
                 return_id: "ret-proj-a"
               },
               projector: projector
             )

    assert_received {:projected, "device-startup-proj", :running, 1}

    newer_body =
      "hostname edge.example.net\ninterface GigabitEthernet0/1\n ip address 198.51.100.10 255.255.255.0\n no shutdown\n"

    assert {:ok, :created, newer_rev, [_fact]} =
             Ingest.submit(
               %{
                 device_uid: "device-startup-proj",
                 vendor_syntax: "cisco_ios",
                 source: "chasm",
                 body: newer_body,
                 config_kind: :running,
                 return_id: "ret-proj-b"
               },
               projector: projector
             )

    assert_received {:projected, "device-startup-proj", :running, 1}

    assert {:ok, [latest_comp_before, older_comp_before | _]} =
             Ncm.list_compliance_results(reader, device_uid: "device-startup-proj")

    assert latest_comp_before.revision_id == newer_rev.id
    assert older_comp_before.revision_id == running_rev.id

    # Replaying older capture A after newer capture B must NOT overwrite B's topology or compliance ordering.
    assert {:ok, :unchanged, _} =
             Ingest.submit(
               %{
                 device_uid: "device-startup-proj",
                 vendor_syntax: "cisco_ios",
                 source: "chasm",
                 body: startup_body,
                 config_kind: :running,
                 return_id: "ret-proj-a"
               },
               projector: projector
             )

    refute_received {:projected, "device-startup-proj", _, _}

    assert {:ok, [latest_comp_after, older_comp_after | _]} =
             Ncm.list_compliance_results(reader, device_uid: "device-startup-proj")

    assert latest_comp_after.revision_id == newer_rev.id
    assert older_comp_after.revision_id == running_rev.id
    assert DateTime.compare(older_comp_after.evaluated_at, older_comp_before.evaluated_at) == :eq

    assert {:ok, %{"results" => [srql_latest_comp | _]}} =
             SRQL.query("in:network_config_compliance device_uid:device-startup-proj", %{scope: reader})

    assert srql_latest_comp["revision_id"] == newer_rev.id

    # Rollback A -> B -> A with an extra volatile header computes capture counts against canonical revision A.
    rollback_a_with_volatile = "! Last configuration change at 12:34:56 UTC Mon Jan 1 2027\n" <> startup_body

    assert {:ok, :created, reused_a, _} =
             Ingest.submit(
               %{
                 device_uid: "device-startup-proj",
                 vendor_syntax: "cisco_ios",
                 source: "chasm",
                 body: rollback_a_with_volatile,
                 config_kind: :running,
                 return_id: "ret-proj-a-rollback"
               },
               projector: projector
             )

    assert reused_a.id == running_rev.id
    assert reused_a.body == startup_body

    assert {:ok, [rollback_capture | _]} =
             Ncm.list_captures(reader, device_uid: "device-startup-proj", limit: 1)

    assert rollback_capture.revision_id == running_rev.id
    assert rollback_capture.previous_revision_id == newer_rev.id

    assert {:ok, canonical_diff} = Ncm.diff_revisions(reader, newer_rev.id, running_rev.id)
    assert rollback_capture.lines_added == canonical_diff["lines_added"]
    assert rollback_capture.lines_removed == canonical_diff["lines_removed"]

    # Stanza diff rejects a two-sided miss while keeping one-sided additions/removals and valid parent keys.
    xr_v1 = "router bgp 64496\n address-family ipv4 unicast\n  network 192.0.2.0/24\n !\n!\n"

    xr_v2 =
      "router bgp 64496\n address-family ipv4 unicast\n  network 198.51.100.0/24\n !\n!\ninterface Loopback0\n ipv4 address 192.0.2.1/32\n!\n"

    assert {:ok, :created, xr_rev1, _} =
             submit_backup(%{
               device_uid: "device-xr-stanza-diff",
               vendor_syntax: "cisco_iosxr",
               source: "chasm",
               body: xr_v1,
               config_kind: :running
             })

    assert {:ok, :created, xr_rev2, _} =
             submit_backup(%{
               device_uid: "device-xr-stanza-diff",
               vendor_syntax: "cisco_iosxr",
               source: "chasm",
               body: xr_v2,
               config_kind: :running
             })

    assert {:error, :stanza_not_found} =
             Ncm.diff_revisions(reader, xr_rev1.id, xr_rev2.id,
               stanza_kind: "address_family",
               stanza_key: "ipv4 unicast"
             )

    miss_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.assign(:current_scope, reader)
      |> NcmController.diff(%{
        "from" => xr_rev1.id,
        "to" => xr_rev2.id,
        "stanza_kind" => "address_family",
        "stanza_key" => "ipv4 unicast"
      })

    assert miss_conn.status == 404

    assert {:ok, nested_diff} =
             Ncm.diff_revisions(reader, xr_rev1.id, xr_rev2.id,
               stanza_kind: "address_family",
               parent_stanza_key: "router_bgp:64496",
               stanza_key: "ipv4 unicast"
             )

    assert nested_diff["lines_added"] > 0
    assert nested_diff["lines_removed"] > 0

    assert {:ok, added_diff} =
             Ncm.diff_revisions(reader, xr_rev1.id, xr_rev2.id,
               stanza_kind: "interface",
               stanza_key: "Loopback0"
             )

    assert added_diff["lines_added"] > 0
    assert added_diff["lines_removed"] == 0

    assert {:ok, removed_diff} =
             Ncm.diff_revisions(reader, xr_rev2.id, xr_rev1.id,
               stanza_kind: "interface",
               stanza_key: "Loopback0"
             )

    assert removed_diff["lines_added"] == 0
    assert removed_diff["lines_removed"] > 0

    # Replaying latest capture B still recovers projection.
    assert {:ok, :unchanged, _} =
             Ingest.submit(
               %{
                 device_uid: "device-startup-proj",
                 vendor_syntax: "cisco_ios",
                 source: "chasm",
                 body: newer_body,
                 config_kind: :running,
                 return_id: "ret-proj-b"
               },
               projector: projector
             )

    assert_received {:projected, "device-startup-proj", :running, 1}

    # Re-ingesting with an added volatile header reuses the stored revision and keeps its original stanza line numbers.
    reused_body =
      "! Last configuration change at 12:00:00 UTC Mon Jan 1 2026\n" <>
        "hostname core.example.net\nsnmp-server community syntheticsecret RO\nntp authentication-key 1 md5 syntheticNtpSecret\ntacacs server ISE-1\n key 7 syntheticTacacsKey\ncrypto isakmp key syntheticIkeKey address 192.0.2.20\ncrypto ikev2 keyring KR1\n peer P1\n  address 192.0.2.20\n  pre-shared-key local syntheticIkeV2Key\ninterface GigabitEthernet0/1\n ip ospf message-digest-key 1 md5 7 syntheticOspfDigest\n standby 1 authentication text syntheticHsrpText\n"

    assert {:ok, :unchanged, reused} =
             submit_backup(%{
               device_uid: "device-cisco_ios",
               vendor_syntax: "cisco_ios",
               source: "chasm",
               body: reused_body,
               config_kind: :running
             })

    assert {:ok, stanzas_after} = Ncm.list_stanzas(reader, reused.id)
    assert Enum.any?(stanzas_after, &(&1.line_start == 1 and String.contains?(&1.body, "core.example.net")))
  end

  test "backup canary requires approval, preserves started_at across resume, and enforces cron/vendor/rollback rules" do
    operator = scope("operator", ["ncm.configs.view", "ncm.diagnostics.run"])
    script_only = scope("scripter", ["ncm.configs.view", "ncm.scripts.execute"])
    approver = scope("approver", ["ncm.configs.view", "ncm.configs.restore"])
    admin = scope("admin", ["ncm.configs.view", "ncm.scripts.execute", "ncm.configs.restore"])
    devices = for i <- 1..2, do: %{device_uid: "router-#{i}", host: "192.0.2.#{i}", vendor_syntax: "cisco_ios"}
    attrs = %{kind: :backup, approval_required: true, target_query: "in:devices", canary_count: 1}

    assert {:ok, exec, targets} = Orchestrator.launch_execution(attrs, devices, actor: Ncm.scope_actor(operator))
    assert exec.state == :awaiting_approval

    {:ok, _} = Application.ensure_all_started(:oban)

    start_supervised!(
      {Oban, repo: Repo, prefix: "platform", queues: false, plugins: false, peer: false, notifier: Oban.Notifiers.PG}
    )

    # A cron tick has no caller. It must still find the due canary and park it until approval.
    trigger = AshOban.Info.oban_trigger(NcmExecutionTarget, :advance_due_ncm_targets)
    assert :ok = trigger.scheduler.perform(%Oban.Job{args: %{}})
    assert %{failure: 0} = Oban.drain_queue(queue: :edge, with_safety: false)

    for target <- targets do
      assert %DateTime{} = target.next_run_at

      assert {:ok, %{state: :pending, next_run_at: nil}} =
               NcmExecutionTarget.get_by_id(target.id, actor: SystemActor.system(:test))
    end

    assert {:error, :forbidden} = Ncm.approve_execution(operator, exec.id)
    assert {:ok, active} = Ncm.approve_execution(approver, exec.id)
    assert %DateTime{} = initial_started_at = active.started_at
    assert {:ok, awakened} = NcmExecutionTarget.list_for_execution(exec.id, actor: SystemActor.system(:test))
    assert [%{is_canary: true, next_run_at: %DateTime{}} = canary] = Orchestrator.eligible_targets(awakened, active)

    assert {:ok, executing_target} =
             NcmExecutionTarget.begin_executing(canary, %{return_id: "ncm-started-at-check", attempt_count: 1},
               actor: SystemActor.system(:test)
             )

    assert %DateTime{} = executing_target.started_at
    assert {:ok, %{state: :paused}} = Ncm.pause_execution(operator, exec.id)
    assert :reject = Orchestrator.return_deliverable?("ncm-started-at-check")

    {:ok, paused_target} =
      NcmExecutionTarget.get_by_id(executing_target.id,
        actor: SystemActor.system(:test)
      )

    assert paused_target.return_id == "ncm-started-at-check"
    assert is_nil(paused_target.next_run_at)
    Process.sleep(10)
    assert {:ok, %{state: :running, started_at: resumed_started_at}} = Ncm.resume_execution(operator, exec.id)
    assert DateTime.compare(resumed_started_at, initial_started_at) == :eq
    assert {:ok, %{state: :cancelled}} = Ncm.cancel_execution(operator, exec.id)
    assert {:ok, %{execution: %{state: :cancelled}, targets: settled}} = Ncm.get_execution(operator, exec.id)
    assert [%{state: :failed}, %{state: :failed}] = settled

    assert {:error, _} =
             Profile.create(
               %{name: "bad-cron", target_query: "in:devices", vendor_syntax: "cisco_ios", schedule_cron: "invalid"},
               actor: Ncm.scope_actor(script_only)
             )

    assert {:ok, profile} =
             Profile.create(
               %{
                 name: "mixed-case-vendor",
                 target_query: "in:devices",
                 vendor_syntax: "CISCO_IOS",
                 config_kinds: ["running", "running"],
                 schedule_cron: "0 */6 * * *"
               },
               actor: Ncm.scope_actor(script_only)
             )

    assert profile.vendor_syntax == "cisco_ios"
    assert profile.config_kinds == ["running"]

    assert {:ok, pack} =
             CompliancePack.create(
               %{name: "mixed-case-pack", vendor_syntaxes: ["CISCO_IOS"], rules: []},
               actor: Ncm.scope_actor(approver)
             )

    on_exit(fn -> Ash.destroy!(pack, actor: SystemActor.system(:test)) end)

    assert pack.vendor_syntaxes == ["cisco_ios"]

    assert {:error, _} =
             Ncm.create_compliance_pack(approver, %{
               name: "cisco-eos-mgmt-hardening",
               vendor_syntaxes: ["cisco_ios"],
               rules: [],
               enabled: false
             })

    dup_pack_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.assign(:current_scope, approver)
      |> NcmController.create_compliance_pack(%{
        "name" => "cisco-eos-mgmt-hardening",
        "vendor_syntaxes" => ["cisco_ios"],
        "rules" => [],
        "enabled" => false
      })

    assert dup_pack_conn.status == 422

    assert {:error, %Ash.Error.Forbidden{}} =
             CompliancePack.seed(
               %{name: "cisco-eos-mgmt-hardening", vendor_syntaxes: ["cisco_ios"], rules: []},
               actor: Ncm.scope_actor(approver)
             )

    assert {:ok, packs_after} = Ncm.list_compliance_packs(approver)
    builtin_pack = Enum.find(packs_after, &(&1.name == "cisco-eos-mgmt-hardening"))
    assert builtin_pack.enabled == true
    assert builtin_pack.builtin == true
    assert builtin_pack.rules != []
    assert {:ok, _} = Compliance.seed_builtin_packs()

    assert {:error, _} =
             Script.create(
               %{
                 name: "invalid-ios-rollback",
                 cli_template: "hostname edge01",
                 vendor_syntaxes: ["cisco_ios"],
                 rollback_on_failure: true
               },
               actor: Ncm.scope_actor(admin)
             )

    assert {:error, _} =
             Script.create(
               %{
                 name: "invalid-no-prebackup-rollback",
                 cli_template: "set system host-name edge01",
                 vendor_syntaxes: ["juniper_junos"],
                 pre_backup: false,
                 rollback_on_failure: true
               },
               actor: Ncm.scope_actor(admin)
             )

    assert {:ok, rb_script} =
             Script.create(
               %{
                 name: "rollback-script",
                 cli_template: "set system host-name edge01",
                 vendor_syntaxes: ["JUNIPER_JUNOS"],
                 rollback_on_failure: true,
                 approval_required: false
               },
               actor: Ncm.scope_actor(admin)
             )

    assert rb_script.vendor_syntaxes == ["juniper_junos"]

    junos_dev = %{device_uid: "junos-1", host: "192.0.2.99", vendor_syntax: "juniper_junos"}

    assert {:ok, rb_exec, _} =
             Orchestrator.launch_execution(
               %{kind: :script, script_id: rb_script.id, target_query: "in:devices", rollback_on_failure: true},
               [junos_dev],
               actor: Ncm.scope_actor(admin)
             )

    assert {:error, :forbidden} = Ncm.pause_execution(script_only, rb_exec.id)
    assert {:error, :forbidden} = Ncm.cancel_execution(script_only, rb_exec.id)

    # Zero / negative timeout_seconds rejected on Script and Diagnostic create.
    assert {:error, _} =
             Script.create(
               %{
                 name: "zero-timeout-script",
                 cli_template: "hostname r1",
                 vendor_syntaxes: ["cisco_ios"],
                 timeout_seconds: 0
               },
               actor: Ncm.scope_actor(admin)
             )

    assert {:error, _} =
             Diagnostic.create(
               %{
                 name: "neg-timeout-diag",
                 cli_template: "show version",
                 vendor_syntaxes: ["cisco_ios"],
                 timeout_seconds: -5
               },
               actor: Ncm.scope_actor(operator)
             )

    # Empty due profile evaluation still advances last_run_at.
    empty_now = ~U[2026-12-31 14:00:00Z]

    defmodule EmptyTargetResolverStub do
      @moduledoc false
      def resolve(_defs, _opts), do: {:ok, [%{rows: []}]}
    end

    assert {:ok, 0} =
             ProfileScheduler.run_profile(
               profile,
               empty_now,
               SystemActor.system(:test),
               srql_resolver: EmptyTargetResolverStub
             )

    assert {:ok, refreshed_profile} = Profile.get_by_id(profile.id, actor: SystemActor.system(:test))
    assert DateTime.compare(refreshed_profile.last_run_at, empty_now) == :eq

    # Paused rollback-eligible script failure checkpoints :rolling_back with next_run_at: nil for resume.
    {:ok, _, rev, facts} =
      submit_backup(%{
        device_uid: "junos-1",
        vendor_syntax: "juniper_junos",
        source: "chasm",
        body: "system {\n  host-name junos-1;\n}\n",
        config_kind: :running
      })

    {:ok, pre_rev, _} = {:ok, rev, facts}
    assert {:ok, %{targets: [rb_target]}} = Ncm.get_execution(admin, rb_exec.id)

    {:ok, rb_exec_target} =
      NcmExecutionTarget.begin_executing(
        rb_target,
        %{
          pre_revision_id: pre_rev.id,
          return_id: "ncm-paused-rb-fail",
          attempt_count: 1,
          metadata: %{"expected_operation" => "script", "config_kind" => "running"}
        },
        actor: SystemActor.system(:test)
      )

    assert {:ok, %{state: :paused}} = Ncm.pause_execution(admin, rb_exec.id)

    assert :ok =
             Orchestrator.handle_relay_result(
               %{
                 "return_id" => rb_exec_target.return_id,
                 "device_uid" => "junos-1",
                 "operation" => "script",
                 "vendor_syntax" => "juniper_junos",
                 "config_kind" => "running",
                 "status" => "failed",
                 "error" => "commit_error"
               },
               actor: SystemActor.system(:test)
             )

    assert {:ok, %{state: :rolling_back, next_run_at: nil}} =
             NcmExecutionTarget.get_by_id(rb_exec_target.id, actor: SystemActor.system(:test))

    # Permanent dispatch failure on the last target atomically finalizes the parent execution.
    assert {:ok, perm_exec, [perm_target]} =
             Orchestrator.launch_execution(
               %{kind: :backup, approval_required: false, target_query: "in:devices", canary_count: 0},
               [%{device_uid: "perm-fail-1", host: "192.0.2.200", vendor_syntax: "cisco_ios"}],
               actor: Ncm.scope_actor(operator)
             )

    assert {:ok, %{state: :failed}} =
             TargetDispatcher.start_initial_phase(
               perm_exec,
               perm_target,
               actor: SystemActor.system(:test),
               assignment_resolver: fn _ -> {:error, :no_ncm_addon_assignment} end
             )

    assert {:ok, %{state: :failed}} = NcmExecution.get_by_id(perm_exec.id, actor: SystemActor.system(:test))

    # Dispatched command expires_at_unix is bounded by attempt_deadline - timeout_seconds.
    assert {:ok, exp_exec, [exp_target]} =
             Orchestrator.launch_execution(
               %{kind: :backup, approval_required: false, target_query: "in:devices", canary_count: 0},
               [%{device_uid: "exp-bound-1", host: "192.0.2.201", vendor_syntax: "cisco_ios"}],
               actor: Ncm.scope_actor(operator)
             )

    test_pid = self()

    assert {:ok, dispatched} =
             TargetDispatcher.start_initial_phase(
               exp_exec,
               exp_target,
               actor: SystemActor.system(:test),
               assignment_resolver: fn _ ->
                 {:ok,
                  %{
                    agent_id: "agent-01",
                    addon_instance: Ecto.UUID.generate(),
                    envelope_key_b64: Base.encode64(:binary.copy(<<0x44>>, 32))
                  }}
               end,
               rules_loader: fn _ ->
                 {:ok,
                  [
                    %NetworkCredentialRule{
                      id: Ecto.UUID.generate(),
                      enabled: true,
                      priority: 1,
                      provider: "ncm",
                      auth_method: "username_password",
                      purpose: "ncm_backup",
                      allowed_ports: [22],
                      scope_type: :agent,
                      scope_value: "agent-01",
                      secret_id: "sec-1",
                      ssh_host_key_policy: :known_hosts
                    }
                  ]}
               end,
               target_matcher: fn _, _ -> true end,
               secret_resolver: fn _, _ ->
                 {:ok,
                  %{
                    secret: %NetworkCredentialSecret{username: "netops"},
                    value: Jason.encode!(%{"password" => Ecto.UUID.generate()})
                  }}
               end,
               dispatcher: fn _agent, _inst, cmd, _opts ->
                 send(test_pid, {:dispatched_cmd, cmd})
                 :ok
               end
             )

    assert_received {:dispatched_cmd, cmd}
    {:ok, deadline_dt, _} = DateTime.from_iso8601(dispatched.metadata["attempt_deadline_at"])
    assert cmd.expires_at_unix + cmd.timeout_seconds == DateTime.to_unix(deadline_dt)

    # Pre-publication permanent dispatch failure on :executing must NOT trigger rollback.
    assert {:ok, pre_pub_exec, [pre_pub_target]} =
             Orchestrator.launch_execution(
               %{kind: :script, script_id: rb_script.id, target_query: "in:devices", rollback_on_failure: true},
               [junos_dev],
               actor: Ncm.scope_actor(admin)
             )

    {:ok, pre_pub_executing} =
      NcmExecutionTarget.begin_executing(
        pre_pub_target,
        %{
          pre_revision_id: pre_rev.id,
          return_id: "ncm-pre-pub-fail",
          attempt_count: 1,
          metadata: %{"expected_operation" => "script", "config_kind" => "running"}
        },
        actor: SystemActor.system(:test)
      )

    assert {:ok, %{state: :failed}} =
             TargetDispatcher.maybe_dispatch_current_phase(
               pre_pub_exec,
               pre_pub_executing,
               actor: SystemActor.system(:test),
               assignment_resolver: fn _ ->
                 {:ok,
                  %{
                    agent_id: "agent-01",
                    addon_instance: Ecto.UUID.generate(),
                    envelope_key_b64: Base.encode64(:binary.copy(<<0x44>>, 32))
                  }}
               end,
               rules_loader: fn _ ->
                 {:ok,
                  [
                    %NetworkCredentialRule{
                      id: Ecto.UUID.generate(),
                      enabled: true,
                      priority: 1,
                      provider: "ncm",
                      auth_method: "username_password",
                      purpose: "ncm_config",
                      allowed_ports: [22],
                      scope_type: :agent,
                      scope_value: "agent-01",
                      secret_id: "sec-1",
                      ssh_host_key_policy: :known_hosts
                    }
                  ]}
               end,
               target_matcher: fn _, _ -> true end,
               secret_resolver: fn _, _ ->
                 {:ok,
                  %{
                    secret: %NetworkCredentialSecret{username: "netops"},
                    value: Jason.encode!(%{"password" => Ecto.UUID.generate()})
                  }}
               end,
               dispatcher: fn _agent, _inst, _cmd, _opts -> {:error, :payload_too_large} end
             )

    assert {:ok, %{state: :failed}} = NcmExecution.get_by_id(pre_pub_exec.id, actor: SystemActor.system(:test))

    # Indeterminate publish timeout on attempt 1 followed by pre-pub permanent failure on attempt 2 triggers rollback.
    assert {:ok, uncertain_exec, [uncertain_target]} =
             Orchestrator.launch_execution(
               %{kind: :script, script_id: rb_script.id, target_query: "in:devices", rollback_on_failure: true},
               [junos_dev],
               actor: Ncm.scope_actor(admin)
             )

    {:ok, uncertain_executing} =
      NcmExecutionTarget.begin_executing(
        uncertain_target,
        %{
          pre_revision_id: pre_rev.id,
          return_id: "ncm-uncertain-pub",
          attempt_count: 1,
          metadata: %{"expected_operation" => "script", "config_kind" => "running", "phase_attempt" => 0}
        },
        actor: SystemActor.system(:test)
      )

    dispatch_opts = [
      actor: SystemActor.system(:test),
      assignment_resolver: fn _ ->
        {:ok,
         %{
           agent_id: "agent-01",
           addon_instance: Ecto.UUID.generate(),
           envelope_key_b64: Base.encode64(:binary.copy(<<0x44>>, 32))
         }}
      end,
      rules_loader: fn _ ->
        {:ok,
         [
           %NetworkCredentialRule{
             id: Ecto.UUID.generate(),
             enabled: true,
             priority: 1,
             provider: "ncm",
             auth_method: "username_password",
             purpose: "ncm_config",
             allowed_ports: [22],
             scope_type: :agent,
             scope_value: "agent-01",
             secret_id: "sec-1",
             ssh_host_key_policy: :known_hosts
           }
         ]}
      end,
      target_matcher: fn _, _ -> true end,
      secret_resolver: fn _, _ ->
        {:ok,
         %{
           secret: %NetworkCredentialSecret{username: "netops"},
           value: Jason.encode!(%{"password" => Ecto.UUID.generate()})
         }}
      end
    ]

    assert {:error, :timeout} =
             TargetDispatcher.maybe_dispatch_current_phase(
               uncertain_exec,
               uncertain_executing,
               Keyword.put(dispatch_opts, :dispatcher, fn _, _, _, _ -> {:error, :timeout} end)
             )

    {:ok, after_timeout} =
      NcmExecutionTarget.get_by_id(uncertain_executing.id, actor: SystemActor.system(:test))

    assert after_timeout.metadata["maybe_dispatched_return_id"] == "ncm-uncertain-pub"
    assert is_binary(after_timeout.metadata["attempt_deadline_at"])
    {:ok, preserved_deadline, _} = DateTime.from_iso8601(after_timeout.metadata["attempt_deadline_at"])
    assert DateTime.compare(after_timeout.next_run_at, preserved_deadline) != :lt

    test_pid = self()

    # Before the preserved execution deadline expires, retry must NOT overlap or trigger rollback.
    assert {:ok, %{state: :executing}} =
             TargetDispatcher.maybe_dispatch_current_phase(
               uncertain_exec,
               after_timeout,
               Keyword.put(dispatch_opts, :dispatcher, fn _, _, cmd, _ ->
                 send(test_pid, {:premature_dispatch, cmd.operation})
                 :ok
               end)
             )

    refute_received {:premature_dispatch, _}

    # Once the preserved deadline has elapsed, a pre-pub permanent failure triggers rollback.
    expired_meta =
      Map.put(
        after_timeout.metadata,
        "attempt_deadline_at",
        DateTime.to_iso8601(DateTime.shift(DateTime.utc_now(), second: -10))
      )

    {:ok, after_deadline} =
      NcmExecutionTarget.record_dispatch(
        after_timeout,
        %{metadata: expired_meta, next_run_at: DateTime.shift(DateTime.utc_now(), second: -10)},
        actor: SystemActor.system(:test)
      )

    {:ok, fail_once} = Agent.start_link(fn -> true end)

    fail_first_then_allow_rules = fn actor ->
      if Agent.get_and_update(fail_once, fn flag -> {flag, false} end) do
        {:error, :credential_rule_disabled}
      else
        Keyword.fetch!(dispatch_opts, :rules_loader).(actor)
      end
    end

    assert {:ok, %{state: :rolling_back}} =
             TargetDispatcher.maybe_dispatch_current_phase(
               uncertain_exec,
               after_deadline,
               dispatch_opts
               |> Keyword.put(:rules_loader, fail_first_then_allow_rules)
               |> Keyword.put(:dispatcher, fn _, _, cmd, _ ->
                 send(test_pid, {:uncertain_dispatched, cmd.operation})
                 :ok
               end)
             )

    Agent.stop(fail_once)
    assert_received {:uncertain_dispatched, "rollback"}

    # A 3rd (final) indeterminate PubAck timeout must also preserve its execution window before rollback.
    assert {:ok, third_exec, [third_target]} =
             Orchestrator.launch_execution(
               %{kind: :script, script_id: rb_script.id, target_query: "in:devices", rollback_on_failure: true},
               [junos_dev],
               actor: Ncm.scope_actor(admin)
             )

    {:ok, third_executing} =
      NcmExecutionTarget.begin_executing(
        third_target,
        %{
          pre_revision_id: pre_rev.id,
          return_id: "ncm-third-timeout",
          attempt_count: 1,
          metadata: %{
            "expected_operation" => "script",
            "config_kind" => "running",
            "phase_attempt" => 2
          }
        },
        actor: SystemActor.system(:test)
      )

    assert {:error, :timeout} =
             TargetDispatcher.maybe_dispatch_current_phase(
               third_exec,
               third_executing,
               Keyword.put(dispatch_opts, :dispatcher, fn _, _, _, _ -> {:error, :timeout} end)
             )

    {:ok, after_third_timeout} =
      NcmExecutionTarget.get_by_id(third_executing.id, actor: SystemActor.system(:test))

    assert after_third_timeout.state == :executing
    assert after_third_timeout.metadata["phase_attempt"] == 3
    assert is_binary(after_third_timeout.metadata["attempt_deadline_at"])

    assert {:ok, %{state: :executing}} =
             TargetDispatcher.maybe_dispatch_current_phase(
               third_exec,
               after_third_timeout,
               Keyword.put(dispatch_opts, :dispatcher, fn _, _, cmd, _ ->
                 send(test_pid, {:third_premature_dispatch, cmd.operation})
                 :ok
               end)
             )

    refute_received {:third_premature_dispatch, _}

    third_expired_meta =
      Map.put(
        after_third_timeout.metadata,
        "attempt_deadline_at",
        DateTime.to_iso8601(DateTime.shift(DateTime.utc_now(), second: -10))
      )

    {:ok, after_third_deadline} =
      NcmExecutionTarget.record_dispatch(
        after_third_timeout,
        %{metadata: third_expired_meta, next_run_at: DateTime.shift(DateTime.utc_now(), second: -10)},
        actor: SystemActor.system(:test)
      )

    assert {:ok, %{state: :rolling_back}} =
             TargetDispatcher.maybe_dispatch_current_phase(
               third_exec,
               after_third_deadline,
               Keyword.put(dispatch_opts, :dispatcher, fn _, _, cmd, _ ->
                 send(test_pid, {:third_expired_dispatched, cmd.operation})
                 :ok
               end)
             )

    assert_received {:third_expired_dispatched, "rollback"}

    # Cross-kind template IDs are rejected at the shared launch boundary and through HTTP NcmController.
    assert {:error, {:unsupported_option_for_kind, :backup, :script_id}} =
             Orchestrator.launch_execution(
               %{kind: :backup, script_id: rb_script.id, target_query: "in:devices"},
               [junos_dev],
               actor: Ncm.scope_actor(operator)
             )

    assert {:error, {:unsupported_option_for_kind, :script, :diagnostic_id}} =
             Orchestrator.launch_execution(
               %{
                 kind: :script,
                 script_id: rb_script.id,
                 diagnostic_id: Ash.UUIDv7.generate(),
                 target_query: "in:devices"
               },
               [junos_dev],
               actor: Ncm.scope_actor(admin)
             )

    for {kind, caller} <- [{"backup", operator}, {"script", admin}, {"diagnostic", operator}] do
      cross_kind_conn =
        Phoenix.ConnTest.build_conn()
        |> Plug.Conn.assign(:current_scope, caller)
        |> NcmController.create_execution(%{
          "kind" => kind,
          "restore_revision_id" => pre_rev.id,
          "devices" => [%{"device_uid" => "junos-1"}]
        })

      assert %{"error" => err} = Phoenix.ConnTest.json_response(cross_kind_conn, 422)
      assert err =~ "unsupported_option_for_kind"
      assert err =~ "restore_revision_id"
    end

    # Ordered credential fallback advances from device rule to agent rule and audits both success and exhaustion.
    dev_rule = %NetworkCredentialRule{
      id: Ash.UUIDv7.generate(),
      name: "fb-device",
      enabled: true,
      priority: 100,
      provider: "ncm",
      auth_method: "username_password",
      purpose: "ncm_backup",
      allowed_ports: [22],
      scope_type: :device,
      scope_value: "fb-router-1",
      secret_id: "sec-fb-1",
      ssh_host_key_policy: :known_hosts
    }

    agent_rule = %NetworkCredentialRule{
      id: Ash.UUIDv7.generate(),
      name: "fb-agent",
      enabled: true,
      priority: 5,
      provider: "ncm",
      auth_method: "username_password",
      purpose: "ncm_backup",
      allowed_ports: [22],
      scope_type: :agent,
      scope_value: "agent-01",
      secret_id: "sec-fb-2",
      ssh_host_key_policy: :known_hosts
    }

    fb_opts = [
      actor: SystemActor.system(:test),
      projector: fn _uid, _rev, _facts -> :ok end,
      assignment_resolver: Keyword.fetch!(dispatch_opts, :assignment_resolver),
      target_matcher: fn _, _ -> true end,
      rules_loader: fn _ -> {:ok, [agent_rule, dev_rule]} end,
      secret_resolver: fn sid, _ ->
        {:ok,
         %{
           secret: %NetworkCredentialSecret{username: "u-" <> sid},
           value: Jason.encode!(%{"password" => "pw-" <> sid})
         }}
      end,
      dispatcher: fn _agent, _inst, cmd, _opts ->
        send(test_pid, {:fb_dispatched, cmd.return_id})
        :ok
      end
    ]

    assert {:ok, fb_exec, [fb_target]} =
             Orchestrator.launch_execution(
               %{kind: :backup, approval_required: false, target_query: "in:devices", canary_count: 0},
               [%{device_uid: "fb-router-1", host: "192.0.2.210", vendor_syntax: "cisco_ios"}],
               actor: Ncm.scope_actor(operator)
             )

    assert {:ok, fb_started} = TargetDispatcher.start_initial_phase(fb_exec, fb_target, fb_opts)
    assert fb_started.metadata["credential_rule_id"] == dev_rule.id
    assert fb_started.metadata["credential_remaining_fallbacks"] == 1
    assert_received {:fb_dispatched, first_rid}

    # Checkpoint persistence error during fallback propagates so reconciliation retries without terminating.
    viewer_actor = %{id: Ash.UUIDv7.generate(), role: :viewer, permissions: MapSet.new(["ncm.configs.view"])}

    assert {:error, _} =
             Orchestrator.handle_relay_result(
               %{
                 "return_id" => first_rid,
                 "device_uid" => "fb-router-1",
                 "operation" => "backup",
                 "vendor_syntax" => "cisco_ios",
                 "config_kind" => "running",
                 "status" => "failed",
                 "error" => "ssh_auth_failed: unable to authenticate"
               },
               Keyword.put(fb_opts, :actor, viewer_actor)
             )

    assert {:ok, %{state: :executing}} =
             NcmExecutionTarget.get_by_id(fb_started.id, actor: SystemActor.system(:test))

    assert :ok =
             Orchestrator.handle_relay_result(
               %{
                 "return_id" => first_rid,
                 "device_uid" => "fb-router-1",
                 "operation" => "backup",
                 "vendor_syntax" => "cisco_ios",
                 "config_kind" => "running",
                 "status" => "failed",
                 "error" => "ssh_auth_failed: unable to authenticate"
               },
               fb_opts
             )

    assert_received {:fb_dispatched, second_rid}
    assert second_rid != first_rid
    assert {:ok, fb_after} = NcmExecutionTarget.get_by_id(fb_started.id, actor: SystemActor.system(:test))
    assert fb_after.metadata["credential_rule_id"] == agent_rule.id
    assert fb_after.metadata["tried_credential_rule_ids"] == [dev_rule.id]

    assert :ok =
             Orchestrator.handle_relay_result(
               %{
                 "return_id" => second_rid,
                 "device_uid" => "fb-router-1",
                 "operation" => "backup",
                 "vendor_syntax" => "cisco_ios",
                 "config_kind" => "running",
                 "status" => "succeeded",
                 "body" => "hostname fb-router-1\nend\n"
               },
               fb_opts
             )

    assert {:ok, fb_completed} = NcmExecutionTarget.get_by_id(fb_started.id, actor: SystemActor.system(:test))
    assert fb_completed.state == :completed

    assert [
             %{"rule_id" => dev_id_1, "status" => "failed"},
             %{"rule_id" => agent_id_1, "status" => "succeeded"}
           ] =
             Enum.map(fb_completed.metadata["credential_attempts"], &Map.take(&1, ["rule_id", "status"]))

    assert dev_id_1 == dev_rule.id
    assert agent_id_1 == agent_rule.id

    # Exhausted fallback records both failed attempts before marking the target failed.
    assert {:ok, exh_exec, [exh_target]} =
             Orchestrator.launch_execution(
               %{kind: :backup, approval_required: false, target_query: "in:devices", canary_count: 0},
               [%{device_uid: "fb-router-1", host: "192.0.2.210", vendor_syntax: "cisco_ios"}],
               actor: Ncm.scope_actor(operator)
             )

    assert {:ok, exh_started} = TargetDispatcher.start_initial_phase(exh_exec, exh_target, fb_opts)
    assert_received {:fb_dispatched, exh_rid1}

    assert :ok =
             Orchestrator.handle_relay_result(
               %{
                 "return_id" => exh_rid1,
                 "device_uid" => "fb-router-1",
                 "operation" => "backup",
                 "vendor_syntax" => "cisco_ios",
                 "config_kind" => "running",
                 "status" => "failed",
                 "error" => "ssh_auth_failed: bad primary"
               },
               fb_opts
             )

    assert_received {:fb_dispatched, exh_rid2}

    assert :ok =
             Orchestrator.handle_relay_result(
               %{
                 "return_id" => exh_rid2,
                 "device_uid" => "fb-router-1",
                 "operation" => "backup",
                 "vendor_syntax" => "cisco_ios",
                 "config_kind" => "running",
                 "status" => "failed",
                 "error" => "enable_auth_failed: bad fallback"
               },
               fb_opts
             )

    assert {:ok, exh_failed} = NcmExecutionTarget.get_by_id(exh_started.id, actor: SystemActor.system(:test))
    assert exh_failed.state == :failed

    assert [
             %{"rule_id" => dev_id_2, "status" => "failed"},
             %{"rule_id" => agent_id_2, "status" => "failed"}
           ] =
             Enum.map(exh_failed.metadata["credential_attempts"], &Map.take(&1, ["rule_id", "status"]))

    assert dev_id_2 == dev_rule.id
    assert agent_id_2 == agent_rule.id

    # Device credential override rolls back secret creation atomically if rule creation fails.
    cred_mgr = scope("cred-mgr", ["settings.credentials.manage"])

    override_attrs = %{
      "name" => "atomic-override-router-1",
      "purpose" => "ncm_config",
      "auth_method" => "username_password",
      "username" => "netops",
      "password" => Ash.UUIDv7.generate(),
      "enable_password" => Ash.UUIDv7.generate()
    }

    assert {:error, :simulated_rule_failure} =
             Ncm.create_device_credential_override(
               cred_mgr,
               "sr:atomic-1",
               override_attrs,
               rule_creator: fn _attrs, _opts -> {:error, :simulated_rule_failure} end
             )

    assert {:ok, created_override} =
             Ncm.create_device_credential_override(cred_mgr, "sr:atomic-1", override_attrs)

    assert created_override.name == "atomic-override-router-1"
    assert created_override.has_enable_password == true

    # Crash after record_dispatch on final attempt (before dispatched_return_id is recorded) triggers rollback.
    assert {:ok, crash_exec, [crash_target]} =
             Orchestrator.launch_execution(
               %{kind: :script, script_id: rb_script.id, target_query: "in:devices", rollback_on_failure: true},
               [junos_dev],
               actor: Ncm.scope_actor(admin)
             )

    {:ok, crash_executing} =
      NcmExecutionTarget.begin_executing(
        crash_target,
        %{
          pre_revision_id: pre_rev.id,
          return_id: "ncm-crash-final-attempt",
          attempt_count: 1,
          metadata: %{
            "expected_operation" => "script",
            "config_kind" => "running",
            "phase_attempt" => 3,
            "maybe_dispatched_return_id" => "ncm-crash-final-attempt"
          }
        },
        actor: SystemActor.system(:test)
      )

    assert {:ok, %{state: :rolling_back}} =
             TargetDispatcher.maybe_dispatch_current_phase(
               crash_exec,
               crash_executing,
               Keyword.put(dispatch_opts, :dispatcher, fn _, _, cmd, _ ->
                 send(test_pid, {:crash_dispatched, cmd.operation})
                 :ok
               end)
             )

    assert_received {:crash_dispatched, "rollback"}

    # Rollback preflight checks the full serialized rollback command including sealed SSH key material.
    near_limit_junos =
      "system {\n  host-name junos-1;\n  /* " <>
        Base.encode64(:crypto.strong_rand_bytes(40_500)) <>
        " */\n}\n"

    gzip_b64_bytes = near_limit_junos |> :zlib.gzip() |> Base.encode64() |> byte_size()
    assert gzip_b64_bytes > 52_000 and gzip_b64_bytes < 56 * 1024

    large_key_pem =
      "-----BEGIN " <>
        "OPENSSH PRIVATE KEY-----\n" <>
        Base.encode64(:crypto.strong_rand_bytes(11_000)) <>
        "\n-----END " <>
        "OPENSSH PRIVATE KEY-----\n"

    assert {:ok, rb_size_exec, [rb_size_target]} =
             Orchestrator.launch_execution(
               %{kind: :script, script_id: rb_script.id, target_query: "in:devices", rollback_on_failure: true},
               [junos_dev],
               actor: Ncm.scope_actor(admin)
             )

    {:ok, rb_size_pre} =
      NcmExecutionTarget.begin_pre_backup(
        rb_size_target,
        %{
          return_id: "ncm-rb-preflight-large-key",
          attempt_count: 1,
          metadata: %{"expected_operation" => "backup", "config_kind" => "running"}
        },
        actor: SystemActor.system(:test)
      )

    preflight_base_opts = [
      actor: SystemActor.system(:test),
      projector: fn _uid, _rev, _facts -> :ok end,
      assignment_resolver: fn _ ->
        {:ok,
         %{
           agent_id: "agent-01",
           addon_instance: Ecto.UUID.generate(),
           envelope_key_b64: Base.encode64(:binary.copy(<<0x55>>, 32))
         }}
      end,
      rules_loader: fn _ ->
        {:ok,
         [
           %NetworkCredentialRule{
             id: Ecto.UUID.generate(),
             enabled: true,
             priority: 1,
             provider: "ncm",
             auth_method: "ssh_private_key",
             purpose: "ncm_config",
             allowed_ports: [22],
             scope_type: :agent,
             scope_value: "agent-01",
             secret_id: "sec-key-1",
             ssh_host_key_policy: :known_hosts
           }
         ]}
      end,
      target_matcher: fn _, _ -> true end,
      dispatcher: fn _agent, _inst, cmd, _opts ->
        send(test_pid, {:preflight_dispatched, cmd.operation})
        :ok
      end
    ]

    assert :ok =
             Orchestrator.handle_relay_result(
               %{
                 "return_id" => rb_size_pre.return_id,
                 "device_uid" => "junos-1",
                 "operation" => "backup",
                 "vendor_syntax" => "juniper_junos",
                 "config_kind" => "running",
                 "status" => "succeeded",
                 "body" => near_limit_junos
               },
               Keyword.put(preflight_base_opts, :secret_resolver, fn _, _ ->
                 {:ok,
                  %{
                    secret: %NetworkCredentialSecret{username: "netops"},
                    value: Jason.encode!(%{"private_key_pem" => large_key_pem})
                  }}
               end)
             )

    refute_received {:preflight_dispatched, _}

    assert {:ok, %{state: :failed, last_error: "rollback_payload_too_large", pre_revision_id: pre_id}} =
             NcmExecutionTarget.get_by_id(rb_size_pre.id, actor: SystemActor.system(:test))

    assert is_binary(pre_id)
    assert {:ok, %{state: :failed}} = NcmExecution.get_by_id(rb_size_exec.id, actor: SystemActor.system(:test))

    assert {:ok, rb_fit_exec, [rb_fit_target]} =
             Orchestrator.launch_execution(
               %{kind: :script, script_id: rb_script.id, target_query: "in:devices", rollback_on_failure: true},
               [junos_dev],
               actor: Ncm.scope_actor(admin)
             )

    {:ok, rb_fit_pre} =
      NcmExecutionTarget.begin_pre_backup(
        rb_fit_target,
        %{
          return_id: "ncm-rb-preflight-small-key",
          attempt_count: 1,
          metadata: %{"expected_operation" => "backup", "config_kind" => "running"}
        },
        actor: SystemActor.system(:test)
      )

    small_key_pem =
      "-----BEGIN " <>
        "OPENSSH PRIVATE KEY-----\nsynth-small-key\n-----END " <>
        "OPENSSH PRIVATE KEY-----\n"

    assert :ok =
             Orchestrator.handle_relay_result(
               %{
                 "return_id" => rb_fit_pre.return_id,
                 "device_uid" => "junos-1",
                 "operation" => "backup",
                 "vendor_syntax" => "juniper_junos",
                 "config_kind" => "running",
                 "status" => "succeeded",
                 "body" => near_limit_junos
               },
               Keyword.put(preflight_base_opts, :secret_resolver, fn _, _ ->
                 {:ok,
                  %{
                    secret: %NetworkCredentialSecret{username: "netops"},
                    value: Jason.encode!(%{"private_key_pem" => small_key_pem})
                  }}
               end)
             )

    assert_received {:preflight_dispatched, "script"}

    assert {:ok, %{state: :executing}} =
             NcmExecutionTarget.get_by_id(rb_fit_pre.id, actor: SystemActor.system(:test))

    assert {:ok, %{state: :running}} = NcmExecution.get_by_id(rb_fit_exec.id, actor: SystemActor.system(:test))

    # Empty successful backup body settles as a failed phase (:ok for +ACK), while empty diagnostic still completes.
    assert {:ok, empty_bk_exec, [empty_bk_target]} =
             Orchestrator.launch_execution(
               %{kind: :backup, approval_required: false, target_query: "in:devices", canary_count: 0},
               [%{device_uid: "empty-bk-1", host: "192.0.2.202", vendor_syntax: "cisco_ios"}],
               actor: Ncm.scope_actor(operator)
             )

    {:ok, empty_bk_exec_target} =
      NcmExecutionTarget.begin_executing(
        empty_bk_target,
        %{
          return_id: "ncm-empty-bk",
          attempt_count: 1,
          metadata: %{"expected_operation" => "backup", "config_kind" => "running"}
        },
        actor: SystemActor.system(:test)
      )

    assert :ok =
             Orchestrator.handle_relay_result(
               %{
                 "return_id" => empty_bk_exec_target.return_id,
                 "device_uid" => "empty-bk-1",
                 "operation" => "backup",
                 "vendor_syntax" => "cisco_ios",
                 "config_kind" => "running",
                 "status" => "succeeded",
                 "body" => ""
               },
               actor: SystemActor.system(:test)
             )

    assert {:ok, %{state: :failed, last_error: "empty_backup_body"}} =
             NcmExecutionTarget.get_by_id(empty_bk_exec_target.id, actor: SystemActor.system(:test))
  end

  test "JetStream stores one copy of a retried backup command", %{dir: dir} do
    ExposureBroker.with_broker(dir <> "/broker", fn conn, _ ->
      stream = %{name: "ADDON_RETURNS", subjects: ["addons.returns.>"], storage: "memory"}
      assert %{"config" => _} = ExposureBroker.request(conn, "$JS.API.STREAM.CREATE.ADDON_RETURNS", stream)
      id = Orchestrator.deterministic_return_id(Ecto.UUID.generate(), "router-1", :pre_backup)

      for _ <- 1..2 do
        assert :ok = ReturnDispatcher.dispatch("agent-01", "ncm-01", %{return_id: id, kind: "backup"})
      end

      assert %{"state" => %{"messages" => 1}} = ExposureBroker.request(conn, "$JS.API.STREAM.INFO.ADDON_RETURNS", %{})

      # Verify RelayConsumer never prematurely +ACKs a same-sequence redelivery and -NAKs on handler failure.
      rec_stream = %{name: "ADDON_RECORDS", subjects: ["addons.records.>"], storage: "memory"}
      assert %{"config" => _} = ExposureBroker.request(conn, "$JS.API.STREAM.CREATE.ADDON_RECORDS", rec_stream)
      {:ok, sub} = Gnat.sub(conn, self(), "$JS.ACK.ADDON_RECORDS.>")

      consumer_name = :"ncm_relay_test_#{System.unique_integer([:positive])}"

      pid =
        start_supervised!(
          {RelayConsumer,
           name: consumer_name,
           assignment_verifier: fn "agent-01", "inst-01" -> :ok end,
           handler: fn _result -> {:error, :transient_db_failure} end}
        )

      # Wait until RelayConsumer finishes :connect so state.conn is populated.
      Enum.reduce_while(1..40, nil, fn _, _ ->
        case :sys.get_state(pid).conn do
          nil ->
            Process.sleep(25)
            {:cont, nil}

          _conn ->
            {:halt, :ok}
        end
      end)

      body = "hostname edge01\ninterface Eth1\n"
      part0 = binary_part(body, 0, 16)
      part1 = binary_part(body, 16, byte_size(body) - 16)
      sha = :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)

      base_frame = %{
        "schema" => "serviceradar.ncm_record.v1",
        "return_id" => "ncm-redeliv-1",
        "operation" => "backup",
        "device_uid" => "sr:edge01",
        "config_kind" => "running",
        "vendor_syntax" => "cisco_ios",
        "status" => "succeeded",
        "total_chunks" => 2,
        "total_bytes" => byte_size(body),
        "total_sha256" => sha
      }

      headers = [{"sr-agent-id", "agent-01"}, {"sr-addon-instance", "inst-01"}]
      ack0_d1 = "$JS.ACK.ADDON_RECORDS.serviceradar-ncm-records.1.42.100.1700000000.1"
      ack0_d2 = "$JS.ACK.ADDON_RECORDS.serviceradar-ncm-records.2.42.101.1700000060.1"
      ack1_d1 = "$JS.ACK.ADDON_RECORDS.serviceradar-ncm-records.1.43.102.1700000061.0"

      chunk0_json = Jason.encode!(Map.merge(base_frame, %{"chunk_index" => 0, "data_b64" => Base.encode64(part0)}))
      chunk1_json = Jason.encode!(Map.merge(base_frame, %{"chunk_index" => 1, "data_b64" => Base.encode64(part1)}))

      send(pid, {:msg, %{body: chunk0_json, reply_to: ack0_d1, headers: headers}})
      send(pid, {:msg, %{body: chunk0_json, reply_to: ack0_d2, headers: headers}})
      _ = :sys.get_state(pid)

      refute_receive {:msg, %{topic: ^ack0_d1, body: "+ACK"}}, 150
      refute_receive {:msg, %{topic: ^ack0_d2, body: "+ACK"}}, 50

      send(pid, {:msg, %{body: chunk1_json, reply_to: ack1_d1, headers: headers}})
      _ = :sys.get_state(pid)

      assert_receive {:msg, %{topic: ^ack0_d2, body: "-NAK"}}, 500
      assert_receive {:msg, %{topic: ^ack1_d1, body: "-NAK"}}, 500
      refute_receive {:msg, %{topic: ^ack0_d1, body: "+ACK"}}, 50

      # Connection drop + reconnect invalidates prior progress timer generation so stale timers cannot multiply loops.
      ack_progress = "$JS.ACK.ADDON_RECORDS.serviceradar-ncm-records.1.44.103.1700000062.1"
      send(pid, {:msg, %{body: chunk0_json, reply_to: ack_progress, headers: headers}})
      st1 = :sys.get_state(pid)
      assert is_reference(st1.progress_timer)
      assert is_reference(st1.conn_ref)

      send(pid, {:DOWN, st1.conn_ref, :process, st1.conn, :closed})
      st_down = :sys.get_state(pid)
      assert is_nil(st_down.conn)
      assert is_nil(st_down.progress_timer)
      assert st_down.conn_gen > st1.conn_gen

      send(pid, :reconnect)

      st2 =
        Enum.reduce_while(1..40, nil, fn _, _ ->
          s = :sys.get_state(pid)

          if is_nil(s.conn) do
            Process.sleep(25)
            {:cont, nil}
          else
            {:halt, s}
          end
        end)

      assert st2.conn_gen > st_down.conn_gen
      timer_before_stale = st2.progress_timer

      send(pid, {:progress, st1.conn_gen})
      assert :sys.get_state(pid).progress_timer == timer_before_stale
      refute_receive {:msg, %{topic: ^ack_progress, body: "+WPI"}}, 100

      send(pid, {:progress, st2.conn_gen})
      assert_receive {:msg, %{topic: ^ack_progress, body: "+WPI"}}, 500
      assert :sys.get_state(pid).progress_timer != timer_before_stale
      :ok = Gnat.unsub(conn, sub)
    end)
  end

  # These backups have no interface facts to project into Dgraph.
  defp submit_backup(attrs) do
    Ingest.submit(attrs, projector: fn _uid, _revision, _facts -> :ok end)
  end

  defp scope(name, permissions) do
    %Scope{
      user: %{id: Ecto.UUID.generate(), role: :viewer, email: "#{name}@example.net"},
      permissions: MapSet.new(permissions)
    }
  end

  defp search(scope, query) do
    Phoenix.ConnTest.build_conn()
    |> Plug.Conn.assign(:current_scope, scope)
    |> NcmController.search(%{"q" => query, "target" => "stanzas"})
  end

  # The Linux executor runs as root. PostgreSQL requires an unprivileged user.
  # Use a private Unix socket and the pinned CNPG image's non-glibc dependencies.
  defp start_postgres(dir) do
    run("tar", ["-xf", "../../docker/images/cnpg_postgresql_18_rootfs.tar", "-C", dir, "--no-same-owner"])
    run("chown", ["nobody", dir])
    File.mkdir!(dir <> "/deps")

    for path <-
          Path.wildcard(dir <> "/usr/lib/x86_64-linux-gnu/lib{uring*,icu*,ldap*,lber*,pq*,xml*,xslt*,ssl*,crypto*}.so*") do
      File.ln_s!(path, dir <> "/deps/" <> Path.basename(path))
    end

    pg = fn tool, args ->
      run("setpriv", [
        "--reuid=nobody",
        "--regid=nogroup",
        "--clear-groups",
        "env",
        "LD_LIBRARY_PATH=" <> dir <> "/deps",
        dir <> "/usr/lib/postgresql/18/bin/" <> tool | args
      ])
    end

    pg.("initdb", ["-D", dir <> "/data", "-U", "postgres", "--locale=C", "-E", "UTF8"])
    pg.("pg_ctl", ["-D", dir <> "/data", "-l", dir <> "/log", "-o", "-k #{dir} -h ''", "-w", "start"])
    on_exit(fn -> pg.("pg_ctl", ["-D", dir <> "/data", "-m", "immediate", "-w", "stop"]) end)
  end

  defp run(cmd, args) do
    {out, status} = System.cmd(cmd, args, stderr_to_stdout: true)
    assert status == 0, "#{cmd} failed (#{status}) #{out}"
    out
  end
end

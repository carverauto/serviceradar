defmodule ServiceRadar.NetworkConfig.CuePackSrpackTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.CueEvalPool
  alias ServiceRadar.NetworkConfig.CuePack
  alias ServiceRadar.NetworkConfig.CuePackArchive
  alias ServiceRadar.NetworkConfig.CuePackSeeder
  alias ServiceRadar.NetworkConfig.DeviceIrSnapshot
  alias ServiceRadar.NetworkConfig.Downparser
  alias ServiceRadar.NetworkConfig.IrProjector
  alias ServiceRadar.NetworkConfig.Revision

  setup do
    pool = start_supervised!({CueEvalPool, name: nil, advertise: false, pool_size: 1})
    {:ok, defs} = CuePackSeeder.builtin_pack_definitions()
    ios = Enum.find(defs, &(&1.vendor_syntax == "cisco_ios"))
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    trusted_keys = %{"ncm-test-key-1" => Base.encode64(pub)}
    {:ok, pool: pool, ios: ios, priv: priv, trusted_keys: trusted_keys}
  end

  test "imports valid Ed25519-signed .srpack archive and validates CUE bundle", %{
    pool: pool,
    ios: ios,
    priv: priv,
    trusted_keys: trusted_keys
  } do
    files = Map.merge(%{"manifest.json" => ios.manifest}, ios.cue_sources)

    assert {:ok, built} =
             CuePackArchive.build_srpack(files, signing_key: priv, key_id: "ncm-test-key-1")

    assert {:ok, attrs} =
             CuePackArchive.import_srpack(
               built.archive_bytes,
               built.signature,
               trusted_keys,
               evaluator: fn b, o -> CueEvalPool.validate_pack(b, Keyword.put(o, :pool, pool)) end
             )

    assert attrs.pack_id == ios.pack_id
    assert attrs.signature_verified == true
    assert attrs.signer_key_id == "ncm-test-key-1"
    assert attrs.metadata["archive_sha256"] == built.archive_sha256
  end

  test "rejects tampered archive, untrusted signer, manifest identity mismatch, and forbidden CUE imports even when signed",
       %{
         pool: pool,
         ios: ios,
         priv: priv,
         trusted_keys: trusted_keys
       } do
    files = Map.merge(%{"manifest.json" => ios.manifest}, ios.cue_sources)
    {:ok, built} = CuePackArchive.build_srpack(files, signing_key: priv, key_id: "ncm-test-key-1")

    assert {:error, :untrusted_signer} =
             CuePackArchive.import_srpack(built.archive_bytes, built.signature, %{})

    tampered = built.archive_bytes <> <<0>>

    assert {:error, _reason} =
             CuePackArchive.import_srpack(tampered, built.signature, trusted_keys)

    mismatched_manifest = Map.put(ios.manifest, "id", "io.serviceradar.ncm.spoofed-id")

    {:ok, spoofed_built} =
      CuePackArchive.build_srpack(
        Map.merge(%{"manifest.json" => mismatched_manifest}, ios.cue_sources),
        signing_key: priv,
        key_id: "ncm-test-key-1"
      )

    assert {:error, {:cue_eval_error, _, _}} =
             CuePackArchive.import_srpack(
               spoofed_built.archive_bytes,
               spoofed_built.signature,
               trusted_keys,
               evaluator: fn b, o -> CueEvalPool.validate_pack(b, Keyword.put(o, :pool, pool)) end
             )

    evil_cue = """
    package pack
    import "tool/exec"
    #Pack: { meta: { pack_id: "io.serviceradar.ncm.evil", version: "1.0.0", vendor_syntax: "cisco_ios", syntax_family: "indent", egress_format: "cli" } }
    """

    {:ok, evil_built} =
      CuePackArchive.build_srpack(
        %{"manifest.json" => ios.manifest, "pack.cue" => evil_cue},
        signing_key: priv,
        key_id: "ncm-test-key-1"
      )

    assert {:error, {:cue_import_forbidden, _, _}} =
             CuePackArchive.import_srpack(
               evil_built.archive_bytes,
               evil_built.signature,
               trusted_keys,
               evaluator: fn b, o -> CueEvalPool.validate_pack(b, Keyword.put(o, :pool, pool)) end
             )
  end

  test "enforces Ed25519 signature verification and rejects caller-supplied privilege fields at CuePack resource boundary",
       %{pool: pool, ios: ios, priv: priv, trusted_keys: trusted_keys} do
    assert {:error, :non_cue_or_unsafe_pack_file} =
             CuePackArchive.build_srpack(
               Map.merge(
                 %{
                   "manifest.json" => ios.manifest,
                   "cue.mod/module.cue" => "module: \"evil.example.net\""
                 },
                 ios.cue_sources
               )
             )

    assert {:error, :non_cue_or_unsafe_pack_file} =
             CuePackArchive.build_srpack(
               Map.merge(
                 %{
                   "manifest.json" => ios.manifest,
                   "schema/device_config.cue" => "package schema"
                 },
                 ios.cue_sources
               )
             )

    {:ok, built} =
      CuePackArchive.build_srpack(
        Map.merge(%{"manifest.json" => ios.manifest}, ios.cue_sources),
        signing_key: priv,
        key_id: "ncm-test-key-1"
      )

    manager_actor = %{id: Ash.UUIDv7.generate(), role: :admin}
    system_actor = SystemActor.system(:cue_pack_seeder)
    eval_fn = fn b, o -> CueEvalPool.validate_pack(b, Keyword.put(o, :pool, pool)) end
    ctx = %{cue_evaluator: eval_fn, trusted_keys: trusted_keys}

    # Valid signed archive passes :create and derives trusted provenance fields.
    ok_cs =
      Ash.Changeset.for_create(
        CuePack,
        :create,
        %{archive_bytes: built.archive_bytes, upload_signature: built.signature},
        actor: manager_actor,
        context: ctx
      )

    assert ok_cs.valid?
    assert Ash.Changeset.get_attribute(ok_cs, :signature_verified) == true
    assert Ash.Changeset.get_attribute(ok_cs, :builtin) == false
    assert Ash.Changeset.get_attribute(ok_cs, :active) == false
    assert Ash.Changeset.get_attribute(ok_cs, :signer_key_id) == "ncm-test-key-1"

    # Untrusted signer fails closed at the resource boundary.
    untrusted_cs =
      Ash.Changeset.for_create(
        CuePack,
        :create,
        %{archive_bytes: built.archive_bytes, upload_signature: built.signature},
        actor: manager_actor,
        context: %{cue_evaluator: eval_fn, trusted_keys: %{}}
      )

    refute untrusted_cs.valid?

    # Caller-supplied privileged fields are rejected on public :create.
    for {key, val} <- [
          signature_verified: true,
          builtin: true,
          active: true,
          signer_key_id: "forged",
          signature: %{},
          content_hash: String.duplicate("a", 64)
        ] do
      forged_cs =
        Ash.Changeset.for_create(
          CuePack,
          :create,
          Map.put(
            %{archive_bytes: built.archive_bytes, upload_signature: built.signature},
            key,
            val
          ),
          actor: manager_actor,
          context: ctx
        )

      refute forged_cs.valid?, "expected #{key} to be rejected on public :create"
    end

    # Custom evaluator rejection still fails closed.
    fail_cs =
      Ash.Changeset.for_create(
        CuePack,
        :create,
        %{archive_bytes: built.archive_bytes, upload_signature: built.signature},
        actor: manager_actor,
        context: %{
          cue_evaluator: fn _, _ -> {:error, :custom_eval_rejection} end,
          trusted_keys: trusted_keys
        }
      )

    refute fail_cs.valid?

    # Unsigned :seed is restricted to trusted system actors only (not pack managers).
    refute Ash.can?({CuePack, :seed}, manager_actor)
    assert Ash.can?({CuePack, :seed}, system_actor)

    # :activate rejects unverified non-builtin packs.
    unverified_pack = %CuePack{
      id: Ash.UUIDv7.generate(),
      name: ios.name,
      pack_id: ios.pack_id,
      version: ios.version,
      vendor_syntax: ios.vendor_syntax,
      syntax_family: ios.syntax_family,
      egress_format: ios.egress_format,
      cue_sources: ios.cue_sources,
      manifest: ios.manifest,
      content_hash: ios.content_hash,
      signature_verified: false,
      builtin: false,
      active: false,
      enabled: true
    }

    bad_activate_cs =
      Ash.Changeset.for_update(unverified_pack, :activate, %{},
        actor: manager_actor,
        context: ctx
      )

    refute bad_activate_cs.valid?
  end

  test "R103: builds, verifies, creates, and projects AST through a custom non-allowlisted vendor .srpack",
       %{pool: pool, priv: priv, trusted_keys: trusted_keys} do
    vyos_manifest = %{
      "pack_format_version" => 1,
      "pack_kind" => "ncm_cue_pack",
      "id" => "io.serviceradar.ncm.vyos-custom",
      "name" => "vyos-custom-ir-v1",
      "version" => "1.0.0",
      "vendor_syntax" => "vyos",
      "syntax_family" => "indent",
      "egress_format" => "cli"
    }

    vyos_cue = """
    package pack

    import (
    \t"list"
    \t"strings"
    \t"serviceradar.dev/ncm/schema"
    )

    #Pack: schema.#PackContract & {
    \tmeta: {
    \t\tpack_id:       "io.serviceradar.ncm.vyos-custom"
    \t\tversion:       "1.0.0"
    \t\tvendor_syntax: "vyos"
    \t\tsyntax_family: "indent"
    \t\tegress_format: "cli"
    \t}
    \tingest: {
    \t\tinput_ast: _
    \t\tcontext:   _
    \t\tlet _hosts = list.Concat([for n in input_ast.root.children if n.tag == "hostname" {[for k, v in n.attrs if k == "args" {strings.TrimSpace(v)}]}])
    \t\tlet _unm = [for n in input_ast.root.children if n.tag != "hostname" {path: n.path, tag: n.tag, line_span: n.line_span, raw: n.raw}]
    \t\toutput: {
    \t\t\tir: {
    \t\t\t\tschema_version: "1"
    \t\t\t\tmetadata: {
    \t\t\t\t\tif len(_hosts) > 0 {hostname: _hosts[0]}
    \t\t\t\t\tvendor_syntax:              context.vendor_syntax
    \t\t\t\t\tsyntax_family:              "indent"
    \t\t\t\t\tincludes_implicit_defaults: context.includes_implicit_defaults
    \t\t\t\t}
    \t\t\t\tunmodeled_stanzas: _unm
    \t\t\t}
    \t\t\tunmodeled_stanzas:     _unm
    \t\t\texternal_dependencies: []
    \t\t\tfindings:              []
    \t\t}
    \t}
    \tconstraints: {input_ir: _, context: _, findings: [], cve_rules: []}
    \tcve_rules: []
    \tunify: {
    \t\tobserved_ir:           _
    \t\tdesired_ir:            _
    \t\tmerged_ir:             observed_ir & desired_ir
    \t\texternal_dependencies: []
    \t}
    \trender: {
    \t\tdesired:       _
    \t\tobserved:      _
    \t\ttarget_format: "cli"
    \t\tlet _cmds = [for k, h in desired.metadata if k == "hostname" {"set system host-name \(h)"}]
    \t\tcommands:     _cmds
    \t\tpayload_text: strings.Join(_cmds, "\\n")
    \t\tpayload_json: null
    \t}
    }
    """

    assert {:ok, built} =
             CuePackArchive.build_srpack(
               %{"manifest.json" => vyos_manifest, "pack.cue" => vyos_cue},
               signing_key: priv,
               key_id: "ncm-test-key-1"
             )

    manager_actor = %{id: Ash.UUIDv7.generate(), role: :admin}
    eval_fn = fn b, o -> CueEvalPool.validate_pack(b, Keyword.put(o, :pool, pool)) end

    cs =
      Ash.Changeset.for_create(
        CuePack,
        :create,
        %{archive_bytes: built.archive_bytes, upload_signature: built.signature},
        actor: manager_actor,
        context: %{cue_evaluator: eval_fn, trusted_keys: trusted_keys}
      )

    assert cs.valid?, "expected custom vyos pack changeset valid: #{inspect(cs.errors)}"
    assert Ash.Changeset.get_attribute(cs, :vendor_syntax) == "vyos"
    assert Ash.Changeset.get_attribute(cs, :signature_verified) == true

    cue_sources = Ash.Changeset.get_attribute(cs, :cue_sources)
    bundle = CuePack.bundle_files(cue_sources)

    {:ok, ast} = Downparser.parse_to_ast("hostname vy01.example.net\nservice ssh\n", :indent)

    assert {:ok, projected} =
             CueEvalPool.project_ast(
               bundle,
               ast,
               %{
                 "device_uid" => "sr:vy01",
                 "vendor_syntax" => "vyos",
                 "config_kind" => "running"
               },
               pool: pool
             )

    assert projected["ir"]["metadata"]["hostname"] == "vy01.example.net"
    assert projected["ir"]["metadata"]["vendor_syntax"] == "vyos"
    assert Enum.any?(projected["unmodeled_stanzas"], &(&1["tag"] == "service"))
  end

  test "projects custom brace-syntax .srpack via IrProjector without explicit syntax_family and enforces list-removal guard",
       %{pool: pool, priv: priv, trusted_keys: trusted_keys} do
    acme_manifest = %{
      "pack_format_version" => 1,
      "pack_kind" => "ncm_cue_pack",
      "id" => "io.serviceradar.ncm.acme-custom-nos",
      "name" => "acme-custom-nos-ir-v1",
      "version" => "1.0.0",
      "vendor_syntax" => "acme_custom_nos",
      "syntax_family" => "brace",
      "egress_format" => "cli"
    }

    acme_cue = """
    package pack

    import (
    \t"strings"
    \t"serviceradar.dev/ncm/schema"
    )

    #Pack: schema.#PackContract & {
    \tmeta: {
    \t\tpack_id:       "io.serviceradar.ncm.acme-custom-nos"
    \t\tversion:       "1.0.0"
    \t\tvendor_syntax: "acme_custom_nos"
    \t\tsyntax_family: "brace"
    \t\tegress_format: "cli"
    \t}
    \tingest: {
    \t\tinput_ast: _
    \t\tcontext:   _
    \t\tlet _sys = [for n in input_ast.root.children if n.tag == "system" {n}]
    \t\tlet _hostsFlat = [for s in _sys for c in s.children if c.tag == "host-name" for k, v in c.attrs if k == "value" {strings.TrimSpace(v)}]
    \t\tlet _ntpsFlat = [for s in _sys for c in s.children if c.tag == "ntp" for srv in c.children if srv.tag == "server" for k, v in srv.attrs if k == "value" {strings.TrimSpace(v)}]
    \t\tlet _unm = [for n in input_ast.root.children if n.tag != "system" {path: n.path, tag: n.tag, line_span: n.line_span, raw: n.raw}]
    \t\toutput: {
    \t\t\tir: {
    \t\t\t\tschema_version: "1"
    \t\t\t\tmetadata: {
    \t\t\t\t\tif len(_hostsFlat) > 0 {hostname: _hostsFlat[0]}
    \t\t\t\t\tvendor_syntax:              context.vendor_syntax
    \t\t\t\t\tsyntax_family:              "brace"
    \t\t\t\t\tincludes_implicit_defaults: context.includes_implicit_defaults
    \t\t\t\t}
    \t\t\t\tservices: {
    \t\t\t\t\tif len(_ntpsFlat) > 0 {ntp: servers: _ntpsFlat}
    \t\t\t\t}
    \t\t\t\tunmodeled_stanzas: _unm
    \t\t\t}
    \t\t\tunmodeled_stanzas:     _unm
    \t\t\texternal_dependencies: []
    \t\t\tfindings:              []
    \t\t}
    \t}
    \tconstraints: {input_ir: _, context: _, findings: [], cve_rules: []}
    \tcve_rules: []
    \tunify: {
    \t\tobserved_ir:           _
    \t\tdesired_ir:            _
    \t\tmerged_ir:             observed_ir & desired_ir
    \t\texternal_dependencies: []
    \t}
    \trender: {
    \t\tdesired:       _
    \t\tobserved:      _
    \t\ttarget_format: "cli"
    \t\tlet _cmds = [for k, h in desired.metadata if k == "hostname" {"system host-name \(h)"}]
    \t\tcommands:     _cmds
    \t\tpayload_text: strings.Join(_cmds, "\\n")
    \t\tpayload_json: null
    \t}
    }
    """

    {:ok, built} =
      CuePackArchive.build_srpack(
        %{"manifest.json" => acme_manifest, "pack.cue" => acme_cue},
        signing_key: priv,
        key_id: "ncm-test-key-1"
      )

    manager_actor = %{id: Ash.UUIDv7.generate(), role: :admin}
    eval_fn = fn b, o -> CueEvalPool.validate_pack(b, Keyword.put(o, :pool, pool)) end

    cs =
      Ash.Changeset.for_create(
        CuePack,
        :create,
        %{archive_bytes: built.archive_bytes, upload_signature: built.signature},
        actor: manager_actor,
        context: %{cue_evaluator: eval_fn, trusted_keys: trusted_keys}
      )

    assert cs.valid?, "expected acme_custom_nos changeset valid: #{inspect(cs.errors)}"
    {:ok, applied_pack} = Ash.Changeset.apply_attributes(cs)
    pack = %{applied_pack | id: Ash.UUIDv7.generate(), active: true}

    brace_body = """
    system {
        host-name acme01.example.net;
        ntp {
            server 198.51.100.10;
        }
    }
    interfaces {
        eth0 {
            description uplink;
        }
    }
    """

    assert IrProjector.infer_syntax_family("acme_custom_nos", brace_body) == "brace"

    rev = %Revision{
      id: Ash.UUIDv7.generate(),
      device_uid: "sr:acme01",
      source: "ncm-chasm",
      config_kind: :running,
      config_format: "cli_text",
      vendor_syntax: "acme_custom_nos",
      content_hash: :sha256 |> :crypto.hash(brace_body) |> Base.encode16(case: :lower),
      body: brace_body,
      includes_implicit_defaults: false
    }

    loader = fn "acme_custom_nos", "brace" -> {:ok, pack} end

    assert {:ok, :projected, snap} =
             IrProjector.project_revision(rev,
               pool: pool,
               pack_loader: loader,
               snapshot_lookup: fn _, _, _ -> {:ok, nil} end,
               snapshot_writer: fn attrs ->
                 {:ok, struct(DeviceIrSnapshot, Map.put(attrs, :id, Ash.UUIDv7.generate()))}
               end
             )

    assert snap.vendor_syntax == "acme_custom_nos"
    assert snap.syntax_family == "brace"
    assert snap.ir_json["metadata"]["hostname"] == "acme01.example.net"
    assert snap.ir_json["services"]["ntp"]["servers"] == ["198.51.100.10"]
    assert Enum.any?(snap.unmodeled_stanzas, &(&1["tag"] == "interfaces"))

    emptied_ntp = put_in(snap.ir_json, ["services", "ntp", "servers"], [])

    assert {:error, {:unsupported_list_removal, "services.ntp.servers"}} =
             IrProjector.render_egress(emptied_ntp, snap.ir_json,
               pool: pool,
               vendor_syntax: "acme_custom_nos",
               syntax_family: "brace",
               pack_loader: loader
             )
  end
end

package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"testing"
	"unicode/utf8"
)

const testModuleCue = `module: "serviceradar.dev/ncm"
language: {
	version: "v0.18.0"
}
`

const testSchemaCue = `package schema

#LineSpan: { start_line: int & >=1, end_line: int & >=1 }
#UnmodeledStanza: { path: [...string], tag: string, line_span: #LineSpan, raw: string }
#ACLEntry: { seq?: int, action: "permit" | "deny" | "remark", protocol?: string, src?: string, dst?: string, dst_port?: string, raw?: string, line_span?: #LineSpan }
#PrefixListEntry: { seq?: int, action: "permit" | "deny", prefix: string, ge?: int, le?: int, line_span?: #LineSpan }
#ExternalDependency: { id: string, kind: "idp_credential" | "gateway_tls" | "radius_auth" | "tacacs_auth" | "vault_secret" | "bgp_peer" | "dns_ntp" | "http_api", target: string, port?: int & >=1 & <=65535, vrf?: string, severity: *"critical" | "warning" | "info", probe_plugin?: string, ir_paths: [...string] }
#CveRule: { cve_id: string, title: string, severity: "critical" | "high" | "medium" | "low", requires_implicit_defaults: bool | *false, vulnerable_when_path: string, mitigated_description: string, affected_ports?: [...int] }
#HygieneFinding: { rule_id: string, severity: "critical" | "high" | "medium" | "low" | "info", status: "pass" | "fail", ir_path: string, message: string, remediation?: string }
#CveRuleEval: { cve_id: string, vulnerable: bool, requires_implicit_defaults: bool, ir_path?: string, line_span?: #LineSpan, message?: string }
#ConfigNode: { path: [...string], tag: string, attrs: [string]: string, line_span: #LineSpan, children: [...#ConfigNode], raw: string }
#ConfigAST: { parser_version: "config_ast_v1", syntax_family: "indent" | "brace" | "set" | "xml" | "json_ietf", content_hash: string, node_count: int, root: #ConfigNode }
#IngestContext: { device_uid: string, vendor_syntax: string, config_kind: "running" | "startup", includes_implicit_defaults: bool | *false }
#PolicyContext: { includes_implicit_defaults: bool | *false }

#DeviceConfig: {
	schema_version: "1"
	metadata: { hostname?: string, vendor_syntax: string, syntax_family: "indent" | "brace" | "set" | "xml" | "json_ietf", includes_implicit_defaults: bool | *false }
	acls?: [...{ name: string, family: "ipv4" | "ipv6" | "l2", entries: [...#ACLEntry] }]
	services?: { telnet?: {enabled: bool}, http_server?: {enabled: bool}, ntp?: {servers?: [...string]} }
	unmodeled_stanzas?: [...#UnmodeledStanza]
	...
}

#PackContract: {
	meta: { pack_id: string, version: string, vendor_syntax: string, syntax_family: "indent" | "brace" | "set" | "xml" | "json_ietf", egress_format: "cli" | "xml" | "json_ietf" }
	ingest: {
		input_ast: #ConfigAST
		context:   #IngestContext
		output: { ir: #DeviceConfig, unmodeled_stanzas: [...#UnmodeledStanza], external_dependencies: [...#ExternalDependency], findings: [...#HygieneFinding] }
	}
	constraints: { input_ir: #DeviceConfig, context: #PolicyContext, findings: [...#HygieneFinding], cve_rules: [...#CveRuleEval] }
	cve_rules: [...#CveRule]
	unify: { observed_ir: #DeviceConfig, desired_ir: #DeviceConfig, merged_ir: #DeviceConfig, external_dependencies: [...#ExternalDependency] }
	render: { desired: #DeviceConfig, observed: #DeviceConfig, target_format: "cli" | "xml" | "json_ietf", payload_text: string, payload_json: _ | *null, commands: [...string] }
}
`

const testPackCue = `package pack

import (
	"list"
	"strings"
	"serviceradar.dev/ncm/schema"
)

#Pack: schema.#PackContract & {
	meta: { pack_id: "io.serviceradar.ncm.cisco-ios", version: "1.0.0", vendor_syntax: "cisco_ios", syntax_family: "indent", egress_format: "cli" }
	ingest: {
		input_ast: _
		context:   _
		let _children = input_ast.root.children
		let _aclEntries = [
			for n in _children if n.tag == "access-list" {
				seq:    10
				action: *"permit" | string
				if strings.Contains(n.raw, "deny") { action: "deny" }
				src: "192.0.2.0/24", raw: n.raw, line_span: n.line_span
			},
		]
		let _unmodeled = [
			for n in _children if n.tag != "access-list" && n.tag != "hostname" && n.tag != "ntp" {
				path: n.path, tag: n.tag, line_span: n.line_span, raw: n.raw
			},
		]
		output: {
			ir: {
				schema_version: "1"
				metadata: { hostname: "edge-rtr-01.example.net", vendor_syntax: context.vendor_syntax, syntax_family: "indent", includes_implicit_defaults: context.includes_implicit_defaults }
				acls: [{ name: "EDGE_IN", family: "ipv4", entries: _aclEntries }]
				services: { telnet: enabled: false, http_server: enabled: false, ntp: servers: ["198.51.100.10"] }
				unmodeled_stanzas: _unmodeled
			}
			unmodeled_stanzas: _unmodeled
			external_dependencies: [{ id: "ntp-198.51.100.10", kind: "dns_ntp", target: "198.51.100.10", port: 123, severity: "warning", probe_plugin: "io.serviceradar.preflight-ntp-probe", ir_paths: ["services.ntp.servers[0]"] }]
			findings: []
		}
	}
	constraints: {
		input_ir: _
		context:  _
		let _httpList = list.Concat([for k, svc in input_ir if k == "services" {[for k2, hs in svc if k2 == "http_server" {hs.enabled}]}])
		let _httpOn = [if len(_httpList) > 0 {_httpList[0]}, false][0]
		findings: [{
			rule_id: "ncm.hygiene.http_server_disabled", severity: "high", ir_path: "services.http_server.enabled"
			if _httpOn { status: "fail", message: "Plaintext HTTP server is enabled", remediation: "Run no ip http server" }
			if !_httpOn { status: "pass", message: "Plaintext HTTP server is disabled" }
		}]
		cve_rules: []
	}
	cve_rules: [{ cve_id: "CVE-2023-20198", title: "IOS XE Web UI Privilege Escalation", severity: "critical", requires_implicit_defaults: true, vulnerable_when_path: "services.http_server.enabled", mitigated_description: "HTTP server disabled", affected_ports: [80, 443] }]
	unify: {
		observed_ir: _
		desired_ir:  _
		merged_ir: {
			schema_version: desired_ir.schema_version
			metadata:       observed_ir.metadata & desired_ir.metadata
			for k, v in desired_ir if k == "acls" { acls: v }
		}
		external_dependencies: [{ id: "ntp-primary", kind: "dns_ntp", target: "198.51.100.10", port: 123, severity: "warning", ir_paths: ["services.ntp.servers"] }]
	}
	render: {
		desired: _, observed: _, target_format: "cli"
		let _aclLines = list.Concat([
			for k, acls in desired if k == "acls" {
				list.Concat([for acl in acls { [for e in acl.entries { "ip access-list extended \(acl.name) \(e.action) \(e.src)" }] }])
			},
		])
		commands: _aclLines, payload_text: strings.Join(_aclLines, "\n"), payload_json: null
	}
}
`

func testPackFiles(packCue string) map[string]string {
	return map[string]string{"cue.mod/module.cue": testModuleCue, "schema/device_config.cue": testSchemaCue, "pack.cue": packCue}
}

func syntheticAST() map[string]any {
	return map[string]any{
		"parser_version": "config_ast_v1",
		"syntax_family":  "indent",
		"content_hash":   strings.Repeat("a", 64),
		"node_count":     4,
		"root": map[string]any{
			"path": []any{}, "tag": "root", "attrs": map[string]any{},
			"line_span": map[string]any{"start_line": 1, "end_line": 4}, "raw": "",
			"children": []any{
				map[string]any{"path": []any{"access-list 101"}, "tag": "access-list", "attrs": map[string]any{}, "line_span": map[string]any{"start_line": 1, "end_line": 1}, "children": []any{}, "raw": "access-list 101 deny ip 192.0.2.0 0.0.0.255 any"},
				map[string]any{"path": []any{"access-list 101"}, "tag": "access-list", "attrs": map[string]any{}, "line_span": map[string]any{"start_line": 2, "end_line": 2}, "children": []any{}, "raw": "access-list 101 permit ip 198.51.100.0 0.0.0.255 any"},
				map[string]any{"path": []any{"banner motd"}, "tag": "banner", "attrs": map[string]any{}, "line_span": map[string]any{"start_line": 3, "end_line": 3}, "children": []any{}, "raw": "banner motd ^Authorized access only^"},
			},
		},
	}
}

func mustMarshalRaw(t *testing.T, v any) json.RawMessage {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatalf("marshal params: %v", err)
	}
	return b
}

func TestEvaluatorAllMethodsAndOrderedACL(t *testing.T) {
	ev := newEvaluator()
	files := testPackFiles(testPackCue)

	healthRes, _, err := ev.handle(Request{ID: "1", Method: "health"})
	if err != nil {
		t.Fatalf("health failed: %v", err)
	}
	if healthMap := healthRes.(map[string]any); healthMap["status"] != "ok" || healthMap["cue_version"] == "" {
		t.Fatalf("unexpected health response: %#v", healthMap)
	}

	valRes, _, err := ev.handle(Request{
		ID:     "2",
		Method: "validate_pack",
		Params: mustMarshalRaw(t, map[string]any{
			"pack_files":    files,
			"pack_id":       "io.serviceradar.ncm.cisco-ios",
			"version":       "1.0.0",
			"syntax_family": "indent",
			"vendor_syntax": "cisco_ios",
			"egress_format": "cli",
		}),
	})
	if err != nil || valRes.(map[string]any)["valid"] != true {
		t.Fatalf("validate_pack failed: res=%#v err=%v", valRes, err)
	}

	projRes, _, err := ev.handle(Request{
		ID:     "3",
		Method: "project_ast",
		Params: mustMarshalRaw(t, map[string]any{
			"pack_files": files,
			"ast":        syntheticAST(),
			"context":    map[string]any{"device_uid": "dev-synthetic-1", "vendor_syntax": "cisco_ios", "config_kind": "running", "includes_implicit_defaults": true},
		}),
	})
	if err != nil {
		t.Fatalf("project_ast failed: %v", err)
	}
	projMap := projRes.(map[string]any)
	ir := projMap["ir"].(map[string]any)
	entries := ir["acls"].([]any)[0].(map[string]any)["entries"].([]any)
	if len(entries) != 2 || entries[0].(map[string]any)["action"] != "deny" || entries[1].(map[string]any)["action"] != "permit" {
		t.Fatalf("ACL ordering not preserved: %#v", entries)
	}
	if unmodeled := projMap["unmodeled_stanzas"].([]map[string]any); len(unmodeled) != 1 || unmodeled[0]["tag"] != "banner" {
		t.Fatalf("expected 1 unmodeled banner stanza, got %#v", unmodeled)
	}

	irWithHTTP := map[string]any{
		"schema_version": "1",
		"metadata":       map[string]any{"hostname": "edge-rtr-01.example.net", "vendor_syntax": "cisco_ios", "syntax_family": "indent"},
		"services":       map[string]any{"http_server": map[string]any{"enabled": true}},
	}
	polRes, _, err := ev.handle(Request{
		ID:     "4",
		Method: "evaluate_policy",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": files, "ir": irWithHTTP, "context": map[string]any{"includes_implicit_defaults": true}}),
	})
	if err != nil || polRes.(map[string]any)["passed"] != false {
		t.Fatalf("expected policy failure when http_server enabled: res=%#v err=%v", polRes, err)
	}

	desiredIR := map[string]any{
		"schema_version": "1",
		"metadata":       map[string]any{"hostname": "edge-rtr-01.example.net", "vendor_syntax": "cisco_ios", "syntax_family": "indent"},
		"acls": []any{map[string]any{
			"name": "EDGE_IN", "family": "ipv4",
			"entries": []any{
				map[string]any{"seq": 10, "action": "permit", "src": "198.51.100.0/24"},
				map[string]any{"seq": 20, "action": "deny", "src": "192.0.2.0/24"},
			},
		}},
	}
	diffRes, _, err := ev.handle(Request{
		ID:     "5a",
		Method: "unify_diff",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": files, "observed_ir": ir, "desired_ir": desiredIR}),
	})
	if err != nil {
		t.Fatalf("unify_diff failed: %v", err)
	}
	diffMap := diffRes.(map[string]any)
	if diffMap["conflict"] != false || len(diffMap["changed_paths"].([]string)) == 0 {
		t.Fatalf("unexpected unify_diff result: %#v", diffMap)
	}
	for _, op := range diffMap["semantic_diff"].([]map[string]any) {
		if op["op"] == "remove" {
			t.Fatalf("partial desired_ir must not report remove ops for omitted observed fields: %#v", diffMap["semantic_diff"])
		}
	}

	conflictDesired := map[string]any{
		"schema_version": "1",
		"metadata":       map[string]any{"hostname": "other-host.example.net", "vendor_syntax": "cisco_ios", "syntax_family": "indent"},
	}
	conflictRes, _, err := ev.handle(Request{
		ID:     "5b",
		Method: "unify_diff",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": files, "observed_ir": ir, "desired_ir": conflictDesired}),
	})
	if err != nil || conflictRes.(map[string]any)["conflict"] != true {
		t.Fatalf("expected lattice conflict: res=%#v err=%v", conflictRes, err)
	}

	renRes, _, err := ev.handle(Request{
		ID:     "6-cli",
		Method: "render_egress",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": files, "desired_ir": desiredIR, "observed_ir": ir, "target_format": "cli"}),
	})
	if err != nil {
		t.Fatalf("render_egress cli failed: %v", err)
	}
	wantCLI := "ip access-list extended EDGE_IN permit 198.51.100.0/24\nip access-list extended EDGE_IN deny 192.0.2.0/24"
	if renMap := renRes.(map[string]any); renMap["target_format"] != "cli" || renMap["payload_text"] != wantCLI {
		t.Fatalf("format cli mismatch: %#v", renMap)
	}

	if _, _, err := ev.handle(Request{
		ID:     "6-xml-reject",
		Method: "render_egress",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": files, "desired_ir": desiredIR, "observed_ir": ir, "target_format": "xml"}),
	}); err == nil {
		t.Fatalf("expected unsupported target_format xml to fail closed")
	}
}

func TestValidatePackRejectsStubContractAndManifestIdentityMismatches(t *testing.T) {
	ev := newEvaluator()
	stubPack := `package pack
import "serviceradar.dev/ncm/schema"
#Pack: schema.#PackContract & {
	meta: { pack_id: "io.serviceradar.ncm.stub", version: "1.0.0", vendor_syntax: "cisco_ios", syntax_family: "indent", egress_format: "cli" }
}
`
	if _, _, err := ev.handle(Request{
		ID:     "stub",
		Method: "validate_pack",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": testPackFiles(stubPack)}),
	}); err == nil {
		t.Fatalf("expected stub pack with no concrete transforms to fail validate_pack")
	}

	files := testPackFiles(testPackCue)
	for name, override := range map[string]map[string]any{
		"pack_id_mismatch":       {"pack_files": files, "pack_id": "io.serviceradar.ncm.other"},
		"version_mismatch":       {"pack_files": files, "version": "2.0.0"},
		"egress_format_mismatch": {"pack_files": files, "egress_format": "xml"},
	} {
		t.Run(name, func(t *testing.T) {
			if _, _, err := ev.handle(Request{
				ID:     name,
				Method: "validate_pack",
				Params: mustMarshalRaw(t, override),
			}); err == nil {
				t.Fatalf("expected %s to fail validate_pack", name)
			}
		})
	}
}

func TestSandboxRejectsForbiddenImports(t *testing.T) {
	ev := newEvaluator()
	for _, imp := range []string{"tool/exec", "tool/file", "tool/http", "tool/os", "tool/cli", "example.com/untrusted/pkg", "./relative"} {
		t.Run(imp, func(t *testing.T) {
			badPack := "package pack\nimport \"" + imp + "\"\n#Pack: { meta: { pack_id: \"x\", version: \"1\", vendor_syntax: \"cisco_ios\", syntax_family: \"indent\", egress_format: \"cli\" } }\n"
			_, _, err := ev.handle(Request{
				ID:     "imp",
				Method: "validate_pack",
				Params: mustMarshalRaw(t, map[string]any{"pack_files": testPackFiles(badPack)}),
			})
			if ce, ok := isCodedError(err); !ok || ce.code != ErrCodeImportForbidden {
				t.Fatalf("import %q expected %s, got %v", imp, ErrCodeImportForbidden, err)
			}
		})
	}
}

func TestEvaluatorTimeoutEnforced(t *testing.T) {
	ev := newEvaluator()
	slowPack := `package pack
import "list"
import "serviceradar.dev/ncm/schema"
#Pack: schema.#PackContract & {
	meta: { pack_id: "io.serviceradar.ncm.slow", version: "1.0.0", vendor_syntax: "cisco_ios", syntax_family: "indent", egress_format: "cli" }
	ingest: {
		input_ast: _, context: _
		let _xs = list.Range(0, 800, 1)
		let _heavy = [for i in _xs for j in _xs { i + j }]
		output: { ir: { schema_version: "1", metadata: { vendor_syntax: "cisco_ios", syntax_family: "indent" } }, unmodeled_stanzas: [], external_dependencies: [], findings: [{ rule_id: "r", severity: "info", status: "pass", ir_path: "a", message: "\(len(_heavy))" }] }
	}
	constraints: { input_ir: _, context: _, findings: [], cve_rules: [] }
	cve_rules: []
	unify: { observed_ir: _, desired_ir: _, merged_ir: observed_ir, external_dependencies: [] }
	render: { desired: _, observed: _, target_format: "cli", payload_text: "", payload_json: null, commands: [] }
}
`
	_, _, err := ev.handle(Request{
		ID:        "timeout",
		Method:    "project_ast",
		TimeoutMS: 100,
		Params:    mustMarshalRaw(t, map[string]any{"pack_files": testPackFiles(slowPack), "ast": syntheticAST()}),
	})
	if ce, ok := isCodedError(err); !ok || ce.code != ErrCodeEvalTimeout {
		t.Fatalf("expected %s, got %v", ErrCodeEvalTimeout, err)
	}
}

func TestFramingPayloadTooLargeAndSelfRecycling(t *testing.T) {
	var in bytes.Buffer
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], 2048)
	in.Write(hdr[:])
	in.Write(bytes.Repeat([]byte("a"), 2048))

	var out bytes.Buffer
	if code := serveStream(&in, &out, workerConfig{maxPayloadBytes: 1024, maxEvals: 5}); code != 1 {
		t.Fatalf("expected exitCode 1 on oversize frame, got %d", code)
	}
	frame, err := readFrame(&out, DefaultMaxPayloadBytes)
	if err != nil {
		t.Fatalf("failed reading error response frame: %v", err)
	}
	var resp Response
	if err := json.Unmarshal(frame, &resp); err != nil {
		t.Fatalf("unmarshal response: %v", err)
	}
	if resp.OK || resp.Error == nil || resp.Error.Code != ErrCodePayloadTooLarge {
		t.Fatalf("expected %s, got %#v", ErrCodePayloadTooLarge, resp)
	}

	var multiIn bytes.Buffer
	for i := 0; i < 3; i++ {
		reqBytes, _ := json.Marshal(Request{ID: "h", Method: "health"})
		var l [4]byte
		binary.BigEndian.PutUint32(l[:], uint32(len(reqBytes)))
		multiIn.Write(l[:])
		multiIn.Write(reqBytes)
	}
	var multiOut bytes.Buffer
	if code := serveStream(&multiIn, &multiOut, workerConfig{maxPayloadBytes: DefaultMaxPayloadBytes, maxEvals: 2}); code != 0 {
		t.Fatalf("expected clean exitCode 0 on self-recycle, got %d", code)
	}
	count := 0
	for {
		if _, err := readFrame(&multiOut, DefaultMaxPayloadBytes); errors.Is(err, io.EOF) {
			break
		} else if err != nil {
			t.Fatalf("unexpected read error: %v", err)
		}
		count++
	}
	if count != 2 {
		t.Fatalf("expected worker to process exactly 2 frames before recycling, got %d", count)
	}
}

func TestRegressionsUTF8BoundOverflowNumberAndExtraSchemaFile(t *testing.T) {
	// 1. Multi-byte UTF-8 diagnostic truncation must stay valid UTF-8 and <= maxDiagnosticLen.
	prefix := strings.Repeat("a", maxDiagnosticLen-4)
	msg := prefix + "🚀trailing"
	bounded := boundDiagnostic(msg)
	if len(bounded) > maxDiagnosticLen {
		t.Fatalf("boundDiagnostic exceeded %d bytes: %d", maxDiagnosticLen, len(bounded))
	}
	if !utf8.ValidString(bounded) {
		t.Fatalf("boundDiagnostic produced invalid UTF-8: %q", bounded)
	}
	if !strings.HasSuffix(bounded, "...") || strings.ContainsRune(bounded, utf8.RuneError) {
		t.Fatalf("boundDiagnostic split UTF-8 rune: %q", bounded)
	}

	// 2. Overflow JSON numbers (1e309) must be rejected with cue_invalid_request.
	ev := newEvaluator()
	files := testPackFiles(testPackCue)
	badIRRaw := json.RawMessage(`{"pack_files":` + string(mustMarshalRaw(t, files)) + `,"ir":{"schema_version":"1","metadata":{"vendor_syntax":"cisco_ios","syntax_family":"indent"},"overflow":1e309}}`)
	_, _, err := ev.handle(Request{ID: "num-overflow", Method: "evaluate_policy", Params: badIRRaw})
	if ce, ok := isCodedError(err); !ok || ce.code != ErrCodeInvalidRequest {
		t.Fatalf("expected %s for 1e309 JSON number, got %v", ErrCodeInvalidRequest, err)
	}

	// 3. Extra files under schema/ other than schema/device_config.cue must be rejected with cue_invalid_request.
	extraSchemaFiles := testPackFiles(testPackCue)
	extraSchemaFiles["schema/extra.cue"] = "package schema\n#Extra: string\n"
	_, _, err = ev.handle(Request{
		ID:     "extra-schema",
		Method: "validate_pack",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": extraSchemaFiles}),
	})
	if ce, ok := isCodedError(err); !ok || ce.code != ErrCodeInvalidRequest {
		t.Fatalf("expected %s for extra schema/*.cue file, got %v", ErrCodeInvalidRequest, err)
	}

	// 4. unify_diff must fail closed when external_dependencies is invalid for populated desired_ir.
	badDepsPack := `package pack
import "list"
import "serviceradar.dev/ncm/schema"
#Pack: schema.#PackContract & {
	meta: { pack_id: "io.serviceradar.ncm.bad-deps", version: "1.0.0", vendor_syntax: "cisco_ios", syntax_family: "indent", egress_format: "cli" }
	ingest: { input_ast: _, context: _, output: { ir: { schema_version: "1", metadata: { vendor_syntax: "cisco_ios", syntax_family: "indent" } }, unmodeled_stanzas: [], external_dependencies: [], findings: [] } }
	constraints: { input_ir: _, context: _, findings: [], cve_rules: [] }
	cve_rules: []
	unify: {
		observed_ir: _, desired_ir: _
		merged_ir: { schema_version: desired_ir.schema_version, metadata: observed_ir.metadata & desired_ir.metadata }
		external_dependencies: list.Concat([
			for k, svc in desired_ir if k == "services" {
				list.Concat([for k2, ntp in svc if k2 == "ntp" {
					list.Concat([for k3, srvs in ntp if k3 == "servers" {
						[for s in srvs { id: "ntp-\(s)", kind: "dns_ntp", target: s, port: 70000, ir_paths: ["services.ntp.servers"] }]
					}])
				}])
			},
		])
	}
	render: { desired: _, observed: _, target_format: "cli", payload_text: "", payload_json: null, commands: [] }
}
`
	badDepsFiles := testPackFiles(badDepsPack)
	if _, _, err := ev.handle(Request{
		ID:     "bad-deps-validate",
		Method: "validate_pack",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": badDepsFiles}),
	}); err != nil {
		t.Fatalf("expected empty probe validate_pack to pass before populated unify_diff: %v", err)
	}
	baseIR := map[string]any{
		"schema_version": "1",
		"metadata":       map[string]any{"vendor_syntax": "cisco_ios", "syntax_family": "indent"},
	}
	desiredWithNTP := map[string]any{
		"schema_version": "1",
		"metadata":       map[string]any{"vendor_syntax": "cisco_ios", "syntax_family": "indent"},
		"services":       map[string]any{"ntp": map[string]any{"servers": []any{"198.51.100.10"}}},
	}
	_, _, err = ev.handle(Request{
		ID:     "bad-deps-unify",
		Method: "unify_diff",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": badDepsFiles, "observed_ir": baseIR, "desired_ir": desiredWithNTP}),
	})
	if ce, ok := isCodedError(err); !ok || ce.code != ErrCodeEvalError {
		t.Fatalf("expected %s for invalid unify external_dependencies, got %v", ErrCodeEvalError, err)
	}

	// 5. Reordering uniquely named firewall rules under firewall_policies[0].rules must emit diffs.
	obsFw := map[string]any{
		"firewall_policies": []any{
			map[string]any{
				"name": "OUTSIDE_IN",
				"rules": []any{
					map[string]any{"name": "allow-https", "action": "permit", "dst_port": "443"},
					map[string]any{"name": "deny-all", "action": "deny"},
				},
			},
		},
	}
	desFw := map[string]any{
		"firewall_policies": []any{
			map[string]any{
				"name": "OUTSIDE_IN",
				"rules": []any{
					map[string]any{"name": "deny-all", "action": "deny"},
					map[string]any{"name": "allow-https", "action": "permit", "dst_port": "443"},
				},
			},
		},
	}
	fwPaths, fwOps := computeSemanticDiff(obsFw, desFw)
	if len(fwPaths) == 0 || len(fwOps) == 0 {
		t.Fatalf("expected non-empty changed_paths and semantic_diff when firewall rules swap order")
	}

	// 6. cue.mod/module.cue missing language.version must fail closed with ErrCodeSyntaxError.
	legacyModFiles := testPackFiles(testPackCue)
	legacyModFiles["cue.mod/module.cue"] = "module: \"serviceradar.dev/ncm\"\n"
	_, _, err = ev.handle(Request{
		ID:     "legacy-module-cue",
		Method: "validate_pack",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": legacyModFiles}),
	})
	if ce, ok := isCodedError(err); !ok || ce.code != ErrCodeSyntaxError {
		t.Fatalf("expected %s when cue.mod/module.cue lacks language.version, got %v", ErrCodeSyntaxError, err)
	}

	// 7. Missing cue.mod/module.cue, missing schema/device_config.cue, and schema missing #PackContract must fail closed.
	noModFiles := testPackFiles(testPackCue)
	delete(noModFiles, cueModuleFile)
	_, _, err = ev.handle(Request{
		ID:     "missing-module-cue",
		Method: "validate_pack",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": noModFiles}),
	})
	if ce, ok := isCodedError(err); !ok || ce.code != ErrCodeInvalidRequest {
		t.Fatalf("expected %s when cue.mod/module.cue is missing, got %v", ErrCodeInvalidRequest, err)
	}

	noSchemaFiles := testPackFiles(testPackCue)
	delete(noSchemaFiles, schemaConfigFile)
	_, _, err = ev.handle(Request{
		ID:     "missing-schema-cue",
		Method: "validate_pack",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": noSchemaFiles}),
	})
	if ce, ok := isCodedError(err); !ok || ce.code != ErrCodeInvalidRequest {
		t.Fatalf("expected %s when schema/device_config.cue is missing, got %v", ErrCodeInvalidRequest, err)
	}

	noContractFiles := testPackFiles("package pack\n#Pack: { meta: { pack_id: \"x\", version: \"1.0.0\", vendor_syntax: \"cisco_ios\", syntax_family: \"indent\", egress_format: \"cli\" } }\n")
	noContractFiles[schemaConfigFile] = "package schema\n#Other: string\n"
	_, _, err = ev.handle(Request{
		ID:     "missing-pack-contract",
		Method: "validate_pack",
		Params: mustMarshalRaw(t, map[string]any{"pack_files": noContractFiles}),
	})
	if ce, ok := isCodedError(err); !ok || ce.code != ErrCodeEvalError {
		t.Fatalf("expected %s when schema lacks #PackContract, got %v", ErrCodeEvalError, err)
	}
}

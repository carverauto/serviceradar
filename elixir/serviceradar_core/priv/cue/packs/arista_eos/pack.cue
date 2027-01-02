package pack

import (
	"crypto/sha256"
	"encoding/hex"
	"list"
	"strconv"
	"strings"
	"serviceradar.dev/ncm/schema"
)

#ParseEosAclEntry: {
	raw:       string
	line_span: schema.#LineSpan
	let _span = line_span
	let _raw = strings.TrimSpace(raw)
	let _toks = strings.Fields(_raw)
	let _seqTokOk = len([for _ in [1] if len(_toks) > 1 if _toks[0] =~ "^[1-9][0-9]*$" && len(_toks[0]) <= 9 {true}]) > 0
	let _hasSeq = len([for _ in [1] if _seqTokOk if _toks[1] == "permit" || _toks[1] == "deny" || _toks[1] == "remark" {true}]) > 0
	let _seqParsed = [if _hasSeq {strconv.Atoi(_toks[0])}, 0][0]
	let _actTok = [if _hasSeq {_toks[1]}, if len(_toks) > 0 {_toks[0]}, "remark"][0]
	let _action = [if _actTok == "permit" || _actTok == "deny" || _actTok == "remark" {_actTok}, "remark"][0]
	let _restIdx = [if _hasSeq {2}, 1][0]
	let _rest = [for idx, t in _toks if idx >= _restIdx {t}]
	let _portOps = {"eq": true, "gt": true, "lt": true, "neq": true, "range": true}
	let _parsed = {
		if _action != "remark" && len(_rest) >= 3 {
			let _srcSingle = _rest[1] == "any" || strings.Contains(_rest[1], "/")
			let _srcPair = _rest[1] == "host" || len(list.Concat([for _ in [1] if len(_rest) >= 3 {[if strings.Contains(_rest[2], ".") && _portOps[_rest[2]] == _|_ {true}]}])) > 0
			let _srcLen = [if _srcSingle {1}, if _srcPair {2}, 1][0]
			let _dstIdx = 1 + _srcLen
			let _hasDst = len(list.Concat([for _ in [1] if len(_rest) > _dstIdx {[if _portOps[_rest[_dstIdx]] == _|_ {true}]}])) > 0
			let _dstLenList = list.Concat([for _ in [1] if _hasDst {
				let _d1 = _rest[_dstIdx]
				let _dSingle = _d1 == "any" || strings.Contains(_d1, "/")
				let _dPair = _d1 == "host" || len(list.Concat([for _ in [1] if len(_rest) > _dstIdx + 1 {[if strings.Contains(_rest[_dstIdx + 1], ".") && _portOps[_rest[_dstIdx + 1]] == _|_ {true}]}])) > 0
				[[if _dSingle {1}, if _dPair {2}, 1][0]]
			}])
			let _dstLen = [if len(_dstLenList) > 0 {_dstLenList[0]}, 0][0]
			let _remIdx = 1 + _srcLen + _dstLen
			let _rem = [for idx, t in _rest if idx >= _remIdx {t}]
			let _remEmpty = len(_rem) == 0
			let _remSinglePort = [if len(_rem) == 2 {_rem[0] == "eq" || _rem[0] == "gt" || _rem[0] == "lt" || _rem[0] == "neq"}, false][0]
			let _remRange = [if len(_rem) == 3 {_rem[0] == "range"}, false][0]
			if _hasDst && (_remEmpty || _remSinglePort || _remRange) {
				protocol: _rest[0]
				src:      [if _srcLen == 2 {"\(_rest[1]) \(_rest[2])"}, _rest[1]][0]
				dst:      [if _dstLen == 2 {"\(_rest[_dstIdx]) \(_rest[_dstIdx + 1])"}, _rest[_dstIdx]][0]
				if _remSinglePort {dst_port: [if _rem[0] == "eq" {_rem[1]}, "\(_rem[0]) \(_rem[1])"][0]}
				if _remRange {dst_port: "range \(_rem[1]) \(_rem[2])"}
			}
		}
	}
	entry: {
		if _hasSeq {seq: _seqParsed}
		action: _action
		for k, v in _parsed if k == "protocol" {protocol: v}
		for k, v in _parsed if k == "src" {src: v}
		for k, v in _parsed if k == "dst" {dst: v}
		for k, v in _parsed if k == "dst_port" {dst_port: v}
		raw:       _raw
		line_span: _span
	}
}

#AclRawValid: {
	raw:     string
	action:  string
	has_seq: bool
	seq_val: int | *0
	let _rTrim = strings.TrimSpace(raw)
	let _rToks = strings.Fields(_rTrim)
	let _rSeqTokOk = len([for _ in [1] if len(_rToks) > 1 if _rToks[0] =~ "^[1-9][0-9]*$" && len(_rToks[0]) <= 9 {true}]) > 0
	let _rHasSeq = len([for _ in [1] if _rSeqTokOk if _rToks[1] == "permit" || _rToks[1] == "deny" || _rToks[1] == "remark" {true}]) > 0
	let _rSeqParsed = [if _rHasSeq {strconv.Atoi(_rToks[0])}, 0][0]
	let _rActTok = [if _rHasSeq {_rToks[1]}, if len(_rToks) > 0 {_rToks[0]}, "remark"][0]
	let _rAction = [if _rActTok == "permit" || _rActTok == "deny" {_rActTok}, "remark"][0]
	let _seqMismatch = len(list.Concat([
		for _ in [1] if has_seq && !_rHasSeq {[true]},
		for _ in [1] if has_seq && _rHasSeq {[if _rSeqParsed != seq_val {true}]},
		for _ in [1] if !has_seq && _rHasSeq {[true]},
	])) > 0
	ok: _rTrim != "" && _rAction == action && !_seqMismatch
}

#ParseEosSnmpCommunity: {
	toks: [...string]
	let _t = toks
	let _rest = [for idx, tok in _t if idx >= 1 {tok}]
	let _viewAt0 = len(list.Concat([for _ in [1] if len(_rest) >= 2 {[if strings.ToLower(_rest[0]) == "view" {true}]}])) > 0
	let _afterView = [if _viewAt0 {[for idx, tok in _rest if idx >= 2 {tok}]}, _rest][0]
	let _a0 = [if len(_afterView) >= 1 {strings.ToLower(_afterView[0])}, ""][0]
	let _hasAccess = _a0 == "ro" || _a0 == "rw"
	let _isRw = _a0 == "rw"
	let _afterAcc = [if _hasAccess {[for idx, tok in _afterView if idx >= 1 {tok}]}, _afterView][0]
	let _ipv6At0 = len(list.Concat([for _ in [1] if len(_afterAcc) >= 2 {[if strings.ToLower(_afterAcc[0]) == "ipv6" {true}]}])) > 0
	let _afterV6 = [if _ipv6At0 {[for idx, tok in _afterAcc if idx >= 2 {tok}]}, _afterAcc][0]
	let _singleAcl = len(list.Concat([for _ in [1] if len(_afterV6) == 1 {[if strings.ToLower(_afterV6[0]) != "view" && strings.ToLower(_afterV6[0]) != "ipv6" {true}]}])) > 0
	let _hasExtra = len(_afterV6) > 1 || (len(_afterV6) == 1 && !_singleAcl)
	let _digest = [if len(_t) >= 1 {hex.Encode(sha256.Sum256(_t[0]))}, ""][0]
	valid:         len(_t) >= 1
	fully_modeled: len(_t) >= 1 && !_viewAt0 && !_ipv6At0 && !_hasExtra && (_hasAccess || len(_rest) == 0)
	if len(_t) >= 1 {
		community: {
			access: [if _isRw {"rw"}, "ro"][0]
			if _singleAcl {acl: _afterV6[0]}
			community_meta: {present: true, format: "plaintext", sha256_prefix: strings.SliceRunes(_digest, 0, 12)}
		}
	}
}

#Pack: schema.#PackContract & {
	meta: {
		pack_id:       "io.serviceradar.ncm.arista-eos"
		version:       "1.0.0"
		vendor_syntax: "arista_eos"
		syntax_family: "indent"
		egress_format: "cli"
	}

	ingest: {
		input_ast: _
		context:   _
		let _nodes = input_ast.root.children
		let _hostnames = list.Concat([for n in _nodes if n.tag == "hostname" {[for k, v in n.attrs if k == "args" {strings.TrimSpace(v)}]}])

		let _interfaces = list.Concat([
			for n in _nodes if n.tag == "interface" {
				[for k, args in n.attrs if k == "args" {
					let _desc = list.Concat([for c in n.children if c.tag == "description" {[for ck, cv in c.attrs if ck == "args" {cv}]}])
					let _vrf = list.Concat([for c in n.children if c.tag == "vrf" {[for ck, cv in c.attrs if ck == "args" {cv}]}])
					let _ipv4 = list.Concat([for c in n.children if c.tag == "ip" {list.Concat([for ck, cv in c.attrs if ck == "args" {[if strings.HasPrefix(cv, "address ") {strings.TrimPrefix(cv, "address ")}]}])}])
					let _shut = [for c in n.children if c.tag == "shutdown" {true}]
					name:      strings.TrimSpace(args)
					if len(_desc) > 0 {description: _desc[0]}
					if len(_vrf) > 0 {vrf: strings.TrimSpace(_vrf[0])}
					if len(_ipv4) > 0 {ipv4_addresses: _ipv4}
					enabled:   len(_shut) == 0
					line_span: n.line_span
				}]
			},
		])

		let _acls = list.Concat([
			for n in _nodes if n.tag == "ip" {
				list.Concat([
					for k, args in n.attrs if k == "args" {
						[if strings.HasPrefix(args, "access-list ") {
							name:    strings.TrimSpace(strings.TrimPrefix(args, "access-list "))
							family:  "ipv4"
							entries: [for c in n.children {(#ParseEosAclEntry & {raw: c.raw, line_span: c.line_span}).entry}]
						}]
					},
				])
			},
		])

		let _snmpCommRows = list.Concat([
			for n in _nodes if n.tag == "snmp-server" {
				list.Concat([
					for k, args in n.attrs if k == "args" {
						list.Concat([
							for _ in [1] if strings.HasPrefix(args, "community ") {
								let _parsed = #ParseEosSnmpCommunity & {toks: strings.Fields(strings.TrimPrefix(args, "community "))}
								[if _parsed.valid {line_no: n.line_span.start_line, fully_modeled: _parsed.fully_modeled, community: _parsed.community}]
							},
						])
					},
				])
			},
		])
		let _snmpCommunities = [for r in _snmpCommRows {r.community}]
		let _modeledSnmpLines = {for r in _snmpCommRows if r.fully_modeled {"\(r.line_no)": true}}

		let _ntpRows = list.Concat([
			for n in _nodes if n.tag == "ntp" {
				list.Concat([for k, args in n.attrs if k == "args" {
					list.Concat([for _ in [1] if strings.HasPrefix(args, "server ") {
						let _toks = strings.Fields(strings.TrimPrefix(args, "server "))
						let _f = [if len(_toks) == 1 {strings.ToLower(_toks[0])}, ""][0]
						[if len(_toks) == 1 && _f != "vrf" && _f != "prefer" && _f != "key" && _f != "source" && _f != "version" && _f != "use-vrf" {
							server: _toks[0], line_no: n.line_span.start_line
						}]
					}])
				}])
			},
		])
		let _ntpServers = [for r in _ntpRows {r.server}]
		let _modeledNtpLines = {for r in _ntpRows {"\(r.line_no)": true}}

		let _eapiHttp = len(list.Concat([
			for n in _nodes if n.tag == "management" {
				list.Concat([
					for k, v in n.attrs if k == "args" {
						list.Concat([
							for _ in [1] if v == "api http-commands" && len([for c in n.children if c.tag == "shutdown" {true}]) == 0 {
								list.Concat([for c in n.children if c.tag == "protocol" {list.Concat([for ck, cv in c.attrs if ck == "args" {[if cv == "http" {true}]}])}])
							},
						])
					},
				])
			},
		])) > 0
		let _sshObserved = len(list.Concat([
			list.Concat([for n in _nodes if n.tag == "management" {list.Concat([for k, v in n.attrs if k == "args" {[if v == "ssh" && len([for c in n.children if c.tag == "shutdown" {true}]) == 0 {true}]}])}]),
			list.Concat([for n in _nodes if n.tag == "ip" {list.Concat([for k, v in n.attrs if k == "args" {[if strings.HasPrefix(v, "ssh ") {true}]}])}]),
		])) > 0

		let _unmodeledTop = [
			for n in _nodes if n.tag != "hostname" && n.tag != "interface" && len(list.Concat([
				for k, v in n.attrs if k == "args" {
					list.Concat([
						for _ in [1] if n.tag == "ip" {[if strings.HasPrefix(v, "access-list ") || strings.HasPrefix(v, "ssh ") {true}]},
						for _ in [1] if n.tag == "management" {[if v == "api http-commands" || v == "ssh" {true}]},
						for _ in [1] if n.tag == "snmp-server" {[if _modeledSnmpLines["\(n.line_span.start_line)"] != _|_ {true}]},
						for _ in [1] if n.tag == "ntp" {[if _modeledNtpLines["\(n.line_span.start_line)"] != _|_ {true}]},
					])
				},
			])) == 0 {
				path: n.path, tag: n.tag, line_span: n.line_span, raw: n.raw
			},
		]
		let _unmodeledIfChildren = list.Concat([
			for n in _nodes if n.tag == "interface" {
				[for c in n.children if c.tag != "description" && c.tag != "shutdown" && c.tag != "vrf" && len(list.Concat([
					for ck, cv in c.attrs if ck == "args" {
						list.Concat([
							for _ in [1] if c.tag == "no" {[if cv == "shutdown" {true}]},
							for _ in [1] if c.tag == "ip" {[if strings.HasPrefix(cv, "address ") {true}]},
						])
					},
				])) == 0 {
					path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw
				}]
			},
		])
		let _unmodeledMgmtChildren = list.Concat([
			for n in _nodes if n.tag == "management" {
				list.Concat([
					for k, v in n.attrs if k == "args" && (v == "api http-commands" || v == "ssh") {
						[for c in n.children if c.tag != "shutdown" && len(list.Concat([
							for ck, cv in c.attrs if ck == "args" {
								list.Concat([
									for _ in [1] if c.tag == "no" {[if cv == "shutdown" || cv == "protocol http" {true}]},
									for _ in [1] if c.tag == "protocol" {[if cv == "http" {true}]},
								])
							},
						])) == 0 {
							path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw
						}]
					},
				])
			},
		])
		let _unmodeled = list.Concat([_unmodeledTop, _unmodeledIfChildren, _unmodeledMgmtChildren])

		output: {
			ir: {
				schema_version: "1"
				metadata: {
					if len(_hostnames) > 0 {hostname: _hostnames[0]}
					vendor_syntax:              context.vendor_syntax
					syntax_family:              "indent"
					includes_implicit_defaults: context.includes_implicit_defaults
				}
				if len(_interfaces) > 0 {interfaces: _interfaces}
				if len(_acls) > 0 {acls: _acls}
				services: {
					if _sshObserved {ssh: enabled: true}
					http_server: enabled: _eapiHttp
					if len(_snmpCommunities) > 0 {snmp: {enabled: true, communities: _snmpCommunities}}
					if len(_ntpServers) > 0 {ntp: servers: _ntpServers}
				}
				unmodeled_stanzas: _unmodeled
			}
			unmodeled_stanzas: _unmodeled
			external_dependencies: [for s in _ntpServers {id: "ntp-\(s)", kind: "dns_ntp", target: s, port: 123, severity: "warning", probe_plugin: "io.serviceradar.preflight-ntp-probe", ir_paths: ["services.ntp.servers"]}]
			findings: []
		}
	}

	constraints: {
		input_ir: _
		context:  _
		let _httpList = list.Concat([for k, svc in input_ir if k == "services" {[for k2, hs in svc if k2 == "http_server" {hs.enabled}]}])
		let _httpVal = [if len(_httpList) > 0 {_httpList[0]}, false][0]
		findings: [{
			rule_id: "ncm.hygiene.eos_eapi_plaintext_http_disabled", severity: "high", ir_path: "services.http_server.enabled"
			if _httpVal {status: "fail", message: "Plaintext eAPI HTTP protocol is enabled", remediation: "management api http-commands / no protocol http"}
			if !_httpVal {status: "pass", message: "Plaintext eAPI HTTP protocol is disabled"}
		}]
		cve_rules: []
	}

	cve_rules: [{cve_id: "CVE-2023-24594", title: "Arista EOS eAPI Plaintext HTTP Exposure", severity: "medium", requires_implicit_defaults: true, vulnerable_when_path: "services.http_server.enabled", mitigated_description: "eAPI restricted to HTTPS only", affected_ports: [80]}]

	unify: {
		observed_ir: _
		desired_ir:  _
		merged_ir: {
			schema_version: desired_ir.schema_version
			metadata:       observed_ir.metadata & desired_ir.metadata
			for k, v in desired_ir if k == "interfaces" {interfaces: v}
			for k, v in desired_ir if k == "acls" {acls: v}
			for k, v in desired_ir if k == "services" {services: v}
		}
		external_dependencies: list.Concat([
			for k, svc in desired_ir if k == "services" {
				list.Concat([for k2, ntp in svc if k2 == "ntp" {list.Concat([for k3, srvs in ntp if k3 == "servers" {[for s in srvs {id: "ntp-\(s)", kind: "dns_ntp", target: s, port: 123, severity: "warning", probe_plugin: "io.serviceradar.preflight-ntp-probe", ir_paths: ["services.ntp.servers"]}]}])}])
			},
		])
	}

	render: {
		desired:       _
		observed:      _
		target_format: "cli"
		let _obsIfaceIps = {for k, ifs in observed if k == "interfaces" {for i in ifs {"\(i.name)": list.Concat([for fk, fv in i if fk == "ipv4_addresses" {fv}])}}}
		let _desIfSet = {for k, ifs in desired if k == "interfaces" {for i in ifs {"\(i.name)": true}}}
		let _hasDesIf = len([for k, _ in desired if k == "interfaces" {true}]) > 0
		let _ifRemoved = _hasDesIf && len(list.Concat([for k, ifs in observed if k == "interfaces" {[for i in ifs if _desIfSet[i.name] == _|_ {true}]}])) > 0
		let _ifIpRemoved = len(list.Concat([for k, ifs in desired if k == "interfaces" {list.Concat([for iface in ifs {list.Concat([for fk, fv in iface if fk == "ipv4_addresses" {let _ds = {for ip in fv {"\(ip)": true}}, list.Concat([for _ in [1] if _obsIfaceIps[iface.name] != _|_ {[for ip in _obsIfaceIps[iface.name] if _ds[ip] == _|_ {true}]}])}])}])}])) > 0
		let _desAclSet = {for k, acls in desired if k == "acls" {for a in acls {"\(a.name)": true}}}
		let _hasDesAcls = len([for k, _ in desired if k == "acls" {true}]) > 0
		let _aclRemoved = _hasDesAcls && len(list.Concat([for k, acls in observed if k == "acls" {[for a in acls if _desAclSet[a.name] == _|_ {true}]}])) > 0
		let _obsAclMap = {for k, acls in observed if k == "acls" {for a in acls {"\(a.name)": a.entries}}}
		let _aclEntryRemoved = len(list.Concat([for k, acls in desired if k == "acls" {list.Concat([for a in acls if _obsAclMap[a.name] != _|_ {
			let _obsEs = _obsAclMap[a.name]
			let _desSeqs = {for e in a.entries {for ek, ev in e if ek == "seq" {"\(ev)": true}}}
			let _obsSeqLost = len(list.Concat([for oe in _obsEs {[for ek, ev in oe if ek == "seq" if _desSeqs["\(ev)"] == _|_ {true}]}])) > 0
			[if len(a.entries) < len(_obsEs) || _obsSeqLost {true}]
		}])}])) > 0
		let _obsNtp = list.Concat([for k, svc in observed if k == "services" {list.Concat([for sk, ntp in svc if sk == "ntp" {list.Concat([for nk, srvs in ntp if nk == "servers" {srvs}])}])}])
		let _desNtpList = list.Concat([for k, svc in desired if k == "services" {list.Concat([for sk, ntp in svc if sk == "ntp" {list.Concat([for nk, srvs in ntp if nk == "servers" {[srvs]}])}])}])
		let _ntpRemoved = len(list.Concat([for _ in [1] if len(_desNtpList) > 0 {let _ds = {for ds in _desNtpList[0] {"\(ds)": true}}, [for s in _obsNtp if _ds[s] == _|_ {true}]}])) > 0
		let _aclEntryInvalid = len(list.Concat([
			for k, acls in desired if k == "acls" {
				list.Concat([for acl in acls {
					let _obsEntries = [if _obsAclMap[acl.name] != _|_ {_obsAclMap[acl.name]}, []][0]
					let _obsBySeq = {for oe in _obsEntries {for ek, ev in oe if ek == "seq" {"\(ev)": oe}}}
					list.Concat([for idx, e in acl.entries {
						let _protos = [for fk, fv in e if fk == "protocol" {fv}]
						let _srcs = [for fk, fv in e if fk == "src" {fv}]
						let _dsts = [for fk, fv in e if fk == "dst" {fv}]
						let _ports = [for fk, fv in e if fk == "dst_port" {fv}]
						let _seqs = [for fk, fv in e if fk == "seq" {fv}]
						let _raws = [for fk, fv in e if fk == "raw" {fv}]
						let _seqPfx = [if len(_seqs) > 0 {"\(_seqs[0]) "}, ""][0]
						let _proto = [if len(_protos) > 0 {_protos[0]}, "ip"][0]
						let _src = [if len(_srcs) > 0 {_srcs[0]}, "any"][0]
						let _dst = [if len(_dsts) > 0 {_dsts[0]}, "any"][0]
						let _portSfx = [if len(_ports) > 0 {[if strings.HasPrefix(_ports[0], "eq ") || strings.HasPrefix(_ports[0], "gt ") || strings.HasPrefix(_ports[0], "lt ") || strings.HasPrefix(_ports[0], "neq ") || strings.HasPrefix(_ports[0], "range ") {" \(_ports[0])"}, " eq \(_ports[0])"][0]}, ""][0]
						let _hasStruct = len(_protos) > 0 || len(_srcs) > 0 || len(_dsts) > 0 || len(_ports) > 0
						let _useRaw = (e.action == "remark" && len(_raws) > 0) || (!_hasStruct && len(_raws) > 0)
						let _rawStr = [if len(_raws) > 0 {_raws[0]}, ""][0]
						let _rawNorm = strings.Join(strings.Fields(_rawStr), " ")
						let _rawOk = [if _useRaw {(#AclRawValid & {raw: _rawStr, action: e.action, has_seq: len(_seqs) > 0, seq_val: [if len(_seqs) > 0 {_seqs[0]}, 0][0]}).ok}, true][0]
						let _obsList = list.Concat([
							for _ in [1] if len(_seqs) > 0 {[if _obsBySeq["\(_seqs[0])"] != _|_ {_obsBySeq["\(_seqs[0])"]}]},
							for _ in [1] if len(_seqs) == 0 {[if idx < len(_obsEntries) {_obsEntries[idx]}]},
						])
						let _obsIsOp = len(list.Concat([for oe in _obsList {
							let _oeHasS = len([for fk, _ in oe if fk == "protocol" || fk == "src" || fk == "dst" || fk == "dst_port" {true}]) > 0
							let _oeRaw = [for fk, fv in oe if fk == "raw" && fv != "" {fv}]
							[if len(_oeRaw) > 0 && !_oeHasS && oe.action != "remark" {true}]
						}])) > 0
						let _obsSameRaw = len(list.Concat([for oe in _obsList {[if oe.action == e.action && len([for fk, fv in oe if fk == "raw" && fv == _rawStr {true}]) > 0 {true}]}])) > 0
						let _structCmd = "\(_seqPfx)\(e.action) \(_proto) \(_src) \(_dst)\(_portSfx)"
						let _consOk = !(_obsIsOp && (!_obsSameRaw || _hasStruct || len(_raws) == 0)) && (!(len(_raws) > 0 && _hasStruct && e.action != "remark") || _rawNorm == _structCmd)
						let _entryInvalid = (e.action == "remark" && (len(_raws) == 0 || _hasStruct)) || (_useRaw && !_rawOk) || !_consOk
						[if _entryInvalid {true}]
					}])
				}])
			},
		])) > 0
		let _aclEntryOrderBad = len(list.Concat([for k, acls in desired if k == "acls" {list.Concat([for a in acls {
			let _seqItems = [for idx, e in a.entries for ek, ev in e if ek == "seq" {pos: idx, seq: ev}]
			let _nonAsc = len(list.Concat([for i, s in _seqItems if i > 0 {[if s.seq <= _seqItems[i-1].seq {true}]}])) > 0
			let _unseqBefore = len(list.Concat([for _ in [1] if len(_seqItems) > 0 {let _lastSeqIdx = _seqItems[len(_seqItems)-1].pos, [for idx, e in a.entries if idx < _lastSeqIdx && e.action != "remark" && len([for ek, _ in e if ek == "seq" {true}]) == 0 {true}]}])) > 0
			let _obsEs = [if _obsAclMap[a.name] != _|_ {_obsAclMap[a.name]}, []][0]
			let _obsUnseq = len(_obsEs) > 0 && len([for oe in _obsEs for ek, _ in oe if ek == "seq" {true}]) == 0
			let _unseqMoved = len(list.Concat([for _ in [1] if _obsUnseq && len(a.entries) >= len(_obsEs) {
				list.Concat([for idx, oe in _obsEs {
					let _de = a.entries[idx]
					let _oeS = list.Concat([for fk in ["action", "protocol", "src", "dst", "dst_port", "raw"] {[for k2, v2 in oe if k2 == fk {"\(fk)=\(v2)"}]}])
					let _deS = list.Concat([for fk in ["action", "protocol", "src", "dst", "dst_port", "raw"] {[for k2, v2 in _de if k2 == fk {"\(fk)=\(v2)"}]}])
					[if strings.Join(_oeS, "\u0000") != strings.Join(_deS, "\u0000") {true}]
				}])
			}])) > 0
			[if _nonAsc || _unseqBefore || _unseqMoved {true}]
		}])}])) > 0
		let _remCheck = {ok: true, if _ifRemoved || _ifIpRemoved || _aclRemoved || _aclEntryRemoved || _ntpRemoved || _aclEntryInvalid || _aclEntryOrderBad {ok: false}}
		let _svcCmds = list.Concat([
			for k, svc in desired if k == "services" {
				list.Concat([
					list.Concat([for sk, sv in svc if sk == "http_server" {list.Concat([for ek, ev in sv if ek == "enabled" {
						if !ev {["management api http-commands", "   no protocol http"]}
						if ev {["management api http-commands", "   protocol http", "   no shutdown"]}
					}])}]),
					list.Concat([for sk, sv in svc if sk == "ntp" {list.Concat([for nk, nv in sv if nk == "servers" {[for s in nv {"ntp server \(s)"}]}])}]),
				])
			},
		])
		let _ifaceCmds = list.Concat([
			for k, ifaces in desired if k == "interfaces" {
				list.Concat([
					for iface in ifaces {
						let _descs = [for fk, fv in iface if fk == "description" {"   description \(fv)"}]
						let _ips = list.Concat([for fk, fv in iface if fk == "ipv4_addresses" {[for ip in fv {"   ip address \(ip)"}]}])
						let _en = list.Concat([for fk, fv in iface if fk == "enabled" {[if !fv {"   shutdown"}, if fv {"   no shutdown"}]}])
						list.Concat([["interface \(iface.name)"], _descs, _ips, _en])
					},
				])
			},
		])
		let _aclCmds = list.Concat([
			for k, acls in desired if k == "acls" {
				list.Concat([
					for acl in acls {
						list.Concat([
							["ip access-list \(acl.name)"],
							[for e in acl.entries {
								let _protos = [for fk, fv in e if fk == "protocol" {fv}]
								let _srcs = [for fk, fv in e if fk == "src" {fv}]
								let _dsts = [for fk, fv in e if fk == "dst" {fv}]
								let _ports = [for fk, fv in e if fk == "dst_port" {fv}]
								let _seqs = [for fk, fv in e if fk == "seq" {fv}]
								let _raws = [for fk, fv in e if fk == "raw" {fv}]
								let _seqPfx = [if len(_seqs) > 0 {"\(_seqs[0]) "}, ""][0]
								let _proto = [if len(_protos) > 0 {_protos[0]}, "ip"][0]
								let _src = [if len(_srcs) > 0 {_srcs[0]}, "any"][0]
								let _dst = [if len(_dsts) > 0 {_dsts[0]}, "any"][0]
								let _portSfx = [if len(_ports) > 0 {[if strings.HasPrefix(_ports[0], "eq ") || strings.HasPrefix(_ports[0], "gt ") || strings.HasPrefix(_ports[0], "lt ") || strings.HasPrefix(_ports[0], "neq ") || strings.HasPrefix(_ports[0], "range ") {" \(_ports[0])"}, " eq \(_ports[0])"][0]}, ""][0]
								let _hasStruct = len(_protos) > 0 || len(_srcs) > 0 || len(_dsts) > 0 || len(_ports) > 0
								let _useRaw = (e.action == "remark" && len(_raws) > 0) || (!_hasStruct && len(_raws) > 0)
								[if _useRaw {"   \(_raws[0])"}, if !_useRaw {"   \(_seqPfx)\(e.action) \(_proto) \(_src) \(_dst)\(_portSfx)"}][0]
							}],
						])
					},
				])
			},
		])
		let _rawCmds = list.Concat([_svcCmds, _ifaceCmds, _aclCmds])
		let _allCmds = [if _remCheck.ok {_rawCmds}][0]
		commands:     _allCmds
		payload_text: strings.Join(_allCmds, "\n")
		payload_json: null
	}
}

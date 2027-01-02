package pack

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"list"
	"strconv"
	"strings"
	"serviceradar.dev/ncm/schema"
)

#FortiSetVal: {
	children: [...schema.#ConfigNode]
	key: string
	vals: list.Concat([
		for c in children if c.tag == "set" && len(list.Concat([for k, v in c.attrs if k == "key" {[if v == key {true}]}])) > 0 {
			[for k, v in c.attrs if k == "value" {strings.Trim(v, "\"'")}]
		},
	])
}

#FortiSetList: {
	children: [...schema.#ConfigNode]
	key: string
	vals: list.Concat([
		for c in children if c.tag == "set" && len(list.Concat([for k, v in c.attrs if k == "key" {[if v == key {true}]}])) > 0 {
			let _jsonVals = [for k, v in c.attrs if k == "values_json" {json.Unmarshal(v)}]
			let _rawVals = [for k, v in c.attrs if k == "value" {strings.Trim(v, "\"'")}]
			[if len(_jsonVals) > 0 {_jsonVals[0]}, _rawVals][0]
		},
	])
}

#FortiQuote: {
	in:  string
	_s1: strings.Replace(in, "\\", "\\\\", -1)
	out: "\"\(strings.Replace(_s1, "\"", "\\\"", -1))\""
}

#Pack: schema.#PackContract & {
	meta: {
		pack_id:       "io.serviceradar.ncm.fortinet-fortios"
		version:       "1.0.0"
		vendor_syntax: "fortinet_fortios"
		syntax_family: "brace"
		egress_format: "cli"
	}

	ingest: {
		input_ast: _
		context:   _
		let _nodes = input_ast.root.children

		let _hostnames = list.Concat([
			for n in _nodes if n.tag == "config" && len(list.Concat([for k, v in n.attrs if k == "section" {[if v == "system global" {true}]}])) > 0 {
				(#FortiSetVal & {children: n.children, key: "hostname"}).vals
			},
		])

		let _interfaces = list.Concat([
			for n in _nodes if n.tag == "config" && len(list.Concat([for k, v in n.attrs if k == "section" {[if v == "system interface" {true}]}])) > 0 {
				[for e in n.children if e.tag == "edit" {
					let _ips = (#FortiSetVal & {children: e.children, key: "ip"}).vals
					let _aliases = (#FortiSetVal & {children: e.children, key: "alias"}).vals
					let _statuses = (#FortiSetVal & {children: e.children, key: "status"}).vals
					let _down = len([for s in _statuses if strings.ToLower(s) == "down" {true}]) > 0
					let _keys = [for k, v in e.attrs if k == "key" {v}]
					name:      [if len(_keys) > 0 {_keys[0]}, "port"][0]
					if len(_aliases) > 0 {description: _aliases[0]}
					if len(_ips) > 0 {ipv4_addresses: _ips}
					enabled:   !_down
					line_span: e.line_span
				}]
			},
		])

		let _fwPolicies = list.Concat([
			for n in _nodes if n.tag == "config" && len(list.Concat([for k, v in n.attrs if k == "section" {[if v == "firewall policy" {true}]}])) > 0 {
				let _rules = list.Concat([
					for e in n.children if e.tag == "edit" {
						let _acts = (#FortiSetVal & {children: e.children, key: "action"}).vals
						let _rawAct = [if len(_acts) > 0 {strings.ToLower(_acts[0])}, ""][0]
						let _mapped = [if _rawAct == "accept" {"allow"}, if _rawAct == "deny" {"deny"}, ""][0]
						let _keys = [for k, v in e.attrs if k == "key" {v}]
						let _srcz = (#FortiSetList & {children: e.children, key: "srcintf"}).vals
						let _dstz = (#FortiSetList & {children: e.children, key: "dstintf"}).vals
						let _srca = (#FortiSetList & {children: e.children, key: "srcaddr"}).vals
						let _dsta = (#FortiSetList & {children: e.children, key: "dstaddr"}).vals
						let _svcs = (#FortiSetList & {children: e.children, key: "service"}).vals
						let _statuses = (#FortiSetVal & {children: e.children, key: "status"}).vals
						[if _mapped != "" {
							name:   [if len(_keys) > 0 {_keys[0]}, "0"][0]
							action: _mapped
							if len(_srcz) > 0 {src_zones: _srcz}
							if len(_dstz) > 0 {dst_zones: _dstz}
							if len(_srca) > 0 {src_addrs: _srca}
							if len(_dsta) > 0 {dst_addrs: _dsta}
							if len(_svcs) > 0 {services: _svcs}
							if len(_statuses) > 0 {disabled: strings.ToLower(_statuses[0]) == "disable"}
							line_span: e.line_span
						}]
					},
				])
				[if len(_rules) > 0 {
					name:  "fortios-firewall-policy"
					rules: _rules
				}]
			},
		])

		let _snmpCommunities = list.Concat([
			for n in _nodes if n.tag == "config" && len(list.Concat([for k, v in n.attrs if k == "section" {[if v == "system snmp community" {true}]}])) > 0 {
				list.Concat([
					for e in n.children if e.tag == "edit" {
						let _names = (#FortiSetVal & {children: e.children, key: "name"}).vals
						[if len(_names) > 0 {
							let _digest = hex.Encode(sha256.Sum256(_names[0]))
							access: "ro"
							community_meta: {present: true, format: "plaintext", sha256_prefix: strings.SliceRunes(_digest, 0, 12)}
						}]
					},
				])
			},
		])

		let _ntpServers = list.Concat([
			for n in _nodes if n.tag == "config" && len(list.Concat([for k, v in n.attrs if k == "section" {[if v == "system ntp" {true}]}])) > 0 {
				list.Concat([
					for sub in n.children if sub.tag == "config" && len(list.Concat([for k, v in sub.attrs if k == "section" {[if v == "ntpserver" {true}]}])) > 0 {
						list.Concat([for e in sub.children if e.tag == "edit" {(#FortiSetVal & {children: e.children, key: "server"}).vals}])
					},
				])
			},
		])

		let _allowTokens = list.Concat([
			for n in _nodes if n.tag == "config" && len(list.Concat([for k, v in n.attrs if k == "section" {[if v == "system interface" {true}]}])) > 0 {
				list.Concat([
					for e in n.children if e.tag == "edit" {
						list.Concat([for val in (#FortiSetVal & {children: e.children, key: "allowaccess"}).vals {strings.Fields(val)}])
					},
				])
			},
		])
		let _httpAccess = len([for tok in _allowTokens if strings.ToLower(tok) == "http" {true}]) > 0
		let _httpsAccess = len([for tok in _allowTokens if strings.ToLower(tok) == "https" {true}]) > 0
		let _sshObserved = len([for tok in _allowTokens if strings.ToLower(tok) == "ssh" {true}]) > 0

		let _modeledSections = {"system global": true, "system interface": true, "firewall policy": true, "system snmp community": true, "system ntp": true}
		let _modeledIfKeys = {"ip": true, "alias": true, "status": true}
		let _modeledFwKeys = {"action": true, "srcintf": true, "dstintf": true, "srcaddr": true, "dstaddr": true, "service": true, "status": true}
		let _unmodeled = list.Concat([
			[for n in _nodes if len(list.Concat([for k, v in n.attrs if k == "section" {[if n.tag == "config" && _modeledSections[v] != _|_ {true}]}])) == 0 {
				path: n.path, tag: n.tag, line_span: n.line_span, raw: n.raw
			}],
			list.Concat([for n in _nodes if n.tag == "config" && len(list.Concat([for k, v in n.attrs if k == "section" {[if v == "system global" {true}]}])) > 0 {
				[for c in n.children if len(list.Concat([for k, v in c.attrs if k == "key" {[if c.tag == "set" && v == "hostname" {true}]}])) == 0 {
					path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw
				}]
			}]),
			list.Concat([for n in _nodes if n.tag == "config" && len(list.Concat([for k, v in n.attrs if k == "section" {[if v == "system interface" {true}]}])) > 0 {
				list.Concat([
					[for c in n.children if c.tag != "edit" {path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw}],
					list.Concat([for e in n.children if e.tag == "edit" {
						[for c in e.children if len(list.Concat([for k, v in c.attrs if k == "key" {[if c.tag == "set" && _modeledIfKeys[v] != _|_ {true}]}])) == 0 {
							path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw
						}]
					}]),
				])
			}]),
			list.Concat([for n in _nodes if n.tag == "config" && len(list.Concat([for k, v in n.attrs if k == "section" {[if v == "firewall policy" {true}]}])) > 0 {
				list.Concat([
					[for c in n.children if c.tag != "edit" {path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw}],
					list.Concat([for e in n.children if e.tag == "edit" {
						let _acts = (#FortiSetVal & {children: e.children, key: "action"}).vals
						let _rawAct = [if len(_acts) > 0 {strings.ToLower(_acts[0])}, ""][0]
						let _supportedAct = _rawAct == "accept" || _rawAct == "deny"
						if !_supportedAct {[{path: e.path, tag: e.tag, line_span: e.line_span, raw: e.raw}]}
						if _supportedAct {[for c in e.children if len(list.Concat([for k, v in c.attrs if k == "key" {[if c.tag == "set" && _modeledFwKeys[v] != _|_ {true}]}])) == 0 {
							path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw
						}]}
					}]),
				])
			}]),
			list.Concat([for n in _nodes if n.tag == "config" && len(list.Concat([for k, v in n.attrs if k == "section" {[if v == "system snmp community" {true}]}])) > 0 {
				list.Concat([for e in n.children if e.tag == "edit" {
					[for c in e.children if len(list.Concat([for k, v in c.attrs if k == "key" {[if c.tag == "set" && v == "name" {true}]}])) == 0 {
						path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw
					}]
				}])
			}]),
			list.Concat([for n in _nodes if n.tag == "config" && len(list.Concat([for k, v in n.attrs if k == "section" {[if v == "system ntp" {true}]}])) > 0 {
				list.Concat([
					[for sub in n.children if !(sub.tag == "config" && len(list.Concat([for k, v in sub.attrs if k == "section" {[if v == "ntpserver" {true}]}])) > 0) {
						path: sub.path, tag: sub.tag, line_span: sub.line_span, raw: sub.raw
					}],
					list.Concat([for sub in n.children if sub.tag == "config" && len(list.Concat([for k, v in sub.attrs if k == "section" {[if v == "ntpserver" {true}]}])) > 0 {
						list.Concat([
							[for e in sub.children if e.tag != "edit" {path: e.path, tag: e.tag, line_span: e.line_span, raw: e.raw}],
							list.Concat([for e in sub.children if e.tag == "edit" {
								list.Concat([
									[if len(e.children) == 0 {path: e.path, tag: e.tag, line_span: e.line_span, raw: e.raw}],
									[for c in e.children {path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw}],
								])
							}]),
						])
					}]),
				])
			}]),
		])

		output: {
			ir: {
				schema_version: "1"
				metadata: {
					if len(_hostnames) > 0 {hostname: _hostnames[0]}
					vendor_syntax:              context.vendor_syntax
					syntax_family:              "brace"
					includes_implicit_defaults: context.includes_implicit_defaults
				}
				if len(_interfaces) > 0 {interfaces: _interfaces}
				if len(_fwPolicies) > 0 {firewall_policies: _fwPolicies}
				services: {
					if _sshObserved {ssh: enabled: true}
					http_server: enabled:  _httpAccess
					https_server: enabled: _httpsAccess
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
			rule_id: "ncm.hygiene.fortios_http_disabled", severity: "high", ir_path: "services.http_server.enabled"
			if _httpVal {status: "fail", message: "Plaintext HTTP admin access enabled on FortiGate interface", remediation: "Remove http from allowaccess"}
			if !_httpVal {status: "pass", message: "Plaintext HTTP admin access is disabled"}
		}]
		cve_rules: []
	}

	cve_rules: [{cve_id: "CVE-2024-21762", title: "Fortinet FortiOS SSL-VPN Out-of-Bound Write", severity: "critical", requires_implicit_defaults: false, vulnerable_when_path: "services.https_server.enabled", mitigated_description: "Management and SSL-VPN interfaces restricted", affected_ports: [443]}]

	unify: {
		observed_ir: _
		desired_ir:  _
		let _desHost = [for k, v in desired_ir.metadata if k == "hostname" {v}]
		let _obsHost = [for k, v in observed_ir.metadata if k == "hostname" {v}]
		merged_ir: {
			schema_version: desired_ir.schema_version
			metadata: {
				vendor_syntax:              observed_ir.metadata.vendor_syntax & desired_ir.metadata.vendor_syntax
				syntax_family:              observed_ir.metadata.syntax_family & desired_ir.metadata.syntax_family
				includes_implicit_defaults: observed_ir.metadata.includes_implicit_defaults & desired_ir.metadata.includes_implicit_defaults
				if len(_desHost) > 0 {hostname: _desHost[0]}
				if len(_desHost) == 0 && len(_obsHost) > 0 {hostname: _obsHost[0]}
			}
			for k, v in desired_ir if k == "interfaces" {interfaces: v}
			for k, v in desired_ir if k == "firewall_policies" {firewall_policies: v}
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
		let _hostCmds = list.Concat([
			for k, h in desired.metadata if k == "hostname" {
				["config system global", "    set hostname \"\(h)\"", "end"]
			},
		])
		let _ifaceCmds = list.Concat([
			for k, ifaces in desired if k == "interfaces" if len(ifaces) > 0 {
				list.Concat([
					["config system interface"],
					list.Concat([
						for iface in ifaces {
							let _ips = list.Concat([for fk, fv in iface if fk == "ipv4_addresses" {[for ip in fv {"        set ip \(ip)"}]}])
							let _descs = [for fk, fv in iface if fk == "description" {"        set alias \"\(fv)\""}]
							let _en = list.Concat([for fk, fv in iface if fk == "enabled" {[if !fv {"        set status down"}, if fv {"        set status up"}]}])
							list.Concat([["    edit \"\(iface.name)\""], _ips, _descs, _en, ["    next"]])
						},
					]),
					["end"],
				])
			},
		])
		let _fwCmds = list.Concat([
			for k, fps in desired if k == "firewall_policies" if len(fps) > 0 {
				list.Concat([
					["config firewall policy"],
					list.Concat([
						for fp in fps {
							list.Concat([
								for r in fp.rules {
									let _actValid = r.action & ("allow" | "deny")
									let _fortiAct = [if _actValid == "allow" {"accept"}, "deny"][0]
									let _srcz = list.Concat([for fk, fv in r if fk == "src_zones" if len(fv) > 0 {["        set srcintf \(strings.Join([for z in fv {(#FortiQuote & {in: z}).out}], " "))"]}])
									let _dstz = list.Concat([for fk, fv in r if fk == "dst_zones" if len(fv) > 0 {["        set dstintf \(strings.Join([for z in fv {(#FortiQuote & {in: z}).out}], " "))"]}])
									let _srca = list.Concat([for fk, fv in r if fk == "src_addrs" if len(fv) > 0 {["        set srcaddr \(strings.Join([for a in fv {(#FortiQuote & {in: a}).out}], " "))"]}])
									let _dsta = list.Concat([for fk, fv in r if fk == "dst_addrs" if len(fv) > 0 {["        set dstaddr \(strings.Join([for a in fv {(#FortiQuote & {in: a}).out}], " "))"]}])
									let _svcs = list.Concat([for fk, fv in r if fk == "services" if len(fv) > 0 {["        set service \(strings.Join([for s in fv {(#FortiQuote & {in: s}).out}], " "))"]}])
									let _dis = list.Concat([for fk, fv in r if fk == "disabled" {[if fv {"        set status disable"}, if !fv {"        set status enable"}]}])
									list.Concat([["    edit \(r.name)", "        set action \(_fortiAct)"], _srcz, _dstz, _srca, _dsta, _svcs, _dis, ["    next"]])
								},
							])
						},
					]),
					["end"],
				])
			},
		])
		let _desNtpSrvsList = list.Concat([
			for k, svc in desired if k == "services" {
				list.Concat([for sk, ntp in svc if sk == "ntp" {[for nk, srvs in ntp if nk == "servers" {srvs}]}])
			},
		])
		let _hasDesNtp = len(_desNtpSrvsList) > 0
		let _desNtpSrvs = [if _hasDesNtp {_desNtpSrvsList[0]}, []][0]
		let _desNtpSet = {for s in _desNtpSrvs {"k:\(s)": true}}
		let _dupDesNtp = len(_desNtpSrvs) != len(_desNtpSet)
		let _obsNtpSrvs = list.Concat([
			for k, svc in observed if k == "services" {
				list.Concat([for sk, ntp in svc if sk == "ntp" {list.Concat([for nk, srvs in ntp if nk == "servers" {srvs}])}])
			},
		])
		let _obsUnm = list.Concat([for k, v in observed if k == "unmodeled_stanzas" {v}])
		let _obsNtpStanzas = [
			for st in _obsUnm if len(st.path) >= 3 if st.path[0] == "config system ntp" && st.path[1] == "config ntpserver" && strings.HasPrefix(st.path[2], "edit ") {
				st
			},
		]
		let _obsNtpRows = [
			for st in _obsNtpStanzas {
				let _idStr = strings.TrimSpace(strings.TrimPrefix(st.path[2], "edit "))
				let _idOk = (_idStr =~ "^[1-9][0-9]*$") && len(_idStr) <= 9
				let _idNum = [if _idOk {strconv.Atoi(_idStr)}, 0][0]
				let _f = strings.Fields(strings.TrimSpace(st.raw))
				let _isSetSrv = len([for _ in [1] if st.tag == "set" if len(_f) >= 2 if strings.ToLower(_f[0]) == "set" && strings.ToLower(_f[1]) == "server" {true}]) > 0
				let _srvVal = [if _isSetSrv && len(_f) >= 3 {strings.Trim(strings.Join(list.Slice(_f, 2, len(_f)), " "), "\"'")}, ""][0]
				{id_ok: _idOk, edit_id: _idNum, is_set_srv: _isSetSrv, srv: _srvVal}
			},
		]
		let _obsNtpBadRow = len([for r in _obsNtpRows if !r.id_ok || (r.is_set_srv && r.srv == "") {true}]) > 0
		let _obsNtpValidIds = [for r in _obsNtpRows if r.id_ok {r.edit_id}]
		let _maxObsNtpId = [if len(_obsNtpValidIds) > 0 {list.Max(_obsNtpValidIds)}, 0][0]
		let _obsSrvPairs = [for r in _obsNtpRows if r.id_ok && r.is_set_srv && r.srv != "" {edit_id: r.edit_id, srv: r.srv}]
		let _obsSrvBySrvCounts = {for p in _obsSrvPairs {"k:\(p.srv)": true}}
		let _obsSrvByIdCounts = {for p in _obsSrvPairs {"id:\(p.edit_id)": true}}
		let _obsNtpAmbig = len(_obsSrvPairs) != len(_obsSrvBySrvCounts) || len(_obsSrvPairs) != len(_obsSrvByIdCounts)
		let _obsSrvIdMap = {for p in _obsSrvPairs if !_obsNtpAmbig {"k:\(p.srv)": p.edit_id}}
		let _obsNtpMissingId = len([for os in _obsNtpSrvs if _obsSrvIdMap["k:\(os)"] == _|_ {true}]) > 0
		let _obsNtpDup = len(_obsNtpSrvs) != len({for os in _obsNtpSrvs {"k:\(os)": true}})
		let _ntpRem = _hasDesNtp && (len([for os in _obsNtpSrvs if _desNtpSet["k:\(os)"] == _|_ {true}]) > 0 || len([for p in _obsSrvPairs if _desNtpSet["k:\(p.srv)"] == _|_ {true}]) > 0)
		let _ntpEditInvalid = _hasDesNtp && (_dupDesNtp || _obsNtpBadRow || _obsNtpAmbig || _obsNtpMissingId || _obsNtpDup)
		let _newNtpSrvs = [for s in _desNtpSrvs if !_ntpEditInvalid && _obsSrvIdMap["k:\(s)"] == _|_ {s}]
		let _newSrvIdMap = {for idx, s in _newNtpSrvs {"k:\(s)": _maxObsNtpId + 1 + idx}}
		let _ntpCmds = list.Concat([
			for _ in [1] if _hasDesNtp && !_ntpEditInvalid && len(_desNtpSrvs) > 0 {
				list.Concat([
					["config system ntp", "    config ntpserver"],
					list.Concat([
						for s in _desNtpSrvs {
							let _eid = [if _obsSrvIdMap["k:\(s)"] != _|_ {_obsSrvIdMap["k:\(s)"]}, if _newSrvIdMap["k:\(s)"] != _|_ {_newSrvIdMap["k:\(s)"]}, 0][0]
							["        edit \(_eid)", "            set server \"\(s)\"", "        next"]
						},
					]),
					["    end", "end"],
				])
			},
		])
		let _obsIfaces = list.Concat([for k, v in observed if k == "interfaces" {v}])
		let _desIfaceSet = {for k, v in desired if k == "interfaces" {for iface in v {"k:\(iface.name)": true}}}
		let _ifaceRem = len(list.Concat([
			for k, _ in desired if k == "interfaces" {
				[for oi in _obsIfaces if _desIfaceSet["k:\(oi.name)"] == _|_ {true}]
			},
		])) > 0
		let _ifaceIpRem = len(list.Concat([
			for k, desIfs in desired if k == "interfaces" {
				list.Concat([
					for oi in _obsIfaces {
						list.Concat([
							for fk, oips in oi if fk == "ipv4_addresses" {
								list.Concat([
									for di in desIfs if di.name == oi.name {
										list.Concat([
											for dfk, dips in di if dfk == "ipv4_addresses" {
												let _desIpSet = {for ip in dips {"k:\(ip)": true}}
												[for ip in oips if _desIpSet["k:\(ip)"] == _|_ {true}]
											},
										])
									},
								])
							},
						])
					},
				])
			},
		])) > 0
		let _obsFps = list.Concat([for k, v in observed if k == "firewall_policies" {v}])
		let _desFpSet = {for k, v in desired if k == "firewall_policies" {for fp in v {"k:\(fp.name)": true}}}
		let _fpRem = len(list.Concat([
			for k, _ in desired if k == "firewall_policies" {
				[for ofp in _obsFps if _desFpSet["k:\(ofp.name)"] == _|_ {true}]
			},
		])) > 0
		let _fwRuleIssues = len(list.Concat([
			for k, desFps in desired if k == "firewall_policies" {
				list.Concat([
					for ofp in _obsFps {
						list.Concat([
							for dfp in desFps if dfp.name == ofp.name {
								let _obsRuleNames = [for r in ofp.rules {r.name}]
								let _desRuleNames = [for r in dfp.rules {r.name}]
								let _desRuleSet = {for rn in _desRuleNames {"k:\(rn)": true}}
								let _dupDes = len(_desRuleNames) != len(_desRuleSet)
								let _orderDiff = len(_desRuleNames) < len(_obsRuleNames) || len(list.Concat([
									for _ in [1] if len(_desRuleNames) >= len(_obsRuleNames) {
										[for idx, rn in _obsRuleNames if _desRuleNames[idx] != rn {true}]
									},
								])) > 0
								let _reordered = _dupDes || _orderDiff
								let _ruleRem = len([for rn in _obsRuleNames if _desRuleSet["k:\(rn)"] == _|_ {true}]) > 0
								let _emptyFieldRem = len(list.Concat([
									for orule in ofp.rules {
										list.Concat([
											for drule in dfp.rules if drule.name == orule.name {
												list.Concat([
													for rk in ["src_zones", "dst_zones", "src_addrs", "dst_addrs", "services"] {
														let _obsHas = len(list.Concat([for ok2, ov2 in orule if ok2 == rk if len(ov2) > 0 {[true]}])) > 0
														let _desEmpty = len(list.Concat([for dk2, dv2 in drule if dk2 == rk if len(dv2) == 0 {[true]}])) > 0
														[if _obsHas && _desEmpty {true}]
													},
												])
											},
										])
									},
								])) > 0
								[if _reordered || _ruleRem || _emptyFieldRem {true}]
							},
						])
					},
				])
			},
		])) > 0
		let _remCheck = {ok: true, if _ifaceRem || _ifaceIpRem || _fpRem || _fwRuleIssues || _ntpRem || _ntpEditInvalid {ok: false}}
		let _rawCmds = list.Concat([_hostCmds, _ifaceCmds, _fwCmds, _ntpCmds])
		let _allCmds = [if _remCheck.ok {_rawCmds}][0]
		commands:     _allCmds
		payload_text: strings.Join(_allCmds, "\n")
		payload_json: null
	}
}

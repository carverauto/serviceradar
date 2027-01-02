package pack

import (
	"list"
	"strings"
	"serviceradar.dev/ncm/schema"
)

#XmlEscape: {
	in:  string
	_s1: strings.Replace(in, "&", "&amp;", -1)
	_s2: strings.Replace(_s1, "<", "&lt;", -1)
	_s3: strings.Replace(_s2, ">", "&gt;", -1)
	_s4: strings.Replace(_s3, "\"", "&quot;", -1)
	out: strings.Replace(_s4, "'", "&apos;", -1)
}

#MemberTexts: {
	children: [...schema.#ConfigNode]
	tag: string
	vals: list.Concat([
		for c in children if c.tag == tag {
			list.Concat([for m in c.children if m.tag == "member" {[for k, v in m.attrs if k == "text" {v}]}])
		},
	])
}

#Pack: schema.#PackContract & {
	meta: {
		pack_id:       "io.serviceradar.ncm.paloalto-panos"
		version:       "1.0.0"
		vendor_syntax: "paloalto_panos"
		syntax_family: "xml"
		egress_format: "xml"
	}

	ingest: {
		input_ast: _
		context:   _
		let _roots = input_ast.root.children
		let _cfgKids = list.Concat([for r in _roots if r.tag == "config" {r.children}])
		let _devNodes = list.Concat([for d in _cfgKids if d.tag == "devices" {[for e in d.children if e.tag == "entry" {e}]}])
		let _allDevNames = [for dev in _devNodes {
			let _dn = [for k, v in dev.attrs if k == "name" {v}]
			[if len(_dn) > 0 {_dn[0]}, "localhost.localdomain"][0]
		}]
		let _uniqDevNames = [for idx, d in _allDevNames if len([for j, prev in _allDevNames if j < idx && prev == d {true}]) == 0 {d}]
		let _devEntries = list.Concat([for e in _devNodes {e.children}])

		let _hostnames = list.Concat([
			for dc in _devEntries if dc.tag == "deviceconfig" {
				list.Concat([for s in dc.children if s.tag == "system" {list.Concat([for h in s.children if h.tag == "hostname" {[for k, v in h.attrs if k == "text" {v}]}])}])
			},
		])

		let _primaryNtpAddrs = list.Concat([
			for dc in _devEntries if dc.tag == "deviceconfig" {
				list.Concat([
					for s in dc.children if s.tag == "system" {
						list.Concat([
							for ns in s.children if ns.tag == "ntp-servers" {
								list.Concat([for p in ns.children if p.tag == "primary-ntp-server" {list.Concat([for addr in p.children if addr.tag == "ntp-server-address" {[for k, v in addr.attrs if k == "text" {v}]}])}])
							},
						])
					},
				])
			},
		])
		let _secondaryNtpAddrs = list.Concat([
			for dc in _devEntries if dc.tag == "deviceconfig" {
				list.Concat([
					for s in dc.children if s.tag == "system" {
						list.Concat([
							for ns in s.children if ns.tag == "ntp-servers" {
								list.Concat([for p in ns.children if p.tag == "secondary-ntp-server" {list.Concat([for addr in p.children if addr.tag == "ntp-server-address" {[for k, v in addr.attrs if k == "text" {v}]}])}])
							},
						])
					},
				])
			},
		])
		let _ntpPositional = len(_primaryNtpAddrs) == 1 && len(_secondaryNtpAddrs) <= 1
		let _ntpServers = [if _ntpPositional {list.Concat([_primaryNtpAddrs, _secondaryNtpAddrs])}, []][0]
		let _allNtpAddrs = list.Concat([_primaryNtpAddrs, _secondaryNtpAddrs])

		let _httpMgmtOn = len(list.Concat([
			for dc in _devEntries if dc.tag == "deviceconfig" {
				list.Concat([for s in dc.children if s.tag == "system" {list.Concat([for svc in s.children if svc.tag == "service" {list.Concat([for dh in svc.children if dh.tag == "disable-http" {list.Concat([for k, v in dh.attrs if k == "text" {[if v == "no" {true}]}])}])}])}])
			},
		])) > 0

		let _httpsDisabled = len(list.Concat([
			for dc in _devEntries if dc.tag == "deviceconfig" {
				list.Concat([for s in dc.children if s.tag == "system" {list.Concat([for svc in s.children if svc.tag == "service" {list.Concat([for dh in svc.children if dh.tag == "disable-https" {list.Concat([for k, v in dh.attrs if k == "text" {[if v == "yes" {true}]}])}])}])}])
			},
		])) > 0

		let _sshObserved = len(list.Concat([
			for dc in _devEntries if dc.tag == "deviceconfig" {
				list.Concat([for s in dc.children if s.tag == "system" {list.Concat([for svc in s.children if svc.tag == "service" {list.Concat([for ds in svc.children if ds.tag == "disable-ssh" {list.Concat([for k, v in ds.attrs if k == "text" {[if v == "no" {true}]}])}])}])}])
			},
		])) > 0

		let _fwPolicies = list.Concat([
			for dev in _devNodes {
				let _dnames = [for k, v in dev.attrs if k == "name" {v}]
				let _devName = [if len(_dnames) > 0 {_dnames[0]}, "localhost.localdomain"][0]
				list.Concat([
					for vs in dev.children if vs.tag == "vsys" {
						list.Concat([
							for ve in vs.children if ve.tag == "entry" {
								list.Concat([
									for rb in ve.children if rb.tag == "rulebase" {
										list.Concat([
											for sec in rb.children if sec.tag == "security" {
												list.Concat([
													for rnode in sec.children if rnode.tag == "rules" {
														let _vnames = [for k, v in ve.attrs if k == "name" {v}]
														let _vsysName = [if len(_vnames) > 0 {_vnames[0]}, "vsys1"][0]
														let _rules = list.Concat([
															for r in rnode.children if r.tag == "entry" {
																let _acts = list.Concat([for c in r.children if c.tag == "action" {[for k, v in c.attrs if k == "text" {strings.ToLower(v)}]}])
																let _rawAct = [if len(_acts) > 0 {_acts[0]}, ""][0]
																let _supported = _rawAct == "allow" || _rawAct == "deny" || _rawAct == "drop"
																let _rnames = [for k, v in r.attrs if k == "name" {v}]
																let _srcz = (#MemberTexts & {children: r.children, tag: "from"}).vals
																let _dstz = (#MemberTexts & {children: r.children, tag: "to"}).vals
																let _srca = (#MemberTexts & {children: r.children, tag: "source"}).vals
																let _dsta = (#MemberTexts & {children: r.children, tag: "destination"}).vals
																let _svcs = (#MemberTexts & {children: r.children, tag: "service"}).vals
																let _disVals = list.Concat([for c in r.children if c.tag == "disabled" {[for k, v in c.attrs if k == "text" {strings.ToLower(v)}]}])
																[if _supported {
																	name:   [if len(_rnames) > 0 {_rnames[0]}, "rule"][0]
																	action: _rawAct
																	if len(_srcz) > 0 {src_zones: _srcz}
																	if len(_dstz) > 0 {dst_zones: _dstz}
																	if len(_srca) > 0 {src_addrs: _srca}
																	if len(_dsta) > 0 {dst_addrs: _dsta}
																	if len(_svcs) > 0 {services: _svcs}
																	if len(_disVals) > 0 {disabled: _disVals[0] == "yes"}
																	line_span: r.line_span
																}]
															},
														])
														[if len(_rules) > 0 {
															name:  "panos/\(_devName)/\(_vsysName)/security"
															rules: _rules
														}]
													},
												])
											},
										])
									},
								])
							},
						])
					},
				])
			},
		])

		let _modeledSys = {"hostname": true, "ntp-servers": true, "service": true}
		let _modeledSvc = {"disable-http": true, "disable-https": true, "disable-ssh": true}
		let _modeledRuleChild = {"action": true, "from": true, "to": true, "source": true, "destination": true, "service": true, "disabled": true}
		let _unmodeled = list.Concat([
			[for r in _roots if r.tag != "config" {path: r.path, tag: r.tag, line_span: r.line_span, raw: r.raw}],
			[for n in _cfgKids if n.tag != "devices" {path: n.path, tag: n.tag, line_span: n.line_span, raw: n.raw}],
			list.Concat([for d in _cfgKids if d.tag == "devices" {
				list.Concat([
					[for c in d.children if c.tag != "entry" {path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw}],
					list.Concat([for e in d.children if e.tag == "entry" {
						list.Concat([
							[for ec in e.children if ec.tag != "deviceconfig" && ec.tag != "vsys" {path: ec.path, tag: ec.tag, line_span: ec.line_span, raw: ec.raw}],
							list.Concat([for dc in e.children if dc.tag == "deviceconfig" {
								list.Concat([
									[for dcc in dc.children if dcc.tag != "system" {path: dcc.path, tag: dcc.tag, line_span: dcc.line_span, raw: dcc.raw}],
									list.Concat([for s in dc.children if s.tag == "system" {
										list.Concat([
											[for sc in s.children if _modeledSys[sc.tag] == _|_ {path: sc.path, tag: sc.tag, line_span: sc.line_span, raw: sc.raw}],
											list.Concat([for svc in s.children if svc.tag == "service" {
												[for svcc in svc.children if _modeledSvc[svcc.tag] == _|_ {path: svcc.path, tag: svcc.tag, line_span: svcc.line_span, raw: svcc.raw}]
											}]),
											list.Concat([for ns in s.children if ns.tag == "ntp-servers" {
												list.Concat([
													[for nsc in ns.children if nsc.tag != "primary-ntp-server" && nsc.tag != "secondary-ntp-server" {path: nsc.path, tag: nsc.tag, line_span: nsc.line_span, raw: nsc.raw}],
													list.Concat([for p in ns.children if p.tag == "primary-ntp-server" || p.tag == "secondary-ntp-server" {
														[for pc in p.children if pc.tag != "ntp-server-address" || !_ntpPositional {path: pc.path, tag: pc.tag, line_span: pc.line_span, raw: pc.raw}]
													}]),
												])
											}]),
										])
									}]),
								])
							}]),
							list.Concat([for vs in e.children if vs.tag == "vsys" {
								list.Concat([for ve in vs.children if ve.tag == "entry" {
									list.Concat([
										[for vc in ve.children if vc.tag != "rulebase" {path: vc.path, tag: vc.tag, line_span: vc.line_span, raw: vc.raw}],
										list.Concat([for rb in ve.children if rb.tag == "rulebase" {
											list.Concat([
												[for rbc in rb.children if rbc.tag != "security" {path: rbc.path, tag: rbc.tag, line_span: rbc.line_span, raw: rbc.raw}],
												list.Concat([for sec in rb.children if sec.tag == "security" {
													list.Concat([
														[for secc in sec.children if secc.tag != "rules" {path: secc.path, tag: secc.tag, line_span: secc.line_span, raw: secc.raw}],
														list.Concat([for rnode in sec.children if rnode.tag == "rules" {
															list.Concat([
																for r in rnode.children if r.tag == "entry" {
																	let _acts = list.Concat([for c in r.children if c.tag == "action" {[for k, v in c.attrs if k == "text" {strings.ToLower(v)}]}])
																	let _rawAct = [if len(_acts) > 0 {_acts[0]}, ""][0]
																	let _supported = _rawAct == "allow" || _rawAct == "deny" || _rawAct == "drop"
																	if !_supported {[{path: r.path, tag: r.tag, line_span: r.line_span, raw: r.raw}]}
																	if _supported {[for rc in r.children if _modeledRuleChild[rc.tag] == _|_ {path: rc.path, tag: rc.tag, line_span: rc.line_span, raw: rc.raw}]}
																},
															])
														}]),
													])
												}]),
											])
										}]),
									])
								}])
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
					if len(_uniqDevNames) == 1 {device_context: _uniqDevNames[0]}
					vendor_syntax:              context.vendor_syntax
					syntax_family:              "xml"
					includes_implicit_defaults: context.includes_implicit_defaults
				}
				if len(_fwPolicies) > 0 {firewall_policies: _fwPolicies}
				services: {
					if _sshObserved {ssh: enabled: true}
					http_server: enabled:  _httpMgmtOn
					https_server: enabled: !_httpsDisabled
					if len(_ntpServers) > 0 {ntp: servers: _ntpServers}
				}
				unmodeled_stanzas: _unmodeled
			}
			unmodeled_stanzas: _unmodeled
			external_dependencies: [for s in _allNtpAddrs {id: "ntp-\(s)", kind: "dns_ntp", target: s, port: 123, severity: "warning", probe_plugin: "io.serviceradar.preflight-ntp-probe", ir_paths: ["services.ntp.servers"]}]
			findings: []
		}
	}

	constraints: {
		input_ir: _
		context:  _
		let _httpList = list.Concat([for k, svc in input_ir if k == "services" {[for k2, h in svc if k2 == "http_server" {h.enabled}]}])
		let _httpVal = [if len(_httpList) > 0 {_httpList[0]}, false][0]
		findings: [{
			rule_id: "ncm.hygiene.panos_http_disabled", severity: "high", ir_path: "services.http_server.enabled"
			if _httpVal {status: "fail", message: "PAN-OS HTTP management service is enabled", remediation: "Set <disable-http>yes</disable-http>"}
			if !_httpVal {status: "pass", message: "PAN-OS HTTP management service is disabled"}
		}]
		cve_rules: []
	}

	cve_rules: [{cve_id: "CVE-2024-3400", title: "Palo Alto Networks PAN-OS GlobalProtect Command Injection", severity: "critical", requires_implicit_defaults: false, vulnerable_when_path: "services.https_server.enabled", mitigated_description: "Management plane and GlobalProtect interface hardened", affected_ports: [443]}]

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
				for k, v in observed_ir.metadata if k == "device_context" {device_context: v}
				for k, v in desired_ir.metadata if k == "device_context" {device_context: v}
			}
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
		target_format: "xml"
		let _hostList = [for k, h in desired.metadata if k == "hostname" {"<hostname>\((#XmlEscape & {in: h}).out)</hostname>"}]
		let _hostXml = [if len(_hostList) > 0 {_hostList[0]}, ""][0]
		let _svcTags = list.Concat([
			for k, svc in desired if k == "services" {
				list.Concat([
					list.Concat([for sk, sv in svc if sk == "http_server" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"<disable-http>yes</disable-http>"}, if ev {"<disable-http>no</disable-http>"}]}])}]),
					list.Concat([for sk, sv in svc if sk == "https_server" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"<disable-https>yes</disable-https>"}, if ev {"<disable-https>no</disable-https>"}]}])}]),
				])
			},
		])
		let _svcXml = [if len(_svcTags) > 0 {"<service>\(strings.Join(_svcTags, ""))</service>"}, ""][0]
		let _desNtpSrvsList = list.Concat([
			for k, svc in desired if k == "services" {
				list.Concat([for sk, ntp in svc if sk == "ntp" {[for nk, srvs in ntp if nk == "servers" {srvs}]}])
			},
		])
		let _hasDesNtp = len(_desNtpSrvsList) > 0
		let _ntpList = [if _hasDesNtp {_desNtpSrvsList[0]}, []][0]
		let _obsUnm = list.Concat([for k, v in observed if k == "unmodeled_stanzas" {v}])
		let _obsNtpUnmodeled = _hasDesNtp && len([for st in _obsUnm if st.tag == "ntp-server-address" {true}]) > 0
		let _ntpTooMany = len(_ntpList) > 2
		let _ntpValid = !_ntpTooMany && !_obsNtpUnmodeled
		let _ntpXml = [
			if !_ntpValid {""},
			if len(_ntpList) == 2 {"<ntp-servers><primary-ntp-server><ntp-server-address>\((#XmlEscape & {in: _ntpList[0]}).out)</ntp-server-address></primary-ntp-server><secondary-ntp-server><ntp-server-address>\((#XmlEscape & {in: _ntpList[1]}).out)</ntp-server-address></secondary-ntp-server></ntp-servers>"},
			if len(_ntpList) == 1 {"<ntp-servers><primary-ntp-server><ntp-server-address>\((#XmlEscape & {in: _ntpList[0]}).out)</ntp-server-address></primary-ntp-server></ntp-servers>"},
			"",
		][0]
		let _sysXml = [if _hostXml != "" || _svcXml != "" || _ntpXml != "" {"<deviceconfig><system>\(_hostXml)\(_svcXml)\(_ntpXml)</system></deviceconfig>"}, ""][0]
		let _fpList = list.Concat([for k, fps in desired if k == "firewall_policies" {fps}])
		let _vsysEntries = [
			for fp in _fpList {
				let _parts = strings.Split(fp.name, "/")
				let _ctxValid = [if len(_parts) == 4 {_parts[0] == "panos" && _parts[3] == "security" && _parts[1] != "" && _parts[2] != ""}, false][0]
				let _ctxCheck = {ok: true, if !_ctxValid {ok: false}}
				let _devName = [if _ctxValid {_parts[1]}, ""][0]
				let _vsysName = [if _ctxValid {_parts[2]}, ""][0]
				let _rulesXml = strings.Join([
					for r in fp.rules {
						let _validAct = r.action & ("allow" | "deny" | "drop")
						let _from = list.Concat([for fk, fv in r if fk == "src_zones" if len(fv) > 0 {["<from>\(strings.Join([for z in fv {"<member>\((#XmlEscape & {in: z}).out)</member>"}], ""))</from>"]}])
						let _to = list.Concat([for fk, fv in r if fk == "dst_zones" if len(fv) > 0 {["<to>\(strings.Join([for z in fv {"<member>\((#XmlEscape & {in: z}).out)</member>"}], ""))</to>"]}])
						let _src = list.Concat([for fk, fv in r if fk == "src_addrs" if len(fv) > 0 {["<source>\(strings.Join([for a in fv {"<member>\((#XmlEscape & {in: a}).out)</member>"}], ""))</source>"]}])
						let _dst = list.Concat([for fk, fv in r if fk == "dst_addrs" if len(fv) > 0 {["<destination>\(strings.Join([for a in fv {"<member>\((#XmlEscape & {in: a}).out)</member>"}], ""))</destination>"]}])
						let _svc = list.Concat([for fk, fv in r if fk == "services" if len(fv) > 0 {["<service>\(strings.Join([for s in fv {"<member>\((#XmlEscape & {in: s}).out)</member>"}], ""))</service>"]}])
						let _dis = list.Concat([for fk, fv in r if fk == "disabled" {[if fv {"<disabled>yes</disabled>"}, if !fv {"<disabled>no</disabled>"}]}])
						"<entry name=\"\((#XmlEscape & {in: r.name}).out)\">\(strings.Join(list.Concat([_from, _to, _src, _dst, _svc]), ""))<action>\(_validAct)</action>\(strings.Join(_dis, ""))</entry>"
					},
				], "")
				if _ctxCheck.ok {
					dev: _devName
					xml: "<entry name=\"\((#XmlEscape & {in: _vsysName}).out)\"><rulebase><security><rules>\(_rulesXml)</rules></security></rulebase></entry>"
				}
			},
		]
		let _desMetaDevs = [for k, v in desired.metadata if k == "device_context" if v != "" {v}]
		let _obsMetaDevs = list.Concat([for mk, mv in observed if mk == "metadata" {[for k, v in mv if k == "device_context" if v != "" {v}]}])
		let _obsFpDevsRaw = list.Concat([
			for k, fps in observed if k == "firewall_policies" {
				list.Concat([
					for fp in fps {
						let _p = strings.Split(fp.name, "/")
						list.Concat([for _ in [1] if len(_p) == 4 {[if _p[0] == "panos" && _p[3] == "security" && _p[1] != "" {_p[1]}]}])
					},
				])
			},
		])
		let _obsFpDevs = [for idx, d in _obsFpDevsRaw if len([for j, prev in _obsFpDevsRaw if j < idx && prev == d {true}]) == 0 {d}]
		let _obsDevs = [if len(_obsMetaDevs) > 0 {_obsMetaDevs}, _obsFpDevs][0]
		let _desPolicyDevs = [for idx, ve in _vsysEntries if len([for j, prev in _vsysEntries if j < idx && prev.dev == ve.dev {true}]) == 0 {ve.dev}]
		let _sysAmbiguous = _sysXml != "" && len(_desMetaDevs) == 0 && (len(_desPolicyDevs) > 1 || (len(_desPolicyDevs) == 0 && len(_obsDevs) > 1))
		let _sysCheck = {ok: true, if _sysAmbiguous {ok: false}}
		let _sysTargetDev = [
			if len(_desMetaDevs) == 1 {_desMetaDevs[0]},
			if len(_desPolicyDevs) == 1 {_desPolicyDevs[0]},
			if len(_obsDevs) == 1 {_obsDevs[0]},
			"localhost.localdomain",
		][0]
		let _rawDevNames = [
			if _sysXml != "" {list.Concat([[_sysTargetDev], _desPolicyDevs])},
			if len(_desPolicyDevs) > 0 {_desPolicyDevs},
			[_sysTargetDev],
		][0]
		let _devNames = [for idx, d in _rawDevNames if len([for j, prev in _rawDevNames if j < idx && prev == d {true}]) == 0 {d}]
		let _devicesXml = strings.Join([
			for dn in _devNames if _sysCheck.ok {
				let _devSys = [if _sysXml != "" && dn == _sysTargetDev {_sysXml}, ""][0]
				let _devVsys = [for ve in _vsysEntries if ve.dev == dn {ve.xml}]
				let _vsysXml = [if len(_devVsys) > 0 {"<vsys>\(strings.Join(_devVsys, ""))</vsys>"}, ""][0]
				"<entry name=\"\((#XmlEscape & {in: dn}).out)\">\(_devSys)\(_vsysXml)</entry>"
			},
		], "")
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
		let _obsNtpSrvs = list.Concat([
			for k, svc in observed if k == "services" {
				list.Concat([for sk, ntp in svc if sk == "ntp" {list.Concat([for nk, srvs in ntp if nk == "servers" {srvs}])}])
			},
		])
		let _ntpRem = len(list.Concat([
			for k, svc in desired if k == "services" {
				list.Concat([
					for sk, ntp in svc if sk == "ntp" {
						list.Concat([
							for nk, srvs in ntp if nk == "servers" {
								let _desNtpSet = {for s in srvs {"k:\(s)": true}}
								[for os in _obsNtpSrvs if _desNtpSet["k:\(os)"] == _|_ {true}]
							},
						])
					},
				])
			},
		])) > 0
		let _remCheck = {ok: true, if _fpRem || _fwRuleIssues || _ntpRem || _ntpTooMany || _obsNtpUnmodeled {ok: false}}
		commands:     []
		payload_text: [if _remCheck.ok {"<config><devices>\(_devicesXml)</devices></config>"}][0]
		payload_json: null
	}
}

package pack

import (
	"crypto/sha256"
	"encoding/hex"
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

#Pack: schema.#PackContract & {
	meta: {
		pack_id:       "io.serviceradar.ncm.juniper-junos-xml"
		version:       "1.0.0"
		vendor_syntax: "juniper_junos"
		syntax_family: "xml"
		egress_format: "xml"
	}

	ingest: {
		input_ast: _
		context:   _
		let _roots = input_ast.root.children
		let _cfgKids = list.Concat([for r in _roots if r.tag == "configuration" && r.attrs["inactive"] == _|_ {r.children}])

		let _hostnames = list.Concat([
			for s in _cfgKids if s.tag == "system" && s.attrs["inactive"] == _|_ {
				list.Concat([for h in s.children if h.tag == "host-name" && h.attrs["inactive"] == _|_ {[for k, v in h.attrs if k == "text" {v}]}])
			},
		])

		let _interfaces = list.Concat([
			for ifs in _cfgKids if ifs.tag == "interfaces" && ifs.attrs["inactive"] == _|_ {
				list.Concat([
					for iface in ifs.children if iface.tag == "interface" && iface.attrs["inactive"] == _|_ {
						let _names = list.Concat([for c in iface.children if c.tag == "name" && c.attrs["inactive"] == _|_ {[for k, v in c.attrs if k == "text" {v}]}])
						let _ifdDisabled = len([for c in iface.children if c.tag == "disable" && c.attrs["inactive"] == _|_ {true}]) > 0
						let _ifdDescs = list.Concat([for c in iface.children if c.tag == "description" && c.attrs["inactive"] == _|_ {[for k, v in c.attrs if k == "text" {v}]}])
						let _units = [for u in iface.children if u.tag == "unit" && u.attrs["inactive"] == _|_ {u}]
						list.Concat([
							for _ in [1] if len(_names) > 0 && (len(_units) == 0 || _ifdDisabled || len(_ifdDescs) > 0) {
								[{
									name: _names[0]
									if len(_ifdDescs) > 0 {description: _ifdDescs[0]}
									enabled:   !_ifdDisabled
									line_span: iface.line_span
								}]
							},
							for _ in [1] if len(_names) > 0 && len(_units) > 0 {
								list.Concat([
									for u in _units {
										let _unames = list.Concat([for uc in u.children if uc.tag == "name" && uc.attrs["inactive"] == _|_ {[for k, v in uc.attrs if k == "text" {v}]}])
										let _udescs = list.Concat([for uc in u.children if uc.tag == "description" && uc.attrs["inactive"] == _|_ {[for k, v in uc.attrs if k == "text" {v}]}])
										let _uaddrs = list.Concat([
											for fam in u.children if fam.tag == "family" && fam.attrs["inactive"] == _|_ {
												list.Concat([for inet in fam.children if inet.tag == "inet" && inet.attrs["inactive"] == _|_ {
													list.Concat([for addr in inet.children if addr.tag == "address" && addr.attrs["inactive"] == _|_ {
														list.Concat([for an in addr.children if an.tag == "name" && an.attrs["inactive"] == _|_ {[for k, v in an.attrs if k == "text" {v}]}])
													}])
												}])
											},
										])
										let _udisabled = len([for uc in u.children if uc.tag == "disable" && uc.attrs["inactive"] == _|_ {true}]) > 0
										[if len(_unames) > 0 {
											name: "\(_names[0]).\(_unames[0])"
											if len(_udescs) > 0 {description: _udescs[0]}
											if len(_uaddrs) > 0 {ipv4_addresses: _uaddrs}
											enabled:   !_udisabled
											line_span: u.line_span
										}]
									},
								])
							},
						])
					},
				])
			},
		])

		let _snmpCommunities = list.Concat([
			for sn in _cfgKids if sn.tag == "snmp" && sn.attrs["inactive"] == _|_ {
				list.Concat([
					for comm in sn.children if comm.tag == "community" && comm.attrs["inactive"] == _|_ {
						let _names = list.Concat([for c in comm.children if c.tag == "name" && c.attrs["inactive"] == _|_ {[for k, v in c.attrs if k == "text" {v}]}])
						let _rw = len(list.Concat([for c in comm.children if c.tag == "authorization" && c.attrs["inactive"] == _|_ {list.Concat([for k, v in c.attrs if k == "text" {[if v == "read-write" {true}]}])}])) > 0
						[if len(_names) > 0 {
							let _digest = hex.Encode(sha256.Sum256(_names[0]))
							access: [if _rw {"rw"}, "ro"][0]
							community_meta: {present: true, format: "plaintext", sha256_prefix: strings.SliceRunes(_digest, 0, 12)}
						}]
					},
				])
			},
		])

		let _ntpServers = list.Concat([
			for s in _cfgKids if s.tag == "system" && s.attrs["inactive"] == _|_ {
				list.Concat([for n in s.children if n.tag == "ntp" && n.attrs["inactive"] == _|_ {list.Concat([for srv in n.children if srv.tag == "server" && srv.attrs["inactive"] == _|_ {list.Concat([for nm in srv.children if nm.tag == "name" {[for k, v in nm.attrs if k == "text" {v}]}])}])}])
			},
		])

		let _webHttpOn = len(list.Concat([for s in _cfgKids if s.tag == "system" && s.attrs["inactive"] == _|_ {list.Concat([for sv in s.children if sv.tag == "services" && sv.attrs["inactive"] == _|_ {list.Concat([for w in sv.children if w.tag == "web-management" && w.attrs["inactive"] == _|_ {[for p in w.children if p.tag == "http" && p.attrs["inactive"] == _|_ {true}]}])}])}])) > 0
		let _webHttpsOn = len(list.Concat([for s in _cfgKids if s.tag == "system" && s.attrs["inactive"] == _|_ {list.Concat([for sv in s.children if sv.tag == "services" && sv.attrs["inactive"] == _|_ {list.Concat([for w in sv.children if w.tag == "web-management" && w.attrs["inactive"] == _|_ {[for p in w.children if p.tag == "https" && p.attrs["inactive"] == _|_ {true}]}])}])}])) > 0
		let _telnetOn = len(list.Concat([for s in _cfgKids if s.tag == "system" && s.attrs["inactive"] == _|_ {list.Concat([for sv in s.children if sv.tag == "services" && sv.attrs["inactive"] == _|_ {[for t in sv.children if t.tag == "telnet" && t.attrs["inactive"] == _|_ {true}]}])}])) > 0
		let _sshOn = len(list.Concat([for s in _cfgKids if s.tag == "system" && s.attrs["inactive"] == _|_ {list.Concat([for sv in s.children if sv.tag == "services" && sv.attrs["inactive"] == _|_ {[for sh in sv.children if sh.tag == "ssh" && sh.attrs["inactive"] == _|_ {true}]}])}])) > 0

		let _modeledTags = {"system": true, "interfaces": true, "snmp": true}
		let _modeledSys = {"host-name": true, "ntp": true, "services": true}
		let _modeledSvc = {"web-management": true, "ssh": true, "telnet": true}
		let _modeledIfChild = {"name": true, "description": true, "disable": true, "unit": true}
		let _modeledUnitChild = {"name": true, "description": true, "disable": true, "family": true}
		let _unmodeled = list.Concat([
			[for r in _roots if r.tag != "configuration" || r.attrs["inactive"] != _|_ {path: r.path, tag: r.tag, line_span: r.line_span, raw: r.raw}],
			[for n in _cfgKids if _modeledTags[n.tag] == _|_ || n.attrs["inactive"] != _|_ {path: n.path, tag: n.tag, line_span: n.line_span, raw: n.raw}],
			list.Concat([for s in _cfgKids if s.tag == "system" && s.attrs["inactive"] == _|_ {
				list.Concat([
					[for sc in s.children if _modeledSys[sc.tag] == _|_ || sc.attrs["inactive"] != _|_ {path: sc.path, tag: sc.tag, line_span: sc.line_span, raw: sc.raw}],
					list.Concat([for sv in s.children if sv.tag == "services" && sv.attrs["inactive"] == _|_ {
						list.Concat([
							[for svc in sv.children if _modeledSvc[svc.tag] == _|_ || svc.attrs["inactive"] != _|_ || (svc.tag == "web-management" && len([for p in svc.children if (p.tag == "http" || p.tag == "https") && p.attrs["inactive"] == _|_ {true}]) == 0) {path: svc.path, tag: svc.tag, line_span: svc.line_span, raw: svc.raw}],
							list.Concat([for svc in sv.children if (svc.tag == "ssh" || svc.tag == "telnet") && svc.attrs["inactive"] == _|_ {
								[for sc in svc.children {path: sc.path, tag: sc.tag, line_span: sc.line_span, raw: sc.raw}]
							}]),
							list.Concat([for w in sv.children if w.tag == "web-management" && w.attrs["inactive"] == _|_ && len([for p in w.children if (p.tag == "http" || p.tag == "https") && p.attrs["inactive"] == _|_ {true}]) > 0 {
								list.Concat([
									[for wc in w.children if (wc.tag != "http" && wc.tag != "https") || wc.attrs["inactive"] != _|_ {path: wc.path, tag: wc.tag, line_span: wc.line_span, raw: wc.raw}],
									list.Concat([for p in w.children if (p.tag == "http" || p.tag == "https") && p.attrs["inactive"] == _|_ {
										[for pc in p.children {path: pc.path, tag: pc.tag, line_span: pc.line_span, raw: pc.raw}]
									}]),
								])
							}]),
						])
					}]),
					list.Concat([for n in s.children if n.tag == "ntp" && n.attrs["inactive"] == _|_ {
						list.Concat([
							[for nc in n.children if nc.tag != "server" || nc.attrs["inactive"] != _|_ {path: nc.path, tag: nc.tag, line_span: nc.line_span, raw: nc.raw}],
							list.Concat([for srv in n.children if srv.tag == "server" && srv.attrs["inactive"] == _|_ {
								let _srvHasName = len([for sc in srv.children if sc.tag == "name" && sc.attrs["inactive"] == _|_ {true}]) > 0
								list.Concat([
									[for _ in [1] if !_srvHasName {path: srv.path, tag: srv.tag, line_span: srv.line_span, raw: srv.raw}],
									[for _ in [1] if _srvHasName for sc in srv.children if sc.tag != "name" || sc.attrs["inactive"] != _|_ {path: sc.path, tag: sc.tag, line_span: sc.line_span, raw: sc.raw}],
								])
							}]),
						])
					}]),
				])
			}]),
			list.Concat([for ifs in _cfgKids if ifs.tag == "interfaces" && ifs.attrs["inactive"] == _|_ {
				list.Concat([
					[for c in ifs.children if c.tag != "interface" || c.attrs["inactive"] != _|_ {path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw}],
					list.Concat([for iface in ifs.children if iface.tag == "interface" && iface.attrs["inactive"] == _|_ {
						let _ifHasName = len([for ic in iface.children if ic.tag == "name" && ic.attrs["inactive"] == _|_ {true}]) > 0
						list.Concat([
							[for _ in [1] if !_ifHasName {path: iface.path, tag: iface.tag, line_span: iface.line_span, raw: iface.raw}],
							[for _ in [1] if _ifHasName for ic in iface.children if _modeledIfChild[ic.tag] == _|_ || ic.attrs["inactive"] != _|_ {path: ic.path, tag: ic.tag, line_span: ic.line_span, raw: ic.raw}],
							list.Concat([for _ in [1] if _ifHasName for u in iface.children if u.tag == "unit" && u.attrs["inactive"] == _|_ {
								let _uHasName = len([for uc in u.children if uc.tag == "name" && uc.attrs["inactive"] == _|_ {true}]) > 0
								list.Concat([
									[for _ in [1] if !_uHasName {path: u.path, tag: u.tag, line_span: u.line_span, raw: u.raw}],
									[for _ in [1] if _uHasName for uc in u.children if _modeledUnitChild[uc.tag] == _|_ || uc.attrs["inactive"] != _|_ {path: uc.path, tag: uc.tag, line_span: uc.line_span, raw: uc.raw}],
									list.Concat([for _ in [1] if _uHasName for fam in u.children if fam.tag == "family" && fam.attrs["inactive"] == _|_ {
										list.Concat([
											[for fc in fam.children if fc.tag != "inet" || fc.attrs["inactive"] != _|_ {path: fc.path, tag: fc.tag, line_span: fc.line_span, raw: fc.raw}],
											list.Concat([for inet in fam.children if inet.tag == "inet" && inet.attrs["inactive"] == _|_ {
												list.Concat([
													[for ic in inet.children if ic.tag != "address" || ic.attrs["inactive"] != _|_ {path: ic.path, tag: ic.tag, line_span: ic.line_span, raw: ic.raw}],
													list.Concat([for addr in inet.children if addr.tag == "address" && addr.attrs["inactive"] == _|_ {
														let _addrHasName = len([for ac in addr.children if ac.tag == "name" && ac.attrs["inactive"] == _|_ {true}]) > 0
														list.Concat([
															[for _ in [1] if !_addrHasName {path: addr.path, tag: addr.tag, line_span: addr.line_span, raw: addr.raw}],
															[for _ in [1] if _addrHasName for ac in addr.children if ac.tag != "name" || ac.attrs["inactive"] != _|_ {path: ac.path, tag: ac.tag, line_span: ac.line_span, raw: ac.raw}],
														])
													}]),
												])
											}]),
										])
									}]),
								])
							}]),
						])
					}]),
				])
			}]),
			list.Concat([for sn in _cfgKids if sn.tag == "snmp" && sn.attrs["inactive"] == _|_ {
				list.Concat([
					[for sc in sn.children if sc.tag != "community" || sc.attrs["inactive"] != _|_ {path: sc.path, tag: sc.tag, line_span: sc.line_span, raw: sc.raw}],
					list.Concat([for comm in sn.children if comm.tag == "community" && comm.attrs["inactive"] == _|_ {
						let _commHasName = len([for cc in comm.children if cc.tag == "name" && cc.attrs["inactive"] == _|_ {true}]) > 0
						list.Concat([
							[for _ in [1] if !_commHasName {path: comm.path, tag: comm.tag, line_span: comm.line_span, raw: comm.raw}],
							[for _ in [1] if _commHasName for cc in comm.children if (cc.tag != "name" && cc.tag != "authorization") || cc.attrs["inactive"] != _|_ {path: cc.path, tag: cc.tag, line_span: cc.line_span, raw: cc.raw}],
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
					syntax_family:              "xml"
					includes_implicit_defaults: context.includes_implicit_defaults
				}
				if len(_interfaces) > 0 {interfaces: _interfaces}
				services: {
					if _sshOn {ssh: enabled: true}
					telnet: enabled:       _telnetOn
					http_server: enabled:  _webHttpOn
					https_server: enabled: _webHttpsOn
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
		let _httpOn = [if len(_httpList) > 0 {_httpList[0]}, false][0]
		let _httpsList = list.Concat([for k, svc in input_ir if k == "services" {[for k2, hs in svc if k2 == "https_server" {hs.enabled}]}])
		let _httpsOn = [if len(_httpsList) > 0 {_httpsList[0]}, false][0]
		let _webOn = _httpOn || _httpsOn
		let _telnetList = list.Concat([for k, svc in input_ir if k == "services" {[for k2, tn in svc if k2 == "telnet" {tn.enabled}]}])
		let _telnetOn = [if len(_telnetList) > 0 {_telnetList[0]}, false][0]
		findings: [
			{rule_id: "ncm.hygiene.junos_telnet_disabled", severity: "high", ir_path: "services.telnet.enabled", if _telnetOn {status: "fail", message: "Junos telnet service is enabled", remediation: "Remove <telnet/> under <system><services>"}, if !_telnetOn {status: "pass", message: "Junos telnet service is disabled"}},
			{rule_id: "ncm.hygiene.junos_jweb_restricted", severity: "high", ir_path: "services.https_server.enabled", if _webOn {status: "fail", message: "Junos J-Web management UI is enabled", remediation: "Remove <https/> under <system><services><web-management>"}, if !_webOn {status: "pass", message: "Junos J-Web management UI is disabled"}},
		]
		cve_rules: []
	}

	cve_rules: [{cve_id: "CVE-2023-36845", title: "Juniper Junos OS J-Web Pre-Auth RCE", severity: "critical", requires_implicit_defaults: false, vulnerable_when_path: "services.https_server.enabled", mitigated_description: "J-Web disabled in XML configuration", affected_ports: [80, 443]}]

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
		let _hostList = [for k, h in desired.metadata if k == "hostname" {"<host-name>\((#XmlEscape & {in: h}).out)</host-name>"}]
		let _hostXml = [if len(_hostList) > 0 {_hostList[0]}, ""][0]
		let _wmParts = list.Concat([
			for k, svc in desired if k == "services" {
				list.Concat([
					list.Concat([for sk, sv in svc if sk == "http_server" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"<http operation=\"delete\"/>"}, if ev {"<http/>"}]}])}]),
					list.Concat([for sk, sv in svc if sk == "https_server" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"<https operation=\"delete\"/>"}, if ev {"<https/>"}]}])}]),
				])
			},
		])
		let _wmXml = [if len(_wmParts) > 0 {"<web-management>\(strings.Join(_wmParts, ""))</web-management>"}, ""][0]
		let _svcXmlParts = list.Concat([
			for k, svc in desired if k == "services" {
				list.Concat([
					list.Concat([for sk, sv in svc if sk == "telnet" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"<telnet operation=\"delete\"/>"}, if ev {"<telnet/>"}]}])}]),
					[if _wmXml != "" {_wmXml}],
					list.Concat([for sk, sv in svc if sk == "ssh" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"<ssh operation=\"delete\"/>"}, if ev {"<ssh/>"}]}])}]),
				])
			},
		])
		let _servicesXml = [if len(_svcXmlParts) > 0 {"<services>\(strings.Join(_svcXmlParts, ""))</services>"}, ""][0]
		let _ntpParts = list.Concat([
			for k, svc in desired if k == "services" {
				list.Concat([for sk, ntp in svc if sk == "ntp" {list.Concat([for nk, srvs in ntp if nk == "servers" {[for s in srvs {"<server><name>\((#XmlEscape & {in: s}).out)</name></server>"}]}])}])
			},
		])
		let _ntpXml = [if len(_ntpParts) > 0 {"<ntp>\(strings.Join(_ntpParts, ""))</ntp>"}, ""][0]
		let _obsDisabledIfds = {
			for k, ifaces in observed if k == "interfaces" {
				for oi in ifaces if !strings.Contains(oi.name, ".") {
					for fk, fv in oi if fk == "enabled" if !fv {"\(oi.name)": true}
				}
			}
		}
		let _desEnabledIfds = {
			for k, ifaces in desired if k == "interfaces" {
				for di in ifaces if !strings.Contains(di.name, ".") {
					for fk, fv in di if fk == "enabled" if fv {"\(di.name)": true}
				}
			}
		}
		let _ifaceXml = strings.Join(list.Concat([
			for k, ifaces in desired if k == "interfaces" {
				[for iface in ifaces {
					let _parts = strings.Split(iface.name, ".")
					let _hasUnit = [if len(_parts) == 2 {_parts[0] != "" && _parts[1] != ""}, false][0]
					let _ipList = list.Concat([for fk, fv in iface if fk == "ipv4_addresses" {fv}])
					let _enabling = len([for fk, fv in iface if fk == "enabled" if fv {true}]) > 0
					let _ambiguousEnable = _hasUnit && _enabling && _obsDisabledIfds[_parts[0]] != _|_ && _desEnabledIfds[_parts[0]] == _|_
					let _unitCheck = {ok: true, if (len(_ipList) > 0 && !_hasUnit) || _ambiguousEnable {ok: false}}
					let _escIfd = (#XmlEscape & {in: _parts[0]}).out
					let _descs = [for fk, fv in iface if fk == "description" {"<description>\((#XmlEscape & {in: fv}).out)</description>"}]
					let _desc = [if len(_descs) > 0 {_descs[0]}, ""][0]
					let _disList = list.Concat([for fk, fv in iface if fk == "enabled" {[if !fv {"<disable/>"}, if fv {"<disable operation=\"delete\"/>"}]}])
					let _dis = [if len(_disList) > 0 {_disList[0]}, ""][0]
					let _addrXml = [if len(_ipList) > 0 {"<family><inet>\(strings.Join([for ip in _ipList {"<address><name>\((#XmlEscape & {in: ip}).out)</name></address>"}], ""))</inet></family>"}, ""][0]
					if _hasUnit && _unitCheck.ok {
						"<interface><name>\(_escIfd)</name><unit><name>\((#XmlEscape & {in: _parts[1]}).out)</name>\(_desc)\(_addrXml)\(_dis)</unit></interface>"
					}
					if !_hasUnit && _unitCheck.ok {
						"<interface><name>\(_escIfd)</name>\(_desc)\(_dis)</interface>"
					}
				}]
			},
		]), "")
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
		let _remCheck = {ok: true, if _ifaceRem || _ifaceIpRem || _ntpRem {ok: false}}
		commands:     []
		payload_text: [if _remCheck.ok {"<configuration><system>\(_hostXml)\(_servicesXml)\(_ntpXml)</system><interfaces>\(_ifaceXml)</interfaces></configuration>"}][0]
		payload_json: null
	}
}

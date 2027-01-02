package pack

import (
	"encoding/json"
	"list"
	"strings"
	"serviceradar.dev/ncm/schema"
)

#Pack: schema.#PackContract & {
	meta: {
		pack_id:       "io.serviceradar.ncm.openconfig-gnmi"
		version:       "1.0.0"
		vendor_syntax: "openconfig_gnmi"
		syntax_family: "json_ietf"
		egress_format: "json_ietf"
	}

	ingest: {
		input_ast: _
		context:   _
		let _nodes = input_ast.root.children

		let _hostnames = list.Concat([
			for n in _nodes if n.tag == "openconfig-system:system" || n.tag == "system" {
				list.Concat([for c in n.children if c.tag == "config" {list.Concat([for h in c.children if h.tag == "hostname" {[for k, v in h.attrs if k == "value" {v}]}])}])
			},
		])

		let _interfaces = list.Concat([
			for n in _nodes if n.tag == "openconfig-interfaces:interfaces" || n.tag == "interfaces" {
				list.Concat([
					for lst in n.children if lst.tag == "interface" {
						list.Concat([
							for item in lst.children {
								let _names = list.Concat([for c in item.children if c.tag == "name" {[for k, v in c.attrs if k == "value" {v}]}])
								let _descs = list.Concat([for cfg in item.children if cfg.tag == "config" {list.Concat([for d in cfg.children if d.tag == "description" {[for k, v in d.attrs if k == "value" {v}]}])}])
								let _enabled = list.Concat([for cfg in item.children if cfg.tag == "config" {list.Concat([for e in cfg.children if e.tag == "enabled" {[for k, v in e.attrs if k == "value" {v == "true"}]}])}])
								[if len(_names) > 0 {
									name:      _names[0]
									if len(_descs) > 0 {description: _descs[0]}
									if len(_enabled) > 0 {enabled: _enabled[0]}
									line_span: item.line_span
								}]
							},
						])
					},
				])
			},
		])

		let _ntpServers = list.Concat([
			for n in _nodes if n.tag == "openconfig-system:system" || n.tag == "system" {
				list.Concat([
					for ntp in n.children if ntp.tag == "ntp" {
						list.Concat([
							for srvs in ntp.children if srvs.tag == "servers" {
								list.Concat([for srv in srvs.children if srv.tag == "server" {list.Concat([for item in srv.children {list.Concat([for addr in item.children if addr.tag == "address" {[for k, v in addr.attrs if k == "value" {v}]}])}])}])
							},
						])
					},
				])
			},
		])

		let _sshEnableVals = list.Concat([
			for n in _nodes if n.tag == "openconfig-system:system" || n.tag == "system" {
				list.Concat([
					for s in n.children if s.tag == "ssh-server" || s.tag == "openconfig-system:ssh-server" {
						list.Concat([
							for cfg in s.children if cfg.tag == "config" {
								list.Concat([for e in cfg.children if e.tag == "enable" || e.tag == "enabled" {[for k, v in e.attrs if k == "value" {v == "true"}]}])
							},
						])
					},
				])
			},
		])

		let _modeledTags = {"openconfig-system:system": true, "system": true, "openconfig-interfaces:interfaces": true, "interfaces": true}
		let _modeledSys = {"config": true, "ntp": true, "ssh-server": true, "openconfig-system:ssh-server": true}
		let _modeledIfCfg = {"name": true, "description": true, "enabled": true}
		let _unmodeled = list.Concat([
			[for n in _nodes if _modeledTags[n.tag] == _|_ {path: n.path, tag: n.tag, line_span: n.line_span, raw: n.raw}],
			list.Concat([for n in _nodes if n.tag == "openconfig-system:system" || n.tag == "system" {
				list.Concat([
					[for sc in n.children if _modeledSys[sc.tag] == _|_ {path: sc.path, tag: sc.tag, line_span: sc.line_span, raw: sc.raw}],
					list.Concat([for cfg in n.children if cfg.tag == "config" {
						[for hc in cfg.children if hc.tag != "hostname" {path: hc.path, tag: hc.tag, line_span: hc.line_span, raw: hc.raw}]
					}]),
					list.Concat([for ntp in n.children if ntp.tag == "ntp" {
						list.Concat([
							[for nc in ntp.children if nc.tag != "servers" {path: nc.path, tag: nc.tag, line_span: nc.line_span, raw: nc.raw}],
							list.Concat([for srvs in ntp.children if srvs.tag == "servers" {
								list.Concat([
									[for sc in srvs.children if sc.tag != "server" {path: sc.path, tag: sc.tag, line_span: sc.line_span, raw: sc.raw}],
									list.Concat([for lst in srvs.children if lst.tag == "server" {
										list.Concat([for item in lst.children {
											let _hasAddr = len([for ic in item.children if ic.tag == "address" {true}]) > 0
											list.Concat([
												[for ic in item.children if ic.tag != "address" && ic.tag != "config" {path: ic.path, tag: ic.tag, line_span: ic.line_span, raw: ic.raw}],
												list.Concat([for cfg in item.children if cfg.tag == "config" {
													[for cc in cfg.children if cc.tag != "address" || !_hasAddr {path: cc.path, tag: cc.tag, line_span: cc.line_span, raw: cc.raw}]
												}]),
											])
										}])
									}]),
								])
							}]),
						])
					}]),
					list.Concat([for s in n.children if s.tag == "ssh-server" || s.tag == "openconfig-system:ssh-server" {
						list.Concat([
							[for sc in s.children if sc.tag != "config" {path: sc.path, tag: sc.tag, line_span: sc.line_span, raw: sc.raw}],
							list.Concat([for cfg in s.children if cfg.tag == "config" {
								[for cc in cfg.children if cc.tag != "enable" && cc.tag != "enabled" {path: cc.path, tag: cc.tag, line_span: cc.line_span, raw: cc.raw}]
							}]),
						])
					}]),
				])
			}]),
			list.Concat([for n in _nodes if n.tag == "openconfig-interfaces:interfaces" || n.tag == "interfaces" {
				list.Concat([
					[for c in n.children if c.tag != "interface" {path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw}],
					list.Concat([for lst in n.children if lst.tag == "interface" {
						list.Concat([for item in lst.children {
							list.Concat([
								[for ic in item.children if ic.tag != "name" && ic.tag != "config" {path: ic.path, tag: ic.tag, line_span: ic.line_span, raw: ic.raw}],
								list.Concat([for cfg in item.children if cfg.tag == "config" {
									[for cc in cfg.children if _modeledIfCfg[cc.tag] == _|_ {path: cc.path, tag: cc.tag, line_span: cc.line_span, raw: cc.raw}]
								}]),
							])
						}])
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
					syntax_family:              "json_ietf"
					includes_implicit_defaults: context.includes_implicit_defaults
				}
				if len(_interfaces) > 0 {interfaces: _interfaces}
				services: {
					if len(_sshEnableVals) > 0 {ssh: enabled: _sshEnableVals[0]}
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
		let _sshList = list.Concat([for k, svc in input_ir if k == "services" {[for k2, sh in svc if k2 == "ssh" {sh.enabled}]}])
		let _isScoped = len([for k, v in context if k == "config_kind" && v == "scoped_gnmi" {true}]) > 0
		let _scopes = list.Concat([for k, v in context if k == "scope_paths" {v}])
		let _sshInScope = !_isScoped || len(_sshList) > 0 || len(list.Concat([
			for sp in _scopes {
				let _trim = strings.TrimSpace(sp)
				let _rel = strings.Trim(_trim, "/")
				[if _trim == "/" || _rel == "system" || _rel == "openconfig-system:system" || _rel == "system/ssh-server" || strings.HasPrefix(_rel, "system/ssh-server/") || _rel == "openconfig-system:system/ssh-server" || strings.HasPrefix(_rel, "openconfig-system:system/ssh-server/") || _rel == "system/openconfig-system:ssh-server" || strings.HasPrefix(_rel, "system/openconfig-system:ssh-server/") {true}]
			},
		])) > 0
		let _sshOn = [if len(_sshList) > 0 {_sshList[0]}, false][0]
		findings: [if _sshInScope {
			rule_id: "ncm.hygiene.openconfig_ssh_enabled", severity: "medium", ir_path: "services.ssh.enabled"
			if _sshOn {status: "pass", message: "OpenConfig SSH server enabled"}
			if !_sshOn {status: "fail", message: "OpenConfig SSH server is disabled or not configured", remediation: "Enable openconfig-system:ssh-server"}
		}]
		cve_rules: []
	}

	cve_rules: []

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
		target_format: "json_ietf"
		let _hostList = [for k, h in desired.metadata if k == "hostname" {h}]
		let _sshList = list.Concat([for k, svc in desired if k == "services" {[for sk, sh in svc if sk == "ssh" {sh.enabled}]}])
		let _ntpList = list.Concat([for k, svc in desired if k == "services" {list.Concat([for sk, ntp in svc if sk == "ntp" {list.Concat([for nk, srvs in ntp if nk == "servers" {srvs}])}])}])
		let _hasSys = len(_hostList) > 0 || len(_sshList) > 0 || len(_ntpList) > 0
		let _ocPayload = {
			if _hasSys {
				"openconfig-system:system": {
					if len(_hostList) > 0 {config: hostname: _hostList[0]}
					if len(_sshList) > 0 {"ssh-server": config: enable: _sshList[0]}
					if len(_ntpList) > 0 {ntp: servers: server: [for s in _ntpList {address: s, config: address: s}]}
				}
			}
			for k, ifaces in desired if k == "interfaces" {
				"openconfig-interfaces:interfaces": interface: [
					for iface in ifaces {
						name: iface.name
						config: {
							name: iface.name
							for fk, fv in iface if fk == "description" {description: fv}
							for fk, fv in iface if fk == "enabled" {enabled: fv}
						}
					},
				]
			}
		}
		let _obsIfaces = list.Concat([for k, v in observed if k == "interfaces" {v}])
		let _desIfaceSet = {for k, v in desired if k == "interfaces" {for iface in v {"k:\(iface.name)": true}}}
		let _ifaceRem = len(list.Concat([
			for k, _ in desired if k == "interfaces" {
				[for oi in _obsIfaces if _desIfaceSet["k:\(oi.name)"] == _|_ {true}]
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
		let _remCheck = {ok: true, if _ifaceRem || _ntpRem {ok: false}}
		commands:     []
		payload_text: [if _remCheck.ok {json.Marshal(_ocPayload)}][0]
		payload_json: [if _remCheck.ok {_ocPayload}][0]
	}
}

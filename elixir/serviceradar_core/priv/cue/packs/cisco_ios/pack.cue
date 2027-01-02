package pack

import (
	"list"
	"strconv"
	"strings"
	"serviceradar.dev/ncm/schema"
)

#Pack: schema.#PackContract & {
	meta: {
		pack_id:       "io.serviceradar.ncm.cisco-ios"
		version:       "1.0.0"
		vendor_syntax: "cisco_ios"
		syntax_family: "indent"
		egress_format: "cli"
	}

	ingest: {
		input_ast: _
		context:   _
		let _nodes = input_ast.root.children
		let _hostnames = [for n in _nodes if n.tag == "hostname" for k, v in n.attrs if k == "args" {strings.TrimSpace(v)}]

		let _interfaces = [
			for n in _nodes if n.tag == "interface"
			for k, args in n.attrs if k == "args" {
				let _desc = [for c in n.children if c.tag == "description" for ck, cv in c.attrs if ck == "args" {cv}]
				let _vrf = [for c in n.children if c.tag == "vrf" || c.tag == "ip" for ck, cv in c.attrs if ck == "args" if (c.tag == "ip" && strings.HasPrefix(cv, "vrf forwarding ") && strings.TrimSpace(strings.TrimPrefix(cv, "vrf forwarding ")) != "") || (c.tag == "vrf" && strings.HasPrefix(cv, "forwarding ") && strings.TrimSpace(strings.TrimPrefix(cv, "forwarding ")) != "") {[if c.tag == "ip" {strings.TrimSpace(strings.TrimPrefix(cv, "vrf forwarding "))}, strings.TrimSpace(strings.TrimPrefix(cv, "forwarding "))][0]}]
				let _ipv4 = [for c in n.children if c.tag == "ip" for ck, cv in c.attrs if ck == "args" if strings.HasPrefix(cv, "address ") {strings.TrimPrefix(cv, "address ")}]
				let _shut = [for c in n.children if c.tag == "shutdown" {true}]
				name:      strings.TrimSpace(args)
				if len(_desc) > 0 {description: _desc[0]}
				if len(_vrf) > 0 {vrf: strings.TrimSpace(_vrf[0])}
				if len(_ipv4) > 0 {ipv4_addresses: _ipv4}
				enabled:   len(_shut) == 0
				line_span: n.line_span
			},
		]

		let _namedAcls = [
			for n in _nodes if n.tag == "ip"
			for k, args in n.attrs if k == "args" if strings.HasPrefix(args, "access-list ") {
				let _restName = strings.TrimSpace(strings.TrimPrefix(args, "access-list "))
				let _isStd = strings.HasPrefix(_restName, "standard ")
				name:    [if strings.HasPrefix(_restName, "extended ") {strings.TrimSpace(strings.TrimPrefix(_restName, "extended "))}, _restName][0]
				family:  "ipv4"
				entries: [for c in n.children {(_parseAclEntry & {raw: c.raw, line_span: c.line_span, is_std: _isStd}).entry}]
			},
		]

		let _numAclRows = [
			for n in _nodes if n.tag == "access-list"
			for k, args in n.attrs if k == "args"
			let _toks = strings.Fields(args)
			let _n = len(_toks)
			if _n >= 2 {
				let _aclNm = _toks[0]
				let _isStd = (len(_aclNm) <= 2 && _aclNm =~ "^[1-9][0-9]?$") || (len(_aclNm) == 4 && _aclNm =~ "^1[3-9][0-9][0-9]$")
				let _body = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(args), _aclNm))
				let _actTok = _toks[1]
				let _action = [if _actTok == "permit" || _actTok == "deny" || _actTok == "remark" {_actTok}, "remark"][0]
				let _rlen = _n - 2
				let _t2 = [if _n > 2 {_toks[2]}, ""][0]
				let _t3 = [if _n > 3 {_toks[3]}, ""][0]
				let _extBase = !_isStd && _action != "remark" && _rlen >= 3
				let _s1 = [if _extBase {_toks[3]}, ""][0]
				let _s2 = [if _extBase {_toks[4]}, ""][0]
				let _srcLen = [if _extBase && !(_s1 == "any" || strings.Contains(_s1, "/")) && (_s1 == "host" || (strings.Contains(_s2, ".") && _s2 != "eq" && _s2 != "gt" && _s2 != "lt" && _s2 != "neq" && _s2 != "range")) {2}, 1][0]
				let _dstIdx = 3 + _srcLen
				let _d1 = [if _extBase && _n > _dstIdx {_toks[_dstIdx]}, ""][0]
				let _dOk = _extBase && _d1 != "" && _d1 != "eq" && _d1 != "gt" && _d1 != "lt" && _d1 != "neq" && _d1 != "range"
				let _d2 = [if _dOk && _n > _dstIdx+1 {_toks[_dstIdx+1]}, ""][0]
				let _dstLen = [if _dOk && !(_d1 == "any" || strings.Contains(_d1, "/")) && _d2 != "" && (_d1 == "host" || (strings.Contains(_d2, ".") && _d2 != "eq" && _d2 != "gt" && _d2 != "lt" && _d2 != "neq" && _d2 != "range")) {2}, 1][0]
				let _remIdx = _dstIdx + _dstLen
				let _remLen = _n - _remIdx
				let _remOp = [if _dOk && _remLen >= 2 {_toks[_remIdx]}, ""][0]
				let _remSinglePort = _dOk && _remLen == 2 && (_remOp == "eq" || _remOp == "gt" || _remOp == "lt" || _remOp == "neq")
				let _remRange = _dOk && _remLen == 3 && _remOp == "range"
				let _extOk = _dOk && (_remLen == 0 || _remSinglePort || _remRange)
				let _stdSrc = [if _isStd && _action != "remark" && _rlen == 1 {_t2}, if _isStd && _action != "remark" && _rlen == 2 && (_t2 == "host" || strings.Contains(_t3, ".")) {"\(_t2) \(_t3)"}, ""][0]
				acl_name: _aclNm
				entry: {
					action: _action
					if _stdSrc != "" {src: _stdSrc}
					if _extOk {
						protocol: _toks[2]
						src:      [if _srcLen == 2 {"\(_s1) \(_s2)"}, _s1][0]
						dst:      [if _dstLen == 2 {"\(_d1) \(_d2)"}, _d1][0]
						if _remSinglePort {dst_port: [if _remOp == "eq" {_toks[_remIdx+1]}, "\(_remOp) \(_toks[_remIdx+1])"][0]}
						if _remRange {dst_port: "range \(_toks[_remIdx+1]) \(_toks[_remIdx+2])"}
					}
					raw:       _body
					line_span: n.line_span
				}
			},
		]
		let _numAclNameMap = {for r in _numAclRows {"k:\(r.acl_name)": r.acl_name}}
		let _numAclNames = [for _, nm in _numAclNameMap {nm}]
		let _numberedAcls = [
			if len(_numAclNames) == 1 {[{name: _numAclNames[0], family: "ipv4", entries: [for r in _numAclRows {r.entry}]}]},
			if len(_numAclNames) > 1 && len(_numAclNames) <= 32 {[for nm in _numAclNames {name: nm, family: "ipv4", entries: [for r in _numAclRows if r.acl_name == nm {r.entry}]}]},
			if len(_numAclNames) > 32 {[for _, g in {for idx, r in _numAclRows {"k:\(r.acl_name)": {name: r.acl_name, items: {"\(idx)": r.entry}}}} {name: g.name, family: "ipv4", entries: [for _, e in g.items {e}]}]},
			[],
		][0]

		let _plRows = [
			for n in _nodes if n.tag == "ip"
			for k, args in n.attrs if k == "args" if strings.HasPrefix(args, "prefix-list ")
			let _toks = strings.Fields(strings.TrimPrefix(args, "prefix-list "))
			let _hasSeq = len([for _ in [1] if len(_toks) >= 5 if _toks[1] == "seq" && (_toks[3] == "permit" || _toks[3] == "deny") {true}]) > 0
			let _noSeq = len([for _ in [1] if len(_toks) >= 3 if _toks[1] == "permit" || _toks[1] == "deny" {true}]) > 0
			if _hasSeq || _noSeq
			let _actIdx = [if _hasSeq {3}, 1][0]
			let _tail = [for idx, t in _toks if idx >= _actIdx + 2 {t}]
			let _tail2 = len([for _ in [1] if len(_tail) == 2 if _tail[0] == "ge" || _tail[0] == "le" {true}]) > 0
			let _tail4 = len([for _ in [1] if len(_tail) == 4 if _tail[0] == "ge" && _tail[2] == "le" {true}]) > 0
			if len(_tail) == 0 || _tail2 || _tail4 {
				let _gePos = [for idx, t in _tail if t == "ge" {idx}]
				let _lePos = [for idx, t in _tail if t == "le" {idx}]
				list_name: _toks[0], line_no: n.line_span.start_line
				entry: {
					if _hasSeq {
						let _sOk = _toks[2] =~ "^[1-9][0-9]*$" && len(_toks[2]) <= 9
						if _sOk {seq: strconv.Atoi(_toks[2])}
					}
					action: _toks[_actIdx], prefix: _toks[_actIdx + 1]
					if len(_gePos) > 0 {
						if len(_tail) > _gePos[0] + 1 {
							let _gStr = _tail[_gePos[0] + 1]
							if _gStr =~ "^[0-9]+$" && len(_gStr) <= 3 {ge: strconv.Atoi(_gStr)}
						}
					}
					if len(_lePos) > 0 {
						if len(_tail) > _lePos[0] + 1 {
							let _lStr = _tail[_lePos[0] + 1]
							if _lStr =~ "^[0-9]+$" && len(_lStr) <= 3 {le: strconv.Atoi(_lStr)}
						}
					}
					line_span: n.line_span
				}
			},
		]
		let _plNameMap = {for r in _plRows {"k:\(r.list_name)": r.list_name}}
		let _plNames = [for _, lname in _plNameMap {lname}]
		let _prefixLists = [
			if len(_plNames) == 1 {[{name: _plNames[0], family: "ipv4", entries: [for r in _plRows {r.entry}]}]},
			if len(_plNames) > 1 && len(_plNames) <= 32 {[for lname in _plNames {name: lname, family: "ipv4", entries: [for r in _plRows if r.list_name == lname {r.entry}]}]},
			if len(_plNames) > 32 {[for _, g in {for idx, r in _plRows {"k:\(r.list_name)": {name: r.list_name, items: {"\(idx)": r.entry}}}} {name: g.name, family: "ipv4", entries: [for _, e in g.items {e}]}]},
			[],
		][0]
		let _modeledPlLines = {for r in _plRows {"\(r.line_no)": true}}

		let _snmpCommRows = list.Concat([
			for n in _nodes if n.tag == "snmp-server" {
				list.Concat([for k, args in n.attrs if k == "args" {
					list.Concat([for _ in [1] if strings.HasPrefix(args, "community ") {
						let _parsed = #ParseSnmpCommunity & {toks: strings.Fields(strings.TrimPrefix(args, "community "))}
						[if _parsed.valid {line_no: n.line_span.start_line, fully_modeled: _parsed.fully_modeled, community: _parsed.community}]
					}])
				}])
			},
		])
		let _snmpCommunities = [for r in _snmpCommRows {r.community}]
		let _modeledSnmpCommLines = {for r in _snmpCommRows if r.fully_modeled {"\(r.line_no)": true}}

		let _snmpUserRows = list.Concat([
			for n in _nodes if n.tag == "snmp-server" {
				list.Concat([for k, args in n.attrs if k == "args" {
					list.Concat([for _ in [1] if strings.HasPrefix(args, "user ") {
						let _parsed = #ParseIosSnmpUser & {toks: strings.Fields(strings.TrimPrefix(args, "user "))}
						[if _parsed.valid {line_no: n.line_span.start_line, fully_modeled: _parsed.fully_modeled, user: _parsed.user}]
					}])
				}])
			},
		])
		let _snmpV3Users = [for r in _snmpUserRows {r.user}]
		let _modeledSnmpUserLines = {for r in _snmpUserRows if r.fully_modeled {"\(r.line_no)": true}}

		let _userRows = list.Concat([
			for n in _nodes if n.tag == "username" {
				list.Concat([for k, args in n.attrs if k == "args" {
					let _toks = strings.Fields(args)
					let _u = #ParseIosUser & {toks: _toks}
					[if len(_toks) >= 1 {
						line_no:       n.line_span.start_line
						fully_modeled: _u.fully_modeled
						user: {
							username: _toks[0]
							if _u.has_priv {privilege: _u.privilege}
							if _u.has_cred {password_meta: {_u.meta}}
						}
					}]
				}])
			},
		])
		let _localUsers = [for r in _userRows {r.user}]
		let _modeledUserLines = {for r in _userRows if r.fully_modeled {"\(r.line_no)": true}}

		let _radiusLegacyRows = list.Concat([
			for n in _nodes if n.tag == "radius-server" {
				list.Concat([for k, args in n.attrs if k == "args" {
					list.Concat([for _ in [1] if strings.HasPrefix(args, "host ") {
						let _parsed = #ParseLegacyAaaHost & {raw_args: args, port_keyword: "auth-port", default_port: 1812}
						[if _parsed.valid {
							line_no:       n.line_span.start_line
							fully_modeled: _parsed.fully_modeled
							server: {
								host: _parsed.host
								port: _parsed.port
								if _parsed.has_key {secret_meta: _parsed.secret_meta}
							}
						}]
					}])
				}])
			},
		])
		let _modeledRadiusLines = {for r in _radiusLegacyRows if r.fully_modeled {"\(r.line_no)": true}}

		let _radiusBlockServers = list.Concat([
			for n in _nodes if n.tag == "radius" {
				let _hdrToks = list.Concat([for hk, hv in n.attrs if hk == "args" {strings.Fields(hv)}])
				let _isNamed = len([for _ in [1] if len(_hdrToks) == 2 if strings.ToLower(_hdrToks[0]) == "server" {true}]) > 0
				let _addrs = list.Concat([for c in n.children if c.tag == "address" {
					list.Concat([for ck, cv in c.attrs if ck == "args" {
						let _pa = #ParseAaaAddress & {raw_args: cv, port_keyword: "auth-port", default_port: 1812}
						[if _pa.valid {_pa}]
					}])
				}])
				let _keys = list.Concat([for c in n.children if c.tag == "key" {
					list.Concat([for ck, cv in c.attrs if ck == "args" {
						let _pk = #ParseIosKey & {toks: strings.Fields(cv)}
						[if _pk.has_key {_pk.meta}]
					}])
				}])
				[if _isNamed && len(_addrs) > 0 {
					name: _hdrToks[1]
					host: _addrs[0].host
					port: _addrs[0].port
					if len(_keys) > 0 {secret_meta: _keys[0]}
				}]
			},
		])
		let _radiusServers = list.Concat([_radiusBlockServers, [for r in _radiusLegacyRows {r.server}]])

		let _tacacsGlobalKeyRows = list.Concat([
			for n in _nodes if n.tag == "tacacs-server" {
				list.Concat([for k, args in n.attrs if k == "args" {
					list.Concat([for _ in [1] if strings.HasPrefix(args, "key ") {
						let _ktoks = strings.Fields(strings.TrimPrefix(args, "key "))
						let _pk = #ParseIosKey & {toks: _ktoks}
						[if _pk.has_key {
							line_no:       n.line_span.start_line
							fully_modeled: len(_ktoks) == _pk.consumed
							meta:          _pk.meta
						}]
					}])
				}])
			},
		])
		let _tacacsGlobalKeys = [for r in _tacacsGlobalKeyRows {r.meta}]

		let _tacacsLegacyRows = list.Concat([
			for n in _nodes if n.tag == "tacacs-server" {
				list.Concat([for k, args in n.attrs if k == "args" {
					list.Concat([for _ in [1] if strings.HasPrefix(args, "host ") {
						let _parsed = #ParseLegacyAaaHost & {raw_args: args, port_keyword: "port", default_port: 49}
						[if _parsed.valid {
							line_no:        n.line_span.start_line
							fully_modeled:  _parsed.fully_modeled
							used_global:    !_parsed.has_key && len(_tacacsGlobalKeys) > 0
							server: {
								host: _parsed.host
								port: _parsed.port
								if _parsed.has_key {secret_meta: _parsed.secret_meta}
								if !_parsed.has_key && len(_tacacsGlobalKeys) > 0 {secret_meta: _tacacsGlobalKeys[0]}
							}
						}]
					}])
				}])
			},
		])
		let _modeledTacacsLines = {for r in _tacacsLegacyRows if r.fully_modeled {"\(r.line_no)": true}}
		let _globalKeyUsed = len([for r in _tacacsLegacyRows if r.used_global {true}]) > 0
		let _usedGlobalKeyLines = list.Concat([for _ in [1] if _globalKeyUsed && len(_tacacsGlobalKeyRows) > 0 {[if _tacacsGlobalKeyRows[0].fully_modeled {_tacacsGlobalKeyRows[0].line_no}]}])
		let _usedGlobalKeyLine = [if len(_usedGlobalKeyLines) > 0 {_usedGlobalKeyLines[0]}, -1][0]

		let _tacacsBlockServers = list.Concat([
			for n in _nodes if n.tag == "tacacs" {
				let _hdrToks = list.Concat([for hk, hv in n.attrs if hk == "args" {strings.Fields(hv)}])
				let _isNamed = len([for _ in [1] if len(_hdrToks) == 2 if strings.ToLower(_hdrToks[0]) == "server" {true}]) > 0
				let _addrs = list.Concat([for c in n.children if c.tag == "address" {
					list.Concat([for ck, cv in c.attrs if ck == "args" {
						let _pa = #ParseAaaAddress & {raw_args: cv, port_keyword: "port", default_port: 49}
						[if _pa.valid {_pa}]
					}])
				}])
				let _keys = list.Concat([for c in n.children if c.tag == "key" {
					list.Concat([for ck, cv in c.attrs if ck == "args" {
						let _pk = #ParseIosKey & {toks: strings.Fields(cv)}
						[if _pk.has_key {_pk.meta}]
					}])
				}])
				[if _isNamed && len(_addrs) > 0 {
					name: _hdrToks[1]
					host: _addrs[0].host
					port: _addrs[0].port
					if len(_keys) > 0 {secret_meta: _keys[0]}
				}]
			},
		])
		let _tacacsServers = list.Concat([_tacacsBlockServers, [for r in _tacacsLegacyRows {r.server}]])
		let _ntpRows = list.Concat([for n in _nodes if n.tag == "ntp" {list.Concat([for k, args in n.attrs if k == "args" {list.Concat([for _ in [1] if strings.HasPrefix(args, "server ") {let _toks = strings.Fields(strings.TrimPrefix(args, "server ")), let _f = [if len(_toks) == 1 {strings.ToLower(_toks[0])}, ""][0], [if len(_toks) == 1 && _f != "vrf" && _f != "prefer" && _f != "key" && _f != "source" && _f != "version" && _f != "use-vrf" {server: _toks[0], line_no: n.line_span.start_line}]}])}])}])
		let _ntpServers = [for r in _ntpRows {r.server}]
		let _modeledNtpLines = {for r in _ntpRows {"\(r.line_no)": true}}

		let _httpEnabled = len([for n in _nodes if n.tag == "ip" for k, v in n.attrs if k == "args" if v == "http server" {true}]) > 0
		let _httpsEnabled = len([for n in _nodes if n.tag == "ip" for k, v in n.attrs if k == "args" if v == "http secure-server" {true}]) > 0
		let _vtyTransportTokens = [
			for n in _nodes if n.tag == "line"
			for lk, lv in n.attrs if lk == "args"
			let _lf = strings.Fields(strings.ToLower(lv))
			if len(_lf) > 0 if _lf[0] == "vty"
			for c in n.children if c.tag == "transport"
			for ck, cv in c.attrs if ck == "args"
			let _f = strings.Fields(cv)
			for idx, tok in _f if idx >= 1 if strings.ToLower(_f[0]) == "input" {strings.ToLower(tok)},
		]
		let _telnetEnabled = len([for tok in _vtyTransportTokens if tok == "telnet" || tok == "all" {true}]) > 0
		let _sshVersions = [
			for n in _nodes if n.tag == "ip"
			for k, v in n.attrs if k == "args" if strings.HasPrefix(v, "ssh version ")
			let _vs = strings.TrimSpace(strings.TrimPrefix(v, "ssh version "))
			if _vs =~ "^[0-9]+$" && len(_vs) <= 3 {strconv.Atoi(_vs)},
		]
		let _sshObserved = len(_sshVersions) > 0 || len([for tok in _vtyTransportTokens if tok == "ssh" || tok == "all" {true}]) > 0

		let _fullyModeledTags = {"hostname": true, "access-list": true}
		let _parentWithChildrenTags = {"interface": true, "line": true, "radius": true, "tacacs": true}
		let _unmodeledTop = [
			for n in _nodes if _fullyModeledTags[n.tag] == _|_ && _parentWithChildrenTags[n.tag] == _|_
			if len([
				for k, v in n.attrs if k == "args"
				if (n.tag == "ip" && (strings.HasPrefix(v, "access-list ") || v == "http server" || v == "http secure-server" || strings.HasPrefix(v, "ssh version ") || _modeledPlLines["\(n.line_span.start_line)"] != _|_)) ||
					(n.tag == "ntp" && _modeledNtpLines["\(n.line_span.start_line)"] != _|_) ||
					(n.tag == "snmp-server" && (_modeledSnmpCommLines["\(n.line_span.start_line)"] != _|_ || _modeledSnmpUserLines["\(n.line_span.start_line)"] != _|_)) ||
					(n.tag == "username" && _modeledUserLines["\(n.line_span.start_line)"] != _|_) ||
					(n.tag == "radius-server" && _modeledRadiusLines["\(n.line_span.start_line)"] != _|_) ||
					(n.tag == "tacacs-server" && (_modeledTacacsLines["\(n.line_span.start_line)"] != _|_ || n.line_span.start_line == _usedGlobalKeyLine)) {true},
			]) == 0 {path: n.path, tag: n.tag, line_span: n.line_span, raw: n.raw},
		]
		let _unmodeledIfChildren = list.Concat([
			for n in _nodes if n.tag == "interface" {
				[for c in n.children if c.tag != "description" && c.tag != "shutdown" && len(list.Concat([
					for ck, cv in c.attrs if ck == "args" {
						list.Concat([
							for _ in [1] if c.tag == "no" {[if cv == "shutdown" {true}]},
							for _ in [1] if c.tag == "ip" {[if strings.HasPrefix(cv, "address ") || (strings.HasPrefix(cv, "vrf forwarding ") && strings.TrimSpace(strings.TrimPrefix(cv, "vrf forwarding ")) != "") {true}]},
							for _ in [1] if c.tag == "vrf" {[if strings.HasPrefix(cv, "forwarding ") && strings.TrimSpace(strings.TrimPrefix(cv, "forwarding ")) != "" {true}]},
						])
					},
				])) == 0 {path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw}]
			},
		])
		let _unmodeledLineChildren = list.Concat([
			for n in _nodes if n.tag == "line" {
				list.Concat([
					[if len(n.children) == 0 {path: n.path, tag: n.tag, line_span: n.line_span, raw: n.raw}],
					[for c in n.children {path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw}],
				])
			},
		])
		let _unmodeledAaaChildren = list.Concat([
			for n in _nodes if n.tag == "radius" || n.tag == "tacacs" {
				let _hdrToks = list.Concat([for hk, hv in n.attrs if hk == "args" {strings.Fields(hv)}])
				let _isNamed = len([for _ in [1] if len(_hdrToks) == 2 if strings.ToLower(_hdrToks[0]) == "server" {true}]) > 0
				let _pkw = [if n.tag == "radius" {"auth-port"}, "port"][0]
				let _dp = [if n.tag == "radius" {1812}, 49][0]
				let _addrLines = list.Concat([for c in n.children if c.tag == "address" {
					list.Concat([for ck, cv in c.attrs if ck == "args" {[if (#ParseAaaAddress & {raw_args: cv, port_keyword: _pkw, default_port: _dp}).valid {c.line_span.start_line}]}])
				}])
				let _keyLines = list.Concat([for c in n.children if c.tag == "key" {
					list.Concat([for ck, cv in c.attrs if ck == "args" {[if (#ParseIosKey & {toks: strings.Fields(cv)}).has_key {c.line_span.start_line}]}])
				}])
				let _blockModeled = _isNamed && len(_addrLines) > 0
				let _firstAddrLine = [if len(_addrLines) > 0 {_addrLines[0]}, -1][0]
				let _firstKeyLine = [if len(_keyLines) > 0 {_keyLines[0]}, -1][0]
				list.Concat([
					[if !_blockModeled {path: n.path, tag: n.tag, line_span: n.line_span, raw: n.raw}],
					[for c in n.children if _blockModeled && len(list.Concat([
						for ck, cv in c.attrs if ck == "args" {
							list.Concat([
								for _ in [1] if c.tag == "address" && c.line_span.start_line == _firstAddrLine {[if (#ParseAaaAddress & {raw_args: cv, port_keyword: _pkw, default_port: _dp}).fully_modeled {true}]},
								for _ in [1] if c.tag == "key" && c.line_span.start_line == _firstKeyLine {
									let _ktoks = strings.Fields(cv)
									let _pk = #ParseIosKey & {toks: _ktoks}
									[if _pk.has_key && len(_ktoks) == _pk.consumed {true}]
								},
							])
						},
					])) == 0 {path: c.path, tag: c.tag, line_span: c.line_span, raw: c.raw}],
				])
			},
		])
		let _unmodeled = list.Concat([_unmodeledTop, _unmodeledIfChildren, _unmodeledLineChildren, _unmodeledAaaChildren])

		let _extDeps = list.Concat([
			[for s in _ntpServers {id: "ntp-\(s)", kind: "dns_ntp", target: s, port: 123, severity: "warning", probe_plugin: "io.serviceradar.preflight-ntp-probe", ir_paths: ["services.ntp.servers"]}],
			[for r in _radiusServers {
				let _rp = [for pk, pv in r if pk == "port" {pv}, 1812][0]
				id: "radius-\(r.host)", kind: "radius_auth", target: r.host, port: _rp, severity: "critical", probe_plugin: "io.serviceradar.preflight-radius-probe", ir_paths: ["aaa.radius_servers"]
			}],
			[for t in _tacacsServers {
				let _tp = [for pk, pv in t if pk == "port" {pv}, 49][0]
				id: "tacacs-\(t.host)", kind: "tacacs_auth", target: t.host, port: _tp, severity: "critical", probe_plugin: "io.serviceradar.preflight-tacacs-probe", ir_paths: ["aaa.tacacs_servers"]
			}],
		])

		output: {
			ir: {
				schema_version: "1"
				metadata: {
					if len(_hostnames) > 0 {hostname: _hostnames[0]}
					vendor_syntax: context.vendor_syntax, syntax_family: "indent", includes_implicit_defaults: context.includes_implicit_defaults
				}
				if len(_interfaces) > 0 {interfaces: _interfaces}
				if len(_namedAcls) > 0 || len(_numberedAcls) > 0 {acls: list.Concat([_namedAcls, _numberedAcls])}
				if len(_prefixLists) > 0 {prefix_lists: _prefixLists}
				aaa: {
					if len(_radiusServers) > 0 {radius_servers: _radiusServers}
					if len(_tacacsServers) > 0 {tacacs_servers: _tacacsServers}
					if len(_localUsers) > 0 {local_users: _localUsers}
				}
				services: {
					if _sshObserved {ssh: {enabled: true, if len(_sshVersions) > 0 {version: _sshVersions[0]}}}
					telnet: enabled: _telnetEnabled, http_server: enabled: _httpEnabled, https_server: enabled: _httpsEnabled
					if len(_snmpCommunities) > 0 || len(_snmpV3Users) > 0 {
						snmp: {enabled: true, if len(_snmpCommunities) > 0 {communities: _snmpCommunities}, if len(_snmpV3Users) > 0 {v3_users: _snmpV3Users}}
					}
					if len(_ntpServers) > 0 {ntp: servers: _ntpServers}
				}
				unmodeled_stanzas: _unmodeled
			}
			unmodeled_stanzas: _unmodeled, external_dependencies: _extDeps, findings: []
		}
	}

	constraints: {
		input_ir: _
		context:  _
		let _httpList = list.Concat([for k, svc in input_ir if k == "services" {[for k2, hs in svc if k2 == "http_server" {hs.enabled}]}])
		let _httpVal = [if len(_httpList) > 0 {_httpList[0]}, false][0]
		let _telnetList = list.Concat([for k, svc in input_ir if k == "services" {[for k2, tn in svc if k2 == "telnet" {tn.enabled}]}])
		let _telnetVal = [if len(_telnetList) > 0 {_telnetList[0]}, false][0]
		let _sshVerList = list.Concat([for k, svc in input_ir if k == "services" {list.Concat([for k2, sh in svc if k2 == "ssh" {[for k3, v in sh if k3 == "version" {v}]}])}])
		let _hasSshVer = len(_sshVerList) > 0
		let _sshV2Pass = len([for v in _sshVerList if v >= 2 {true}]) > 0
		findings: [
			{rule_id: "ncm.hygiene.http_server_disabled", severity: "high", ir_path: "services.http_server.enabled", if _httpVal {status: "fail", message: "Plaintext HTTP management server is enabled", remediation: "no ip http server"}, if !_httpVal {status: "pass", message: "Plaintext HTTP server is disabled"}},
			{rule_id: "ncm.hygiene.telnet_disabled", severity: "high", ir_path: "services.telnet.enabled", if _telnetVal {status: "fail", message: "Telnet VTY transport is enabled", remediation: "transport input ssh"}, if !_telnetVal {status: "pass", message: "Telnet transport is disabled"}},
			{rule_id: "ncm.hygiene.ssh_v2", severity: "medium", ir_path: "services.ssh.version", if _sshV2Pass {status: "pass", message: "SSHv2 enforced"}, if !_sshV2Pass && _hasSshVer {status: "fail", message: "SSHv1 fallback permitted", remediation: "ip ssh version 2"}, if !_hasSshVer {status: "fail", message: "SSHv2 enforcement is not configured", remediation: "ip ssh version 2"}},
		]
		cve_rules: []
	}

	cve_rules: [{cve_id: "CVE-2023-20198", title: "Cisco IOS XE Web UI Privilege Escalation", severity: "critical", requires_implicit_defaults: true, vulnerable_when_path: "services.http_server.enabled", mitigated_description: "HTTP/HTTPS management UI disabled (no ip http server / no ip http secure-server)", affected_ports: [80, 443]}]

	unify: {
		observed_ir: _
		desired_ir:  _
		merged_ir: {
			schema_version: desired_ir.schema_version, metadata: observed_ir.metadata & desired_ir.metadata
			for k, v in desired_ir if k == "interfaces" {interfaces: v}
			for k, v in desired_ir if k == "acls" {acls: v}
			for k, v in desired_ir if k == "prefix_lists" {prefix_lists: v}
			for k, v in desired_ir if k == "services" {services: v}
			for k, v in desired_ir if k == "aaa" {aaa: v}
		}
		external_dependencies: list.Concat([
			list.Concat([for k, svc in desired_ir if k == "services" {list.Concat([for k2, ntp in svc if k2 == "ntp" {list.Concat([for k3, srvs in ntp if k3 == "servers" {[for s in srvs {id: "ntp-\(s)", kind: "dns_ntp", target: s, port: 123, severity: "warning", probe_plugin: "io.serviceradar.preflight-ntp-probe", ir_paths: ["services.ntp.servers"]}]}])}])}]),
			list.Concat([for k, aaa in desired_ir if k == "aaa" {list.Concat([for k2, rs in aaa if k2 == "radius_servers" {[for r in rs {
				let _rp = [for pk, pv in r if pk == "port" {pv}, 1812][0]
				id: "radius-\(r.host)", kind: "radius_auth", target: r.host, port: _rp, severity: "critical", probe_plugin: "io.serviceradar.preflight-radius-probe", ir_paths: ["aaa.radius_servers"]
			}]}])}]),
			list.Concat([for k, aaa in desired_ir if k == "aaa" {list.Concat([for k2, ts in aaa if k2 == "tacacs_servers" {[for t in ts {
				let _tp = [for pk, pv in t if pk == "port" {pv}, 49][0]
				id: "tacacs-\(t.host)", kind: "tacacs_auth", target: t.host, port: _tp, severity: "critical", probe_plugin: "io.serviceradar.preflight-tacacs-probe", ir_paths: ["aaa.tacacs_servers"]
			}]}])}]),
		])
	}

	render: #IosRender
}

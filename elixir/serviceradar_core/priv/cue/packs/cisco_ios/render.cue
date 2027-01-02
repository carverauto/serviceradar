package pack

import (
	"list"
	"strconv"
	"strings"
)

#IosRender: {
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
	let _desPlSet = {for k, pls in desired if k == "prefix_lists" {for p in pls {"\(p.name)": true}}}
	let _hasDesPls = len([for k, _ in desired if k == "prefix_lists" {true}]) > 0
	let _plRemoved = _hasDesPls && len(list.Concat([for k, pls in observed if k == "prefix_lists" {[for p in pls if _desPlSet[p.name] == _|_ {true}]}])) > 0
	let _obsPlMap = {for k, pls in observed if k == "prefix_lists" {for p in pls {"\(p.name)": p.entries}}}
	let _plEntryRemoved = len(list.Concat([for k, pls in desired if k == "prefix_lists" {list.Concat([for p in pls if _obsPlMap[p.name] != _|_ {
		let _obsEs = _obsPlMap[p.name]
		let _desSeqs = {for e in p.entries {for ek, ev in e if ek == "seq" {"\(ev)": true}}}
		let _obsSeqLost = len(list.Concat([for oe in _obsEs {[for ek, ev in oe if ek == "seq" if _desSeqs["\(ev)"] == _|_ {true}]}])) > 0
		[if len(p.entries) < len(_obsEs) || _obsSeqLost {true}]
	}])}])) > 0
	let _obsNtp = list.Concat([for k, svc in observed if k == "services" {list.Concat([for sk, ntp in svc if sk == "ntp" {list.Concat([for nk, srvs in ntp if nk == "servers" {srvs}])}])}])
	let _desNtpList = list.Concat([for k, svc in desired if k == "services" {list.Concat([for sk, ntp in svc if sk == "ntp" {list.Concat([for nk, srvs in ntp if nk == "servers" {[srvs]}])}])}])
	let _ntpRemoved = len(list.Concat([for _ in [1] if len(_desNtpList) > 0 {let _ds = {for ds in _desNtpList[0] {"\(ds)": true}}, [for s in _obsNtp if _ds[s] == _|_ {true}]}])) > 0
	let _aclEntryInvalid = len(list.Concat([
		for k, acls in desired if k == "acls" {
			list.Concat([for acl in acls {
				let _numParsed = strconv.Atoi(acl.name)
				let _isNum = (_numParsed & int) != _|_
				let _isStd = strings.HasPrefix(acl.name, "standard ") || [if _isNum {(_numParsed >= 1 && _numParsed <= 99) || (_numParsed >= 1300 && _numParsed <= 1999)}, false][0]
				let _obsEntries = [if _obsAclMap[acl.name] != _|_ {_obsAclMap[acl.name]}, []][0]
				let _obsBySeq = {for oe in _obsEntries {for ek, ev in oe if ek == "seq" {"\(ev)": oe}}}
				list.Concat([for idx, e in acl.entries {
					let _protos = [for fk, fv in e if fk == "protocol" {fv}]
					let _srcs = [for fk, fv in e if fk == "src" {fv}]
					let _dsts = [for fk, fv in e if fk == "dst" {fv}]
					let _ports = [for fk, fv in e if fk == "dst_port" {fv}]
					let _seqs = [for fk, fv in e if fk == "seq" {fv}]
					let _raws = [for fk, fv in e if fk == "raw" {fv}]
					let _seqPfx = [if len(_seqs) > 0 && !_isNum {"\(_seqs[0]) "}, ""][0]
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
					let _structCmd = [if _isStd {"\(_seqPfx)\(e.action) \(_src)"}, "\(_seqPfx)\(e.action) \(_proto) \(_src) \(_dst)\(_portSfx)"][0]
					let _consOk = !(_obsIsOp && (!_obsSameRaw || _hasStruct || len(_raws) == 0)) && (!(len(_raws) > 0 && _hasStruct && e.action != "remark") || _rawNorm == _structCmd)
					let _stdInvalid = _isStd && !_useRaw && (len(_protos) > 0 || len(_dsts) > 0 || len(_ports) > 0)
					let _entryInvalid = (e.action == "remark" && (len(_raws) == 0 || _hasStruct)) || (_useRaw && !_rawOk) || _stdInvalid || (_isNum && len(_seqs) > 0) || !_consOk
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
	let _plEntryOrderBad = len(list.Concat([for k, pls in desired if k == "prefix_lists" {list.Concat([for p in pls {
		let _seqItems = [for idx, e in p.entries for ek, ev in e if ek == "seq" {pos: idx, seq: ev}]
		let _nonAsc = len(list.Concat([for i, s in _seqItems if i > 0 {[if s.seq <= _seqItems[i-1].seq {true}]}])) > 0
		let _unseqBefore = len(list.Concat([for _ in [1] if len(_seqItems) > 0 {let _lastSeqIdx = _seqItems[len(_seqItems)-1].pos, [for idx, e in p.entries if idx < _lastSeqIdx && len([for ek, _ in e if ek == "seq" {true}]) == 0 {true}]}])) > 0
		let _obsEs = [if _obsPlMap[p.name] != _|_ {_obsPlMap[p.name]}, []][0]
		let _obsUnseq = len(_obsEs) > 0 && len([for oe in _obsEs for ek, _ in oe if ek == "seq" {true}]) == 0
		let _unseqMoved = len(list.Concat([for _ in [1] if _obsUnseq && len(p.entries) >= len(_obsEs) {
			list.Concat([for idx, oe in _obsEs {
				let _de = p.entries[idx]
				let _oeS = list.Concat([for fk in ["action", "prefix", "ge", "le"] {[for k2, v2 in oe if k2 == fk {"\(fk)=\(v2)"}]}])
				let _deS = list.Concat([for fk in ["action", "prefix", "ge", "le"] {[for k2, v2 in _de if k2 == fk {"\(fk)=\(v2)"}]}])
				[if strings.Join(_oeS, "\u0000") != strings.Join(_deS, "\u0000") {true}]
			}])
		}])) > 0
		[if _nonAsc || _unseqBefore || _unseqMoved {true}]
	}])}])) > 0
	let _remCheck = {ok: true, if _ifRemoved || _ifIpRemoved || _aclRemoved || _aclEntryRemoved || _plRemoved || _plEntryRemoved || _ntpRemoved || _aclEntryInvalid || _aclEntryOrderBad || _plEntryOrderBad {ok: false}}
	let _ifaceCmds = list.Concat([
		for k, ifaces in desired if k == "interfaces" {
			list.Concat([for iface in ifaces {
				let _descs = [for fk, fv in iface if fk == "description" {" description \(fv)"}]
				let _ips = list.Concat([for fk, fv in iface if fk == "ipv4_addresses" {[for ip in fv {" ip address \(ip)"}]}])
				let _en = list.Concat([for fk, fv in iface if fk == "enabled" {[if !fv {" shutdown"}, if fv {" no shutdown"}]}])
				list.Concat([["interface \(iface.name)"], _descs, _ips, _en, [" exit"]])
			}])
		},
	])
	let _aclCmds = list.Concat([
		for k, acls in desired if k == "acls" {
			list.Concat([for acl in acls {
				let _numParsed = strconv.Atoi(acl.name)
				let _isNum = (_numParsed & int) != _|_
				let _isStd = strings.HasPrefix(acl.name, "standard ") || [if _isNum {(_numParsed >= 1 && _numParsed <= 99) || (_numParsed >= 1300 && _numParsed <= 1999)}, false][0]
				let _hdr = [if strings.HasPrefix(acl.name, "extended ") || strings.HasPrefix(acl.name, "standard ") {"ip access-list \(acl.name)"}, "ip access-list extended \(acl.name)"][0]
				let _lines = [for e in acl.entries {
					let _protos = [for fk, fv in e if fk == "protocol" {fv}]
					let _srcs = [for fk, fv in e if fk == "src" {fv}]
					let _dsts = [for fk, fv in e if fk == "dst" {fv}]
					let _ports = [for fk, fv in e if fk == "dst_port" {fv}]
					let _seqs = [for fk, fv in e if fk == "seq" {fv}]
					let _raws = [for fk, fv in e if fk == "raw" {fv}]
					let _seqPfx = [if len(_seqs) > 0 && !_isNum {"\(_seqs[0]) "}, ""][0]
					let _proto = [if len(_protos) > 0 {_protos[0]}, "ip"][0]
					let _src = [if len(_srcs) > 0 {_srcs[0]}, "any"][0]
					let _dst = [if len(_dsts) > 0 {_dsts[0]}, "any"][0]
					let _portSfx = [if len(_ports) > 0 {[if strings.HasPrefix(_ports[0], "eq ") || strings.HasPrefix(_ports[0], "gt ") || strings.HasPrefix(_ports[0], "lt ") || strings.HasPrefix(_ports[0], "neq ") || strings.HasPrefix(_ports[0], "range ") {" \(_ports[0])"}, " eq \(_ports[0])"][0]}, ""][0]
					let _hasStruct = len(_protos) > 0 || len(_srcs) > 0 || len(_dsts) > 0 || len(_ports) > 0
					let _useRaw = (e.action == "remark" && len(_raws) > 0) || (!_hasStruct && len(_raws) > 0)
					let _body = [if _useRaw {_raws[0]}, if !_useRaw && _isStd {"\(_seqPfx)\(e.action) \(_src)"}, if !_useRaw && !_isStd {"\(_seqPfx)\(e.action) \(_proto) \(_src) \(_dst)\(_portSfx)"}][0]
					if _isNum {"access-list \(acl.name) \(_body)"}
					if !_isNum {" \(_body)"}
				}]
				if _isNum {_lines}
				if !_isNum {list.Concat([[_hdr], _lines, [" exit"]])}
			}])
		},
	])
	let _plCmds = list.Concat([
		for k, pls in desired if k == "prefix_lists" {
			list.Concat([for pl in pls {[for e in pl.entries {
				let _s = [for fk, fv in e if fk == "seq" {" seq \(fv)"}, ""][0]
				let _g = [for fk, fv in e if fk == "ge" {" ge \(fv)"}, ""][0]
				let _l = [for fk, fv in e if fk == "le" {" le \(fv)"}, ""][0]
				"ip prefix-list \(pl.name)\(_s) \(e.action) \(e.prefix)\(_g)\(_l)"
			}]}])
		},
	])
	let _svcCmds = list.Concat([
		for k, svc in desired if k == "services" {
			list.Concat([
				list.Concat([for sk, sv in svc if sk == "http_server" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"no ip http server"}, if ev {"ip http server"}]}])}]),
				list.Concat([for sk, sv in svc if sk == "https_server" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"no ip http secure-server"}, if ev {"ip http secure-server"}]}])}]),
				list.Concat([for sk, sv in svc if sk == "ssh" {[for vk, vv in sv if vk == "version" {"ip ssh version \(vv)"}]}]),
				list.Concat([for sk, sv in svc if sk == "ntp" {list.Concat([for nk, nv in sv if nk == "servers" {[for s in nv {"ntp server \(s)"}]}])}]),
			])
		},
	])
	let _rawCmds = list.Concat([_svcCmds, _ifaceCmds, _aclCmds, _plCmds])
	let _allCmds = [if _remCheck.ok {_rawCmds}][0]
	commands: _allCmds, payload_text: strings.Join(_allCmds, "\n"), payload_json: null
}

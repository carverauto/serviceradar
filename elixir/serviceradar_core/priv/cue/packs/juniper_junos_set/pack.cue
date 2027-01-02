package pack

import (
	"crypto/sha256"
	"encoding/hex"
	"list"
	"strings"
	"serviceradar.dev/ncm/schema"
)

#Walk: {
	nodes: _
	depth: int
	let _nextDepth = depth + 8
	_depthOk: {ok: true, if depth > 64 && len(nodes) > 0 {ok: false}}
	out: [if _depthOk.ok {list.Concat([
		[for n in nodes if n.raw != "" {path: n.path, tag: n.tag, op: [if n.attrs["op"] != _|_ {n.attrs["op"]}, "set"][0], line_span: n.line_span, raw: n.raw}],
		[for n1 in nodes for n in n1.children if n.raw != "" {path: n.path, tag: n.tag, op: [if n.attrs["op"] != _|_ {n.attrs["op"]}, "set"][0], line_span: n.line_span, raw: n.raw}],
		[for n1 in nodes for n2 in n1.children for n in n2.children if n.raw != "" {path: n.path, tag: n.tag, op: [if n.attrs["op"] != _|_ {n.attrs["op"]}, "set"][0], line_span: n.line_span, raw: n.raw}],
		[for n1 in nodes for n2 in n1.children for n3 in n2.children for n in n3.children if n.raw != "" {path: n.path, tag: n.tag, op: [if n.attrs["op"] != _|_ {n.attrs["op"]}, "set"][0], line_span: n.line_span, raw: n.raw}],
		[for n1 in nodes for n2 in n1.children for n3 in n2.children for n4 in n3.children for n in n4.children if n.raw != "" {path: n.path, tag: n.tag, op: [if n.attrs["op"] != _|_ {n.attrs["op"]}, "set"][0], line_span: n.line_span, raw: n.raw}],
		[for n1 in nodes for n2 in n1.children for n3 in n2.children for n4 in n3.children for n5 in n4.children for n in n5.children if n.raw != "" {path: n.path, tag: n.tag, op: [if n.attrs["op"] != _|_ {n.attrs["op"]}, "set"][0], line_span: n.line_span, raw: n.raw}],
		[for n1 in nodes for n2 in n1.children for n3 in n2.children for n4 in n3.children for n5 in n4.children for n6 in n5.children for n in n6.children if n.raw != "" {path: n.path, tag: n.tag, op: [if n.attrs["op"] != _|_ {n.attrs["op"]}, "set"][0], line_span: n.line_span, raw: n.raw}],
		[for n1 in nodes for n2 in n1.children for n3 in n2.children for n4 in n3.children for n5 in n4.children for n6 in n5.children for n7 in n6.children for n in n7.children if n.raw != "" {path: n.path, tag: n.tag, op: [if n.attrs["op"] != _|_ {n.attrs["op"]}, "set"][0], line_span: n.line_span, raw: n.raw}],
		list.Concat([for n1 in nodes for n2 in n1.children for n3 in n2.children for n4 in n3.children for n5 in n4.children for n6 in n5.children for n7 in n6.children for n8 in n7.children if len(n8.children) > 0 {(#Walk & {nodes: n8.children, depth: _nextDepth}).out}]),
	])}][0]
}

#Pack: schema.#PackContract & {
	meta: {
		pack_id:       "io.serviceradar.ncm.juniper-junos-set"
		version:       "1.0.0"
		vendor_syntax: "juniper_junos"
		syntax_family: "set"
		egress_format: "cli"
	}

	ingest: {
		input_ast: _
		context:   _
		_allLeaves: (#Walk & {nodes: input_ast.root.children, depth: 1}).out
		let _nonFwIfWalk = [for lf in _allLeaves if len(lf.path) >= 1 if lf.path[0] != "interfaces" && lf.path[0] != "firewall" {lf}]
		let _ctrlLeaves = [for lf in _allLeaves if lf.op != "set" {lf}]
		let _ifCtrlLeaves = [for lf in _ctrlLeaves if len(lf.path) >= 1 if lf.path[0] == "interfaces" {lf}]
		let _fwCtrlLeaves = [for lf in _ctrlLeaves if len(lf.path) >= 1 if lf.path[0] == "firewall" {lf}]
		let _hasIfCtrl = len(_ifCtrlLeaves) > 0
		let _hasFwCtrl = len(_fwCtrlLeaves) > 0
		let _hasCtrl = len(_ctrlLeaves) > 0
		let _ctrlDepthsMap = {for lf in _ctrlLeaves {("d:\(len(lf.path))"): len(lf.path)}}
		let _ctrlDepths = [for _, d in _ctrlDepthsMap {d}]
		let _hasDel = len([for c in _ctrlLeaves if c.op == "delete" {true}]) > 0
		let _hasIfDel = len([for c in _ifCtrlLeaves if c.op == "delete" {true}]) > 0
		let _hasFwDel = len([for c in _fwCtrlLeaves if c.op == "delete" {true}]) > 0
		let _ctrlIfdSet = {for c in _ifCtrlLeaves if len(c.path) >= 2 {("k:\(c.path[1])"): true}}
		let _ctrlUnitSet = {for c in _ifCtrlLeaves if len(c.path) >= 4 if c.path[2] == "unit" {("k:\(c.path[1])\u0000\(c.path[3])"): true}}
		let _ctrlFltSet = {for c in _fwCtrlLeaves if len(c.path) >= 5 if c.path[1] == "family" && c.path[2] == "inet" && c.path[3] == "filter" {("k:\(c.path[4])"): true}}
		let _ctrlTermSet = {for c in _fwCtrlLeaves if len(c.path) >= 7 if c.path[1] == "family" && c.path[2] == "inet" && c.path[3] == "filter" && c.path[5] == "term" {("k:\(c.path[4])\u0000\(c.path[6])"): true}}
		let _ctrlWithKey = [for c in _ctrlLeaves {op: c.op, line: c.line_span.start_line, pk: strings.Join(c.path, "\u0000")}]
		let _deactSet = {
			for c in _ctrlWithKey if c.op == "deactivate" {
				let _hasLater = len([for x in _ctrlWithKey if x.line > c.line && ((x.op == "activate" && x.pk == c.pk) || (x.op == "delete" && (x.pk == c.pk || strings.HasPrefix(c.pk, "\(x.pk)\u0000")))) {true}]) > 0
				if !_hasLater {("k:\(c.pk)"): true}
			}
		}
		let _delLineMap = {
			for c in _ctrlWithKey if c.op == "delete" {
				let _hasLater = len([for x in _ctrlWithKey if x.op == "delete" && x.line > c.line && x.pk == c.pk {true}]) > 0
				if !_hasLater {("k:\(c.pk)"): c.line}
			}
		}
		let _ifTopCtrl = _deactSet["k:interfaces"] != _|_ || _delLineMap["k:interfaces"] != _|_
		let _fwTopCtrl = _deactSet["k:firewall"] != _|_ || _deactSet["k:firewall\u0000family"] != _|_ || _deactSet["k:firewall\u0000family\u0000inet"] != _|_ || _deactSet["k:firewall\u0000family\u0000inet\u0000filter"] != _|_ || _delLineMap["k:firewall"] != _|_ || _delLineMap["k:firewall\u0000family"] != _|_ || _delLineMap["k:firewall\u0000family\u0000inet"] != _|_ || _delLineMap["k:firewall\u0000family\u0000inet\u0000filter"] != _|_
		let _ifdMinDel = {
			for ifs in input_ast.root.children if _hasIfDel && ifs.tag == "interfaces" for ifd in ifs.children if _ifTopCtrl || _ctrlIfdSet["k:\(ifd.tag)"] != _|_ {
				let _pk2 = "k:interfaces\u0000\(ifd.tag)"
				let _pk3 = "\(_pk2)\u0000unit"
				let _ds = list.Concat([
					[for _ in [1] if _delLineMap["k:interfaces"] != _|_ {_delLineMap["k:interfaces"]}],
					[for _ in [1] if _delLineMap[_pk2] != _|_ {_delLineMap[_pk2]}],
					[for _ in [1] if _delLineMap[_pk3] != _|_ {_delLineMap[_pk3]}],
					[-1],
				])
				let _maxD = list.Max(_ds)
				if _maxD >= 0 {("k:\(ifd.tag)"): _maxD}
			}
		}

		let _sysLeaves = [for lf in _nonFwIfWalk if lf.op == "set" if len(lf.path) >= 1 if lf.path[0] == "system" || (lf.path[0] == "snmp" && len(lf.path) >= 3 && lf.path[1] == "community") {lf}]
		let _activeNonIfLeaves = list.Concat([
			[for _ in [1] if !_hasCtrl {_sysLeaves}],
			[for _ in [1] if _hasCtrl {
				list.Concat([for lf in _sysLeaves {
					let _deactHit = len([for d in _ctrlDepths if d <= len(lf.path) if _deactSet["k:\(strings.Join(list.Slice(lf.path, 0, d), "\u0000"))"] != _|_ {true}]) > 0
					let _delHit = len([for _ in [1] if _hasDel for d in _ctrlDepths if d <= len(lf.path) if _delLineMap["k:\(strings.Join(list.Slice(lf.path, 0, d), "\u0000"))"] != _|_ if lf.line_span.start_line <= _delLineMap["k:\(strings.Join(list.Slice(lf.path, 0, d), "\u0000"))"] {true}]) > 0
					[if !_deactHit && !_delHit {lf}]
				}])
			}],
		])[0]

		let _sysHostLeaves = [for lf in _sysLeaves if len(lf.path) == 3 if lf.path[0] == "system" && lf.path[1] == "host-name" {lf}]
		let _maxHostLine = list.Concat([[for _ in [1] if len(_sysHostLeaves) > 0 {list.Max([for lf in _sysHostLeaves {lf.line_span.start_line}])}], [-1]])[0]
		let _hostFlat = list.Concat([for lf in _activeNonIfLeaves if len(lf.path) == 3 if lf.path[0] == "system" && lf.path[1] == "host-name" {[if lf.line_span.start_line == _maxHostLine {lf.path[2]}]}])

		let _ifCtrlDepthsMap = {for lf in _ifCtrlLeaves {("d:\(len(lf.path))"): len(lf.path)}}
		let _ifCtrlDepths = [for _, d in _ifCtrlDepthsMap {d}]
		let _activeIfDirectSet = {
			for lf in _allLeaves if _hasIfCtrl && lf.op == "set" && len(lf.path) >= 3 && lf.path[0] == "interfaces" && lf.path[2] != "unit" if _ifTopCtrl || _ctrlIfdSet["k:\(lf.path[1])"] != _|_ {
				let _deactHit = len([for d in _ifCtrlDepths if d <= len(lf.path) if _deactSet["k:\(strings.Join(list.Slice(lf.path, 0, d), "\u0000"))"] != _|_ {true}]) > 0
				let _delHit = len([for _ in [1] if _hasIfDel for d in _ifCtrlDepths if d <= len(lf.path) if _delLineMap["k:\(strings.Join(list.Slice(lf.path, 0, d), "\u0000"))"] != _|_ if lf.line_span.start_line <= _delLineMap["k:\(strings.Join(list.Slice(lf.path, 0, d), "\u0000"))"] {true}]) > 0
				if !_deactHit && !_delHit {("k:\(lf.path[1])"): true}
			}
		}
		let _activeCtrlUnitLeaves = list.Concat([
			for lf in _allLeaves if _hasIfCtrl && lf.op == "set" && len(lf.path) >= 5 && lf.path[0] == "interfaces" && lf.path[2] == "unit" if _ifTopCtrl || (_hasIfDel && _ifdMinDel["k:\(lf.path[1])"] != _|_) || _ctrlUnitSet["k:\(lf.path[1])\u0000\(lf.path[3])"] != _|_ {
				let _deactHit = len([for d in _ifCtrlDepths if d <= len(lf.path) if _deactSet["k:\(strings.Join(list.Slice(lf.path, 0, d), "\u0000"))"] != _|_ {true}]) > 0
				let _delHit = len([for _ in [1] if _hasIfDel for d in _ifCtrlDepths if d <= len(lf.path) if _delLineMap["k:\(strings.Join(list.Slice(lf.path, 0, d), "\u0000"))"] != _|_ if lf.line_span.start_line <= _delLineMap["k:\(strings.Join(list.Slice(lf.path, 0, d), "\u0000"))"] {true}]) > 0
				[if !_deactHit && !_delHit {ifd: lf.path[1], unit: lf.path[3]}]
			},
		])
		let _activeCtrlUnitSet = {for u in _activeCtrlUnitLeaves {("k:\(u.ifd)\u0000\(u.unit)"): true}}
		let _ifdHasActiveCtrlUnit = {for u in _activeCtrlUnitLeaves {("k:\(u.ifd)"): true}}

		let _interfaces = list.Concat([
			list.Concat([for ifs in input_ast.root.children if ifs.tag == "interfaces" if !_hasIfCtrl || _deactSet["k:interfaces"] == _|_ for ifd in ifs.children if len(ifd.children) > 0 if !_hasIfCtrl || (!_ifTopCtrl && _ctrlIfdSet["k:\(ifd.tag)"] == _|_) {
				let _ifdDis = [for c in ifd.children if c.tag == "disable" && c.raw != "" {true}]
				let _ifdDescAll = [for d in ifd.children if d.tag == "description" for dv in d.children if dv.raw != "" {dv.tag}]
				let _hasUnits = len([for u in ifd.children if u.tag == "unit" && len(u.children) > 0 {true}]) > 0
				[if !_hasUnits || len(_ifdDis) > 0 || len(_ifdDescAll) > 0 {
					name: ifd.tag
					if len(_ifdDescAll) > 0 {description: _ifdDescAll[len(_ifdDescAll)-1]}
					enabled:   len(_ifdDis) == 0
					line_span: ifd.line_span
				}]
			}]),
			[for ifs in input_ast.root.children if ifs.tag == "interfaces" if !_hasIfCtrl || _deactSet["k:interfaces"] == _|_ for ifd in ifs.children if !_hasIfCtrl || (!_ifTopCtrl && _ctrlIfdSet["k:\(ifd.tag)"] == _|_) for u in ifd.children if u.tag == "unit" for un in u.children if len(un.children) > 0 {
				let _udescs = [for ud in un.children if ud.tag == "description" for dv in ud.children if dv.raw != "" {dv.tag}]
				let _uaddrs = [for fam in un.children if fam.tag == "family" for inet in fam.children if inet.tag == "inet" for ad in inet.children if ad.tag == "address" for av in ad.children if av.raw != "" {av.tag}]
				let _udis = len([for c in un.children if c.tag == "disable" && c.raw != "" {true}]) > 0
				name: "\(ifd.tag).\(un.tag)"
				if len(_udescs) > 0 {description: _udescs[len(_udescs)-1]}
				if len(_uaddrs) > 0 {ipv4_addresses: _uaddrs}
				enabled:   !_udis
				line_span: un.line_span
			}],
			list.Concat([for ifs in input_ast.root.children if _hasIfCtrl && ifs.tag == "interfaces" if _deactSet["k:interfaces"] == _|_ for ifd in ifs.children if (_ifTopCtrl || _ctrlIfdSet["k:\(ifd.tag)"] != _|_) && len(ifd.children) > 0 && _deactSet["k:interfaces\u0000\(ifd.tag)"] == _|_ {
				let _ifdPk = "k:interfaces\u0000\(ifd.tag)"
				let _ifdDis = [for c in ifd.children if _deactSet["\(_ifdPk)\u0000disable"] == _|_ && c.tag == "disable" && c.raw != "" if c.attrs["op"] == _|_ || c.attrs["op"] == "set" if len([for _ in [1] if _hasIfDel for k in ["k:interfaces", _ifdPk, "\(_ifdPk)\u0000disable"] if _delLineMap[k] != _|_ if c.line_span.start_line <= _delLineMap[k] {true}]) == 0 {true}]
				let _ifdDescs = [for d in ifd.children if _deactSet["\(_ifdPk)\u0000description"] == _|_ && d.tag == "description" for dv in d.children if dv.raw != "" && _deactSet["\(_ifdPk)\u0000description\u0000\(dv.tag)"] == _|_ if dv.attrs["op"] == _|_ || dv.attrs["op"] == "set" if len([for _ in [1] if _hasIfDel for k in ["k:interfaces", _ifdPk, "\(_ifdPk)\u0000description", "\(_ifdPk)\u0000description\u0000\(dv.tag)"] if _delLineMap[k] != _|_ if dv.line_span.start_line <= _delLineMap[k] {true}]) == 0 {dv.tag}]
				let _ifdHasDel = _hasIfDel && _ifdMinDel["k:\(ifd.tag)"] != _|_
				let _hasFastUnits = !_ifdHasDel && _deactSet["\(_ifdPk)\u0000unit"] == _|_ && len([for u in ifd.children if u.tag == "unit" for un in u.children if len(un.children) > 0 && _ctrlUnitSet["k:\(ifd.tag)\u0000\(un.tag)"] == _|_ && _deactSet["\(_ifdPk)\u0000unit\u0000\(un.tag)"] == _|_ {true}]) > 0
				let _hasActiveUnits = _hasFastUnits || _ifdHasActiveCtrlUnit["k:\(ifd.tag)"] != _|_
				let _hasActiveDirect = _activeIfDirectSet["k:\(ifd.tag)"] != _|_
				[if (_hasActiveDirect && !_hasActiveUnits) || len(_ifdDis) > 0 || len(_ifdDescs) > 0 {
					name: ifd.tag
					if len(_ifdDescs) > 0 {description: _ifdDescs[len(_ifdDescs)-1]}
					enabled:   len(_ifdDis) == 0
					line_span: ifd.line_span
				}]
			}]),
			[for ifs in input_ast.root.children if _hasIfCtrl && ifs.tag == "interfaces" if _deactSet["k:interfaces"] == _|_ for ifd in ifs.children if (_ifTopCtrl || _ctrlIfdSet["k:\(ifd.tag)"] != _|_) && len(ifd.children) > 0 if _deactSet["k:interfaces\u0000\(ifd.tag)"] == _|_ if !_hasIfDel || _ifdMinDel["k:\(ifd.tag)"] == _|_ for u in ifd.children if u.tag == "unit" if _deactSet["k:interfaces\u0000\(ifd.tag)\u0000unit"] == _|_ for un in u.children if len(un.children) > 0 if _ctrlUnitSet["k:\(ifd.tag)\u0000\(un.tag)"] == _|_ if _deactSet["k:interfaces\u0000\(ifd.tag)\u0000unit\u0000\(un.tag)"] == _|_ {
				let _udescs = [for ud in un.children if ud.tag == "description" for dv in ud.children if dv.raw != "" {dv.tag}]
				let _uaddrs = [for fam in un.children if fam.tag == "family" for inet in fam.children if inet.tag == "inet" for ad in inet.children if ad.tag == "address" for av in ad.children if av.raw != "" {av.tag}]
				let _udis = len([for c in un.children if c.tag == "disable" && c.raw != "" {true}]) > 0
				name: "\(ifd.tag).\(un.tag)"
				if len(_udescs) > 0 {description: _udescs[len(_udescs)-1]}
				if len(_uaddrs) > 0 {ipv4_addresses: _uaddrs}
				enabled:   !_udis
				line_span: un.line_span
			}],
			list.Concat([for ifs in input_ast.root.children if _hasIfCtrl && ifs.tag == "interfaces" if _deactSet["k:interfaces"] == _|_ for ifd in ifs.children if (_ifTopCtrl || _ctrlIfdSet["k:\(ifd.tag)"] != _|_) && len(ifd.children) > 0 if _deactSet["k:interfaces\u0000\(ifd.tag)"] == _|_ if !_hasIfDel || _ifdMinDel["k:\(ifd.tag)"] == _|_ for u in ifd.children if u.tag == "unit" if _deactSet["k:interfaces\u0000\(ifd.tag)\u0000unit"] == _|_ for un in u.children if len(un.children) > 0 if _ctrlUnitSet["k:\(ifd.tag)\u0000\(un.tag)"] != _|_ if _deactSet["k:interfaces\u0000\(ifd.tag)\u0000unit\u0000\(un.tag)"] == _|_ && _activeCtrlUnitSet["k:\(ifd.tag)\u0000\(un.tag)"] != _|_ {
				let _ifdPk = "k:interfaces\u0000\(ifd.tag)"
				let _uPk = "\(_ifdPk)\u0000unit\u0000\(un.tag)"
				let _udis = [for x in un.children if x.tag == "disable" && x.raw != "" if _deactSet["\(_uPk)\u0000disable"] == _|_ && (x.attrs["op"] == _|_ || x.attrs["op"] == "set") if len([for _ in [1] if _hasIfDel for k in [_uPk, "\(_uPk)\u0000disable"] if _delLineMap[k] != _|_ if x.line_span.start_line <= _delLineMap[k] {true}]) == 0 {true}]
				let _udescs = [for ud in un.children if ud.tag == "description" if _deactSet["\(_uPk)\u0000description"] == _|_ for dv in ud.children if dv.raw != "" if _deactSet["\(_uPk)\u0000description\u0000\(dv.tag)"] == _|_ && (dv.attrs["op"] == _|_ || dv.attrs["op"] == "set") if len([for _ in [1] if _hasIfDel for k in [_uPk, "\(_uPk)\u0000description", "\(_uPk)\u0000description\u0000\(dv.tag)"] if _delLineMap[k] != _|_ if dv.line_span.start_line <= _delLineMap[k] {true}]) == 0 {dv.tag}]
				let _uaddrs = [for fam in un.children if fam.tag == "family" if _deactSet["\(_uPk)\u0000family"] == _|_ for inet in fam.children if inet.tag == "inet" if _deactSet["\(_uPk)\u0000family\u0000inet"] == _|_ for ad in inet.children if ad.tag == "address" if _deactSet["\(_uPk)\u0000family\u0000inet\u0000address"] == _|_ for av in ad.children if av.raw != "" if _deactSet["\(_uPk)\u0000family\u0000inet\u0000address\u0000\(av.tag)"] == _|_ && (av.attrs["op"] == _|_ || av.attrs["op"] == "set") if len([for _ in [1] if _hasIfDel for k in [_uPk, "\(_uPk)\u0000family", "\(_uPk)\u0000family\u0000inet", "\(_uPk)\u0000family\u0000inet\u0000address", "\(_uPk)\u0000family\u0000inet\u0000address\u0000\(av.tag)"] if _delLineMap[k] != _|_ if av.line_span.start_line <= _delLineMap[k] {true}]) == 0 {av.tag}]
				[{
					name: "\(ifd.tag).\(un.tag)"
					if len(_udescs) > 0 {description: _udescs[len(_udescs)-1]}
					if len(_uaddrs) > 0 {ipv4_addresses: _uaddrs}
					enabled:   len(_udis) == 0
					line_span: un.line_span
				}]
			}]),
			list.Concat([for ifs in input_ast.root.children if _hasIfCtrl && _hasIfDel && ifs.tag == "interfaces" if _deactSet["k:interfaces"] == _|_ for ifd in ifs.children if len(ifd.children) > 0 if _deactSet["k:interfaces\u0000\(ifd.tag)"] == _|_ if _ifdMinDel["k:\(ifd.tag)"] != _|_ for u in ifd.children if u.tag == "unit" if _deactSet["k:interfaces\u0000\(ifd.tag)\u0000unit"] == _|_ for un in u.children if len(un.children) > 0 if _deactSet["k:interfaces\u0000\(ifd.tag)\u0000unit\u0000\(un.tag)"] == _|_ && _activeCtrlUnitSet["k:\(ifd.tag)\u0000\(un.tag)"] != _|_ {
				let _minDel = _ifdMinDel["k:\(ifd.tag)"]
				let _ifdPk = "k:interfaces\u0000\(ifd.tag)"
				let _uPk = "\(_ifdPk)\u0000unit\u0000\(un.tag)"
				let _udis = [for c in un.children if c.tag == "disable" && c.raw != "" if _deactSet["\(_uPk)\u0000disable"] == _|_ && (c.attrs["op"] == _|_ || c.attrs["op"] == "set") if c.line_span.start_line > _minDel if len([for k in [_uPk, "\(_uPk)\u0000disable"] if _delLineMap[k] != _|_ if c.line_span.start_line <= _delLineMap[k] {true}]) == 0 {true}]
				let _udescs = [for ud in un.children if ud.tag == "description" if _deactSet["\(_uPk)\u0000description"] == _|_ for dv in ud.children if dv.raw != "" if _deactSet["\(_uPk)\u0000description\u0000\(dv.tag)"] == _|_ && (dv.attrs["op"] == _|_ || dv.attrs["op"] == "set") if dv.line_span.start_line > _minDel if len([for k in [_uPk, "\(_uPk)\u0000description", "\(_uPk)\u0000description\u0000\(dv.tag)"] if _delLineMap[k] != _|_ if dv.line_span.start_line <= _delLineMap[k] {true}]) == 0 {dv.tag}]
				let _uaddrs = [for fam in un.children if fam.tag == "family" if _deactSet["\(_uPk)\u0000family"] == _|_ for inet in fam.children if inet.tag == "inet" if _deactSet["\(_uPk)\u0000family\u0000inet"] == _|_ for ad in inet.children if ad.tag == "address" if _deactSet["\(_uPk)\u0000family\u0000inet\u0000address"] == _|_ for av in ad.children if av.raw != "" if _deactSet["\(_uPk)\u0000family\u0000inet\u0000address\u0000\(av.tag)"] == _|_ && (av.attrs["op"] == _|_ || av.attrs["op"] == "set") if av.line_span.start_line > _minDel if len([for k in [_uPk, "\(_uPk)\u0000family", "\(_uPk)\u0000family\u0000inet", "\(_uPk)\u0000family\u0000inet\u0000address", "\(_uPk)\u0000family\u0000inet\u0000address\u0000\(av.tag)"] if _delLineMap[k] != _|_ if av.line_span.start_line <= _delLineMap[k] {true}]) == 0 {av.tag}]
				[{
					name: "\(ifd.tag).\(un.tag)"
					if len(_udescs) > 0 {description: _udescs[len(_udescs)-1]}
					if len(_uaddrs) > 0 {ipv4_addresses: _uaddrs}
					enabled:   len(_udis) == 0
					line_span: un.line_span
				}]
			}]),
		])

		let _ifUnmodeledFast = list.Concat([
			[for lf in _allLeaves if len(lf.path) >= 1 && len(lf.path) <= 64 if lf.path[0] == "interfaces" if lf.op != "set" {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
			[for lf in _allLeaves if len(lf.path) >= 1 && len(lf.path) <= 64 if lf.path[0] == "interfaces" if lf.op == "set" if len(lf.path) != 3 && len(lf.path) != 4 && len(lf.path) != 5 && len(lf.path) != 6 && len(lf.path) != 8 {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
			[for lf in _allLeaves if len(lf.path) == 3 if lf.path[0] == "interfaces" && lf.op == "set" if lf.path[2] != "disable" {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
			[for lf in _allLeaves if len(lf.path) == 4 if lf.path[0] == "interfaces" && lf.op == "set" if lf.path[2] != "description" {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
			[for lf in _allLeaves if len(lf.path) == 5 if lf.path[0] == "interfaces" && lf.op == "set" if lf.path[2] != "unit" || lf.path[4] != "disable" {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
			[for lf in _allLeaves if len(lf.path) == 6 if lf.path[0] == "interfaces" && lf.op == "set" if lf.path[2] != "unit" || lf.path[4] != "description" {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
			[for lf in _allLeaves if len(lf.path) == 8 if lf.path[0] == "interfaces" && lf.op == "set" if lf.path[2] != "unit" || lf.path[4] != "family" || lf.path[5] != "inet" || lf.path[6] != "address" {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
		])
		let _fwUnmodeledFast = list.Concat([
			[for lf in _allLeaves if len(lf.path) >= 1 && len(lf.path) <= 64 if lf.path[0] == "firewall" if lf.op != "set" || len(lf.path) != 9 {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
			[for lf in _allLeaves if len(lf.path) == 9 if lf.path[0] == "firewall" && lf.op == "set" if !(lf.path[1] == "family" && lf.path[2] == "inet" && lf.path[3] == "filter" && lf.path[5] == "term" && lf.path[7] == "then" && (lf.path[8] == "accept" || lf.path[8] == "discard" || lf.path[8] == "reject")) {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
		])

		let _acls = list.Concat([
			list.Concat([for fw in input_ast.root.children if (!_hasFwCtrl || !_fwTopCtrl) && fw.tag == "firewall" for fam in fw.children if fam.tag == "family" for inet in fam.children if inet.tag == "inet" for fltRoot in inet.children if fltRoot.tag == "filter" for flt in fltRoot.children if !_hasFwCtrl || _ctrlFltSet["k:\(flt.tag)"] == _|_ {
				let _entries = [for tmRoot in flt.children if tmRoot.tag == "term" for tm in tmRoot.children for th in tm.children if th.tag == "then" for idx, act in th.children if act.raw != "" && (act.tag == "accept" || act.tag == "discard" || act.tag == "reject") if len([for j, later in th.children if j > idx && later.raw != "" && (later.tag == "accept" || later.tag == "discard" || later.tag == "reject") {true}]) == 0 {
					action:    [if act.tag == "accept" {"permit"}, "deny"][0]
					raw:       tm.tag
					line_span: act.line_span
				}]
				[if len(_entries) > 0 {name: flt.tag, family: "ipv4", entries: _entries}]
			}]),
			list.Concat([for fw in input_ast.root.children if _hasFwCtrl && fw.tag == "firewall" if _deactSet["k:firewall"] == _|_ && _deactSet["k:firewall\u0000family"] == _|_ && _deactSet["k:firewall\u0000family\u0000inet"] == _|_ && _deactSet["k:firewall\u0000family\u0000inet\u0000filter"] == _|_ for fam in fw.children if fam.tag == "family" for inet in fam.children if inet.tag == "inet" for fltRoot in inet.children if fltRoot.tag == "filter" for flt in fltRoot.children if _fwTopCtrl || _ctrlFltSet["k:\(flt.tag)"] != _|_ {
				let _fltPk = "k:firewall\u0000family\u0000inet\u0000filter\u0000\(flt.tag)"
				let _fDeact = _deactSet[_fltPk] != _|_ || _deactSet["\(_fltPk)\u0000term"] != _|_
				let _fltMinDel = list.Max(list.Concat([[for _ in [1] if _hasFwDel for k in ["k:firewall", "k:firewall\u0000family", "k:firewall\u0000family\u0000inet", "k:firewall\u0000family\u0000inet\u0000filter", _fltPk, "\(_fltPk)\u0000term"] if _delLineMap[k] != _|_ {_delLineMap[k]}], [-1]]))
				let _fltSelfDel = _fltMinDel >= 0
				let _entries = list.Concat([for tmRoot in flt.children if !_fDeact && tmRoot.tag == "term" for tm in tmRoot.children {
					let _tmFast = !_fltSelfDel && _ctrlTermSet["k:\(flt.tag)\u0000\(tm.tag)"] == _|_
					let _tmPk = "\(_fltPk)\u0000term\u0000\(tm.tag)"
					let _tDeact = _deactSet[_tmPk] != _|_ || _deactSet["\(_tmPk)\u0000then"] != _|_
					list.Concat([
						[for _ in [1] if _tmFast for th in tm.children if th.tag == "then" for idx, act in th.children if act.raw != "" && (act.tag == "accept" || act.tag == "discard" || act.tag == "reject") if len([for j, later in th.children if j > idx && later.raw != "" && (later.tag == "accept" || later.tag == "discard" || later.tag == "reject") {true}]) == 0 {
							action:    [if act.tag == "accept" {"permit"}, "deny"][0]
							raw:       tm.tag
							line_span: act.line_span
						}],
						list.Concat([for _ in [1] if !_tmFast && !_tDeact {
							let _acts = [for th in tm.children if th.tag == "then" for act in th.children if act.raw != "" && (act.tag == "accept" || act.tag == "discard" || act.tag == "reject") && _deactSet["\(_tmPk)\u0000then\u0000\(act.tag)"] == _|_ if act.attrs["op"] == _|_ || act.attrs["op"] == "set" if act.line_span.start_line > _fltMinDel if len([for _ in [1] if _hasFwDel for k in [_tmPk, "\(_tmPk)\u0000then", "\(_tmPk)\u0000then\u0000\(act.tag)"] if _delLineMap[k] != _|_ if act.line_span.start_line <= _delLineMap[k] {true}]) == 0 {act}]
							let _tMax = list.Concat([[for _ in [1] if len(_acts) > 0 {list.Max([for a in _acts {a.line_span.start_line}])}], [-1]])[0]
							[for a in _acts if a.line_span.start_line == _tMax {
								action:    [if a.tag == "accept" {"permit"}, "deny"][0]
								raw:       tm.tag
								line_span: a.line_span
							}]
						}]),
					])
				}])
				[if len(_entries) > 0 {name: flt.tag, family: "ipv4", entries: _entries}]
			}]),
		])

		let _snmpLeaves = [for lf in _activeNonIfLeaves if len(lf.path) >= 3 if lf.path[0] == "snmp" && lf.path[1] == "community" {lf}]
		let _snmpNamesMap = {for lf in _snmpLeaves {(lf.path[2]): true}}
		let _snmpCommunities = [for cname, _ in _snmpNamesMap {
			let _authLeaves = [for lf in _snmpLeaves if lf.path[2] == cname if len(lf.path) == 5 && lf.path[3] == "authorization" && (lf.path[4] == "read-only" || lf.path[4] == "read-write") {lf}]
			let _authMax = list.Concat([[for _ in [1] if len(_authLeaves) > 0 {list.Max([for al in _authLeaves {al.line_span.start_line}])}], [-1]])[0]
			let _rw = len([for al in _authLeaves if al.path[4] == "read-write" && al.line_span.start_line == _authMax {true}]) > 0
			let _digest = hex.Encode(sha256.Sum256(cname))
			access: [if _rw {"rw"}, "ro"][0]
			community_meta: {present: true, format: "plaintext", sha256_prefix: strings.SliceRunes(_digest, 0, 12)}
		}]

		let _ntpServers = [for lf in _activeNonIfLeaves if len(lf.path) == 4 if lf.path[0] == "system" && lf.path[1] == "ntp" && lf.path[2] == "server" {lf.path[3]}]
		let _telnetOn = len([for lf in _activeNonIfLeaves if len(lf.path) >= 3 if lf.path[0] == "system" && lf.path[1] == "services" && lf.path[2] == "telnet" {true}]) > 0
		let _webHttpOn = len([for lf in _activeNonIfLeaves if len(lf.path) >= 4 if lf.path[0] == "system" && lf.path[1] == "services" && lf.path[2] == "web-management" && lf.path[3] == "http" {true}]) > 0
		let _webHttpsOn = len([for lf in _activeNonIfLeaves if len(lf.path) >= 4 if lf.path[0] == "system" && lf.path[1] == "services" && lf.path[2] == "web-management" && lf.path[3] == "https" {true}]) > 0
		let _sshOn = len([for lf in _activeNonIfLeaves if len(lf.path) >= 3 if lf.path[0] == "system" && lf.path[1] == "services" && lf.path[2] == "ssh" {true}]) > 0

		let _nonIfUnmodeled = list.Concat([
			[for lf in _nonFwIfWalk if len(lf.path) < 3 || len(lf.path) > 5 {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
			[for lf in _nonFwIfWalk if len(lf.path) == 3 if !((lf.path[0] == "system" && lf.path[1] == "host-name") || (lf.path[0] == "system" && lf.path[1] == "services" && (lf.path[2] == "telnet" || lf.path[2] == "ssh")) || (lf.path[0] == "snmp" && lf.path[1] == "community")) {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
			[for lf in _nonFwIfWalk if len(lf.path) == 4 if !((lf.path[0] == "system" && lf.path[1] == "ntp" && lf.path[2] == "server") || (lf.path[0] == "system" && lf.path[1] == "services" && lf.path[2] == "web-management" && (lf.path[3] == "http" || lf.path[3] == "https"))) {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
			[for lf in _nonFwIfWalk if len(lf.path) == 5 if !(lf.path[0] == "snmp" && lf.path[1] == "community" && lf.path[3] == "authorization" && (lf.path[4] == "read-only" || lf.path[4] == "read-write")) {path: lf.path, tag: lf.tag, line_span: lf.line_span, raw: lf.raw}],
		])
		let _unmodeledClean = list.Concat([_ifUnmodeledFast, _fwUnmodeledFast, _nonIfUnmodeled])

		output: {
			ir: {
				schema_version: "1"
				metadata: {
					if len(_hostFlat) > 0 {hostname: _hostFlat[0]}
					vendor_syntax:              context.vendor_syntax
					syntax_family:              "set"
					includes_implicit_defaults: context.includes_implicit_defaults
				}
				if len(_interfaces) > 0 {interfaces: _interfaces}
				if len(_acls) > 0 {acls: _acls}
				services: {
					if _sshOn {ssh: enabled: true}
					telnet: enabled:       _telnetOn
					http_server: enabled:  _webHttpOn
					https_server: enabled: _webHttpsOn
					if len(_snmpCommunities) > 0 {snmp: {enabled: true, communities: _snmpCommunities}}
					if len(_ntpServers) > 0 {ntp: servers: _ntpServers}
				}
				unmodeled_stanzas: _unmodeledClean
			}
			unmodeled_stanzas: _unmodeledClean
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
			{rule_id: "ncm.hygiene.junos_telnet_disabled", severity: "high", ir_path: "services.telnet.enabled", if _telnetOn {status: "fail", message: "Junos telnet service is enabled", remediation: "delete system services telnet"}, if !_telnetOn {status: "pass", message: "Junos telnet service is disabled"}},
			{rule_id: "ncm.hygiene.junos_jweb_restricted", severity: "high", ir_path: "services.https_server.enabled", if _webOn {status: "fail", message: "Junos J-Web management UI is enabled", remediation: "delete system services web-management https"}, if !_webOn {status: "pass", message: "Junos J-Web management UI is disabled"}},
		]
		cve_rules: []
	}

	cve_rules: [{cve_id: "CVE-2023-36845", title: "Juniper Junos OS J-Web Pre-Auth RCE", severity: "critical", requires_implicit_defaults: false, vulnerable_when_path: "services.https_server.enabled", mitigated_description: "J-Web service disabled on management plane", affected_ports: [80, 443]}]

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
		let _hostCmds = [for k, h in desired.metadata if k == "hostname" {"set system host-name \(h)"}]
		let _svcCmds = list.Concat([
			for k, svc in desired if k == "services" {
				list.Concat([
					list.Concat([for sk, sv in svc if sk == "telnet" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"delete system services telnet"}, if ev {"set system services telnet"}]}])}]),
					list.Concat([for sk, sv in svc if sk == "http_server" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"delete system services web-management http"}, if ev {"set system services web-management http"}]}])}]),
					list.Concat([for sk, sv in svc if sk == "https_server" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"delete system services web-management https"}, if ev {"set system services web-management https"}]}])}]),
					list.Concat([for sk, sv in svc if sk == "ssh" {list.Concat([for ek, ev in sv if ek == "enabled" {[if !ev {"delete system services ssh"}, if ev {"set system services ssh"}]}])}]),
					list.Concat([for sk, sv in svc if sk == "ntp" {list.Concat([for nk, nv in sv if nk == "servers" {[for s in nv {"set system ntp server \(s)"}]}])}]),
				])
			},
		])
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
		let _ifaceCmds = list.Concat([
			for k, ifaces in desired if k == "interfaces" {
				list.Concat([
					for iface in ifaces {
						let _parts = strings.Split(iface.name, ".")
						let _hasUnit = [if len(_parts) == 2 {_parts[0] != "" && _parts[1] != ""}, false][0]
						let _ifd = _parts[0]
						let _unit = [if _hasUnit {_parts[1]}, ""][0]
						let _ipList = list.Concat([for fk, fv in iface if fk == "ipv4_addresses" {fv}])
						let _enabling = len([for fk, fv in iface if fk == "enabled" if fv {true}]) > 0
						let _ambiguousEnable = _hasUnit && _enabling && _obsDisabledIfds[_ifd] != _|_ && _desEnabledIfds[_ifd] == _|_
						let _unitCheck = {ok: true, if (len(_ipList) > 0 && !_hasUnit) || _ambiguousEnable {ok: false}}
						let _descs = [for fk, fv in iface if fk == "description" && _unitCheck.ok {
							if _hasUnit {"set interfaces \(_ifd) unit \(_unit) description \"\(fv)\""}
							if !_hasUnit {"set interfaces \(iface.name) description \"\(fv)\""}
						}]
						let _ips = [for ip in _ipList if _unitCheck.ok {"set interfaces \(_ifd) unit \(_unit) family inet address \(ip)"}]
						let _dis = list.Concat([for fk, fv in iface if fk == "enabled" && _unitCheck.ok {
							if _hasUnit {[if !fv {"set interfaces \(_ifd) unit \(_unit) disable"}, if fv {"delete interfaces \(_ifd) unit \(_unit) disable"}]}
							if !_hasUnit {[if !fv {"set interfaces \(iface.name) disable"}, if fv {"delete interfaces \(iface.name) disable"}]}
						}])
						list.Concat([_descs, _ips, _dis])
					},
				])
			},
		])
		let _obsIfaces = list.Concat([for k, v in observed if k == "interfaces" {v}])
		let _desIfaceSet = {for k, v in desired if k == "interfaces" {for iface in v {"k:\(iface.name)": true}}}
		let _ifaceRem = len(list.Concat([for k, _ in desired if k == "interfaces" {[for oi in _obsIfaces if _desIfaceSet["k:\(oi.name)"] == _|_ {true}]}])) > 0
		let _ifaceIpRem = len(list.Concat([for k, desIfs in desired if k == "interfaces" {
			list.Concat([for oi in _obsIfaces {
				list.Concat([for fk, oips in oi if fk == "ipv4_addresses" {
					list.Concat([for di in desIfs if di.name == oi.name {
						list.Concat([for dfk, dips in di if dfk == "ipv4_addresses" {
							let _desIpSet = {for ip in dips {"k:\(ip)": true}}
							[for ip in oips if _desIpSet["k:\(ip)"] == _|_ {true}]
						}])
					}])
				}])
			}])
		}])) > 0
		let _obsNtpSrvs = list.Concat([for k, svc in observed if k == "services" {list.Concat([for sk, ntp in svc if sk == "ntp" {list.Concat([for nk, srvs in ntp if nk == "servers" {srvs}])}])}])
		let _ntpRem = len(list.Concat([for k, svc in desired if k == "services" {
			list.Concat([for sk, ntp in svc if sk == "ntp" {
				list.Concat([for nk, srvs in ntp if nk == "servers" {
					let _desNtpSet = {for s in srvs {"k:\(s)": true}}
					[for os in _obsNtpSrvs if _desNtpSet["k:\(os)"] == _|_ {true}]
				}])
			}])
		}])) > 0
		let _remCheck = {ok: true, if _ifaceRem || _ifaceIpRem || _ntpRem {ok: false}}
		let _rawCmds = list.Concat([_hostCmds, _svcCmds, _ifaceCmds])
		let _allCmds = [if _remCheck.ok {_rawCmds}][0]
		commands: _allCmds, payload_text: strings.Join(_allCmds, "\n"), payload_json: null
	}
}

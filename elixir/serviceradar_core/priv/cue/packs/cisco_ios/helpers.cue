package pack

import (
	"crypto/sha256"
	"encoding/hex"
	"list"
	"strconv"
	"strings"
)

_parseAclEntry: {
	raw:       _
	line_span: _
	is_std:    _
	let _span = line_span
	let _raw = strings.TrimSpace(raw)
	let _toks = strings.Fields(_raw)
	let _n = len(_toks)
	let _t0 = [if _n > 0 {_toks[0]}, ""][0]
	let _t1 = [if _n > 1 {_toks[1]}, ""][0]
	let _hasSeq = _n > 1 && (_t1 == "permit" || _t1 == "deny" || _t1 == "remark") && len(_t0) <= 9 && _t0 =~ "^[1-9][0-9]*$"
	let _actTok = [if _hasSeq {_t1}, if _n > 0 {_t0}, "remark"][0]
	let _action = [if _actTok == "permit" || _actTok == "deny" || _actTok == "remark" {_actTok}, "remark"][0]
	let _base = [if _hasSeq {2}, 1][0]
	let _rlen = _n - _base
	let _b0 = [if _n > _base {_toks[_base]}, ""][0]
	let _b1 = [if _n > _base+1 {_toks[_base+1]}, ""][0]
	let _extBase = !is_std && _action != "remark" && _rlen >= 3
	let _s1 = [if _extBase {_toks[_base+1]}, ""][0]
	let _s2 = [if _extBase {_toks[_base+2]}, ""][0]
	let _srcLen = [if _extBase && !(_s1 == "any" || strings.Contains(_s1, "/")) && (_s1 == "host" || (strings.Contains(_s2, ".") && _s2 != "eq" && _s2 != "gt" && _s2 != "lt" && _s2 != "neq" && _s2 != "range")) {2}, 1][0]
	let _dstIdx = _base + 1 + _srcLen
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
	let _stdSrc = [if is_std && _action != "remark" && _rlen == 1 {_b0}, if is_std && _action != "remark" && _rlen == 2 && (_b0 == "host" || strings.Contains(_b1, ".")) {"\(_b0) \(_b1)"}, ""][0]
	entry: {
		if _hasSeq {seq: strconv.Atoi(_t0)}
		action: _action
		if _stdSrc != "" {src: _stdSrc}
		if _extOk {
			protocol: _b0
			src:      [if _srcLen == 2 {"\(_s1) \(_s2)"}, _s1][0]
			dst:      [if _dstLen == 2 {"\(_d1) \(_d2)"}, _d1][0]
			if _remSinglePort {dst_port: [if _remOp == "eq" {_toks[_remIdx+1]}, "\(_remOp) \(_toks[_remIdx+1])"][0]}
			if _remRange {dst_port: "range \(_toks[_remIdx+1]) \(_toks[_remIdx+2])"}
		}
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

#ParseIosKey: {
	toks: [...string]
	let _t = toks
	let _t0 = [if len(_t) >= 1 {_t[0]}, ""][0]
	let _isTypeCode = _t0 == "0" || _t0 == "6" || _t0 == "7"
	let _hasTypedVal = _isTypeCode && len(_t) >= 2
	let _val = [if _hasTypedVal {_t[1]}, if len(_t) >= 1 && !_isTypeCode {_t[0]}, ""][0]
	let _fmt = [if _hasTypedVal && _t0 == "7" {"type7"}, if _hasTypedVal && _t0 == "6" {"aes"}, "plaintext"][0]
	let _consumed = [if _hasTypedVal {2}, if _val != "" {1}, 0][0]
	has_key:  _val != ""
	consumed: _consumed
	if _val != "" {
		meta: {
			present:       true
			format:        _fmt
			sha256_prefix: strings.SliceRunes(hex.Encode(sha256.Sum256(_val)), 0, 12)
		}
	}
}

#ParseSnmpCommunity: {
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

#ParseIosSnmpUser: {
	toks: [...string]
	let _t = toks
	let _isEnc = len([for tok in _t if strings.ToLower(tok) == "encrypted" {true}]) > 0
	let _encCount = len([for tok in _t if strings.ToLower(tok) == "encrypted" {true}])
	let _snmpFmt = [if _isEnc {"unknown"}, "plaintext"][0]
	let _hasGroup = len(list.Concat([for _ in [1] if len(_t) >= 2 {[if strings.ToLower(_t[1]) != "v3" {true}]}])) > 0
	let _v3Idx = [if _hasGroup {2}, 1][0]
	let _hasV3 = len(list.Concat([for _ in [1] if len(_t) > _v3Idx {[if strings.ToLower(_t[_v3Idx]) == "v3" {true}]}])) > 0
	let _authPos = [for idx, tok in _t if tok == "auth" {idx}]
	let _authAfter = [for idx, tok in _t if len(_authPos) > 0 && idx > _authPos[0] {tok}]
	let _privPos = [for idx, tok in _t if tok == "priv" {idx}]
	let _privAfter = [for idx, tok in _t if len(_privPos) > 0 && idx > _privPos[0] {tok}]
	let _p0 = [if len(_privAfter) >= 1 {_privAfter[0]}, ""][0]
	let _p1 = [if len(_privAfter) >= 2 {_privAfter[1]}, ""][0]
	let _isAesBits = strings.ToLower(_p0) == "aes" && (_p1 == "128" || _p1 == "192" || _p1 == "256")
	let _privVal = [if _isAesBits && len(_privAfter) >= 3 {_privAfter[2]}, if !_isAesBits && len(_privAfter) >= 2 {_privAfter[1]}, ""][0]
	let _privProto = [if _isAesBits {"\(_p0)-\(_p1)"}, _p0][0]
	let _authConsumed = [if len(_authPos) == 1 && len(_authAfter) >= 2 {3}, 0][0]
	let _privConsumed = [if len(_privPos) == 1 && _isAesBits && len(_privAfter) >= 3 {4}, if len(_privPos) == 1 && !_isAesBits && len(_privAfter) >= 2 {3}, 0][0]
	let _baseConsumed = [if _hasGroup {2}, 1][0] + [if _hasV3 {1}, 0][0] + _encCount
	valid:         len(_t) >= 1
	fully_modeled: len(_t) >= 1 && _hasV3 && _encCount <= 1 && len(_authPos) <= 1 && len(_privPos) <= 1 && len(_t) == _baseConsumed + _authConsumed + _privConsumed
	if len(_t) >= 1 {
		user: {
			username: _t[0]
			if _hasGroup {group: _t[1]}
			if len(_authAfter) >= 2 {
				let _ad = hex.Encode(sha256.Sum256(_authAfter[1]))
				auth_proto: _authAfter[0]
				auth_meta: {present: true, format: _snmpFmt, sha256_prefix: strings.SliceRunes(_ad, 0, 12)}
			}
			if _privVal != "" {
				let _pd = hex.Encode(sha256.Sum256(_privVal))
				priv_proto: _privProto
				priv_meta: {present: true, format: _snmpFmt, sha256_prefix: strings.SliceRunes(_pd, 0, 12)}
			}
		}
	}
}

#ParseIosUser: {
	toks: [...string]
	let _t = toks
	let _secPos = [for idx, tok in _t if idx >= 1 && tok == "secret" {idx}]
	let _pwdPos = [for idx, tok in _t if idx >= 1 && tok == "password" {idx}]
	let _pos = [if len(_secPos) > 0 {_secPos[0]}, if len(_pwdPos) > 0 {_pwdPos[0]}, -1][0]
	let _privPos = [for idx, tok in _t if idx >= 1 && (_pos < 0 || idx < _pos) && tok == "privilege" {idx}]
	let _hasPriv = len(_privPos) == 1
	let _privIdx = [if _hasPriv {_privPos[0]}, -1][0]
	let _privStr = [if _hasPriv && len(_t) > _privIdx + 1 {_t[_privIdx + 1]}, ""][0]
	let _privParsed = [if _privStr != "" {strconv.Atoi(_privStr)}, -1][0]
	let _privIntOk = _privStr != "" && (_privParsed & int) != _|_
	let _privVal = [if _privIntOk {_privParsed}, -1][0]
	let _privValid = len(list.Concat([for _ in [1] if _privIntOk {[if _privVal >= 0 && _privVal <= 15 {true}]}])) > 0
	let _privConsumed = [if _hasPriv && _privValid {2}, 0][0]
	let _after = [for idx, tok in _t if _pos >= 0 && idx > _pos {tok}]
	let _a0 = [if len(_after) >= 1 {_after[0]}, ""][0]
	let _isCode = _a0 == "0" || _a0 == "4" || _a0 == "5" || _a0 == "6" || _a0 == "7" || _a0 == "8" || _a0 == "9"
	let _hasTyped = _isCode && len(_after) >= 2
	let _val = [if _hasTyped {_after[1]}, if len(_after) >= 1 && !_isCode {_after[0]}, ""][0]
	let _credConsumed = [if _pos >= 0 && _hasTyped {3}, if _pos >= 0 && _val != "" {2}, 0][0]
	let _fmt = [
		if _hasTyped && _a0 == "9" {"scrypt"},
		if _hasTyped && _a0 == "8" {"pbkdf2"},
		if _hasTyped && _a0 == "7" {"type7"},
		if _hasTyped && _a0 == "6" {"aes"},
		if _hasTyped && _a0 == "5" {"md5"},
		if _hasTyped && _a0 == "4" {"sha256"},
		if _hasTyped && _a0 == "0" {"plaintext"},
		if strings.HasPrefix(_val, "$9$") {"scrypt"},
		if strings.HasPrefix(_val, "$8$") {"pbkdf2"},
		if strings.HasPrefix(_val, "$1$") {"md5"},
		if strings.HasPrefix(_val, "$5$") || strings.HasPrefix(_val, "$6$") {"sha256"},
		"plaintext",
	][0]
	has_priv:      _hasPriv && _privValid
	if _hasPriv && _privValid {privilege: _privVal}
	has_cred:      _val != ""
	if _val != "" {
		meta: {present: true, format: _fmt, sha256_prefix: strings.SliceRunes(hex.Encode(sha256.Sum256(_val)), 0, 12)}
	}
	fully_modeled: len(_t) >= 1 && _val != "" && (!_hasPriv || _privValid) && len(_t) == 1 + _privConsumed + _credConsumed
}

#ParseAaaAddress: {
	raw_args:     string
	port_keyword: string
	default_port: int
	let _toks = strings.Fields(raw_args)
	let _validBase = len(_toks) >= 2 && (_toks[0] == "ipv4" || _toks[0] == "ipv6")
	let _portPos = [for idx, t in _toks if idx >= 2 && t == port_keyword {idx}]
	let _portAt2 = len([for p in _portPos if p == 2 {true}]) == 1
	let _portStrs = list.Concat([for p in _portPos {[if len(_toks) > p + 1 {_toks[p + 1]}]}])
	let _portStr = [if len(_portStrs) > 0 {_portStrs[0]}, ""][0]
	let _portParsed = [if _portStr != "" {strconv.Atoi(_portStr)}, 0][0]
	let _portIntOk = _portStr != "" && (_portParsed & int) != _|_
	let _portValid = len(list.Concat([for _ in [1] if _portIntOk {[if _portParsed >= 1 && _portParsed <= 65535 {true}]}])) > 0
	valid:         _validBase
	host:          [if _validBase {_toks[1]}, ""][0]
	port:          [if _portValid {_portParsed}, default_port][0]
	fully_modeled: _validBase && (len(_toks) == 2 || (len(_toks) == 4 && len(_portPos) == 1 && _portAt2 && _portValid))
}

#ParseLegacyAaaHost: {
	raw_args:     string
	port_keyword: string
	default_port: int
	let _toks = strings.Fields(strings.TrimPrefix(raw_args, "host "))
	let _keyPos = [for idx, t in _toks if idx >= 1 && t == "key" {idx}]
	let _keyStart = [if len(_keyPos) > 0 {_keyPos[0]}, len(_toks)][0]
	let _keyAfter = [for idx, t in _toks if idx > _keyStart {t}]
	let _parsedKey = #ParseIosKey & {toks: _keyAfter}
	let _keyConsumed = [if len(_keyPos) > 0 && _parsedKey.has_key {1 + _parsedKey.consumed}, 0][0]
	let _portPos = [for idx, t in _toks if idx >= 1 && (idx < _keyStart || idx > _keyStart + _parsedKey.consumed) && t == port_keyword {idx}]
	let _portStrs = list.Concat([for p in _portPos {[if len(_toks) > p + 1 && (p + 1 < _keyStart || p + 1 > _keyStart + _parsedKey.consumed) {_toks[p + 1]}]}])
	let _portStr = [if len(_portStrs) > 0 {_portStrs[0]}, ""][0]
	let _portParsed = [if _portStr != "" {strconv.Atoi(_portStr)}, 0][0]
	let _portIntOk = _portStr != "" && (_portParsed & int) != _|_
	let _portValid = len(list.Concat([for _ in [1] if _portIntOk {[if _portParsed >= 1 && _portParsed <= 65535 {true}]}])) > 0
	let _portConsumed = [if _portValid {2}, 0][0]
	valid:         len(_toks) >= 1
	host:          [if len(_toks) >= 1 {_toks[0]}, ""][0]
	port:          [if _portValid {_portParsed}, default_port][0]
	has_key:       len(_keyPos) > 0 && _parsedKey.has_key
	if len(_keyPos) > 0 && _parsedKey.has_key {
		secret_meta: _parsedKey.meta
	}
	fully_modeled: len(_toks) >= 1 && len(_toks) == 1 + _portConsumed + _keyConsumed && (len(_keyPos) == 0 || _parsedKey.has_key)
}

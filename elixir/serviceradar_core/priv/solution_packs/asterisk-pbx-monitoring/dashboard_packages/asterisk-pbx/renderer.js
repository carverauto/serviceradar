function jm(f) {
  return f && f.__esModule && Object.prototype.hasOwnProperty.call(f, "default") ? f.default : f;
}
var pf = { exports: {} }, Au = {};
var Yr;
function Hm() {
  if (Yr) return Au;
  Yr = 1;
  var f = /* @__PURE__ */ Symbol.for("react.transitional.element"), y = /* @__PURE__ */ Symbol.for("react.fragment");
  function p(s, O, H) {
    var D = null;
    if (H !== void 0 && (D = "" + H), O.key !== void 0 && (D = "" + O.key), "key" in O) {
      H = {};
      for (var Q in O)
        Q !== "key" && (H[Q] = O[Q]);
    } else H = O;
    return O = H.ref, {
      $$typeof: f,
      type: s,
      key: D,
      ref: O !== void 0 ? O : null,
      props: H
    };
  }
  return Au.Fragment = y, Au.jsx = p, Au.jsxs = p, Au;
}
var Qr;
function Cm() {
  return Qr || (Qr = 1, pf.exports = Hm()), pf.exports;
}
var U = Cm(), zf = { exports: {} }, J = {};
var Gr;
function Bm() {
  if (Gr) return J;
  Gr = 1;
  var f = /* @__PURE__ */ Symbol.for("react.transitional.element"), y = /* @__PURE__ */ Symbol.for("react.portal"), p = /* @__PURE__ */ Symbol.for("react.fragment"), s = /* @__PURE__ */ Symbol.for("react.strict_mode"), O = /* @__PURE__ */ Symbol.for("react.profiler"), H = /* @__PURE__ */ Symbol.for("react.consumer"), D = /* @__PURE__ */ Symbol.for("react.context"), Q = /* @__PURE__ */ Symbol.for("react.forward_ref"), x = /* @__PURE__ */ Symbol.for("react.suspense"), z = /* @__PURE__ */ Symbol.for("react.memo"), Y = /* @__PURE__ */ Symbol.for("react.lazy"), N = /* @__PURE__ */ Symbol.for("react.activity"), X = Symbol.iterator;
  function zl(d) {
    return d === null || typeof d != "object" ? null : (d = X && d[X] || d["@@iterator"], typeof d == "function" ? d : null);
  }
  var fl = {
    isMounted: function() {
      return !1;
    },
    enqueueForceUpdate: function() {
    },
    enqueueReplaceState: function() {
    },
    enqueueSetState: function() {
    }
  }, rl = Object.assign, w = {};
  function hl(d, _, R) {
    this.props = d, this.context = _, this.refs = w, this.updater = R || fl;
  }
  hl.prototype.isReactComponent = {}, hl.prototype.setState = function(d, _) {
    if (typeof d != "object" && typeof d != "function" && d != null)
      throw Error(
        "takes an object of state variables to update or a function which returns an object of state variables."
      );
    this.updater.enqueueSetState(this, d, _, "setState");
  }, hl.prototype.forceUpdate = function(d) {
    this.updater.enqueueForceUpdate(this, d, "forceUpdate");
  };
  function Bl() {
  }
  Bl.prototype = hl.prototype;
  function sl(d, _, R) {
    this.props = d, this.context = _, this.refs = w, this.updater = R || fl;
  }
  var k = sl.prototype = new Bl();
  k.constructor = sl, rl(k, hl.prototype), k.isPureReactComponent = !0;
  var vl = Array.isArray;
  function F() {
  }
  var V = { H: null, A: null, T: null, S: null }, j = Object.prototype.hasOwnProperty;
  function El(d, _, R) {
    var B = R.ref;
    return {
      $$typeof: f,
      type: d,
      key: _,
      ref: B !== void 0 ? B : null,
      props: R
    };
  }
  function _t(d, _) {
    return El(d.type, _, d.props);
  }
  function $l(d) {
    return typeof d == "object" && d !== null && d.$$typeof === f;
  }
  function Jl(d) {
    var _ = { "=": "=0", ":": "=2" };
    return "$" + d.replace(/[=:]/g, function(R) {
      return _[R];
    });
  }
  var Rt = /\/+/g;
  function Ot(d, _) {
    return typeof d == "object" && d !== null && d.key != null ? Jl("" + d.key) : _.toString(36);
  }
  function Yl(d) {
    switch (d.status) {
      case "fulfilled":
        return d.value;
      case "rejected":
        throw d.reason;
      default:
        switch (typeof d.status == "string" ? d.then(F, F) : (d.status = "pending", d.then(
          function(_) {
            d.status === "pending" && (d.status = "fulfilled", d.value = _);
          },
          function(_) {
            d.status === "pending" && (d.status = "rejected", d.reason = _);
          }
        )), d.status) {
          case "fulfilled":
            return d.value;
          case "rejected":
            throw d.reason;
        }
    }
    throw d;
  }
  function m(d, _, R, B, K) {
    var I = typeof d;
    (I === "undefined" || I === "boolean") && (d = null);
    var dl = !1;
    if (d === null) dl = !0;
    else
      switch (I) {
        case "bigint":
        case "string":
        case "number":
          dl = !0;
          break;
        case "object":
          switch (d.$$typeof) {
            case f:
            case y:
              dl = !0;
              break;
            case Y:
              return dl = d._init, m(
                dl(d._payload),
                _,
                R,
                B,
                K
              );
          }
      }
    if (dl)
      return K = K(d), dl = B === "" ? "." + Ot(d, 0) : B, vl(K) ? (R = "", dl != null && (R = dl.replace(Rt, "$&/") + "/"), m(K, _, R, "", function(Ua) {
        return Ua;
      })) : K != null && ($l(K) && (K = _t(
        K,
        R + (K.key == null || d && d.key === K.key ? "" : ("" + K.key).replace(
          Rt,
          "$&/"
        ) + "/") + dl
      )), _.push(K)), 1;
    dl = 0;
    var Wl = B === "" ? "." : B + ":";
    if (vl(d))
      for (var Dl = 0; Dl < d.length; Dl++)
        B = d[Dl], I = Wl + Ot(B, Dl), dl += m(
          B,
          _,
          R,
          I,
          K
        );
    else if (Dl = zl(d), typeof Dl == "function")
      for (d = Dl.call(d), Dl = 0; !(B = d.next()).done; )
        B = B.value, I = Wl + Ot(B, Dl++), dl += m(
          B,
          _,
          R,
          I,
          K
        );
    else if (I === "object") {
      if (typeof d.then == "function")
        return m(
          Yl(d),
          _,
          R,
          B,
          K
        );
      throw _ = String(d), Error(
        "Objects are not valid as a React child (found: " + (_ === "[object Object]" ? "object with keys {" + Object.keys(d).join(", ") + "}" : _) + "). If you meant to render a collection of children, use an array instead."
      );
    }
    return dl;
  }
  function M(d, _, R) {
    if (d == null) return d;
    var B = [], K = 0;
    return m(d, B, "", "", function(I) {
      return _.call(R, I, K++);
    }), B;
  }
  function G(d) {
    if (d._status === -1) {
      var _ = d._result;
      _ = _(), _.then(
        function(R) {
          (d._status === 0 || d._status === -1) && (d._status = 1, d._result = R);
        },
        function(R) {
          (d._status === 0 || d._status === -1) && (d._status = 2, d._result = R);
        }
      ), d._status === -1 && (d._status = 0, d._result = _);
    }
    if (d._status === 1) return d._result.default;
    throw d._result;
  }
  var al = typeof reportError == "function" ? reportError : function(d) {
    if (typeof window == "object" && typeof window.ErrorEvent == "function") {
      var _ = new window.ErrorEvent("error", {
        bubbles: !0,
        cancelable: !0,
        message: typeof d == "object" && d !== null && typeof d.message == "string" ? String(d.message) : String(d),
        error: d
      });
      if (!window.dispatchEvent(_)) return;
    } else if (typeof process == "object" && typeof process.emit == "function") {
      process.emit("uncaughtException", d);
      return;
    }
    console.error(d);
  }, nl = {
    map: M,
    forEach: function(d, _, R) {
      M(
        d,
        function() {
          _.apply(this, arguments);
        },
        R
      );
    },
    count: function(d) {
      var _ = 0;
      return M(d, function() {
        _++;
      }), _;
    },
    toArray: function(d) {
      return M(d, function(_) {
        return _;
      }) || [];
    },
    only: function(d) {
      if (!$l(d))
        throw Error(
          "React.Children.only expected to receive a single React element child."
        );
      return d;
    }
  };
  return J.Activity = N, J.Children = nl, J.Component = hl, J.Fragment = p, J.Profiler = O, J.PureComponent = sl, J.StrictMode = s, J.Suspense = x, J.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = V, J.__COMPILER_RUNTIME = {
    __proto__: null,
    c: function(d) {
      return V.H.useMemoCache(d);
    }
  }, J.cache = function(d) {
    return function() {
      return d.apply(null, arguments);
    };
  }, J.cacheSignal = function() {
    return null;
  }, J.cloneElement = function(d, _, R) {
    if (d == null)
      throw Error(
        "The argument must be a React element, but you passed " + d + "."
      );
    var B = rl({}, d.props), K = d.key;
    if (_ != null)
      for (I in _.key !== void 0 && (K = "" + _.key), _)
        !j.call(_, I) || I === "key" || I === "__self" || I === "__source" || I === "ref" && _.ref === void 0 || (B[I] = _[I]);
    var I = arguments.length - 2;
    if (I === 1) B.children = R;
    else if (1 < I) {
      for (var dl = Array(I), Wl = 0; Wl < I; Wl++)
        dl[Wl] = arguments[Wl + 2];
      B.children = dl;
    }
    return El(d.type, K, B);
  }, J.createContext = function(d) {
    return d = {
      $$typeof: D,
      _currentValue: d,
      _currentValue2: d,
      _threadCount: 0,
      Provider: null,
      Consumer: null
    }, d.Provider = d, d.Consumer = {
      $$typeof: H,
      _context: d
    }, d;
  }, J.createElement = function(d, _, R) {
    var B, K = {}, I = null;
    if (_ != null)
      for (B in _.key !== void 0 && (I = "" + _.key), _)
        j.call(_, B) && B !== "key" && B !== "__self" && B !== "__source" && (K[B] = _[B]);
    var dl = arguments.length - 2;
    if (dl === 1) K.children = R;
    else if (1 < dl) {
      for (var Wl = Array(dl), Dl = 0; Dl < dl; Dl++)
        Wl[Dl] = arguments[Dl + 2];
      K.children = Wl;
    }
    if (d && d.defaultProps)
      for (B in dl = d.defaultProps, dl)
        K[B] === void 0 && (K[B] = dl[B]);
    return El(d, I, K);
  }, J.createRef = function() {
    return { current: null };
  }, J.forwardRef = function(d) {
    return { $$typeof: Q, render: d };
  }, J.isValidElement = $l, J.lazy = function(d) {
    return {
      $$typeof: Y,
      _payload: { _status: -1, _result: d },
      _init: G
    };
  }, J.memo = function(d, _) {
    return {
      $$typeof: z,
      type: d,
      compare: _ === void 0 ? null : _
    };
  }, J.startTransition = function(d) {
    var _ = V.T, R = {};
    V.T = R;
    try {
      var B = d(), K = V.S;
      K !== null && K(R, B), typeof B == "object" && B !== null && typeof B.then == "function" && B.then(F, al);
    } catch (I) {
      al(I);
    } finally {
      _ !== null && R.types !== null && (_.types = R.types), V.T = _;
    }
  }, J.unstable_useCacheRefresh = function() {
    return V.H.useCacheRefresh();
  }, J.use = function(d) {
    return V.H.use(d);
  }, J.useActionState = function(d, _, R) {
    return V.H.useActionState(d, _, R);
  }, J.useCallback = function(d, _) {
    return V.H.useCallback(d, _);
  }, J.useContext = function(d) {
    return V.H.useContext(d);
  }, J.useDebugValue = function() {
  }, J.useDeferredValue = function(d, _) {
    return V.H.useDeferredValue(d, _);
  }, J.useEffect = function(d, _) {
    return V.H.useEffect(d, _);
  }, J.useEffectEvent = function(d) {
    return V.H.useEffectEvent(d);
  }, J.useId = function() {
    return V.H.useId();
  }, J.useImperativeHandle = function(d, _, R) {
    return V.H.useImperativeHandle(d, _, R);
  }, J.useInsertionEffect = function(d, _) {
    return V.H.useInsertionEffect(d, _);
  }, J.useLayoutEffect = function(d, _) {
    return V.H.useLayoutEffect(d, _);
  }, J.useMemo = function(d, _) {
    return V.H.useMemo(d, _);
  }, J.useOptimistic = function(d, _) {
    return V.H.useOptimistic(d, _);
  }, J.useReducer = function(d, _, R) {
    return V.H.useReducer(d, _, R);
  }, J.useRef = function(d) {
    return V.H.useRef(d);
  }, J.useState = function(d) {
    return V.H.useState(d);
  }, J.useSyncExternalStore = function(d, _, R) {
    return V.H.useSyncExternalStore(
      d,
      _,
      R
    );
  }, J.useTransition = function() {
    return V.H.useTransition();
  }, J.version = "19.2.9", J;
}
var Xr;
function jf() {
  return Xr || (Xr = 1, zf.exports = Bm()), zf.exports;
}
var Rl = jf();
const Rf = /* @__PURE__ */ jm(Rl);
var Tf = { exports: {} }, Eu = {}, Af = { exports: {} }, Ef = {};
var Zr;
function qm() {
  return Zr || (Zr = 1, (function(f) {
    function y(m, M) {
      var G = m.length;
      m.push(M);
      l: for (; 0 < G; ) {
        var al = G - 1 >>> 1, nl = m[al];
        if (0 < O(nl, M))
          m[al] = M, m[G] = nl, G = al;
        else break l;
      }
    }
    function p(m) {
      return m.length === 0 ? null : m[0];
    }
    function s(m) {
      if (m.length === 0) return null;
      var M = m[0], G = m.pop();
      if (G !== M) {
        m[0] = G;
        l: for (var al = 0, nl = m.length, d = nl >>> 1; al < d; ) {
          var _ = 2 * (al + 1) - 1, R = m[_], B = _ + 1, K = m[B];
          if (0 > O(R, G))
            B < nl && 0 > O(K, R) ? (m[al] = K, m[B] = G, al = B) : (m[al] = R, m[_] = G, al = _);
          else if (B < nl && 0 > O(K, G))
            m[al] = K, m[B] = G, al = B;
          else break l;
        }
      }
      return M;
    }
    function O(m, M) {
      var G = m.sortIndex - M.sortIndex;
      return G !== 0 ? G : m.id - M.id;
    }
    if (f.unstable_now = void 0, typeof performance == "object" && typeof performance.now == "function") {
      var H = performance;
      f.unstable_now = function() {
        return H.now();
      };
    } else {
      var D = Date, Q = D.now();
      f.unstable_now = function() {
        return D.now() - Q;
      };
    }
    var x = [], z = [], Y = 1, N = null, X = 3, zl = !1, fl = !1, rl = !1, w = !1, hl = typeof setTimeout == "function" ? setTimeout : null, Bl = typeof clearTimeout == "function" ? clearTimeout : null, sl = typeof setImmediate < "u" ? setImmediate : null;
    function k(m) {
      for (var M = p(z); M !== null; ) {
        if (M.callback === null) s(z);
        else if (M.startTime <= m)
          s(z), M.sortIndex = M.expirationTime, y(x, M);
        else break;
        M = p(z);
      }
    }
    function vl(m) {
      if (rl = !1, k(m), !fl)
        if (p(x) !== null)
          fl = !0, F || (F = !0, Jl());
        else {
          var M = p(z);
          M !== null && Yl(vl, M.startTime - m);
        }
    }
    var F = !1, V = -1, j = 5, El = -1;
    function _t() {
      return w ? !0 : !(f.unstable_now() - El < j);
    }
    function $l() {
      if (w = !1, F) {
        var m = f.unstable_now();
        El = m;
        var M = !0;
        try {
          l: {
            fl = !1, rl && (rl = !1, Bl(V), V = -1), zl = !0;
            var G = X;
            try {
              t: {
                for (k(m), N = p(x); N !== null && !(N.expirationTime > m && _t()); ) {
                  var al = N.callback;
                  if (typeof al == "function") {
                    N.callback = null, X = N.priorityLevel;
                    var nl = al(
                      N.expirationTime <= m
                    );
                    if (m = f.unstable_now(), typeof nl == "function") {
                      N.callback = nl, k(m), M = !0;
                      break t;
                    }
                    N === p(x) && s(x), k(m);
                  } else s(x);
                  N = p(x);
                }
                if (N !== null) M = !0;
                else {
                  var d = p(z);
                  d !== null && Yl(
                    vl,
                    d.startTime - m
                  ), M = !1;
                }
              }
              break l;
            } finally {
              N = null, X = G, zl = !1;
            }
            M = void 0;
          }
        } finally {
          M ? Jl() : F = !1;
        }
      }
    }
    var Jl;
    if (typeof sl == "function")
      Jl = function() {
        sl($l);
      };
    else if (typeof MessageChannel < "u") {
      var Rt = new MessageChannel(), Ot = Rt.port2;
      Rt.port1.onmessage = $l, Jl = function() {
        Ot.postMessage(null);
      };
    } else
      Jl = function() {
        hl($l, 0);
      };
    function Yl(m, M) {
      V = hl(function() {
        m(f.unstable_now());
      }, M);
    }
    f.unstable_IdlePriority = 5, f.unstable_ImmediatePriority = 1, f.unstable_LowPriority = 4, f.unstable_NormalPriority = 3, f.unstable_Profiling = null, f.unstable_UserBlockingPriority = 2, f.unstable_cancelCallback = function(m) {
      m.callback = null;
    }, f.unstable_forceFrameRate = function(m) {
      0 > m || 125 < m ? console.error(
        "forceFrameRate takes a positive int between 0 and 125, forcing frame rates higher than 125 fps is not supported"
      ) : j = 0 < m ? Math.floor(1e3 / m) : 5;
    }, f.unstable_getCurrentPriorityLevel = function() {
      return X;
    }, f.unstable_next = function(m) {
      switch (X) {
        case 1:
        case 2:
        case 3:
          var M = 3;
          break;
        default:
          M = X;
      }
      var G = X;
      X = M;
      try {
        return m();
      } finally {
        X = G;
      }
    }, f.unstable_requestPaint = function() {
      w = !0;
    }, f.unstable_runWithPriority = function(m, M) {
      switch (m) {
        case 1:
        case 2:
        case 3:
        case 4:
        case 5:
          break;
        default:
          m = 3;
      }
      var G = X;
      X = m;
      try {
        return M();
      } finally {
        X = G;
      }
    }, f.unstable_scheduleCallback = function(m, M, G) {
      var al = f.unstable_now();
      switch (typeof G == "object" && G !== null ? (G = G.delay, G = typeof G == "number" && 0 < G ? al + G : al) : G = al, m) {
        case 1:
          var nl = -1;
          break;
        case 2:
          nl = 250;
          break;
        case 5:
          nl = 1073741823;
          break;
        case 4:
          nl = 1e4;
          break;
        default:
          nl = 5e3;
      }
      return nl = G + nl, m = {
        id: Y++,
        callback: M,
        priorityLevel: m,
        startTime: G,
        expirationTime: nl,
        sortIndex: -1
      }, G > al ? (m.sortIndex = G, y(z, m), p(x) === null && m === p(z) && (rl ? (Bl(V), V = -1) : rl = !0, Yl(vl, G - al))) : (m.sortIndex = nl, y(x, m), fl || zl || (fl = !0, F || (F = !0, Jl()))), m;
    }, f.unstable_shouldYield = _t, f.unstable_wrapCallback = function(m) {
      var M = X;
      return function() {
        var G = X;
        X = M;
        try {
          return m.apply(this, arguments);
        } finally {
          X = G;
        }
      };
    };
  })(Ef)), Ef;
}
var Lr;
function Ym() {
  return Lr || (Lr = 1, Af.exports = qm()), Af.exports;
}
var _f = { exports: {} }, wl = {};
var Vr;
function Qm() {
  if (Vr) return wl;
  Vr = 1;
  var f = jf();
  function y(x) {
    var z = "https://react.dev/errors/" + x;
    if (1 < arguments.length) {
      z += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var Y = 2; Y < arguments.length; Y++)
        z += "&args[]=" + encodeURIComponent(arguments[Y]);
    }
    return "Minified React error #" + x + "; visit " + z + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function p() {
  }
  var s = {
    d: {
      f: p,
      r: function() {
        throw Error(y(522));
      },
      D: p,
      C: p,
      L: p,
      m: p,
      X: p,
      S: p,
      M: p
    },
    p: 0,
    findDOMNode: null
  }, O = /* @__PURE__ */ Symbol.for("react.portal");
  function H(x, z, Y) {
    var N = 3 < arguments.length && arguments[3] !== void 0 ? arguments[3] : null;
    return {
      $$typeof: O,
      key: N == null ? null : "" + N,
      children: x,
      containerInfo: z,
      implementation: Y
    };
  }
  var D = f.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE;
  function Q(x, z) {
    if (x === "font") return "";
    if (typeof z == "string")
      return z === "use-credentials" ? z : "";
  }
  return wl.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = s, wl.createPortal = function(x, z) {
    var Y = 2 < arguments.length && arguments[2] !== void 0 ? arguments[2] : null;
    if (!z || z.nodeType !== 1 && z.nodeType !== 9 && z.nodeType !== 11)
      throw Error(y(299));
    return H(x, z, null, Y);
  }, wl.flushSync = function(x) {
    var z = D.T, Y = s.p;
    try {
      if (D.T = null, s.p = 2, x) return x();
    } finally {
      D.T = z, s.p = Y, s.d.f();
    }
  }, wl.preconnect = function(x, z) {
    typeof x == "string" && (z ? (z = z.crossOrigin, z = typeof z == "string" ? z === "use-credentials" ? z : "" : void 0) : z = null, s.d.C(x, z));
  }, wl.prefetchDNS = function(x) {
    typeof x == "string" && s.d.D(x);
  }, wl.preinit = function(x, z) {
    if (typeof x == "string" && z && typeof z.as == "string") {
      var Y = z.as, N = Q(Y, z.crossOrigin), X = typeof z.integrity == "string" ? z.integrity : void 0, zl = typeof z.fetchPriority == "string" ? z.fetchPriority : void 0;
      Y === "style" ? s.d.S(
        x,
        typeof z.precedence == "string" ? z.precedence : void 0,
        {
          crossOrigin: N,
          integrity: X,
          fetchPriority: zl
        }
      ) : Y === "script" && s.d.X(x, {
        crossOrigin: N,
        integrity: X,
        fetchPriority: zl,
        nonce: typeof z.nonce == "string" ? z.nonce : void 0
      });
    }
  }, wl.preinitModule = function(x, z) {
    if (typeof x == "string")
      if (typeof z == "object" && z !== null) {
        if (z.as == null || z.as === "script") {
          var Y = Q(
            z.as,
            z.crossOrigin
          );
          s.d.M(x, {
            crossOrigin: Y,
            integrity: typeof z.integrity == "string" ? z.integrity : void 0,
            nonce: typeof z.nonce == "string" ? z.nonce : void 0
          });
        }
      } else z == null && s.d.M(x);
  }, wl.preload = function(x, z) {
    if (typeof x == "string" && typeof z == "object" && z !== null && typeof z.as == "string") {
      var Y = z.as, N = Q(Y, z.crossOrigin);
      s.d.L(x, Y, {
        crossOrigin: N,
        integrity: typeof z.integrity == "string" ? z.integrity : void 0,
        nonce: typeof z.nonce == "string" ? z.nonce : void 0,
        type: typeof z.type == "string" ? z.type : void 0,
        fetchPriority: typeof z.fetchPriority == "string" ? z.fetchPriority : void 0,
        referrerPolicy: typeof z.referrerPolicy == "string" ? z.referrerPolicy : void 0,
        imageSrcSet: typeof z.imageSrcSet == "string" ? z.imageSrcSet : void 0,
        imageSizes: typeof z.imageSizes == "string" ? z.imageSizes : void 0,
        media: typeof z.media == "string" ? z.media : void 0
      });
    }
  }, wl.preloadModule = function(x, z) {
    if (typeof x == "string")
      if (z) {
        var Y = Q(z.as, z.crossOrigin);
        s.d.m(x, {
          as: typeof z.as == "string" && z.as !== "script" ? z.as : void 0,
          crossOrigin: Y,
          integrity: typeof z.integrity == "string" ? z.integrity : void 0
        });
      } else s.d.m(x);
  }, wl.requestFormReset = function(x) {
    s.d.r(x);
  }, wl.unstable_batchedUpdates = function(x, z) {
    return x(z);
  }, wl.useFormState = function(x, z, Y) {
    return D.H.useFormState(x, z, Y);
  }, wl.useFormStatus = function() {
    return D.H.useHostTransitionStatus();
  }, wl.version = "19.2.9", wl;
}
var Kr;
function Gm() {
  if (Kr) return _f.exports;
  Kr = 1;
  function f() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(f);
      } catch (y) {
        console.error(y);
      }
  }
  return f(), _f.exports = Qm(), _f.exports;
}
var Jr;
function Xm() {
  if (Jr) return Eu;
  Jr = 1;
  var f = Ym(), y = jf(), p = Gm();
  function s(l) {
    var t = "https://react.dev/errors/" + l;
    if (1 < arguments.length) {
      t += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var e = 2; e < arguments.length; e++)
        t += "&args[]=" + encodeURIComponent(arguments[e]);
    }
    return "Minified React error #" + l + "; visit " + t + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function O(l) {
    return !(!l || l.nodeType !== 1 && l.nodeType !== 9 && l.nodeType !== 11);
  }
  function H(l) {
    var t = l, e = l;
    if (l.alternate) for (; t.return; ) t = t.return;
    else {
      l = t;
      do
        t = l, (t.flags & 4098) !== 0 && (e = t.return), l = t.return;
      while (l);
    }
    return t.tag === 3 ? e : null;
  }
  function D(l) {
    if (l.tag === 13) {
      var t = l.memoizedState;
      if (t === null && (l = l.alternate, l !== null && (t = l.memoizedState)), t !== null) return t.dehydrated;
    }
    return null;
  }
  function Q(l) {
    if (l.tag === 31) {
      var t = l.memoizedState;
      if (t === null && (l = l.alternate, l !== null && (t = l.memoizedState)), t !== null) return t.dehydrated;
    }
    return null;
  }
  function x(l) {
    if (H(l) !== l)
      throw Error(s(188));
  }
  function z(l) {
    var t = l.alternate;
    if (!t) {
      if (t = H(l), t === null) throw Error(s(188));
      return t !== l ? null : l;
    }
    for (var e = l, a = t; ; ) {
      var u = e.return;
      if (u === null) break;
      var n = u.alternate;
      if (n === null) {
        if (a = u.return, a !== null) {
          e = a;
          continue;
        }
        break;
      }
      if (u.child === n.child) {
        for (n = u.child; n; ) {
          if (n === e) return x(u), l;
          if (n === a) return x(u), t;
          n = n.sibling;
        }
        throw Error(s(188));
      }
      if (e.return !== a.return) e = u, a = n;
      else {
        for (var i = !1, c = u.child; c; ) {
          if (c === e) {
            i = !0, e = u, a = n;
            break;
          }
          if (c === a) {
            i = !0, a = u, e = n;
            break;
          }
          c = c.sibling;
        }
        if (!i) {
          for (c = n.child; c; ) {
            if (c === e) {
              i = !0, e = n, a = u;
              break;
            }
            if (c === a) {
              i = !0, a = n, e = u;
              break;
            }
            c = c.sibling;
          }
          if (!i) throw Error(s(189));
        }
      }
      if (e.alternate !== a) throw Error(s(190));
    }
    if (e.tag !== 3) throw Error(s(188));
    return e.stateNode.current === e ? l : t;
  }
  function Y(l) {
    var t = l.tag;
    if (t === 5 || t === 26 || t === 27 || t === 6) return l;
    for (l = l.child; l !== null; ) {
      if (t = Y(l), t !== null) return t;
      l = l.sibling;
    }
    return null;
  }
  var N = Object.assign, X = /* @__PURE__ */ Symbol.for("react.element"), zl = /* @__PURE__ */ Symbol.for("react.transitional.element"), fl = /* @__PURE__ */ Symbol.for("react.portal"), rl = /* @__PURE__ */ Symbol.for("react.fragment"), w = /* @__PURE__ */ Symbol.for("react.strict_mode"), hl = /* @__PURE__ */ Symbol.for("react.profiler"), Bl = /* @__PURE__ */ Symbol.for("react.consumer"), sl = /* @__PURE__ */ Symbol.for("react.context"), k = /* @__PURE__ */ Symbol.for("react.forward_ref"), vl = /* @__PURE__ */ Symbol.for("react.suspense"), F = /* @__PURE__ */ Symbol.for("react.suspense_list"), V = /* @__PURE__ */ Symbol.for("react.memo"), j = /* @__PURE__ */ Symbol.for("react.lazy"), El = /* @__PURE__ */ Symbol.for("react.activity"), _t = /* @__PURE__ */ Symbol.for("react.memo_cache_sentinel"), $l = Symbol.iterator;
  function Jl(l) {
    return l === null || typeof l != "object" ? null : (l = $l && l[$l] || l["@@iterator"], typeof l == "function" ? l : null);
  }
  var Rt = /* @__PURE__ */ Symbol.for("react.client.reference");
  function Ot(l) {
    if (l == null) return null;
    if (typeof l == "function")
      return l.$$typeof === Rt ? null : l.displayName || l.name || null;
    if (typeof l == "string") return l;
    switch (l) {
      case rl:
        return "Fragment";
      case hl:
        return "Profiler";
      case w:
        return "StrictMode";
      case vl:
        return "Suspense";
      case F:
        return "SuspenseList";
      case El:
        return "Activity";
    }
    if (typeof l == "object")
      switch (l.$$typeof) {
        case fl:
          return "Portal";
        case sl:
          return l.displayName || "Context";
        case Bl:
          return (l._context.displayName || "Context") + ".Consumer";
        case k:
          var t = l.render;
          return l = l.displayName, l || (l = t.displayName || t.name || "", l = l !== "" ? "ForwardRef(" + l + ")" : "ForwardRef"), l;
        case V:
          return t = l.displayName || null, t !== null ? t : Ot(l.type) || "Memo";
        case j:
          t = l._payload, l = l._init;
          try {
            return Ot(l(t));
          } catch {
          }
      }
    return null;
  }
  var Yl = Array.isArray, m = y.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, M = p.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, G = {
    pending: !1,
    data: null,
    method: null,
    action: null
  }, al = [], nl = -1;
  function d(l) {
    return { current: l };
  }
  function _(l) {
    0 > nl || (l.current = al[nl], al[nl] = null, nl--);
  }
  function R(l, t) {
    nl++, al[nl] = l.current, l.current = t;
  }
  var B = d(null), K = d(null), I = d(null), dl = d(null);
  function Wl(l, t) {
    switch (R(I, t), R(K, l), R(B, null), t.nodeType) {
      case 9:
      case 11:
        l = (l = t.documentElement) && (l = l.namespaceURI) ? cr(l) : 0;
        break;
      default:
        if (l = t.tagName, t = t.namespaceURI)
          t = cr(t), l = fr(t, l);
        else
          switch (l) {
            case "svg":
              l = 1;
              break;
            case "math":
              l = 2;
              break;
            default:
              l = 0;
          }
    }
    _(B), R(B, l);
  }
  function Dl() {
    _(B), _(K), _(I);
  }
  function Ua(l) {
    l.memoizedState !== null && R(dl, l);
    var t = B.current, e = fr(t, l.type);
    t !== e && (R(K, l), R(B, e));
  }
  function Ou(l) {
    K.current === l && (_(B), _(K)), dl.current === l && (_(dl), bu._currentValue = G);
  }
  var ti, Bf;
  function Oe(l) {
    if (ti === void 0)
      try {
        throw Error();
      } catch (e) {
        var t = e.stack.trim().match(/\n( *(at )?)/);
        ti = t && t[1] || "", Bf = -1 < e.stack.indexOf(`
    at`) ? " (<anonymous>)" : -1 < e.stack.indexOf("@") ? "@unknown:0:0" : "";
      }
    return `
` + ti + l + Bf;
  }
  var ei = !1;
  function ai(l, t) {
    if (!l || ei) return "";
    ei = !0;
    var e = Error.prepareStackTrace;
    Error.prepareStackTrace = void 0;
    try {
      var a = {
        DetermineComponentFrameRoot: function() {
          try {
            if (t) {
              var E = function() {
                throw Error();
              };
              if (Object.defineProperty(E.prototype, "props", {
                set: function() {
                  throw Error();
                }
              }), typeof Reflect == "object" && Reflect.construct) {
                try {
                  Reflect.construct(E, []);
                } catch (b) {
                  var S = b;
                }
                Reflect.construct(l, [], E);
              } else {
                try {
                  E.call();
                } catch (b) {
                  S = b;
                }
                l.call(E.prototype);
              }
            } else {
              try {
                throw Error();
              } catch (b) {
                S = b;
              }
              (E = l()) && typeof E.catch == "function" && E.catch(function() {
              });
            }
          } catch (b) {
            if (b && S && typeof b.stack == "string")
              return [b.stack, S.stack];
          }
          return [null, null];
        }
      };
      a.DetermineComponentFrameRoot.displayName = "DetermineComponentFrameRoot";
      var u = Object.getOwnPropertyDescriptor(
        a.DetermineComponentFrameRoot,
        "name"
      );
      u && u.configurable && Object.defineProperty(
        a.DetermineComponentFrameRoot,
        "name",
        { value: "DetermineComponentFrameRoot" }
      );
      var n = a.DetermineComponentFrameRoot(), i = n[0], c = n[1];
      if (i && c) {
        var o = i.split(`
`), g = c.split(`
`);
        for (u = a = 0; a < o.length && !o[a].includes("DetermineComponentFrameRoot"); )
          a++;
        for (; u < g.length && !g[u].includes(
          "DetermineComponentFrameRoot"
        ); )
          u++;
        if (a === o.length || u === g.length)
          for (a = o.length - 1, u = g.length - 1; 1 <= a && 0 <= u && o[a] !== g[u]; )
            u--;
        for (; 1 <= a && 0 <= u; a--, u--)
          if (o[a] !== g[u]) {
            if (a !== 1 || u !== 1)
              do
                if (a--, u--, 0 > u || o[a] !== g[u]) {
                  var T = `
` + o[a].replace(" at new ", " at ");
                  return l.displayName && T.includes("<anonymous>") && (T = T.replace("<anonymous>", l.displayName)), T;
                }
              while (1 <= a && 0 <= u);
            break;
          }
      }
    } finally {
      ei = !1, Error.prepareStackTrace = e;
    }
    return (e = l ? l.displayName || l.name : "") ? Oe(e) : "";
  }
  function oy(l, t) {
    switch (l.tag) {
      case 26:
      case 27:
      case 5:
        return Oe(l.type);
      case 16:
        return Oe("Lazy");
      case 13:
        return l.child !== t && t !== null ? Oe("Suspense Fallback") : Oe("Suspense");
      case 19:
        return Oe("SuspenseList");
      case 0:
      case 15:
        return ai(l.type, !1);
      case 11:
        return ai(l.type.render, !1);
      case 1:
        return ai(l.type, !0);
      case 31:
        return Oe("Activity");
      default:
        return "";
    }
  }
  function qf(l) {
    try {
      var t = "", e = null;
      do
        t += oy(l, e), e = l, l = l.return;
      while (l);
      return t;
    } catch (a) {
      return `
Error generating stack: ` + a.message + `
` + a.stack;
    }
  }
  var ui = Object.prototype.hasOwnProperty, ni = f.unstable_scheduleCallback, ii = f.unstable_cancelCallback, dy = f.unstable_shouldYield, ry = f.unstable_requestPaint, ut = f.unstable_now, yy = f.unstable_getCurrentPriorityLevel, Yf = f.unstable_ImmediatePriority, Qf = f.unstable_UserBlockingPriority, Mu = f.unstable_NormalPriority, my = f.unstable_LowPriority, Gf = f.unstable_IdlePriority, hy = f.log, vy = f.unstable_setDisableYieldValue, Ra = null, nt = null;
  function te(l) {
    if (typeof hy == "function" && vy(l), nt && typeof nt.setStrictMode == "function")
      try {
        nt.setStrictMode(Ra, l);
      } catch {
      }
  }
  var it = Math.clz32 ? Math.clz32 : by, gy = Math.log, Sy = Math.LN2;
  function by(l) {
    return l >>>= 0, l === 0 ? 32 : 31 - (gy(l) / Sy | 0) | 0;
  }
  var Du = 256, xu = 262144, Uu = 4194304;
  function Me(l) {
    var t = l & 42;
    if (t !== 0) return t;
    switch (l & -l) {
      case 1:
        return 1;
      case 2:
        return 2;
      case 4:
        return 4;
      case 8:
        return 8;
      case 16:
        return 16;
      case 32:
        return 32;
      case 64:
        return 64;
      case 128:
        return 128;
      case 256:
      case 512:
      case 1024:
      case 2048:
      case 4096:
      case 8192:
      case 16384:
      case 32768:
      case 65536:
      case 131072:
        return l & 261888;
      case 262144:
      case 524288:
      case 1048576:
      case 2097152:
        return l & 3932160;
      case 4194304:
      case 8388608:
      case 16777216:
      case 33554432:
        return l & 62914560;
      case 67108864:
        return 67108864;
      case 134217728:
        return 134217728;
      case 268435456:
        return 268435456;
      case 536870912:
        return 536870912;
      case 1073741824:
        return 0;
      default:
        return l;
    }
  }
  function Ru(l, t, e) {
    var a = l.pendingLanes;
    if (a === 0) return 0;
    var u = 0, n = l.suspendedLanes, i = l.pingedLanes;
    l = l.warmLanes;
    var c = a & 134217727;
    return c !== 0 ? (a = c & ~n, a !== 0 ? u = Me(a) : (i &= c, i !== 0 ? u = Me(i) : e || (e = c & ~l, e !== 0 && (u = Me(e))))) : (c = a & ~n, c !== 0 ? u = Me(c) : i !== 0 ? u = Me(i) : e || (e = a & ~l, e !== 0 && (u = Me(e)))), u === 0 ? 0 : t !== 0 && t !== u && (t & n) === 0 && (n = u & -u, e = t & -t, n >= e || n === 32 && (e & 4194048) !== 0) ? t : u;
  }
  function Na(l, t) {
    return (l.pendingLanes & ~(l.suspendedLanes & ~l.pingedLanes) & t) === 0;
  }
  function py(l, t) {
    switch (l) {
      case 1:
      case 2:
      case 4:
      case 8:
      case 64:
        return t + 250;
      case 16:
      case 32:
      case 128:
      case 256:
      case 512:
      case 1024:
      case 2048:
      case 4096:
      case 8192:
      case 16384:
      case 32768:
      case 65536:
      case 131072:
      case 262144:
      case 524288:
      case 1048576:
      case 2097152:
        return t + 5e3;
      case 4194304:
      case 8388608:
      case 16777216:
      case 33554432:
        return -1;
      case 67108864:
      case 134217728:
      case 268435456:
      case 536870912:
      case 1073741824:
        return -1;
      default:
        return -1;
    }
  }
  function Xf() {
    var l = Uu;
    return Uu <<= 1, (Uu & 62914560) === 0 && (Uu = 4194304), l;
  }
  function ci(l) {
    for (var t = [], e = 0; 31 > e; e++) t.push(l);
    return t;
  }
  function ja(l, t) {
    l.pendingLanes |= t, t !== 268435456 && (l.suspendedLanes = 0, l.pingedLanes = 0, l.warmLanes = 0);
  }
  function zy(l, t, e, a, u, n) {
    var i = l.pendingLanes;
    l.pendingLanes = e, l.suspendedLanes = 0, l.pingedLanes = 0, l.warmLanes = 0, l.expiredLanes &= e, l.entangledLanes &= e, l.errorRecoveryDisabledLanes &= e, l.shellSuspendCounter = 0;
    var c = l.entanglements, o = l.expirationTimes, g = l.hiddenUpdates;
    for (e = i & ~e; 0 < e; ) {
      var T = 31 - it(e), E = 1 << T;
      c[T] = 0, o[T] = -1;
      var S = g[T];
      if (S !== null)
        for (g[T] = null, T = 0; T < S.length; T++) {
          var b = S[T];
          b !== null && (b.lane &= -536870913);
        }
      e &= ~E;
    }
    a !== 0 && Zf(l, a, 0), n !== 0 && u === 0 && l.tag !== 0 && (l.suspendedLanes |= n & ~(i & ~t));
  }
  function Zf(l, t, e) {
    l.pendingLanes |= t, l.suspendedLanes &= ~t;
    var a = 31 - it(t);
    l.entangledLanes |= t, l.entanglements[a] = l.entanglements[a] | 1073741824 | e & 261930;
  }
  function Lf(l, t) {
    var e = l.entangledLanes |= t;
    for (l = l.entanglements; e; ) {
      var a = 31 - it(e), u = 1 << a;
      u & t | l[a] & t && (l[a] |= t), e &= ~u;
    }
  }
  function Vf(l, t) {
    var e = t & -t;
    return e = (e & 42) !== 0 ? 1 : fi(e), (e & (l.suspendedLanes | t)) !== 0 ? 0 : e;
  }
  function fi(l) {
    switch (l) {
      case 2:
        l = 1;
        break;
      case 8:
        l = 4;
        break;
      case 32:
        l = 16;
        break;
      case 256:
      case 512:
      case 1024:
      case 2048:
      case 4096:
      case 8192:
      case 16384:
      case 32768:
      case 65536:
      case 131072:
      case 262144:
      case 524288:
      case 1048576:
      case 2097152:
      case 4194304:
      case 8388608:
      case 16777216:
      case 33554432:
        l = 128;
        break;
      case 268435456:
        l = 134217728;
        break;
      default:
        l = 0;
    }
    return l;
  }
  function si(l) {
    return l &= -l, 2 < l ? 8 < l ? (l & 134217727) !== 0 ? 32 : 268435456 : 8 : 2;
  }
  function Kf() {
    var l = M.p;
    return l !== 0 ? l : (l = window.event, l === void 0 ? 32 : Rr(l.type));
  }
  function Jf(l, t) {
    var e = M.p;
    try {
      return M.p = l, t();
    } finally {
      M.p = e;
    }
  }
  var ee = Math.random().toString(36).slice(2), Xl = "__reactFiber$" + ee, Fl = "__reactProps$" + ee, Ke = "__reactContainer$" + ee, oi = "__reactEvents$" + ee, Ty = "__reactListeners$" + ee, Ay = "__reactHandles$" + ee, wf = "__reactResources$" + ee, Ha = "__reactMarker$" + ee;
  function di(l) {
    delete l[Xl], delete l[Fl], delete l[oi], delete l[Ty], delete l[Ay];
  }
  function Je(l) {
    var t = l[Xl];
    if (t) return t;
    for (var e = l.parentNode; e; ) {
      if (t = e[Ke] || e[Xl]) {
        if (e = t.alternate, t.child !== null || e !== null && e.child !== null)
          for (l = hr(l); l !== null; ) {
            if (e = l[Xl]) return e;
            l = hr(l);
          }
        return t;
      }
      l = e, e = l.parentNode;
    }
    return null;
  }
  function we(l) {
    if (l = l[Xl] || l[Ke]) {
      var t = l.tag;
      if (t === 5 || t === 6 || t === 13 || t === 31 || t === 26 || t === 27 || t === 3)
        return l;
    }
    return null;
  }
  function Ca(l) {
    var t = l.tag;
    if (t === 5 || t === 26 || t === 27 || t === 6) return l.stateNode;
    throw Error(s(33));
  }
  function $e(l) {
    var t = l[wf];
    return t || (t = l[wf] = { hoistableStyles: /* @__PURE__ */ new Map(), hoistableScripts: /* @__PURE__ */ new Map() }), t;
  }
  function Ql(l) {
    l[Ha] = !0;
  }
  var $f = /* @__PURE__ */ new Set(), Wf = {};
  function De(l, t) {
    We(l, t), We(l + "Capture", t);
  }
  function We(l, t) {
    for (Wf[l] = t, l = 0; l < t.length; l++)
      $f.add(t[l]);
  }
  var Ey = RegExp(
    "^[:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD][:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD\\-.0-9\\u00B7\\u0300-\\u036F\\u203F-\\u2040]*$"
  ), kf = {}, Ff = {};
  function _y(l) {
    return ui.call(Ff, l) ? !0 : ui.call(kf, l) ? !1 : Ey.test(l) ? Ff[l] = !0 : (kf[l] = !0, !1);
  }
  function Nu(l, t, e) {
    if (_y(t))
      if (e === null) l.removeAttribute(t);
      else {
        switch (typeof e) {
          case "undefined":
          case "function":
          case "symbol":
            l.removeAttribute(t);
            return;
          case "boolean":
            var a = t.toLowerCase().slice(0, 5);
            if (a !== "data-" && a !== "aria-") {
              l.removeAttribute(t);
              return;
            }
        }
        l.setAttribute(t, "" + e);
      }
  }
  function ju(l, t, e) {
    if (e === null) l.removeAttribute(t);
    else {
      switch (typeof e) {
        case "undefined":
        case "function":
        case "symbol":
        case "boolean":
          l.removeAttribute(t);
          return;
      }
      l.setAttribute(t, "" + e);
    }
  }
  function qt(l, t, e, a) {
    if (a === null) l.removeAttribute(e);
    else {
      switch (typeof a) {
        case "undefined":
        case "function":
        case "symbol":
        case "boolean":
          l.removeAttribute(e);
          return;
      }
      l.setAttributeNS(t, e, "" + a);
    }
  }
  function ht(l) {
    switch (typeof l) {
      case "bigint":
      case "boolean":
      case "number":
      case "string":
      case "undefined":
        return l;
      case "object":
        return l;
      default:
        return "";
    }
  }
  function If(l) {
    var t = l.type;
    return (l = l.nodeName) && l.toLowerCase() === "input" && (t === "checkbox" || t === "radio");
  }
  function Oy(l, t, e) {
    var a = Object.getOwnPropertyDescriptor(
      l.constructor.prototype,
      t
    );
    if (!l.hasOwnProperty(t) && typeof a < "u" && typeof a.get == "function" && typeof a.set == "function") {
      var u = a.get, n = a.set;
      return Object.defineProperty(l, t, {
        configurable: !0,
        get: function() {
          return u.call(this);
        },
        set: function(i) {
          e = "" + i, n.call(this, i);
        }
      }), Object.defineProperty(l, t, {
        enumerable: a.enumerable
      }), {
        getValue: function() {
          return e;
        },
        setValue: function(i) {
          e = "" + i;
        },
        stopTracking: function() {
          l._valueTracker = null, delete l[t];
        }
      };
    }
  }
  function ri(l) {
    if (!l._valueTracker) {
      var t = If(l) ? "checked" : "value";
      l._valueTracker = Oy(
        l,
        t,
        "" + l[t]
      );
    }
  }
  function Pf(l) {
    if (!l) return !1;
    var t = l._valueTracker;
    if (!t) return !0;
    var e = t.getValue(), a = "";
    return l && (a = If(l) ? l.checked ? "true" : "false" : l.value), l = a, l !== e ? (t.setValue(l), !0) : !1;
  }
  function Hu(l) {
    if (l = l || (typeof document < "u" ? document : void 0), typeof l > "u") return null;
    try {
      return l.activeElement || l.body;
    } catch {
      return l.body;
    }
  }
  var My = /[\n"\\]/g;
  function vt(l) {
    return l.replace(
      My,
      function(t) {
        return "\\" + t.charCodeAt(0).toString(16) + " ";
      }
    );
  }
  function yi(l, t, e, a, u, n, i, c) {
    l.name = "", i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" ? l.type = i : l.removeAttribute("type"), t != null ? i === "number" ? (t === 0 && l.value === "" || l.value != t) && (l.value = "" + ht(t)) : l.value !== "" + ht(t) && (l.value = "" + ht(t)) : i !== "submit" && i !== "reset" || l.removeAttribute("value"), t != null ? mi(l, i, ht(t)) : e != null ? mi(l, i, ht(e)) : a != null && l.removeAttribute("value"), u == null && n != null && (l.defaultChecked = !!n), u != null && (l.checked = u && typeof u != "function" && typeof u != "symbol"), c != null && typeof c != "function" && typeof c != "symbol" && typeof c != "boolean" ? l.name = "" + ht(c) : l.removeAttribute("name");
  }
  function ls(l, t, e, a, u, n, i, c) {
    if (n != null && typeof n != "function" && typeof n != "symbol" && typeof n != "boolean" && (l.type = n), t != null || e != null) {
      if (!(n !== "submit" && n !== "reset" || t != null)) {
        ri(l);
        return;
      }
      e = e != null ? "" + ht(e) : "", t = t != null ? "" + ht(t) : e, c || t === l.value || (l.value = t), l.defaultValue = t;
    }
    a = a ?? u, a = typeof a != "function" && typeof a != "symbol" && !!a, l.checked = c ? l.checked : !!a, l.defaultChecked = !!a, i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" && (l.name = i), ri(l);
  }
  function mi(l, t, e) {
    t === "number" && Hu(l.ownerDocument) === l || l.defaultValue === "" + e || (l.defaultValue = "" + e);
  }
  function ke(l, t, e, a) {
    if (l = l.options, t) {
      t = {};
      for (var u = 0; u < e.length; u++)
        t["$" + e[u]] = !0;
      for (e = 0; e < l.length; e++)
        u = t.hasOwnProperty("$" + l[e].value), l[e].selected !== u && (l[e].selected = u), u && a && (l[e].defaultSelected = !0);
    } else {
      for (e = "" + ht(e), t = null, u = 0; u < l.length; u++) {
        if (l[u].value === e) {
          l[u].selected = !0, a && (l[u].defaultSelected = !0);
          return;
        }
        t !== null || l[u].disabled || (t = l[u]);
      }
      t !== null && (t.selected = !0);
    }
  }
  function ts(l, t, e) {
    if (t != null && (t = "" + ht(t), t !== l.value && (l.value = t), e == null)) {
      l.defaultValue !== t && (l.defaultValue = t);
      return;
    }
    l.defaultValue = e != null ? "" + ht(e) : "";
  }
  function es(l, t, e, a) {
    if (t == null) {
      if (a != null) {
        if (e != null) throw Error(s(92));
        if (Yl(a)) {
          if (1 < a.length) throw Error(s(93));
          a = a[0];
        }
        e = a;
      }
      e == null && (e = ""), t = e;
    }
    e = ht(t), l.defaultValue = e, a = l.textContent, a === e && a !== "" && a !== null && (l.value = a), ri(l);
  }
  function Fe(l, t) {
    if (t) {
      var e = l.firstChild;
      if (e && e === l.lastChild && e.nodeType === 3) {
        e.nodeValue = t;
        return;
      }
    }
    l.textContent = t;
  }
  var Dy = new Set(
    "animationIterationCount aspectRatio borderImageOutset borderImageSlice borderImageWidth boxFlex boxFlexGroup boxOrdinalGroup columnCount columns flex flexGrow flexPositive flexShrink flexNegative flexOrder gridArea gridRow gridRowEnd gridRowSpan gridRowStart gridColumn gridColumnEnd gridColumnSpan gridColumnStart fontWeight lineClamp lineHeight opacity order orphans scale tabSize widows zIndex zoom fillOpacity floodOpacity stopOpacity strokeDasharray strokeDashoffset strokeMiterlimit strokeOpacity strokeWidth MozAnimationIterationCount MozBoxFlex MozBoxFlexGroup MozLineClamp msAnimationIterationCount msFlex msZoom msFlexGrow msFlexNegative msFlexOrder msFlexPositive msFlexShrink msGridColumn msGridColumnSpan msGridRow msGridRowSpan WebkitAnimationIterationCount WebkitBoxFlex WebKitBoxFlexGroup WebkitBoxOrdinalGroup WebkitColumnCount WebkitColumns WebkitFlex WebkitFlexGrow WebkitFlexPositive WebkitFlexShrink WebkitLineClamp".split(
      " "
    )
  );
  function as(l, t, e) {
    var a = t.indexOf("--") === 0;
    e == null || typeof e == "boolean" || e === "" ? a ? l.setProperty(t, "") : t === "float" ? l.cssFloat = "" : l[t] = "" : a ? l.setProperty(t, e) : typeof e != "number" || e === 0 || Dy.has(t) ? t === "float" ? l.cssFloat = e : l[t] = ("" + e).trim() : l[t] = e + "px";
  }
  function us(l, t, e) {
    if (t != null && typeof t != "object")
      throw Error(s(62));
    if (l = l.style, e != null) {
      for (var a in e)
        !e.hasOwnProperty(a) || t != null && t.hasOwnProperty(a) || (a.indexOf("--") === 0 ? l.setProperty(a, "") : a === "float" ? l.cssFloat = "" : l[a] = "");
      for (var u in t)
        a = t[u], t.hasOwnProperty(u) && e[u] !== a && as(l, u, a);
    } else
      for (var n in t)
        t.hasOwnProperty(n) && as(l, n, t[n]);
  }
  function hi(l) {
    if (l.indexOf("-") === -1) return !1;
    switch (l) {
      case "annotation-xml":
      case "color-profile":
      case "font-face":
      case "font-face-src":
      case "font-face-uri":
      case "font-face-format":
      case "font-face-name":
      case "missing-glyph":
        return !1;
      default:
        return !0;
    }
  }
  var xy = /* @__PURE__ */ new Map([
    ["acceptCharset", "accept-charset"],
    ["htmlFor", "for"],
    ["httpEquiv", "http-equiv"],
    ["crossOrigin", "crossorigin"],
    ["accentHeight", "accent-height"],
    ["alignmentBaseline", "alignment-baseline"],
    ["arabicForm", "arabic-form"],
    ["baselineShift", "baseline-shift"],
    ["capHeight", "cap-height"],
    ["clipPath", "clip-path"],
    ["clipRule", "clip-rule"],
    ["colorInterpolation", "color-interpolation"],
    ["colorInterpolationFilters", "color-interpolation-filters"],
    ["colorProfile", "color-profile"],
    ["colorRendering", "color-rendering"],
    ["dominantBaseline", "dominant-baseline"],
    ["enableBackground", "enable-background"],
    ["fillOpacity", "fill-opacity"],
    ["fillRule", "fill-rule"],
    ["floodColor", "flood-color"],
    ["floodOpacity", "flood-opacity"],
    ["fontFamily", "font-family"],
    ["fontSize", "font-size"],
    ["fontSizeAdjust", "font-size-adjust"],
    ["fontStretch", "font-stretch"],
    ["fontStyle", "font-style"],
    ["fontVariant", "font-variant"],
    ["fontWeight", "font-weight"],
    ["glyphName", "glyph-name"],
    ["glyphOrientationHorizontal", "glyph-orientation-horizontal"],
    ["glyphOrientationVertical", "glyph-orientation-vertical"],
    ["horizAdvX", "horiz-adv-x"],
    ["horizOriginX", "horiz-origin-x"],
    ["imageRendering", "image-rendering"],
    ["letterSpacing", "letter-spacing"],
    ["lightingColor", "lighting-color"],
    ["markerEnd", "marker-end"],
    ["markerMid", "marker-mid"],
    ["markerStart", "marker-start"],
    ["overlinePosition", "overline-position"],
    ["overlineThickness", "overline-thickness"],
    ["paintOrder", "paint-order"],
    ["panose-1", "panose-1"],
    ["pointerEvents", "pointer-events"],
    ["renderingIntent", "rendering-intent"],
    ["shapeRendering", "shape-rendering"],
    ["stopColor", "stop-color"],
    ["stopOpacity", "stop-opacity"],
    ["strikethroughPosition", "strikethrough-position"],
    ["strikethroughThickness", "strikethrough-thickness"],
    ["strokeDasharray", "stroke-dasharray"],
    ["strokeDashoffset", "stroke-dashoffset"],
    ["strokeLinecap", "stroke-linecap"],
    ["strokeLinejoin", "stroke-linejoin"],
    ["strokeMiterlimit", "stroke-miterlimit"],
    ["strokeOpacity", "stroke-opacity"],
    ["strokeWidth", "stroke-width"],
    ["textAnchor", "text-anchor"],
    ["textDecoration", "text-decoration"],
    ["textRendering", "text-rendering"],
    ["transformOrigin", "transform-origin"],
    ["underlinePosition", "underline-position"],
    ["underlineThickness", "underline-thickness"],
    ["unicodeBidi", "unicode-bidi"],
    ["unicodeRange", "unicode-range"],
    ["unitsPerEm", "units-per-em"],
    ["vAlphabetic", "v-alphabetic"],
    ["vHanging", "v-hanging"],
    ["vIdeographic", "v-ideographic"],
    ["vMathematical", "v-mathematical"],
    ["vectorEffect", "vector-effect"],
    ["vertAdvY", "vert-adv-y"],
    ["vertOriginX", "vert-origin-x"],
    ["vertOriginY", "vert-origin-y"],
    ["wordSpacing", "word-spacing"],
    ["writingMode", "writing-mode"],
    ["xmlnsXlink", "xmlns:xlink"],
    ["xHeight", "x-height"]
  ]), Uy = /^[\u0000-\u001F ]*j[\r\n\t]*a[\r\n\t]*v[\r\n\t]*a[\r\n\t]*s[\r\n\t]*c[\r\n\t]*r[\r\n\t]*i[\r\n\t]*p[\r\n\t]*t[\r\n\t]*:/i;
  function Cu(l) {
    return Uy.test("" + l) ? "javascript:throw new Error('React has blocked a javascript: URL as a security precaution.')" : l;
  }
  function Yt() {
  }
  var vi = null;
  function gi(l) {
    return l = l.target || l.srcElement || window, l.correspondingUseElement && (l = l.correspondingUseElement), l.nodeType === 3 ? l.parentNode : l;
  }
  var Ie = null, Pe = null;
  function ns(l) {
    var t = we(l);
    if (t && (l = t.stateNode)) {
      var e = l[Fl] || null;
      l: switch (l = t.stateNode, t.type) {
        case "input":
          if (yi(
            l,
            e.value,
            e.defaultValue,
            e.defaultValue,
            e.checked,
            e.defaultChecked,
            e.type,
            e.name
          ), t = e.name, e.type === "radio" && t != null) {
            for (e = l; e.parentNode; ) e = e.parentNode;
            for (e = e.querySelectorAll(
              'input[name="' + vt(
                "" + t
              ) + '"][type="radio"]'
            ), t = 0; t < e.length; t++) {
              var a = e[t];
              if (a !== l && a.form === l.form) {
                var u = a[Fl] || null;
                if (!u) throw Error(s(90));
                yi(
                  a,
                  u.value,
                  u.defaultValue,
                  u.defaultValue,
                  u.checked,
                  u.defaultChecked,
                  u.type,
                  u.name
                );
              }
            }
            for (t = 0; t < e.length; t++)
              a = e[t], a.form === l.form && Pf(a);
          }
          break l;
        case "textarea":
          ts(l, e.value, e.defaultValue);
          break l;
        case "select":
          t = e.value, t != null && ke(l, !!e.multiple, t, !1);
      }
    }
  }
  var Si = !1;
  function is(l, t, e) {
    if (Si) return l(t, e);
    Si = !0;
    try {
      var a = l(t);
      return a;
    } finally {
      if (Si = !1, (Ie !== null || Pe !== null) && (An(), Ie && (t = Ie, l = Pe, Pe = Ie = null, ns(t), l)))
        for (t = 0; t < l.length; t++) ns(l[t]);
    }
  }
  function Ba(l, t) {
    var e = l.stateNode;
    if (e === null) return null;
    var a = e[Fl] || null;
    if (a === null) return null;
    e = a[t];
    l: switch (t) {
      case "onClick":
      case "onClickCapture":
      case "onDoubleClick":
      case "onDoubleClickCapture":
      case "onMouseDown":
      case "onMouseDownCapture":
      case "onMouseMove":
      case "onMouseMoveCapture":
      case "onMouseUp":
      case "onMouseUpCapture":
      case "onMouseEnter":
        (a = !a.disabled) || (l = l.type, a = !(l === "button" || l === "input" || l === "select" || l === "textarea")), l = !a;
        break l;
      default:
        l = !1;
    }
    if (l) return null;
    if (e && typeof e != "function")
      throw Error(
        s(231, t, typeof e)
      );
    return e;
  }
  var Qt = !(typeof window > "u" || typeof window.document > "u" || typeof window.document.createElement > "u"), bi = !1;
  if (Qt)
    try {
      var qa = {};
      Object.defineProperty(qa, "passive", {
        get: function() {
          bi = !0;
        }
      }), window.addEventListener("test", qa, qa), window.removeEventListener("test", qa, qa);
    } catch {
      bi = !1;
    }
  var ae = null, pi = null, Bu = null;
  function cs() {
    if (Bu) return Bu;
    var l, t = pi, e = t.length, a, u = "value" in ae ? ae.value : ae.textContent, n = u.length;
    for (l = 0; l < e && t[l] === u[l]; l++) ;
    var i = e - l;
    for (a = 1; a <= i && t[e - a] === u[n - a]; a++) ;
    return Bu = u.slice(l, 1 < a ? 1 - a : void 0);
  }
  function qu(l) {
    var t = l.keyCode;
    return "charCode" in l ? (l = l.charCode, l === 0 && t === 13 && (l = 13)) : l = t, l === 10 && (l = 13), 32 <= l || l === 13 ? l : 0;
  }
  function Yu() {
    return !0;
  }
  function fs() {
    return !1;
  }
  function Il(l) {
    function t(e, a, u, n, i) {
      this._reactName = e, this._targetInst = u, this.type = a, this.nativeEvent = n, this.target = i, this.currentTarget = null;
      for (var c in l)
        l.hasOwnProperty(c) && (e = l[c], this[c] = e ? e(n) : n[c]);
      return this.isDefaultPrevented = (n.defaultPrevented != null ? n.defaultPrevented : n.returnValue === !1) ? Yu : fs, this.isPropagationStopped = fs, this;
    }
    return N(t.prototype, {
      preventDefault: function() {
        this.defaultPrevented = !0;
        var e = this.nativeEvent;
        e && (e.preventDefault ? e.preventDefault() : typeof e.returnValue != "unknown" && (e.returnValue = !1), this.isDefaultPrevented = Yu);
      },
      stopPropagation: function() {
        var e = this.nativeEvent;
        e && (e.stopPropagation ? e.stopPropagation() : typeof e.cancelBubble != "unknown" && (e.cancelBubble = !0), this.isPropagationStopped = Yu);
      },
      persist: function() {
      },
      isPersistent: Yu
    }), t;
  }
  var xe = {
    eventPhase: 0,
    bubbles: 0,
    cancelable: 0,
    timeStamp: function(l) {
      return l.timeStamp || Date.now();
    },
    defaultPrevented: 0,
    isTrusted: 0
  }, Qu = Il(xe), Ya = N({}, xe, { view: 0, detail: 0 }), Ry = Il(Ya), zi, Ti, Qa, Gu = N({}, Ya, {
    screenX: 0,
    screenY: 0,
    clientX: 0,
    clientY: 0,
    pageX: 0,
    pageY: 0,
    ctrlKey: 0,
    shiftKey: 0,
    altKey: 0,
    metaKey: 0,
    getModifierState: Ei,
    button: 0,
    buttons: 0,
    relatedTarget: function(l) {
      return l.relatedTarget === void 0 ? l.fromElement === l.srcElement ? l.toElement : l.fromElement : l.relatedTarget;
    },
    movementX: function(l) {
      return "movementX" in l ? l.movementX : (l !== Qa && (Qa && l.type === "mousemove" ? (zi = l.screenX - Qa.screenX, Ti = l.screenY - Qa.screenY) : Ti = zi = 0, Qa = l), zi);
    },
    movementY: function(l) {
      return "movementY" in l ? l.movementY : Ti;
    }
  }), ss = Il(Gu), Ny = N({}, Gu, { dataTransfer: 0 }), jy = Il(Ny), Hy = N({}, Ya, { relatedTarget: 0 }), Ai = Il(Hy), Cy = N({}, xe, {
    animationName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), By = Il(Cy), qy = N({}, xe, {
    clipboardData: function(l) {
      return "clipboardData" in l ? l.clipboardData : window.clipboardData;
    }
  }), Yy = Il(qy), Qy = N({}, xe, { data: 0 }), os = Il(Qy), Gy = {
    Esc: "Escape",
    Spacebar: " ",
    Left: "ArrowLeft",
    Up: "ArrowUp",
    Right: "ArrowRight",
    Down: "ArrowDown",
    Del: "Delete",
    Win: "OS",
    Menu: "ContextMenu",
    Apps: "ContextMenu",
    Scroll: "ScrollLock",
    MozPrintableKey: "Unidentified"
  }, Xy = {
    8: "Backspace",
    9: "Tab",
    12: "Clear",
    13: "Enter",
    16: "Shift",
    17: "Control",
    18: "Alt",
    19: "Pause",
    20: "CapsLock",
    27: "Escape",
    32: " ",
    33: "PageUp",
    34: "PageDown",
    35: "End",
    36: "Home",
    37: "ArrowLeft",
    38: "ArrowUp",
    39: "ArrowRight",
    40: "ArrowDown",
    45: "Insert",
    46: "Delete",
    112: "F1",
    113: "F2",
    114: "F3",
    115: "F4",
    116: "F5",
    117: "F6",
    118: "F7",
    119: "F8",
    120: "F9",
    121: "F10",
    122: "F11",
    123: "F12",
    144: "NumLock",
    145: "ScrollLock",
    224: "Meta"
  }, Zy = {
    Alt: "altKey",
    Control: "ctrlKey",
    Meta: "metaKey",
    Shift: "shiftKey"
  };
  function Ly(l) {
    var t = this.nativeEvent;
    return t.getModifierState ? t.getModifierState(l) : (l = Zy[l]) ? !!t[l] : !1;
  }
  function Ei() {
    return Ly;
  }
  var Vy = N({}, Ya, {
    key: function(l) {
      if (l.key) {
        var t = Gy[l.key] || l.key;
        if (t !== "Unidentified") return t;
      }
      return l.type === "keypress" ? (l = qu(l), l === 13 ? "Enter" : String.fromCharCode(l)) : l.type === "keydown" || l.type === "keyup" ? Xy[l.keyCode] || "Unidentified" : "";
    },
    code: 0,
    location: 0,
    ctrlKey: 0,
    shiftKey: 0,
    altKey: 0,
    metaKey: 0,
    repeat: 0,
    locale: 0,
    getModifierState: Ei,
    charCode: function(l) {
      return l.type === "keypress" ? qu(l) : 0;
    },
    keyCode: function(l) {
      return l.type === "keydown" || l.type === "keyup" ? l.keyCode : 0;
    },
    which: function(l) {
      return l.type === "keypress" ? qu(l) : l.type === "keydown" || l.type === "keyup" ? l.keyCode : 0;
    }
  }), Ky = Il(Vy), Jy = N({}, Gu, {
    pointerId: 0,
    width: 0,
    height: 0,
    pressure: 0,
    tangentialPressure: 0,
    tiltX: 0,
    tiltY: 0,
    twist: 0,
    pointerType: 0,
    isPrimary: 0
  }), ds = Il(Jy), wy = N({}, Ya, {
    touches: 0,
    targetTouches: 0,
    changedTouches: 0,
    altKey: 0,
    metaKey: 0,
    ctrlKey: 0,
    shiftKey: 0,
    getModifierState: Ei
  }), $y = Il(wy), Wy = N({}, xe, {
    propertyName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), ky = Il(Wy), Fy = N({}, Gu, {
    deltaX: function(l) {
      return "deltaX" in l ? l.deltaX : "wheelDeltaX" in l ? -l.wheelDeltaX : 0;
    },
    deltaY: function(l) {
      return "deltaY" in l ? l.deltaY : "wheelDeltaY" in l ? -l.wheelDeltaY : "wheelDelta" in l ? -l.wheelDelta : 0;
    },
    deltaZ: 0,
    deltaMode: 0
  }), Iy = Il(Fy), Py = N({}, xe, {
    newState: 0,
    oldState: 0
  }), l0 = Il(Py), t0 = [9, 13, 27, 32], _i = Qt && "CompositionEvent" in window, Ga = null;
  Qt && "documentMode" in document && (Ga = document.documentMode);
  var e0 = Qt && "TextEvent" in window && !Ga, rs = Qt && (!_i || Ga && 8 < Ga && 11 >= Ga), ys = " ", ms = !1;
  function hs(l, t) {
    switch (l) {
      case "keyup":
        return t0.indexOf(t.keyCode) !== -1;
      case "keydown":
        return t.keyCode !== 229;
      case "keypress":
      case "mousedown":
      case "focusout":
        return !0;
      default:
        return !1;
    }
  }
  function vs(l) {
    return l = l.detail, typeof l == "object" && "data" in l ? l.data : null;
  }
  var la = !1;
  function a0(l, t) {
    switch (l) {
      case "compositionend":
        return vs(t);
      case "keypress":
        return t.which !== 32 ? null : (ms = !0, ys);
      case "textInput":
        return l = t.data, l === ys && ms ? null : l;
      default:
        return null;
    }
  }
  function u0(l, t) {
    if (la)
      return l === "compositionend" || !_i && hs(l, t) ? (l = cs(), Bu = pi = ae = null, la = !1, l) : null;
    switch (l) {
      case "paste":
        return null;
      case "keypress":
        if (!(t.ctrlKey || t.altKey || t.metaKey) || t.ctrlKey && t.altKey) {
          if (t.char && 1 < t.char.length)
            return t.char;
          if (t.which) return String.fromCharCode(t.which);
        }
        return null;
      case "compositionend":
        return rs && t.locale !== "ko" ? null : t.data;
      default:
        return null;
    }
  }
  var n0 = {
    color: !0,
    date: !0,
    datetime: !0,
    "datetime-local": !0,
    email: !0,
    month: !0,
    number: !0,
    password: !0,
    range: !0,
    search: !0,
    tel: !0,
    text: !0,
    time: !0,
    url: !0,
    week: !0
  };
  function gs(l) {
    var t = l && l.nodeName && l.nodeName.toLowerCase();
    return t === "input" ? !!n0[l.type] : t === "textarea";
  }
  function Ss(l, t, e, a) {
    Ie ? Pe ? Pe.push(a) : Pe = [a] : Ie = a, t = Un(t, "onChange"), 0 < t.length && (e = new Qu(
      "onChange",
      "change",
      null,
      e,
      a
    ), l.push({ event: e, listeners: t }));
  }
  var Xa = null, Za = null;
  function i0(l) {
    tr(l, 0);
  }
  function Xu(l) {
    var t = Ca(l);
    if (Pf(t)) return l;
  }
  function bs(l, t) {
    if (l === "change") return t;
  }
  var ps = !1;
  if (Qt) {
    var Oi;
    if (Qt) {
      var Mi = "oninput" in document;
      if (!Mi) {
        var zs = document.createElement("div");
        zs.setAttribute("oninput", "return;"), Mi = typeof zs.oninput == "function";
      }
      Oi = Mi;
    } else Oi = !1;
    ps = Oi && (!document.documentMode || 9 < document.documentMode);
  }
  function Ts() {
    Xa && (Xa.detachEvent("onpropertychange", As), Za = Xa = null);
  }
  function As(l) {
    if (l.propertyName === "value" && Xu(Za)) {
      var t = [];
      Ss(
        t,
        Za,
        l,
        gi(l)
      ), is(i0, t);
    }
  }
  function c0(l, t, e) {
    l === "focusin" ? (Ts(), Xa = t, Za = e, Xa.attachEvent("onpropertychange", As)) : l === "focusout" && Ts();
  }
  function f0(l) {
    if (l === "selectionchange" || l === "keyup" || l === "keydown")
      return Xu(Za);
  }
  function s0(l, t) {
    if (l === "click") return Xu(t);
  }
  function o0(l, t) {
    if (l === "input" || l === "change")
      return Xu(t);
  }
  function d0(l, t) {
    return l === t && (l !== 0 || 1 / l === 1 / t) || l !== l && t !== t;
  }
  var ct = typeof Object.is == "function" ? Object.is : d0;
  function La(l, t) {
    if (ct(l, t)) return !0;
    if (typeof l != "object" || l === null || typeof t != "object" || t === null)
      return !1;
    var e = Object.keys(l), a = Object.keys(t);
    if (e.length !== a.length) return !1;
    for (a = 0; a < e.length; a++) {
      var u = e[a];
      if (!ui.call(t, u) || !ct(l[u], t[u]))
        return !1;
    }
    return !0;
  }
  function Es(l) {
    for (; l && l.firstChild; ) l = l.firstChild;
    return l;
  }
  function _s(l, t) {
    var e = Es(l);
    l = 0;
    for (var a; e; ) {
      if (e.nodeType === 3) {
        if (a = l + e.textContent.length, l <= t && a >= t)
          return { node: e, offset: t - l };
        l = a;
      }
      l: {
        for (; e; ) {
          if (e.nextSibling) {
            e = e.nextSibling;
            break l;
          }
          e = e.parentNode;
        }
        e = void 0;
      }
      e = Es(e);
    }
  }
  function Os(l, t) {
    return l && t ? l === t ? !0 : l && l.nodeType === 3 ? !1 : t && t.nodeType === 3 ? Os(l, t.parentNode) : "contains" in l ? l.contains(t) : l.compareDocumentPosition ? !!(l.compareDocumentPosition(t) & 16) : !1 : !1;
  }
  function Ms(l) {
    l = l != null && l.ownerDocument != null && l.ownerDocument.defaultView != null ? l.ownerDocument.defaultView : window;
    for (var t = Hu(l.document); t instanceof l.HTMLIFrameElement; ) {
      try {
        var e = typeof t.contentWindow.location.href == "string";
      } catch {
        e = !1;
      }
      if (e) l = t.contentWindow;
      else break;
      t = Hu(l.document);
    }
    return t;
  }
  function Di(l) {
    var t = l && l.nodeName && l.nodeName.toLowerCase();
    return t && (t === "input" && (l.type === "text" || l.type === "search" || l.type === "tel" || l.type === "url" || l.type === "password") || t === "textarea" || l.contentEditable === "true");
  }
  var r0 = Qt && "documentMode" in document && 11 >= document.documentMode, ta = null, xi = null, Va = null, Ui = !1;
  function Ds(l, t, e) {
    var a = e.window === e ? e.document : e.nodeType === 9 ? e : e.ownerDocument;
    Ui || ta == null || ta !== Hu(a) || (a = ta, "selectionStart" in a && Di(a) ? a = { start: a.selectionStart, end: a.selectionEnd } : (a = (a.ownerDocument && a.ownerDocument.defaultView || window).getSelection(), a = {
      anchorNode: a.anchorNode,
      anchorOffset: a.anchorOffset,
      focusNode: a.focusNode,
      focusOffset: a.focusOffset
    }), Va && La(Va, a) || (Va = a, a = Un(xi, "onSelect"), 0 < a.length && (t = new Qu(
      "onSelect",
      "select",
      null,
      t,
      e
    ), l.push({ event: t, listeners: a }), t.target = ta)));
  }
  function Ue(l, t) {
    var e = {};
    return e[l.toLowerCase()] = t.toLowerCase(), e["Webkit" + l] = "webkit" + t, e["Moz" + l] = "moz" + t, e;
  }
  var ea = {
    animationend: Ue("Animation", "AnimationEnd"),
    animationiteration: Ue("Animation", "AnimationIteration"),
    animationstart: Ue("Animation", "AnimationStart"),
    transitionrun: Ue("Transition", "TransitionRun"),
    transitionstart: Ue("Transition", "TransitionStart"),
    transitioncancel: Ue("Transition", "TransitionCancel"),
    transitionend: Ue("Transition", "TransitionEnd")
  }, Ri = {}, xs = {};
  Qt && (xs = document.createElement("div").style, "AnimationEvent" in window || (delete ea.animationend.animation, delete ea.animationiteration.animation, delete ea.animationstart.animation), "TransitionEvent" in window || delete ea.transitionend.transition);
  function Re(l) {
    if (Ri[l]) return Ri[l];
    if (!ea[l]) return l;
    var t = ea[l], e;
    for (e in t)
      if (t.hasOwnProperty(e) && e in xs)
        return Ri[l] = t[e];
    return l;
  }
  var Us = Re("animationend"), Rs = Re("animationiteration"), Ns = Re("animationstart"), y0 = Re("transitionrun"), m0 = Re("transitionstart"), h0 = Re("transitioncancel"), js = Re("transitionend"), Hs = /* @__PURE__ */ new Map(), Ni = "abort auxClick beforeToggle cancel canPlay canPlayThrough click close contextMenu copy cut drag dragEnd dragEnter dragExit dragLeave dragOver dragStart drop durationChange emptied encrypted ended error gotPointerCapture input invalid keyDown keyPress keyUp load loadedData loadedMetadata loadStart lostPointerCapture mouseDown mouseMove mouseOut mouseOver mouseUp paste pause play playing pointerCancel pointerDown pointerMove pointerOut pointerOver pointerUp progress rateChange reset resize seeked seeking stalled submit suspend timeUpdate touchCancel touchEnd touchStart volumeChange scroll toggle touchMove waiting wheel".split(
    " "
  );
  Ni.push("scrollEnd");
  function Mt(l, t) {
    Hs.set(l, t), De(t, [l]);
  }
  var Zu = typeof reportError == "function" ? reportError : function(l) {
    if (typeof window == "object" && typeof window.ErrorEvent == "function") {
      var t = new window.ErrorEvent("error", {
        bubbles: !0,
        cancelable: !0,
        message: typeof l == "object" && l !== null && typeof l.message == "string" ? String(l.message) : String(l),
        error: l
      });
      if (!window.dispatchEvent(t)) return;
    } else if (typeof process == "object" && typeof process.emit == "function") {
      process.emit("uncaughtException", l);
      return;
    }
    console.error(l);
  }, gt = [], aa = 0, ji = 0;
  function Lu() {
    for (var l = aa, t = ji = aa = 0; t < l; ) {
      var e = gt[t];
      gt[t++] = null;
      var a = gt[t];
      gt[t++] = null;
      var u = gt[t];
      gt[t++] = null;
      var n = gt[t];
      if (gt[t++] = null, a !== null && u !== null) {
        var i = a.pending;
        i === null ? u.next = u : (u.next = i.next, i.next = u), a.pending = u;
      }
      n !== 0 && Cs(e, u, n);
    }
  }
  function Vu(l, t, e, a) {
    gt[aa++] = l, gt[aa++] = t, gt[aa++] = e, gt[aa++] = a, ji |= a, l.lanes |= a, l = l.alternate, l !== null && (l.lanes |= a);
  }
  function Hi(l, t, e, a) {
    return Vu(l, t, e, a), Ku(l);
  }
  function Ne(l, t) {
    return Vu(l, null, null, t), Ku(l);
  }
  function Cs(l, t, e) {
    l.lanes |= e;
    var a = l.alternate;
    a !== null && (a.lanes |= e);
    for (var u = !1, n = l.return; n !== null; )
      n.childLanes |= e, a = n.alternate, a !== null && (a.childLanes |= e), n.tag === 22 && (l = n.stateNode, l === null || l._visibility & 1 || (u = !0)), l = n, n = n.return;
    return l.tag === 3 ? (n = l.stateNode, u && t !== null && (u = 31 - it(e), l = n.hiddenUpdates, a = l[u], a === null ? l[u] = [t] : a.push(t), t.lane = e | 536870912), n) : null;
  }
  function Ku(l) {
    if (50 < ru)
      throw ru = 0, Lc = null, Error(s(185));
    for (var t = l.return; t !== null; )
      l = t, t = l.return;
    return l.tag === 3 ? l.stateNode : null;
  }
  var ua = {};
  function v0(l, t, e, a) {
    this.tag = l, this.key = e, this.sibling = this.child = this.return = this.stateNode = this.type = this.elementType = null, this.index = 0, this.refCleanup = this.ref = null, this.pendingProps = t, this.dependencies = this.memoizedState = this.updateQueue = this.memoizedProps = null, this.mode = a, this.subtreeFlags = this.flags = 0, this.deletions = null, this.childLanes = this.lanes = 0, this.alternate = null;
  }
  function ft(l, t, e, a) {
    return new v0(l, t, e, a);
  }
  function Ci(l) {
    return l = l.prototype, !(!l || !l.isReactComponent);
  }
  function Gt(l, t) {
    var e = l.alternate;
    return e === null ? (e = ft(
      l.tag,
      t,
      l.key,
      l.mode
    ), e.elementType = l.elementType, e.type = l.type, e.stateNode = l.stateNode, e.alternate = l, l.alternate = e) : (e.pendingProps = t, e.type = l.type, e.flags = 0, e.subtreeFlags = 0, e.deletions = null), e.flags = l.flags & 65011712, e.childLanes = l.childLanes, e.lanes = l.lanes, e.child = l.child, e.memoizedProps = l.memoizedProps, e.memoizedState = l.memoizedState, e.updateQueue = l.updateQueue, t = l.dependencies, e.dependencies = t === null ? null : { lanes: t.lanes, firstContext: t.firstContext }, e.sibling = l.sibling, e.index = l.index, e.ref = l.ref, e.refCleanup = l.refCleanup, e;
  }
  function Bs(l, t) {
    l.flags &= 65011714;
    var e = l.alternate;
    return e === null ? (l.childLanes = 0, l.lanes = t, l.child = null, l.subtreeFlags = 0, l.memoizedProps = null, l.memoizedState = null, l.updateQueue = null, l.dependencies = null, l.stateNode = null) : (l.childLanes = e.childLanes, l.lanes = e.lanes, l.child = e.child, l.subtreeFlags = 0, l.deletions = null, l.memoizedProps = e.memoizedProps, l.memoizedState = e.memoizedState, l.updateQueue = e.updateQueue, l.type = e.type, t = e.dependencies, l.dependencies = t === null ? null : {
      lanes: t.lanes,
      firstContext: t.firstContext
    }), l;
  }
  function Ju(l, t, e, a, u, n) {
    var i = 0;
    if (a = l, typeof l == "function") Ci(l) && (i = 1);
    else if (typeof l == "string")
      i = zm(
        l,
        e,
        B.current
      ) ? 26 : l === "html" || l === "head" || l === "body" ? 27 : 5;
    else
      l: switch (l) {
        case El:
          return l = ft(31, e, t, u), l.elementType = El, l.lanes = n, l;
        case rl:
          return je(e.children, u, n, t);
        case w:
          i = 8, u |= 24;
          break;
        case hl:
          return l = ft(12, e, t, u | 2), l.elementType = hl, l.lanes = n, l;
        case vl:
          return l = ft(13, e, t, u), l.elementType = vl, l.lanes = n, l;
        case F:
          return l = ft(19, e, t, u), l.elementType = F, l.lanes = n, l;
        default:
          if (typeof l == "object" && l !== null)
            switch (l.$$typeof) {
              case sl:
                i = 10;
                break l;
              case Bl:
                i = 9;
                break l;
              case k:
                i = 11;
                break l;
              case V:
                i = 14;
                break l;
              case j:
                i = 16, a = null;
                break l;
            }
          i = 29, e = Error(
            s(130, l === null ? "null" : typeof l, "")
          ), a = null;
      }
    return t = ft(i, e, t, u), t.elementType = l, t.type = a, t.lanes = n, t;
  }
  function je(l, t, e, a) {
    return l = ft(7, l, a, t), l.lanes = e, l;
  }
  function Bi(l, t, e) {
    return l = ft(6, l, null, t), l.lanes = e, l;
  }
  function qs(l) {
    var t = ft(18, null, null, 0);
    return t.stateNode = l, t;
  }
  function qi(l, t, e) {
    return t = ft(
      4,
      l.children !== null ? l.children : [],
      l.key,
      t
    ), t.lanes = e, t.stateNode = {
      containerInfo: l.containerInfo,
      pendingChildren: null,
      implementation: l.implementation
    }, t;
  }
  var Ys = /* @__PURE__ */ new WeakMap();
  function St(l, t) {
    if (typeof l == "object" && l !== null) {
      var e = Ys.get(l);
      return e !== void 0 ? e : (t = {
        value: l,
        source: t,
        stack: qf(t)
      }, Ys.set(l, t), t);
    }
    return {
      value: l,
      source: t,
      stack: qf(t)
    };
  }
  var na = [], ia = 0, wu = null, Ka = 0, bt = [], pt = 0, ue = null, Nt = 1, jt = "";
  function Xt(l, t) {
    na[ia++] = Ka, na[ia++] = wu, wu = l, Ka = t;
  }
  function Qs(l, t, e) {
    bt[pt++] = Nt, bt[pt++] = jt, bt[pt++] = ue, ue = l;
    var a = Nt;
    l = jt;
    var u = 32 - it(a) - 1;
    a &= ~(1 << u), e += 1;
    var n = 32 - it(t) + u;
    if (30 < n) {
      var i = u - u % 5;
      n = (a & (1 << i) - 1).toString(32), a >>= i, u -= i, Nt = 1 << 32 - it(t) + u | e << u | a, jt = n + l;
    } else
      Nt = 1 << n | e << u | a, jt = l;
  }
  function Yi(l) {
    l.return !== null && (Xt(l, 1), Qs(l, 1, 0));
  }
  function Qi(l) {
    for (; l === wu; )
      wu = na[--ia], na[ia] = null, Ka = na[--ia], na[ia] = null;
    for (; l === ue; )
      ue = bt[--pt], bt[pt] = null, jt = bt[--pt], bt[pt] = null, Nt = bt[--pt], bt[pt] = null;
  }
  function Gs(l, t) {
    bt[pt++] = Nt, bt[pt++] = jt, bt[pt++] = ue, Nt = t.id, jt = t.overflow, ue = l;
  }
  var Zl = null, Tl = null, ul = !1, ne = null, zt = !1, Gi = Error(s(519));
  function ie(l) {
    var t = Error(
      s(
        418,
        1 < arguments.length && arguments[1] !== void 0 && arguments[1] ? "text" : "HTML",
        ""
      )
    );
    throw Ja(St(t, l)), Gi;
  }
  function Xs(l) {
    var t = l.stateNode, e = l.type, a = l.memoizedProps;
    switch (t[Xl] = l, t[Fl] = a, e) {
      case "dialog":
        ll("cancel", t), ll("close", t);
        break;
      case "iframe":
      case "object":
      case "embed":
        ll("load", t);
        break;
      case "video":
      case "audio":
        for (e = 0; e < mu.length; e++)
          ll(mu[e], t);
        break;
      case "source":
        ll("error", t);
        break;
      case "img":
      case "image":
      case "link":
        ll("error", t), ll("load", t);
        break;
      case "details":
        ll("toggle", t);
        break;
      case "input":
        ll("invalid", t), ls(
          t,
          a.value,
          a.defaultValue,
          a.checked,
          a.defaultChecked,
          a.type,
          a.name,
          !0
        );
        break;
      case "select":
        ll("invalid", t);
        break;
      case "textarea":
        ll("invalid", t), es(t, a.value, a.defaultValue, a.children);
    }
    e = a.children, typeof e != "string" && typeof e != "number" && typeof e != "bigint" || t.textContent === "" + e || a.suppressHydrationWarning === !0 || nr(t.textContent, e) ? (a.popover != null && (ll("beforetoggle", t), ll("toggle", t)), a.onScroll != null && ll("scroll", t), a.onScrollEnd != null && ll("scrollend", t), a.onClick != null && (t.onclick = Yt), t = !0) : t = !1, t || ie(l, !0);
  }
  function Zs(l) {
    for (Zl = l.return; Zl; )
      switch (Zl.tag) {
        case 5:
        case 31:
        case 13:
          zt = !1;
          return;
        case 27:
        case 3:
          zt = !0;
          return;
        default:
          Zl = Zl.return;
      }
  }
  function ca(l) {
    if (l !== Zl) return !1;
    if (!ul) return Zs(l), ul = !0, !1;
    var t = l.tag, e;
    if ((e = t !== 3 && t !== 27) && ((e = t === 5) && (e = l.type, e = !(e !== "form" && e !== "button") || uf(l.type, l.memoizedProps)), e = !e), e && Tl && ie(l), Zs(l), t === 13) {
      if (l = l.memoizedState, l = l !== null ? l.dehydrated : null, !l) throw Error(s(317));
      Tl = mr(l);
    } else if (t === 31) {
      if (l = l.memoizedState, l = l !== null ? l.dehydrated : null, !l) throw Error(s(317));
      Tl = mr(l);
    } else
      t === 27 ? (t = Tl, pe(l.type) ? (l = of, of = null, Tl = l) : Tl = t) : Tl = Zl ? At(l.stateNode.nextSibling) : null;
    return !0;
  }
  function He() {
    Tl = Zl = null, ul = !1;
  }
  function Xi() {
    var l = ne;
    return l !== null && (et === null ? et = l : et.push.apply(
      et,
      l
    ), ne = null), l;
  }
  function Ja(l) {
    ne === null ? ne = [l] : ne.push(l);
  }
  var Zi = d(null), Ce = null, Zt = null;
  function ce(l, t, e) {
    R(Zi, t._currentValue), t._currentValue = e;
  }
  function Lt(l) {
    l._currentValue = Zi.current, _(Zi);
  }
  function Li(l, t, e) {
    for (; l !== null; ) {
      var a = l.alternate;
      if ((l.childLanes & t) !== t ? (l.childLanes |= t, a !== null && (a.childLanes |= t)) : a !== null && (a.childLanes & t) !== t && (a.childLanes |= t), l === e) break;
      l = l.return;
    }
  }
  function Vi(l, t, e, a) {
    var u = l.child;
    for (u !== null && (u.return = l); u !== null; ) {
      var n = u.dependencies;
      if (n !== null) {
        var i = u.child;
        n = n.firstContext;
        l: for (; n !== null; ) {
          var c = n;
          n = u;
          for (var o = 0; o < t.length; o++)
            if (c.context === t[o]) {
              n.lanes |= e, c = n.alternate, c !== null && (c.lanes |= e), Li(
                n.return,
                e,
                l
              ), a || (i = null);
              break l;
            }
          n = c.next;
        }
      } else if (u.tag === 18) {
        if (i = u.return, i === null) throw Error(s(341));
        i.lanes |= e, n = i.alternate, n !== null && (n.lanes |= e), Li(i, e, l), i = null;
      } else i = u.child;
      if (i !== null) i.return = u;
      else
        for (i = u; i !== null; ) {
          if (i === l) {
            i = null;
            break;
          }
          if (u = i.sibling, u !== null) {
            u.return = i.return, i = u;
            break;
          }
          i = i.return;
        }
      u = i;
    }
  }
  function fa(l, t, e, a) {
    l = null;
    for (var u = t, n = !1; u !== null; ) {
      if (!n) {
        if ((u.flags & 524288) !== 0) n = !0;
        else if ((u.flags & 262144) !== 0) break;
      }
      if (u.tag === 10) {
        var i = u.alternate;
        if (i === null) throw Error(s(387));
        if (i = i.memoizedProps, i !== null) {
          var c = u.type;
          ct(u.pendingProps.value, i.value) || (l !== null ? l.push(c) : l = [c]);
        }
      } else if (u === dl.current) {
        if (i = u.alternate, i === null) throw Error(s(387));
        i.memoizedState.memoizedState !== u.memoizedState.memoizedState && (l !== null ? l.push(bu) : l = [bu]);
      }
      u = u.return;
    }
    l !== null && Vi(
      t,
      l,
      e,
      a
    ), t.flags |= 262144;
  }
  function $u(l) {
    for (l = l.firstContext; l !== null; ) {
      if (!ct(
        l.context._currentValue,
        l.memoizedValue
      ))
        return !0;
      l = l.next;
    }
    return !1;
  }
  function Be(l) {
    Ce = l, Zt = null, l = l.dependencies, l !== null && (l.firstContext = null);
  }
  function Ll(l) {
    return Ls(Ce, l);
  }
  function Wu(l, t) {
    return Ce === null && Be(l), Ls(l, t);
  }
  function Ls(l, t) {
    var e = t._currentValue;
    if (t = { context: t, memoizedValue: e, next: null }, Zt === null) {
      if (l === null) throw Error(s(308));
      Zt = t, l.dependencies = { lanes: 0, firstContext: t }, l.flags |= 524288;
    } else Zt = Zt.next = t;
    return e;
  }
  var g0 = typeof AbortController < "u" ? AbortController : function() {
    var l = [], t = this.signal = {
      aborted: !1,
      addEventListener: function(e, a) {
        l.push(a);
      }
    };
    this.abort = function() {
      t.aborted = !0, l.forEach(function(e) {
        return e();
      });
    };
  }, S0 = f.unstable_scheduleCallback, b0 = f.unstable_NormalPriority, Nl = {
    $$typeof: sl,
    Consumer: null,
    Provider: null,
    _currentValue: null,
    _currentValue2: null,
    _threadCount: 0
  };
  function Ki() {
    return {
      controller: new g0(),
      data: /* @__PURE__ */ new Map(),
      refCount: 0
    };
  }
  function wa(l) {
    l.refCount--, l.refCount === 0 && S0(b0, function() {
      l.controller.abort();
    });
  }
  var $a = null, Ji = 0, sa = 0, oa = null;
  function p0(l, t) {
    if ($a === null) {
      var e = $a = [];
      Ji = 0, sa = Wc(), oa = {
        status: "pending",
        value: void 0,
        then: function(a) {
          e.push(a);
        }
      };
    }
    return Ji++, t.then(Vs, Vs), t;
  }
  function Vs() {
    if (--Ji === 0 && $a !== null) {
      oa !== null && (oa.status = "fulfilled");
      var l = $a;
      $a = null, sa = 0, oa = null;
      for (var t = 0; t < l.length; t++) (0, l[t])();
    }
  }
  function z0(l, t) {
    var e = [], a = {
      status: "pending",
      value: null,
      reason: null,
      then: function(u) {
        e.push(u);
      }
    };
    return l.then(
      function() {
        a.status = "fulfilled", a.value = t;
        for (var u = 0; u < e.length; u++) (0, e[u])(t);
      },
      function(u) {
        for (a.status = "rejected", a.reason = u, u = 0; u < e.length; u++)
          (0, e[u])(void 0);
      }
    ), a;
  }
  var Ks = m.S;
  m.S = function(l, t) {
    xd = ut(), typeof t == "object" && t !== null && typeof t.then == "function" && p0(l, t), Ks !== null && Ks(l, t);
  };
  var qe = d(null);
  function wi() {
    var l = qe.current;
    return l !== null ? l : pl.pooledCache;
  }
  function ku(l, t) {
    t === null ? R(qe, qe.current) : R(qe, t.pool);
  }
  function Js() {
    var l = wi();
    return l === null ? null : { parent: Nl._currentValue, pool: l };
  }
  var da = Error(s(460)), $i = Error(s(474)), Fu = Error(s(542)), Iu = { then: function() {
  } };
  function ws(l) {
    return l = l.status, l === "fulfilled" || l === "rejected";
  }
  function $s(l, t, e) {
    switch (e = l[e], e === void 0 ? l.push(t) : e !== t && (t.then(Yt, Yt), t = e), t.status) {
      case "fulfilled":
        return t.value;
      case "rejected":
        throw l = t.reason, ks(l), l;
      default:
        if (typeof t.status == "string") t.then(Yt, Yt);
        else {
          if (l = pl, l !== null && 100 < l.shellSuspendCounter)
            throw Error(s(482));
          l = t, l.status = "pending", l.then(
            function(a) {
              if (t.status === "pending") {
                var u = t;
                u.status = "fulfilled", u.value = a;
              }
            },
            function(a) {
              if (t.status === "pending") {
                var u = t;
                u.status = "rejected", u.reason = a;
              }
            }
          );
        }
        switch (t.status) {
          case "fulfilled":
            return t.value;
          case "rejected":
            throw l = t.reason, ks(l), l;
        }
        throw Qe = t, da;
    }
  }
  function Ye(l) {
    try {
      var t = l._init;
      return t(l._payload);
    } catch (e) {
      throw e !== null && typeof e == "object" && typeof e.then == "function" ? (Qe = e, da) : e;
    }
  }
  var Qe = null;
  function Ws() {
    if (Qe === null) throw Error(s(459));
    var l = Qe;
    return Qe = null, l;
  }
  function ks(l) {
    if (l === da || l === Fu)
      throw Error(s(483));
  }
  var ra = null, Wa = 0;
  function Pu(l) {
    var t = Wa;
    return Wa += 1, ra === null && (ra = []), $s(ra, l, t);
  }
  function ka(l, t) {
    t = t.props.ref, l.ref = t !== void 0 ? t : null;
  }
  function ln(l, t) {
    throw t.$$typeof === X ? Error(s(525)) : (l = Object.prototype.toString.call(t), Error(
      s(
        31,
        l === "[object Object]" ? "object with keys {" + Object.keys(t).join(", ") + "}" : l
      )
    ));
  }
  function Fs(l) {
    function t(h, r) {
      if (l) {
        var v = h.deletions;
        v === null ? (h.deletions = [r], h.flags |= 16) : v.push(r);
      }
    }
    function e(h, r) {
      if (!l) return null;
      for (; r !== null; )
        t(h, r), r = r.sibling;
      return null;
    }
    function a(h) {
      for (var r = /* @__PURE__ */ new Map(); h !== null; )
        h.key !== null ? r.set(h.key, h) : r.set(h.index, h), h = h.sibling;
      return r;
    }
    function u(h, r) {
      return h = Gt(h, r), h.index = 0, h.sibling = null, h;
    }
    function n(h, r, v) {
      return h.index = v, l ? (v = h.alternate, v !== null ? (v = v.index, v < r ? (h.flags |= 67108866, r) : v) : (h.flags |= 67108866, r)) : (h.flags |= 1048576, r);
    }
    function i(h) {
      return l && h.alternate === null && (h.flags |= 67108866), h;
    }
    function c(h, r, v, A) {
      return r === null || r.tag !== 6 ? (r = Bi(v, h.mode, A), r.return = h, r) : (r = u(r, v), r.return = h, r);
    }
    function o(h, r, v, A) {
      var Z = v.type;
      return Z === rl ? T(
        h,
        r,
        v.props.children,
        A,
        v.key
      ) : r !== null && (r.elementType === Z || typeof Z == "object" && Z !== null && Z.$$typeof === j && Ye(Z) === r.type) ? (r = u(r, v.props), ka(r, v), r.return = h, r) : (r = Ju(
        v.type,
        v.key,
        v.props,
        null,
        h.mode,
        A
      ), ka(r, v), r.return = h, r);
    }
    function g(h, r, v, A) {
      return r === null || r.tag !== 4 || r.stateNode.containerInfo !== v.containerInfo || r.stateNode.implementation !== v.implementation ? (r = qi(v, h.mode, A), r.return = h, r) : (r = u(r, v.children || []), r.return = h, r);
    }
    function T(h, r, v, A, Z) {
      return r === null || r.tag !== 7 ? (r = je(
        v,
        h.mode,
        A,
        Z
      ), r.return = h, r) : (r = u(r, v), r.return = h, r);
    }
    function E(h, r, v) {
      if (typeof r == "string" && r !== "" || typeof r == "number" || typeof r == "bigint")
        return r = Bi(
          "" + r,
          h.mode,
          v
        ), r.return = h, r;
      if (typeof r == "object" && r !== null) {
        switch (r.$$typeof) {
          case zl:
            return v = Ju(
              r.type,
              r.key,
              r.props,
              null,
              h.mode,
              v
            ), ka(v, r), v.return = h, v;
          case fl:
            return r = qi(
              r,
              h.mode,
              v
            ), r.return = h, r;
          case j:
            return r = Ye(r), E(h, r, v);
        }
        if (Yl(r) || Jl(r))
          return r = je(
            r,
            h.mode,
            v,
            null
          ), r.return = h, r;
        if (typeof r.then == "function")
          return E(h, Pu(r), v);
        if (r.$$typeof === sl)
          return E(
            h,
            Wu(h, r),
            v
          );
        ln(h, r);
      }
      return null;
    }
    function S(h, r, v, A) {
      var Z = r !== null ? r.key : null;
      if (typeof v == "string" && v !== "" || typeof v == "number" || typeof v == "bigint")
        return Z !== null ? null : c(h, r, "" + v, A);
      if (typeof v == "object" && v !== null) {
        switch (v.$$typeof) {
          case zl:
            return v.key === Z ? o(h, r, v, A) : null;
          case fl:
            return v.key === Z ? g(h, r, v, A) : null;
          case j:
            return v = Ye(v), S(h, r, v, A);
        }
        if (Yl(v) || Jl(v))
          return Z !== null ? null : T(h, r, v, A, null);
        if (typeof v.then == "function")
          return S(
            h,
            r,
            Pu(v),
            A
          );
        if (v.$$typeof === sl)
          return S(
            h,
            r,
            Wu(h, v),
            A
          );
        ln(h, v);
      }
      return null;
    }
    function b(h, r, v, A, Z) {
      if (typeof A == "string" && A !== "" || typeof A == "number" || typeof A == "bigint")
        return h = h.get(v) || null, c(r, h, "" + A, Z);
      if (typeof A == "object" && A !== null) {
        switch (A.$$typeof) {
          case zl:
            return h = h.get(
              A.key === null ? v : A.key
            ) || null, o(r, h, A, Z);
          case fl:
            return h = h.get(
              A.key === null ? v : A.key
            ) || null, g(r, h, A, Z);
          case j:
            return A = Ye(A), b(
              h,
              r,
              v,
              A,
              Z
            );
        }
        if (Yl(A) || Jl(A))
          return h = h.get(v) || null, T(r, h, A, Z, null);
        if (typeof A.then == "function")
          return b(
            h,
            r,
            v,
            Pu(A),
            Z
          );
        if (A.$$typeof === sl)
          return b(
            h,
            r,
            v,
            Wu(r, A),
            Z
          );
        ln(r, A);
      }
      return null;
    }
    function C(h, r, v, A) {
      for (var Z = null, il = null, q = r, W = r = 0, el = null; q !== null && W < v.length; W++) {
        q.index > W ? (el = q, q = null) : el = q.sibling;
        var cl = S(
          h,
          q,
          v[W],
          A
        );
        if (cl === null) {
          q === null && (q = el);
          break;
        }
        l && q && cl.alternate === null && t(h, q), r = n(cl, r, W), il === null ? Z = cl : il.sibling = cl, il = cl, q = el;
      }
      if (W === v.length)
        return e(h, q), ul && Xt(h, W), Z;
      if (q === null) {
        for (; W < v.length; W++)
          q = E(h, v[W], A), q !== null && (r = n(
            q,
            r,
            W
          ), il === null ? Z = q : il.sibling = q, il = q);
        return ul && Xt(h, W), Z;
      }
      for (q = a(q); W < v.length; W++)
        el = b(
          q,
          h,
          W,
          v[W],
          A
        ), el !== null && (l && el.alternate !== null && q.delete(
          el.key === null ? W : el.key
        ), r = n(
          el,
          r,
          W
        ), il === null ? Z = el : il.sibling = el, il = el);
      return l && q.forEach(function(_e) {
        return t(h, _e);
      }), ul && Xt(h, W), Z;
    }
    function L(h, r, v, A) {
      if (v == null) throw Error(s(151));
      for (var Z = null, il = null, q = r, W = r = 0, el = null, cl = v.next(); q !== null && !cl.done; W++, cl = v.next()) {
        q.index > W ? (el = q, q = null) : el = q.sibling;
        var _e = S(h, q, cl.value, A);
        if (_e === null) {
          q === null && (q = el);
          break;
        }
        l && q && _e.alternate === null && t(h, q), r = n(_e, r, W), il === null ? Z = _e : il.sibling = _e, il = _e, q = el;
      }
      if (cl.done)
        return e(h, q), ul && Xt(h, W), Z;
      if (q === null) {
        for (; !cl.done; W++, cl = v.next())
          cl = E(h, cl.value, A), cl !== null && (r = n(cl, r, W), il === null ? Z = cl : il.sibling = cl, il = cl);
        return ul && Xt(h, W), Z;
      }
      for (q = a(q); !cl.done; W++, cl = v.next())
        cl = b(q, h, W, cl.value, A), cl !== null && (l && cl.alternate !== null && q.delete(cl.key === null ? W : cl.key), r = n(cl, r, W), il === null ? Z = cl : il.sibling = cl, il = cl);
      return l && q.forEach(function(Nm) {
        return t(h, Nm);
      }), ul && Xt(h, W), Z;
    }
    function bl(h, r, v, A) {
      if (typeof v == "object" && v !== null && v.type === rl && v.key === null && (v = v.props.children), typeof v == "object" && v !== null) {
        switch (v.$$typeof) {
          case zl:
            l: {
              for (var Z = v.key; r !== null; ) {
                if (r.key === Z) {
                  if (Z = v.type, Z === rl) {
                    if (r.tag === 7) {
                      e(
                        h,
                        r.sibling
                      ), A = u(
                        r,
                        v.props.children
                      ), A.return = h, h = A;
                      break l;
                    }
                  } else if (r.elementType === Z || typeof Z == "object" && Z !== null && Z.$$typeof === j && Ye(Z) === r.type) {
                    e(
                      h,
                      r.sibling
                    ), A = u(r, v.props), ka(A, v), A.return = h, h = A;
                    break l;
                  }
                  e(h, r);
                  break;
                } else t(h, r);
                r = r.sibling;
              }
              v.type === rl ? (A = je(
                v.props.children,
                h.mode,
                A,
                v.key
              ), A.return = h, h = A) : (A = Ju(
                v.type,
                v.key,
                v.props,
                null,
                h.mode,
                A
              ), ka(A, v), A.return = h, h = A);
            }
            return i(h);
          case fl:
            l: {
              for (Z = v.key; r !== null; ) {
                if (r.key === Z)
                  if (r.tag === 4 && r.stateNode.containerInfo === v.containerInfo && r.stateNode.implementation === v.implementation) {
                    e(
                      h,
                      r.sibling
                    ), A = u(r, v.children || []), A.return = h, h = A;
                    break l;
                  } else {
                    e(h, r);
                    break;
                  }
                else t(h, r);
                r = r.sibling;
              }
              A = qi(v, h.mode, A), A.return = h, h = A;
            }
            return i(h);
          case j:
            return v = Ye(v), bl(
              h,
              r,
              v,
              A
            );
        }
        if (Yl(v))
          return C(
            h,
            r,
            v,
            A
          );
        if (Jl(v)) {
          if (Z = Jl(v), typeof Z != "function") throw Error(s(150));
          return v = Z.call(v), L(
            h,
            r,
            v,
            A
          );
        }
        if (typeof v.then == "function")
          return bl(
            h,
            r,
            Pu(v),
            A
          );
        if (v.$$typeof === sl)
          return bl(
            h,
            r,
            Wu(h, v),
            A
          );
        ln(h, v);
      }
      return typeof v == "string" && v !== "" || typeof v == "number" || typeof v == "bigint" ? (v = "" + v, r !== null && r.tag === 6 ? (e(h, r.sibling), A = u(r, v), A.return = h, h = A) : (e(h, r), A = Bi(v, h.mode, A), A.return = h, h = A), i(h)) : e(h, r);
    }
    return function(h, r, v, A) {
      try {
        Wa = 0;
        var Z = bl(
          h,
          r,
          v,
          A
        );
        return ra = null, Z;
      } catch (q) {
        if (q === da || q === Fu) throw q;
        var il = ft(29, q, null, h.mode);
        return il.lanes = A, il.return = h, il;
      }
    };
  }
  var Ge = Fs(!0), Is = Fs(!1), fe = !1;
  function Wi(l) {
    l.updateQueue = {
      baseState: l.memoizedState,
      firstBaseUpdate: null,
      lastBaseUpdate: null,
      shared: { pending: null, lanes: 0, hiddenCallbacks: null },
      callbacks: null
    };
  }
  function ki(l, t) {
    l = l.updateQueue, t.updateQueue === l && (t.updateQueue = {
      baseState: l.baseState,
      firstBaseUpdate: l.firstBaseUpdate,
      lastBaseUpdate: l.lastBaseUpdate,
      shared: l.shared,
      callbacks: null
    });
  }
  function se(l) {
    return { lane: l, tag: 0, payload: null, callback: null, next: null };
  }
  function oe(l, t, e) {
    var a = l.updateQueue;
    if (a === null) return null;
    if (a = a.shared, (ol & 2) !== 0) {
      var u = a.pending;
      return u === null ? t.next = t : (t.next = u.next, u.next = t), a.pending = t, t = Ku(l), Cs(l, null, e), t;
    }
    return Vu(l, a, t, e), Ku(l);
  }
  function Fa(l, t, e) {
    if (t = t.updateQueue, t !== null && (t = t.shared, (e & 4194048) !== 0)) {
      var a = t.lanes;
      a &= l.pendingLanes, e |= a, t.lanes = e, Lf(l, e);
    }
  }
  function Fi(l, t) {
    var e = l.updateQueue, a = l.alternate;
    if (a !== null && (a = a.updateQueue, e === a)) {
      var u = null, n = null;
      if (e = e.firstBaseUpdate, e !== null) {
        do {
          var i = {
            lane: e.lane,
            tag: e.tag,
            payload: e.payload,
            callback: null,
            next: null
          };
          n === null ? u = n = i : n = n.next = i, e = e.next;
        } while (e !== null);
        n === null ? u = n = t : n = n.next = t;
      } else u = n = t;
      e = {
        baseState: a.baseState,
        firstBaseUpdate: u,
        lastBaseUpdate: n,
        shared: a.shared,
        callbacks: a.callbacks
      }, l.updateQueue = e;
      return;
    }
    l = e.lastBaseUpdate, l === null ? e.firstBaseUpdate = t : l.next = t, e.lastBaseUpdate = t;
  }
  var Ii = !1;
  function Ia() {
    if (Ii) {
      var l = oa;
      if (l !== null) throw l;
    }
  }
  function Pa(l, t, e, a) {
    Ii = !1;
    var u = l.updateQueue;
    fe = !1;
    var n = u.firstBaseUpdate, i = u.lastBaseUpdate, c = u.shared.pending;
    if (c !== null) {
      u.shared.pending = null;
      var o = c, g = o.next;
      o.next = null, i === null ? n = g : i.next = g, i = o;
      var T = l.alternate;
      T !== null && (T = T.updateQueue, c = T.lastBaseUpdate, c !== i && (c === null ? T.firstBaseUpdate = g : c.next = g, T.lastBaseUpdate = o));
    }
    if (n !== null) {
      var E = u.baseState;
      i = 0, T = g = o = null, c = n;
      do {
        var S = c.lane & -536870913, b = S !== c.lane;
        if (b ? (tl & S) === S : (a & S) === S) {
          S !== 0 && S === sa && (Ii = !0), T !== null && (T = T.next = {
            lane: 0,
            tag: c.tag,
            payload: c.payload,
            callback: null,
            next: null
          });
          l: {
            var C = l, L = c;
            S = t;
            var bl = e;
            switch (L.tag) {
              case 1:
                if (C = L.payload, typeof C == "function") {
                  E = C.call(bl, E, S);
                  break l;
                }
                E = C;
                break l;
              case 3:
                C.flags = C.flags & -65537 | 128;
              case 0:
                if (C = L.payload, S = typeof C == "function" ? C.call(bl, E, S) : C, S == null) break l;
                E = N({}, E, S);
                break l;
              case 2:
                fe = !0;
            }
          }
          S = c.callback, S !== null && (l.flags |= 64, b && (l.flags |= 8192), b = u.callbacks, b === null ? u.callbacks = [S] : b.push(S));
        } else
          b = {
            lane: S,
            tag: c.tag,
            payload: c.payload,
            callback: c.callback,
            next: null
          }, T === null ? (g = T = b, o = E) : T = T.next = b, i |= S;
        if (c = c.next, c === null) {
          if (c = u.shared.pending, c === null)
            break;
          b = c, c = b.next, b.next = null, u.lastBaseUpdate = b, u.shared.pending = null;
        }
      } while (!0);
      T === null && (o = E), u.baseState = o, u.firstBaseUpdate = g, u.lastBaseUpdate = T, n === null && (u.shared.lanes = 0), he |= i, l.lanes = i, l.memoizedState = E;
    }
  }
  function Ps(l, t) {
    if (typeof l != "function")
      throw Error(s(191, l));
    l.call(t);
  }
  function lo(l, t) {
    var e = l.callbacks;
    if (e !== null)
      for (l.callbacks = null, l = 0; l < e.length; l++)
        Ps(e[l], t);
  }
  var ya = d(null), tn = d(0);
  function to(l, t) {
    l = It, R(tn, l), R(ya, t), It = l | t.baseLanes;
  }
  function Pi() {
    R(tn, It), R(ya, ya.current);
  }
  function lc() {
    It = tn.current, _(ya), _(tn);
  }
  var st = d(null), Tt = null;
  function de(l) {
    var t = l.alternate;
    R(xl, xl.current & 1), R(st, l), Tt === null && (t === null || ya.current !== null || t.memoizedState !== null) && (Tt = l);
  }
  function tc(l) {
    R(xl, xl.current), R(st, l), Tt === null && (Tt = l);
  }
  function eo(l) {
    l.tag === 22 ? (R(xl, xl.current), R(st, l), Tt === null && (Tt = l)) : re();
  }
  function re() {
    R(xl, xl.current), R(st, st.current);
  }
  function ot(l) {
    _(st), Tt === l && (Tt = null), _(xl);
  }
  var xl = d(0);
  function en(l) {
    for (var t = l; t !== null; ) {
      if (t.tag === 13) {
        var e = t.memoizedState;
        if (e !== null && (e = e.dehydrated, e === null || ff(e) || sf(e)))
          return t;
      } else if (t.tag === 19 && (t.memoizedProps.revealOrder === "forwards" || t.memoizedProps.revealOrder === "backwards" || t.memoizedProps.revealOrder === "unstable_legacy-backwards" || t.memoizedProps.revealOrder === "together")) {
        if ((t.flags & 128) !== 0) return t;
      } else if (t.child !== null) {
        t.child.return = t, t = t.child;
        continue;
      }
      if (t === l) break;
      for (; t.sibling === null; ) {
        if (t.return === null || t.return === l) return null;
        t = t.return;
      }
      t.sibling.return = t.return, t = t.sibling;
    }
    return null;
  }
  var Vt = 0, $ = null, gl = null, jl = null, an = !1, ma = !1, Xe = !1, un = 0, lu = 0, ha = null, T0 = 0;
  function Ol() {
    throw Error(s(321));
  }
  function ec(l, t) {
    if (t === null) return !1;
    for (var e = 0; e < t.length && e < l.length; e++)
      if (!ct(l[e], t[e])) return !1;
    return !0;
  }
  function ac(l, t, e, a, u, n) {
    return Vt = n, $ = t, t.memoizedState = null, t.updateQueue = null, t.lanes = 0, m.H = l === null || l.memoizedState === null ? Go : Sc, Xe = !1, n = e(a, u), Xe = !1, ma && (n = uo(
      t,
      e,
      a,
      u
    )), ao(l), n;
  }
  function ao(l) {
    m.H = au;
    var t = gl !== null && gl.next !== null;
    if (Vt = 0, jl = gl = $ = null, an = !1, lu = 0, ha = null, t) throw Error(s(300));
    l === null || Hl || (l = l.dependencies, l !== null && $u(l) && (Hl = !0));
  }
  function uo(l, t, e, a) {
    $ = l;
    var u = 0;
    do {
      if (ma && (ha = null), lu = 0, ma = !1, 25 <= u) throw Error(s(301));
      if (u += 1, jl = gl = null, l.updateQueue != null) {
        var n = l.updateQueue;
        n.lastEffect = null, n.events = null, n.stores = null, n.memoCache != null && (n.memoCache.index = 0);
      }
      m.H = Xo, n = t(e, a);
    } while (ma);
    return n;
  }
  function A0() {
    var l = m.H, t = l.useState()[0];
    return t = typeof t.then == "function" ? tu(t) : t, l = l.useState()[0], (gl !== null ? gl.memoizedState : null) !== l && ($.flags |= 1024), t;
  }
  function uc() {
    var l = un !== 0;
    return un = 0, l;
  }
  function nc(l, t, e) {
    t.updateQueue = l.updateQueue, t.flags &= -2053, l.lanes &= ~e;
  }
  function ic(l) {
    if (an) {
      for (l = l.memoizedState; l !== null; ) {
        var t = l.queue;
        t !== null && (t.pending = null), l = l.next;
      }
      an = !1;
    }
    Vt = 0, jl = gl = $ = null, ma = !1, lu = un = 0, ha = null;
  }
  function kl() {
    var l = {
      memoizedState: null,
      baseState: null,
      baseQueue: null,
      queue: null,
      next: null
    };
    return jl === null ? $.memoizedState = jl = l : jl = jl.next = l, jl;
  }
  function Ul() {
    if (gl === null) {
      var l = $.alternate;
      l = l !== null ? l.memoizedState : null;
    } else l = gl.next;
    var t = jl === null ? $.memoizedState : jl.next;
    if (t !== null)
      jl = t, gl = l;
    else {
      if (l === null)
        throw $.alternate === null ? Error(s(467)) : Error(s(310));
      gl = l, l = {
        memoizedState: gl.memoizedState,
        baseState: gl.baseState,
        baseQueue: gl.baseQueue,
        queue: gl.queue,
        next: null
      }, jl === null ? $.memoizedState = jl = l : jl = jl.next = l;
    }
    return jl;
  }
  function nn() {
    return { lastEffect: null, events: null, stores: null, memoCache: null };
  }
  function tu(l) {
    var t = lu;
    return lu += 1, ha === null && (ha = []), l = $s(ha, l, t), t = $, (jl === null ? t.memoizedState : jl.next) === null && (t = t.alternate, m.H = t === null || t.memoizedState === null ? Go : Sc), l;
  }
  function cn(l) {
    if (l !== null && typeof l == "object") {
      if (typeof l.then == "function") return tu(l);
      if (l.$$typeof === sl) return Ll(l);
    }
    throw Error(s(438, String(l)));
  }
  function cc(l) {
    var t = null, e = $.updateQueue;
    if (e !== null && (t = e.memoCache), t == null) {
      var a = $.alternate;
      a !== null && (a = a.updateQueue, a !== null && (a = a.memoCache, a != null && (t = {
        data: a.data.map(function(u) {
          return u.slice();
        }),
        index: 0
      })));
    }
    if (t == null && (t = { data: [], index: 0 }), e === null && (e = nn(), $.updateQueue = e), e.memoCache = t, e = t.data[t.index], e === void 0)
      for (e = t.data[t.index] = Array(l), a = 0; a < l; a++)
        e[a] = _t;
    return t.index++, e;
  }
  function Kt(l, t) {
    return typeof t == "function" ? t(l) : t;
  }
  function fn(l) {
    var t = Ul();
    return fc(t, gl, l);
  }
  function fc(l, t, e) {
    var a = l.queue;
    if (a === null) throw Error(s(311));
    a.lastRenderedReducer = e;
    var u = l.baseQueue, n = a.pending;
    if (n !== null) {
      if (u !== null) {
        var i = u.next;
        u.next = n.next, n.next = i;
      }
      t.baseQueue = u = n, a.pending = null;
    }
    if (n = l.baseState, u === null) l.memoizedState = n;
    else {
      t = u.next;
      var c = i = null, o = null, g = t, T = !1;
      do {
        var E = g.lane & -536870913;
        if (E !== g.lane ? (tl & E) === E : (Vt & E) === E) {
          var S = g.revertLane;
          if (S === 0)
            o !== null && (o = o.next = {
              lane: 0,
              revertLane: 0,
              gesture: null,
              action: g.action,
              hasEagerState: g.hasEagerState,
              eagerState: g.eagerState,
              next: null
            }), E === sa && (T = !0);
          else if ((Vt & S) === S) {
            g = g.next, S === sa && (T = !0);
            continue;
          } else
            E = {
              lane: 0,
              revertLane: g.revertLane,
              gesture: null,
              action: g.action,
              hasEagerState: g.hasEagerState,
              eagerState: g.eagerState,
              next: null
            }, o === null ? (c = o = E, i = n) : o = o.next = E, $.lanes |= S, he |= S;
          E = g.action, Xe && e(n, E), n = g.hasEagerState ? g.eagerState : e(n, E);
        } else
          S = {
            lane: E,
            revertLane: g.revertLane,
            gesture: g.gesture,
            action: g.action,
            hasEagerState: g.hasEagerState,
            eagerState: g.eagerState,
            next: null
          }, o === null ? (c = o = S, i = n) : o = o.next = S, $.lanes |= E, he |= E;
        g = g.next;
      } while (g !== null && g !== t);
      if (o === null ? i = n : o.next = c, !ct(n, l.memoizedState) && (Hl = !0, T && (e = oa, e !== null)))
        throw e;
      l.memoizedState = n, l.baseState = i, l.baseQueue = o, a.lastRenderedState = n;
    }
    return u === null && (a.lanes = 0), [l.memoizedState, a.dispatch];
  }
  function sc(l) {
    var t = Ul(), e = t.queue;
    if (e === null) throw Error(s(311));
    e.lastRenderedReducer = l;
    var a = e.dispatch, u = e.pending, n = t.memoizedState;
    if (u !== null) {
      e.pending = null;
      var i = u = u.next;
      do
        n = l(n, i.action), i = i.next;
      while (i !== u);
      ct(n, t.memoizedState) || (Hl = !0), t.memoizedState = n, t.baseQueue === null && (t.baseState = n), e.lastRenderedState = n;
    }
    return [n, a];
  }
  function no(l, t, e) {
    var a = $, u = Ul(), n = ul;
    if (n) {
      if (e === void 0) throw Error(s(407));
      e = e();
    } else e = t();
    var i = !ct(
      (gl || u).memoizedState,
      e
    );
    if (i && (u.memoizedState = e, Hl = !0), u = u.queue, rc(fo.bind(null, a, u, l), [
      l
    ]), u.getSnapshot !== t || i || jl !== null && jl.memoizedState.tag & 1) {
      if (a.flags |= 2048, va(
        9,
        { destroy: void 0 },
        co.bind(
          null,
          a,
          u,
          e,
          t
        ),
        null
      ), pl === null) throw Error(s(349));
      n || (Vt & 127) !== 0 || io(a, t, e);
    }
    return e;
  }
  function io(l, t, e) {
    l.flags |= 16384, l = { getSnapshot: t, value: e }, t = $.updateQueue, t === null ? (t = nn(), $.updateQueue = t, t.stores = [l]) : (e = t.stores, e === null ? t.stores = [l] : e.push(l));
  }
  function co(l, t, e, a) {
    t.value = e, t.getSnapshot = a, so(t) && oo(l);
  }
  function fo(l, t, e) {
    return e(function() {
      so(t) && oo(l);
    });
  }
  function so(l) {
    var t = l.getSnapshot;
    l = l.value;
    try {
      var e = t();
      return !ct(l, e);
    } catch {
      return !0;
    }
  }
  function oo(l) {
    var t = Ne(l, 2);
    t !== null && at(t, l, 2);
  }
  function oc(l) {
    var t = kl();
    if (typeof l == "function") {
      var e = l;
      if (l = e(), Xe) {
        te(!0);
        try {
          e();
        } finally {
          te(!1);
        }
      }
    }
    return t.memoizedState = t.baseState = l, t.queue = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: Kt,
      lastRenderedState: l
    }, t;
  }
  function ro(l, t, e, a) {
    return l.baseState = e, fc(
      l,
      gl,
      typeof a == "function" ? a : Kt
    );
  }
  function E0(l, t, e, a, u) {
    if (dn(l)) throw Error(s(485));
    if (l = t.action, l !== null) {
      var n = {
        payload: u,
        action: l,
        next: null,
        isTransition: !0,
        status: "pending",
        value: null,
        reason: null,
        listeners: [],
        then: function(i) {
          n.listeners.push(i);
        }
      };
      m.T !== null ? e(!0) : n.isTransition = !1, a(n), e = t.pending, e === null ? (n.next = t.pending = n, yo(t, n)) : (n.next = e.next, t.pending = e.next = n);
    }
  }
  function yo(l, t) {
    var e = t.action, a = t.payload, u = l.state;
    if (t.isTransition) {
      var n = m.T, i = {};
      m.T = i;
      try {
        var c = e(u, a), o = m.S;
        o !== null && o(i, c), mo(l, t, c);
      } catch (g) {
        dc(l, t, g);
      } finally {
        n !== null && i.types !== null && (n.types = i.types), m.T = n;
      }
    } else
      try {
        n = e(u, a), mo(l, t, n);
      } catch (g) {
        dc(l, t, g);
      }
  }
  function mo(l, t, e) {
    e !== null && typeof e == "object" && typeof e.then == "function" ? e.then(
      function(a) {
        ho(l, t, a);
      },
      function(a) {
        return dc(l, t, a);
      }
    ) : ho(l, t, e);
  }
  function ho(l, t, e) {
    t.status = "fulfilled", t.value = e, vo(t), l.state = e, t = l.pending, t !== null && (e = t.next, e === t ? l.pending = null : (e = e.next, t.next = e, yo(l, e)));
  }
  function dc(l, t, e) {
    var a = l.pending;
    if (l.pending = null, a !== null) {
      a = a.next;
      do
        t.status = "rejected", t.reason = e, vo(t), t = t.next;
      while (t !== a);
    }
    l.action = null;
  }
  function vo(l) {
    l = l.listeners;
    for (var t = 0; t < l.length; t++) (0, l[t])();
  }
  function go(l, t) {
    return t;
  }
  function So(l, t) {
    if (ul) {
      var e = pl.formState;
      if (e !== null) {
        l: {
          var a = $;
          if (ul) {
            if (Tl) {
              t: {
                for (var u = Tl, n = zt; u.nodeType !== 8; ) {
                  if (!n) {
                    u = null;
                    break t;
                  }
                  if (u = At(
                    u.nextSibling
                  ), u === null) {
                    u = null;
                    break t;
                  }
                }
                n = u.data, u = n === "F!" || n === "F" ? u : null;
              }
              if (u) {
                Tl = At(
                  u.nextSibling
                ), a = u.data === "F!";
                break l;
              }
            }
            ie(a);
          }
          a = !1;
        }
        a && (t = e[0]);
      }
    }
    return e = kl(), e.memoizedState = e.baseState = t, a = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: go,
      lastRenderedState: t
    }, e.queue = a, e = qo.bind(
      null,
      $,
      a
    ), a.dispatch = e, a = oc(!1), n = gc.bind(
      null,
      $,
      !1,
      a.queue
    ), a = kl(), u = {
      state: t,
      dispatch: null,
      action: l,
      pending: null
    }, a.queue = u, e = E0.bind(
      null,
      $,
      u,
      n,
      e
    ), u.dispatch = e, a.memoizedState = l, [t, e, !1];
  }
  function bo(l) {
    var t = Ul();
    return po(t, gl, l);
  }
  function po(l, t, e) {
    if (t = fc(
      l,
      t,
      go
    )[0], l = fn(Kt)[0], typeof t == "object" && t !== null && typeof t.then == "function")
      try {
        var a = tu(t);
      } catch (i) {
        throw i === da ? Fu : i;
      }
    else a = t;
    t = Ul();
    var u = t.queue, n = u.dispatch;
    return e !== t.memoizedState && ($.flags |= 2048, va(
      9,
      { destroy: void 0 },
      _0.bind(null, u, e),
      null
    )), [a, n, l];
  }
  function _0(l, t) {
    l.action = t;
  }
  function zo(l) {
    var t = Ul(), e = gl;
    if (e !== null)
      return po(t, e, l);
    Ul(), t = t.memoizedState, e = Ul();
    var a = e.queue.dispatch;
    return e.memoizedState = l, [t, a, !1];
  }
  function va(l, t, e, a) {
    return l = { tag: l, create: e, deps: a, inst: t, next: null }, t = $.updateQueue, t === null && (t = nn(), $.updateQueue = t), e = t.lastEffect, e === null ? t.lastEffect = l.next = l : (a = e.next, e.next = l, l.next = a, t.lastEffect = l), l;
  }
  function To() {
    return Ul().memoizedState;
  }
  function sn(l, t, e, a) {
    var u = kl();
    $.flags |= l, u.memoizedState = va(
      1 | t,
      { destroy: void 0 },
      e,
      a === void 0 ? null : a
    );
  }
  function on(l, t, e, a) {
    var u = Ul();
    a = a === void 0 ? null : a;
    var n = u.memoizedState.inst;
    gl !== null && a !== null && ec(a, gl.memoizedState.deps) ? u.memoizedState = va(t, n, e, a) : ($.flags |= l, u.memoizedState = va(
      1 | t,
      n,
      e,
      a
    ));
  }
  function Ao(l, t) {
    sn(8390656, 8, l, t);
  }
  function rc(l, t) {
    on(2048, 8, l, t);
  }
  function O0(l) {
    $.flags |= 4;
    var t = $.updateQueue;
    if (t === null)
      t = nn(), $.updateQueue = t, t.events = [l];
    else {
      var e = t.events;
      e === null ? t.events = [l] : e.push(l);
    }
  }
  function Eo(l) {
    var t = Ul().memoizedState;
    return O0({ ref: t, nextImpl: l }), function() {
      if ((ol & 2) !== 0) throw Error(s(440));
      return t.impl.apply(void 0, arguments);
    };
  }
  function _o(l, t) {
    return on(4, 2, l, t);
  }
  function Oo(l, t) {
    return on(4, 4, l, t);
  }
  function Mo(l, t) {
    if (typeof t == "function") {
      l = l();
      var e = t(l);
      return function() {
        typeof e == "function" ? e() : t(null);
      };
    }
    if (t != null)
      return l = l(), t.current = l, function() {
        t.current = null;
      };
  }
  function Do(l, t, e) {
    e = e != null ? e.concat([l]) : null, on(4, 4, Mo.bind(null, t, l), e);
  }
  function yc() {
  }
  function xo(l, t) {
    var e = Ul();
    t = t === void 0 ? null : t;
    var a = e.memoizedState;
    return t !== null && ec(t, a[1]) ? a[0] : (e.memoizedState = [l, t], l);
  }
  function Uo(l, t) {
    var e = Ul();
    t = t === void 0 ? null : t;
    var a = e.memoizedState;
    if (t !== null && ec(t, a[1]))
      return a[0];
    if (a = l(), Xe) {
      te(!0);
      try {
        l();
      } finally {
        te(!1);
      }
    }
    return e.memoizedState = [a, t], a;
  }
  function mc(l, t, e) {
    return e === void 0 || (Vt & 1073741824) !== 0 && (tl & 261930) === 0 ? l.memoizedState = t : (l.memoizedState = e, l = Rd(), $.lanes |= l, he |= l, e);
  }
  function Ro(l, t, e, a) {
    return ct(e, t) ? e : ya.current !== null ? (l = mc(l, e, a), ct(l, t) || (Hl = !0), l) : (Vt & 42) === 0 || (Vt & 1073741824) !== 0 && (tl & 261930) === 0 ? (Hl = !0, l.memoizedState = e) : (l = Rd(), $.lanes |= l, he |= l, t);
  }
  function No(l, t, e, a, u) {
    var n = M.p;
    M.p = n !== 0 && 8 > n ? n : 8;
    var i = m.T, c = {};
    m.T = c, gc(l, !1, t, e);
    try {
      var o = u(), g = m.S;
      if (g !== null && g(c, o), o !== null && typeof o == "object" && typeof o.then == "function") {
        var T = z0(
          o,
          a
        );
        eu(
          l,
          t,
          T,
          yt(l)
        );
      } else
        eu(
          l,
          t,
          a,
          yt(l)
        );
    } catch (E) {
      eu(
        l,
        t,
        { then: function() {
        }, status: "rejected", reason: E },
        yt()
      );
    } finally {
      M.p = n, i !== null && c.types !== null && (i.types = c.types), m.T = i;
    }
  }
  function M0() {
  }
  function hc(l, t, e, a) {
    if (l.tag !== 5) throw Error(s(476));
    var u = jo(l).queue;
    No(
      l,
      u,
      t,
      G,
      e === null ? M0 : function() {
        return Ho(l), e(a);
      }
    );
  }
  function jo(l) {
    var t = l.memoizedState;
    if (t !== null) return t;
    t = {
      memoizedState: G,
      baseState: G,
      baseQueue: null,
      queue: {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: Kt,
        lastRenderedState: G
      },
      next: null
    };
    var e = {};
    return t.next = {
      memoizedState: e,
      baseState: e,
      baseQueue: null,
      queue: {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: Kt,
        lastRenderedState: e
      },
      next: null
    }, l.memoizedState = t, l = l.alternate, l !== null && (l.memoizedState = t), t;
  }
  function Ho(l) {
    var t = jo(l);
    t.next === null && (t = l.alternate.memoizedState), eu(
      l,
      t.next.queue,
      {},
      yt()
    );
  }
  function vc() {
    return Ll(bu);
  }
  function Co() {
    return Ul().memoizedState;
  }
  function Bo() {
    return Ul().memoizedState;
  }
  function D0(l) {
    for (var t = l.return; t !== null; ) {
      switch (t.tag) {
        case 24:
        case 3:
          var e = yt();
          l = se(e);
          var a = oe(t, l, e);
          a !== null && (at(a, t, e), Fa(a, t, e)), t = { cache: Ki() }, l.payload = t;
          return;
      }
      t = t.return;
    }
  }
  function x0(l, t, e) {
    var a = yt();
    e = {
      lane: a,
      revertLane: 0,
      gesture: null,
      action: e,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, dn(l) ? Yo(t, e) : (e = Hi(l, t, e, a), e !== null && (at(e, l, a), Qo(e, t, a)));
  }
  function qo(l, t, e) {
    var a = yt();
    eu(l, t, e, a);
  }
  function eu(l, t, e, a) {
    var u = {
      lane: a,
      revertLane: 0,
      gesture: null,
      action: e,
      hasEagerState: !1,
      eagerState: null,
      next: null
    };
    if (dn(l)) Yo(t, u);
    else {
      var n = l.alternate;
      if (l.lanes === 0 && (n === null || n.lanes === 0) && (n = t.lastRenderedReducer, n !== null))
        try {
          var i = t.lastRenderedState, c = n(i, e);
          if (u.hasEagerState = !0, u.eagerState = c, ct(c, i))
            return Vu(l, t, u, 0), pl === null && Lu(), !1;
        } catch {
        }
      if (e = Hi(l, t, u, a), e !== null)
        return at(e, l, a), Qo(e, t, a), !0;
    }
    return !1;
  }
  function gc(l, t, e, a) {
    if (a = {
      lane: 2,
      revertLane: Wc(),
      gesture: null,
      action: a,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, dn(l)) {
      if (t) throw Error(s(479));
    } else
      t = Hi(
        l,
        e,
        a,
        2
      ), t !== null && at(t, l, 2);
  }
  function dn(l) {
    var t = l.alternate;
    return l === $ || t !== null && t === $;
  }
  function Yo(l, t) {
    ma = an = !0;
    var e = l.pending;
    e === null ? t.next = t : (t.next = e.next, e.next = t), l.pending = t;
  }
  function Qo(l, t, e) {
    if ((e & 4194048) !== 0) {
      var a = t.lanes;
      a &= l.pendingLanes, e |= a, t.lanes = e, Lf(l, e);
    }
  }
  var au = {
    readContext: Ll,
    use: cn,
    useCallback: Ol,
    useContext: Ol,
    useEffect: Ol,
    useImperativeHandle: Ol,
    useLayoutEffect: Ol,
    useInsertionEffect: Ol,
    useMemo: Ol,
    useReducer: Ol,
    useRef: Ol,
    useState: Ol,
    useDebugValue: Ol,
    useDeferredValue: Ol,
    useTransition: Ol,
    useSyncExternalStore: Ol,
    useId: Ol,
    useHostTransitionStatus: Ol,
    useFormState: Ol,
    useActionState: Ol,
    useOptimistic: Ol,
    useMemoCache: Ol,
    useCacheRefresh: Ol
  };
  au.useEffectEvent = Ol;
  var Go = {
    readContext: Ll,
    use: cn,
    useCallback: function(l, t) {
      return kl().memoizedState = [
        l,
        t === void 0 ? null : t
      ], l;
    },
    useContext: Ll,
    useEffect: Ao,
    useImperativeHandle: function(l, t, e) {
      e = e != null ? e.concat([l]) : null, sn(
        4194308,
        4,
        Mo.bind(null, t, l),
        e
      );
    },
    useLayoutEffect: function(l, t) {
      return sn(4194308, 4, l, t);
    },
    useInsertionEffect: function(l, t) {
      sn(4, 2, l, t);
    },
    useMemo: function(l, t) {
      var e = kl();
      t = t === void 0 ? null : t;
      var a = l();
      if (Xe) {
        te(!0);
        try {
          l();
        } finally {
          te(!1);
        }
      }
      return e.memoizedState = [a, t], a;
    },
    useReducer: function(l, t, e) {
      var a = kl();
      if (e !== void 0) {
        var u = e(t);
        if (Xe) {
          te(!0);
          try {
            e(t);
          } finally {
            te(!1);
          }
        }
      } else u = t;
      return a.memoizedState = a.baseState = u, l = {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: l,
        lastRenderedState: u
      }, a.queue = l, l = l.dispatch = x0.bind(
        null,
        $,
        l
      ), [a.memoizedState, l];
    },
    useRef: function(l) {
      var t = kl();
      return l = { current: l }, t.memoizedState = l;
    },
    useState: function(l) {
      l = oc(l);
      var t = l.queue, e = qo.bind(null, $, t);
      return t.dispatch = e, [l.memoizedState, e];
    },
    useDebugValue: yc,
    useDeferredValue: function(l, t) {
      var e = kl();
      return mc(e, l, t);
    },
    useTransition: function() {
      var l = oc(!1);
      return l = No.bind(
        null,
        $,
        l.queue,
        !0,
        !1
      ), kl().memoizedState = l, [!1, l];
    },
    useSyncExternalStore: function(l, t, e) {
      var a = $, u = kl();
      if (ul) {
        if (e === void 0)
          throw Error(s(407));
        e = e();
      } else {
        if (e = t(), pl === null)
          throw Error(s(349));
        (tl & 127) !== 0 || io(a, t, e);
      }
      u.memoizedState = e;
      var n = { value: e, getSnapshot: t };
      return u.queue = n, Ao(fo.bind(null, a, n, l), [
        l
      ]), a.flags |= 2048, va(
        9,
        { destroy: void 0 },
        co.bind(
          null,
          a,
          n,
          e,
          t
        ),
        null
      ), e;
    },
    useId: function() {
      var l = kl(), t = pl.identifierPrefix;
      if (ul) {
        var e = jt, a = Nt;
        e = (a & ~(1 << 32 - it(a) - 1)).toString(32) + e, t = "_" + t + "R_" + e, e = un++, 0 < e && (t += "H" + e.toString(32)), t += "_";
      } else
        e = T0++, t = "_" + t + "r_" + e.toString(32) + "_";
      return l.memoizedState = t;
    },
    useHostTransitionStatus: vc,
    useFormState: So,
    useActionState: So,
    useOptimistic: function(l) {
      var t = kl();
      t.memoizedState = t.baseState = l;
      var e = {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: null,
        lastRenderedState: null
      };
      return t.queue = e, t = gc.bind(
        null,
        $,
        !0,
        e
      ), e.dispatch = t, [l, t];
    },
    useMemoCache: cc,
    useCacheRefresh: function() {
      return kl().memoizedState = D0.bind(
        null,
        $
      );
    },
    useEffectEvent: function(l) {
      var t = kl(), e = { impl: l };
      return t.memoizedState = e, function() {
        if ((ol & 2) !== 0)
          throw Error(s(440));
        return e.impl.apply(void 0, arguments);
      };
    }
  }, Sc = {
    readContext: Ll,
    use: cn,
    useCallback: xo,
    useContext: Ll,
    useEffect: rc,
    useImperativeHandle: Do,
    useInsertionEffect: _o,
    useLayoutEffect: Oo,
    useMemo: Uo,
    useReducer: fn,
    useRef: To,
    useState: function() {
      return fn(Kt);
    },
    useDebugValue: yc,
    useDeferredValue: function(l, t) {
      var e = Ul();
      return Ro(
        e,
        gl.memoizedState,
        l,
        t
      );
    },
    useTransition: function() {
      var l = fn(Kt)[0], t = Ul().memoizedState;
      return [
        typeof l == "boolean" ? l : tu(l),
        t
      ];
    },
    useSyncExternalStore: no,
    useId: Co,
    useHostTransitionStatus: vc,
    useFormState: bo,
    useActionState: bo,
    useOptimistic: function(l, t) {
      var e = Ul();
      return ro(e, gl, l, t);
    },
    useMemoCache: cc,
    useCacheRefresh: Bo
  };
  Sc.useEffectEvent = Eo;
  var Xo = {
    readContext: Ll,
    use: cn,
    useCallback: xo,
    useContext: Ll,
    useEffect: rc,
    useImperativeHandle: Do,
    useInsertionEffect: _o,
    useLayoutEffect: Oo,
    useMemo: Uo,
    useReducer: sc,
    useRef: To,
    useState: function() {
      return sc(Kt);
    },
    useDebugValue: yc,
    useDeferredValue: function(l, t) {
      var e = Ul();
      return gl === null ? mc(e, l, t) : Ro(
        e,
        gl.memoizedState,
        l,
        t
      );
    },
    useTransition: function() {
      var l = sc(Kt)[0], t = Ul().memoizedState;
      return [
        typeof l == "boolean" ? l : tu(l),
        t
      ];
    },
    useSyncExternalStore: no,
    useId: Co,
    useHostTransitionStatus: vc,
    useFormState: zo,
    useActionState: zo,
    useOptimistic: function(l, t) {
      var e = Ul();
      return gl !== null ? ro(e, gl, l, t) : (e.baseState = l, [l, e.queue.dispatch]);
    },
    useMemoCache: cc,
    useCacheRefresh: Bo
  };
  Xo.useEffectEvent = Eo;
  function bc(l, t, e, a) {
    t = l.memoizedState, e = e(a, t), e = e == null ? t : N({}, t, e), l.memoizedState = e, l.lanes === 0 && (l.updateQueue.baseState = e);
  }
  var pc = {
    enqueueSetState: function(l, t, e) {
      l = l._reactInternals;
      var a = yt(), u = se(a);
      u.payload = t, e != null && (u.callback = e), t = oe(l, u, a), t !== null && (at(t, l, a), Fa(t, l, a));
    },
    enqueueReplaceState: function(l, t, e) {
      l = l._reactInternals;
      var a = yt(), u = se(a);
      u.tag = 1, u.payload = t, e != null && (u.callback = e), t = oe(l, u, a), t !== null && (at(t, l, a), Fa(t, l, a));
    },
    enqueueForceUpdate: function(l, t) {
      l = l._reactInternals;
      var e = yt(), a = se(e);
      a.tag = 2, t != null && (a.callback = t), t = oe(l, a, e), t !== null && (at(t, l, e), Fa(t, l, e));
    }
  };
  function Zo(l, t, e, a, u, n, i) {
    return l = l.stateNode, typeof l.shouldComponentUpdate == "function" ? l.shouldComponentUpdate(a, n, i) : t.prototype && t.prototype.isPureReactComponent ? !La(e, a) || !La(u, n) : !0;
  }
  function Lo(l, t, e, a) {
    l = t.state, typeof t.componentWillReceiveProps == "function" && t.componentWillReceiveProps(e, a), typeof t.UNSAFE_componentWillReceiveProps == "function" && t.UNSAFE_componentWillReceiveProps(e, a), t.state !== l && pc.enqueueReplaceState(t, t.state, null);
  }
  function Ze(l, t) {
    var e = t;
    if ("ref" in t) {
      e = {};
      for (var a in t)
        a !== "ref" && (e[a] = t[a]);
    }
    if (l = l.defaultProps) {
      e === t && (e = N({}, e));
      for (var u in l)
        e[u] === void 0 && (e[u] = l[u]);
    }
    return e;
  }
  function Vo(l) {
    Zu(l);
  }
  function Ko(l) {
    console.error(l);
  }
  function Jo(l) {
    Zu(l);
  }
  function rn(l, t) {
    try {
      var e = l.onUncaughtError;
      e(t.value, { componentStack: t.stack });
    } catch (a) {
      setTimeout(function() {
        throw a;
      });
    }
  }
  function wo(l, t, e) {
    try {
      var a = l.onCaughtError;
      a(e.value, {
        componentStack: e.stack,
        errorBoundary: t.tag === 1 ? t.stateNode : null
      });
    } catch (u) {
      setTimeout(function() {
        throw u;
      });
    }
  }
  function zc(l, t, e) {
    return e = se(e), e.tag = 3, e.payload = { element: null }, e.callback = function() {
      rn(l, t);
    }, e;
  }
  function $o(l) {
    return l = se(l), l.tag = 3, l;
  }
  function Wo(l, t, e, a) {
    var u = e.type.getDerivedStateFromError;
    if (typeof u == "function") {
      var n = a.value;
      l.payload = function() {
        return u(n);
      }, l.callback = function() {
        wo(t, e, a);
      };
    }
    var i = e.stateNode;
    i !== null && typeof i.componentDidCatch == "function" && (l.callback = function() {
      wo(t, e, a), typeof u != "function" && (ve === null ? ve = /* @__PURE__ */ new Set([this]) : ve.add(this));
      var c = a.stack;
      this.componentDidCatch(a.value, {
        componentStack: c !== null ? c : ""
      });
    });
  }
  function U0(l, t, e, a, u) {
    if (e.flags |= 32768, a !== null && typeof a == "object" && typeof a.then == "function") {
      if (t = e.alternate, t !== null && fa(
        t,
        e,
        u,
        !0
      ), e = st.current, e !== null) {
        switch (e.tag) {
          case 31:
          case 13:
            return Tt === null ? En() : e.alternate === null && Ml === 0 && (Ml = 3), e.flags &= -257, e.flags |= 65536, e.lanes = u, a === Iu ? e.flags |= 16384 : (t = e.updateQueue, t === null ? e.updateQueue = /* @__PURE__ */ new Set([a]) : t.add(a), Jc(l, a, u)), !1;
          case 22:
            return e.flags |= 65536, a === Iu ? e.flags |= 16384 : (t = e.updateQueue, t === null ? (t = {
              transitions: null,
              markerInstances: null,
              retryQueue: /* @__PURE__ */ new Set([a])
            }, e.updateQueue = t) : (e = t.retryQueue, e === null ? t.retryQueue = /* @__PURE__ */ new Set([a]) : e.add(a)), Jc(l, a, u)), !1;
        }
        throw Error(s(435, e.tag));
      }
      return Jc(l, a, u), En(), !1;
    }
    if (ul)
      return t = st.current, t !== null ? ((t.flags & 65536) === 0 && (t.flags |= 256), t.flags |= 65536, t.lanes = u, a !== Gi && (l = Error(s(422), { cause: a }), Ja(St(l, e)))) : (a !== Gi && (t = Error(s(423), {
        cause: a
      }), Ja(
        St(t, e)
      )), l = l.current.alternate, l.flags |= 65536, u &= -u, l.lanes |= u, a = St(a, e), u = zc(
        l.stateNode,
        a,
        u
      ), Fi(l, u), Ml !== 4 && (Ml = 2)), !1;
    var n = Error(s(520), { cause: a });
    if (n = St(n, e), du === null ? du = [n] : du.push(n), Ml !== 4 && (Ml = 2), t === null) return !0;
    a = St(a, e), e = t;
    do {
      switch (e.tag) {
        case 3:
          return e.flags |= 65536, l = u & -u, e.lanes |= l, l = zc(e.stateNode, a, l), Fi(e, l), !1;
        case 1:
          if (t = e.type, n = e.stateNode, (e.flags & 128) === 0 && (typeof t.getDerivedStateFromError == "function" || n !== null && typeof n.componentDidCatch == "function" && (ve === null || !ve.has(n))))
            return e.flags |= 65536, u &= -u, e.lanes |= u, u = $o(u), Wo(
              u,
              l,
              e,
              a
            ), Fi(e, u), !1;
      }
      e = e.return;
    } while (e !== null);
    return !1;
  }
  var Tc = Error(s(461)), Hl = !1;
  function Vl(l, t, e, a) {
    t.child = l === null ? Is(t, null, e, a) : Ge(
      t,
      l.child,
      e,
      a
    );
  }
  function ko(l, t, e, a, u) {
    e = e.render;
    var n = t.ref;
    if ("ref" in a) {
      var i = {};
      for (var c in a)
        c !== "ref" && (i[c] = a[c]);
    } else i = a;
    return Be(t), a = ac(
      l,
      t,
      e,
      i,
      n,
      u
    ), c = uc(), l !== null && !Hl ? (nc(l, t, u), Jt(l, t, u)) : (ul && c && Yi(t), t.flags |= 1, Vl(l, t, a, u), t.child);
  }
  function Fo(l, t, e, a, u) {
    if (l === null) {
      var n = e.type;
      return typeof n == "function" && !Ci(n) && n.defaultProps === void 0 && e.compare === null ? (t.tag = 15, t.type = n, Io(
        l,
        t,
        n,
        a,
        u
      )) : (l = Ju(
        e.type,
        null,
        a,
        t,
        t.mode,
        u
      ), l.ref = t.ref, l.return = t, t.child = l);
    }
    if (n = l.child, !Uc(l, u)) {
      var i = n.memoizedProps;
      if (e = e.compare, e = e !== null ? e : La, e(i, a) && l.ref === t.ref)
        return Jt(l, t, u);
    }
    return t.flags |= 1, l = Gt(n, a), l.ref = t.ref, l.return = t, t.child = l;
  }
  function Io(l, t, e, a, u) {
    if (l !== null) {
      var n = l.memoizedProps;
      if (La(n, a) && l.ref === t.ref)
        if (Hl = !1, t.pendingProps = a = n, Uc(l, u))
          (l.flags & 131072) !== 0 && (Hl = !0);
        else
          return t.lanes = l.lanes, Jt(l, t, u);
    }
    return Ac(
      l,
      t,
      e,
      a,
      u
    );
  }
  function Po(l, t, e, a) {
    var u = a.children, n = l !== null ? l.memoizedState : null;
    if (l === null && t.stateNode === null && (t.stateNode = {
      _visibility: 1,
      _pendingMarkers: null,
      _retryCache: null,
      _transitions: null
    }), a.mode === "hidden") {
      if ((t.flags & 128) !== 0) {
        if (n = n !== null ? n.baseLanes | e : e, l !== null) {
          for (a = t.child = l.child, u = 0; a !== null; )
            u = u | a.lanes | a.childLanes, a = a.sibling;
          a = u & ~n;
        } else a = 0, t.child = null;
        return ld(
          l,
          t,
          n,
          e,
          a
        );
      }
      if ((e & 536870912) !== 0)
        t.memoizedState = { baseLanes: 0, cachePool: null }, l !== null && ku(
          t,
          n !== null ? n.cachePool : null
        ), n !== null ? to(t, n) : Pi(), eo(t);
      else
        return a = t.lanes = 536870912, ld(
          l,
          t,
          n !== null ? n.baseLanes | e : e,
          e,
          a
        );
    } else
      n !== null ? (ku(t, n.cachePool), to(t, n), re(), t.memoizedState = null) : (l !== null && ku(t, null), Pi(), re());
    return Vl(l, t, u, e), t.child;
  }
  function uu(l, t) {
    return l !== null && l.tag === 22 || t.stateNode !== null || (t.stateNode = {
      _visibility: 1,
      _pendingMarkers: null,
      _retryCache: null,
      _transitions: null
    }), t.sibling;
  }
  function ld(l, t, e, a, u) {
    var n = wi();
    return n = n === null ? null : { parent: Nl._currentValue, pool: n }, t.memoizedState = {
      baseLanes: e,
      cachePool: n
    }, l !== null && ku(t, null), Pi(), eo(t), l !== null && fa(l, t, a, !0), t.childLanes = u, null;
  }
  function yn(l, t) {
    return t = hn(
      { mode: t.mode, children: t.children },
      l.mode
    ), t.ref = l.ref, l.child = t, t.return = l, t;
  }
  function td(l, t, e) {
    return Ge(t, l.child, null, e), l = yn(t, t.pendingProps), l.flags |= 2, ot(t), t.memoizedState = null, l;
  }
  function R0(l, t, e) {
    var a = t.pendingProps, u = (t.flags & 128) !== 0;
    if (t.flags &= -129, l === null) {
      if (ul) {
        if (a.mode === "hidden")
          return l = yn(t, a), t.lanes = 536870912, uu(null, l);
        if (tc(t), (l = Tl) ? (l = yr(
          l,
          zt
        ), l = l !== null && l.data === "&" ? l : null, l !== null && (t.memoizedState = {
          dehydrated: l,
          treeContext: ue !== null ? { id: Nt, overflow: jt } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = qs(l), e.return = t, t.child = e, Zl = t, Tl = null)) : l = null, l === null) throw ie(t);
        return t.lanes = 536870912, null;
      }
      return yn(t, a);
    }
    var n = l.memoizedState;
    if (n !== null) {
      var i = n.dehydrated;
      if (tc(t), u)
        if (t.flags & 256)
          t.flags &= -257, t = td(
            l,
            t,
            e
          );
        else if (t.memoizedState !== null)
          t.child = l.child, t.flags |= 128, t = null;
        else throw Error(s(558));
      else if (Hl || fa(l, t, e, !1), u = (e & l.childLanes) !== 0, Hl || u) {
        if (a = pl, a !== null && (i = Vf(a, e), i !== 0 && i !== n.retryLane))
          throw n.retryLane = i, Ne(l, i), at(a, l, i), Tc;
        En(), t = td(
          l,
          t,
          e
        );
      } else
        l = n.treeContext, Tl = At(i.nextSibling), Zl = t, ul = !0, ne = null, zt = !1, l !== null && Gs(t, l), t = yn(t, a), t.flags |= 4096;
      return t;
    }
    return l = Gt(l.child, {
      mode: a.mode,
      children: a.children
    }), l.ref = t.ref, t.child = l, l.return = t, l;
  }
  function mn(l, t) {
    var e = t.ref;
    if (e === null)
      l !== null && l.ref !== null && (t.flags |= 4194816);
    else {
      if (typeof e != "function" && typeof e != "object")
        throw Error(s(284));
      (l === null || l.ref !== e) && (t.flags |= 4194816);
    }
  }
  function Ac(l, t, e, a, u) {
    return Be(t), e = ac(
      l,
      t,
      e,
      a,
      void 0,
      u
    ), a = uc(), l !== null && !Hl ? (nc(l, t, u), Jt(l, t, u)) : (ul && a && Yi(t), t.flags |= 1, Vl(l, t, e, u), t.child);
  }
  function ed(l, t, e, a, u, n) {
    return Be(t), t.updateQueue = null, e = uo(
      t,
      a,
      e,
      u
    ), ao(l), a = uc(), l !== null && !Hl ? (nc(l, t, n), Jt(l, t, n)) : (ul && a && Yi(t), t.flags |= 1, Vl(l, t, e, n), t.child);
  }
  function ad(l, t, e, a, u) {
    if (Be(t), t.stateNode === null) {
      var n = ua, i = e.contextType;
      typeof i == "object" && i !== null && (n = Ll(i)), n = new e(a, n), t.memoizedState = n.state !== null && n.state !== void 0 ? n.state : null, n.updater = pc, t.stateNode = n, n._reactInternals = t, n = t.stateNode, n.props = a, n.state = t.memoizedState, n.refs = {}, Wi(t), i = e.contextType, n.context = typeof i == "object" && i !== null ? Ll(i) : ua, n.state = t.memoizedState, i = e.getDerivedStateFromProps, typeof i == "function" && (bc(
        t,
        e,
        i,
        a
      ), n.state = t.memoizedState), typeof e.getDerivedStateFromProps == "function" || typeof n.getSnapshotBeforeUpdate == "function" || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (i = n.state, typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount(), i !== n.state && pc.enqueueReplaceState(n, n.state, null), Pa(t, a, n, u), Ia(), n.state = t.memoizedState), typeof n.componentDidMount == "function" && (t.flags |= 4194308), a = !0;
    } else if (l === null) {
      n = t.stateNode;
      var c = t.memoizedProps, o = Ze(e, c);
      n.props = o;
      var g = n.context, T = e.contextType;
      i = ua, typeof T == "object" && T !== null && (i = Ll(T));
      var E = e.getDerivedStateFromProps;
      T = typeof E == "function" || typeof n.getSnapshotBeforeUpdate == "function", c = t.pendingProps !== c, T || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (c || g !== i) && Lo(
        t,
        n,
        a,
        i
      ), fe = !1;
      var S = t.memoizedState;
      n.state = S, Pa(t, a, n, u), Ia(), g = t.memoizedState, c || S !== g || fe ? (typeof E == "function" && (bc(
        t,
        e,
        E,
        a
      ), g = t.memoizedState), (o = fe || Zo(
        t,
        e,
        o,
        a,
        S,
        g,
        i
      )) ? (T || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount()), typeof n.componentDidMount == "function" && (t.flags |= 4194308)) : (typeof n.componentDidMount == "function" && (t.flags |= 4194308), t.memoizedProps = a, t.memoizedState = g), n.props = a, n.state = g, n.context = i, a = o) : (typeof n.componentDidMount == "function" && (t.flags |= 4194308), a = !1);
    } else {
      n = t.stateNode, ki(l, t), i = t.memoizedProps, T = Ze(e, i), n.props = T, E = t.pendingProps, S = n.context, g = e.contextType, o = ua, typeof g == "object" && g !== null && (o = Ll(g)), c = e.getDerivedStateFromProps, (g = typeof c == "function" || typeof n.getSnapshotBeforeUpdate == "function") || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (i !== E || S !== o) && Lo(
        t,
        n,
        a,
        o
      ), fe = !1, S = t.memoizedState, n.state = S, Pa(t, a, n, u), Ia();
      var b = t.memoizedState;
      i !== E || S !== b || fe || l !== null && l.dependencies !== null && $u(l.dependencies) ? (typeof c == "function" && (bc(
        t,
        e,
        c,
        a
      ), b = t.memoizedState), (T = fe || Zo(
        t,
        e,
        T,
        a,
        S,
        b,
        o
      ) || l !== null && l.dependencies !== null && $u(l.dependencies)) ? (g || typeof n.UNSAFE_componentWillUpdate != "function" && typeof n.componentWillUpdate != "function" || (typeof n.componentWillUpdate == "function" && n.componentWillUpdate(a, b, o), typeof n.UNSAFE_componentWillUpdate == "function" && n.UNSAFE_componentWillUpdate(
        a,
        b,
        o
      )), typeof n.componentDidUpdate == "function" && (t.flags |= 4), typeof n.getSnapshotBeforeUpdate == "function" && (t.flags |= 1024)) : (typeof n.componentDidUpdate != "function" || i === l.memoizedProps && S === l.memoizedState || (t.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === l.memoizedProps && S === l.memoizedState || (t.flags |= 1024), t.memoizedProps = a, t.memoizedState = b), n.props = a, n.state = b, n.context = o, a = T) : (typeof n.componentDidUpdate != "function" || i === l.memoizedProps && S === l.memoizedState || (t.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === l.memoizedProps && S === l.memoizedState || (t.flags |= 1024), a = !1);
    }
    return n = a, mn(l, t), a = (t.flags & 128) !== 0, n || a ? (n = t.stateNode, e = a && typeof e.getDerivedStateFromError != "function" ? null : n.render(), t.flags |= 1, l !== null && a ? (t.child = Ge(
      t,
      l.child,
      null,
      u
    ), t.child = Ge(
      t,
      null,
      e,
      u
    )) : Vl(l, t, e, u), t.memoizedState = n.state, l = t.child) : l = Jt(
      l,
      t,
      u
    ), l;
  }
  function ud(l, t, e, a) {
    return He(), t.flags |= 256, Vl(l, t, e, a), t.child;
  }
  var Ec = {
    dehydrated: null,
    treeContext: null,
    retryLane: 0,
    hydrationErrors: null
  };
  function _c(l) {
    return { baseLanes: l, cachePool: Js() };
  }
  function Oc(l, t, e) {
    return l = l !== null ? l.childLanes & ~e : 0, t && (l |= rt), l;
  }
  function nd(l, t, e) {
    var a = t.pendingProps, u = !1, n = (t.flags & 128) !== 0, i;
    if ((i = n) || (i = l !== null && l.memoizedState === null ? !1 : (xl.current & 2) !== 0), i && (u = !0, t.flags &= -129), i = (t.flags & 32) !== 0, t.flags &= -33, l === null) {
      if (ul) {
        if (u ? de(t) : re(), (l = Tl) ? (l = yr(
          l,
          zt
        ), l = l !== null && l.data !== "&" ? l : null, l !== null && (t.memoizedState = {
          dehydrated: l,
          treeContext: ue !== null ? { id: Nt, overflow: jt } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = qs(l), e.return = t, t.child = e, Zl = t, Tl = null)) : l = null, l === null) throw ie(t);
        return sf(l) ? t.lanes = 32 : t.lanes = 536870912, null;
      }
      var c = a.children;
      return a = a.fallback, u ? (re(), u = t.mode, c = hn(
        { mode: "hidden", children: c },
        u
      ), a = je(
        a,
        u,
        e,
        null
      ), c.return = t, a.return = t, c.sibling = a, t.child = c, a = t.child, a.memoizedState = _c(e), a.childLanes = Oc(
        l,
        i,
        e
      ), t.memoizedState = Ec, uu(null, a)) : (de(t), Mc(t, c));
    }
    var o = l.memoizedState;
    if (o !== null && (c = o.dehydrated, c !== null)) {
      if (n)
        t.flags & 256 ? (de(t), t.flags &= -257, t = Dc(
          l,
          t,
          e
        )) : t.memoizedState !== null ? (re(), t.child = l.child, t.flags |= 128, t = null) : (re(), c = a.fallback, u = t.mode, a = hn(
          { mode: "visible", children: a.children },
          u
        ), c = je(
          c,
          u,
          e,
          null
        ), c.flags |= 2, a.return = t, c.return = t, a.sibling = c, t.child = a, Ge(
          t,
          l.child,
          null,
          e
        ), a = t.child, a.memoizedState = _c(e), a.childLanes = Oc(
          l,
          i,
          e
        ), t.memoizedState = Ec, t = uu(null, a));
      else if (de(t), sf(c)) {
        if (i = c.nextSibling && c.nextSibling.dataset, i) var g = i.dgst;
        i = g, a = Error(s(419)), a.stack = "", a.digest = i, Ja({ value: a, source: null, stack: null }), t = Dc(
          l,
          t,
          e
        );
      } else if (Hl || fa(l, t, e, !1), i = (e & l.childLanes) !== 0, Hl || i) {
        if (i = pl, i !== null && (a = Vf(i, e), a !== 0 && a !== o.retryLane))
          throw o.retryLane = a, Ne(l, a), at(i, l, a), Tc;
        ff(c) || En(), t = Dc(
          l,
          t,
          e
        );
      } else
        ff(c) ? (t.flags |= 192, t.child = l.child, t = null) : (l = o.treeContext, Tl = At(
          c.nextSibling
        ), Zl = t, ul = !0, ne = null, zt = !1, l !== null && Gs(t, l), t = Mc(
          t,
          a.children
        ), t.flags |= 4096);
      return t;
    }
    return u ? (re(), c = a.fallback, u = t.mode, o = l.child, g = o.sibling, a = Gt(o, {
      mode: "hidden",
      children: a.children
    }), a.subtreeFlags = o.subtreeFlags & 65011712, g !== null ? c = Gt(
      g,
      c
    ) : (c = je(
      c,
      u,
      e,
      null
    ), c.flags |= 2), c.return = t, a.return = t, a.sibling = c, t.child = a, uu(null, a), a = t.child, c = l.child.memoizedState, c === null ? c = _c(e) : (u = c.cachePool, u !== null ? (o = Nl._currentValue, u = u.parent !== o ? { parent: o, pool: o } : u) : u = Js(), c = {
      baseLanes: c.baseLanes | e,
      cachePool: u
    }), a.memoizedState = c, a.childLanes = Oc(
      l,
      i,
      e
    ), t.memoizedState = Ec, uu(l.child, a)) : (de(t), e = l.child, l = e.sibling, e = Gt(e, {
      mode: "visible",
      children: a.children
    }), e.return = t, e.sibling = null, l !== null && (i = t.deletions, i === null ? (t.deletions = [l], t.flags |= 16) : i.push(l)), t.child = e, t.memoizedState = null, e);
  }
  function Mc(l, t) {
    return t = hn(
      { mode: "visible", children: t },
      l.mode
    ), t.return = l, l.child = t;
  }
  function hn(l, t) {
    return l = ft(22, l, null, t), l.lanes = 0, l;
  }
  function Dc(l, t, e) {
    return Ge(t, l.child, null, e), l = Mc(
      t,
      t.pendingProps.children
    ), l.flags |= 2, t.memoizedState = null, l;
  }
  function id(l, t, e) {
    l.lanes |= t;
    var a = l.alternate;
    a !== null && (a.lanes |= t), Li(l.return, t, e);
  }
  function xc(l, t, e, a, u, n) {
    var i = l.memoizedState;
    i === null ? l.memoizedState = {
      isBackwards: t,
      rendering: null,
      renderingStartTime: 0,
      last: a,
      tail: e,
      tailMode: u,
      treeForkCount: n
    } : (i.isBackwards = t, i.rendering = null, i.renderingStartTime = 0, i.last = a, i.tail = e, i.tailMode = u, i.treeForkCount = n);
  }
  function cd(l, t, e) {
    var a = t.pendingProps, u = a.revealOrder, n = a.tail;
    a = a.children;
    var i = xl.current, c = (i & 2) !== 0;
    if (c ? (i = i & 1 | 2, t.flags |= 128) : i &= 1, R(xl, i), Vl(l, t, a, e), a = ul ? Ka : 0, !c && l !== null && (l.flags & 128) !== 0)
      l: for (l = t.child; l !== null; ) {
        if (l.tag === 13)
          l.memoizedState !== null && id(l, e, t);
        else if (l.tag === 19)
          id(l, e, t);
        else if (l.child !== null) {
          l.child.return = l, l = l.child;
          continue;
        }
        if (l === t) break l;
        for (; l.sibling === null; ) {
          if (l.return === null || l.return === t)
            break l;
          l = l.return;
        }
        l.sibling.return = l.return, l = l.sibling;
      }
    switch (u) {
      case "forwards":
        for (e = t.child, u = null; e !== null; )
          l = e.alternate, l !== null && en(l) === null && (u = e), e = e.sibling;
        e = u, e === null ? (u = t.child, t.child = null) : (u = e.sibling, e.sibling = null), xc(
          t,
          !1,
          u,
          e,
          n,
          a
        );
        break;
      case "backwards":
      case "unstable_legacy-backwards":
        for (e = null, u = t.child, t.child = null; u !== null; ) {
          if (l = u.alternate, l !== null && en(l) === null) {
            t.child = u;
            break;
          }
          l = u.sibling, u.sibling = e, e = u, u = l;
        }
        xc(
          t,
          !0,
          e,
          null,
          n,
          a
        );
        break;
      case "together":
        xc(
          t,
          !1,
          null,
          null,
          void 0,
          a
        );
        break;
      default:
        t.memoizedState = null;
    }
    return t.child;
  }
  function Jt(l, t, e) {
    if (l !== null && (t.dependencies = l.dependencies), he |= t.lanes, (e & t.childLanes) === 0)
      if (l !== null) {
        if (fa(
          l,
          t,
          e,
          !1
        ), (e & t.childLanes) === 0)
          return null;
      } else return null;
    if (l !== null && t.child !== l.child)
      throw Error(s(153));
    if (t.child !== null) {
      for (l = t.child, e = Gt(l, l.pendingProps), t.child = e, e.return = t; l.sibling !== null; )
        l = l.sibling, e = e.sibling = Gt(l, l.pendingProps), e.return = t;
      e.sibling = null;
    }
    return t.child;
  }
  function Uc(l, t) {
    return (l.lanes & t) !== 0 ? !0 : (l = l.dependencies, !!(l !== null && $u(l)));
  }
  function N0(l, t, e) {
    switch (t.tag) {
      case 3:
        Wl(t, t.stateNode.containerInfo), ce(t, Nl, l.memoizedState.cache), He();
        break;
      case 27:
      case 5:
        Ua(t);
        break;
      case 4:
        Wl(t, t.stateNode.containerInfo);
        break;
      case 10:
        ce(
          t,
          t.type,
          t.memoizedProps.value
        );
        break;
      case 31:
        if (t.memoizedState !== null)
          return t.flags |= 128, tc(t), null;
        break;
      case 13:
        var a = t.memoizedState;
        if (a !== null)
          return a.dehydrated !== null ? (de(t), t.flags |= 128, null) : (e & t.child.childLanes) !== 0 ? nd(l, t, e) : (de(t), l = Jt(
            l,
            t,
            e
          ), l !== null ? l.sibling : null);
        de(t);
        break;
      case 19:
        var u = (l.flags & 128) !== 0;
        if (a = (e & t.childLanes) !== 0, a || (fa(
          l,
          t,
          e,
          !1
        ), a = (e & t.childLanes) !== 0), u) {
          if (a)
            return cd(
              l,
              t,
              e
            );
          t.flags |= 128;
        }
        if (u = t.memoizedState, u !== null && (u.rendering = null, u.tail = null, u.lastEffect = null), R(xl, xl.current), a) break;
        return null;
      case 22:
        return t.lanes = 0, Po(
          l,
          t,
          e,
          t.pendingProps
        );
      case 24:
        ce(t, Nl, l.memoizedState.cache);
    }
    return Jt(l, t, e);
  }
  function fd(l, t, e) {
    if (l !== null)
      if (l.memoizedProps !== t.pendingProps)
        Hl = !0;
      else {
        if (!Uc(l, e) && (t.flags & 128) === 0)
          return Hl = !1, N0(
            l,
            t,
            e
          );
        Hl = (l.flags & 131072) !== 0;
      }
    else
      Hl = !1, ul && (t.flags & 1048576) !== 0 && Qs(t, Ka, t.index);
    switch (t.lanes = 0, t.tag) {
      case 16:
        l: {
          var a = t.pendingProps;
          if (l = Ye(t.elementType), t.type = l, typeof l == "function")
            Ci(l) ? (a = Ze(l, a), t.tag = 1, t = ad(
              null,
              t,
              l,
              a,
              e
            )) : (t.tag = 0, t = Ac(
              null,
              t,
              l,
              a,
              e
            ));
          else {
            if (l != null) {
              var u = l.$$typeof;
              if (u === k) {
                t.tag = 11, t = ko(
                  null,
                  t,
                  l,
                  a,
                  e
                );
                break l;
              } else if (u === V) {
                t.tag = 14, t = Fo(
                  null,
                  t,
                  l,
                  a,
                  e
                );
                break l;
              }
            }
            throw t = Ot(l) || l, Error(s(306, t, ""));
          }
        }
        return t;
      case 0:
        return Ac(
          l,
          t,
          t.type,
          t.pendingProps,
          e
        );
      case 1:
        return a = t.type, u = Ze(
          a,
          t.pendingProps
        ), ad(
          l,
          t,
          a,
          u,
          e
        );
      case 3:
        l: {
          if (Wl(
            t,
            t.stateNode.containerInfo
          ), l === null) throw Error(s(387));
          a = t.pendingProps;
          var n = t.memoizedState;
          u = n.element, ki(l, t), Pa(t, a, null, e);
          var i = t.memoizedState;
          if (a = i.cache, ce(t, Nl, a), a !== n.cache && Vi(
            t,
            [Nl],
            e,
            !0
          ), Ia(), a = i.element, n.isDehydrated)
            if (n = {
              element: a,
              isDehydrated: !1,
              cache: i.cache
            }, t.updateQueue.baseState = n, t.memoizedState = n, t.flags & 256) {
              t = ud(
                l,
                t,
                a,
                e
              );
              break l;
            } else if (a !== u) {
              u = St(
                Error(s(424)),
                t
              ), Ja(u), t = ud(
                l,
                t,
                a,
                e
              );
              break l;
            } else
              for (l = t.stateNode.containerInfo, l.nodeType === 9 ? l = l.body : l = l.nodeName === "HTML" ? l.ownerDocument.body : l, Tl = At(l.firstChild), Zl = t, ul = !0, ne = null, zt = !0, e = Is(
                t,
                null,
                a,
                e
              ), t.child = e; e; )
                e.flags = e.flags & -3 | 4096, e = e.sibling;
          else {
            if (He(), a === u) {
              t = Jt(
                l,
                t,
                e
              );
              break l;
            }
            Vl(l, t, a, e);
          }
          t = t.child;
        }
        return t;
      case 26:
        return mn(l, t), l === null ? (e = br(
          t.type,
          null,
          t.pendingProps,
          null
        )) ? t.memoizedState = e : ul || (e = t.type, l = t.pendingProps, a = Rn(
          I.current
        ).createElement(e), a[Xl] = t, a[Fl] = l, Kl(a, e, l), Ql(a), t.stateNode = a) : t.memoizedState = br(
          t.type,
          l.memoizedProps,
          t.pendingProps,
          l.memoizedState
        ), null;
      case 27:
        return Ua(t), l === null && ul && (a = t.stateNode = vr(
          t.type,
          t.pendingProps,
          I.current
        ), Zl = t, zt = !0, u = Tl, pe(t.type) ? (of = u, Tl = At(a.firstChild)) : Tl = u), Vl(
          l,
          t,
          t.pendingProps.children,
          e
        ), mn(l, t), l === null && (t.flags |= 4194304), t.child;
      case 5:
        return l === null && ul && ((u = a = Tl) && (a = fm(
          a,
          t.type,
          t.pendingProps,
          zt
        ), a !== null ? (t.stateNode = a, Zl = t, Tl = At(a.firstChild), zt = !1, u = !0) : u = !1), u || ie(t)), Ua(t), u = t.type, n = t.pendingProps, i = l !== null ? l.memoizedProps : null, a = n.children, uf(u, n) ? a = null : i !== null && uf(u, i) && (t.flags |= 32), t.memoizedState !== null && (u = ac(
          l,
          t,
          A0,
          null,
          null,
          e
        ), bu._currentValue = u), mn(l, t), Vl(l, t, a, e), t.child;
      case 6:
        return l === null && ul && ((l = e = Tl) && (e = sm(
          e,
          t.pendingProps,
          zt
        ), e !== null ? (t.stateNode = e, Zl = t, Tl = null, l = !0) : l = !1), l || ie(t)), null;
      case 13:
        return nd(l, t, e);
      case 4:
        return Wl(
          t,
          t.stateNode.containerInfo
        ), a = t.pendingProps, l === null ? t.child = Ge(
          t,
          null,
          a,
          e
        ) : Vl(l, t, a, e), t.child;
      case 11:
        return ko(
          l,
          t,
          t.type,
          t.pendingProps,
          e
        );
      case 7:
        return Vl(
          l,
          t,
          t.pendingProps,
          e
        ), t.child;
      case 8:
        return Vl(
          l,
          t,
          t.pendingProps.children,
          e
        ), t.child;
      case 12:
        return Vl(
          l,
          t,
          t.pendingProps.children,
          e
        ), t.child;
      case 10:
        return a = t.pendingProps, ce(t, t.type, a.value), Vl(l, t, a.children, e), t.child;
      case 9:
        return u = t.type._context, a = t.pendingProps.children, Be(t), u = Ll(u), a = a(u), t.flags |= 1, Vl(l, t, a, e), t.child;
      case 14:
        return Fo(
          l,
          t,
          t.type,
          t.pendingProps,
          e
        );
      case 15:
        return Io(
          l,
          t,
          t.type,
          t.pendingProps,
          e
        );
      case 19:
        return cd(l, t, e);
      case 31:
        return R0(l, t, e);
      case 22:
        return Po(
          l,
          t,
          e,
          t.pendingProps
        );
      case 24:
        return Be(t), a = Ll(Nl), l === null ? (u = wi(), u === null && (u = pl, n = Ki(), u.pooledCache = n, n.refCount++, n !== null && (u.pooledCacheLanes |= e), u = n), t.memoizedState = { parent: a, cache: u }, Wi(t), ce(t, Nl, u)) : ((l.lanes & e) !== 0 && (ki(l, t), Pa(t, null, null, e), Ia()), u = l.memoizedState, n = t.memoizedState, u.parent !== a ? (u = { parent: a, cache: a }, t.memoizedState = u, t.lanes === 0 && (t.memoizedState = t.updateQueue.baseState = u), ce(t, Nl, a)) : (a = n.cache, ce(t, Nl, a), a !== u.cache && Vi(
          t,
          [Nl],
          e,
          !0
        ))), Vl(
          l,
          t,
          t.pendingProps.children,
          e
        ), t.child;
      case 29:
        throw t.pendingProps;
    }
    throw Error(s(156, t.tag));
  }
  function wt(l) {
    l.flags |= 4;
  }
  function Rc(l, t, e, a, u) {
    if ((t = (l.mode & 32) !== 0) && (t = !1), t) {
      if (l.flags |= 16777216, (u & 335544128) === u)
        if (l.stateNode.complete) l.flags |= 8192;
        else if (Cd()) l.flags |= 8192;
        else
          throw Qe = Iu, $i;
    } else l.flags &= -16777217;
  }
  function sd(l, t) {
    if (t.type !== "stylesheet" || (t.state.loading & 4) !== 0)
      l.flags &= -16777217;
    else if (l.flags |= 16777216, !Er(t))
      if (Cd()) l.flags |= 8192;
      else
        throw Qe = Iu, $i;
  }
  function vn(l, t) {
    t !== null && (l.flags |= 4), l.flags & 16384 && (t = l.tag !== 22 ? Xf() : 536870912, l.lanes |= t, pa |= t);
  }
  function nu(l, t) {
    if (!ul)
      switch (l.tailMode) {
        case "hidden":
          t = l.tail;
          for (var e = null; t !== null; )
            t.alternate !== null && (e = t), t = t.sibling;
          e === null ? l.tail = null : e.sibling = null;
          break;
        case "collapsed":
          e = l.tail;
          for (var a = null; e !== null; )
            e.alternate !== null && (a = e), e = e.sibling;
          a === null ? t || l.tail === null ? l.tail = null : l.tail.sibling = null : a.sibling = null;
      }
  }
  function Al(l) {
    var t = l.alternate !== null && l.alternate.child === l.child, e = 0, a = 0;
    if (t)
      for (var u = l.child; u !== null; )
        e |= u.lanes | u.childLanes, a |= u.subtreeFlags & 65011712, a |= u.flags & 65011712, u.return = l, u = u.sibling;
    else
      for (u = l.child; u !== null; )
        e |= u.lanes | u.childLanes, a |= u.subtreeFlags, a |= u.flags, u.return = l, u = u.sibling;
    return l.subtreeFlags |= a, l.childLanes = e, t;
  }
  function j0(l, t, e) {
    var a = t.pendingProps;
    switch (Qi(t), t.tag) {
      case 16:
      case 15:
      case 0:
      case 11:
      case 7:
      case 8:
      case 12:
      case 9:
      case 14:
        return Al(t), null;
      case 1:
        return Al(t), null;
      case 3:
        return e = t.stateNode, a = null, l !== null && (a = l.memoizedState.cache), t.memoizedState.cache !== a && (t.flags |= 2048), Lt(Nl), Dl(), e.pendingContext && (e.context = e.pendingContext, e.pendingContext = null), (l === null || l.child === null) && (ca(t) ? wt(t) : l === null || l.memoizedState.isDehydrated && (t.flags & 256) === 0 || (t.flags |= 1024, Xi())), Al(t), null;
      case 26:
        var u = t.type, n = t.memoizedState;
        return l === null ? (wt(t), n !== null ? (Al(t), sd(t, n)) : (Al(t), Rc(
          t,
          u,
          null,
          a,
          e
        ))) : n ? n !== l.memoizedState ? (wt(t), Al(t), sd(t, n)) : (Al(t), t.flags &= -16777217) : (l = l.memoizedProps, l !== a && wt(t), Al(t), Rc(
          t,
          u,
          l,
          a,
          e
        )), null;
      case 27:
        if (Ou(t), e = I.current, u = t.type, l !== null && t.stateNode != null)
          l.memoizedProps !== a && wt(t);
        else {
          if (!a) {
            if (t.stateNode === null)
              throw Error(s(166));
            return Al(t), null;
          }
          l = B.current, ca(t) ? Xs(t) : (l = vr(u, a, e), t.stateNode = l, wt(t));
        }
        return Al(t), null;
      case 5:
        if (Ou(t), u = t.type, l !== null && t.stateNode != null)
          l.memoizedProps !== a && wt(t);
        else {
          if (!a) {
            if (t.stateNode === null)
              throw Error(s(166));
            return Al(t), null;
          }
          if (n = B.current, ca(t))
            Xs(t);
          else {
            var i = Rn(
              I.current
            );
            switch (n) {
              case 1:
                n = i.createElementNS(
                  "http://www.w3.org/2000/svg",
                  u
                );
                break;
              case 2:
                n = i.createElementNS(
                  "http://www.w3.org/1998/Math/MathML",
                  u
                );
                break;
              default:
                switch (u) {
                  case "svg":
                    n = i.createElementNS(
                      "http://www.w3.org/2000/svg",
                      u
                    );
                    break;
                  case "math":
                    n = i.createElementNS(
                      "http://www.w3.org/1998/Math/MathML",
                      u
                    );
                    break;
                  case "script":
                    n = i.createElement("div"), n.innerHTML = "<script><\/script>", n = n.removeChild(
                      n.firstChild
                    );
                    break;
                  case "select":
                    n = typeof a.is == "string" ? i.createElement("select", {
                      is: a.is
                    }) : i.createElement("select"), a.multiple ? n.multiple = !0 : a.size && (n.size = a.size);
                    break;
                  default:
                    n = typeof a.is == "string" ? i.createElement(u, { is: a.is }) : i.createElement(u);
                }
            }
            n[Xl] = t, n[Fl] = a;
            l: for (i = t.child; i !== null; ) {
              if (i.tag === 5 || i.tag === 6)
                n.appendChild(i.stateNode);
              else if (i.tag !== 4 && i.tag !== 27 && i.child !== null) {
                i.child.return = i, i = i.child;
                continue;
              }
              if (i === t) break l;
              for (; i.sibling === null; ) {
                if (i.return === null || i.return === t)
                  break l;
                i = i.return;
              }
              i.sibling.return = i.return, i = i.sibling;
            }
            t.stateNode = n;
            l: switch (Kl(n, u, a), u) {
              case "button":
              case "input":
              case "select":
              case "textarea":
                a = !!a.autoFocus;
                break l;
              case "img":
                a = !0;
                break l;
              default:
                a = !1;
            }
            a && wt(t);
          }
        }
        return Al(t), Rc(
          t,
          t.type,
          l === null ? null : l.memoizedProps,
          t.pendingProps,
          e
        ), null;
      case 6:
        if (l && t.stateNode != null)
          l.memoizedProps !== a && wt(t);
        else {
          if (typeof a != "string" && t.stateNode === null)
            throw Error(s(166));
          if (l = I.current, ca(t)) {
            if (l = t.stateNode, e = t.memoizedProps, a = null, u = Zl, u !== null)
              switch (u.tag) {
                case 27:
                case 5:
                  a = u.memoizedProps;
              }
            l[Xl] = t, l = !!(l.nodeValue === e || a !== null && a.suppressHydrationWarning === !0 || nr(l.nodeValue, e)), l || ie(t, !0);
          } else
            l = Rn(l).createTextNode(
              a
            ), l[Xl] = t, t.stateNode = l;
        }
        return Al(t), null;
      case 31:
        if (e = t.memoizedState, l === null || l.memoizedState !== null) {
          if (a = ca(t), e !== null) {
            if (l === null) {
              if (!a) throw Error(s(318));
              if (l = t.memoizedState, l = l !== null ? l.dehydrated : null, !l) throw Error(s(557));
              l[Xl] = t;
            } else
              He(), (t.flags & 128) === 0 && (t.memoizedState = null), t.flags |= 4;
            Al(t), l = !1;
          } else
            e = Xi(), l !== null && l.memoizedState !== null && (l.memoizedState.hydrationErrors = e), l = !0;
          if (!l)
            return t.flags & 256 ? (ot(t), t) : (ot(t), null);
          if ((t.flags & 128) !== 0)
            throw Error(s(558));
        }
        return Al(t), null;
      case 13:
        if (a = t.memoizedState, l === null || l.memoizedState !== null && l.memoizedState.dehydrated !== null) {
          if (u = ca(t), a !== null && a.dehydrated !== null) {
            if (l === null) {
              if (!u) throw Error(s(318));
              if (u = t.memoizedState, u = u !== null ? u.dehydrated : null, !u) throw Error(s(317));
              u[Xl] = t;
            } else
              He(), (t.flags & 128) === 0 && (t.memoizedState = null), t.flags |= 4;
            Al(t), u = !1;
          } else
            u = Xi(), l !== null && l.memoizedState !== null && (l.memoizedState.hydrationErrors = u), u = !0;
          if (!u)
            return t.flags & 256 ? (ot(t), t) : (ot(t), null);
        }
        return ot(t), (t.flags & 128) !== 0 ? (t.lanes = e, t) : (e = a !== null, l = l !== null && l.memoizedState !== null, e && (a = t.child, u = null, a.alternate !== null && a.alternate.memoizedState !== null && a.alternate.memoizedState.cachePool !== null && (u = a.alternate.memoizedState.cachePool.pool), n = null, a.memoizedState !== null && a.memoizedState.cachePool !== null && (n = a.memoizedState.cachePool.pool), n !== u && (a.flags |= 2048)), e !== l && e && (t.child.flags |= 8192), vn(t, t.updateQueue), Al(t), null);
      case 4:
        return Dl(), l === null && Pc(t.stateNode.containerInfo), Al(t), null;
      case 10:
        return Lt(t.type), Al(t), null;
      case 19:
        if (_(xl), a = t.memoizedState, a === null) return Al(t), null;
        if (u = (t.flags & 128) !== 0, n = a.rendering, n === null)
          if (u) nu(a, !1);
          else {
            if (Ml !== 0 || l !== null && (l.flags & 128) !== 0)
              for (l = t.child; l !== null; ) {
                if (n = en(l), n !== null) {
                  for (t.flags |= 128, nu(a, !1), l = n.updateQueue, t.updateQueue = l, vn(t, l), t.subtreeFlags = 0, l = e, e = t.child; e !== null; )
                    Bs(e, l), e = e.sibling;
                  return R(
                    xl,
                    xl.current & 1 | 2
                  ), ul && Xt(t, a.treeForkCount), t.child;
                }
                l = l.sibling;
              }
            a.tail !== null && ut() > zn && (t.flags |= 128, u = !0, nu(a, !1), t.lanes = 4194304);
          }
        else {
          if (!u)
            if (l = en(n), l !== null) {
              if (t.flags |= 128, u = !0, l = l.updateQueue, t.updateQueue = l, vn(t, l), nu(a, !0), a.tail === null && a.tailMode === "hidden" && !n.alternate && !ul)
                return Al(t), null;
            } else
              2 * ut() - a.renderingStartTime > zn && e !== 536870912 && (t.flags |= 128, u = !0, nu(a, !1), t.lanes = 4194304);
          a.isBackwards ? (n.sibling = t.child, t.child = n) : (l = a.last, l !== null ? l.sibling = n : t.child = n, a.last = n);
        }
        return a.tail !== null ? (l = a.tail, a.rendering = l, a.tail = l.sibling, a.renderingStartTime = ut(), l.sibling = null, e = xl.current, R(
          xl,
          u ? e & 1 | 2 : e & 1
        ), ul && Xt(t, a.treeForkCount), l) : (Al(t), null);
      case 22:
      case 23:
        return ot(t), lc(), a = t.memoizedState !== null, l !== null ? l.memoizedState !== null !== a && (t.flags |= 8192) : a && (t.flags |= 8192), a ? (e & 536870912) !== 0 && (t.flags & 128) === 0 && (Al(t), t.subtreeFlags & 6 && (t.flags |= 8192)) : Al(t), e = t.updateQueue, e !== null && vn(t, e.retryQueue), e = null, l !== null && l.memoizedState !== null && l.memoizedState.cachePool !== null && (e = l.memoizedState.cachePool.pool), a = null, t.memoizedState !== null && t.memoizedState.cachePool !== null && (a = t.memoizedState.cachePool.pool), a !== e && (t.flags |= 2048), l !== null && _(qe), null;
      case 24:
        return e = null, l !== null && (e = l.memoizedState.cache), t.memoizedState.cache !== e && (t.flags |= 2048), Lt(Nl), Al(t), null;
      case 25:
        return null;
      case 30:
        return null;
    }
    throw Error(s(156, t.tag));
  }
  function H0(l, t) {
    switch (Qi(t), t.tag) {
      case 1:
        return l = t.flags, l & 65536 ? (t.flags = l & -65537 | 128, t) : null;
      case 3:
        return Lt(Nl), Dl(), l = t.flags, (l & 65536) !== 0 && (l & 128) === 0 ? (t.flags = l & -65537 | 128, t) : null;
      case 26:
      case 27:
      case 5:
        return Ou(t), null;
      case 31:
        if (t.memoizedState !== null) {
          if (ot(t), t.alternate === null)
            throw Error(s(340));
          He();
        }
        return l = t.flags, l & 65536 ? (t.flags = l & -65537 | 128, t) : null;
      case 13:
        if (ot(t), l = t.memoizedState, l !== null && l.dehydrated !== null) {
          if (t.alternate === null)
            throw Error(s(340));
          He();
        }
        return l = t.flags, l & 65536 ? (t.flags = l & -65537 | 128, t) : null;
      case 19:
        return _(xl), null;
      case 4:
        return Dl(), null;
      case 10:
        return Lt(t.type), null;
      case 22:
      case 23:
        return ot(t), lc(), l !== null && _(qe), l = t.flags, l & 65536 ? (t.flags = l & -65537 | 128, t) : null;
      case 24:
        return Lt(Nl), null;
      case 25:
        return null;
      default:
        return null;
    }
  }
  function od(l, t) {
    switch (Qi(t), t.tag) {
      case 3:
        Lt(Nl), Dl();
        break;
      case 26:
      case 27:
      case 5:
        Ou(t);
        break;
      case 4:
        Dl();
        break;
      case 31:
        t.memoizedState !== null && ot(t);
        break;
      case 13:
        ot(t);
        break;
      case 19:
        _(xl);
        break;
      case 10:
        Lt(t.type);
        break;
      case 22:
      case 23:
        ot(t), lc(), l !== null && _(qe);
        break;
      case 24:
        Lt(Nl);
    }
  }
  function iu(l, t) {
    try {
      var e = t.updateQueue, a = e !== null ? e.lastEffect : null;
      if (a !== null) {
        var u = a.next;
        e = u;
        do {
          if ((e.tag & l) === l) {
            a = void 0;
            var n = e.create, i = e.inst;
            a = n(), i.destroy = a;
          }
          e = e.next;
        } while (e !== u);
      }
    } catch (c) {
      ml(t, t.return, c);
    }
  }
  function ye(l, t, e) {
    try {
      var a = t.updateQueue, u = a !== null ? a.lastEffect : null;
      if (u !== null) {
        var n = u.next;
        a = n;
        do {
          if ((a.tag & l) === l) {
            var i = a.inst, c = i.destroy;
            if (c !== void 0) {
              i.destroy = void 0, u = t;
              var o = e, g = c;
              try {
                g();
              } catch (T) {
                ml(
                  u,
                  o,
                  T
                );
              }
            }
          }
          a = a.next;
        } while (a !== n);
      }
    } catch (T) {
      ml(t, t.return, T);
    }
  }
  function dd(l) {
    var t = l.updateQueue;
    if (t !== null) {
      var e = l.stateNode;
      try {
        lo(t, e);
      } catch (a) {
        ml(l, l.return, a);
      }
    }
  }
  function rd(l, t, e) {
    e.props = Ze(
      l.type,
      l.memoizedProps
    ), e.state = l.memoizedState;
    try {
      e.componentWillUnmount();
    } catch (a) {
      ml(l, t, a);
    }
  }
  function cu(l, t) {
    try {
      var e = l.ref;
      if (e !== null) {
        switch (l.tag) {
          case 26:
          case 27:
          case 5:
            var a = l.stateNode;
            break;
          case 30:
            a = l.stateNode;
            break;
          default:
            a = l.stateNode;
        }
        typeof e == "function" ? l.refCleanup = e(a) : e.current = a;
      }
    } catch (u) {
      ml(l, t, u);
    }
  }
  function Ht(l, t) {
    var e = l.ref, a = l.refCleanup;
    if (e !== null)
      if (typeof a == "function")
        try {
          a();
        } catch (u) {
          ml(l, t, u);
        } finally {
          l.refCleanup = null, l = l.alternate, l != null && (l.refCleanup = null);
        }
      else if (typeof e == "function")
        try {
          e(null);
        } catch (u) {
          ml(l, t, u);
        }
      else e.current = null;
  }
  function yd(l) {
    var t = l.type, e = l.memoizedProps, a = l.stateNode;
    try {
      l: switch (t) {
        case "button":
        case "input":
        case "select":
        case "textarea":
          e.autoFocus && a.focus();
          break l;
        case "img":
          e.src ? a.src = e.src : e.srcSet && (a.srcset = e.srcSet);
      }
    } catch (u) {
      ml(l, l.return, u);
    }
  }
  function Nc(l, t, e) {
    try {
      var a = l.stateNode;
      em(a, l.type, e, t), a[Fl] = t;
    } catch (u) {
      ml(l, l.return, u);
    }
  }
  function md(l) {
    return l.tag === 5 || l.tag === 3 || l.tag === 26 || l.tag === 27 && pe(l.type) || l.tag === 4;
  }
  function jc(l) {
    l: for (; ; ) {
      for (; l.sibling === null; ) {
        if (l.return === null || md(l.return)) return null;
        l = l.return;
      }
      for (l.sibling.return = l.return, l = l.sibling; l.tag !== 5 && l.tag !== 6 && l.tag !== 18; ) {
        if (l.tag === 27 && pe(l.type) || l.flags & 2 || l.child === null || l.tag === 4) continue l;
        l.child.return = l, l = l.child;
      }
      if (!(l.flags & 2)) return l.stateNode;
    }
  }
  function Hc(l, t, e) {
    var a = l.tag;
    if (a === 5 || a === 6)
      l = l.stateNode, t ? (e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e).insertBefore(l, t) : (t = e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e, t.appendChild(l), e = e._reactRootContainer, e != null || t.onclick !== null || (t.onclick = Yt));
    else if (a !== 4 && (a === 27 && pe(l.type) && (e = l.stateNode, t = null), l = l.child, l !== null))
      for (Hc(l, t, e), l = l.sibling; l !== null; )
        Hc(l, t, e), l = l.sibling;
  }
  function gn(l, t, e) {
    var a = l.tag;
    if (a === 5 || a === 6)
      l = l.stateNode, t ? e.insertBefore(l, t) : e.appendChild(l);
    else if (a !== 4 && (a === 27 && pe(l.type) && (e = l.stateNode), l = l.child, l !== null))
      for (gn(l, t, e), l = l.sibling; l !== null; )
        gn(l, t, e), l = l.sibling;
  }
  function hd(l) {
    var t = l.stateNode, e = l.memoizedProps;
    try {
      for (var a = l.type, u = t.attributes; u.length; )
        t.removeAttributeNode(u[0]);
      Kl(t, a, e), t[Xl] = l, t[Fl] = e;
    } catch (n) {
      ml(l, l.return, n);
    }
  }
  var $t = !1, Cl = !1, Cc = !1, vd = typeof WeakSet == "function" ? WeakSet : Set, Gl = null;
  function C0(l, t) {
    if (l = l.containerInfo, ef = Yn, l = Ms(l), Di(l)) {
      if ("selectionStart" in l)
        var e = {
          start: l.selectionStart,
          end: l.selectionEnd
        };
      else
        l: {
          e = (e = l.ownerDocument) && e.defaultView || window;
          var a = e.getSelection && e.getSelection();
          if (a && a.rangeCount !== 0) {
            e = a.anchorNode;
            var u = a.anchorOffset, n = a.focusNode;
            a = a.focusOffset;
            try {
              e.nodeType, n.nodeType;
            } catch {
              e = null;
              break l;
            }
            var i = 0, c = -1, o = -1, g = 0, T = 0, E = l, S = null;
            t: for (; ; ) {
              for (var b; E !== e || u !== 0 && E.nodeType !== 3 || (c = i + u), E !== n || a !== 0 && E.nodeType !== 3 || (o = i + a), E.nodeType === 3 && (i += E.nodeValue.length), (b = E.firstChild) !== null; )
                S = E, E = b;
              for (; ; ) {
                if (E === l) break t;
                if (S === e && ++g === u && (c = i), S === n && ++T === a && (o = i), (b = E.nextSibling) !== null) break;
                E = S, S = E.parentNode;
              }
              E = b;
            }
            e = c === -1 || o === -1 ? null : { start: c, end: o };
          } else e = null;
        }
      e = e || { start: 0, end: 0 };
    } else e = null;
    for (af = { focusedElem: l, selectionRange: e }, Yn = !1, Gl = t; Gl !== null; )
      if (t = Gl, l = t.child, (t.subtreeFlags & 1028) !== 0 && l !== null)
        l.return = t, Gl = l;
      else
        for (; Gl !== null; ) {
          switch (t = Gl, n = t.alternate, l = t.flags, t.tag) {
            case 0:
              if ((l & 4) !== 0 && (l = t.updateQueue, l = l !== null ? l.events : null, l !== null))
                for (e = 0; e < l.length; e++)
                  u = l[e], u.ref.impl = u.nextImpl;
              break;
            case 11:
            case 15:
              break;
            case 1:
              if ((l & 1024) !== 0 && n !== null) {
                l = void 0, e = t, u = n.memoizedProps, n = n.memoizedState, a = e.stateNode;
                try {
                  var C = Ze(
                    e.type,
                    u
                  );
                  l = a.getSnapshotBeforeUpdate(
                    C,
                    n
                  ), a.__reactInternalSnapshotBeforeUpdate = l;
                } catch (L) {
                  ml(
                    e,
                    e.return,
                    L
                  );
                }
              }
              break;
            case 3:
              if ((l & 1024) !== 0) {
                if (l = t.stateNode.containerInfo, e = l.nodeType, e === 9)
                  cf(l);
                else if (e === 1)
                  switch (l.nodeName) {
                    case "HEAD":
                    case "HTML":
                    case "BODY":
                      cf(l);
                      break;
                    default:
                      l.textContent = "";
                  }
              }
              break;
            case 5:
            case 26:
            case 27:
            case 6:
            case 4:
            case 17:
              break;
            default:
              if ((l & 1024) !== 0) throw Error(s(163));
          }
          if (l = t.sibling, l !== null) {
            l.return = t.return, Gl = l;
            break;
          }
          Gl = t.return;
        }
  }
  function gd(l, t, e) {
    var a = e.flags;
    switch (e.tag) {
      case 0:
      case 11:
      case 15:
        kt(l, e), a & 4 && iu(5, e);
        break;
      case 1:
        if (kt(l, e), a & 4)
          if (l = e.stateNode, t === null)
            try {
              l.componentDidMount();
            } catch (i) {
              ml(e, e.return, i);
            }
          else {
            var u = Ze(
              e.type,
              t.memoizedProps
            );
            t = t.memoizedState;
            try {
              l.componentDidUpdate(
                u,
                t,
                l.__reactInternalSnapshotBeforeUpdate
              );
            } catch (i) {
              ml(
                e,
                e.return,
                i
              );
            }
          }
        a & 64 && dd(e), a & 512 && cu(e, e.return);
        break;
      case 3:
        if (kt(l, e), a & 64 && (l = e.updateQueue, l !== null)) {
          if (t = null, e.child !== null)
            switch (e.child.tag) {
              case 27:
              case 5:
                t = e.child.stateNode;
                break;
              case 1:
                t = e.child.stateNode;
            }
          try {
            lo(l, t);
          } catch (i) {
            ml(e, e.return, i);
          }
        }
        break;
      case 27:
        t === null && a & 4 && hd(e);
      case 26:
      case 5:
        kt(l, e), t === null && a & 4 && yd(e), a & 512 && cu(e, e.return);
        break;
      case 12:
        kt(l, e);
        break;
      case 31:
        kt(l, e), a & 4 && pd(l, e);
        break;
      case 13:
        kt(l, e), a & 4 && zd(l, e), a & 64 && (l = e.memoizedState, l !== null && (l = l.dehydrated, l !== null && (e = V0.bind(
          null,
          e
        ), om(l, e))));
        break;
      case 22:
        if (a = e.memoizedState !== null || $t, !a) {
          t = t !== null && t.memoizedState !== null || Cl, u = $t;
          var n = Cl;
          $t = a, (Cl = t) && !n ? Ft(
            l,
            e,
            (e.subtreeFlags & 8772) !== 0
          ) : kt(l, e), $t = u, Cl = n;
        }
        break;
      case 30:
        break;
      default:
        kt(l, e);
    }
  }
  function Sd(l) {
    var t = l.alternate;
    t !== null && (l.alternate = null, Sd(t)), l.child = null, l.deletions = null, l.sibling = null, l.tag === 5 && (t = l.stateNode, t !== null && di(t)), l.stateNode = null, l.return = null, l.dependencies = null, l.memoizedProps = null, l.memoizedState = null, l.pendingProps = null, l.stateNode = null, l.updateQueue = null;
  }
  var _l = null, Pl = !1;
  function Wt(l, t, e) {
    for (e = e.child; e !== null; )
      bd(l, t, e), e = e.sibling;
  }
  function bd(l, t, e) {
    if (nt && typeof nt.onCommitFiberUnmount == "function")
      try {
        nt.onCommitFiberUnmount(Ra, e);
      } catch {
      }
    switch (e.tag) {
      case 26:
        Cl || Ht(e, t), Wt(
          l,
          t,
          e
        ), e.memoizedState ? e.memoizedState.count-- : e.stateNode && (e = e.stateNode, e.parentNode.removeChild(e));
        break;
      case 27:
        Cl || Ht(e, t);
        var a = _l, u = Pl;
        pe(e.type) && (_l = e.stateNode, Pl = !1), Wt(
          l,
          t,
          e
        ), vu(e.stateNode), _l = a, Pl = u;
        break;
      case 5:
        Cl || Ht(e, t);
      case 6:
        if (a = _l, u = Pl, _l = null, Wt(
          l,
          t,
          e
        ), _l = a, Pl = u, _l !== null)
          if (Pl)
            try {
              (_l.nodeType === 9 ? _l.body : _l.nodeName === "HTML" ? _l.ownerDocument.body : _l).removeChild(e.stateNode);
            } catch (n) {
              ml(
                e,
                t,
                n
              );
            }
          else
            try {
              _l.removeChild(e.stateNode);
            } catch (n) {
              ml(
                e,
                t,
                n
              );
            }
        break;
      case 18:
        _l !== null && (Pl ? (l = _l, dr(
          l.nodeType === 9 ? l.body : l.nodeName === "HTML" ? l.ownerDocument.body : l,
          e.stateNode
        ), Da(l)) : dr(_l, e.stateNode));
        break;
      case 4:
        a = _l, u = Pl, _l = e.stateNode.containerInfo, Pl = !0, Wt(
          l,
          t,
          e
        ), _l = a, Pl = u;
        break;
      case 0:
      case 11:
      case 14:
      case 15:
        ye(2, e, t), Cl || ye(4, e, t), Wt(
          l,
          t,
          e
        );
        break;
      case 1:
        Cl || (Ht(e, t), a = e.stateNode, typeof a.componentWillUnmount == "function" && rd(
          e,
          t,
          a
        )), Wt(
          l,
          t,
          e
        );
        break;
      case 21:
        Wt(
          l,
          t,
          e
        );
        break;
      case 22:
        Cl = (a = Cl) || e.memoizedState !== null, Wt(
          l,
          t,
          e
        ), Cl = a;
        break;
      default:
        Wt(
          l,
          t,
          e
        );
    }
  }
  function pd(l, t) {
    if (t.memoizedState === null && (l = t.alternate, l !== null && (l = l.memoizedState, l !== null))) {
      l = l.dehydrated;
      try {
        Da(l);
      } catch (e) {
        ml(t, t.return, e);
      }
    }
  }
  function zd(l, t) {
    if (t.memoizedState === null && (l = t.alternate, l !== null && (l = l.memoizedState, l !== null && (l = l.dehydrated, l !== null))))
      try {
        Da(l);
      } catch (e) {
        ml(t, t.return, e);
      }
  }
  function B0(l) {
    switch (l.tag) {
      case 31:
      case 13:
      case 19:
        var t = l.stateNode;
        return t === null && (t = l.stateNode = new vd()), t;
      case 22:
        return l = l.stateNode, t = l._retryCache, t === null && (t = l._retryCache = new vd()), t;
      default:
        throw Error(s(435, l.tag));
    }
  }
  function Sn(l, t) {
    var e = B0(l);
    t.forEach(function(a) {
      if (!e.has(a)) {
        e.add(a);
        var u = K0.bind(null, l, a);
        a.then(u, u);
      }
    });
  }
  function lt(l, t) {
    var e = t.deletions;
    if (e !== null)
      for (var a = 0; a < e.length; a++) {
        var u = e[a], n = l, i = t, c = i;
        l: for (; c !== null; ) {
          switch (c.tag) {
            case 27:
              if (pe(c.type)) {
                _l = c.stateNode, Pl = !1;
                break l;
              }
              break;
            case 5:
              _l = c.stateNode, Pl = !1;
              break l;
            case 3:
            case 4:
              _l = c.stateNode.containerInfo, Pl = !0;
              break l;
          }
          c = c.return;
        }
        if (_l === null) throw Error(s(160));
        bd(n, i, u), _l = null, Pl = !1, n = u.alternate, n !== null && (n.return = null), u.return = null;
      }
    if (t.subtreeFlags & 13886)
      for (t = t.child; t !== null; )
        Td(t, l), t = t.sibling;
  }
  var Dt = null;
  function Td(l, t) {
    var e = l.alternate, a = l.flags;
    switch (l.tag) {
      case 0:
      case 11:
      case 14:
      case 15:
        lt(t, l), tt(l), a & 4 && (ye(3, l, l.return), iu(3, l), ye(5, l, l.return));
        break;
      case 1:
        lt(t, l), tt(l), a & 512 && (Cl || e === null || Ht(e, e.return)), a & 64 && $t && (l = l.updateQueue, l !== null && (a = l.callbacks, a !== null && (e = l.shared.hiddenCallbacks, l.shared.hiddenCallbacks = e === null ? a : e.concat(a))));
        break;
      case 26:
        var u = Dt;
        if (lt(t, l), tt(l), a & 512 && (Cl || e === null || Ht(e, e.return)), a & 4) {
          var n = e !== null ? e.memoizedState : null;
          if (a = l.memoizedState, e === null)
            if (a === null)
              if (l.stateNode === null) {
                l: {
                  a = l.type, e = l.memoizedProps, u = u.ownerDocument || u;
                  t: switch (a) {
                    case "title":
                      n = u.getElementsByTagName("title")[0], (!n || n[Ha] || n[Xl] || n.namespaceURI === "http://www.w3.org/2000/svg" || n.hasAttribute("itemprop")) && (n = u.createElement(a), u.head.insertBefore(
                        n,
                        u.querySelector("head > title")
                      )), Kl(n, a, e), n[Xl] = l, Ql(n), a = n;
                      break l;
                    case "link":
                      var i = Tr(
                        "link",
                        "href",
                        u
                      ).get(a + (e.href || ""));
                      if (i) {
                        for (var c = 0; c < i.length; c++)
                          if (n = i[c], n.getAttribute("href") === (e.href == null || e.href === "" ? null : e.href) && n.getAttribute("rel") === (e.rel == null ? null : e.rel) && n.getAttribute("title") === (e.title == null ? null : e.title) && n.getAttribute("crossorigin") === (e.crossOrigin == null ? null : e.crossOrigin)) {
                            i.splice(c, 1);
                            break t;
                          }
                      }
                      n = u.createElement(a), Kl(n, a, e), u.head.appendChild(n);
                      break;
                    case "meta":
                      if (i = Tr(
                        "meta",
                        "content",
                        u
                      ).get(a + (e.content || ""))) {
                        for (c = 0; c < i.length; c++)
                          if (n = i[c], n.getAttribute("content") === (e.content == null ? null : "" + e.content) && n.getAttribute("name") === (e.name == null ? null : e.name) && n.getAttribute("property") === (e.property == null ? null : e.property) && n.getAttribute("http-equiv") === (e.httpEquiv == null ? null : e.httpEquiv) && n.getAttribute("charset") === (e.charSet == null ? null : e.charSet)) {
                            i.splice(c, 1);
                            break t;
                          }
                      }
                      n = u.createElement(a), Kl(n, a, e), u.head.appendChild(n);
                      break;
                    default:
                      throw Error(s(468, a));
                  }
                  n[Xl] = l, Ql(n), a = n;
                }
                l.stateNode = a;
              } else
                Ar(
                  u,
                  l.type,
                  l.stateNode
                );
            else
              l.stateNode = zr(
                u,
                a,
                l.memoizedProps
              );
          else
            n !== a ? (n === null ? e.stateNode !== null && (e = e.stateNode, e.parentNode.removeChild(e)) : n.count--, a === null ? Ar(
              u,
              l.type,
              l.stateNode
            ) : zr(
              u,
              a,
              l.memoizedProps
            )) : a === null && l.stateNode !== null && Nc(
              l,
              l.memoizedProps,
              e.memoizedProps
            );
        }
        break;
      case 27:
        lt(t, l), tt(l), a & 512 && (Cl || e === null || Ht(e, e.return)), e !== null && a & 4 && Nc(
          l,
          l.memoizedProps,
          e.memoizedProps
        );
        break;
      case 5:
        if (lt(t, l), tt(l), a & 512 && (Cl || e === null || Ht(e, e.return)), l.flags & 32) {
          u = l.stateNode;
          try {
            Fe(u, "");
          } catch (C) {
            ml(l, l.return, C);
          }
        }
        a & 4 && l.stateNode != null && (u = l.memoizedProps, Nc(
          l,
          u,
          e !== null ? e.memoizedProps : u
        )), a & 1024 && (Cc = !0);
        break;
      case 6:
        if (lt(t, l), tt(l), a & 4) {
          if (l.stateNode === null)
            throw Error(s(162));
          a = l.memoizedProps, e = l.stateNode;
          try {
            e.nodeValue = a;
          } catch (C) {
            ml(l, l.return, C);
          }
        }
        break;
      case 3:
        if (Hn = null, u = Dt, Dt = Nn(t.containerInfo), lt(t, l), Dt = u, tt(l), a & 4 && e !== null && e.memoizedState.isDehydrated)
          try {
            Da(t.containerInfo);
          } catch (C) {
            ml(l, l.return, C);
          }
        Cc && (Cc = !1, Ad(l));
        break;
      case 4:
        a = Dt, Dt = Nn(
          l.stateNode.containerInfo
        ), lt(t, l), tt(l), Dt = a;
        break;
      case 12:
        lt(t, l), tt(l);
        break;
      case 31:
        lt(t, l), tt(l), a & 4 && (a = l.updateQueue, a !== null && (l.updateQueue = null, Sn(l, a)));
        break;
      case 13:
        lt(t, l), tt(l), l.child.flags & 8192 && l.memoizedState !== null != (e !== null && e.memoizedState !== null) && (pn = ut()), a & 4 && (a = l.updateQueue, a !== null && (l.updateQueue = null, Sn(l, a)));
        break;
      case 22:
        u = l.memoizedState !== null;
        var o = e !== null && e.memoizedState !== null, g = $t, T = Cl;
        if ($t = g || u, Cl = T || o, lt(t, l), Cl = T, $t = g, tt(l), a & 8192)
          l: for (t = l.stateNode, t._visibility = u ? t._visibility & -2 : t._visibility | 1, u && (e === null || o || $t || Cl || Le(l)), e = null, t = l; ; ) {
            if (t.tag === 5 || t.tag === 26) {
              if (e === null) {
                o = e = t;
                try {
                  if (n = o.stateNode, u)
                    i = n.style, typeof i.setProperty == "function" ? i.setProperty("display", "none", "important") : i.display = "none";
                  else {
                    c = o.stateNode;
                    var E = o.memoizedProps.style, S = E != null && E.hasOwnProperty("display") ? E.display : null;
                    c.style.display = S == null || typeof S == "boolean" ? "" : ("" + S).trim();
                  }
                } catch (C) {
                  ml(o, o.return, C);
                }
              }
            } else if (t.tag === 6) {
              if (e === null) {
                o = t;
                try {
                  o.stateNode.nodeValue = u ? "" : o.memoizedProps;
                } catch (C) {
                  ml(o, o.return, C);
                }
              }
            } else if (t.tag === 18) {
              if (e === null) {
                o = t;
                try {
                  var b = o.stateNode;
                  u ? rr(b, !0) : rr(o.stateNode, !1);
                } catch (C) {
                  ml(o, o.return, C);
                }
              }
            } else if ((t.tag !== 22 && t.tag !== 23 || t.memoizedState === null || t === l) && t.child !== null) {
              t.child.return = t, t = t.child;
              continue;
            }
            if (t === l) break l;
            for (; t.sibling === null; ) {
              if (t.return === null || t.return === l) break l;
              e === t && (e = null), t = t.return;
            }
            e === t && (e = null), t.sibling.return = t.return, t = t.sibling;
          }
        a & 4 && (a = l.updateQueue, a !== null && (e = a.retryQueue, e !== null && (a.retryQueue = null, Sn(l, e))));
        break;
      case 19:
        lt(t, l), tt(l), a & 4 && (a = l.updateQueue, a !== null && (l.updateQueue = null, Sn(l, a)));
        break;
      case 30:
        break;
      case 21:
        break;
      default:
        lt(t, l), tt(l);
    }
  }
  function tt(l) {
    var t = l.flags;
    if (t & 2) {
      try {
        for (var e, a = l.return; a !== null; ) {
          if (md(a)) {
            e = a;
            break;
          }
          a = a.return;
        }
        if (e == null) throw Error(s(160));
        switch (e.tag) {
          case 27:
            var u = e.stateNode, n = jc(l);
            gn(l, n, u);
            break;
          case 5:
            var i = e.stateNode;
            e.flags & 32 && (Fe(i, ""), e.flags &= -33);
            var c = jc(l);
            gn(l, c, i);
            break;
          case 3:
          case 4:
            var o = e.stateNode.containerInfo, g = jc(l);
            Hc(
              l,
              g,
              o
            );
            break;
          default:
            throw Error(s(161));
        }
      } catch (T) {
        ml(l, l.return, T);
      }
      l.flags &= -3;
    }
    t & 4096 && (l.flags &= -4097);
  }
  function Ad(l) {
    if (l.subtreeFlags & 1024)
      for (l = l.child; l !== null; ) {
        var t = l;
        Ad(t), t.tag === 5 && t.flags & 1024 && t.stateNode.reset(), l = l.sibling;
      }
  }
  function kt(l, t) {
    if (t.subtreeFlags & 8772)
      for (t = t.child; t !== null; )
        gd(l, t.alternate, t), t = t.sibling;
  }
  function Le(l) {
    for (l = l.child; l !== null; ) {
      var t = l;
      switch (t.tag) {
        case 0:
        case 11:
        case 14:
        case 15:
          ye(4, t, t.return), Le(t);
          break;
        case 1:
          Ht(t, t.return);
          var e = t.stateNode;
          typeof e.componentWillUnmount == "function" && rd(
            t,
            t.return,
            e
          ), Le(t);
          break;
        case 27:
          vu(t.stateNode);
        case 26:
        case 5:
          Ht(t, t.return), Le(t);
          break;
        case 22:
          t.memoizedState === null && Le(t);
          break;
        case 30:
          Le(t);
          break;
        default:
          Le(t);
      }
      l = l.sibling;
    }
  }
  function Ft(l, t, e) {
    for (e = e && (t.subtreeFlags & 8772) !== 0, t = t.child; t !== null; ) {
      var a = t.alternate, u = l, n = t, i = n.flags;
      switch (n.tag) {
        case 0:
        case 11:
        case 15:
          Ft(
            u,
            n,
            e
          ), iu(4, n);
          break;
        case 1:
          if (Ft(
            u,
            n,
            e
          ), a = n, u = a.stateNode, typeof u.componentDidMount == "function")
            try {
              u.componentDidMount();
            } catch (g) {
              ml(a, a.return, g);
            }
          if (a = n, u = a.updateQueue, u !== null) {
            var c = a.stateNode;
            try {
              var o = u.shared.hiddenCallbacks;
              if (o !== null)
                for (u.shared.hiddenCallbacks = null, u = 0; u < o.length; u++)
                  Ps(o[u], c);
            } catch (g) {
              ml(a, a.return, g);
            }
          }
          e && i & 64 && dd(n), cu(n, n.return);
          break;
        case 27:
          hd(n);
        case 26:
        case 5:
          Ft(
            u,
            n,
            e
          ), e && a === null && i & 4 && yd(n), cu(n, n.return);
          break;
        case 12:
          Ft(
            u,
            n,
            e
          );
          break;
        case 31:
          Ft(
            u,
            n,
            e
          ), e && i & 4 && pd(u, n);
          break;
        case 13:
          Ft(
            u,
            n,
            e
          ), e && i & 4 && zd(u, n);
          break;
        case 22:
          n.memoizedState === null && Ft(
            u,
            n,
            e
          ), cu(n, n.return);
          break;
        case 30:
          break;
        default:
          Ft(
            u,
            n,
            e
          );
      }
      t = t.sibling;
    }
  }
  function Bc(l, t) {
    var e = null;
    l !== null && l.memoizedState !== null && l.memoizedState.cachePool !== null && (e = l.memoizedState.cachePool.pool), l = null, t.memoizedState !== null && t.memoizedState.cachePool !== null && (l = t.memoizedState.cachePool.pool), l !== e && (l != null && l.refCount++, e != null && wa(e));
  }
  function qc(l, t) {
    l = null, t.alternate !== null && (l = t.alternate.memoizedState.cache), t = t.memoizedState.cache, t !== l && (t.refCount++, l != null && wa(l));
  }
  function xt(l, t, e, a) {
    if (t.subtreeFlags & 10256)
      for (t = t.child; t !== null; )
        Ed(
          l,
          t,
          e,
          a
        ), t = t.sibling;
  }
  function Ed(l, t, e, a) {
    var u = t.flags;
    switch (t.tag) {
      case 0:
      case 11:
      case 15:
        xt(
          l,
          t,
          e,
          a
        ), u & 2048 && iu(9, t);
        break;
      case 1:
        xt(
          l,
          t,
          e,
          a
        );
        break;
      case 3:
        xt(
          l,
          t,
          e,
          a
        ), u & 2048 && (l = null, t.alternate !== null && (l = t.alternate.memoizedState.cache), t = t.memoizedState.cache, t !== l && (t.refCount++, l != null && wa(l)));
        break;
      case 12:
        if (u & 2048) {
          xt(
            l,
            t,
            e,
            a
          ), l = t.stateNode;
          try {
            var n = t.memoizedProps, i = n.id, c = n.onPostCommit;
            typeof c == "function" && c(
              i,
              t.alternate === null ? "mount" : "update",
              l.passiveEffectDuration,
              -0
            );
          } catch (o) {
            ml(t, t.return, o);
          }
        } else
          xt(
            l,
            t,
            e,
            a
          );
        break;
      case 31:
        xt(
          l,
          t,
          e,
          a
        );
        break;
      case 13:
        xt(
          l,
          t,
          e,
          a
        );
        break;
      case 23:
        break;
      case 22:
        n = t.stateNode, i = t.alternate, t.memoizedState !== null ? n._visibility & 2 ? xt(
          l,
          t,
          e,
          a
        ) : fu(l, t) : n._visibility & 2 ? xt(
          l,
          t,
          e,
          a
        ) : (n._visibility |= 2, ga(
          l,
          t,
          e,
          a,
          (t.subtreeFlags & 10256) !== 0 || !1
        )), u & 2048 && Bc(i, t);
        break;
      case 24:
        xt(
          l,
          t,
          e,
          a
        ), u & 2048 && qc(t.alternate, t);
        break;
      default:
        xt(
          l,
          t,
          e,
          a
        );
    }
  }
  function ga(l, t, e, a, u) {
    for (u = u && ((t.subtreeFlags & 10256) !== 0 || !1), t = t.child; t !== null; ) {
      var n = l, i = t, c = e, o = a, g = i.flags;
      switch (i.tag) {
        case 0:
        case 11:
        case 15:
          ga(
            n,
            i,
            c,
            o,
            u
          ), iu(8, i);
          break;
        case 23:
          break;
        case 22:
          var T = i.stateNode;
          i.memoizedState !== null ? T._visibility & 2 ? ga(
            n,
            i,
            c,
            o,
            u
          ) : fu(
            n,
            i
          ) : (T._visibility |= 2, ga(
            n,
            i,
            c,
            o,
            u
          )), u && g & 2048 && Bc(
            i.alternate,
            i
          );
          break;
        case 24:
          ga(
            n,
            i,
            c,
            o,
            u
          ), u && g & 2048 && qc(i.alternate, i);
          break;
        default:
          ga(
            n,
            i,
            c,
            o,
            u
          );
      }
      t = t.sibling;
    }
  }
  function fu(l, t) {
    if (t.subtreeFlags & 10256)
      for (t = t.child; t !== null; ) {
        var e = l, a = t, u = a.flags;
        switch (a.tag) {
          case 22:
            fu(e, a), u & 2048 && Bc(
              a.alternate,
              a
            );
            break;
          case 24:
            fu(e, a), u & 2048 && qc(a.alternate, a);
            break;
          default:
            fu(e, a);
        }
        t = t.sibling;
      }
  }
  var su = 8192;
  function Sa(l, t, e) {
    if (l.subtreeFlags & su)
      for (l = l.child; l !== null; )
        _d(
          l,
          t,
          e
        ), l = l.sibling;
  }
  function _d(l, t, e) {
    switch (l.tag) {
      case 26:
        Sa(
          l,
          t,
          e
        ), l.flags & su && l.memoizedState !== null && Tm(
          e,
          Dt,
          l.memoizedState,
          l.memoizedProps
        );
        break;
      case 5:
        Sa(
          l,
          t,
          e
        );
        break;
      case 3:
      case 4:
        var a = Dt;
        Dt = Nn(l.stateNode.containerInfo), Sa(
          l,
          t,
          e
        ), Dt = a;
        break;
      case 22:
        l.memoizedState === null && (a = l.alternate, a !== null && a.memoizedState !== null ? (a = su, su = 16777216, Sa(
          l,
          t,
          e
        ), su = a) : Sa(
          l,
          t,
          e
        ));
        break;
      default:
        Sa(
          l,
          t,
          e
        );
    }
  }
  function Od(l) {
    var t = l.alternate;
    if (t !== null && (l = t.child, l !== null)) {
      t.child = null;
      do
        t = l.sibling, l.sibling = null, l = t;
      while (l !== null);
    }
  }
  function ou(l) {
    var t = l.deletions;
    if ((l.flags & 16) !== 0) {
      if (t !== null)
        for (var e = 0; e < t.length; e++) {
          var a = t[e];
          Gl = a, Dd(
            a,
            l
          );
        }
      Od(l);
    }
    if (l.subtreeFlags & 10256)
      for (l = l.child; l !== null; )
        Md(l), l = l.sibling;
  }
  function Md(l) {
    switch (l.tag) {
      case 0:
      case 11:
      case 15:
        ou(l), l.flags & 2048 && ye(9, l, l.return);
        break;
      case 3:
        ou(l);
        break;
      case 12:
        ou(l);
        break;
      case 22:
        var t = l.stateNode;
        l.memoizedState !== null && t._visibility & 2 && (l.return === null || l.return.tag !== 13) ? (t._visibility &= -3, bn(l)) : ou(l);
        break;
      default:
        ou(l);
    }
  }
  function bn(l) {
    var t = l.deletions;
    if ((l.flags & 16) !== 0) {
      if (t !== null)
        for (var e = 0; e < t.length; e++) {
          var a = t[e];
          Gl = a, Dd(
            a,
            l
          );
        }
      Od(l);
    }
    for (l = l.child; l !== null; ) {
      switch (t = l, t.tag) {
        case 0:
        case 11:
        case 15:
          ye(8, t, t.return), bn(t);
          break;
        case 22:
          e = t.stateNode, e._visibility & 2 && (e._visibility &= -3, bn(t));
          break;
        default:
          bn(t);
      }
      l = l.sibling;
    }
  }
  function Dd(l, t) {
    for (; Gl !== null; ) {
      var e = Gl;
      switch (e.tag) {
        case 0:
        case 11:
        case 15:
          ye(8, e, t);
          break;
        case 23:
        case 22:
          if (e.memoizedState !== null && e.memoizedState.cachePool !== null) {
            var a = e.memoizedState.cachePool.pool;
            a != null && a.refCount++;
          }
          break;
        case 24:
          wa(e.memoizedState.cache);
      }
      if (a = e.child, a !== null) a.return = e, Gl = a;
      else
        l: for (e = l; Gl !== null; ) {
          a = Gl;
          var u = a.sibling, n = a.return;
          if (Sd(a), a === e) {
            Gl = null;
            break l;
          }
          if (u !== null) {
            u.return = n, Gl = u;
            break l;
          }
          Gl = n;
        }
    }
  }
  var q0 = {
    getCacheForType: function(l) {
      var t = Ll(Nl), e = t.data.get(l);
      return e === void 0 && (e = l(), t.data.set(l, e)), e;
    },
    cacheSignal: function() {
      return Ll(Nl).controller.signal;
    }
  }, Y0 = typeof WeakMap == "function" ? WeakMap : Map, ol = 0, pl = null, P = null, tl = 0, yl = 0, dt = null, me = !1, ba = !1, Yc = !1, It = 0, Ml = 0, he = 0, Ve = 0, Qc = 0, rt = 0, pa = 0, du = null, et = null, Gc = !1, pn = 0, xd = 0, zn = 1 / 0, Tn = null, ve = null, ql = 0, ge = null, za = null, Pt = 0, Xc = 0, Zc = null, Ud = null, ru = 0, Lc = null;
  function yt() {
    return (ol & 2) !== 0 && tl !== 0 ? tl & -tl : m.T !== null ? Wc() : Kf();
  }
  function Rd() {
    if (rt === 0)
      if ((tl & 536870912) === 0 || ul) {
        var l = xu;
        xu <<= 1, (xu & 3932160) === 0 && (xu = 262144), rt = l;
      } else rt = 536870912;
    return l = st.current, l !== null && (l.flags |= 32), rt;
  }
  function at(l, t, e) {
    (l === pl && (yl === 2 || yl === 9) || l.cancelPendingCommit !== null) && (Ta(l, 0), Se(
      l,
      tl,
      rt,
      !1
    )), ja(l, e), ((ol & 2) === 0 || l !== pl) && (l === pl && ((ol & 2) === 0 && (Ve |= e), Ml === 4 && Se(
      l,
      tl,
      rt,
      !1
    )), Ct(l));
  }
  function Nd(l, t, e) {
    if ((ol & 6) !== 0) throw Error(s(327));
    var a = !e && (t & 127) === 0 && (t & l.expiredLanes) === 0 || Na(l, t), u = a ? X0(l, t) : Kc(l, t, !0), n = a;
    do {
      if (u === 0) {
        ba && !a && Se(l, t, 0, !1);
        break;
      } else {
        if (e = l.current.alternate, n && !Q0(e)) {
          u = Kc(l, t, !1), n = !1;
          continue;
        }
        if (u === 2) {
          if (n = t, l.errorRecoveryDisabledLanes & n)
            var i = 0;
          else
            i = l.pendingLanes & -536870913, i = i !== 0 ? i : i & 536870912 ? 536870912 : 0;
          if (i !== 0) {
            t = i;
            l: {
              var c = l;
              u = du;
              var o = c.current.memoizedState.isDehydrated;
              if (o && (Ta(c, i).flags |= 256), i = Kc(
                c,
                i,
                !1
              ), i !== 2) {
                if (Yc && !o) {
                  c.errorRecoveryDisabledLanes |= n, Ve |= n, u = 4;
                  break l;
                }
                n = et, et = u, n !== null && (et === null ? et = n : et.push.apply(
                  et,
                  n
                ));
              }
              u = i;
            }
            if (n = !1, u !== 2) continue;
          }
        }
        if (u === 1) {
          Ta(l, 0), Se(l, t, 0, !0);
          break;
        }
        l: {
          switch (a = l, n = u, n) {
            case 0:
            case 1:
              throw Error(s(345));
            case 4:
              if ((t & 4194048) !== t) break;
            case 6:
              Se(
                a,
                t,
                rt,
                !me
              );
              break l;
            case 2:
              et = null;
              break;
            case 3:
            case 5:
              break;
            default:
              throw Error(s(329));
          }
          if ((t & 62914560) === t && (u = pn + 300 - ut(), 10 < u)) {
            if (Se(
              a,
              t,
              rt,
              !me
            ), Ru(a, 0, !0) !== 0) break l;
            Pt = t, a.timeoutHandle = sr(
              jd.bind(
                null,
                a,
                e,
                et,
                Tn,
                Gc,
                t,
                rt,
                Ve,
                pa,
                me,
                n,
                "Throttled",
                -0,
                0
              ),
              u
            );
            break l;
          }
          jd(
            a,
            e,
            et,
            Tn,
            Gc,
            t,
            rt,
            Ve,
            pa,
            me,
            n,
            null,
            -0,
            0
          );
        }
      }
      break;
    } while (!0);
    Ct(l);
  }
  function jd(l, t, e, a, u, n, i, c, o, g, T, E, S, b) {
    if (l.timeoutHandle = -1, E = t.subtreeFlags, E & 8192 || (E & 16785408) === 16785408) {
      E = {
        stylesheets: null,
        count: 0,
        imgCount: 0,
        imgBytes: 0,
        suspenseyImages: [],
        waitingForImages: !0,
        waitingForViewTransition: !1,
        unsuspend: Yt
      }, _d(
        t,
        n,
        E
      );
      var C = (n & 62914560) === n ? pn - ut() : (n & 4194048) === n ? xd - ut() : 0;
      if (C = Am(
        E,
        C
      ), C !== null) {
        Pt = n, l.cancelPendingCommit = C(
          Xd.bind(
            null,
            l,
            t,
            n,
            e,
            a,
            u,
            i,
            c,
            o,
            T,
            E,
            null,
            S,
            b
          )
        ), Se(l, n, i, !g);
        return;
      }
    }
    Xd(
      l,
      t,
      n,
      e,
      a,
      u,
      i,
      c,
      o
    );
  }
  function Q0(l) {
    for (var t = l; ; ) {
      var e = t.tag;
      if ((e === 0 || e === 11 || e === 15) && t.flags & 16384 && (e = t.updateQueue, e !== null && (e = e.stores, e !== null)))
        for (var a = 0; a < e.length; a++) {
          var u = e[a], n = u.getSnapshot;
          u = u.value;
          try {
            if (!ct(n(), u)) return !1;
          } catch {
            return !1;
          }
        }
      if (e = t.child, t.subtreeFlags & 16384 && e !== null)
        e.return = t, t = e;
      else {
        if (t === l) break;
        for (; t.sibling === null; ) {
          if (t.return === null || t.return === l) return !0;
          t = t.return;
        }
        t.sibling.return = t.return, t = t.sibling;
      }
    }
    return !0;
  }
  function Se(l, t, e, a) {
    t &= ~Qc, t &= ~Ve, l.suspendedLanes |= t, l.pingedLanes &= ~t, a && (l.warmLanes |= t), a = l.expirationTimes;
    for (var u = t; 0 < u; ) {
      var n = 31 - it(u), i = 1 << n;
      a[n] = -1, u &= ~i;
    }
    e !== 0 && Zf(l, e, t);
  }
  function An() {
    return (ol & 6) === 0 ? (yu(0), !1) : !0;
  }
  function Vc() {
    if (P !== null) {
      if (yl === 0)
        var l = P.return;
      else
        l = P, Zt = Ce = null, ic(l), ra = null, Wa = 0, l = P;
      for (; l !== null; )
        od(l.alternate, l), l = l.return;
      P = null;
    }
  }
  function Ta(l, t) {
    var e = l.timeoutHandle;
    e !== -1 && (l.timeoutHandle = -1, nm(e)), e = l.cancelPendingCommit, e !== null && (l.cancelPendingCommit = null, e()), Pt = 0, Vc(), pl = l, P = e = Gt(l.current, null), tl = t, yl = 0, dt = null, me = !1, ba = Na(l, t), Yc = !1, pa = rt = Qc = Ve = he = Ml = 0, et = du = null, Gc = !1, (t & 8) !== 0 && (t |= t & 32);
    var a = l.entangledLanes;
    if (a !== 0)
      for (l = l.entanglements, a &= t; 0 < a; ) {
        var u = 31 - it(a), n = 1 << u;
        t |= l[u], a &= ~n;
      }
    return It = t, Lu(), e;
  }
  function Hd(l, t) {
    $ = null, m.H = au, t === da || t === Fu ? (t = Ws(), yl = 3) : t === $i ? (t = Ws(), yl = 4) : yl = t === Tc ? 8 : t !== null && typeof t == "object" && typeof t.then == "function" ? 6 : 1, dt = t, P === null && (Ml = 1, rn(
      l,
      St(t, l.current)
    ));
  }
  function Cd() {
    var l = st.current;
    return l === null ? !0 : (tl & 4194048) === tl ? Tt === null : (tl & 62914560) === tl || (tl & 536870912) !== 0 ? l === Tt : !1;
  }
  function Bd() {
    var l = m.H;
    return m.H = au, l === null ? au : l;
  }
  function qd() {
    var l = m.A;
    return m.A = q0, l;
  }
  function En() {
    Ml = 4, me || (tl & 4194048) !== tl && st.current !== null || (ba = !0), (he & 134217727) === 0 && (Ve & 134217727) === 0 || pl === null || Se(
      pl,
      tl,
      rt,
      !1
    );
  }
  function Kc(l, t, e) {
    var a = ol;
    ol |= 2;
    var u = Bd(), n = qd();
    (pl !== l || tl !== t) && (Tn = null, Ta(l, t)), t = !1;
    var i = Ml;
    l: do
      try {
        if (yl !== 0 && P !== null) {
          var c = P, o = dt;
          switch (yl) {
            case 8:
              Vc(), i = 6;
              break l;
            case 3:
            case 2:
            case 9:
            case 6:
              st.current === null && (t = !0);
              var g = yl;
              if (yl = 0, dt = null, Aa(l, c, o, g), e && ba) {
                i = 0;
                break l;
              }
              break;
            default:
              g = yl, yl = 0, dt = null, Aa(l, c, o, g);
          }
        }
        G0(), i = Ml;
        break;
      } catch (T) {
        Hd(l, T);
      }
    while (!0);
    return t && l.shellSuspendCounter++, Zt = Ce = null, ol = a, m.H = u, m.A = n, P === null && (pl = null, tl = 0, Lu()), i;
  }
  function G0() {
    for (; P !== null; ) Yd(P);
  }
  function X0(l, t) {
    var e = ol;
    ol |= 2;
    var a = Bd(), u = qd();
    pl !== l || tl !== t ? (Tn = null, zn = ut() + 500, Ta(l, t)) : ba = Na(
      l,
      t
    );
    l: do
      try {
        if (yl !== 0 && P !== null) {
          t = P;
          var n = dt;
          t: switch (yl) {
            case 1:
              yl = 0, dt = null, Aa(l, t, n, 1);
              break;
            case 2:
            case 9:
              if (ws(n)) {
                yl = 0, dt = null, Qd(t);
                break;
              }
              t = function() {
                yl !== 2 && yl !== 9 || pl !== l || (yl = 7), Ct(l);
              }, n.then(t, t);
              break l;
            case 3:
              yl = 7;
              break l;
            case 4:
              yl = 5;
              break l;
            case 7:
              ws(n) ? (yl = 0, dt = null, Qd(t)) : (yl = 0, dt = null, Aa(l, t, n, 7));
              break;
            case 5:
              var i = null;
              switch (P.tag) {
                case 26:
                  i = P.memoizedState;
                case 5:
                case 27:
                  var c = P;
                  if (i ? Er(i) : c.stateNode.complete) {
                    yl = 0, dt = null;
                    var o = c.sibling;
                    if (o !== null) P = o;
                    else {
                      var g = c.return;
                      g !== null ? (P = g, _n(g)) : P = null;
                    }
                    break t;
                  }
              }
              yl = 0, dt = null, Aa(l, t, n, 5);
              break;
            case 6:
              yl = 0, dt = null, Aa(l, t, n, 6);
              break;
            case 8:
              Vc(), Ml = 6;
              break l;
            default:
              throw Error(s(462));
          }
        }
        Z0();
        break;
      } catch (T) {
        Hd(l, T);
      }
    while (!0);
    return Zt = Ce = null, m.H = a, m.A = u, ol = e, P !== null ? 0 : (pl = null, tl = 0, Lu(), Ml);
  }
  function Z0() {
    for (; P !== null && !dy(); )
      Yd(P);
  }
  function Yd(l) {
    var t = fd(l.alternate, l, It);
    l.memoizedProps = l.pendingProps, t === null ? _n(l) : P = t;
  }
  function Qd(l) {
    var t = l, e = t.alternate;
    switch (t.tag) {
      case 15:
      case 0:
        t = ed(
          e,
          t,
          t.pendingProps,
          t.type,
          void 0,
          tl
        );
        break;
      case 11:
        t = ed(
          e,
          t,
          t.pendingProps,
          t.type.render,
          t.ref,
          tl
        );
        break;
      case 5:
        ic(t);
      default:
        od(e, t), t = P = Bs(t, It), t = fd(e, t, It);
    }
    l.memoizedProps = l.pendingProps, t === null ? _n(l) : P = t;
  }
  function Aa(l, t, e, a) {
    Zt = Ce = null, ic(t), ra = null, Wa = 0;
    var u = t.return;
    try {
      if (U0(
        l,
        u,
        t,
        e,
        tl
      )) {
        Ml = 1, rn(
          l,
          St(e, l.current)
        ), P = null;
        return;
      }
    } catch (n) {
      if (u !== null) throw P = u, n;
      Ml = 1, rn(
        l,
        St(e, l.current)
      ), P = null;
      return;
    }
    t.flags & 32768 ? (ul || a === 1 ? l = !0 : ba || (tl & 536870912) !== 0 ? l = !1 : (me = l = !0, (a === 2 || a === 9 || a === 3 || a === 6) && (a = st.current, a !== null && a.tag === 13 && (a.flags |= 16384))), Gd(t, l)) : _n(t);
  }
  function _n(l) {
    var t = l;
    do {
      if ((t.flags & 32768) !== 0) {
        Gd(
          t,
          me
        );
        return;
      }
      l = t.return;
      var e = j0(
        t.alternate,
        t,
        It
      );
      if (e !== null) {
        P = e;
        return;
      }
      if (t = t.sibling, t !== null) {
        P = t;
        return;
      }
      P = t = l;
    } while (t !== null);
    Ml === 0 && (Ml = 5);
  }
  function Gd(l, t) {
    do {
      var e = H0(l.alternate, l);
      if (e !== null) {
        e.flags &= 32767, P = e;
        return;
      }
      if (e = l.return, e !== null && (e.flags |= 32768, e.subtreeFlags = 0, e.deletions = null), !t && (l = l.sibling, l !== null)) {
        P = l;
        return;
      }
      P = l = e;
    } while (l !== null);
    Ml = 6, P = null;
  }
  function Xd(l, t, e, a, u, n, i, c, o) {
    l.cancelPendingCommit = null;
    do
      On();
    while (ql !== 0);
    if ((ol & 6) !== 0) throw Error(s(327));
    if (t !== null) {
      if (t === l.current) throw Error(s(177));
      if (n = t.lanes | t.childLanes, n |= ji, zy(
        l,
        e,
        n,
        i,
        c,
        o
      ), l === pl && (P = pl = null, tl = 0), za = t, ge = l, Pt = e, Xc = n, Zc = u, Ud = a, (t.subtreeFlags & 10256) !== 0 || (t.flags & 10256) !== 0 ? (l.callbackNode = null, l.callbackPriority = 0, J0(Mu, function() {
        return Jd(), null;
      })) : (l.callbackNode = null, l.callbackPriority = 0), a = (t.flags & 13878) !== 0, (t.subtreeFlags & 13878) !== 0 || a) {
        a = m.T, m.T = null, u = M.p, M.p = 2, i = ol, ol |= 4;
        try {
          C0(l, t, e);
        } finally {
          ol = i, M.p = u, m.T = a;
        }
      }
      ql = 1, Zd(), Ld(), Vd();
    }
  }
  function Zd() {
    if (ql === 1) {
      ql = 0;
      var l = ge, t = za, e = (t.flags & 13878) !== 0;
      if ((t.subtreeFlags & 13878) !== 0 || e) {
        e = m.T, m.T = null;
        var a = M.p;
        M.p = 2;
        var u = ol;
        ol |= 4;
        try {
          Td(t, l);
          var n = af, i = Ms(l.containerInfo), c = n.focusedElem, o = n.selectionRange;
          if (i !== c && c && c.ownerDocument && Os(
            c.ownerDocument.documentElement,
            c
          )) {
            if (o !== null && Di(c)) {
              var g = o.start, T = o.end;
              if (T === void 0 && (T = g), "selectionStart" in c)
                c.selectionStart = g, c.selectionEnd = Math.min(
                  T,
                  c.value.length
                );
              else {
                var E = c.ownerDocument || document, S = E && E.defaultView || window;
                if (S.getSelection) {
                  var b = S.getSelection(), C = c.textContent.length, L = Math.min(o.start, C), bl = o.end === void 0 ? L : Math.min(o.end, C);
                  !b.extend && L > bl && (i = bl, bl = L, L = i);
                  var h = _s(
                    c,
                    L
                  ), r = _s(
                    c,
                    bl
                  );
                  if (h && r && (b.rangeCount !== 1 || b.anchorNode !== h.node || b.anchorOffset !== h.offset || b.focusNode !== r.node || b.focusOffset !== r.offset)) {
                    var v = E.createRange();
                    v.setStart(h.node, h.offset), b.removeAllRanges(), L > bl ? (b.addRange(v), b.extend(r.node, r.offset)) : (v.setEnd(r.node, r.offset), b.addRange(v));
                  }
                }
              }
            }
            for (E = [], b = c; b = b.parentNode; )
              b.nodeType === 1 && E.push({
                element: b,
                left: b.scrollLeft,
                top: b.scrollTop
              });
            for (typeof c.focus == "function" && c.focus(), c = 0; c < E.length; c++) {
              var A = E[c];
              A.element.scrollLeft = A.left, A.element.scrollTop = A.top;
            }
          }
          Yn = !!ef, af = ef = null;
        } finally {
          ol = u, M.p = a, m.T = e;
        }
      }
      l.current = t, ql = 2;
    }
  }
  function Ld() {
    if (ql === 2) {
      ql = 0;
      var l = ge, t = za, e = (t.flags & 8772) !== 0;
      if ((t.subtreeFlags & 8772) !== 0 || e) {
        e = m.T, m.T = null;
        var a = M.p;
        M.p = 2;
        var u = ol;
        ol |= 4;
        try {
          gd(l, t.alternate, t);
        } finally {
          ol = u, M.p = a, m.T = e;
        }
      }
      ql = 3;
    }
  }
  function Vd() {
    if (ql === 4 || ql === 3) {
      ql = 0, ry();
      var l = ge, t = za, e = Pt, a = Ud;
      (t.subtreeFlags & 10256) !== 0 || (t.flags & 10256) !== 0 ? ql = 5 : (ql = 0, za = ge = null, Kd(l, l.pendingLanes));
      var u = l.pendingLanes;
      if (u === 0 && (ve = null), si(e), t = t.stateNode, nt && typeof nt.onCommitFiberRoot == "function")
        try {
          nt.onCommitFiberRoot(
            Ra,
            t,
            void 0,
            (t.current.flags & 128) === 128
          );
        } catch {
        }
      if (a !== null) {
        t = m.T, u = M.p, M.p = 2, m.T = null;
        try {
          for (var n = l.onRecoverableError, i = 0; i < a.length; i++) {
            var c = a[i];
            n(c.value, {
              componentStack: c.stack
            });
          }
        } finally {
          m.T = t, M.p = u;
        }
      }
      (Pt & 3) !== 0 && On(), Ct(l), u = l.pendingLanes, (e & 261930) !== 0 && (u & 42) !== 0 ? l === Lc ? ru++ : (ru = 0, Lc = l) : ru = 0, yu(0);
    }
  }
  function Kd(l, t) {
    (l.pooledCacheLanes &= t) === 0 && (t = l.pooledCache, t != null && (l.pooledCache = null, wa(t)));
  }
  function On() {
    return Zd(), Ld(), Vd(), Jd();
  }
  function Jd() {
    if (ql !== 5) return !1;
    var l = ge, t = Xc;
    Xc = 0;
    var e = si(Pt), a = m.T, u = M.p;
    try {
      M.p = 32 > e ? 32 : e, m.T = null, e = Zc, Zc = null;
      var n = ge, i = Pt;
      if (ql = 0, za = ge = null, Pt = 0, (ol & 6) !== 0) throw Error(s(331));
      var c = ol;
      if (ol |= 4, Md(n.current), Ed(
        n,
        n.current,
        i,
        e
      ), ol = c, yu(0, !1), nt && typeof nt.onPostCommitFiberRoot == "function")
        try {
          nt.onPostCommitFiberRoot(Ra, n);
        } catch {
        }
      return !0;
    } finally {
      M.p = u, m.T = a, Kd(l, t);
    }
  }
  function wd(l, t, e) {
    t = St(e, t), t = zc(l.stateNode, t, 2), l = oe(l, t, 2), l !== null && (ja(l, 2), Ct(l));
  }
  function ml(l, t, e) {
    if (l.tag === 3)
      wd(l, l, e);
    else
      for (; t !== null; ) {
        if (t.tag === 3) {
          wd(
            t,
            l,
            e
          );
          break;
        } else if (t.tag === 1) {
          var a = t.stateNode;
          if (typeof t.type.getDerivedStateFromError == "function" || typeof a.componentDidCatch == "function" && (ve === null || !ve.has(a))) {
            l = St(e, l), e = $o(2), a = oe(t, e, 2), a !== null && (Wo(
              e,
              a,
              t,
              l
            ), ja(a, 2), Ct(a));
            break;
          }
        }
        t = t.return;
      }
  }
  function Jc(l, t, e) {
    var a = l.pingCache;
    if (a === null) {
      a = l.pingCache = new Y0();
      var u = /* @__PURE__ */ new Set();
      a.set(t, u);
    } else
      u = a.get(t), u === void 0 && (u = /* @__PURE__ */ new Set(), a.set(t, u));
    u.has(e) || (Yc = !0, u.add(e), l = L0.bind(null, l, t, e), t.then(l, l));
  }
  function L0(l, t, e) {
    var a = l.pingCache;
    a !== null && a.delete(t), l.pingedLanes |= l.suspendedLanes & e, l.warmLanes &= ~e, pl === l && (tl & e) === e && (Ml === 4 || Ml === 3 && (tl & 62914560) === tl && 300 > ut() - pn ? (ol & 2) === 0 && Ta(l, 0) : Qc |= e, pa === tl && (pa = 0)), Ct(l);
  }
  function $d(l, t) {
    t === 0 && (t = Xf()), l = Ne(l, t), l !== null && (ja(l, t), Ct(l));
  }
  function V0(l) {
    var t = l.memoizedState, e = 0;
    t !== null && (e = t.retryLane), $d(l, e);
  }
  function K0(l, t) {
    var e = 0;
    switch (l.tag) {
      case 31:
      case 13:
        var a = l.stateNode, u = l.memoizedState;
        u !== null && (e = u.retryLane);
        break;
      case 19:
        a = l.stateNode;
        break;
      case 22:
        a = l.stateNode._retryCache;
        break;
      default:
        throw Error(s(314));
    }
    a !== null && a.delete(t), $d(l, e);
  }
  function J0(l, t) {
    return ni(l, t);
  }
  var Mn = null, Ea = null, wc = !1, Dn = !1, $c = !1, be = 0;
  function Ct(l) {
    l !== Ea && l.next === null && (Ea === null ? Mn = Ea = l : Ea = Ea.next = l), Dn = !0, wc || (wc = !0, $0());
  }
  function yu(l, t) {
    if (!$c && Dn) {
      $c = !0;
      do
        for (var e = !1, a = Mn; a !== null; ) {
          if (l !== 0) {
            var u = a.pendingLanes;
            if (u === 0) var n = 0;
            else {
              var i = a.suspendedLanes, c = a.pingedLanes;
              n = (1 << 31 - it(42 | l) + 1) - 1, n &= u & ~(i & ~c), n = n & 201326741 ? n & 201326741 | 1 : n ? n | 2 : 0;
            }
            n !== 0 && (e = !0, Id(a, n));
          } else
            n = tl, n = Ru(
              a,
              a === pl ? n : 0,
              a.cancelPendingCommit !== null || a.timeoutHandle !== -1
            ), (n & 3) === 0 || Na(a, n) || (e = !0, Id(a, n));
          a = a.next;
        }
      while (e);
      $c = !1;
    }
  }
  function w0() {
    Wd();
  }
  function Wd() {
    Dn = wc = !1;
    var l = 0;
    be !== 0 && um() && (l = be);
    for (var t = ut(), e = null, a = Mn; a !== null; ) {
      var u = a.next, n = kd(a, t);
      n === 0 ? (a.next = null, e === null ? Mn = u : e.next = u, u === null && (Ea = e)) : (e = a, (l !== 0 || (n & 3) !== 0) && (Dn = !0)), a = u;
    }
    ql !== 0 && ql !== 5 || yu(l), be !== 0 && (be = 0);
  }
  function kd(l, t) {
    for (var e = l.suspendedLanes, a = l.pingedLanes, u = l.expirationTimes, n = l.pendingLanes & -62914561; 0 < n; ) {
      var i = 31 - it(n), c = 1 << i, o = u[i];
      o === -1 ? ((c & e) === 0 || (c & a) !== 0) && (u[i] = py(c, t)) : o <= t && (l.expiredLanes |= c), n &= ~c;
    }
    if (t = pl, e = tl, e = Ru(
      l,
      l === t ? e : 0,
      l.cancelPendingCommit !== null || l.timeoutHandle !== -1
    ), a = l.callbackNode, e === 0 || l === t && (yl === 2 || yl === 9) || l.cancelPendingCommit !== null)
      return a !== null && a !== null && ii(a), l.callbackNode = null, l.callbackPriority = 0;
    if ((e & 3) === 0 || Na(l, e)) {
      if (t = e & -e, t === l.callbackPriority) return t;
      switch (a !== null && ii(a), si(e)) {
        case 2:
        case 8:
          e = Qf;
          break;
        case 32:
          e = Mu;
          break;
        case 268435456:
          e = Gf;
          break;
        default:
          e = Mu;
      }
      return a = Fd.bind(null, l), e = ni(e, a), l.callbackPriority = t, l.callbackNode = e, t;
    }
    return a !== null && a !== null && ii(a), l.callbackPriority = 2, l.callbackNode = null, 2;
  }
  function Fd(l, t) {
    if (ql !== 0 && ql !== 5)
      return l.callbackNode = null, l.callbackPriority = 0, null;
    var e = l.callbackNode;
    if (On() && l.callbackNode !== e)
      return null;
    var a = tl;
    return a = Ru(
      l,
      l === pl ? a : 0,
      l.cancelPendingCommit !== null || l.timeoutHandle !== -1
    ), a === 0 ? null : (Nd(l, a, t), kd(l, ut()), l.callbackNode != null && l.callbackNode === e ? Fd.bind(null, l) : null);
  }
  function Id(l, t) {
    if (On()) return null;
    Nd(l, t, !0);
  }
  function $0() {
    im(function() {
      (ol & 6) !== 0 ? ni(
        Yf,
        w0
      ) : Wd();
    });
  }
  function Wc() {
    if (be === 0) {
      var l = sa;
      l === 0 && (l = Du, Du <<= 1, (Du & 261888) === 0 && (Du = 256)), be = l;
    }
    return be;
  }
  function Pd(l) {
    return l == null || typeof l == "symbol" || typeof l == "boolean" ? null : typeof l == "function" ? l : Cu("" + l);
  }
  function lr(l, t) {
    var e = t.ownerDocument.createElement("input");
    return e.name = t.name, e.value = t.value, l.id && e.setAttribute("form", l.id), t.parentNode.insertBefore(e, t), l = new FormData(l), e.parentNode.removeChild(e), l;
  }
  function W0(l, t, e, a, u) {
    if (t === "submit" && e && e.stateNode === u) {
      var n = Pd(
        (u[Fl] || null).action
      ), i = a.submitter;
      i && (t = (t = i[Fl] || null) ? Pd(t.formAction) : i.getAttribute("formAction"), t !== null && (n = t, i = null));
      var c = new Qu(
        "action",
        "action",
        null,
        a,
        u
      );
      l.push({
        event: c,
        listeners: [
          {
            instance: null,
            listener: function() {
              if (a.defaultPrevented) {
                if (be !== 0) {
                  var o = i ? lr(u, i) : new FormData(u);
                  hc(
                    e,
                    {
                      pending: !0,
                      data: o,
                      method: u.method,
                      action: n
                    },
                    null,
                    o
                  );
                }
              } else
                typeof n == "function" && (c.preventDefault(), o = i ? lr(u, i) : new FormData(u), hc(
                  e,
                  {
                    pending: !0,
                    data: o,
                    method: u.method,
                    action: n
                  },
                  n,
                  o
                ));
            },
            currentTarget: u
          }
        ]
      });
    }
  }
  for (var kc = 0; kc < Ni.length; kc++) {
    var Fc = Ni[kc], k0 = Fc.toLowerCase(), F0 = Fc[0].toUpperCase() + Fc.slice(1);
    Mt(
      k0,
      "on" + F0
    );
  }
  Mt(Us, "onAnimationEnd"), Mt(Rs, "onAnimationIteration"), Mt(Ns, "onAnimationStart"), Mt("dblclick", "onDoubleClick"), Mt("focusin", "onFocus"), Mt("focusout", "onBlur"), Mt(y0, "onTransitionRun"), Mt(m0, "onTransitionStart"), Mt(h0, "onTransitionCancel"), Mt(js, "onTransitionEnd"), We("onMouseEnter", ["mouseout", "mouseover"]), We("onMouseLeave", ["mouseout", "mouseover"]), We("onPointerEnter", ["pointerout", "pointerover"]), We("onPointerLeave", ["pointerout", "pointerover"]), De(
    "onChange",
    "change click focusin focusout input keydown keyup selectionchange".split(" ")
  ), De(
    "onSelect",
    "focusout contextmenu dragend focusin keydown keyup mousedown mouseup selectionchange".split(
      " "
    )
  ), De("onBeforeInput", [
    "compositionend",
    "keypress",
    "textInput",
    "paste"
  ]), De(
    "onCompositionEnd",
    "compositionend focusout keydown keypress keyup mousedown".split(" ")
  ), De(
    "onCompositionStart",
    "compositionstart focusout keydown keypress keyup mousedown".split(" ")
  ), De(
    "onCompositionUpdate",
    "compositionupdate focusout keydown keypress keyup mousedown".split(" ")
  );
  var mu = "abort canplay canplaythrough durationchange emptied encrypted ended error loadeddata loadedmetadata loadstart pause play playing progress ratechange resize seeked seeking stalled suspend timeupdate volumechange waiting".split(
    " "
  ), I0 = new Set(
    "beforetoggle cancel close invalid load scroll scrollend toggle".split(" ").concat(mu)
  );
  function tr(l, t) {
    t = (t & 4) !== 0;
    for (var e = 0; e < l.length; e++) {
      var a = l[e], u = a.event;
      a = a.listeners;
      l: {
        var n = void 0;
        if (t)
          for (var i = a.length - 1; 0 <= i; i--) {
            var c = a[i], o = c.instance, g = c.currentTarget;
            if (c = c.listener, o !== n && u.isPropagationStopped())
              break l;
            n = c, u.currentTarget = g;
            try {
              n(u);
            } catch (T) {
              Zu(T);
            }
            u.currentTarget = null, n = o;
          }
        else
          for (i = 0; i < a.length; i++) {
            if (c = a[i], o = c.instance, g = c.currentTarget, c = c.listener, o !== n && u.isPropagationStopped())
              break l;
            n = c, u.currentTarget = g;
            try {
              n(u);
            } catch (T) {
              Zu(T);
            }
            u.currentTarget = null, n = o;
          }
      }
    }
  }
  function ll(l, t) {
    var e = t[oi];
    e === void 0 && (e = t[oi] = /* @__PURE__ */ new Set());
    var a = l + "__bubble";
    e.has(a) || (er(t, l, 2, !1), e.add(a));
  }
  function Ic(l, t, e) {
    var a = 0;
    t && (a |= 4), er(
      e,
      l,
      a,
      t
    );
  }
  var xn = "_reactListening" + Math.random().toString(36).slice(2);
  function Pc(l) {
    if (!l[xn]) {
      l[xn] = !0, $f.forEach(function(e) {
        e !== "selectionchange" && (I0.has(e) || Ic(e, !1, l), Ic(e, !0, l));
      });
      var t = l.nodeType === 9 ? l : l.ownerDocument;
      t === null || t[xn] || (t[xn] = !0, Ic("selectionchange", !1, t));
    }
  }
  function er(l, t, e, a) {
    switch (Rr(t)) {
      case 2:
        var u = Om;
        break;
      case 8:
        u = Mm;
        break;
      default:
        u = hf;
    }
    e = u.bind(
      null,
      t,
      e,
      l
    ), u = void 0, !bi || t !== "touchstart" && t !== "touchmove" && t !== "wheel" || (u = !0), a ? u !== void 0 ? l.addEventListener(t, e, {
      capture: !0,
      passive: u
    }) : l.addEventListener(t, e, !0) : u !== void 0 ? l.addEventListener(t, e, {
      passive: u
    }) : l.addEventListener(t, e, !1);
  }
  function lf(l, t, e, a, u) {
    var n = a;
    if ((t & 1) === 0 && (t & 2) === 0 && a !== null)
      l: for (; ; ) {
        if (a === null) return;
        var i = a.tag;
        if (i === 3 || i === 4) {
          var c = a.stateNode.containerInfo;
          if (c === u) break;
          if (i === 4)
            for (i = a.return; i !== null; ) {
              var o = i.tag;
              if ((o === 3 || o === 4) && i.stateNode.containerInfo === u)
                return;
              i = i.return;
            }
          for (; c !== null; ) {
            if (i = Je(c), i === null) return;
            if (o = i.tag, o === 5 || o === 6 || o === 26 || o === 27) {
              a = n = i;
              continue l;
            }
            c = c.parentNode;
          }
        }
        a = a.return;
      }
    is(function() {
      var g = n, T = gi(e), E = [];
      l: {
        var S = Hs.get(l);
        if (S !== void 0) {
          var b = Qu, C = l;
          switch (l) {
            case "keypress":
              if (qu(e) === 0) break l;
            case "keydown":
            case "keyup":
              b = Ky;
              break;
            case "focusin":
              C = "focus", b = Ai;
              break;
            case "focusout":
              C = "blur", b = Ai;
              break;
            case "beforeblur":
            case "afterblur":
              b = Ai;
              break;
            case "click":
              if (e.button === 2) break l;
            case "auxclick":
            case "dblclick":
            case "mousedown":
            case "mousemove":
            case "mouseup":
            case "mouseout":
            case "mouseover":
            case "contextmenu":
              b = ss;
              break;
            case "drag":
            case "dragend":
            case "dragenter":
            case "dragexit":
            case "dragleave":
            case "dragover":
            case "dragstart":
            case "drop":
              b = jy;
              break;
            case "touchcancel":
            case "touchend":
            case "touchmove":
            case "touchstart":
              b = $y;
              break;
            case Us:
            case Rs:
            case Ns:
              b = By;
              break;
            case js:
              b = ky;
              break;
            case "scroll":
            case "scrollend":
              b = Ry;
              break;
            case "wheel":
              b = Iy;
              break;
            case "copy":
            case "cut":
            case "paste":
              b = Yy;
              break;
            case "gotpointercapture":
            case "lostpointercapture":
            case "pointercancel":
            case "pointerdown":
            case "pointermove":
            case "pointerout":
            case "pointerover":
            case "pointerup":
              b = ds;
              break;
            case "toggle":
            case "beforetoggle":
              b = l0;
          }
          var L = (t & 4) !== 0, bl = !L && (l === "scroll" || l === "scrollend"), h = L ? S !== null ? S + "Capture" : null : S;
          L = [];
          for (var r = g, v; r !== null; ) {
            var A = r;
            if (v = A.stateNode, A = A.tag, A !== 5 && A !== 26 && A !== 27 || v === null || h === null || (A = Ba(r, h), A != null && L.push(
              hu(r, A, v)
            )), bl) break;
            r = r.return;
          }
          0 < L.length && (S = new b(
            S,
            C,
            null,
            e,
            T
          ), E.push({ event: S, listeners: L }));
        }
      }
      if ((t & 7) === 0) {
        l: {
          if (S = l === "mouseover" || l === "pointerover", b = l === "mouseout" || l === "pointerout", S && e !== vi && (C = e.relatedTarget || e.fromElement) && (Je(C) || C[Ke]))
            break l;
          if ((b || S) && (S = T.window === T ? T : (S = T.ownerDocument) ? S.defaultView || S.parentWindow : window, b ? (C = e.relatedTarget || e.toElement, b = g, C = C ? Je(C) : null, C !== null && (bl = H(C), L = C.tag, C !== bl || L !== 5 && L !== 27 && L !== 6) && (C = null)) : (b = null, C = g), b !== C)) {
            if (L = ss, A = "onMouseLeave", h = "onMouseEnter", r = "mouse", (l === "pointerout" || l === "pointerover") && (L = ds, A = "onPointerLeave", h = "onPointerEnter", r = "pointer"), bl = b == null ? S : Ca(b), v = C == null ? S : Ca(C), S = new L(
              A,
              r + "leave",
              b,
              e,
              T
            ), S.target = bl, S.relatedTarget = v, A = null, Je(T) === g && (L = new L(
              h,
              r + "enter",
              C,
              e,
              T
            ), L.target = v, L.relatedTarget = bl, A = L), bl = A, b && C)
              t: {
                for (L = P0, h = b, r = C, v = 0, A = h; A; A = L(A))
                  v++;
                A = 0;
                for (var Z = r; Z; Z = L(Z))
                  A++;
                for (; 0 < v - A; )
                  h = L(h), v--;
                for (; 0 < A - v; )
                  r = L(r), A--;
                for (; v--; ) {
                  if (h === r || r !== null && h === r.alternate) {
                    L = h;
                    break t;
                  }
                  h = L(h), r = L(r);
                }
                L = null;
              }
            else L = null;
            b !== null && ar(
              E,
              S,
              b,
              L,
              !1
            ), C !== null && bl !== null && ar(
              E,
              bl,
              C,
              L,
              !0
            );
          }
        }
        l: {
          if (S = g ? Ca(g) : window, b = S.nodeName && S.nodeName.toLowerCase(), b === "select" || b === "input" && S.type === "file")
            var il = bs;
          else if (gs(S))
            if (ps)
              il = o0;
            else {
              il = f0;
              var q = c0;
            }
          else
            b = S.nodeName, !b || b.toLowerCase() !== "input" || S.type !== "checkbox" && S.type !== "radio" ? g && hi(g.elementType) && (il = bs) : il = s0;
          if (il && (il = il(l, g))) {
            Ss(
              E,
              il,
              e,
              T
            );
            break l;
          }
          q && q(l, S, g), l === "focusout" && g && S.type === "number" && g.memoizedProps.value != null && mi(S, "number", S.value);
        }
        switch (q = g ? Ca(g) : window, l) {
          case "focusin":
            (gs(q) || q.contentEditable === "true") && (ta = q, xi = g, Va = null);
            break;
          case "focusout":
            Va = xi = ta = null;
            break;
          case "mousedown":
            Ui = !0;
            break;
          case "contextmenu":
          case "mouseup":
          case "dragend":
            Ui = !1, Ds(E, e, T);
            break;
          case "selectionchange":
            if (r0) break;
          case "keydown":
          case "keyup":
            Ds(E, e, T);
        }
        var W;
        if (_i)
          l: {
            switch (l) {
              case "compositionstart":
                var el = "onCompositionStart";
                break l;
              case "compositionend":
                el = "onCompositionEnd";
                break l;
              case "compositionupdate":
                el = "onCompositionUpdate";
                break l;
            }
            el = void 0;
          }
        else
          la ? hs(l, e) && (el = "onCompositionEnd") : l === "keydown" && e.keyCode === 229 && (el = "onCompositionStart");
        el && (rs && e.locale !== "ko" && (la || el !== "onCompositionStart" ? el === "onCompositionEnd" && la && (W = cs()) : (ae = T, pi = "value" in ae ? ae.value : ae.textContent, la = !0)), q = Un(g, el), 0 < q.length && (el = new os(
          el,
          l,
          null,
          e,
          T
        ), E.push({ event: el, listeners: q }), W ? el.data = W : (W = vs(e), W !== null && (el.data = W)))), (W = e0 ? a0(l, e) : u0(l, e)) && (el = Un(g, "onBeforeInput"), 0 < el.length && (q = new os(
          "onBeforeInput",
          "beforeinput",
          null,
          e,
          T
        ), E.push({
          event: q,
          listeners: el
        }), q.data = W)), W0(
          E,
          l,
          g,
          e,
          T
        );
      }
      tr(E, t);
    });
  }
  function hu(l, t, e) {
    return {
      instance: l,
      listener: t,
      currentTarget: e
    };
  }
  function Un(l, t) {
    for (var e = t + "Capture", a = []; l !== null; ) {
      var u = l, n = u.stateNode;
      if (u = u.tag, u !== 5 && u !== 26 && u !== 27 || n === null || (u = Ba(l, e), u != null && a.unshift(
        hu(l, u, n)
      ), u = Ba(l, t), u != null && a.push(
        hu(l, u, n)
      )), l.tag === 3) return a;
      l = l.return;
    }
    return [];
  }
  function P0(l) {
    if (l === null) return null;
    do
      l = l.return;
    while (l && l.tag !== 5 && l.tag !== 27);
    return l || null;
  }
  function ar(l, t, e, a, u) {
    for (var n = t._reactName, i = []; e !== null && e !== a; ) {
      var c = e, o = c.alternate, g = c.stateNode;
      if (c = c.tag, o !== null && o === a) break;
      c !== 5 && c !== 26 && c !== 27 || g === null || (o = g, u ? (g = Ba(e, n), g != null && i.unshift(
        hu(e, g, o)
      )) : u || (g = Ba(e, n), g != null && i.push(
        hu(e, g, o)
      ))), e = e.return;
    }
    i.length !== 0 && l.push({ event: t, listeners: i });
  }
  var lm = /\r\n?/g, tm = /\u0000|\uFFFD/g;
  function ur(l) {
    return (typeof l == "string" ? l : "" + l).replace(lm, `
`).replace(tm, "");
  }
  function nr(l, t) {
    return t = ur(t), ur(l) === t;
  }
  function Sl(l, t, e, a, u, n) {
    switch (e) {
      case "children":
        typeof a == "string" ? t === "body" || t === "textarea" && a === "" || Fe(l, a) : (typeof a == "number" || typeof a == "bigint") && t !== "body" && Fe(l, "" + a);
        break;
      case "className":
        ju(l, "class", a);
        break;
      case "tabIndex":
        ju(l, "tabindex", a);
        break;
      case "dir":
      case "role":
      case "viewBox":
      case "width":
      case "height":
        ju(l, e, a);
        break;
      case "style":
        us(l, a, n);
        break;
      case "data":
        if (t !== "object") {
          ju(l, "data", a);
          break;
        }
      case "src":
      case "href":
        if (a === "" && (t !== "a" || e !== "href")) {
          l.removeAttribute(e);
          break;
        }
        if (a == null || typeof a == "function" || typeof a == "symbol" || typeof a == "boolean") {
          l.removeAttribute(e);
          break;
        }
        a = Cu("" + a), l.setAttribute(e, a);
        break;
      case "action":
      case "formAction":
        if (typeof a == "function") {
          l.setAttribute(
            e,
            "javascript:throw new Error('A React form was unexpectedly submitted. If you called form.submit() manually, consider using form.requestSubmit() instead. If you\\'re trying to use event.stopPropagation() in a submit event handler, consider also calling event.preventDefault().')"
          );
          break;
        } else
          typeof n == "function" && (e === "formAction" ? (t !== "input" && Sl(l, t, "name", u.name, u, null), Sl(
            l,
            t,
            "formEncType",
            u.formEncType,
            u,
            null
          ), Sl(
            l,
            t,
            "formMethod",
            u.formMethod,
            u,
            null
          ), Sl(
            l,
            t,
            "formTarget",
            u.formTarget,
            u,
            null
          )) : (Sl(l, t, "encType", u.encType, u, null), Sl(l, t, "method", u.method, u, null), Sl(l, t, "target", u.target, u, null)));
        if (a == null || typeof a == "symbol" || typeof a == "boolean") {
          l.removeAttribute(e);
          break;
        }
        a = Cu("" + a), l.setAttribute(e, a);
        break;
      case "onClick":
        a != null && (l.onclick = Yt);
        break;
      case "onScroll":
        a != null && ll("scroll", l);
        break;
      case "onScrollEnd":
        a != null && ll("scrollend", l);
        break;
      case "dangerouslySetInnerHTML":
        if (a != null) {
          if (typeof a != "object" || !("__html" in a))
            throw Error(s(61));
          if (e = a.__html, e != null) {
            if (u.children != null) throw Error(s(60));
            l.innerHTML = e;
          }
        }
        break;
      case "multiple":
        l.multiple = a && typeof a != "function" && typeof a != "symbol";
        break;
      case "muted":
        l.muted = a && typeof a != "function" && typeof a != "symbol";
        break;
      case "suppressContentEditableWarning":
      case "suppressHydrationWarning":
      case "defaultValue":
      case "defaultChecked":
      case "innerHTML":
      case "ref":
        break;
      case "autoFocus":
        break;
      case "xlinkHref":
        if (a == null || typeof a == "function" || typeof a == "boolean" || typeof a == "symbol") {
          l.removeAttribute("xlink:href");
          break;
        }
        e = Cu("" + a), l.setAttributeNS(
          "http://www.w3.org/1999/xlink",
          "xlink:href",
          e
        );
        break;
      case "contentEditable":
      case "spellCheck":
      case "draggable":
      case "value":
      case "autoReverse":
      case "externalResourcesRequired":
      case "focusable":
      case "preserveAlpha":
        a != null && typeof a != "function" && typeof a != "symbol" ? l.setAttribute(e, "" + a) : l.removeAttribute(e);
        break;
      case "inert":
      case "allowFullScreen":
      case "async":
      case "autoPlay":
      case "controls":
      case "default":
      case "defer":
      case "disabled":
      case "disablePictureInPicture":
      case "disableRemotePlayback":
      case "formNoValidate":
      case "hidden":
      case "loop":
      case "noModule":
      case "noValidate":
      case "open":
      case "playsInline":
      case "readOnly":
      case "required":
      case "reversed":
      case "scoped":
      case "seamless":
      case "itemScope":
        a && typeof a != "function" && typeof a != "symbol" ? l.setAttribute(e, "") : l.removeAttribute(e);
        break;
      case "capture":
      case "download":
        a === !0 ? l.setAttribute(e, "") : a !== !1 && a != null && typeof a != "function" && typeof a != "symbol" ? l.setAttribute(e, a) : l.removeAttribute(e);
        break;
      case "cols":
      case "rows":
      case "size":
      case "span":
        a != null && typeof a != "function" && typeof a != "symbol" && !isNaN(a) && 1 <= a ? l.setAttribute(e, a) : l.removeAttribute(e);
        break;
      case "rowSpan":
      case "start":
        a == null || typeof a == "function" || typeof a == "symbol" || isNaN(a) ? l.removeAttribute(e) : l.setAttribute(e, a);
        break;
      case "popover":
        ll("beforetoggle", l), ll("toggle", l), Nu(l, "popover", a);
        break;
      case "xlinkActuate":
        qt(
          l,
          "http://www.w3.org/1999/xlink",
          "xlink:actuate",
          a
        );
        break;
      case "xlinkArcrole":
        qt(
          l,
          "http://www.w3.org/1999/xlink",
          "xlink:arcrole",
          a
        );
        break;
      case "xlinkRole":
        qt(
          l,
          "http://www.w3.org/1999/xlink",
          "xlink:role",
          a
        );
        break;
      case "xlinkShow":
        qt(
          l,
          "http://www.w3.org/1999/xlink",
          "xlink:show",
          a
        );
        break;
      case "xlinkTitle":
        qt(
          l,
          "http://www.w3.org/1999/xlink",
          "xlink:title",
          a
        );
        break;
      case "xlinkType":
        qt(
          l,
          "http://www.w3.org/1999/xlink",
          "xlink:type",
          a
        );
        break;
      case "xmlBase":
        qt(
          l,
          "http://www.w3.org/XML/1998/namespace",
          "xml:base",
          a
        );
        break;
      case "xmlLang":
        qt(
          l,
          "http://www.w3.org/XML/1998/namespace",
          "xml:lang",
          a
        );
        break;
      case "xmlSpace":
        qt(
          l,
          "http://www.w3.org/XML/1998/namespace",
          "xml:space",
          a
        );
        break;
      case "is":
        Nu(l, "is", a);
        break;
      case "innerText":
      case "textContent":
        break;
      default:
        (!(2 < e.length) || e[0] !== "o" && e[0] !== "O" || e[1] !== "n" && e[1] !== "N") && (e = xy.get(e) || e, Nu(l, e, a));
    }
  }
  function tf(l, t, e, a, u, n) {
    switch (e) {
      case "style":
        us(l, a, n);
        break;
      case "dangerouslySetInnerHTML":
        if (a != null) {
          if (typeof a != "object" || !("__html" in a))
            throw Error(s(61));
          if (e = a.__html, e != null) {
            if (u.children != null) throw Error(s(60));
            l.innerHTML = e;
          }
        }
        break;
      case "children":
        typeof a == "string" ? Fe(l, a) : (typeof a == "number" || typeof a == "bigint") && Fe(l, "" + a);
        break;
      case "onScroll":
        a != null && ll("scroll", l);
        break;
      case "onScrollEnd":
        a != null && ll("scrollend", l);
        break;
      case "onClick":
        a != null && (l.onclick = Yt);
        break;
      case "suppressContentEditableWarning":
      case "suppressHydrationWarning":
      case "innerHTML":
      case "ref":
        break;
      case "innerText":
      case "textContent":
        break;
      default:
        if (!Wf.hasOwnProperty(e))
          l: {
            if (e[0] === "o" && e[1] === "n" && (u = e.endsWith("Capture"), t = e.slice(2, u ? e.length - 7 : void 0), n = l[Fl] || null, n = n != null ? n[e] : null, typeof n == "function" && l.removeEventListener(t, n, u), typeof a == "function")) {
              typeof n != "function" && n !== null && (e in l ? l[e] = null : l.hasAttribute(e) && l.removeAttribute(e)), l.addEventListener(t, a, u);
              break l;
            }
            e in l ? l[e] = a : a === !0 ? l.setAttribute(e, "") : Nu(l, e, a);
          }
    }
  }
  function Kl(l, t, e) {
    switch (t) {
      case "div":
      case "span":
      case "svg":
      case "path":
      case "a":
      case "g":
      case "p":
      case "li":
        break;
      case "img":
        ll("error", l), ll("load", l);
        var a = !1, u = !1, n;
        for (n in e)
          if (e.hasOwnProperty(n)) {
            var i = e[n];
            if (i != null)
              switch (n) {
                case "src":
                  a = !0;
                  break;
                case "srcSet":
                  u = !0;
                  break;
                case "children":
                case "dangerouslySetInnerHTML":
                  throw Error(s(137, t));
                default:
                  Sl(l, t, n, i, e, null);
              }
          }
        u && Sl(l, t, "srcSet", e.srcSet, e, null), a && Sl(l, t, "src", e.src, e, null);
        return;
      case "input":
        ll("invalid", l);
        var c = n = i = u = null, o = null, g = null;
        for (a in e)
          if (e.hasOwnProperty(a)) {
            var T = e[a];
            if (T != null)
              switch (a) {
                case "name":
                  u = T;
                  break;
                case "type":
                  i = T;
                  break;
                case "checked":
                  o = T;
                  break;
                case "defaultChecked":
                  g = T;
                  break;
                case "value":
                  n = T;
                  break;
                case "defaultValue":
                  c = T;
                  break;
                case "children":
                case "dangerouslySetInnerHTML":
                  if (T != null)
                    throw Error(s(137, t));
                  break;
                default:
                  Sl(l, t, a, T, e, null);
              }
          }
        ls(
          l,
          n,
          c,
          o,
          g,
          i,
          u,
          !1
        );
        return;
      case "select":
        ll("invalid", l), a = i = n = null;
        for (u in e)
          if (e.hasOwnProperty(u) && (c = e[u], c != null))
            switch (u) {
              case "value":
                n = c;
                break;
              case "defaultValue":
                i = c;
                break;
              case "multiple":
                a = c;
              default:
                Sl(l, t, u, c, e, null);
            }
        t = n, e = i, l.multiple = !!a, t != null ? ke(l, !!a, t, !1) : e != null && ke(l, !!a, e, !0);
        return;
      case "textarea":
        ll("invalid", l), n = u = a = null;
        for (i in e)
          if (e.hasOwnProperty(i) && (c = e[i], c != null))
            switch (i) {
              case "value":
                a = c;
                break;
              case "defaultValue":
                u = c;
                break;
              case "children":
                n = c;
                break;
              case "dangerouslySetInnerHTML":
                if (c != null) throw Error(s(91));
                break;
              default:
                Sl(l, t, i, c, e, null);
            }
        es(l, a, u, n);
        return;
      case "option":
        for (o in e)
          e.hasOwnProperty(o) && (a = e[o], a != null) && (o === "selected" ? l.selected = a && typeof a != "function" && typeof a != "symbol" : Sl(l, t, o, a, e, null));
        return;
      case "dialog":
        ll("beforetoggle", l), ll("toggle", l), ll("cancel", l), ll("close", l);
        break;
      case "iframe":
      case "object":
        ll("load", l);
        break;
      case "video":
      case "audio":
        for (a = 0; a < mu.length; a++)
          ll(mu[a], l);
        break;
      case "image":
        ll("error", l), ll("load", l);
        break;
      case "details":
        ll("toggle", l);
        break;
      case "embed":
      case "source":
      case "link":
        ll("error", l), ll("load", l);
      case "area":
      case "base":
      case "br":
      case "col":
      case "hr":
      case "keygen":
      case "meta":
      case "param":
      case "track":
      case "wbr":
      case "menuitem":
        for (g in e)
          if (e.hasOwnProperty(g) && (a = e[g], a != null))
            switch (g) {
              case "children":
              case "dangerouslySetInnerHTML":
                throw Error(s(137, t));
              default:
                Sl(l, t, g, a, e, null);
            }
        return;
      default:
        if (hi(t)) {
          for (T in e)
            e.hasOwnProperty(T) && (a = e[T], a !== void 0 && tf(
              l,
              t,
              T,
              a,
              e,
              void 0
            ));
          return;
        }
    }
    for (c in e)
      e.hasOwnProperty(c) && (a = e[c], a != null && Sl(l, t, c, a, e, null));
  }
  function em(l, t, e, a) {
    switch (t) {
      case "div":
      case "span":
      case "svg":
      case "path":
      case "a":
      case "g":
      case "p":
      case "li":
        break;
      case "input":
        var u = null, n = null, i = null, c = null, o = null, g = null, T = null;
        for (b in e) {
          var E = e[b];
          if (e.hasOwnProperty(b) && E != null)
            switch (b) {
              case "checked":
                break;
              case "value":
                break;
              case "defaultValue":
                o = E;
              default:
                a.hasOwnProperty(b) || Sl(l, t, b, null, a, E);
            }
        }
        for (var S in a) {
          var b = a[S];
          if (E = e[S], a.hasOwnProperty(S) && (b != null || E != null))
            switch (S) {
              case "type":
                n = b;
                break;
              case "name":
                u = b;
                break;
              case "checked":
                g = b;
                break;
              case "defaultChecked":
                T = b;
                break;
              case "value":
                i = b;
                break;
              case "defaultValue":
                c = b;
                break;
              case "children":
              case "dangerouslySetInnerHTML":
                if (b != null)
                  throw Error(s(137, t));
                break;
              default:
                b !== E && Sl(
                  l,
                  t,
                  S,
                  b,
                  a,
                  E
                );
            }
        }
        yi(
          l,
          i,
          c,
          o,
          g,
          T,
          n,
          u
        );
        return;
      case "select":
        b = i = c = S = null;
        for (n in e)
          if (o = e[n], e.hasOwnProperty(n) && o != null)
            switch (n) {
              case "value":
                break;
              case "multiple":
                b = o;
              default:
                a.hasOwnProperty(n) || Sl(
                  l,
                  t,
                  n,
                  null,
                  a,
                  o
                );
            }
        for (u in a)
          if (n = a[u], o = e[u], a.hasOwnProperty(u) && (n != null || o != null))
            switch (u) {
              case "value":
                S = n;
                break;
              case "defaultValue":
                c = n;
                break;
              case "multiple":
                i = n;
              default:
                n !== o && Sl(
                  l,
                  t,
                  u,
                  n,
                  a,
                  o
                );
            }
        t = c, e = i, a = b, S != null ? ke(l, !!e, S, !1) : !!a != !!e && (t != null ? ke(l, !!e, t, !0) : ke(l, !!e, e ? [] : "", !1));
        return;
      case "textarea":
        b = S = null;
        for (c in e)
          if (u = e[c], e.hasOwnProperty(c) && u != null && !a.hasOwnProperty(c))
            switch (c) {
              case "value":
                break;
              case "children":
                break;
              default:
                Sl(l, t, c, null, a, u);
            }
        for (i in a)
          if (u = a[i], n = e[i], a.hasOwnProperty(i) && (u != null || n != null))
            switch (i) {
              case "value":
                S = u;
                break;
              case "defaultValue":
                b = u;
                break;
              case "children":
                break;
              case "dangerouslySetInnerHTML":
                if (u != null) throw Error(s(91));
                break;
              default:
                u !== n && Sl(l, t, i, u, a, n);
            }
        ts(l, S, b);
        return;
      case "option":
        for (var C in e)
          S = e[C], e.hasOwnProperty(C) && S != null && !a.hasOwnProperty(C) && (C === "selected" ? l.selected = !1 : Sl(
            l,
            t,
            C,
            null,
            a,
            S
          ));
        for (o in a)
          S = a[o], b = e[o], a.hasOwnProperty(o) && S !== b && (S != null || b != null) && (o === "selected" ? l.selected = S && typeof S != "function" && typeof S != "symbol" : Sl(
            l,
            t,
            o,
            S,
            a,
            b
          ));
        return;
      case "img":
      case "link":
      case "area":
      case "base":
      case "br":
      case "col":
      case "embed":
      case "hr":
      case "keygen":
      case "meta":
      case "param":
      case "source":
      case "track":
      case "wbr":
      case "menuitem":
        for (var L in e)
          S = e[L], e.hasOwnProperty(L) && S != null && !a.hasOwnProperty(L) && Sl(l, t, L, null, a, S);
        for (g in a)
          if (S = a[g], b = e[g], a.hasOwnProperty(g) && S !== b && (S != null || b != null))
            switch (g) {
              case "children":
              case "dangerouslySetInnerHTML":
                if (S != null)
                  throw Error(s(137, t));
                break;
              default:
                Sl(
                  l,
                  t,
                  g,
                  S,
                  a,
                  b
                );
            }
        return;
      default:
        if (hi(t)) {
          for (var bl in e)
            S = e[bl], e.hasOwnProperty(bl) && S !== void 0 && !a.hasOwnProperty(bl) && tf(
              l,
              t,
              bl,
              void 0,
              a,
              S
            );
          for (T in a)
            S = a[T], b = e[T], !a.hasOwnProperty(T) || S === b || S === void 0 && b === void 0 || tf(
              l,
              t,
              T,
              S,
              a,
              b
            );
          return;
        }
    }
    for (var h in e)
      S = e[h], e.hasOwnProperty(h) && S != null && !a.hasOwnProperty(h) && Sl(l, t, h, null, a, S);
    for (E in a)
      S = a[E], b = e[E], !a.hasOwnProperty(E) || S === b || S == null && b == null || Sl(l, t, E, S, a, b);
  }
  function ir(l) {
    switch (l) {
      case "css":
      case "script":
      case "font":
      case "img":
      case "image":
      case "input":
      case "link":
        return !0;
      default:
        return !1;
    }
  }
  function am() {
    if (typeof performance.getEntriesByType == "function") {
      for (var l = 0, t = 0, e = performance.getEntriesByType("resource"), a = 0; a < e.length; a++) {
        var u = e[a], n = u.transferSize, i = u.initiatorType, c = u.duration;
        if (n && c && ir(i)) {
          for (i = 0, c = u.responseEnd, a += 1; a < e.length; a++) {
            var o = e[a], g = o.startTime;
            if (g > c) break;
            var T = o.transferSize, E = o.initiatorType;
            T && ir(E) && (o = o.responseEnd, i += T * (o < c ? 1 : (c - g) / (o - g)));
          }
          if (--a, t += 8 * (n + i) / (u.duration / 1e3), l++, 10 < l) break;
        }
      }
      if (0 < l) return t / l / 1e6;
    }
    return navigator.connection && (l = navigator.connection.downlink, typeof l == "number") ? l : 5;
  }
  var ef = null, af = null;
  function Rn(l) {
    return l.nodeType === 9 ? l : l.ownerDocument;
  }
  function cr(l) {
    switch (l) {
      case "http://www.w3.org/2000/svg":
        return 1;
      case "http://www.w3.org/1998/Math/MathML":
        return 2;
      default:
        return 0;
    }
  }
  function fr(l, t) {
    if (l === 0)
      switch (t) {
        case "svg":
          return 1;
        case "math":
          return 2;
        default:
          return 0;
      }
    return l === 1 && t === "foreignObject" ? 0 : l;
  }
  function uf(l, t) {
    return l === "textarea" || l === "noscript" || typeof t.children == "string" || typeof t.children == "number" || typeof t.children == "bigint" || typeof t.dangerouslySetInnerHTML == "object" && t.dangerouslySetInnerHTML !== null && t.dangerouslySetInnerHTML.__html != null;
  }
  var nf = null;
  function um() {
    var l = window.event;
    return l && l.type === "popstate" ? l === nf ? !1 : (nf = l, !0) : (nf = null, !1);
  }
  var sr = typeof setTimeout == "function" ? setTimeout : void 0, nm = typeof clearTimeout == "function" ? clearTimeout : void 0, or = typeof Promise == "function" ? Promise : void 0, im = typeof queueMicrotask == "function" ? queueMicrotask : typeof or < "u" ? function(l) {
    return or.resolve(null).then(l).catch(cm);
  } : sr;
  function cm(l) {
    setTimeout(function() {
      throw l;
    });
  }
  function pe(l) {
    return l === "head";
  }
  function dr(l, t) {
    var e = t, a = 0;
    do {
      var u = e.nextSibling;
      if (l.removeChild(e), u && u.nodeType === 8)
        if (e = u.data, e === "/$" || e === "/&") {
          if (a === 0) {
            l.removeChild(u), Da(t);
            return;
          }
          a--;
        } else if (e === "$" || e === "$?" || e === "$~" || e === "$!" || e === "&")
          a++;
        else if (e === "html")
          vu(l.ownerDocument.documentElement);
        else if (e === "head") {
          e = l.ownerDocument.head, vu(e);
          for (var n = e.firstChild; n; ) {
            var i = n.nextSibling, c = n.nodeName;
            n[Ha] || c === "SCRIPT" || c === "STYLE" || c === "LINK" && n.rel.toLowerCase() === "stylesheet" || e.removeChild(n), n = i;
          }
        } else
          e === "body" && vu(l.ownerDocument.body);
      e = u;
    } while (e);
    Da(t);
  }
  function rr(l, t) {
    var e = l;
    l = 0;
    do {
      var a = e.nextSibling;
      if (e.nodeType === 1 ? t ? (e._stashedDisplay = e.style.display, e.style.display = "none") : (e.style.display = e._stashedDisplay || "", e.getAttribute("style") === "" && e.removeAttribute("style")) : e.nodeType === 3 && (t ? (e._stashedText = e.nodeValue, e.nodeValue = "") : e.nodeValue = e._stashedText || ""), a && a.nodeType === 8)
        if (e = a.data, e === "/$") {
          if (l === 0) break;
          l--;
        } else
          e !== "$" && e !== "$?" && e !== "$~" && e !== "$!" || l++;
      e = a;
    } while (e);
  }
  function cf(l) {
    var t = l.firstChild;
    for (t && t.nodeType === 10 && (t = t.nextSibling); t; ) {
      var e = t;
      switch (t = t.nextSibling, e.nodeName) {
        case "HTML":
        case "HEAD":
        case "BODY":
          cf(e), di(e);
          continue;
        case "SCRIPT":
        case "STYLE":
          continue;
        case "LINK":
          if (e.rel.toLowerCase() === "stylesheet") continue;
      }
      l.removeChild(e);
    }
  }
  function fm(l, t, e, a) {
    for (; l.nodeType === 1; ) {
      var u = e;
      if (l.nodeName.toLowerCase() !== t.toLowerCase()) {
        if (!a && (l.nodeName !== "INPUT" || l.type !== "hidden"))
          break;
      } else if (a) {
        if (!l[Ha])
          switch (t) {
            case "meta":
              if (!l.hasAttribute("itemprop")) break;
              return l;
            case "link":
              if (n = l.getAttribute("rel"), n === "stylesheet" && l.hasAttribute("data-precedence"))
                break;
              if (n !== u.rel || l.getAttribute("href") !== (u.href == null || u.href === "" ? null : u.href) || l.getAttribute("crossorigin") !== (u.crossOrigin == null ? null : u.crossOrigin) || l.getAttribute("title") !== (u.title == null ? null : u.title))
                break;
              return l;
            case "style":
              if (l.hasAttribute("data-precedence")) break;
              return l;
            case "script":
              if (n = l.getAttribute("src"), (n !== (u.src == null ? null : u.src) || l.getAttribute("type") !== (u.type == null ? null : u.type) || l.getAttribute("crossorigin") !== (u.crossOrigin == null ? null : u.crossOrigin)) && n && l.hasAttribute("async") && !l.hasAttribute("itemprop"))
                break;
              return l;
            default:
              return l;
          }
      } else if (t === "input" && l.type === "hidden") {
        var n = u.name == null ? null : "" + u.name;
        if (u.type === "hidden" && l.getAttribute("name") === n)
          return l;
      } else return l;
      if (l = At(l.nextSibling), l === null) break;
    }
    return null;
  }
  function sm(l, t, e) {
    if (t === "") return null;
    for (; l.nodeType !== 3; )
      if ((l.nodeType !== 1 || l.nodeName !== "INPUT" || l.type !== "hidden") && !e || (l = At(l.nextSibling), l === null)) return null;
    return l;
  }
  function yr(l, t) {
    for (; l.nodeType !== 8; )
      if ((l.nodeType !== 1 || l.nodeName !== "INPUT" || l.type !== "hidden") && !t || (l = At(l.nextSibling), l === null)) return null;
    return l;
  }
  function ff(l) {
    return l.data === "$?" || l.data === "$~";
  }
  function sf(l) {
    return l.data === "$!" || l.data === "$?" && l.ownerDocument.readyState !== "loading";
  }
  function om(l, t) {
    var e = l.ownerDocument;
    if (l.data === "$~") l._reactRetry = t;
    else if (l.data !== "$?" || e.readyState !== "loading")
      t();
    else {
      var a = function() {
        t(), e.removeEventListener("DOMContentLoaded", a);
      };
      e.addEventListener("DOMContentLoaded", a), l._reactRetry = a;
    }
  }
  function At(l) {
    for (; l != null; l = l.nextSibling) {
      var t = l.nodeType;
      if (t === 1 || t === 3) break;
      if (t === 8) {
        if (t = l.data, t === "$" || t === "$!" || t === "$?" || t === "$~" || t === "&" || t === "F!" || t === "F")
          break;
        if (t === "/$" || t === "/&") return null;
      }
    }
    return l;
  }
  var of = null;
  function mr(l) {
    l = l.nextSibling;
    for (var t = 0; l; ) {
      if (l.nodeType === 8) {
        var e = l.data;
        if (e === "/$" || e === "/&") {
          if (t === 0)
            return At(l.nextSibling);
          t--;
        } else
          e !== "$" && e !== "$!" && e !== "$?" && e !== "$~" && e !== "&" || t++;
      }
      l = l.nextSibling;
    }
    return null;
  }
  function hr(l) {
    l = l.previousSibling;
    for (var t = 0; l; ) {
      if (l.nodeType === 8) {
        var e = l.data;
        if (e === "$" || e === "$!" || e === "$?" || e === "$~" || e === "&") {
          if (t === 0) return l;
          t--;
        } else e !== "/$" && e !== "/&" || t++;
      }
      l = l.previousSibling;
    }
    return null;
  }
  function vr(l, t, e) {
    switch (t = Rn(e), l) {
      case "html":
        if (l = t.documentElement, !l) throw Error(s(452));
        return l;
      case "head":
        if (l = t.head, !l) throw Error(s(453));
        return l;
      case "body":
        if (l = t.body, !l) throw Error(s(454));
        return l;
      default:
        throw Error(s(451));
    }
  }
  function vu(l) {
    for (var t = l.attributes; t.length; )
      l.removeAttributeNode(t[0]);
    di(l);
  }
  var Et = /* @__PURE__ */ new Map(), gr = /* @__PURE__ */ new Set();
  function Nn(l) {
    return typeof l.getRootNode == "function" ? l.getRootNode() : l.nodeType === 9 ? l : l.ownerDocument;
  }
  var le = M.d;
  M.d = {
    f: dm,
    r: rm,
    D: ym,
    C: mm,
    L: hm,
    m: vm,
    X: Sm,
    S: gm,
    M: bm
  };
  function dm() {
    var l = le.f(), t = An();
    return l || t;
  }
  function rm(l) {
    var t = we(l);
    t !== null && t.tag === 5 && t.type === "form" ? Ho(t) : le.r(l);
  }
  var _a = typeof document > "u" ? null : document;
  function Sr(l, t, e) {
    var a = _a;
    if (a && typeof t == "string" && t) {
      var u = vt(t);
      u = 'link[rel="' + l + '"][href="' + u + '"]', typeof e == "string" && (u += '[crossorigin="' + e + '"]'), gr.has(u) || (gr.add(u), l = { rel: l, crossOrigin: e, href: t }, a.querySelector(u) === null && (t = a.createElement("link"), Kl(t, "link", l), Ql(t), a.head.appendChild(t)));
    }
  }
  function ym(l) {
    le.D(l), Sr("dns-prefetch", l, null);
  }
  function mm(l, t) {
    le.C(l, t), Sr("preconnect", l, t);
  }
  function hm(l, t, e) {
    le.L(l, t, e);
    var a = _a;
    if (a && l && t) {
      var u = 'link[rel="preload"][as="' + vt(t) + '"]';
      t === "image" && e && e.imageSrcSet ? (u += '[imagesrcset="' + vt(
        e.imageSrcSet
      ) + '"]', typeof e.imageSizes == "string" && (u += '[imagesizes="' + vt(
        e.imageSizes
      ) + '"]')) : u += '[href="' + vt(l) + '"]';
      var n = u;
      switch (t) {
        case "style":
          n = Oa(l);
          break;
        case "script":
          n = Ma(l);
      }
      Et.has(n) || (l = N(
        {
          rel: "preload",
          href: t === "image" && e && e.imageSrcSet ? void 0 : l,
          as: t
        },
        e
      ), Et.set(n, l), a.querySelector(u) !== null || t === "style" && a.querySelector(gu(n)) || t === "script" && a.querySelector(Su(n)) || (t = a.createElement("link"), Kl(t, "link", l), Ql(t), a.head.appendChild(t)));
    }
  }
  function vm(l, t) {
    le.m(l, t);
    var e = _a;
    if (e && l) {
      var a = t && typeof t.as == "string" ? t.as : "script", u = 'link[rel="modulepreload"][as="' + vt(a) + '"][href="' + vt(l) + '"]', n = u;
      switch (a) {
        case "audioworklet":
        case "paintworklet":
        case "serviceworker":
        case "sharedworker":
        case "worker":
        case "script":
          n = Ma(l);
      }
      if (!Et.has(n) && (l = N({ rel: "modulepreload", href: l }, t), Et.set(n, l), e.querySelector(u) === null)) {
        switch (a) {
          case "audioworklet":
          case "paintworklet":
          case "serviceworker":
          case "sharedworker":
          case "worker":
          case "script":
            if (e.querySelector(Su(n)))
              return;
        }
        a = e.createElement("link"), Kl(a, "link", l), Ql(a), e.head.appendChild(a);
      }
    }
  }
  function gm(l, t, e) {
    le.S(l, t, e);
    var a = _a;
    if (a && l) {
      var u = $e(a).hoistableStyles, n = Oa(l);
      t = t || "default";
      var i = u.get(n);
      if (!i) {
        var c = { loading: 0, preload: null };
        if (i = a.querySelector(
          gu(n)
        ))
          c.loading = 5;
        else {
          l = N(
            { rel: "stylesheet", href: l, "data-precedence": t },
            e
          ), (e = Et.get(n)) && df(l, e);
          var o = i = a.createElement("link");
          Ql(o), Kl(o, "link", l), o._p = new Promise(function(g, T) {
            o.onload = g, o.onerror = T;
          }), o.addEventListener("load", function() {
            c.loading |= 1;
          }), o.addEventListener("error", function() {
            c.loading |= 2;
          }), c.loading |= 4, jn(i, t, a);
        }
        i = {
          type: "stylesheet",
          instance: i,
          count: 1,
          state: c
        }, u.set(n, i);
      }
    }
  }
  function Sm(l, t) {
    le.X(l, t);
    var e = _a;
    if (e && l) {
      var a = $e(e).hoistableScripts, u = Ma(l), n = a.get(u);
      n || (n = e.querySelector(Su(u)), n || (l = N({ src: l, async: !0 }, t), (t = Et.get(u)) && rf(l, t), n = e.createElement("script"), Ql(n), Kl(n, "link", l), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function bm(l, t) {
    le.M(l, t);
    var e = _a;
    if (e && l) {
      var a = $e(e).hoistableScripts, u = Ma(l), n = a.get(u);
      n || (n = e.querySelector(Su(u)), n || (l = N({ src: l, async: !0, type: "module" }, t), (t = Et.get(u)) && rf(l, t), n = e.createElement("script"), Ql(n), Kl(n, "link", l), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function br(l, t, e, a) {
    var u = (u = I.current) ? Nn(u) : null;
    if (!u) throw Error(s(446));
    switch (l) {
      case "meta":
      case "title":
        return null;
      case "style":
        return typeof e.precedence == "string" && typeof e.href == "string" ? (t = Oa(e.href), e = $e(
          u
        ).hoistableStyles, a = e.get(t), a || (a = {
          type: "style",
          instance: null,
          count: 0,
          state: null
        }, e.set(t, a)), a) : { type: "void", instance: null, count: 0, state: null };
      case "link":
        if (e.rel === "stylesheet" && typeof e.href == "string" && typeof e.precedence == "string") {
          l = Oa(e.href);
          var n = $e(
            u
          ).hoistableStyles, i = n.get(l);
          if (i || (u = u.ownerDocument || u, i = {
            type: "stylesheet",
            instance: null,
            count: 0,
            state: { loading: 0, preload: null }
          }, n.set(l, i), (n = u.querySelector(
            gu(l)
          )) && !n._p && (i.instance = n, i.state.loading = 5), Et.has(l) || (e = {
            rel: "preload",
            as: "style",
            href: e.href,
            crossOrigin: e.crossOrigin,
            integrity: e.integrity,
            media: e.media,
            hrefLang: e.hrefLang,
            referrerPolicy: e.referrerPolicy
          }, Et.set(l, e), n || pm(
            u,
            l,
            e,
            i.state
          ))), t && a === null)
            throw Error(s(528, ""));
          return i;
        }
        if (t && a !== null)
          throw Error(s(529, ""));
        return null;
      case "script":
        return t = e.async, e = e.src, typeof e == "string" && t && typeof t != "function" && typeof t != "symbol" ? (t = Ma(e), e = $e(
          u
        ).hoistableScripts, a = e.get(t), a || (a = {
          type: "script",
          instance: null,
          count: 0,
          state: null
        }, e.set(t, a)), a) : { type: "void", instance: null, count: 0, state: null };
      default:
        throw Error(s(444, l));
    }
  }
  function Oa(l) {
    return 'href="' + vt(l) + '"';
  }
  function gu(l) {
    return 'link[rel="stylesheet"][' + l + "]";
  }
  function pr(l) {
    return N({}, l, {
      "data-precedence": l.precedence,
      precedence: null
    });
  }
  function pm(l, t, e, a) {
    l.querySelector('link[rel="preload"][as="style"][' + t + "]") ? a.loading = 1 : (t = l.createElement("link"), a.preload = t, t.addEventListener("load", function() {
      return a.loading |= 1;
    }), t.addEventListener("error", function() {
      return a.loading |= 2;
    }), Kl(t, "link", e), Ql(t), l.head.appendChild(t));
  }
  function Ma(l) {
    return '[src="' + vt(l) + '"]';
  }
  function Su(l) {
    return "script[async]" + l;
  }
  function zr(l, t, e) {
    if (t.count++, t.instance === null)
      switch (t.type) {
        case "style":
          var a = l.querySelector(
            'style[data-href~="' + vt(e.href) + '"]'
          );
          if (a)
            return t.instance = a, Ql(a), a;
          var u = N({}, e, {
            "data-href": e.href,
            "data-precedence": e.precedence,
            href: null,
            precedence: null
          });
          return a = (l.ownerDocument || l).createElement(
            "style"
          ), Ql(a), Kl(a, "style", u), jn(a, e.precedence, l), t.instance = a;
        case "stylesheet":
          u = Oa(e.href);
          var n = l.querySelector(
            gu(u)
          );
          if (n)
            return t.state.loading |= 4, t.instance = n, Ql(n), n;
          a = pr(e), (u = Et.get(u)) && df(a, u), n = (l.ownerDocument || l).createElement("link"), Ql(n);
          var i = n;
          return i._p = new Promise(function(c, o) {
            i.onload = c, i.onerror = o;
          }), Kl(n, "link", a), t.state.loading |= 4, jn(n, e.precedence, l), t.instance = n;
        case "script":
          return n = Ma(e.src), (u = l.querySelector(
            Su(n)
          )) ? (t.instance = u, Ql(u), u) : (a = e, (u = Et.get(n)) && (a = N({}, e), rf(a, u)), l = l.ownerDocument || l, u = l.createElement("script"), Ql(u), Kl(u, "link", a), l.head.appendChild(u), t.instance = u);
        case "void":
          return null;
        default:
          throw Error(s(443, t.type));
      }
    else
      t.type === "stylesheet" && (t.state.loading & 4) === 0 && (a = t.instance, t.state.loading |= 4, jn(a, e.precedence, l));
    return t.instance;
  }
  function jn(l, t, e) {
    for (var a = e.querySelectorAll(
      'link[rel="stylesheet"][data-precedence],style[data-precedence]'
    ), u = a.length ? a[a.length - 1] : null, n = u, i = 0; i < a.length; i++) {
      var c = a[i];
      if (c.dataset.precedence === t) n = c;
      else if (n !== u) break;
    }
    n ? n.parentNode.insertBefore(l, n.nextSibling) : (t = e.nodeType === 9 ? e.head : e, t.insertBefore(l, t.firstChild));
  }
  function df(l, t) {
    l.crossOrigin == null && (l.crossOrigin = t.crossOrigin), l.referrerPolicy == null && (l.referrerPolicy = t.referrerPolicy), l.title == null && (l.title = t.title);
  }
  function rf(l, t) {
    l.crossOrigin == null && (l.crossOrigin = t.crossOrigin), l.referrerPolicy == null && (l.referrerPolicy = t.referrerPolicy), l.integrity == null && (l.integrity = t.integrity);
  }
  var Hn = null;
  function Tr(l, t, e) {
    if (Hn === null) {
      var a = /* @__PURE__ */ new Map(), u = Hn = /* @__PURE__ */ new Map();
      u.set(e, a);
    } else
      u = Hn, a = u.get(e), a || (a = /* @__PURE__ */ new Map(), u.set(e, a));
    if (a.has(l)) return a;
    for (a.set(l, null), e = e.getElementsByTagName(l), u = 0; u < e.length; u++) {
      var n = e[u];
      if (!(n[Ha] || n[Xl] || l === "link" && n.getAttribute("rel") === "stylesheet") && n.namespaceURI !== "http://www.w3.org/2000/svg") {
        var i = n.getAttribute(t) || "";
        i = l + i;
        var c = a.get(i);
        c ? c.push(n) : a.set(i, [n]);
      }
    }
    return a;
  }
  function Ar(l, t, e) {
    l = l.ownerDocument || l, l.head.insertBefore(
      e,
      t === "title" ? l.querySelector("head > title") : null
    );
  }
  function zm(l, t, e) {
    if (e === 1 || t.itemProp != null) return !1;
    switch (l) {
      case "meta":
      case "title":
        return !0;
      case "style":
        if (typeof t.precedence != "string" || typeof t.href != "string" || t.href === "")
          break;
        return !0;
      case "link":
        if (typeof t.rel != "string" || typeof t.href != "string" || t.href === "" || t.onLoad || t.onError)
          break;
        return t.rel === "stylesheet" ? (l = t.disabled, typeof t.precedence == "string" && l == null) : !0;
      case "script":
        if (t.async && typeof t.async != "function" && typeof t.async != "symbol" && !t.onLoad && !t.onError && t.src && typeof t.src == "string")
          return !0;
    }
    return !1;
  }
  function Er(l) {
    return !(l.type === "stylesheet" && (l.state.loading & 3) === 0);
  }
  function Tm(l, t, e, a) {
    if (e.type === "stylesheet" && (typeof a.media != "string" || matchMedia(a.media).matches !== !1) && (e.state.loading & 4) === 0) {
      if (e.instance === null) {
        var u = Oa(a.href), n = t.querySelector(
          gu(u)
        );
        if (n) {
          t = n._p, t !== null && typeof t == "object" && typeof t.then == "function" && (l.count++, l = Cn.bind(l), t.then(l, l)), e.state.loading |= 4, e.instance = n, Ql(n);
          return;
        }
        n = t.ownerDocument || t, a = pr(a), (u = Et.get(u)) && df(a, u), n = n.createElement("link"), Ql(n);
        var i = n;
        i._p = new Promise(function(c, o) {
          i.onload = c, i.onerror = o;
        }), Kl(n, "link", a), e.instance = n;
      }
      l.stylesheets === null && (l.stylesheets = /* @__PURE__ */ new Map()), l.stylesheets.set(e, t), (t = e.state.preload) && (e.state.loading & 3) === 0 && (l.count++, e = Cn.bind(l), t.addEventListener("load", e), t.addEventListener("error", e));
    }
  }
  var yf = 0;
  function Am(l, t) {
    return l.stylesheets && l.count === 0 && qn(l, l.stylesheets), 0 < l.count || 0 < l.imgCount ? function(e) {
      var a = setTimeout(function() {
        if (l.stylesheets && qn(l, l.stylesheets), l.unsuspend) {
          var n = l.unsuspend;
          l.unsuspend = null, n();
        }
      }, 6e4 + t);
      0 < l.imgBytes && yf === 0 && (yf = 62500 * am());
      var u = setTimeout(
        function() {
          if (l.waitingForImages = !1, l.count === 0 && (l.stylesheets && qn(l, l.stylesheets), l.unsuspend)) {
            var n = l.unsuspend;
            l.unsuspend = null, n();
          }
        },
        (l.imgBytes > yf ? 50 : 800) + t
      );
      return l.unsuspend = e, function() {
        l.unsuspend = null, clearTimeout(a), clearTimeout(u);
      };
    } : null;
  }
  function Cn() {
    if (this.count--, this.count === 0 && (this.imgCount === 0 || !this.waitingForImages)) {
      if (this.stylesheets) qn(this, this.stylesheets);
      else if (this.unsuspend) {
        var l = this.unsuspend;
        this.unsuspend = null, l();
      }
    }
  }
  var Bn = null;
  function qn(l, t) {
    l.stylesheets = null, l.unsuspend !== null && (l.count++, Bn = /* @__PURE__ */ new Map(), t.forEach(Em, l), Bn = null, Cn.call(l));
  }
  function Em(l, t) {
    if (!(t.state.loading & 4)) {
      var e = Bn.get(l);
      if (e) var a = e.get(null);
      else {
        e = /* @__PURE__ */ new Map(), Bn.set(l, e);
        for (var u = l.querySelectorAll(
          "link[data-precedence],style[data-precedence]"
        ), n = 0; n < u.length; n++) {
          var i = u[n];
          (i.nodeName === "LINK" || i.getAttribute("media") !== "not all") && (e.set(i.dataset.precedence, i), a = i);
        }
        a && e.set(null, a);
      }
      u = t.instance, i = u.getAttribute("data-precedence"), n = e.get(i) || a, n === a && e.set(null, u), e.set(i, u), this.count++, a = Cn.bind(this), u.addEventListener("load", a), u.addEventListener("error", a), n ? n.parentNode.insertBefore(u, n.nextSibling) : (l = l.nodeType === 9 ? l.head : l, l.insertBefore(u, l.firstChild)), t.state.loading |= 4;
    }
  }
  var bu = {
    $$typeof: sl,
    Provider: null,
    Consumer: null,
    _currentValue: G,
    _currentValue2: G,
    _threadCount: 0
  };
  function _m(l, t, e, a, u, n, i, c, o) {
    this.tag = 1, this.containerInfo = l, this.pingCache = this.current = this.pendingChildren = null, this.timeoutHandle = -1, this.callbackNode = this.next = this.pendingContext = this.context = this.cancelPendingCommit = null, this.callbackPriority = 0, this.expirationTimes = ci(-1), this.entangledLanes = this.shellSuspendCounter = this.errorRecoveryDisabledLanes = this.expiredLanes = this.warmLanes = this.pingedLanes = this.suspendedLanes = this.pendingLanes = 0, this.entanglements = ci(0), this.hiddenUpdates = ci(null), this.identifierPrefix = a, this.onUncaughtError = u, this.onCaughtError = n, this.onRecoverableError = i, this.pooledCache = null, this.pooledCacheLanes = 0, this.formState = o, this.incompleteTransitions = /* @__PURE__ */ new Map();
  }
  function _r(l, t, e, a, u, n, i, c, o, g, T, E) {
    return l = new _m(
      l,
      t,
      e,
      i,
      o,
      g,
      T,
      E,
      c
    ), t = 1, n === !0 && (t |= 24), n = ft(3, null, null, t), l.current = n, n.stateNode = l, t = Ki(), t.refCount++, l.pooledCache = t, t.refCount++, n.memoizedState = {
      element: a,
      isDehydrated: e,
      cache: t
    }, Wi(n), l;
  }
  function Or(l) {
    return l ? (l = ua, l) : ua;
  }
  function Mr(l, t, e, a, u, n) {
    u = Or(u), a.context === null ? a.context = u : a.pendingContext = u, a = se(t), a.payload = { element: e }, n = n === void 0 ? null : n, n !== null && (a.callback = n), e = oe(l, a, t), e !== null && (at(e, l, t), Fa(e, l, t));
  }
  function Dr(l, t) {
    if (l = l.memoizedState, l !== null && l.dehydrated !== null) {
      var e = l.retryLane;
      l.retryLane = e !== 0 && e < t ? e : t;
    }
  }
  function mf(l, t) {
    Dr(l, t), (l = l.alternate) && Dr(l, t);
  }
  function xr(l) {
    if (l.tag === 13 || l.tag === 31) {
      var t = Ne(l, 67108864);
      t !== null && at(t, l, 67108864), mf(l, 67108864);
    }
  }
  function Ur(l) {
    if (l.tag === 13 || l.tag === 31) {
      var t = yt();
      t = fi(t);
      var e = Ne(l, t);
      e !== null && at(e, l, t), mf(l, t);
    }
  }
  var Yn = !0;
  function Om(l, t, e, a) {
    var u = m.T;
    m.T = null;
    var n = M.p;
    try {
      M.p = 2, hf(l, t, e, a);
    } finally {
      M.p = n, m.T = u;
    }
  }
  function Mm(l, t, e, a) {
    var u = m.T;
    m.T = null;
    var n = M.p;
    try {
      M.p = 8, hf(l, t, e, a);
    } finally {
      M.p = n, m.T = u;
    }
  }
  function hf(l, t, e, a) {
    if (Yn) {
      var u = vf(a);
      if (u === null)
        lf(
          l,
          t,
          a,
          Qn,
          e
        ), Nr(l, a);
      else if (xm(
        u,
        l,
        t,
        e,
        a
      ))
        a.stopPropagation();
      else if (Nr(l, a), t & 4 && -1 < Dm.indexOf(l)) {
        for (; u !== null; ) {
          var n = we(u);
          if (n !== null)
            switch (n.tag) {
              case 3:
                if (n = n.stateNode, n.current.memoizedState.isDehydrated) {
                  var i = Me(n.pendingLanes);
                  if (i !== 0) {
                    var c = n;
                    for (c.pendingLanes |= 2, c.entangledLanes |= 2; i; ) {
                      var o = 1 << 31 - it(i);
                      c.entanglements[1] |= o, i &= ~o;
                    }
                    Ct(n), (ol & 6) === 0 && (zn = ut() + 500, yu(0));
                  }
                }
                break;
              case 31:
              case 13:
                c = Ne(n, 2), c !== null && at(c, n, 2), An(), mf(n, 2);
            }
          if (n = vf(a), n === null && lf(
            l,
            t,
            a,
            Qn,
            e
          ), n === u) break;
          u = n;
        }
        u !== null && a.stopPropagation();
      } else
        lf(
          l,
          t,
          a,
          null,
          e
        );
    }
  }
  function vf(l) {
    return l = gi(l), gf(l);
  }
  var Qn = null;
  function gf(l) {
    if (Qn = null, l = Je(l), l !== null) {
      var t = H(l);
      if (t === null) l = null;
      else {
        var e = t.tag;
        if (e === 13) {
          if (l = D(t), l !== null) return l;
          l = null;
        } else if (e === 31) {
          if (l = Q(t), l !== null) return l;
          l = null;
        } else if (e === 3) {
          if (t.stateNode.current.memoizedState.isDehydrated)
            return t.tag === 3 ? t.stateNode.containerInfo : null;
          l = null;
        } else t !== l && (l = null);
      }
    }
    return Qn = l, null;
  }
  function Rr(l) {
    switch (l) {
      case "beforetoggle":
      case "cancel":
      case "click":
      case "close":
      case "contextmenu":
      case "copy":
      case "cut":
      case "auxclick":
      case "dblclick":
      case "dragend":
      case "dragstart":
      case "drop":
      case "focusin":
      case "focusout":
      case "input":
      case "invalid":
      case "keydown":
      case "keypress":
      case "keyup":
      case "mousedown":
      case "mouseup":
      case "paste":
      case "pause":
      case "play":
      case "pointercancel":
      case "pointerdown":
      case "pointerup":
      case "ratechange":
      case "reset":
      case "resize":
      case "seeked":
      case "submit":
      case "toggle":
      case "touchcancel":
      case "touchend":
      case "touchstart":
      case "volumechange":
      case "change":
      case "selectionchange":
      case "textInput":
      case "compositionstart":
      case "compositionend":
      case "compositionupdate":
      case "beforeblur":
      case "afterblur":
      case "beforeinput":
      case "blur":
      case "fullscreenchange":
      case "focus":
      case "hashchange":
      case "popstate":
      case "select":
      case "selectstart":
        return 2;
      case "drag":
      case "dragenter":
      case "dragexit":
      case "dragleave":
      case "dragover":
      case "mousemove":
      case "mouseout":
      case "mouseover":
      case "pointermove":
      case "pointerout":
      case "pointerover":
      case "scroll":
      case "touchmove":
      case "wheel":
      case "mouseenter":
      case "mouseleave":
      case "pointerenter":
      case "pointerleave":
        return 8;
      case "message":
        switch (yy()) {
          case Yf:
            return 2;
          case Qf:
            return 8;
          case Mu:
          case my:
            return 32;
          case Gf:
            return 268435456;
          default:
            return 32;
        }
      default:
        return 32;
    }
  }
  var Sf = !1, ze = null, Te = null, Ae = null, pu = /* @__PURE__ */ new Map(), zu = /* @__PURE__ */ new Map(), Ee = [], Dm = "mousedown mouseup touchcancel touchend touchstart auxclick dblclick pointercancel pointerdown pointerup dragend dragstart drop compositionend compositionstart keydown keypress keyup input textInput copy cut paste click change contextmenu reset".split(
    " "
  );
  function Nr(l, t) {
    switch (l) {
      case "focusin":
      case "focusout":
        ze = null;
        break;
      case "dragenter":
      case "dragleave":
        Te = null;
        break;
      case "mouseover":
      case "mouseout":
        Ae = null;
        break;
      case "pointerover":
      case "pointerout":
        pu.delete(t.pointerId);
        break;
      case "gotpointercapture":
      case "lostpointercapture":
        zu.delete(t.pointerId);
    }
  }
  function Tu(l, t, e, a, u, n) {
    return l === null || l.nativeEvent !== n ? (l = {
      blockedOn: t,
      domEventName: e,
      eventSystemFlags: a,
      nativeEvent: n,
      targetContainers: [u]
    }, t !== null && (t = we(t), t !== null && xr(t)), l) : (l.eventSystemFlags |= a, t = l.targetContainers, u !== null && t.indexOf(u) === -1 && t.push(u), l);
  }
  function xm(l, t, e, a, u) {
    switch (t) {
      case "focusin":
        return ze = Tu(
          ze,
          l,
          t,
          e,
          a,
          u
        ), !0;
      case "dragenter":
        return Te = Tu(
          Te,
          l,
          t,
          e,
          a,
          u
        ), !0;
      case "mouseover":
        return Ae = Tu(
          Ae,
          l,
          t,
          e,
          a,
          u
        ), !0;
      case "pointerover":
        var n = u.pointerId;
        return pu.set(
          n,
          Tu(
            pu.get(n) || null,
            l,
            t,
            e,
            a,
            u
          )
        ), !0;
      case "gotpointercapture":
        return n = u.pointerId, zu.set(
          n,
          Tu(
            zu.get(n) || null,
            l,
            t,
            e,
            a,
            u
          )
        ), !0;
    }
    return !1;
  }
  function jr(l) {
    var t = Je(l.target);
    if (t !== null) {
      var e = H(t);
      if (e !== null) {
        if (t = e.tag, t === 13) {
          if (t = D(e), t !== null) {
            l.blockedOn = t, Jf(l.priority, function() {
              Ur(e);
            });
            return;
          }
        } else if (t === 31) {
          if (t = Q(e), t !== null) {
            l.blockedOn = t, Jf(l.priority, function() {
              Ur(e);
            });
            return;
          }
        } else if (t === 3 && e.stateNode.current.memoizedState.isDehydrated) {
          l.blockedOn = e.tag === 3 ? e.stateNode.containerInfo : null;
          return;
        }
      }
    }
    l.blockedOn = null;
  }
  function Gn(l) {
    if (l.blockedOn !== null) return !1;
    for (var t = l.targetContainers; 0 < t.length; ) {
      var e = vf(l.nativeEvent);
      if (e === null) {
        e = l.nativeEvent;
        var a = new e.constructor(
          e.type,
          e
        );
        vi = a, e.target.dispatchEvent(a), vi = null;
      } else
        return t = we(e), t !== null && xr(t), l.blockedOn = e, !1;
      t.shift();
    }
    return !0;
  }
  function Hr(l, t, e) {
    Gn(l) && e.delete(t);
  }
  function Um() {
    Sf = !1, ze !== null && Gn(ze) && (ze = null), Te !== null && Gn(Te) && (Te = null), Ae !== null && Gn(Ae) && (Ae = null), pu.forEach(Hr), zu.forEach(Hr);
  }
  function Xn(l, t) {
    l.blockedOn === t && (l.blockedOn = null, Sf || (Sf = !0, f.unstable_scheduleCallback(
      f.unstable_NormalPriority,
      Um
    )));
  }
  var Zn = null;
  function Cr(l) {
    Zn !== l && (Zn = l, f.unstable_scheduleCallback(
      f.unstable_NormalPriority,
      function() {
        Zn === l && (Zn = null);
        for (var t = 0; t < l.length; t += 3) {
          var e = l[t], a = l[t + 1], u = l[t + 2];
          if (typeof a != "function") {
            if (gf(a || e) === null)
              continue;
            break;
          }
          var n = we(e);
          n !== null && (l.splice(t, 3), t -= 3, hc(
            n,
            {
              pending: !0,
              data: u,
              method: e.method,
              action: a
            },
            a,
            u
          ));
        }
      }
    ));
  }
  function Da(l) {
    function t(o) {
      return Xn(o, l);
    }
    ze !== null && Xn(ze, l), Te !== null && Xn(Te, l), Ae !== null && Xn(Ae, l), pu.forEach(t), zu.forEach(t);
    for (var e = 0; e < Ee.length; e++) {
      var a = Ee[e];
      a.blockedOn === l && (a.blockedOn = null);
    }
    for (; 0 < Ee.length && (e = Ee[0], e.blockedOn === null); )
      jr(e), e.blockedOn === null && Ee.shift();
    if (e = (l.ownerDocument || l).$$reactFormReplay, e != null)
      for (a = 0; a < e.length; a += 3) {
        var u = e[a], n = e[a + 1], i = u[Fl] || null;
        if (typeof n == "function")
          i || Cr(e);
        else if (i) {
          var c = null;
          if (n && n.hasAttribute("formAction")) {
            if (u = n, i = n[Fl] || null)
              c = i.formAction;
            else if (gf(u) !== null) continue;
          } else c = i.action;
          typeof c == "function" ? e[a + 1] = c : (e.splice(a, 3), a -= 3), Cr(e);
        }
      }
  }
  function Br() {
    function l(n) {
      n.canIntercept && n.info === "react-transition" && n.intercept({
        handler: function() {
          return new Promise(function(i) {
            return u = i;
          });
        },
        focusReset: "manual",
        scroll: "manual"
      });
    }
    function t() {
      u !== null && (u(), u = null), a || setTimeout(e, 20);
    }
    function e() {
      if (!a && !navigation.transition) {
        var n = navigation.currentEntry;
        n && n.url != null && navigation.navigate(n.url, {
          state: n.getState(),
          info: "react-transition",
          history: "replace"
        });
      }
    }
    if (typeof navigation == "object") {
      var a = !1, u = null;
      return navigation.addEventListener("navigate", l), navigation.addEventListener("navigatesuccess", t), navigation.addEventListener("navigateerror", t), setTimeout(e, 100), function() {
        a = !0, navigation.removeEventListener("navigate", l), navigation.removeEventListener("navigatesuccess", t), navigation.removeEventListener("navigateerror", t), u !== null && (u(), u = null);
      };
    }
  }
  function bf(l) {
    this._internalRoot = l;
  }
  Ln.prototype.render = bf.prototype.render = function(l) {
    var t = this._internalRoot;
    if (t === null) throw Error(s(409));
    var e = t.current, a = yt();
    Mr(e, a, l, t, null, null);
  }, Ln.prototype.unmount = bf.prototype.unmount = function() {
    var l = this._internalRoot;
    if (l !== null) {
      this._internalRoot = null;
      var t = l.containerInfo;
      Mr(l.current, 2, null, l, null, null), An(), t[Ke] = null;
    }
  };
  function Ln(l) {
    this._internalRoot = l;
  }
  Ln.prototype.unstable_scheduleHydration = function(l) {
    if (l) {
      var t = Kf();
      l = { blockedOn: null, target: l, priority: t };
      for (var e = 0; e < Ee.length && t !== 0 && t < Ee[e].priority; e++) ;
      Ee.splice(e, 0, l), e === 0 && jr(l);
    }
  };
  var qr = y.version;
  if (qr !== "19.2.9")
    throw Error(
      s(
        527,
        qr,
        "19.2.9"
      )
    );
  M.findDOMNode = function(l) {
    var t = l._reactInternals;
    if (t === void 0)
      throw typeof l.render == "function" ? Error(s(188)) : (l = Object.keys(l).join(","), Error(s(268, l)));
    return l = z(t), l = l !== null ? Y(l) : null, l = l === null ? null : l.stateNode, l;
  };
  var Rm = {
    bundleType: 0,
    version: "19.2.9",
    rendererPackageName: "react-dom",
    currentDispatcherRef: m,
    reconcilerVersion: "19.2.9"
  };
  if (typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ < "u") {
    var Vn = __REACT_DEVTOOLS_GLOBAL_HOOK__;
    if (!Vn.isDisabled && Vn.supportsFiber)
      try {
        Ra = Vn.inject(
          Rm
        ), nt = Vn;
      } catch {
      }
  }
  return Eu.createRoot = function(l, t) {
    if (!O(l)) throw Error(s(299));
    var e = !1, a = "", u = Vo, n = Ko, i = Jo;
    return t != null && (t.unstable_strictMode === !0 && (e = !0), t.identifierPrefix !== void 0 && (a = t.identifierPrefix), t.onUncaughtError !== void 0 && (u = t.onUncaughtError), t.onCaughtError !== void 0 && (n = t.onCaughtError), t.onRecoverableError !== void 0 && (i = t.onRecoverableError)), t = _r(
      l,
      1,
      !1,
      null,
      null,
      e,
      a,
      null,
      u,
      n,
      i,
      Br
    ), l[Ke] = t.current, Pc(l), new bf(t);
  }, Eu.hydrateRoot = function(l, t, e) {
    if (!O(l)) throw Error(s(299));
    var a = !1, u = "", n = Vo, i = Ko, c = Jo, o = null;
    return e != null && (e.unstable_strictMode === !0 && (a = !0), e.identifierPrefix !== void 0 && (u = e.identifierPrefix), e.onUncaughtError !== void 0 && (n = e.onUncaughtError), e.onCaughtError !== void 0 && (i = e.onCaughtError), e.onRecoverableError !== void 0 && (c = e.onRecoverableError), e.formState !== void 0 && (o = e.formState)), t = _r(
      l,
      1,
      !0,
      t,
      e ?? null,
      a,
      u,
      o,
      n,
      i,
      c,
      Br
    ), t.context = Or(null), e = t.current, a = yt(), a = fi(a), u = se(a), u.callback = null, oe(e, u, a), e = a, t.current.lanes = e, ja(t, e), Ct(t), l[Ke] = t.current, Pc(l), new Ln(t);
  }, Eu.version = "19.2.9", Eu;
}
var wr;
function Zm() {
  if (wr) return Tf.exports;
  wr = 1;
  function f() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(f);
      } catch (y) {
        console.error(y);
      }
  }
  return f(), Tf.exports = Xm(), Tf.exports;
}
var Lm = Zm();
function Hf(f) {
  return String(f ?? "").trim().replace(/\s+/g, "\\ ");
}
function uy(f) {
  return `(${Array.from(f || []).map(Hf).filter(Boolean).join(",")})`;
}
function Vm(f = {}) {
  const p = [`in:${String(f.entity || "devices").trim() || "devices"}`], s = String(f.search || "").trim(), O = String(f.searchField || "").trim();
  s && O && p.push(`${O}:%${Hf(s)}%`), $r(p, f.include, ""), $r(p, f.exclude, "!");
  for (const D of Array.from(f.where || [])) {
    const Q = String(D || "").trim();
    Q && p.push(Q);
  }
  const H = Number(f.limit);
  return Number.isInteger(H) && H > 0 && p.push(`limit:${H}`), p.join(" ");
}
function Km(f) {
  const y = f?.srql || {}, p = typeof y.query == "function" ? y.query.bind(y) : () => "", s = typeof y.update == "function" ? y.update.bind(y) : null, O = typeof f?.setSrqlQuery == "function" ? f.setSrqlQuery.bind(f) : null, H = (x, z = {}) => {
    s && s(x, z), O && y.update !== f?.setSrqlQuery && O(x, z);
  }, D = typeof y.page == "function" ? y.page.bind(y) : null;
  return {
    query: p,
    update: H,
    updateQuery: H,
    setQuery: H,
    page: (x, z) => {
      const Y = String(x || "").trim(), N = String(z || "").trim();
      if (!Y || !N)
        throw new Error("dashboard frame page requires frame id and cursor");
      D && D(Y, N);
    },
    escapeValue: Hf,
    list: uy,
    build: Vm
  };
}
function $r(f, y, p) {
  const s = Object.keys(y || {}).filter((O) => String(O || "").trim()).sort();
  for (const O of s) {
    const H = Array.from(y[O] || []).filter(Boolean);
    H.length > 0 && f.push(`${p}${String(O).trim()}:${uy(H)}`);
  }
}
function Of(f) {
  return Array.isArray(f?.results) ? f.results : Array.isArray(f?.rows) ? f.rows : [];
}
function Jm(f) {
  if (!f) return "";
  const y = [
    String(f.id ?? ""),
    String(f.encoding ?? ""),
    String(f.row_count ?? f.rowCount ?? ""),
    String(f.refreshed_at ?? f.refreshedAt ?? ""),
    String(f.generated_at ?? f.generatedAt ?? ""),
    String(f.status ?? ""),
    String(f.query ?? "")
  ], p = f.payload;
  return p != null ? typeof p == "string" ? y.push(`s:${p.length}`) : typeof p.byteLength == "number" && y.push(`b:${p.byteLength}`) : typeof f.payload_base64 == "string" && y.push(`p64:${f.payload_base64.length}`), y.join("|");
}
function Fn(f) {
  return String(f?.encoding || "") === "arrow_ipc";
}
function wm(f) {
  if (!f) return new Uint8Array();
  const y = f.payload;
  return y instanceof Uint8Array ? y : y instanceof ArrayBuffer ? new Uint8Array(y) : ArrayBuffer.isView(y) ? new Uint8Array(y.buffer, y.byteOffset, y.byteLength) : typeof y == "string" && f.payload_encoding === "base64" ? Wr(y) : typeof f.payload_base64 == "string" ? Wr(f.payload_base64) : new Uint8Array();
}
function Wr(f) {
  const y = String(f || "");
  if (typeof atob == "function") {
    const p = atob(y), s = new Uint8Array(p.length);
    for (let O = 0; O < p.length; O += 1)
      s[O] = p.charCodeAt(O);
    return s;
  }
  if (typeof Buffer < "u")
    return new Uint8Array(Buffer.from(y, "base64"));
  throw new Error("base64 decoding is unavailable in this runtime");
}
let Mf = null;
async function $m() {
  return Mf || (Mf = km()), Mf;
}
async function Wm(f) {
  if (!Fn(f))
    throw new Error(`dashboard frame ${f?.id || "unknown"} is ${f?.encoding || "unencoded"}, not arrow_ipc`);
  const y = wm(f);
  return !y || y.byteLength === 0 ? { table: null, rows: [] } : (await $m())(y, f);
}
async function km() {
  const f = "apache-arrow";
  let y;
  try {
    y = await Fm(f);
  } catch (p) {
    const s = new Error(
      "ServiceRadar dashboard SDK could not load apache-arrow. Install apache-arrow as a dependency of your dashboard package, or call setArrowDecoder() to provide a custom decoder."
    );
    throw s.cause = p, s;
  }
  return (p) => {
    const s = y.tableFromIPC(p);
    return { table: s, rows: Im(s) };
  };
}
const Fm = (f) => import(
  /* @vite-ignore */
  /* webpackIgnore: true */
  f
);
function Im(f) {
  if (!f || typeof f.numRows != "number") return [];
  const y = f.numRows, p = new Array(y), O = (f.schema?.fields || []).map((H) => H?.name).filter(Boolean);
  for (let H = 0; H < y; H += 1) {
    const D = f.get ? f.get(H) : null;
    if (!D) {
      p[H] = {};
      continue;
    }
    if (typeof D.toJSON == "function") {
      p[H] = D.toJSON();
      continue;
    }
    const Q = {};
    for (const x of O) Q[x] = D[x];
    p[H] = Q;
  }
  return p;
}
const ny = Rl.createContext(null);
function Pm({ host: f, api: y, lifecycle: p, children: s }) {
  const O = Rl.useMemo(() => ({ host: f, api: y, lifecycle: p }), [f, y, p]);
  return Rf.createElement(ny.Provider, { value: O }, s);
}
function lh() {
  const { api: f } = li(), y = Rl.useRef({ frames: [], digests: [] }), p = Rl.useCallback((H) => {
    const D = Array.isArray(H) ? H : [], Q = D.map(Jm), x = y.current;
    if (x.frames.length === D.length) {
      let Y = !0;
      for (let N = 0; N < D.length; N += 1)
        if (x.digests[N] !== Q[N]) {
          Y = !1;
          break;
        }
      if (Y) return x.frames;
    }
    const z = D.map((Y, N) => {
      const X = x.digests.indexOf(Q[N]);
      return X >= 0 ? x.frames[X] : Y;
    });
    return y.current = { frames: z, digests: Q }, z;
  }, []), [s, O] = Rl.useState(() => p(Df(f)));
  return Rl.useEffect(() => (O(p(Df(f))), f?.onFrameUpdate?.(({ frames: H }) => {
    const D = Array.isArray(H) ? H : Df(f), Q = p(D);
    O((x) => x === Q ? x : Q);
  })), [f, p]), s;
}
function th(f) {
  const y = lh(), p = String(f);
  return Rl.useMemo(() => y.find((s) => String(s?.id) === p), [y, p]);
}
function Kn(f, y) {
  const p = th(f);
  return ih(p, y);
}
function eh() {
  const { api: f } = li(), [y, p] = Rl.useState(() => xf(f));
  return Rl.useEffect(() => (p(xf(f)), f?.onThemeChange?.((s) => p(s || xf(f)))), [f]), y;
}
function ah() {
  const { api: f } = li();
  return Rl.useMemo(() => Km(f), [f]);
}
function uh() {
  const { host: f } = li();
  return f?.settings || f?.instance?.settings || {};
}
function nh(f, y = {}) {
  return async function(s, O, H) {
    const D = Lm.createRoot(s);
    let Q = null, x = !1, z;
    const Y = new Promise((X) => {
      z = X;
    }), N = {
      ready(X) {
        if (x) {
          X && X !== Q && kr(X);
          return;
        }
        x = !0, Q = X || null, z();
      }
    };
    return D.render(
      Rf.createElement(
        Pm,
        { host: O, api: H, lifecycle: N },
        Rf.createElement(f, { host: O, api: H })
      )
    ), y.waitForReady && await Y, {
      destroy() {
        kr(Q), Q = null, D.unmount();
      }
    };
  };
}
function li() {
  const f = Rl.useContext(ny);
  if (!f) throw new Error("ServiceRadar dashboard hooks must be used inside DashboardProvider");
  return f;
}
function Df(f) {
  return Array.isArray(f?.frames?.()) ? [...f.frames()] : [];
}
function xf(f) {
  return f?.theme?.() || (f?.isDarkMode?.() ? "dark" : "light");
}
function kr(f) {
  f && (typeof f == "function" ? f() : typeof f.destroy == "function" && f.destroy());
}
const Fr = /* @__PURE__ */ new WeakMap(), Jn = /* @__PURE__ */ new WeakMap(), iy = Object.freeze([]);
function ih(f, y) {
  const p = y?.decode || "auto", s = y?.shape || null, O = Array.isArray(y?.fallback) ? y.fallback : iy, H = Rl.useMemo(() => f ? p === "arrow" ? Jn.get(f) || O : p === "json" || !Fn(f) ? _u(f, Of(f), s) : Jn.get(f) || O : O, [f, p, s, O]), [D, Q] = Rl.useState(H);
  return Rl.useEffect(() => {
    if (!f) {
      Q(O);
      return;
    }
    if (p === "json" || p === "auto" && !Fn(f)) {
      Q(_u(f, Of(f), s));
      return;
    }
    if (!Fn(f)) {
      Q(_u(f, Of(f), s));
      return;
    }
    const x = Jn.get(f);
    if (Array.isArray(x)) {
      Q(_u(f, x, s));
      return;
    }
    let z = !1;
    return Wm(f).then(({ rows: Y }) => {
      z || (Jn.set(f, Y), Q(_u(f, Y, s)));
    }).catch(() => {
      z || Q(O);
    }), () => {
      z = !0;
    };
  }, [f, p, s, O]), D;
}
function _u(f, y, p) {
  const s = Array.isArray(y) ? y : iy;
  if (!p) return s;
  let O = Fr.get(f);
  O || (O = /* @__PURE__ */ new Map(), Fr.set(f, O));
  const H = O.get(p);
  if (H) return H;
  const D = s.map((Q) => ch(Q, p));
  return O.set(p, D), D;
}
function ch(f, y) {
  if (!f || typeof f != "object") return {};
  const p = {};
  for (const s of Object.keys(y)) {
    const O = y[s];
    typeof O == "function" ? p[s] = O(f) : typeof O == "string" ? p[s] = f[O] : p[s] = f[s];
  }
  return p;
}
const Ir = Object.freeze(["sip_wss", "sip_tcp", "ari", "prometheus"]), fh = Object.freeze([
  { id: "last_15m", label: "15m" },
  { id: "last_1h", label: "1h" },
  { id: "last_6h", label: "6h" },
  { id: "last_24h", label: "24h" }
]);
function wn(f, y, p, s) {
  const O = [
    "in:timeseries_metrics",
    `metric_name:"${f}"`,
    `time:${y || "last_1h"}`
  ];
  return p && p !== "all" && O.push(`target_device_ip:"${Pr(p)}"`), s && s !== "all" && O.push(`tags.check:"${Pr(s)}"`), O.push("sort:timestamp:desc", "limit:200"), O.join(" ");
}
function Pr(f) {
  return String(f).replace(/["\\]/g, "");
}
function mt(f) {
  if (!f || typeof f != "object") return {};
  const y = f.tags ?? f.attributes;
  if (!y) return {};
  if (typeof y == "string")
    try {
      const p = JSON.parse(y);
      return p && typeof p == "object" ? p : {};
    } catch {
      return {};
    }
  return typeof y == "object" ? y : {};
}
function Ut(f) {
  if (!f || typeof f != "object") return "unknown";
  const y = mt(f);
  return f.target_device_ip || y.host || f.uid || f.device_id || "unknown";
}
function sh(f) {
  const y = mt(f), p = f?.target_device_ip || "", s = y.host || y.pbx || f?.uid || f?.device_id || p || "unknown";
  return p && s !== p ? `${s} (${p})` : s;
}
function Bt(f, y = null) {
  if (typeof f == "number" && Number.isFinite(f)) return f;
  if (typeof f == "string" && f.trim() !== "") {
    const p = Number(f);
    if (Number.isFinite(p)) return p;
  }
  return y;
}
function xa(f) {
  if (typeof f == "number" && Number.isFinite(f)) return f;
  if (typeof f == "string") {
    const y = Date.parse(f);
    if (Number.isFinite(y)) return y;
  }
  return 0;
}
function Pn(f) {
  const y = xa(f);
  return y ? new Date(y).toISOString().replace("T", " ").slice(0, 19) + "Z" : "--";
}
function In(f) {
  const y = Bt(f, null);
  return y === null ? "--" : y >= 100 ? `${y.toFixed(0)} ms` : `${y.toFixed(1)} ms`;
}
function $n(f, y, p) {
  const s = Ut(f), H = mt(f).check || "unknown";
  return !(y && y !== "all" && s !== y || p && p !== "all" && H !== p);
}
function Wn(f, y) {
  const p = /* @__PURE__ */ new Map();
  for (const s of f) {
    const O = y(s), H = xa(s.timestamp), D = p.get(O);
    (!D || H >= xa(D.timestamp)) && p.set(O, s);
  }
  return Array.from(p.values());
}
function oh({
  probeRows: f = [],
  rttRows: y = [],
  onlineRows: p = [],
  totalRows: s = [],
  hostFilter: O = "all",
  checkFilter: H = "all",
  warnMs: D = 150,
  critMs: Q = 500
}) {
  const x = [...f, ...y, ...p, ...s], z = Array.from(
    new Set(x.map(Ut).filter((m) => m && m !== "unknown"))
  ).sort(), Y = Array.from(
    new Set(
      x.map((m) => mt(m).check).filter((m) => typeof m == "string" && m.length > 0)
    )
  ), N = Array.from(/* @__PURE__ */ new Set([...Ir, ...Y])), X = f.filter((m) => $n(m, O, H)), zl = y.filter((m) => $n(m, O, H)), fl = p.filter((m) => $n(m, O, "all")), rl = s.filter((m) => $n(m, O, "all")), w = Wn(X, (m) => {
    const M = mt(m);
    return `${Ut(m)}|${M.check || "unknown"}`;
  }), hl = w.filter((m) => (Bt(m.value, 0) || 0) >= 1).length, Bl = w.length, sl = /* @__PURE__ */ new Map();
  for (const m of Wn(zl, (M) => `${Ut(M)}|${mt(M).check || "unknown"}`))
    sl.set(`${Ut(m)}|${mt(m).check || "unknown"}`, m);
  const k = zl.map((m) => ({
    ts: xa(m.timestamp),
    timestamp: m.timestamp,
    value: Bt(m.value, null),
    host: Ut(m),
    check: mt(m).check || "sip"
  })).filter((m) => m.value !== null).sort((m, M) => m.ts - M.ts), vl = k.length > 0 ? k[k.length - 1].value : null, F = k.length > 0 ? k.reduce((m, M) => m + M.value, 0) / k.length : null, V = Wn(fl, (m) => Ut(m)), j = Wn(rl, (m) => Ut(m)), El = V.length > 0 ? V.reduce((m, M) => m + (Bt(M.value, 0) || 0), 0) : null, _t = j.length > 0 ? j.reduce((m, M) => m + (Bt(M.value, 0) || 0), 0) : null, $l = Ir.map((m) => {
    const M = w.filter((d) => mt(d).check === m), G = M.filter((d) => (Bt(d.value, 0) || 0) >= 1).length, al = M.length;
    let nl = "idle";
    return al > 0 && (nl = G === al ? "up" : G === 0 ? "down" : "degraded"), { mode: m, up: G, total: al, state: nl };
  }), Jl = /* @__PURE__ */ new Set([
    ...w.map((m) => `${Ut(m)}|${mt(m).check || "unknown"}`),
    ...Array.from(sl.keys())
  ]), Rt = /* @__PURE__ */ new Map();
  for (const m of w)
    Rt.set(`${Ut(m)}|${mt(m).check || "unknown"}`, m);
  const Ot = Array.from(Jl).map((m) => {
    const M = Rt.get(m), G = sl.get(m), al = M || G, nl = mt(M), d = mt(G), _ = M ? Bt(M.value, null) : null, R = G ? Bt(G.value, null) : null, B = xa(M?.timestamp) >= xa(G?.timestamp) ? M?.timestamp : G?.timestamp;
    let K = "normal";
    return R !== null && (R >= Q ? K = "critical" : R >= D && (K = "warning")), {
      key: m,
      host: Ut(al),
      deviceLabel: sh(al),
      check: nl.check || d.check || "unknown",
      transport: d.transport || nl.transport || "--",
      statusCode: d.status_code ?? nl.status_code ?? "--",
      rttMs: R,
      rttState: K,
      up: _ === null ? null : _ >= 1,
      timestamp: B
    };
  }).sort((m, M) => m.host.localeCompare(M.host) || m.check.localeCompare(M.check));
  let Yl = "empty";
  return Bl > 0 && (hl === 0 ? Yl = "down" : hl < Bl ? Yl = "degraded" : vl !== null && vl >= Q ? Yl = "down" : vl !== null && vl >= D ? Yl = "degraded" : Yl = "healthy"), {
    hostOptions: z,
    checkOptions: N,
    probesUp: hl,
    probesTotal: Bl,
    latestRtt: vl,
    avgRtt: F,
    endpointsOnline: El,
    endpointsTotal: _t,
    modeStatus: $l,
    rttPoints: k,
    tableRows: Ot,
    overallState: Yl
  };
}
function dh(f, y, p, s, O) {
  const z = Math.max(10, y - 44 - 14), Y = Math.max(10, p - 14 - 24);
  if (!f || f.length === 0)
    return { empty: !0, padLeft: 44, padRight: 14, padTop: 14, padBottom: 24, innerW: z, innerH: Y };
  const N = Math.max(...f.map((F) => F.value), 10), X = Math.max(N * 1.15, s * 1.1, 20), zl = 0, fl = (F) => 14 + Y - (Math.min(Math.max(F, zl), X) - zl) / (X - zl) * Y, rl = f[0].ts, hl = f[f.length - 1].ts - rl, Bl = (F, V) => f.length === 1 ? 44 + z / 2 : hl > 0 ? 44 + (F.ts - rl) / hl * z : 44 + V / (f.length - 1) * z, sl = f.map((F, V) => ({
    x: Bl(F, V),
    y: fl(F.value),
    value: F.value,
    label: `${F.host} ${F.check}: ${In(F.value)} at ${Pn(F.timestamp)}`
  })), k = sl.map((F, V) => `${V === 0 ? "M" : "L"}${F.x.toFixed(1)},${F.y.toFixed(1)}`).join(" "), vl = `${k} L${sl[sl.length - 1].x.toFixed(1)},${(14 + Y).toFixed(1)} L${sl[0].x.toFixed(1)},${(14 + Y).toFixed(1)} Z`;
  return {
    empty: !1,
    padLeft: 44,
    padRight: 14,
    padTop: 14,
    padBottom: 24,
    innerW: z,
    innerH: Y,
    maxY: X,
    linePath: k,
    areaPath: vl,
    coords: sl,
    warnY: s <= X ? fl(s) : null,
    critY: O <= X ? fl(O) : null
  };
}
function rh(f) {
  return f ? {
    bg: "#0b1220",
    card: "#111827",
    cardAlt: "#0f172a",
    border: "#1f2937",
    text: "#e5e7eb",
    muted: "#94a3b8",
    ok: "#10b981",
    warn: "#f59e0b",
    crit: "#ef4444",
    accent: "#38bdf8",
    accentSoft: "rgba(56, 189, 248, 0.14)",
    pillBg: "#1e293b",
    tableHover: "rgba(148, 163, 184, 0.06)"
  } : {
    bg: "#f8fafc",
    card: "#ffffff",
    cardAlt: "#f1f5f9",
    border: "#e2e8f0",
    text: "#0f172a",
    muted: "#475569",
    ok: "#059669",
    warn: "#d97706",
    crit: "#dc2626",
    accent: "#0284c7",
    accentSoft: "rgba(2, 132, 199, 0.12)",
    pillBg: "#e2e8f0",
    tableHover: "rgba(15, 23, 42, 0.03)"
  };
}
function Uf(f, y) {
  return y === "healthy" || y === "up" || y === "normal" ? f.ok : y === "degraded" || y === "warning" ? f.warn : y === "down" || y === "critical" ? f.crit : f.muted;
}
function yh({ points: f, warnMs: y, critMs: p, colors: s }) {
  const D = Rl.useMemo(
    () => dh(f, 760, 210, y, p),
    [f, y, p]
  );
  return D.empty ? /* @__PURE__ */ U.jsx(
    "div",
    {
      style: {
        height: 180,
        display: "flex",
        alignItems: "center",
        justifyContent: "center",
        color: s.muted,
        fontSize: 13,
        border: `1px dashed ${s.border}`,
        borderRadius: 8
      },
      children: "No SIP RTT samples match the active filter and time range."
    }
  ) : /* @__PURE__ */ U.jsxs(
    "svg",
    {
      viewBox: "0 0 760 210",
      style: { width: "100%", height: "auto", display: "block" },
      role: "img",
      "aria-label": "Asterisk SIP RTT latency trend chart",
      children: [
        /* @__PURE__ */ U.jsx(
          "line",
          {
            x1: D.padLeft,
            y1: D.padTop,
            x2: D.padLeft,
            y2: D.padTop + D.innerH,
            stroke: s.border,
            strokeWidth: "1"
          }
        ),
        /* @__PURE__ */ U.jsx(
          "line",
          {
            x1: D.padLeft,
            y1: D.padTop + D.innerH,
            x2: D.padLeft + D.innerW,
            y2: D.padTop + D.innerH,
            stroke: s.border,
            strokeWidth: "1"
          }
        ),
        /* @__PURE__ */ U.jsx("text", { x: D.padLeft - 6, y: D.padTop + 8, textAnchor: "end", fontSize: "10", fill: s.muted, children: Math.round(D.maxY) }),
        /* @__PURE__ */ U.jsx("text", { x: D.padLeft - 6, y: D.padTop + D.innerH, textAnchor: "end", fontSize: "10", fill: s.muted, children: "0" }),
        D.warnY !== null && /* @__PURE__ */ U.jsxs("g", { children: [
          /* @__PURE__ */ U.jsx(
            "line",
            {
              x1: D.padLeft,
              y1: D.warnY,
              x2: D.padLeft + D.innerW,
              y2: D.warnY,
              stroke: s.warn,
              strokeDasharray: "4 4",
              strokeWidth: "1.2"
            }
          ),
          /* @__PURE__ */ U.jsxs(
            "text",
            {
              x: D.padLeft + D.innerW,
              y: Math.max(12, D.warnY - 4),
              textAnchor: "end",
              fontSize: "10",
              fill: s.warn,
              children: [
                "warn ",
                y,
                " ms"
              ]
            }
          )
        ] }),
        D.critY !== null && /* @__PURE__ */ U.jsxs("g", { children: [
          /* @__PURE__ */ U.jsx(
            "line",
            {
              x1: D.padLeft,
              y1: D.critY,
              x2: D.padLeft + D.innerW,
              y2: D.critY,
              stroke: s.crit,
              strokeDasharray: "4 4",
              strokeWidth: "1.2"
            }
          ),
          /* @__PURE__ */ U.jsxs(
            "text",
            {
              x: D.padLeft + D.innerW,
              y: Math.max(12, D.critY - 4),
              textAnchor: "end",
              fontSize: "10",
              fill: s.crit,
              children: [
                "crit ",
                p,
                " ms"
              ]
            }
          )
        ] }),
        /* @__PURE__ */ U.jsx("path", { d: D.areaPath, fill: s.accentSoft }),
        /* @__PURE__ */ U.jsx("path", { d: D.linePath, fill: "none", stroke: s.accent, strokeWidth: "2", strokeLinejoin: "round" }),
        D.coords.map((Q, x) => /* @__PURE__ */ U.jsx("circle", { cx: Q.x, cy: Q.y, r: "3", fill: Q.value >= p ? s.crit : Q.value >= y ? s.warn : s.accent, children: /* @__PURE__ */ U.jsx("title", { children: Q.label }) }, x)),
        /* @__PURE__ */ U.jsx("text", { x: D.padLeft, y: 204, fontSize: "10", fill: s.muted, children: Pn(f[0].timestamp) }),
        /* @__PURE__ */ U.jsx("text", { x: D.padLeft + D.innerW, y: 204, textAnchor: "end", fontSize: "10", fill: s.muted, children: Pn(f[f.length - 1].timestamp) })
      ]
    }
  );
}
function cy() {
  const f = eh() === "dark", y = Rl.useMemo(() => rh(f), [f]), p = uh() || {}, s = ah(), O = Kn("probe_health", { decode: "auto" }) || [], H = Kn("sip_rtt", { decode: "auto" }) || [], D = Kn("ari_endpoints", { decode: "auto" }) || [], Q = Kn("ari_endpoints_total", { decode: "auto" }) || [], [x, z] = Rl.useState("last_1h"), [Y, N] = Rl.useState("all"), [X, zl] = Rl.useState("all"), fl = Bt(p.sip_rtt_warn_ms, 150) ?? 150, rl = Bt(p.sip_rtt_crit_ms, 500) ?? 500, w = Rl.useMemo(
    () => oh({
      probeRows: O,
      rttRows: H,
      onlineRows: D,
      totalRows: Q,
      hostFilter: Y,
      checkFilter: X,
      warnMs: fl,
      critMs: rl
    }),
    [O, H, D, Q, Y, X, fl, rl]
  );
  function hl(j, El, _t) {
    if (!s || typeof s.update != "function") return;
    const $l = wn("asterisk.probe.up", j, El, _t);
    s.update($l, {
      probe_health: $l,
      sip_rtt: wn("asterisk.sip.rtt_ms", j, El, _t),
      ari_endpoints: wn("asterisk.ari.endpoints_online", j, El, "all"),
      ari_endpoints_total: wn("asterisk.ari.endpoints_total", j, El, "all")
    });
  }
  function Bl(j) {
    z(j), hl(j, Y, X);
  }
  function sl(j) {
    N(j), hl(x, j, X);
  }
  function k(j) {
    zl(j), hl(x, Y, j);
  }
  const vl = {
    background: y.card,
    border: `1px solid ${y.border}`,
    borderRadius: 10,
    padding: "14px 16px"
  }, F = {
    background: y.card,
    color: y.text,
    border: `1px solid ${y.border}`,
    borderRadius: 6,
    padding: "5px 10px",
    fontSize: 12
  }, V = Uf(y, w.overallState);
  return /* @__PURE__ */ U.jsxs(
    "div",
    {
      style: {
        minHeight: "100%",
        background: y.bg,
        color: y.text,
        fontFamily: "ui-sans-serif, system-ui, -apple-system, sans-serif",
        padding: 18,
        boxSizing: "border-box",
        display: "flex",
        flexDirection: "column",
        gap: 14
      },
      children: [
        /* @__PURE__ */ U.jsxs(
          "header",
          {
            style: {
              display: "flex",
              flexWrap: "wrap",
              alignItems: "center",
              justifyContent: "space-between",
              gap: 12
            },
            children: [
              /* @__PURE__ */ U.jsxs("div", { children: [
                /* @__PURE__ */ U.jsx("h1", { style: { margin: 0, fontSize: 18, fontWeight: 600 }, children: "Asterisk PBX Monitoring" }),
                /* @__PURE__ */ U.jsx("p", { style: { margin: "3px 0 0", fontSize: 12, color: y.muted }, children: "SIP signaling probes, RTT latency thresholds, and ARI endpoint availability (source: plugin:asterisk)" })
              ] }),
              /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", flexWrap: "wrap", alignItems: "center", gap: 8 }, children: [
                /* @__PURE__ */ U.jsxs(
                  "select",
                  {
                    "aria-label": "Filter by PBX host",
                    style: F,
                    value: Y,
                    onChange: (j) => sl(j.target.value),
                    children: [
                      /* @__PURE__ */ U.jsx("option", { value: "all", children: "All PBX hosts" }),
                      w.hostOptions.map((j) => /* @__PURE__ */ U.jsx("option", { value: j, children: j }, j))
                    ]
                  }
                ),
                /* @__PURE__ */ U.jsxs(
                  "select",
                  {
                    "aria-label": "Filter by check mode",
                    style: F,
                    value: X,
                    onChange: (j) => k(j.target.value),
                    children: [
                      /* @__PURE__ */ U.jsx("option", { value: "all", children: "All check modes" }),
                      w.checkOptions.map((j) => /* @__PURE__ */ U.jsx("option", { value: j, children: j }, j))
                    ]
                  }
                ),
                /* @__PURE__ */ U.jsx(
                  "div",
                  {
                    role: "group",
                    "aria-label": "Time range selector",
                    style: { display: "inline-flex", border: `1px solid ${y.border}`, borderRadius: 6, overflow: "hidden" },
                    children: fh.map((j) => {
                      const El = j.id === x;
                      return /* @__PURE__ */ U.jsx(
                        "button",
                        {
                          type: "button",
                          "aria-pressed": El,
                          onClick: () => Bl(j.id),
                          style: {
                            border: 0,
                            padding: "5px 10px",
                            fontSize: 12,
                            cursor: "pointer",
                            background: El ? y.accent : y.card,
                            color: El ? "#ffffff" : y.text,
                            fontWeight: El ? 600 : 400
                          },
                          children: j.label
                        },
                        j.id
                      );
                    })
                  }
                )
              ] })
            ]
          }
        ),
        /* @__PURE__ */ U.jsxs(
          "section",
          {
            style: {
              display: "grid",
              gridTemplateColumns: "repeat(auto-fit, minmax(200px, 1fr))",
              gap: 12
            },
            children: [
              /* @__PURE__ */ U.jsxs("div", { style: vl, children: [
                /* @__PURE__ */ U.jsx("div", { style: { fontSize: 11, color: y.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "Overall PBX Probe Health" }),
                /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ U.jsx("span", { style: { fontSize: 26, fontWeight: 700, color: V, fontVariantNumeric: "tabular-nums" }, children: w.probesTotal > 0 ? `${w.probesUp}/${w.probesTotal}` : "--" }),
                  /* @__PURE__ */ U.jsx("span", { style: { fontSize: 12, color: y.muted }, children: w.overallState === "empty" ? "no probes" : `${w.overallState}` })
                ] })
              ] }),
              /* @__PURE__ */ U.jsxs("div", { style: vl, children: [
                /* @__PURE__ */ U.jsx("div", { style: { fontSize: 11, color: y.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "SIP RTT (Latest / Avg)" }),
                /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ U.jsx(
                    "span",
                    {
                      style: {
                        fontSize: 26,
                        fontWeight: 700,
                        fontVariantNumeric: "tabular-nums",
                        color: w.latestRtt !== null && w.latestRtt >= rl ? y.crit : w.latestRtt !== null && w.latestRtt >= fl ? y.warn : y.text
                      },
                      children: In(w.latestRtt)
                    }
                  ),
                  /* @__PURE__ */ U.jsxs("span", { style: { fontSize: 12, color: y.muted }, children: [
                    "avg ",
                    In(w.avgRtt)
                  ] })
                ] })
              ] }),
              /* @__PURE__ */ U.jsxs("div", { style: vl, children: [
                /* @__PURE__ */ U.jsx("div", { style: { fontSize: 11, color: y.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "ARI Endpoints Online / Total" }),
                /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ U.jsxs("span", { style: { fontSize: 26, fontWeight: 700, fontVariantNumeric: "tabular-nums" }, children: [
                    w.endpointsOnline !== null ? w.endpointsOnline : "--",
                    " / ",
                    w.endpointsTotal !== null ? w.endpointsTotal : "--"
                  ] }),
                  /* @__PURE__ */ U.jsx("span", { style: { fontSize: 12, color: y.muted }, children: "registered" })
                ] })
              ] }),
              /* @__PURE__ */ U.jsxs("div", { style: vl, children: [
                /* @__PURE__ */ U.jsx("div", { style: { fontSize: 11, color: y.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "Active Check Modes" }),
                /* @__PURE__ */ U.jsx("div", { style: { display: "flex", flexWrap: "wrap", gap: 6, marginTop: 10 }, children: w.modeStatus.map((j) => {
                  const El = Uf(y, j.state);
                  return /* @__PURE__ */ U.jsxs(
                    "span",
                    {
                      style: {
                        display: "inline-flex",
                        alignItems: "center",
                        gap: 5,
                        background: y.pillBg,
                        padding: "3px 8px",
                        borderRadius: 999,
                        fontSize: 11,
                        fontWeight: 500
                      },
                      children: [
                        /* @__PURE__ */ U.jsx("span", { style: { width: 7, height: 7, borderRadius: "50%", background: El } }),
                        j.mode,
                        j.total > 0 ? ` (${j.up}/${j.total})` : ""
                      ]
                    },
                    j.mode
                  );
                }) })
              ] })
            ]
          }
        ),
        /* @__PURE__ */ U.jsxs("section", { style: vl, children: [
          /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 10 }, children: [
            /* @__PURE__ */ U.jsx("h2", { style: { margin: 0, fontSize: 14, fontWeight: 600 }, children: "SIP RTT Latency Trend" }),
            /* @__PURE__ */ U.jsxs("span", { style: { fontSize: 11, color: y.muted }, children: [
              "warn ",
              fl,
              " ms | crit ",
              rl,
              " ms | window ",
              x
            ] })
          ] }),
          /* @__PURE__ */ U.jsx(yh, { points: w.rttPoints, warnMs: fl, critMs: rl, colors: y })
        ] }),
        /* @__PURE__ */ U.jsxs("section", { style: vl, children: [
          /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 10 }, children: [
            /* @__PURE__ */ U.jsx("h2", { style: { margin: 0, fontSize: 14, fontWeight: 600 }, children: "Probe Status" }),
            /* @__PURE__ */ U.jsxs("span", { style: { fontSize: 11, color: y.muted }, children: [
              w.tableRows.length,
              " rows"
            ] })
          ] }),
          w.tableRows.length === 0 ? /* @__PURE__ */ U.jsx(
            "div",
            {
              style: {
                padding: "28px 12px",
                textAlign: "center",
                color: y.muted,
                fontSize: 13,
                border: `1px dashed ${y.border}`,
                borderRadius: 8
              },
              children: "No Asterisk PBX probe telemetry received yet. Ensure the asterisk Wasm plugin (0.1.0+) is assigned and publishing metrics."
            }
          ) : /* @__PURE__ */ U.jsx("div", { style: { overflowX: "auto" }, children: /* @__PURE__ */ U.jsxs("table", { style: { width: "100%", borderCollapse: "collapse", fontSize: 12 }, children: [
            /* @__PURE__ */ U.jsx("thead", { children: /* @__PURE__ */ U.jsxs("tr", { style: { textAlign: "left", borderBottom: `1px solid ${y.border}`, color: y.muted }, children: [
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Host / Device" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Check" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Transport" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Status Code" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "RTT (ms)" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Status" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Last Observed" })
            ] }) }),
            /* @__PURE__ */ U.jsx("tbody", { children: w.tableRows.map((j) => /* @__PURE__ */ U.jsxs("tr", { style: { borderBottom: `1px solid ${y.border}` }, children: [
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px", fontWeight: 500 }, children: j.deviceLabel }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px" }, children: /* @__PURE__ */ U.jsx("code", { style: { fontSize: 11 }, children: j.check }) }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px" }, children: j.transport }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px", fontVariantNumeric: "tabular-nums" }, children: j.statusCode }),
              /* @__PURE__ */ U.jsx(
                "td",
                {
                  style: {
                    padding: "8px 10px",
                    fontVariantNumeric: "tabular-nums",
                    color: Uf(y, j.rttState),
                    fontWeight: j.rttState === "normal" ? 400 : 600
                  },
                  children: In(j.rttMs)
                }
              ),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px" }, children: /* @__PURE__ */ U.jsxs(
                "span",
                {
                  style: {
                    display: "inline-flex",
                    alignItems: "center",
                    gap: 5,
                    color: j.up === !0 ? y.ok : j.up === !1 ? y.crit : y.muted,
                    fontWeight: 600
                  },
                  children: [
                    /* @__PURE__ */ U.jsx(
                      "span",
                      {
                        style: {
                          width: 7,
                          height: 7,
                          borderRadius: "50%",
                          background: j.up === !0 ? y.ok : j.up === !1 ? y.crit : y.muted
                        }
                      }
                    ),
                    j.up === !0 ? "UP" : j.up === !1 ? "DOWN" : "UNKNOWN"
                  ]
                }
              ) }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px", color: y.muted, fontVariantNumeric: "tabular-nums" }, children: Pn(j.timestamp) })
            ] }, j.key)) })
          ] }) })
        ] })
      ]
    }
  );
}
const fy = nh(cy), Cf = /* @__PURE__ */ new Map(), ly = /* @__PURE__ */ new WeakMap(), kn = /* @__PURE__ */ new WeakMap(), ty = /* @__PURE__ */ new WeakMap(), ey = /* @__PURE__ */ new Set();
Cf.set("__bundle__", "");
function mh() {
  for (const f of Cf.values())
    if (f) return !0;
  return !1;
}
function hh() {
  const f = [];
  for (const y of Cf.values())
    y && f.push(y);
  return f.join(`
`);
}
function Nf(f) {
  if (f) {
    if (typeof f.remove == "function") {
      f.remove();
      return;
    }
    f.parentNode?.removeChild?.(f);
  }
}
function vh(f) {
  if (f?.children)
    for (const y of Array.from(f.children))
      (y?.hasAttribute?.("data-sr-dashboard-styles") || y?.hasAttribute?.("data-sr-dashboard-mount")) && Nf(y);
}
function ay(f) {
  typeof f == "function" ? f() : f?.destroy?.();
}
function sy(f) {
  if (typeof f != "function") return f;
  const y = ly.get(f);
  if (y) return y;
  const p = function(O, H, D) {
    if (!O || typeof O.ownerDocument?.createElement != "function")
      return f(O, H, D);
    const Q = kn.get(O);
    Q && Q.destroy(), vh(O);
    const x = /* @__PURE__ */ Symbol("sr-dashboard-mount");
    ty.set(O, x);
    const z = O.ownerDocument, Y = mh();
    let N = null, X = null, zl = O;
    Y && (N = z.createElement("style"), N.setAttribute("data-sr-dashboard-styles", "true"), N.textContent = hh(), O.appendChild(N), X = z.createElement("div"), X.setAttribute("data-sr-dashboard-mount", "true"), X.style && (X.style.cssText = "width:100%;height:100%;min-height:inherit"), O.appendChild(X), zl = X);
    const fl = { root: O, styleEl: N };
    ey.add(fl);
    let rl = !1, w = !1;
    const hl = () => {
      ey.delete(fl), Nf(X), Nf(fl.styleEl), fl.styleEl = null, N = null, X = null;
    }, Bl = (k) => {
      if (ty.get(O) !== x) {
        try {
          ay(k);
        } finally {
          hl();
        }
        return { destroy() {
        } };
      }
      rl = !0;
      const vl = () => {
        if (!w) {
          w = !0, kn.get(O) === F && kn.delete(O);
          try {
            ay(k);
          } finally {
            hl();
          }
        }
      }, F = k && typeof k == "object" ? { ...k, destroy: vl } : { destroy: vl };
      return kn.set(O, F), F;
    }, sl = (k) => {
      throw rl || hl(), k;
    };
    try {
      const k = f(zl, H, D);
      return k && typeof k.then == "function" ? k.then(Bl, sl) : Bl(k);
    } catch (k) {
      sl(k);
    }
  };
  return ly.set(f, p), p;
}
const gh = cy, Sh = sy(fy), bh = sy(fy);
export {
  gh as Dashboard,
  bh as default,
  Sh as mountDashboard
};

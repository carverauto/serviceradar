function jm(c) {
  return c && c.__esModule && Object.prototype.hasOwnProperty.call(c, "default") ? c.default : c;
}
var _f = { exports: {} }, Au = {};
var jd;
function qm() {
  if (jd) return Au;
  jd = 1;
  var c = /* @__PURE__ */ Symbol.for("react.transitional.element"), y = /* @__PURE__ */ Symbol.for("react.fragment");
  function h(o, _, U) {
    var R = null;
    if (U !== void 0 && (R = "" + U), _.key !== void 0 && (R = "" + _.key), "key" in _) {
      U = {};
      for (var C in _)
        C !== "key" && (U[C] = _[C]);
    } else U = _;
    return _ = U.ref, {
      $$typeof: c,
      type: o,
      key: R,
      ref: _ !== void 0 ? _ : null,
      props: U
    };
  }
  return Au.Fragment = y, Au.jsx = h, Au.jsxs = h, Au;
}
var qd;
function Ym() {
  return qd || (qd = 1, _f.exports = qm()), _f.exports;
}
var W = Ym(), zf = { exports: {} }, F = {};
var Yd;
function Gm() {
  if (Yd) return F;
  Yd = 1;
  var c = /* @__PURE__ */ Symbol.for("react.transitional.element"), y = /* @__PURE__ */ Symbol.for("react.portal"), h = /* @__PURE__ */ Symbol.for("react.fragment"), o = /* @__PURE__ */ Symbol.for("react.strict_mode"), _ = /* @__PURE__ */ Symbol.for("react.profiler"), U = /* @__PURE__ */ Symbol.for("react.consumer"), R = /* @__PURE__ */ Symbol.for("react.context"), C = /* @__PURE__ */ Symbol.for("react.forward_ref"), z = /* @__PURE__ */ Symbol.for("react.suspense"), v = /* @__PURE__ */ Symbol.for("react.memo"), H = /* @__PURE__ */ Symbol.for("react.lazy"), N = /* @__PURE__ */ Symbol.for("react.activity"), G = Symbol.iterator;
  function $(d) {
    return d === null || typeof d != "object" ? null : (d = G && d[G] || d["@@iterator"], typeof d == "function" ? d : null);
  }
  var et = {
    isMounted: function() {
      return !1;
    },
    enqueueForceUpdate: function() {
    },
    enqueueReplaceState: function() {
    },
    enqueueSetState: function() {
    }
  }, ot = Object.assign, X = {};
  function k(d, D, B) {
    this.props = d, this.context = D, this.refs = X, this.updater = B || et;
  }
  k.prototype.isReactComponent = {}, k.prototype.setState = function(d, D) {
    if (typeof d != "object" && typeof d != "function" && d != null)
      throw Error(
        "takes an object of state variables to update or a function which returns an object of state variables."
      );
    this.updater.enqueueSetState(this, d, D, "setState");
  }, k.prototype.forceUpdate = function(d) {
    this.updater.enqueueForceUpdate(this, d, "forceUpdate");
  };
  function w() {
  }
  w.prototype = k.prototype;
  function Z(d, D, B) {
    this.props = d, this.context = D, this.refs = X, this.updater = B || et;
  }
  var ht = Z.prototype = new w();
  ht.constructor = Z, ot(ht, k.prototype), ht.isPureReactComponent = !0;
  var dt = Array.isArray;
  function yt() {
  }
  var K = { H: null, A: null, T: null, S: null }, pt = Object.prototype.hasOwnProperty;
  function Yt(d, D, B) {
    var q = B.ref;
    return {
      $$typeof: c,
      type: d,
      key: D,
      ref: q !== void 0 ? q : null,
      props: B
    };
  }
  function Gt(d, D) {
    return Yt(d.type, D, d.props);
  }
  function Wt(d) {
    return typeof d == "object" && d !== null && d.$$typeof === c;
  }
  function wt(d) {
    var D = { "=": "=0", ":": "=2" };
    return "$" + d.replace(/[=:]/g, function(B) {
      return D[B];
    });
  }
  var Bl = /\/+/g;
  function Ol(d, D) {
    return typeof d == "object" && d !== null && d.key != null ? wt("" + d.key) : D.toString(36);
  }
  function gt(d) {
    switch (d.status) {
      case "fulfilled":
        return d.value;
      case "rejected":
        throw d.reason;
      default:
        switch (typeof d.status == "string" ? d.then(yt, yt) : (d.status = "pending", d.then(
          function(D) {
            d.status === "pending" && (d.status = "fulfilled", d.value = D);
          },
          function(D) {
            d.status === "pending" && (d.status = "rejected", d.reason = D);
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
  function E(d, D, B, q, I) {
    var at = typeof d;
    (at === "undefined" || at === "boolean") && (d = null);
    var vt = !1;
    if (d === null) vt = !0;
    else
      switch (at) {
        case "bigint":
        case "string":
        case "number":
          vt = !0;
          break;
        case "object":
          switch (d.$$typeof) {
            case c:
            case y:
              vt = !0;
              break;
            case H:
              return vt = d._init, E(
                vt(d._payload),
                D,
                B,
                q,
                I
              );
          }
      }
    if (vt)
      return I = I(d), vt = q === "" ? "." + Ol(d, 0) : q, dt(I) ? (B = "", vt != null && (B = vt.replace(Bl, "$&/") + "/"), E(I, D, B, "", function(Na) {
        return Na;
      })) : I != null && (Wt(I) && (I = Gt(
        I,
        B + (I.key == null || d && d.key === I.key ? "" : ("" + I.key).replace(
          Bl,
          "$&/"
        ) + "/") + vt
      )), D.push(I)), 1;
    vt = 0;
    var $t = q === "" ? "." : q + ":";
    if (dt(d))
      for (var Rt = 0; Rt < d.length; Rt++)
        q = d[Rt], at = $t + Ol(q, Rt), vt += E(
          q,
          D,
          B,
          at,
          I
        );
    else if (Rt = $(d), typeof Rt == "function")
      for (d = Rt.call(d), Rt = 0; !(q = d.next()).done; )
        q = q.value, at = $t + Ol(q, Rt++), vt += E(
          q,
          D,
          B,
          at,
          I
        );
    else if (at === "object") {
      if (typeof d.then == "function")
        return E(
          gt(d),
          D,
          B,
          q,
          I
        );
      throw D = String(d), Error(
        "Objects are not valid as a React child (found: " + (D === "[object Object]" ? "object with keys {" + Object.keys(d).join(", ") + "}" : D) + "). If you meant to render a collection of children, use an array instead."
      );
    }
    return vt;
  }
  function x(d, D, B) {
    if (d == null) return d;
    var q = [], I = 0;
    return E(d, q, "", "", function(at) {
      return D.call(B, at, I++);
    }), q;
  }
  function T(d) {
    if (d._status === -1) {
      var D = d._result;
      D = D(), D.then(
        function(B) {
          (d._status === 0 || d._status === -1) && (d._status = 1, d._result = B);
        },
        function(B) {
          (d._status === 0 || d._status === -1) && (d._status = 2, d._result = B);
        }
      ), d._status === -1 && (d._status = 0, d._result = D);
    }
    if (d._status === 1) return d._result.default;
    throw d._result;
  }
  var L = typeof reportError == "function" ? reportError : function(d) {
    if (typeof window == "object" && typeof window.ErrorEvent == "function") {
      var D = new window.ErrorEvent("error", {
        bubbles: !0,
        cancelable: !0,
        message: typeof d == "object" && d !== null && typeof d.message == "string" ? String(d.message) : String(d),
        error: d
      });
      if (!window.dispatchEvent(D)) return;
    } else if (typeof process == "object" && typeof process.emit == "function") {
      process.emit("uncaughtException", d);
      return;
    }
    console.error(d);
  }, lt = {
    map: x,
    forEach: function(d, D, B) {
      x(
        d,
        function() {
          D.apply(this, arguments);
        },
        B
      );
    },
    count: function(d) {
      var D = 0;
      return x(d, function() {
        D++;
      }), D;
    },
    toArray: function(d) {
      return x(d, function(D) {
        return D;
      }) || [];
    },
    only: function(d) {
      if (!Wt(d))
        throw Error(
          "React.Children.only expected to receive a single React element child."
        );
      return d;
    }
  };
  return F.Activity = N, F.Children = lt, F.Component = k, F.Fragment = h, F.Profiler = _, F.PureComponent = Z, F.StrictMode = o, F.Suspense = z, F.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = K, F.__COMPILER_RUNTIME = {
    __proto__: null,
    c: function(d) {
      return K.H.useMemoCache(d);
    }
  }, F.cache = function(d) {
    return function() {
      return d.apply(null, arguments);
    };
  }, F.cacheSignal = function() {
    return null;
  }, F.cloneElement = function(d, D, B) {
    if (d == null)
      throw Error(
        "The argument must be a React element, but you passed " + d + "."
      );
    var q = ot({}, d.props), I = d.key;
    if (D != null)
      for (at in D.key !== void 0 && (I = "" + D.key), D)
        !pt.call(D, at) || at === "key" || at === "__self" || at === "__source" || at === "ref" && D.ref === void 0 || (q[at] = D[at]);
    var at = arguments.length - 2;
    if (at === 1) q.children = B;
    else if (1 < at) {
      for (var vt = Array(at), $t = 0; $t < at; $t++)
        vt[$t] = arguments[$t + 2];
      q.children = vt;
    }
    return Yt(d.type, I, q);
  }, F.createContext = function(d) {
    return d = {
      $$typeof: R,
      _currentValue: d,
      _currentValue2: d,
      _threadCount: 0,
      Provider: null,
      Consumer: null
    }, d.Provider = d, d.Consumer = {
      $$typeof: U,
      _context: d
    }, d;
  }, F.createElement = function(d, D, B) {
    var q, I = {}, at = null;
    if (D != null)
      for (q in D.key !== void 0 && (at = "" + D.key), D)
        pt.call(D, q) && q !== "key" && q !== "__self" && q !== "__source" && (I[q] = D[q]);
    var vt = arguments.length - 2;
    if (vt === 1) I.children = B;
    else if (1 < vt) {
      for (var $t = Array(vt), Rt = 0; Rt < vt; Rt++)
        $t[Rt] = arguments[Rt + 2];
      I.children = $t;
    }
    if (d && d.defaultProps)
      for (q in vt = d.defaultProps, vt)
        I[q] === void 0 && (I[q] = vt[q]);
    return Yt(d, at, I);
  }, F.createRef = function() {
    return { current: null };
  }, F.forwardRef = function(d) {
    return { $$typeof: C, render: d };
  }, F.isValidElement = Wt, F.lazy = function(d) {
    return {
      $$typeof: H,
      _payload: { _status: -1, _result: d },
      _init: T
    };
  }, F.memo = function(d, D) {
    return {
      $$typeof: v,
      type: d,
      compare: D === void 0 ? null : D
    };
  }, F.startTransition = function(d) {
    var D = K.T, B = {};
    K.T = B;
    try {
      var q = d(), I = K.S;
      I !== null && I(B, q), typeof q == "object" && q !== null && typeof q.then == "function" && q.then(yt, L);
    } catch (at) {
      L(at);
    } finally {
      D !== null && B.types !== null && (D.types = B.types), K.T = D;
    }
  }, F.unstable_useCacheRefresh = function() {
    return K.H.useCacheRefresh();
  }, F.use = function(d) {
    return K.H.use(d);
  }, F.useActionState = function(d, D, B) {
    return K.H.useActionState(d, D, B);
  }, F.useCallback = function(d, D) {
    return K.H.useCallback(d, D);
  }, F.useContext = function(d) {
    return K.H.useContext(d);
  }, F.useDebugValue = function() {
  }, F.useDeferredValue = function(d, D) {
    return K.H.useDeferredValue(d, D);
  }, F.useEffect = function(d, D) {
    return K.H.useEffect(d, D);
  }, F.useEffectEvent = function(d) {
    return K.H.useEffectEvent(d);
  }, F.useId = function() {
    return K.H.useId();
  }, F.useImperativeHandle = function(d, D, B) {
    return K.H.useImperativeHandle(d, D, B);
  }, F.useInsertionEffect = function(d, D) {
    return K.H.useInsertionEffect(d, D);
  }, F.useLayoutEffect = function(d, D) {
    return K.H.useLayoutEffect(d, D);
  }, F.useMemo = function(d, D) {
    return K.H.useMemo(d, D);
  }, F.useOptimistic = function(d, D) {
    return K.H.useOptimistic(d, D);
  }, F.useReducer = function(d, D, B) {
    return K.H.useReducer(d, D, B);
  }, F.useRef = function(d) {
    return K.H.useRef(d);
  }, F.useState = function(d) {
    return K.H.useState(d);
  }, F.useSyncExternalStore = function(d, D, B) {
    return K.H.useSyncExternalStore(
      d,
      D,
      B
    );
  }, F.useTransition = function() {
    return K.H.useTransition();
  }, F.version = "19.2.9", F;
}
var Gd;
function Hf() {
  return Gd || (Gd = 1, zf.exports = Gm()), zf.exports;
}
var Q = Hf();
const In = /* @__PURE__ */ jm(Q);
var Tf = { exports: {} }, Eu = {}, Af = { exports: {} }, Ef = {};
var Xd;
function Xm() {
  return Xd || (Xd = 1, (function(c) {
    function y(E, x) {
      var T = E.length;
      E.push(x);
      t: for (; 0 < T; ) {
        var L = T - 1 >>> 1, lt = E[L];
        if (0 < _(lt, x))
          E[L] = x, E[T] = lt, T = L;
        else break t;
      }
    }
    function h(E) {
      return E.length === 0 ? null : E[0];
    }
    function o(E) {
      if (E.length === 0) return null;
      var x = E[0], T = E.pop();
      if (T !== x) {
        E[0] = T;
        t: for (var L = 0, lt = E.length, d = lt >>> 1; L < d; ) {
          var D = 2 * (L + 1) - 1, B = E[D], q = D + 1, I = E[q];
          if (0 > _(B, T))
            q < lt && 0 > _(I, B) ? (E[L] = I, E[q] = T, L = q) : (E[L] = B, E[D] = T, L = D);
          else if (q < lt && 0 > _(I, T))
            E[L] = I, E[q] = T, L = q;
          else break t;
        }
      }
      return x;
    }
    function _(E, x) {
      var T = E.sortIndex - x.sortIndex;
      return T !== 0 ? T : E.id - x.id;
    }
    if (c.unstable_now = void 0, typeof performance == "object" && typeof performance.now == "function") {
      var U = performance;
      c.unstable_now = function() {
        return U.now();
      };
    } else {
      var R = Date, C = R.now();
      c.unstable_now = function() {
        return R.now() - C;
      };
    }
    var z = [], v = [], H = 1, N = null, G = 3, $ = !1, et = !1, ot = !1, X = !1, k = typeof setTimeout == "function" ? setTimeout : null, w = typeof clearTimeout == "function" ? clearTimeout : null, Z = typeof setImmediate < "u" ? setImmediate : null;
    function ht(E) {
      for (var x = h(v); x !== null; ) {
        if (x.callback === null) o(v);
        else if (x.startTime <= E)
          o(v), x.sortIndex = x.expirationTime, y(z, x);
        else break;
        x = h(v);
      }
    }
    function dt(E) {
      if (ot = !1, ht(E), !et)
        if (h(z) !== null)
          et = !0, yt || (yt = !0, wt());
        else {
          var x = h(v);
          x !== null && gt(dt, x.startTime - E);
        }
    }
    var yt = !1, K = -1, pt = 5, Yt = -1;
    function Gt() {
      return X ? !0 : !(c.unstable_now() - Yt < pt);
    }
    function Wt() {
      if (X = !1, yt) {
        var E = c.unstable_now();
        Yt = E;
        var x = !0;
        try {
          t: {
            et = !1, ot && (ot = !1, w(K), K = -1), $ = !0;
            var T = G;
            try {
              l: {
                for (ht(E), N = h(z); N !== null && !(N.expirationTime > E && Gt()); ) {
                  var L = N.callback;
                  if (typeof L == "function") {
                    N.callback = null, G = N.priorityLevel;
                    var lt = L(
                      N.expirationTime <= E
                    );
                    if (E = c.unstable_now(), typeof lt == "function") {
                      N.callback = lt, ht(E), x = !0;
                      break l;
                    }
                    N === h(z) && o(z), ht(E);
                  } else o(z);
                  N = h(z);
                }
                if (N !== null) x = !0;
                else {
                  var d = h(v);
                  d !== null && gt(
                    dt,
                    d.startTime - E
                  ), x = !1;
                }
              }
              break t;
            } finally {
              N = null, G = T, $ = !1;
            }
            x = void 0;
          }
        } finally {
          x ? wt() : yt = !1;
        }
      }
    }
    var wt;
    if (typeof Z == "function")
      wt = function() {
        Z(Wt);
      };
    else if (typeof MessageChannel < "u") {
      var Bl = new MessageChannel(), Ol = Bl.port2;
      Bl.port1.onmessage = Wt, wt = function() {
        Ol.postMessage(null);
      };
    } else
      wt = function() {
        k(Wt, 0);
      };
    function gt(E, x) {
      K = k(function() {
        E(c.unstable_now());
      }, x);
    }
    c.unstable_IdlePriority = 5, c.unstable_ImmediatePriority = 1, c.unstable_LowPriority = 4, c.unstable_NormalPriority = 3, c.unstable_Profiling = null, c.unstable_UserBlockingPriority = 2, c.unstable_cancelCallback = function(E) {
      E.callback = null;
    }, c.unstable_forceFrameRate = function(E) {
      0 > E || 125 < E ? console.error(
        "forceFrameRate takes a positive int between 0 and 125, forcing frame rates higher than 125 fps is not supported"
      ) : pt = 0 < E ? Math.floor(1e3 / E) : 5;
    }, c.unstable_getCurrentPriorityLevel = function() {
      return G;
    }, c.unstable_next = function(E) {
      switch (G) {
        case 1:
        case 2:
        case 3:
          var x = 3;
          break;
        default:
          x = G;
      }
      var T = G;
      G = x;
      try {
        return E();
      } finally {
        G = T;
      }
    }, c.unstable_requestPaint = function() {
      X = !0;
    }, c.unstable_runWithPriority = function(E, x) {
      switch (E) {
        case 1:
        case 2:
        case 3:
        case 4:
        case 5:
          break;
        default:
          E = 3;
      }
      var T = G;
      G = E;
      try {
        return x();
      } finally {
        G = T;
      }
    }, c.unstable_scheduleCallback = function(E, x, T) {
      var L = c.unstable_now();
      switch (typeof T == "object" && T !== null ? (T = T.delay, T = typeof T == "number" && 0 < T ? L + T : L) : T = L, E) {
        case 1:
          var lt = -1;
          break;
        case 2:
          lt = 250;
          break;
        case 5:
          lt = 1073741823;
          break;
        case 4:
          lt = 1e4;
          break;
        default:
          lt = 5e3;
      }
      return lt = T + lt, E = {
        id: H++,
        callback: x,
        priorityLevel: E,
        startTime: T,
        expirationTime: lt,
        sortIndex: -1
      }, T > L ? (E.sortIndex = T, y(v, E), h(z) === null && E === h(v) && (ot ? (w(K), K = -1) : ot = !0, gt(dt, T - L))) : (E.sortIndex = lt, y(z, E), et || $ || (et = !0, yt || (yt = !0, wt()))), E;
    }, c.unstable_shouldYield = Gt, c.unstable_wrapCallback = function(E) {
      var x = G;
      return function() {
        var T = G;
        G = x;
        try {
          return E.apply(this, arguments);
        } finally {
          G = T;
        }
      };
    };
  })(Ef)), Ef;
}
var Qd;
function Qm() {
  return Qd || (Qd = 1, Af.exports = Xm()), Af.exports;
}
var Mf = { exports: {} }, kt = {};
var Zd;
function Zm() {
  if (Zd) return kt;
  Zd = 1;
  var c = Hf();
  function y(z) {
    var v = "https://react.dev/errors/" + z;
    if (1 < arguments.length) {
      v += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var H = 2; H < arguments.length; H++)
        v += "&args[]=" + encodeURIComponent(arguments[H]);
    }
    return "Minified React error #" + z + "; visit " + v + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function h() {
  }
  var o = {
    d: {
      f: h,
      r: function() {
        throw Error(y(522));
      },
      D: h,
      C: h,
      L: h,
      m: h,
      X: h,
      S: h,
      M: h
    },
    p: 0,
    findDOMNode: null
  }, _ = /* @__PURE__ */ Symbol.for("react.portal");
  function U(z, v, H) {
    var N = 3 < arguments.length && arguments[3] !== void 0 ? arguments[3] : null;
    return {
      $$typeof: _,
      key: N == null ? null : "" + N,
      children: z,
      containerInfo: v,
      implementation: H
    };
  }
  var R = c.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE;
  function C(z, v) {
    if (z === "font") return "";
    if (typeof v == "string")
      return v === "use-credentials" ? v : "";
  }
  return kt.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = o, kt.createPortal = function(z, v) {
    var H = 2 < arguments.length && arguments[2] !== void 0 ? arguments[2] : null;
    if (!v || v.nodeType !== 1 && v.nodeType !== 9 && v.nodeType !== 11)
      throw Error(y(299));
    return U(z, v, null, H);
  }, kt.flushSync = function(z) {
    var v = R.T, H = o.p;
    try {
      if (R.T = null, o.p = 2, z) return z();
    } finally {
      R.T = v, o.p = H, o.d.f();
    }
  }, kt.preconnect = function(z, v) {
    typeof z == "string" && (v ? (v = v.crossOrigin, v = typeof v == "string" ? v === "use-credentials" ? v : "" : void 0) : v = null, o.d.C(z, v));
  }, kt.prefetchDNS = function(z) {
    typeof z == "string" && o.d.D(z);
  }, kt.preinit = function(z, v) {
    if (typeof z == "string" && v && typeof v.as == "string") {
      var H = v.as, N = C(H, v.crossOrigin), G = typeof v.integrity == "string" ? v.integrity : void 0, $ = typeof v.fetchPriority == "string" ? v.fetchPriority : void 0;
      H === "style" ? o.d.S(
        z,
        typeof v.precedence == "string" ? v.precedence : void 0,
        {
          crossOrigin: N,
          integrity: G,
          fetchPriority: $
        }
      ) : H === "script" && o.d.X(z, {
        crossOrigin: N,
        integrity: G,
        fetchPriority: $,
        nonce: typeof v.nonce == "string" ? v.nonce : void 0
      });
    }
  }, kt.preinitModule = function(z, v) {
    if (typeof z == "string")
      if (typeof v == "object" && v !== null) {
        if (v.as == null || v.as === "script") {
          var H = C(
            v.as,
            v.crossOrigin
          );
          o.d.M(z, {
            crossOrigin: H,
            integrity: typeof v.integrity == "string" ? v.integrity : void 0,
            nonce: typeof v.nonce == "string" ? v.nonce : void 0
          });
        }
      } else v == null && o.d.M(z);
  }, kt.preload = function(z, v) {
    if (typeof z == "string" && typeof v == "object" && v !== null && typeof v.as == "string") {
      var H = v.as, N = C(H, v.crossOrigin);
      o.d.L(z, H, {
        crossOrigin: N,
        integrity: typeof v.integrity == "string" ? v.integrity : void 0,
        nonce: typeof v.nonce == "string" ? v.nonce : void 0,
        type: typeof v.type == "string" ? v.type : void 0,
        fetchPriority: typeof v.fetchPriority == "string" ? v.fetchPriority : void 0,
        referrerPolicy: typeof v.referrerPolicy == "string" ? v.referrerPolicy : void 0,
        imageSrcSet: typeof v.imageSrcSet == "string" ? v.imageSrcSet : void 0,
        imageSizes: typeof v.imageSizes == "string" ? v.imageSizes : void 0,
        media: typeof v.media == "string" ? v.media : void 0
      });
    }
  }, kt.preloadModule = function(z, v) {
    if (typeof z == "string")
      if (v) {
        var H = C(v.as, v.crossOrigin);
        o.d.m(z, {
          as: typeof v.as == "string" && v.as !== "script" ? v.as : void 0,
          crossOrigin: H,
          integrity: typeof v.integrity == "string" ? v.integrity : void 0
        });
      } else o.d.m(z);
  }, kt.requestFormReset = function(z) {
    o.d.r(z);
  }, kt.unstable_batchedUpdates = function(z, v) {
    return z(v);
  }, kt.useFormState = function(z, v, H) {
    return R.H.useFormState(z, v, H);
  }, kt.useFormStatus = function() {
    return R.H.useHostTransitionStatus();
  }, kt.version = "19.2.9", kt;
}
var Ld;
function Lm() {
  if (Ld) return Mf.exports;
  Ld = 1;
  function c() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(c);
      } catch (y) {
        console.error(y);
      }
  }
  return c(), Mf.exports = Zm(), Mf.exports;
}
var Vd;
function Vm() {
  if (Vd) return Eu;
  Vd = 1;
  var c = Qm(), y = Hf(), h = Lm();
  function o(t) {
    var l = "https://react.dev/errors/" + t;
    if (1 < arguments.length) {
      l += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var e = 2; e < arguments.length; e++)
        l += "&args[]=" + encodeURIComponent(arguments[e]);
    }
    return "Minified React error #" + t + "; visit " + l + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function _(t) {
    return !(!t || t.nodeType !== 1 && t.nodeType !== 9 && t.nodeType !== 11);
  }
  function U(t) {
    var l = t, e = t;
    if (t.alternate) for (; l.return; ) l = l.return;
    else {
      t = l;
      do
        l = t, (l.flags & 4098) !== 0 && (e = l.return), t = l.return;
      while (t);
    }
    return l.tag === 3 ? e : null;
  }
  function R(t) {
    if (t.tag === 13) {
      var l = t.memoizedState;
      if (l === null && (t = t.alternate, t !== null && (l = t.memoizedState)), l !== null) return l.dehydrated;
    }
    return null;
  }
  function C(t) {
    if (t.tag === 31) {
      var l = t.memoizedState;
      if (l === null && (t = t.alternate, t !== null && (l = t.memoizedState)), l !== null) return l.dehydrated;
    }
    return null;
  }
  function z(t) {
    if (U(t) !== t)
      throw Error(o(188));
  }
  function v(t) {
    var l = t.alternate;
    if (!l) {
      if (l = U(t), l === null) throw Error(o(188));
      return l !== t ? null : t;
    }
    for (var e = t, a = l; ; ) {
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
          if (n === e) return z(u), t;
          if (n === a) return z(u), l;
          n = n.sibling;
        }
        throw Error(o(188));
      }
      if (e.return !== a.return) e = u, a = n;
      else {
        for (var i = !1, f = u.child; f; ) {
          if (f === e) {
            i = !0, e = u, a = n;
            break;
          }
          if (f === a) {
            i = !0, a = u, e = n;
            break;
          }
          f = f.sibling;
        }
        if (!i) {
          for (f = n.child; f; ) {
            if (f === e) {
              i = !0, e = n, a = u;
              break;
            }
            if (f === a) {
              i = !0, a = n, e = u;
              break;
            }
            f = f.sibling;
          }
          if (!i) throw Error(o(189));
        }
      }
      if (e.alternate !== a) throw Error(o(190));
    }
    if (e.tag !== 3) throw Error(o(188));
    return e.stateNode.current === e ? t : l;
  }
  function H(t) {
    var l = t.tag;
    if (l === 5 || l === 26 || l === 27 || l === 6) return t;
    for (t = t.child; t !== null; ) {
      if (l = H(t), l !== null) return l;
      t = t.sibling;
    }
    return null;
  }
  var N = Object.assign, G = /* @__PURE__ */ Symbol.for("react.element"), $ = /* @__PURE__ */ Symbol.for("react.transitional.element"), et = /* @__PURE__ */ Symbol.for("react.portal"), ot = /* @__PURE__ */ Symbol.for("react.fragment"), X = /* @__PURE__ */ Symbol.for("react.strict_mode"), k = /* @__PURE__ */ Symbol.for("react.profiler"), w = /* @__PURE__ */ Symbol.for("react.consumer"), Z = /* @__PURE__ */ Symbol.for("react.context"), ht = /* @__PURE__ */ Symbol.for("react.forward_ref"), dt = /* @__PURE__ */ Symbol.for("react.suspense"), yt = /* @__PURE__ */ Symbol.for("react.suspense_list"), K = /* @__PURE__ */ Symbol.for("react.memo"), pt = /* @__PURE__ */ Symbol.for("react.lazy"), Yt = /* @__PURE__ */ Symbol.for("react.activity"), Gt = /* @__PURE__ */ Symbol.for("react.memo_cache_sentinel"), Wt = Symbol.iterator;
  function wt(t) {
    return t === null || typeof t != "object" ? null : (t = Wt && t[Wt] || t["@@iterator"], typeof t == "function" ? t : null);
  }
  var Bl = /* @__PURE__ */ Symbol.for("react.client.reference");
  function Ol(t) {
    if (t == null) return null;
    if (typeof t == "function")
      return t.$$typeof === Bl ? null : t.displayName || t.name || null;
    if (typeof t == "string") return t;
    switch (t) {
      case ot:
        return "Fragment";
      case k:
        return "Profiler";
      case X:
        return "StrictMode";
      case dt:
        return "Suspense";
      case yt:
        return "SuspenseList";
      case Yt:
        return "Activity";
    }
    if (typeof t == "object")
      switch (t.$$typeof) {
        case et:
          return "Portal";
        case Z:
          return t.displayName || "Context";
        case w:
          return (t._context.displayName || "Context") + ".Consumer";
        case ht:
          var l = t.render;
          return t = t.displayName, t || (t = l.displayName || l.name || "", t = t !== "" ? "ForwardRef(" + t + ")" : "ForwardRef"), t;
        case K:
          return l = t.displayName || null, l !== null ? l : Ol(t.type) || "Memo";
        case pt:
          l = t._payload, t = t._init;
          try {
            return Ol(t(l));
          } catch {
          }
      }
    return null;
  }
  var gt = Array.isArray, E = y.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, x = h.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, T = {
    pending: !1,
    data: null,
    method: null,
    action: null
  }, L = [], lt = -1;
  function d(t) {
    return { current: t };
  }
  function D(t) {
    0 > lt || (t.current = L[lt], L[lt] = null, lt--);
  }
  function B(t, l) {
    lt++, L[lt] = t.current, t.current = l;
  }
  var q = d(null), I = d(null), at = d(null), vt = d(null);
  function $t(t, l) {
    switch (B(at, l), B(I, t), B(q, null), l.nodeType) {
      case 9:
      case 11:
        t = (t = l.documentElement) && (t = t.namespaceURI) ? nd(t) : 0;
        break;
      default:
        if (t = l.tagName, l = l.namespaceURI)
          l = nd(l), t = id(l, t);
        else
          switch (t) {
            case "svg":
              t = 1;
              break;
            case "math":
              t = 2;
              break;
            default:
              t = 0;
          }
    }
    D(q), B(q, t);
  }
  function Rt() {
    D(q), D(I), D(at);
  }
  function Na(t) {
    t.memoizedState !== null && B(vt, t);
    var l = q.current, e = id(l, t.type);
    l !== e && (B(I, t), B(q, e));
  }
  function Nu(t) {
    I.current === t && (D(q), D(I)), vt.current === t && (D(vt), pu._currentValue = T);
  }
  var ei, xf;
  function Ee(t) {
    if (ei === void 0)
      try {
        throw Error();
      } catch (e) {
        var l = e.stack.trim().match(/\n( *(at )?)/);
        ei = l && l[1] || "", xf = -1 < e.stack.indexOf(`
    at`) ? " (<anonymous>)" : -1 < e.stack.indexOf("@") ? "@unknown:0:0" : "";
      }
    return `
` + ei + t + xf;
  }
  var ai = !1;
  function ui(t, l) {
    if (!t || ai) return "";
    ai = !0;
    var e = Error.prepareStackTrace;
    Error.prepareStackTrace = void 0;
    try {
      var a = {
        DetermineComponentFrameRoot: function() {
          try {
            if (l) {
              var O = function() {
                throw Error();
              };
              if (Object.defineProperty(O.prototype, "props", {
                set: function() {
                  throw Error();
                }
              }), typeof Reflect == "object" && Reflect.construct) {
                try {
                  Reflect.construct(O, []);
                } catch (p) {
                  var S = p;
                }
                Reflect.construct(t, [], O);
              } else {
                try {
                  O.call();
                } catch (p) {
                  S = p;
                }
                t.call(O.prototype);
              }
            } else {
              try {
                throw Error();
              } catch (p) {
                S = p;
              }
              (O = t()) && typeof O.catch == "function" && O.catch(function() {
              });
            }
          } catch (p) {
            if (p && S && typeof p.stack == "string")
              return [p.stack, S.stack];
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
      var n = a.DetermineComponentFrameRoot(), i = n[0], f = n[1];
      if (i && f) {
        var s = i.split(`
`), b = f.split(`
`);
        for (u = a = 0; a < s.length && !s[a].includes("DetermineComponentFrameRoot"); )
          a++;
        for (; u < b.length && !b[u].includes(
          "DetermineComponentFrameRoot"
        ); )
          u++;
        if (a === s.length || u === b.length)
          for (a = s.length - 1, u = b.length - 1; 1 <= a && 0 <= u && s[a] !== b[u]; )
            u--;
        for (; 1 <= a && 0 <= u; a--, u--)
          if (s[a] !== b[u]) {
            if (a !== 1 || u !== 1)
              do
                if (a--, u--, 0 > u || s[a] !== b[u]) {
                  var A = `
` + s[a].replace(" at new ", " at ");
                  return t.displayName && A.includes("<anonymous>") && (A = A.replace("<anonymous>", t.displayName)), A;
                }
              while (1 <= a && 0 <= u);
            break;
          }
      }
    } finally {
      ai = !1, Error.prepareStackTrace = e;
    }
    return (e = t ? t.displayName || t.name : "") ? Ee(e) : "";
  }
  function yy(t, l) {
    switch (t.tag) {
      case 26:
      case 27:
      case 5:
        return Ee(t.type);
      case 16:
        return Ee("Lazy");
      case 13:
        return t.child !== l && l !== null ? Ee("Suspense Fallback") : Ee("Suspense");
      case 19:
        return Ee("SuspenseList");
      case 0:
      case 15:
        return ui(t.type, !1);
      case 11:
        return ui(t.type.render, !1);
      case 1:
        return ui(t.type, !0);
      case 31:
        return Ee("Activity");
      default:
        return "";
    }
  }
  function Bf(t) {
    try {
      var l = "", e = null;
      do
        l += yy(t, e), e = t, t = t.return;
      while (t);
      return l;
    } catch (a) {
      return `
Error generating stack: ` + a.message + `
` + a.stack;
    }
  }
  var ni = Object.prototype.hasOwnProperty, ii = c.unstable_scheduleCallback, ci = c.unstable_cancelCallback, my = c.unstable_shouldYield, hy = c.unstable_requestPaint, cl = c.unstable_now, vy = c.unstable_getCurrentPriorityLevel, jf = c.unstable_ImmediatePriority, qf = c.unstable_UserBlockingPriority, Cu = c.unstable_NormalPriority, gy = c.unstable_LowPriority, Yf = c.unstable_IdlePriority, by = c.log, Sy = c.unstable_setDisableYieldValue, Ca = null, fl = null;
  function te(t) {
    if (typeof by == "function" && Sy(t), fl && typeof fl.setStrictMode == "function")
      try {
        fl.setStrictMode(Ca, t);
      } catch {
      }
  }
  var ol = Math.clz32 ? Math.clz32 : zy, py = Math.log, _y = Math.LN2;
  function zy(t) {
    return t >>>= 0, t === 0 ? 32 : 31 - (py(t) / _y | 0) | 0;
  }
  var Hu = 256, xu = 262144, Bu = 4194304;
  function Me(t) {
    var l = t & 42;
    if (l !== 0) return l;
    switch (t & -t) {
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
        return t & 261888;
      case 262144:
      case 524288:
      case 1048576:
      case 2097152:
        return t & 3932160;
      case 4194304:
      case 8388608:
      case 16777216:
      case 33554432:
        return t & 62914560;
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
        return t;
    }
  }
  function ju(t, l, e) {
    var a = t.pendingLanes;
    if (a === 0) return 0;
    var u = 0, n = t.suspendedLanes, i = t.pingedLanes;
    t = t.warmLanes;
    var f = a & 134217727;
    return f !== 0 ? (a = f & ~n, a !== 0 ? u = Me(a) : (i &= f, i !== 0 ? u = Me(i) : e || (e = f & ~t, e !== 0 && (u = Me(e))))) : (f = a & ~n, f !== 0 ? u = Me(f) : i !== 0 ? u = Me(i) : e || (e = a & ~t, e !== 0 && (u = Me(e)))), u === 0 ? 0 : l !== 0 && l !== u && (l & n) === 0 && (n = u & -u, e = l & -l, n >= e || n === 32 && (e & 4194048) !== 0) ? l : u;
  }
  function Ha(t, l) {
    return (t.pendingLanes & ~(t.suspendedLanes & ~t.pingedLanes) & l) === 0;
  }
  function Ty(t, l) {
    switch (t) {
      case 1:
      case 2:
      case 4:
      case 8:
      case 64:
        return l + 250;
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
        return l + 5e3;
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
  function Gf() {
    var t = Bu;
    return Bu <<= 1, (Bu & 62914560) === 0 && (Bu = 4194304), t;
  }
  function fi(t) {
    for (var l = [], e = 0; 31 > e; e++) l.push(t);
    return l;
  }
  function xa(t, l) {
    t.pendingLanes |= l, l !== 268435456 && (t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0);
  }
  function Ay(t, l, e, a, u, n) {
    var i = t.pendingLanes;
    t.pendingLanes = e, t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0, t.expiredLanes &= e, t.entangledLanes &= e, t.errorRecoveryDisabledLanes &= e, t.shellSuspendCounter = 0;
    var f = t.entanglements, s = t.expirationTimes, b = t.hiddenUpdates;
    for (e = i & ~e; 0 < e; ) {
      var A = 31 - ol(e), O = 1 << A;
      f[A] = 0, s[A] = -1;
      var S = b[A];
      if (S !== null)
        for (b[A] = null, A = 0; A < S.length; A++) {
          var p = S[A];
          p !== null && (p.lane &= -536870913);
        }
      e &= ~O;
    }
    a !== 0 && Xf(t, a, 0), n !== 0 && u === 0 && t.tag !== 0 && (t.suspendedLanes |= n & ~(i & ~l));
  }
  function Xf(t, l, e) {
    t.pendingLanes |= l, t.suspendedLanes &= ~l;
    var a = 31 - ol(l);
    t.entangledLanes |= l, t.entanglements[a] = t.entanglements[a] | 1073741824 | e & 261930;
  }
  function Qf(t, l) {
    var e = t.entangledLanes |= l;
    for (t = t.entanglements; e; ) {
      var a = 31 - ol(e), u = 1 << a;
      u & l | t[a] & l && (t[a] |= l), e &= ~u;
    }
  }
  function Zf(t, l) {
    var e = l & -l;
    return e = (e & 42) !== 0 ? 1 : oi(e), (e & (t.suspendedLanes | l)) !== 0 ? 0 : e;
  }
  function oi(t) {
    switch (t) {
      case 2:
        t = 1;
        break;
      case 8:
        t = 4;
        break;
      case 32:
        t = 16;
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
        t = 128;
        break;
      case 268435456:
        t = 134217728;
        break;
      default:
        t = 0;
    }
    return t;
  }
  function si(t) {
    return t &= -t, 2 < t ? 8 < t ? (t & 134217727) !== 0 ? 32 : 268435456 : 8 : 2;
  }
  function Lf() {
    var t = x.p;
    return t !== 0 ? t : (t = window.event, t === void 0 ? 32 : Ud(t.type));
  }
  function Vf(t, l) {
    var e = x.p;
    try {
      return x.p = t, l();
    } finally {
      x.p = e;
    }
  }
  var le = Math.random().toString(36).slice(2), Zt = "__reactFiber$" + le, tl = "__reactProps$" + le, Je = "__reactContainer$" + le, ri = "__reactEvents$" + le, Ey = "__reactListeners$" + le, My = "__reactHandles$" + le, Kf = "__reactResources$" + le, Ba = "__reactMarker$" + le;
  function di(t) {
    delete t[Zt], delete t[tl], delete t[ri], delete t[Ey], delete t[My];
  }
  function we(t) {
    var l = t[Zt];
    if (l) return l;
    for (var e = t.parentNode; e; ) {
      if (l = e[Je] || e[Zt]) {
        if (e = l.alternate, l.child !== null || e !== null && e.child !== null)
          for (t = yd(t); t !== null; ) {
            if (e = t[Zt]) return e;
            t = yd(t);
          }
        return l;
      }
      t = e, e = t.parentNode;
    }
    return null;
  }
  function ke(t) {
    if (t = t[Zt] || t[Je]) {
      var l = t.tag;
      if (l === 5 || l === 6 || l === 13 || l === 31 || l === 26 || l === 27 || l === 3)
        return t;
    }
    return null;
  }
  function ja(t) {
    var l = t.tag;
    if (l === 5 || l === 26 || l === 27 || l === 6) return t.stateNode;
    throw Error(o(33));
  }
  function We(t) {
    var l = t[Kf];
    return l || (l = t[Kf] = { hoistableStyles: /* @__PURE__ */ new Map(), hoistableScripts: /* @__PURE__ */ new Map() }), l;
  }
  function Xt(t) {
    t[Ba] = !0;
  }
  var Jf = /* @__PURE__ */ new Set(), wf = {};
  function Oe(t, l) {
    $e(t, l), $e(t + "Capture", l);
  }
  function $e(t, l) {
    for (wf[t] = l, t = 0; t < l.length; t++)
      Jf.add(l[t]);
  }
  var Oy = RegExp(
    "^[:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD][:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD\\-.0-9\\u00B7\\u0300-\\u036F\\u203F-\\u2040]*$"
  ), kf = {}, Wf = {};
  function Dy(t) {
    return ni.call(Wf, t) ? !0 : ni.call(kf, t) ? !1 : Oy.test(t) ? Wf[t] = !0 : (kf[t] = !0, !1);
  }
  function qu(t, l, e) {
    if (Dy(l))
      if (e === null) t.removeAttribute(l);
      else {
        switch (typeof e) {
          case "undefined":
          case "function":
          case "symbol":
            t.removeAttribute(l);
            return;
          case "boolean":
            var a = l.toLowerCase().slice(0, 5);
            if (a !== "data-" && a !== "aria-") {
              t.removeAttribute(l);
              return;
            }
        }
        t.setAttribute(l, "" + e);
      }
  }
  function Yu(t, l, e) {
    if (e === null) t.removeAttribute(l);
    else {
      switch (typeof e) {
        case "undefined":
        case "function":
        case "symbol":
        case "boolean":
          t.removeAttribute(l);
          return;
      }
      t.setAttribute(l, "" + e);
    }
  }
  function jl(t, l, e, a) {
    if (a === null) t.removeAttribute(e);
    else {
      switch (typeof a) {
        case "undefined":
        case "function":
        case "symbol":
        case "boolean":
          t.removeAttribute(e);
          return;
      }
      t.setAttributeNS(l, e, "" + a);
    }
  }
  function gl(t) {
    switch (typeof t) {
      case "bigint":
      case "boolean":
      case "number":
      case "string":
      case "undefined":
        return t;
      case "object":
        return t;
      default:
        return "";
    }
  }
  function $f(t) {
    var l = t.type;
    return (t = t.nodeName) && t.toLowerCase() === "input" && (l === "checkbox" || l === "radio");
  }
  function Uy(t, l, e) {
    var a = Object.getOwnPropertyDescriptor(
      t.constructor.prototype,
      l
    );
    if (!t.hasOwnProperty(l) && typeof a < "u" && typeof a.get == "function" && typeof a.set == "function") {
      var u = a.get, n = a.set;
      return Object.defineProperty(t, l, {
        configurable: !0,
        get: function() {
          return u.call(this);
        },
        set: function(i) {
          e = "" + i, n.call(this, i);
        }
      }), Object.defineProperty(t, l, {
        enumerable: a.enumerable
      }), {
        getValue: function() {
          return e;
        },
        setValue: function(i) {
          e = "" + i;
        },
        stopTracking: function() {
          t._valueTracker = null, delete t[l];
        }
      };
    }
  }
  function yi(t) {
    if (!t._valueTracker) {
      var l = $f(t) ? "checked" : "value";
      t._valueTracker = Uy(
        t,
        l,
        "" + t[l]
      );
    }
  }
  function Ff(t) {
    if (!t) return !1;
    var l = t._valueTracker;
    if (!l) return !0;
    var e = l.getValue(), a = "";
    return t && (a = $f(t) ? t.checked ? "true" : "false" : t.value), t = a, t !== e ? (l.setValue(t), !0) : !1;
  }
  function Gu(t) {
    if (t = t || (typeof document < "u" ? document : void 0), typeof t > "u") return null;
    try {
      return t.activeElement || t.body;
    } catch {
      return t.body;
    }
  }
  var Ry = /[\n"\\]/g;
  function bl(t) {
    return t.replace(
      Ry,
      function(l) {
        return "\\" + l.charCodeAt(0).toString(16) + " ";
      }
    );
  }
  function mi(t, l, e, a, u, n, i, f) {
    t.name = "", i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" ? t.type = i : t.removeAttribute("type"), l != null ? i === "number" ? (l === 0 && t.value === "" || t.value != l) && (t.value = "" + gl(l)) : t.value !== "" + gl(l) && (t.value = "" + gl(l)) : i !== "submit" && i !== "reset" || t.removeAttribute("value"), l != null ? hi(t, i, gl(l)) : e != null ? hi(t, i, gl(e)) : a != null && t.removeAttribute("value"), u == null && n != null && (t.defaultChecked = !!n), u != null && (t.checked = u && typeof u != "function" && typeof u != "symbol"), f != null && typeof f != "function" && typeof f != "symbol" && typeof f != "boolean" ? t.name = "" + gl(f) : t.removeAttribute("name");
  }
  function If(t, l, e, a, u, n, i, f) {
    if (n != null && typeof n != "function" && typeof n != "symbol" && typeof n != "boolean" && (t.type = n), l != null || e != null) {
      if (!(n !== "submit" && n !== "reset" || l != null)) {
        yi(t);
        return;
      }
      e = e != null ? "" + gl(e) : "", l = l != null ? "" + gl(l) : e, f || l === t.value || (t.value = l), t.defaultValue = l;
    }
    a = a ?? u, a = typeof a != "function" && typeof a != "symbol" && !!a, t.checked = f ? t.checked : !!a, t.defaultChecked = !!a, i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" && (t.name = i), yi(t);
  }
  function hi(t, l, e) {
    l === "number" && Gu(t.ownerDocument) === t || t.defaultValue === "" + e || (t.defaultValue = "" + e);
  }
  function Fe(t, l, e, a) {
    if (t = t.options, l) {
      l = {};
      for (var u = 0; u < e.length; u++)
        l["$" + e[u]] = !0;
      for (e = 0; e < t.length; e++)
        u = l.hasOwnProperty("$" + t[e].value), t[e].selected !== u && (t[e].selected = u), u && a && (t[e].defaultSelected = !0);
    } else {
      for (e = "" + gl(e), l = null, u = 0; u < t.length; u++) {
        if (t[u].value === e) {
          t[u].selected = !0, a && (t[u].defaultSelected = !0);
          return;
        }
        l !== null || t[u].disabled || (l = t[u]);
      }
      l !== null && (l.selected = !0);
    }
  }
  function Pf(t, l, e) {
    if (l != null && (l = "" + gl(l), l !== t.value && (t.value = l), e == null)) {
      t.defaultValue !== l && (t.defaultValue = l);
      return;
    }
    t.defaultValue = e != null ? "" + gl(e) : "";
  }
  function to(t, l, e, a) {
    if (l == null) {
      if (a != null) {
        if (e != null) throw Error(o(92));
        if (gt(a)) {
          if (1 < a.length) throw Error(o(93));
          a = a[0];
        }
        e = a;
      }
      e == null && (e = ""), l = e;
    }
    e = gl(l), t.defaultValue = e, a = t.textContent, a === e && a !== "" && a !== null && (t.value = a), yi(t);
  }
  function Ie(t, l) {
    if (l) {
      var e = t.firstChild;
      if (e && e === t.lastChild && e.nodeType === 3) {
        e.nodeValue = l;
        return;
      }
    }
    t.textContent = l;
  }
  var Ny = new Set(
    "animationIterationCount aspectRatio borderImageOutset borderImageSlice borderImageWidth boxFlex boxFlexGroup boxOrdinalGroup columnCount columns flex flexGrow flexPositive flexShrink flexNegative flexOrder gridArea gridRow gridRowEnd gridRowSpan gridRowStart gridColumn gridColumnEnd gridColumnSpan gridColumnStart fontWeight lineClamp lineHeight opacity order orphans scale tabSize widows zIndex zoom fillOpacity floodOpacity stopOpacity strokeDasharray strokeDashoffset strokeMiterlimit strokeOpacity strokeWidth MozAnimationIterationCount MozBoxFlex MozBoxFlexGroup MozLineClamp msAnimationIterationCount msFlex msZoom msFlexGrow msFlexNegative msFlexOrder msFlexPositive msFlexShrink msGridColumn msGridColumnSpan msGridRow msGridRowSpan WebkitAnimationIterationCount WebkitBoxFlex WebKitBoxFlexGroup WebkitBoxOrdinalGroup WebkitColumnCount WebkitColumns WebkitFlex WebkitFlexGrow WebkitFlexPositive WebkitFlexShrink WebkitLineClamp".split(
      " "
    )
  );
  function lo(t, l, e) {
    var a = l.indexOf("--") === 0;
    e == null || typeof e == "boolean" || e === "" ? a ? t.setProperty(l, "") : l === "float" ? t.cssFloat = "" : t[l] = "" : a ? t.setProperty(l, e) : typeof e != "number" || e === 0 || Ny.has(l) ? l === "float" ? t.cssFloat = e : t[l] = ("" + e).trim() : t[l] = e + "px";
  }
  function eo(t, l, e) {
    if (l != null && typeof l != "object")
      throw Error(o(62));
    if (t = t.style, e != null) {
      for (var a in e)
        !e.hasOwnProperty(a) || l != null && l.hasOwnProperty(a) || (a.indexOf("--") === 0 ? t.setProperty(a, "") : a === "float" ? t.cssFloat = "" : t[a] = "");
      for (var u in l)
        a = l[u], l.hasOwnProperty(u) && e[u] !== a && lo(t, u, a);
    } else
      for (var n in l)
        l.hasOwnProperty(n) && lo(t, n, l[n]);
  }
  function vi(t) {
    if (t.indexOf("-") === -1) return !1;
    switch (t) {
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
  var Cy = /* @__PURE__ */ new Map([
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
  ]), Hy = /^[\u0000-\u001F ]*j[\r\n\t]*a[\r\n\t]*v[\r\n\t]*a[\r\n\t]*s[\r\n\t]*c[\r\n\t]*r[\r\n\t]*i[\r\n\t]*p[\r\n\t]*t[\r\n\t]*:/i;
  function Xu(t) {
    return Hy.test("" + t) ? "javascript:throw new Error('React has blocked a javascript: URL as a security precaution.')" : t;
  }
  function ql() {
  }
  var gi = null;
  function bi(t) {
    return t = t.target || t.srcElement || window, t.correspondingUseElement && (t = t.correspondingUseElement), t.nodeType === 3 ? t.parentNode : t;
  }
  var Pe = null, ta = null;
  function ao(t) {
    var l = ke(t);
    if (l && (t = l.stateNode)) {
      var e = t[tl] || null;
      t: switch (t = l.stateNode, l.type) {
        case "input":
          if (mi(
            t,
            e.value,
            e.defaultValue,
            e.defaultValue,
            e.checked,
            e.defaultChecked,
            e.type,
            e.name
          ), l = e.name, e.type === "radio" && l != null) {
            for (e = t; e.parentNode; ) e = e.parentNode;
            for (e = e.querySelectorAll(
              'input[name="' + bl(
                "" + l
              ) + '"][type="radio"]'
            ), l = 0; l < e.length; l++) {
              var a = e[l];
              if (a !== t && a.form === t.form) {
                var u = a[tl] || null;
                if (!u) throw Error(o(90));
                mi(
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
            for (l = 0; l < e.length; l++)
              a = e[l], a.form === t.form && Ff(a);
          }
          break t;
        case "textarea":
          Pf(t, e.value, e.defaultValue);
          break t;
        case "select":
          l = e.value, l != null && Fe(t, !!e.multiple, l, !1);
      }
    }
  }
  var Si = !1;
  function uo(t, l, e) {
    if (Si) return t(l, e);
    Si = !0;
    try {
      var a = t(l);
      return a;
    } finally {
      if (Si = !1, (Pe !== null || ta !== null) && (Dn(), Pe && (l = Pe, t = ta, ta = Pe = null, ao(l), t)))
        for (l = 0; l < t.length; l++) ao(t[l]);
    }
  }
  function qa(t, l) {
    var e = t.stateNode;
    if (e === null) return null;
    var a = e[tl] || null;
    if (a === null) return null;
    e = a[l];
    t: switch (l) {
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
        (a = !a.disabled) || (t = t.type, a = !(t === "button" || t === "input" || t === "select" || t === "textarea")), t = !a;
        break t;
      default:
        t = !1;
    }
    if (t) return null;
    if (e && typeof e != "function")
      throw Error(
        o(231, l, typeof e)
      );
    return e;
  }
  var Yl = !(typeof window > "u" || typeof window.document > "u" || typeof window.document.createElement > "u"), pi = !1;
  if (Yl)
    try {
      var Ya = {};
      Object.defineProperty(Ya, "passive", {
        get: function() {
          pi = !0;
        }
      }), window.addEventListener("test", Ya, Ya), window.removeEventListener("test", Ya, Ya);
    } catch {
      pi = !1;
    }
  var ee = null, _i = null, Qu = null;
  function no() {
    if (Qu) return Qu;
    var t, l = _i, e = l.length, a, u = "value" in ee ? ee.value : ee.textContent, n = u.length;
    for (t = 0; t < e && l[t] === u[t]; t++) ;
    var i = e - t;
    for (a = 1; a <= i && l[e - a] === u[n - a]; a++) ;
    return Qu = u.slice(t, 1 < a ? 1 - a : void 0);
  }
  function Zu(t) {
    var l = t.keyCode;
    return "charCode" in t ? (t = t.charCode, t === 0 && l === 13 && (t = 13)) : t = l, t === 10 && (t = 13), 32 <= t || t === 13 ? t : 0;
  }
  function Lu() {
    return !0;
  }
  function io() {
    return !1;
  }
  function ll(t) {
    function l(e, a, u, n, i) {
      this._reactName = e, this._targetInst = u, this.type = a, this.nativeEvent = n, this.target = i, this.currentTarget = null;
      for (var f in t)
        t.hasOwnProperty(f) && (e = t[f], this[f] = e ? e(n) : n[f]);
      return this.isDefaultPrevented = (n.defaultPrevented != null ? n.defaultPrevented : n.returnValue === !1) ? Lu : io, this.isPropagationStopped = io, this;
    }
    return N(l.prototype, {
      preventDefault: function() {
        this.defaultPrevented = !0;
        var e = this.nativeEvent;
        e && (e.preventDefault ? e.preventDefault() : typeof e.returnValue != "unknown" && (e.returnValue = !1), this.isDefaultPrevented = Lu);
      },
      stopPropagation: function() {
        var e = this.nativeEvent;
        e && (e.stopPropagation ? e.stopPropagation() : typeof e.cancelBubble != "unknown" && (e.cancelBubble = !0), this.isPropagationStopped = Lu);
      },
      persist: function() {
      },
      isPersistent: Lu
    }), l;
  }
  var De = {
    eventPhase: 0,
    bubbles: 0,
    cancelable: 0,
    timeStamp: function(t) {
      return t.timeStamp || Date.now();
    },
    defaultPrevented: 0,
    isTrusted: 0
  }, Vu = ll(De), Ga = N({}, De, { view: 0, detail: 0 }), xy = ll(Ga), zi, Ti, Xa, Ku = N({}, Ga, {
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
    relatedTarget: function(t) {
      return t.relatedTarget === void 0 ? t.fromElement === t.srcElement ? t.toElement : t.fromElement : t.relatedTarget;
    },
    movementX: function(t) {
      return "movementX" in t ? t.movementX : (t !== Xa && (Xa && t.type === "mousemove" ? (zi = t.screenX - Xa.screenX, Ti = t.screenY - Xa.screenY) : Ti = zi = 0, Xa = t), zi);
    },
    movementY: function(t) {
      return "movementY" in t ? t.movementY : Ti;
    }
  }), co = ll(Ku), By = N({}, Ku, { dataTransfer: 0 }), jy = ll(By), qy = N({}, Ga, { relatedTarget: 0 }), Ai = ll(qy), Yy = N({}, De, {
    animationName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), Gy = ll(Yy), Xy = N({}, De, {
    clipboardData: function(t) {
      return "clipboardData" in t ? t.clipboardData : window.clipboardData;
    }
  }), Qy = ll(Xy), Zy = N({}, De, { data: 0 }), fo = ll(Zy), Ly = {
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
  }, Vy = {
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
  }, Ky = {
    Alt: "altKey",
    Control: "ctrlKey",
    Meta: "metaKey",
    Shift: "shiftKey"
  };
  function Jy(t) {
    var l = this.nativeEvent;
    return l.getModifierState ? l.getModifierState(t) : (t = Ky[t]) ? !!l[t] : !1;
  }
  function Ei() {
    return Jy;
  }
  var wy = N({}, Ga, {
    key: function(t) {
      if (t.key) {
        var l = Ly[t.key] || t.key;
        if (l !== "Unidentified") return l;
      }
      return t.type === "keypress" ? (t = Zu(t), t === 13 ? "Enter" : String.fromCharCode(t)) : t.type === "keydown" || t.type === "keyup" ? Vy[t.keyCode] || "Unidentified" : "";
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
    charCode: function(t) {
      return t.type === "keypress" ? Zu(t) : 0;
    },
    keyCode: function(t) {
      return t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    },
    which: function(t) {
      return t.type === "keypress" ? Zu(t) : t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    }
  }), ky = ll(wy), Wy = N({}, Ku, {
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
  }), oo = ll(Wy), $y = N({}, Ga, {
    touches: 0,
    targetTouches: 0,
    changedTouches: 0,
    altKey: 0,
    metaKey: 0,
    ctrlKey: 0,
    shiftKey: 0,
    getModifierState: Ei
  }), Fy = ll($y), Iy = N({}, De, {
    propertyName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), Py = ll(Iy), t0 = N({}, Ku, {
    deltaX: function(t) {
      return "deltaX" in t ? t.deltaX : "wheelDeltaX" in t ? -t.wheelDeltaX : 0;
    },
    deltaY: function(t) {
      return "deltaY" in t ? t.deltaY : "wheelDeltaY" in t ? -t.wheelDeltaY : "wheelDelta" in t ? -t.wheelDelta : 0;
    },
    deltaZ: 0,
    deltaMode: 0
  }), l0 = ll(t0), e0 = N({}, De, {
    newState: 0,
    oldState: 0
  }), a0 = ll(e0), u0 = [9, 13, 27, 32], Mi = Yl && "CompositionEvent" in window, Qa = null;
  Yl && "documentMode" in document && (Qa = document.documentMode);
  var n0 = Yl && "TextEvent" in window && !Qa, so = Yl && (!Mi || Qa && 8 < Qa && 11 >= Qa), ro = " ", yo = !1;
  function mo(t, l) {
    switch (t) {
      case "keyup":
        return u0.indexOf(l.keyCode) !== -1;
      case "keydown":
        return l.keyCode !== 229;
      case "keypress":
      case "mousedown":
      case "focusout":
        return !0;
      default:
        return !1;
    }
  }
  function ho(t) {
    return t = t.detail, typeof t == "object" && "data" in t ? t.data : null;
  }
  var la = !1;
  function i0(t, l) {
    switch (t) {
      case "compositionend":
        return ho(l);
      case "keypress":
        return l.which !== 32 ? null : (yo = !0, ro);
      case "textInput":
        return t = l.data, t === ro && yo ? null : t;
      default:
        return null;
    }
  }
  function c0(t, l) {
    if (la)
      return t === "compositionend" || !Mi && mo(t, l) ? (t = no(), Qu = _i = ee = null, la = !1, t) : null;
    switch (t) {
      case "paste":
        return null;
      case "keypress":
        if (!(l.ctrlKey || l.altKey || l.metaKey) || l.ctrlKey && l.altKey) {
          if (l.char && 1 < l.char.length)
            return l.char;
          if (l.which) return String.fromCharCode(l.which);
        }
        return null;
      case "compositionend":
        return so && l.locale !== "ko" ? null : l.data;
      default:
        return null;
    }
  }
  var f0 = {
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
  function vo(t) {
    var l = t && t.nodeName && t.nodeName.toLowerCase();
    return l === "input" ? !!f0[t.type] : l === "textarea";
  }
  function go(t, l, e, a) {
    Pe ? ta ? ta.push(a) : ta = [a] : Pe = a, l = Bn(l, "onChange"), 0 < l.length && (e = new Vu(
      "onChange",
      "change",
      null,
      e,
      a
    ), t.push({ event: e, listeners: l }));
  }
  var Za = null, La = null;
  function o0(t) {
    Pr(t, 0);
  }
  function Ju(t) {
    var l = ja(t);
    if (Ff(l)) return t;
  }
  function bo(t, l) {
    if (t === "change") return l;
  }
  var So = !1;
  if (Yl) {
    var Oi;
    if (Yl) {
      var Di = "oninput" in document;
      if (!Di) {
        var po = document.createElement("div");
        po.setAttribute("oninput", "return;"), Di = typeof po.oninput == "function";
      }
      Oi = Di;
    } else Oi = !1;
    So = Oi && (!document.documentMode || 9 < document.documentMode);
  }
  function _o() {
    Za && (Za.detachEvent("onpropertychange", zo), La = Za = null);
  }
  function zo(t) {
    if (t.propertyName === "value" && Ju(La)) {
      var l = [];
      go(
        l,
        La,
        t,
        bi(t)
      ), uo(o0, l);
    }
  }
  function s0(t, l, e) {
    t === "focusin" ? (_o(), Za = l, La = e, Za.attachEvent("onpropertychange", zo)) : t === "focusout" && _o();
  }
  function r0(t) {
    if (t === "selectionchange" || t === "keyup" || t === "keydown")
      return Ju(La);
  }
  function d0(t, l) {
    if (t === "click") return Ju(l);
  }
  function y0(t, l) {
    if (t === "input" || t === "change")
      return Ju(l);
  }
  function m0(t, l) {
    return t === l && (t !== 0 || 1 / t === 1 / l) || t !== t && l !== l;
  }
  var sl = typeof Object.is == "function" ? Object.is : m0;
  function Va(t, l) {
    if (sl(t, l)) return !0;
    if (typeof t != "object" || t === null || typeof l != "object" || l === null)
      return !1;
    var e = Object.keys(t), a = Object.keys(l);
    if (e.length !== a.length) return !1;
    for (a = 0; a < e.length; a++) {
      var u = e[a];
      if (!ni.call(l, u) || !sl(t[u], l[u]))
        return !1;
    }
    return !0;
  }
  function To(t) {
    for (; t && t.firstChild; ) t = t.firstChild;
    return t;
  }
  function Ao(t, l) {
    var e = To(t);
    t = 0;
    for (var a; e; ) {
      if (e.nodeType === 3) {
        if (a = t + e.textContent.length, t <= l && a >= l)
          return { node: e, offset: l - t };
        t = a;
      }
      t: {
        for (; e; ) {
          if (e.nextSibling) {
            e = e.nextSibling;
            break t;
          }
          e = e.parentNode;
        }
        e = void 0;
      }
      e = To(e);
    }
  }
  function Eo(t, l) {
    return t && l ? t === l ? !0 : t && t.nodeType === 3 ? !1 : l && l.nodeType === 3 ? Eo(t, l.parentNode) : "contains" in t ? t.contains(l) : t.compareDocumentPosition ? !!(t.compareDocumentPosition(l) & 16) : !1 : !1;
  }
  function Mo(t) {
    t = t != null && t.ownerDocument != null && t.ownerDocument.defaultView != null ? t.ownerDocument.defaultView : window;
    for (var l = Gu(t.document); l instanceof t.HTMLIFrameElement; ) {
      try {
        var e = typeof l.contentWindow.location.href == "string";
      } catch {
        e = !1;
      }
      if (e) t = l.contentWindow;
      else break;
      l = Gu(t.document);
    }
    return l;
  }
  function Ui(t) {
    var l = t && t.nodeName && t.nodeName.toLowerCase();
    return l && (l === "input" && (t.type === "text" || t.type === "search" || t.type === "tel" || t.type === "url" || t.type === "password") || l === "textarea" || t.contentEditable === "true");
  }
  var h0 = Yl && "documentMode" in document && 11 >= document.documentMode, ea = null, Ri = null, Ka = null, Ni = !1;
  function Oo(t, l, e) {
    var a = e.window === e ? e.document : e.nodeType === 9 ? e : e.ownerDocument;
    Ni || ea == null || ea !== Gu(a) || (a = ea, "selectionStart" in a && Ui(a) ? a = { start: a.selectionStart, end: a.selectionEnd } : (a = (a.ownerDocument && a.ownerDocument.defaultView || window).getSelection(), a = {
      anchorNode: a.anchorNode,
      anchorOffset: a.anchorOffset,
      focusNode: a.focusNode,
      focusOffset: a.focusOffset
    }), Ka && Va(Ka, a) || (Ka = a, a = Bn(Ri, "onSelect"), 0 < a.length && (l = new Vu(
      "onSelect",
      "select",
      null,
      l,
      e
    ), t.push({ event: l, listeners: a }), l.target = ea)));
  }
  function Ue(t, l) {
    var e = {};
    return e[t.toLowerCase()] = l.toLowerCase(), e["Webkit" + t] = "webkit" + l, e["Moz" + t] = "moz" + l, e;
  }
  var aa = {
    animationend: Ue("Animation", "AnimationEnd"),
    animationiteration: Ue("Animation", "AnimationIteration"),
    animationstart: Ue("Animation", "AnimationStart"),
    transitionrun: Ue("Transition", "TransitionRun"),
    transitionstart: Ue("Transition", "TransitionStart"),
    transitioncancel: Ue("Transition", "TransitionCancel"),
    transitionend: Ue("Transition", "TransitionEnd")
  }, Ci = {}, Do = {};
  Yl && (Do = document.createElement("div").style, "AnimationEvent" in window || (delete aa.animationend.animation, delete aa.animationiteration.animation, delete aa.animationstart.animation), "TransitionEvent" in window || delete aa.transitionend.transition);
  function Re(t) {
    if (Ci[t]) return Ci[t];
    if (!aa[t]) return t;
    var l = aa[t], e;
    for (e in l)
      if (l.hasOwnProperty(e) && e in Do)
        return Ci[t] = l[e];
    return t;
  }
  var Uo = Re("animationend"), Ro = Re("animationiteration"), No = Re("animationstart"), v0 = Re("transitionrun"), g0 = Re("transitionstart"), b0 = Re("transitioncancel"), Co = Re("transitionend"), Ho = /* @__PURE__ */ new Map(), Hi = "abort auxClick beforeToggle cancel canPlay canPlayThrough click close contextMenu copy cut drag dragEnd dragEnter dragExit dragLeave dragOver dragStart drop durationChange emptied encrypted ended error gotPointerCapture input invalid keyDown keyPress keyUp load loadedData loadedMetadata loadStart lostPointerCapture mouseDown mouseMove mouseOut mouseOver mouseUp paste pause play playing pointerCancel pointerDown pointerMove pointerOut pointerOver pointerUp progress rateChange reset resize seeked seeking stalled submit suspend timeUpdate touchCancel touchEnd touchStart volumeChange scroll toggle touchMove waiting wheel".split(
    " "
  );
  Hi.push("scrollEnd");
  function Dl(t, l) {
    Ho.set(t, l), Oe(l, [t]);
  }
  var wu = typeof reportError == "function" ? reportError : function(t) {
    if (typeof window == "object" && typeof window.ErrorEvent == "function") {
      var l = new window.ErrorEvent("error", {
        bubbles: !0,
        cancelable: !0,
        message: typeof t == "object" && t !== null && typeof t.message == "string" ? String(t.message) : String(t),
        error: t
      });
      if (!window.dispatchEvent(l)) return;
    } else if (typeof process == "object" && typeof process.emit == "function") {
      process.emit("uncaughtException", t);
      return;
    }
    console.error(t);
  }, Sl = [], ua = 0, xi = 0;
  function ku() {
    for (var t = ua, l = xi = ua = 0; l < t; ) {
      var e = Sl[l];
      Sl[l++] = null;
      var a = Sl[l];
      Sl[l++] = null;
      var u = Sl[l];
      Sl[l++] = null;
      var n = Sl[l];
      if (Sl[l++] = null, a !== null && u !== null) {
        var i = a.pending;
        i === null ? u.next = u : (u.next = i.next, i.next = u), a.pending = u;
      }
      n !== 0 && xo(e, u, n);
    }
  }
  function Wu(t, l, e, a) {
    Sl[ua++] = t, Sl[ua++] = l, Sl[ua++] = e, Sl[ua++] = a, xi |= a, t.lanes |= a, t = t.alternate, t !== null && (t.lanes |= a);
  }
  function Bi(t, l, e, a) {
    return Wu(t, l, e, a), $u(t);
  }
  function Ne(t, l) {
    return Wu(t, null, null, l), $u(t);
  }
  function xo(t, l, e) {
    t.lanes |= e;
    var a = t.alternate;
    a !== null && (a.lanes |= e);
    for (var u = !1, n = t.return; n !== null; )
      n.childLanes |= e, a = n.alternate, a !== null && (a.childLanes |= e), n.tag === 22 && (t = n.stateNode, t === null || t._visibility & 1 || (u = !0)), t = n, n = n.return;
    return t.tag === 3 ? (n = t.stateNode, u && l !== null && (u = 31 - ol(e), t = n.hiddenUpdates, a = t[u], a === null ? t[u] = [l] : a.push(l), l.lane = e | 536870912), n) : null;
  }
  function $u(t) {
    if (50 < yu)
      throw yu = 0, Vc = null, Error(o(185));
    for (var l = t.return; l !== null; )
      t = l, l = t.return;
    return t.tag === 3 ? t.stateNode : null;
  }
  var na = {};
  function S0(t, l, e, a) {
    this.tag = t, this.key = e, this.sibling = this.child = this.return = this.stateNode = this.type = this.elementType = null, this.index = 0, this.refCleanup = this.ref = null, this.pendingProps = l, this.dependencies = this.memoizedState = this.updateQueue = this.memoizedProps = null, this.mode = a, this.subtreeFlags = this.flags = 0, this.deletions = null, this.childLanes = this.lanes = 0, this.alternate = null;
  }
  function rl(t, l, e, a) {
    return new S0(t, l, e, a);
  }
  function ji(t) {
    return t = t.prototype, !(!t || !t.isReactComponent);
  }
  function Gl(t, l) {
    var e = t.alternate;
    return e === null ? (e = rl(
      t.tag,
      l,
      t.key,
      t.mode
    ), e.elementType = t.elementType, e.type = t.type, e.stateNode = t.stateNode, e.alternate = t, t.alternate = e) : (e.pendingProps = l, e.type = t.type, e.flags = 0, e.subtreeFlags = 0, e.deletions = null), e.flags = t.flags & 65011712, e.childLanes = t.childLanes, e.lanes = t.lanes, e.child = t.child, e.memoizedProps = t.memoizedProps, e.memoizedState = t.memoizedState, e.updateQueue = t.updateQueue, l = t.dependencies, e.dependencies = l === null ? null : { lanes: l.lanes, firstContext: l.firstContext }, e.sibling = t.sibling, e.index = t.index, e.ref = t.ref, e.refCleanup = t.refCleanup, e;
  }
  function Bo(t, l) {
    t.flags &= 65011714;
    var e = t.alternate;
    return e === null ? (t.childLanes = 0, t.lanes = l, t.child = null, t.subtreeFlags = 0, t.memoizedProps = null, t.memoizedState = null, t.updateQueue = null, t.dependencies = null, t.stateNode = null) : (t.childLanes = e.childLanes, t.lanes = e.lanes, t.child = e.child, t.subtreeFlags = 0, t.deletions = null, t.memoizedProps = e.memoizedProps, t.memoizedState = e.memoizedState, t.updateQueue = e.updateQueue, t.type = e.type, l = e.dependencies, t.dependencies = l === null ? null : {
      lanes: l.lanes,
      firstContext: l.firstContext
    }), t;
  }
  function Fu(t, l, e, a, u, n) {
    var i = 0;
    if (a = t, typeof t == "function") ji(t) && (i = 1);
    else if (typeof t == "string")
      i = Am(
        t,
        e,
        q.current
      ) ? 26 : t === "html" || t === "head" || t === "body" ? 27 : 5;
    else
      t: switch (t) {
        case Yt:
          return t = rl(31, e, l, u), t.elementType = Yt, t.lanes = n, t;
        case ot:
          return Ce(e.children, u, n, l);
        case X:
          i = 8, u |= 24;
          break;
        case k:
          return t = rl(12, e, l, u | 2), t.elementType = k, t.lanes = n, t;
        case dt:
          return t = rl(13, e, l, u), t.elementType = dt, t.lanes = n, t;
        case yt:
          return t = rl(19, e, l, u), t.elementType = yt, t.lanes = n, t;
        default:
          if (typeof t == "object" && t !== null)
            switch (t.$$typeof) {
              case Z:
                i = 10;
                break t;
              case w:
                i = 9;
                break t;
              case ht:
                i = 11;
                break t;
              case K:
                i = 14;
                break t;
              case pt:
                i = 16, a = null;
                break t;
            }
          i = 29, e = Error(
            o(130, t === null ? "null" : typeof t, "")
          ), a = null;
      }
    return l = rl(i, e, l, u), l.elementType = t, l.type = a, l.lanes = n, l;
  }
  function Ce(t, l, e, a) {
    return t = rl(7, t, a, l), t.lanes = e, t;
  }
  function qi(t, l, e) {
    return t = rl(6, t, null, l), t.lanes = e, t;
  }
  function jo(t) {
    var l = rl(18, null, null, 0);
    return l.stateNode = t, l;
  }
  function Yi(t, l, e) {
    return l = rl(
      4,
      t.children !== null ? t.children : [],
      t.key,
      l
    ), l.lanes = e, l.stateNode = {
      containerInfo: t.containerInfo,
      pendingChildren: null,
      implementation: t.implementation
    }, l;
  }
  var qo = /* @__PURE__ */ new WeakMap();
  function pl(t, l) {
    if (typeof t == "object" && t !== null) {
      var e = qo.get(t);
      return e !== void 0 ? e : (l = {
        value: t,
        source: l,
        stack: Bf(l)
      }, qo.set(t, l), l);
    }
    return {
      value: t,
      source: l,
      stack: Bf(l)
    };
  }
  var ia = [], ca = 0, Iu = null, Ja = 0, _l = [], zl = 0, ae = null, Nl = 1, Cl = "";
  function Xl(t, l) {
    ia[ca++] = Ja, ia[ca++] = Iu, Iu = t, Ja = l;
  }
  function Yo(t, l, e) {
    _l[zl++] = Nl, _l[zl++] = Cl, _l[zl++] = ae, ae = t;
    var a = Nl;
    t = Cl;
    var u = 32 - ol(a) - 1;
    a &= ~(1 << u), e += 1;
    var n = 32 - ol(l) + u;
    if (30 < n) {
      var i = u - u % 5;
      n = (a & (1 << i) - 1).toString(32), a >>= i, u -= i, Nl = 1 << 32 - ol(l) + u | e << u | a, Cl = n + t;
    } else
      Nl = 1 << n | e << u | a, Cl = t;
  }
  function Gi(t) {
    t.return !== null && (Xl(t, 1), Yo(t, 1, 0));
  }
  function Xi(t) {
    for (; t === Iu; )
      Iu = ia[--ca], ia[ca] = null, Ja = ia[--ca], ia[ca] = null;
    for (; t === ae; )
      ae = _l[--zl], _l[zl] = null, Cl = _l[--zl], _l[zl] = null, Nl = _l[--zl], _l[zl] = null;
  }
  function Go(t, l) {
    _l[zl++] = Nl, _l[zl++] = Cl, _l[zl++] = ae, Nl = l.id, Cl = l.overflow, ae = t;
  }
  var Lt = null, Et = null, ft = !1, ue = null, Tl = !1, Qi = Error(o(519));
  function ne(t) {
    var l = Error(
      o(
        418,
        1 < arguments.length && arguments[1] !== void 0 && arguments[1] ? "text" : "HTML",
        ""
      )
    );
    throw wa(pl(l, t)), Qi;
  }
  function Xo(t) {
    var l = t.stateNode, e = t.type, a = t.memoizedProps;
    switch (l[Zt] = t, l[tl] = a, e) {
      case "dialog":
        nt("cancel", l), nt("close", l);
        break;
      case "iframe":
      case "object":
      case "embed":
        nt("load", l);
        break;
      case "video":
      case "audio":
        for (e = 0; e < hu.length; e++)
          nt(hu[e], l);
        break;
      case "source":
        nt("error", l);
        break;
      case "img":
      case "image":
      case "link":
        nt("error", l), nt("load", l);
        break;
      case "details":
        nt("toggle", l);
        break;
      case "input":
        nt("invalid", l), If(
          l,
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
        nt("invalid", l);
        break;
      case "textarea":
        nt("invalid", l), to(l, a.value, a.defaultValue, a.children);
    }
    e = a.children, typeof e != "string" && typeof e != "number" && typeof e != "bigint" || l.textContent === "" + e || a.suppressHydrationWarning === !0 || ad(l.textContent, e) ? (a.popover != null && (nt("beforetoggle", l), nt("toggle", l)), a.onScroll != null && nt("scroll", l), a.onScrollEnd != null && nt("scrollend", l), a.onClick != null && (l.onclick = ql), l = !0) : l = !1, l || ne(t, !0);
  }
  function Qo(t) {
    for (Lt = t.return; Lt; )
      switch (Lt.tag) {
        case 5:
        case 31:
        case 13:
          Tl = !1;
          return;
        case 27:
        case 3:
          Tl = !0;
          return;
        default:
          Lt = Lt.return;
      }
  }
  function fa(t) {
    if (t !== Lt) return !1;
    if (!ft) return Qo(t), ft = !0, !1;
    var l = t.tag, e;
    if ((e = l !== 3 && l !== 27) && ((e = l === 5) && (e = t.type, e = !(e !== "form" && e !== "button") || nf(t.type, t.memoizedProps)), e = !e), e && Et && ne(t), Qo(t), l === 13) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(o(317));
      Et = dd(t);
    } else if (l === 31) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(o(317));
      Et = dd(t);
    } else
      l === 27 ? (l = Et, Se(t.type) ? (t = rf, rf = null, Et = t) : Et = l) : Et = Lt ? El(t.stateNode.nextSibling) : null;
    return !0;
  }
  function He() {
    Et = Lt = null, ft = !1;
  }
  function Zi() {
    var t = ue;
    return t !== null && (nl === null ? nl = t : nl.push.apply(
      nl,
      t
    ), ue = null), t;
  }
  function wa(t) {
    ue === null ? ue = [t] : ue.push(t);
  }
  var Li = d(null), xe = null, Ql = null;
  function ie(t, l, e) {
    B(Li, l._currentValue), l._currentValue = e;
  }
  function Zl(t) {
    t._currentValue = Li.current, D(Li);
  }
  function Vi(t, l, e) {
    for (; t !== null; ) {
      var a = t.alternate;
      if ((t.childLanes & l) !== l ? (t.childLanes |= l, a !== null && (a.childLanes |= l)) : a !== null && (a.childLanes & l) !== l && (a.childLanes |= l), t === e) break;
      t = t.return;
    }
  }
  function Ki(t, l, e, a) {
    var u = t.child;
    for (u !== null && (u.return = t); u !== null; ) {
      var n = u.dependencies;
      if (n !== null) {
        var i = u.child;
        n = n.firstContext;
        t: for (; n !== null; ) {
          var f = n;
          n = u;
          for (var s = 0; s < l.length; s++)
            if (f.context === l[s]) {
              n.lanes |= e, f = n.alternate, f !== null && (f.lanes |= e), Vi(
                n.return,
                e,
                t
              ), a || (i = null);
              break t;
            }
          n = f.next;
        }
      } else if (u.tag === 18) {
        if (i = u.return, i === null) throw Error(o(341));
        i.lanes |= e, n = i.alternate, n !== null && (n.lanes |= e), Vi(i, e, t), i = null;
      } else i = u.child;
      if (i !== null) i.return = u;
      else
        for (i = u; i !== null; ) {
          if (i === t) {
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
  function oa(t, l, e, a) {
    t = null;
    for (var u = l, n = !1; u !== null; ) {
      if (!n) {
        if ((u.flags & 524288) !== 0) n = !0;
        else if ((u.flags & 262144) !== 0) break;
      }
      if (u.tag === 10) {
        var i = u.alternate;
        if (i === null) throw Error(o(387));
        if (i = i.memoizedProps, i !== null) {
          var f = u.type;
          sl(u.pendingProps.value, i.value) || (t !== null ? t.push(f) : t = [f]);
        }
      } else if (u === vt.current) {
        if (i = u.alternate, i === null) throw Error(o(387));
        i.memoizedState.memoizedState !== u.memoizedState.memoizedState && (t !== null ? t.push(pu) : t = [pu]);
      }
      u = u.return;
    }
    t !== null && Ki(
      l,
      t,
      e,
      a
    ), l.flags |= 262144;
  }
  function Pu(t) {
    for (t = t.firstContext; t !== null; ) {
      if (!sl(
        t.context._currentValue,
        t.memoizedValue
      ))
        return !0;
      t = t.next;
    }
    return !1;
  }
  function Be(t) {
    xe = t, Ql = null, t = t.dependencies, t !== null && (t.firstContext = null);
  }
  function Vt(t) {
    return Zo(xe, t);
  }
  function tn(t, l) {
    return xe === null && Be(t), Zo(t, l);
  }
  function Zo(t, l) {
    var e = l._currentValue;
    if (l = { context: l, memoizedValue: e, next: null }, Ql === null) {
      if (t === null) throw Error(o(308));
      Ql = l, t.dependencies = { lanes: 0, firstContext: l }, t.flags |= 524288;
    } else Ql = Ql.next = l;
    return e;
  }
  var p0 = typeof AbortController < "u" ? AbortController : function() {
    var t = [], l = this.signal = {
      aborted: !1,
      addEventListener: function(e, a) {
        t.push(a);
      }
    };
    this.abort = function() {
      l.aborted = !0, t.forEach(function(e) {
        return e();
      });
    };
  }, _0 = c.unstable_scheduleCallback, z0 = c.unstable_NormalPriority, Ht = {
    $$typeof: Z,
    Consumer: null,
    Provider: null,
    _currentValue: null,
    _currentValue2: null,
    _threadCount: 0
  };
  function Ji() {
    return {
      controller: new p0(),
      data: /* @__PURE__ */ new Map(),
      refCount: 0
    };
  }
  function ka(t) {
    t.refCount--, t.refCount === 0 && _0(z0, function() {
      t.controller.abort();
    });
  }
  var Wa = null, wi = 0, sa = 0, ra = null;
  function T0(t, l) {
    if (Wa === null) {
      var e = Wa = [];
      wi = 0, sa = $c(), ra = {
        status: "pending",
        value: void 0,
        then: function(a) {
          e.push(a);
        }
      };
    }
    return wi++, l.then(Lo, Lo), l;
  }
  function Lo() {
    if (--wi === 0 && Wa !== null) {
      ra !== null && (ra.status = "fulfilled");
      var t = Wa;
      Wa = null, sa = 0, ra = null;
      for (var l = 0; l < t.length; l++) (0, t[l])();
    }
  }
  function A0(t, l) {
    var e = [], a = {
      status: "pending",
      value: null,
      reason: null,
      then: function(u) {
        e.push(u);
      }
    };
    return t.then(
      function() {
        a.status = "fulfilled", a.value = l;
        for (var u = 0; u < e.length; u++) (0, e[u])(l);
      },
      function(u) {
        for (a.status = "rejected", a.reason = u, u = 0; u < e.length; u++)
          (0, e[u])(void 0);
      }
    ), a;
  }
  var Vo = E.S;
  E.S = function(t, l) {
    Or = cl(), typeof l == "object" && l !== null && typeof l.then == "function" && T0(t, l), Vo !== null && Vo(t, l);
  };
  var je = d(null);
  function ki() {
    var t = je.current;
    return t !== null ? t : At.pooledCache;
  }
  function ln(t, l) {
    l === null ? B(je, je.current) : B(je, l.pool);
  }
  function Ko() {
    var t = ki();
    return t === null ? null : { parent: Ht._currentValue, pool: t };
  }
  var da = Error(o(460)), Wi = Error(o(474)), en = Error(o(542)), an = { then: function() {
  } };
  function Jo(t) {
    return t = t.status, t === "fulfilled" || t === "rejected";
  }
  function wo(t, l, e) {
    switch (e = t[e], e === void 0 ? t.push(l) : e !== l && (l.then(ql, ql), l = e), l.status) {
      case "fulfilled":
        return l.value;
      case "rejected":
        throw t = l.reason, Wo(t), t;
      default:
        if (typeof l.status == "string") l.then(ql, ql);
        else {
          if (t = At, t !== null && 100 < t.shellSuspendCounter)
            throw Error(o(482));
          t = l, t.status = "pending", t.then(
            function(a) {
              if (l.status === "pending") {
                var u = l;
                u.status = "fulfilled", u.value = a;
              }
            },
            function(a) {
              if (l.status === "pending") {
                var u = l;
                u.status = "rejected", u.reason = a;
              }
            }
          );
        }
        switch (l.status) {
          case "fulfilled":
            return l.value;
          case "rejected":
            throw t = l.reason, Wo(t), t;
        }
        throw Ye = l, da;
    }
  }
  function qe(t) {
    try {
      var l = t._init;
      return l(t._payload);
    } catch (e) {
      throw e !== null && typeof e == "object" && typeof e.then == "function" ? (Ye = e, da) : e;
    }
  }
  var Ye = null;
  function ko() {
    if (Ye === null) throw Error(o(459));
    var t = Ye;
    return Ye = null, t;
  }
  function Wo(t) {
    if (t === da || t === en)
      throw Error(o(483));
  }
  var ya = null, $a = 0;
  function un(t) {
    var l = $a;
    return $a += 1, ya === null && (ya = []), wo(ya, t, l);
  }
  function Fa(t, l) {
    l = l.props.ref, t.ref = l !== void 0 ? l : null;
  }
  function nn(t, l) {
    throw l.$$typeof === G ? Error(o(525)) : (t = Object.prototype.toString.call(l), Error(
      o(
        31,
        t === "[object Object]" ? "object with keys {" + Object.keys(l).join(", ") + "}" : t
      )
    ));
  }
  function $o(t) {
    function l(m, r) {
      if (t) {
        var g = m.deletions;
        g === null ? (m.deletions = [r], m.flags |= 16) : g.push(r);
      }
    }
    function e(m, r) {
      if (!t) return null;
      for (; r !== null; )
        l(m, r), r = r.sibling;
      return null;
    }
    function a(m) {
      for (var r = /* @__PURE__ */ new Map(); m !== null; )
        m.key !== null ? r.set(m.key, m) : r.set(m.index, m), m = m.sibling;
      return r;
    }
    function u(m, r) {
      return m = Gl(m, r), m.index = 0, m.sibling = null, m;
    }
    function n(m, r, g) {
      return m.index = g, t ? (g = m.alternate, g !== null ? (g = g.index, g < r ? (m.flags |= 67108866, r) : g) : (m.flags |= 67108866, r)) : (m.flags |= 1048576, r);
    }
    function i(m) {
      return t && m.alternate === null && (m.flags |= 67108866), m;
    }
    function f(m, r, g, M) {
      return r === null || r.tag !== 6 ? (r = qi(g, m.mode, M), r.return = m, r) : (r = u(r, g), r.return = m, r);
    }
    function s(m, r, g, M) {
      var V = g.type;
      return V === ot ? A(
        m,
        r,
        g.props.children,
        M,
        g.key
      ) : r !== null && (r.elementType === V || typeof V == "object" && V !== null && V.$$typeof === pt && qe(V) === r.type) ? (r = u(r, g.props), Fa(r, g), r.return = m, r) : (r = Fu(
        g.type,
        g.key,
        g.props,
        null,
        m.mode,
        M
      ), Fa(r, g), r.return = m, r);
    }
    function b(m, r, g, M) {
      return r === null || r.tag !== 4 || r.stateNode.containerInfo !== g.containerInfo || r.stateNode.implementation !== g.implementation ? (r = Yi(g, m.mode, M), r.return = m, r) : (r = u(r, g.children || []), r.return = m, r);
    }
    function A(m, r, g, M, V) {
      return r === null || r.tag !== 7 ? (r = Ce(
        g,
        m.mode,
        M,
        V
      ), r.return = m, r) : (r = u(r, g), r.return = m, r);
    }
    function O(m, r, g) {
      if (typeof r == "string" && r !== "" || typeof r == "number" || typeof r == "bigint")
        return r = qi(
          "" + r,
          m.mode,
          g
        ), r.return = m, r;
      if (typeof r == "object" && r !== null) {
        switch (r.$$typeof) {
          case $:
            return g = Fu(
              r.type,
              r.key,
              r.props,
              null,
              m.mode,
              g
            ), Fa(g, r), g.return = m, g;
          case et:
            return r = Yi(
              r,
              m.mode,
              g
            ), r.return = m, r;
          case pt:
            return r = qe(r), O(m, r, g);
        }
        if (gt(r) || wt(r))
          return r = Ce(
            r,
            m.mode,
            g,
            null
          ), r.return = m, r;
        if (typeof r.then == "function")
          return O(m, un(r), g);
        if (r.$$typeof === Z)
          return O(
            m,
            tn(m, r),
            g
          );
        nn(m, r);
      }
      return null;
    }
    function S(m, r, g, M) {
      var V = r !== null ? r.key : null;
      if (typeof g == "string" && g !== "" || typeof g == "number" || typeof g == "bigint")
        return V !== null ? null : f(m, r, "" + g, M);
      if (typeof g == "object" && g !== null) {
        switch (g.$$typeof) {
          case $:
            return g.key === V ? s(m, r, g, M) : null;
          case et:
            return g.key === V ? b(m, r, g, M) : null;
          case pt:
            return g = qe(g), S(m, r, g, M);
        }
        if (gt(g) || wt(g))
          return V !== null ? null : A(m, r, g, M, null);
        if (typeof g.then == "function")
          return S(
            m,
            r,
            un(g),
            M
          );
        if (g.$$typeof === Z)
          return S(
            m,
            r,
            tn(m, g),
            M
          );
        nn(m, g);
      }
      return null;
    }
    function p(m, r, g, M, V) {
      if (typeof M == "string" && M !== "" || typeof M == "number" || typeof M == "bigint")
        return m = m.get(g) || null, f(r, m, "" + M, V);
      if (typeof M == "object" && M !== null) {
        switch (M.$$typeof) {
          case $:
            return m = m.get(
              M.key === null ? g : M.key
            ) || null, s(r, m, M, V);
          case et:
            return m = m.get(
              M.key === null ? g : M.key
            ) || null, b(r, m, M, V);
          case pt:
            return M = qe(M), p(
              m,
              r,
              g,
              M,
              V
            );
        }
        if (gt(M) || wt(M))
          return m = m.get(g) || null, A(r, m, M, V, null);
        if (typeof M.then == "function")
          return p(
            m,
            r,
            g,
            un(M),
            V
          );
        if (M.$$typeof === Z)
          return p(
            m,
            r,
            g,
            tn(r, M),
            V
          );
        nn(r, M);
      }
      return null;
    }
    function j(m, r, g, M) {
      for (var V = null, st = null, Y = r, tt = r = 0, ct = null; Y !== null && tt < g.length; tt++) {
        Y.index > tt ? (ct = Y, Y = null) : ct = Y.sibling;
        var rt = S(
          m,
          Y,
          g[tt],
          M
        );
        if (rt === null) {
          Y === null && (Y = ct);
          break;
        }
        t && Y && rt.alternate === null && l(m, Y), r = n(rt, r, tt), st === null ? V = rt : st.sibling = rt, st = rt, Y = ct;
      }
      if (tt === g.length)
        return e(m, Y), ft && Xl(m, tt), V;
      if (Y === null) {
        for (; tt < g.length; tt++)
          Y = O(m, g[tt], M), Y !== null && (r = n(
            Y,
            r,
            tt
          ), st === null ? V = Y : st.sibling = Y, st = Y);
        return ft && Xl(m, tt), V;
      }
      for (Y = a(Y); tt < g.length; tt++)
        ct = p(
          Y,
          m,
          tt,
          g[tt],
          M
        ), ct !== null && (t && ct.alternate !== null && Y.delete(
          ct.key === null ? tt : ct.key
        ), r = n(
          ct,
          r,
          tt
        ), st === null ? V = ct : st.sibling = ct, st = ct);
      return t && Y.forEach(function(Ae) {
        return l(m, Ae);
      }), ft && Xl(m, tt), V;
    }
    function J(m, r, g, M) {
      if (g == null) throw Error(o(151));
      for (var V = null, st = null, Y = r, tt = r = 0, ct = null, rt = g.next(); Y !== null && !rt.done; tt++, rt = g.next()) {
        Y.index > tt ? (ct = Y, Y = null) : ct = Y.sibling;
        var Ae = S(m, Y, rt.value, M);
        if (Ae === null) {
          Y === null && (Y = ct);
          break;
        }
        t && Y && Ae.alternate === null && l(m, Y), r = n(Ae, r, tt), st === null ? V = Ae : st.sibling = Ae, st = Ae, Y = ct;
      }
      if (rt.done)
        return e(m, Y), ft && Xl(m, tt), V;
      if (Y === null) {
        for (; !rt.done; tt++, rt = g.next())
          rt = O(m, rt.value, M), rt !== null && (r = n(rt, r, tt), st === null ? V = rt : st.sibling = rt, st = rt);
        return ft && Xl(m, tt), V;
      }
      for (Y = a(Y); !rt.done; tt++, rt = g.next())
        rt = p(Y, m, tt, rt.value, M), rt !== null && (t && rt.alternate !== null && Y.delete(rt.key === null ? tt : rt.key), r = n(rt, r, tt), st === null ? V = rt : st.sibling = rt, st = rt);
      return t && Y.forEach(function(Bm) {
        return l(m, Bm);
      }), ft && Xl(m, tt), V;
    }
    function Tt(m, r, g, M) {
      if (typeof g == "object" && g !== null && g.type === ot && g.key === null && (g = g.props.children), typeof g == "object" && g !== null) {
        switch (g.$$typeof) {
          case $:
            t: {
              for (var V = g.key; r !== null; ) {
                if (r.key === V) {
                  if (V = g.type, V === ot) {
                    if (r.tag === 7) {
                      e(
                        m,
                        r.sibling
                      ), M = u(
                        r,
                        g.props.children
                      ), M.return = m, m = M;
                      break t;
                    }
                  } else if (r.elementType === V || typeof V == "object" && V !== null && V.$$typeof === pt && qe(V) === r.type) {
                    e(
                      m,
                      r.sibling
                    ), M = u(r, g.props), Fa(M, g), M.return = m, m = M;
                    break t;
                  }
                  e(m, r);
                  break;
                } else l(m, r);
                r = r.sibling;
              }
              g.type === ot ? (M = Ce(
                g.props.children,
                m.mode,
                M,
                g.key
              ), M.return = m, m = M) : (M = Fu(
                g.type,
                g.key,
                g.props,
                null,
                m.mode,
                M
              ), Fa(M, g), M.return = m, m = M);
            }
            return i(m);
          case et:
            t: {
              for (V = g.key; r !== null; ) {
                if (r.key === V)
                  if (r.tag === 4 && r.stateNode.containerInfo === g.containerInfo && r.stateNode.implementation === g.implementation) {
                    e(
                      m,
                      r.sibling
                    ), M = u(r, g.children || []), M.return = m, m = M;
                    break t;
                  } else {
                    e(m, r);
                    break;
                  }
                else l(m, r);
                r = r.sibling;
              }
              M = Yi(g, m.mode, M), M.return = m, m = M;
            }
            return i(m);
          case pt:
            return g = qe(g), Tt(
              m,
              r,
              g,
              M
            );
        }
        if (gt(g))
          return j(
            m,
            r,
            g,
            M
          );
        if (wt(g)) {
          if (V = wt(g), typeof V != "function") throw Error(o(150));
          return g = V.call(g), J(
            m,
            r,
            g,
            M
          );
        }
        if (typeof g.then == "function")
          return Tt(
            m,
            r,
            un(g),
            M
          );
        if (g.$$typeof === Z)
          return Tt(
            m,
            r,
            tn(m, g),
            M
          );
        nn(m, g);
      }
      return typeof g == "string" && g !== "" || typeof g == "number" || typeof g == "bigint" ? (g = "" + g, r !== null && r.tag === 6 ? (e(m, r.sibling), M = u(r, g), M.return = m, m = M) : (e(m, r), M = qi(g, m.mode, M), M.return = m, m = M), i(m)) : e(m, r);
    }
    return function(m, r, g, M) {
      try {
        $a = 0;
        var V = Tt(
          m,
          r,
          g,
          M
        );
        return ya = null, V;
      } catch (Y) {
        if (Y === da || Y === en) throw Y;
        var st = rl(29, Y, null, m.mode);
        return st.lanes = M, st.return = m, st;
      }
    };
  }
  var Ge = $o(!0), Fo = $o(!1), ce = !1;
  function $i(t) {
    t.updateQueue = {
      baseState: t.memoizedState,
      firstBaseUpdate: null,
      lastBaseUpdate: null,
      shared: { pending: null, lanes: 0, hiddenCallbacks: null },
      callbacks: null
    };
  }
  function Fi(t, l) {
    t = t.updateQueue, l.updateQueue === t && (l.updateQueue = {
      baseState: t.baseState,
      firstBaseUpdate: t.firstBaseUpdate,
      lastBaseUpdate: t.lastBaseUpdate,
      shared: t.shared,
      callbacks: null
    });
  }
  function fe(t) {
    return { lane: t, tag: 0, payload: null, callback: null, next: null };
  }
  function oe(t, l, e) {
    var a = t.updateQueue;
    if (a === null) return null;
    if (a = a.shared, (mt & 2) !== 0) {
      var u = a.pending;
      return u === null ? l.next = l : (l.next = u.next, u.next = l), a.pending = l, l = $u(t), xo(t, null, e), l;
    }
    return Wu(t, a, l, e), $u(t);
  }
  function Ia(t, l, e) {
    if (l = l.updateQueue, l !== null && (l = l.shared, (e & 4194048) !== 0)) {
      var a = l.lanes;
      a &= t.pendingLanes, e |= a, l.lanes = e, Qf(t, e);
    }
  }
  function Ii(t, l) {
    var e = t.updateQueue, a = t.alternate;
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
        n === null ? u = n = l : n = n.next = l;
      } else u = n = l;
      e = {
        baseState: a.baseState,
        firstBaseUpdate: u,
        lastBaseUpdate: n,
        shared: a.shared,
        callbacks: a.callbacks
      }, t.updateQueue = e;
      return;
    }
    t = e.lastBaseUpdate, t === null ? e.firstBaseUpdate = l : t.next = l, e.lastBaseUpdate = l;
  }
  var Pi = !1;
  function Pa() {
    if (Pi) {
      var t = ra;
      if (t !== null) throw t;
    }
  }
  function tu(t, l, e, a) {
    Pi = !1;
    var u = t.updateQueue;
    ce = !1;
    var n = u.firstBaseUpdate, i = u.lastBaseUpdate, f = u.shared.pending;
    if (f !== null) {
      u.shared.pending = null;
      var s = f, b = s.next;
      s.next = null, i === null ? n = b : i.next = b, i = s;
      var A = t.alternate;
      A !== null && (A = A.updateQueue, f = A.lastBaseUpdate, f !== i && (f === null ? A.firstBaseUpdate = b : f.next = b, A.lastBaseUpdate = s));
    }
    if (n !== null) {
      var O = u.baseState;
      i = 0, A = b = s = null, f = n;
      do {
        var S = f.lane & -536870913, p = S !== f.lane;
        if (p ? (it & S) === S : (a & S) === S) {
          S !== 0 && S === sa && (Pi = !0), A !== null && (A = A.next = {
            lane: 0,
            tag: f.tag,
            payload: f.payload,
            callback: null,
            next: null
          });
          t: {
            var j = t, J = f;
            S = l;
            var Tt = e;
            switch (J.tag) {
              case 1:
                if (j = J.payload, typeof j == "function") {
                  O = j.call(Tt, O, S);
                  break t;
                }
                O = j;
                break t;
              case 3:
                j.flags = j.flags & -65537 | 128;
              case 0:
                if (j = J.payload, S = typeof j == "function" ? j.call(Tt, O, S) : j, S == null) break t;
                O = N({}, O, S);
                break t;
              case 2:
                ce = !0;
            }
          }
          S = f.callback, S !== null && (t.flags |= 64, p && (t.flags |= 8192), p = u.callbacks, p === null ? u.callbacks = [S] : p.push(S));
        } else
          p = {
            lane: S,
            tag: f.tag,
            payload: f.payload,
            callback: f.callback,
            next: null
          }, A === null ? (b = A = p, s = O) : A = A.next = p, i |= S;
        if (f = f.next, f === null) {
          if (f = u.shared.pending, f === null)
            break;
          p = f, f = p.next, p.next = null, u.lastBaseUpdate = p, u.shared.pending = null;
        }
      } while (!0);
      A === null && (s = O), u.baseState = s, u.firstBaseUpdate = b, u.lastBaseUpdate = A, n === null && (u.shared.lanes = 0), me |= i, t.lanes = i, t.memoizedState = O;
    }
  }
  function Io(t, l) {
    if (typeof t != "function")
      throw Error(o(191, t));
    t.call(l);
  }
  function Po(t, l) {
    var e = t.callbacks;
    if (e !== null)
      for (t.callbacks = null, t = 0; t < e.length; t++)
        Io(e[t], l);
  }
  var ma = d(null), cn = d(0);
  function ts(t, l) {
    t = Fl, B(cn, t), B(ma, l), Fl = t | l.baseLanes;
  }
  function tc() {
    B(cn, Fl), B(ma, ma.current);
  }
  function lc() {
    Fl = cn.current, D(ma), D(cn);
  }
  var dl = d(null), Al = null;
  function se(t) {
    var l = t.alternate;
    B(Nt, Nt.current & 1), B(dl, t), Al === null && (l === null || ma.current !== null || l.memoizedState !== null) && (Al = t);
  }
  function ec(t) {
    B(Nt, Nt.current), B(dl, t), Al === null && (Al = t);
  }
  function ls(t) {
    t.tag === 22 ? (B(Nt, Nt.current), B(dl, t), Al === null && (Al = t)) : re();
  }
  function re() {
    B(Nt, Nt.current), B(dl, dl.current);
  }
  function yl(t) {
    D(dl), Al === t && (Al = null), D(Nt);
  }
  var Nt = d(0);
  function fn(t) {
    for (var l = t; l !== null; ) {
      if (l.tag === 13) {
        var e = l.memoizedState;
        if (e !== null && (e = e.dehydrated, e === null || of(e) || sf(e)))
          return l;
      } else if (l.tag === 19 && (l.memoizedProps.revealOrder === "forwards" || l.memoizedProps.revealOrder === "backwards" || l.memoizedProps.revealOrder === "unstable_legacy-backwards" || l.memoizedProps.revealOrder === "together")) {
        if ((l.flags & 128) !== 0) return l;
      } else if (l.child !== null) {
        l.child.return = l, l = l.child;
        continue;
      }
      if (l === t) break;
      for (; l.sibling === null; ) {
        if (l.return === null || l.return === t) return null;
        l = l.return;
      }
      l.sibling.return = l.return, l = l.sibling;
    }
    return null;
  }
  var Ll = 0, P = null, _t = null, xt = null, on = !1, ha = !1, Xe = !1, sn = 0, lu = 0, va = null, E0 = 0;
  function Dt() {
    throw Error(o(321));
  }
  function ac(t, l) {
    if (l === null) return !1;
    for (var e = 0; e < l.length && e < t.length; e++)
      if (!sl(t[e], l[e])) return !1;
    return !0;
  }
  function uc(t, l, e, a, u, n) {
    return Ll = n, P = l, l.memoizedState = null, l.updateQueue = null, l.lanes = 0, E.H = t === null || t.memoizedState === null ? Ys : Sc, Xe = !1, n = e(a, u), Xe = !1, ha && (n = as(
      l,
      e,
      a,
      u
    )), es(t), n;
  }
  function es(t) {
    E.H = uu;
    var l = _t !== null && _t.next !== null;
    if (Ll = 0, xt = _t = P = null, on = !1, lu = 0, va = null, l) throw Error(o(300));
    t === null || Bt || (t = t.dependencies, t !== null && Pu(t) && (Bt = !0));
  }
  function as(t, l, e, a) {
    P = t;
    var u = 0;
    do {
      if (ha && (va = null), lu = 0, ha = !1, 25 <= u) throw Error(o(301));
      if (u += 1, xt = _t = null, t.updateQueue != null) {
        var n = t.updateQueue;
        n.lastEffect = null, n.events = null, n.stores = null, n.memoCache != null && (n.memoCache.index = 0);
      }
      E.H = Gs, n = l(e, a);
    } while (ha);
    return n;
  }
  function M0() {
    var t = E.H, l = t.useState()[0];
    return l = typeof l.then == "function" ? eu(l) : l, t = t.useState()[0], (_t !== null ? _t.memoizedState : null) !== t && (P.flags |= 1024), l;
  }
  function nc() {
    var t = sn !== 0;
    return sn = 0, t;
  }
  function ic(t, l, e) {
    l.updateQueue = t.updateQueue, l.flags &= -2053, t.lanes &= ~e;
  }
  function cc(t) {
    if (on) {
      for (t = t.memoizedState; t !== null; ) {
        var l = t.queue;
        l !== null && (l.pending = null), t = t.next;
      }
      on = !1;
    }
    Ll = 0, xt = _t = P = null, ha = !1, lu = sn = 0, va = null;
  }
  function Ft() {
    var t = {
      memoizedState: null,
      baseState: null,
      baseQueue: null,
      queue: null,
      next: null
    };
    return xt === null ? P.memoizedState = xt = t : xt = xt.next = t, xt;
  }
  function Ct() {
    if (_t === null) {
      var t = P.alternate;
      t = t !== null ? t.memoizedState : null;
    } else t = _t.next;
    var l = xt === null ? P.memoizedState : xt.next;
    if (l !== null)
      xt = l, _t = t;
    else {
      if (t === null)
        throw P.alternate === null ? Error(o(467)) : Error(o(310));
      _t = t, t = {
        memoizedState: _t.memoizedState,
        baseState: _t.baseState,
        baseQueue: _t.baseQueue,
        queue: _t.queue,
        next: null
      }, xt === null ? P.memoizedState = xt = t : xt = xt.next = t;
    }
    return xt;
  }
  function rn() {
    return { lastEffect: null, events: null, stores: null, memoCache: null };
  }
  function eu(t) {
    var l = lu;
    return lu += 1, va === null && (va = []), t = wo(va, t, l), l = P, (xt === null ? l.memoizedState : xt.next) === null && (l = l.alternate, E.H = l === null || l.memoizedState === null ? Ys : Sc), t;
  }
  function dn(t) {
    if (t !== null && typeof t == "object") {
      if (typeof t.then == "function") return eu(t);
      if (t.$$typeof === Z) return Vt(t);
    }
    throw Error(o(438, String(t)));
  }
  function fc(t) {
    var l = null, e = P.updateQueue;
    if (e !== null && (l = e.memoCache), l == null) {
      var a = P.alternate;
      a !== null && (a = a.updateQueue, a !== null && (a = a.memoCache, a != null && (l = {
        data: a.data.map(function(u) {
          return u.slice();
        }),
        index: 0
      })));
    }
    if (l == null && (l = { data: [], index: 0 }), e === null && (e = rn(), P.updateQueue = e), e.memoCache = l, e = l.data[l.index], e === void 0)
      for (e = l.data[l.index] = Array(t), a = 0; a < t; a++)
        e[a] = Gt;
    return l.index++, e;
  }
  function Vl(t, l) {
    return typeof l == "function" ? l(t) : l;
  }
  function yn(t) {
    var l = Ct();
    return oc(l, _t, t);
  }
  function oc(t, l, e) {
    var a = t.queue;
    if (a === null) throw Error(o(311));
    a.lastRenderedReducer = e;
    var u = t.baseQueue, n = a.pending;
    if (n !== null) {
      if (u !== null) {
        var i = u.next;
        u.next = n.next, n.next = i;
      }
      l.baseQueue = u = n, a.pending = null;
    }
    if (n = t.baseState, u === null) t.memoizedState = n;
    else {
      l = u.next;
      var f = i = null, s = null, b = l, A = !1;
      do {
        var O = b.lane & -536870913;
        if (O !== b.lane ? (it & O) === O : (Ll & O) === O) {
          var S = b.revertLane;
          if (S === 0)
            s !== null && (s = s.next = {
              lane: 0,
              revertLane: 0,
              gesture: null,
              action: b.action,
              hasEagerState: b.hasEagerState,
              eagerState: b.eagerState,
              next: null
            }), O === sa && (A = !0);
          else if ((Ll & S) === S) {
            b = b.next, S === sa && (A = !0);
            continue;
          } else
            O = {
              lane: 0,
              revertLane: b.revertLane,
              gesture: null,
              action: b.action,
              hasEagerState: b.hasEagerState,
              eagerState: b.eagerState,
              next: null
            }, s === null ? (f = s = O, i = n) : s = s.next = O, P.lanes |= S, me |= S;
          O = b.action, Xe && e(n, O), n = b.hasEagerState ? b.eagerState : e(n, O);
        } else
          S = {
            lane: O,
            revertLane: b.revertLane,
            gesture: b.gesture,
            action: b.action,
            hasEagerState: b.hasEagerState,
            eagerState: b.eagerState,
            next: null
          }, s === null ? (f = s = S, i = n) : s = s.next = S, P.lanes |= O, me |= O;
        b = b.next;
      } while (b !== null && b !== l);
      if (s === null ? i = n : s.next = f, !sl(n, t.memoizedState) && (Bt = !0, A && (e = ra, e !== null)))
        throw e;
      t.memoizedState = n, t.baseState = i, t.baseQueue = s, a.lastRenderedState = n;
    }
    return u === null && (a.lanes = 0), [t.memoizedState, a.dispatch];
  }
  function sc(t) {
    var l = Ct(), e = l.queue;
    if (e === null) throw Error(o(311));
    e.lastRenderedReducer = t;
    var a = e.dispatch, u = e.pending, n = l.memoizedState;
    if (u !== null) {
      e.pending = null;
      var i = u = u.next;
      do
        n = t(n, i.action), i = i.next;
      while (i !== u);
      sl(n, l.memoizedState) || (Bt = !0), l.memoizedState = n, l.baseQueue === null && (l.baseState = n), e.lastRenderedState = n;
    }
    return [n, a];
  }
  function us(t, l, e) {
    var a = P, u = Ct(), n = ft;
    if (n) {
      if (e === void 0) throw Error(o(407));
      e = e();
    } else e = l();
    var i = !sl(
      (_t || u).memoizedState,
      e
    );
    if (i && (u.memoizedState = e, Bt = !0), u = u.queue, yc(cs.bind(null, a, u, t), [
      t
    ]), u.getSnapshot !== l || i || xt !== null && xt.memoizedState.tag & 1) {
      if (a.flags |= 2048, ga(
        9,
        { destroy: void 0 },
        is.bind(
          null,
          a,
          u,
          e,
          l
        ),
        null
      ), At === null) throw Error(o(349));
      n || (Ll & 127) !== 0 || ns(a, l, e);
    }
    return e;
  }
  function ns(t, l, e) {
    t.flags |= 16384, t = { getSnapshot: l, value: e }, l = P.updateQueue, l === null ? (l = rn(), P.updateQueue = l, l.stores = [t]) : (e = l.stores, e === null ? l.stores = [t] : e.push(t));
  }
  function is(t, l, e, a) {
    l.value = e, l.getSnapshot = a, fs(l) && os(t);
  }
  function cs(t, l, e) {
    return e(function() {
      fs(l) && os(t);
    });
  }
  function fs(t) {
    var l = t.getSnapshot;
    t = t.value;
    try {
      var e = l();
      return !sl(t, e);
    } catch {
      return !0;
    }
  }
  function os(t) {
    var l = Ne(t, 2);
    l !== null && il(l, t, 2);
  }
  function rc(t) {
    var l = Ft();
    if (typeof t == "function") {
      var e = t;
      if (t = e(), Xe) {
        te(!0);
        try {
          e();
        } finally {
          te(!1);
        }
      }
    }
    return l.memoizedState = l.baseState = t, l.queue = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: Vl,
      lastRenderedState: t
    }, l;
  }
  function ss(t, l, e, a) {
    return t.baseState = e, oc(
      t,
      _t,
      typeof a == "function" ? a : Vl
    );
  }
  function O0(t, l, e, a, u) {
    if (vn(t)) throw Error(o(485));
    if (t = l.action, t !== null) {
      var n = {
        payload: u,
        action: t,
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
      E.T !== null ? e(!0) : n.isTransition = !1, a(n), e = l.pending, e === null ? (n.next = l.pending = n, rs(l, n)) : (n.next = e.next, l.pending = e.next = n);
    }
  }
  function rs(t, l) {
    var e = l.action, a = l.payload, u = t.state;
    if (l.isTransition) {
      var n = E.T, i = {};
      E.T = i;
      try {
        var f = e(u, a), s = E.S;
        s !== null && s(i, f), ds(t, l, f);
      } catch (b) {
        dc(t, l, b);
      } finally {
        n !== null && i.types !== null && (n.types = i.types), E.T = n;
      }
    } else
      try {
        n = e(u, a), ds(t, l, n);
      } catch (b) {
        dc(t, l, b);
      }
  }
  function ds(t, l, e) {
    e !== null && typeof e == "object" && typeof e.then == "function" ? e.then(
      function(a) {
        ys(t, l, a);
      },
      function(a) {
        return dc(t, l, a);
      }
    ) : ys(t, l, e);
  }
  function ys(t, l, e) {
    l.status = "fulfilled", l.value = e, ms(l), t.state = e, l = t.pending, l !== null && (e = l.next, e === l ? t.pending = null : (e = e.next, l.next = e, rs(t, e)));
  }
  function dc(t, l, e) {
    var a = t.pending;
    if (t.pending = null, a !== null) {
      a = a.next;
      do
        l.status = "rejected", l.reason = e, ms(l), l = l.next;
      while (l !== a);
    }
    t.action = null;
  }
  function ms(t) {
    t = t.listeners;
    for (var l = 0; l < t.length; l++) (0, t[l])();
  }
  function hs(t, l) {
    return l;
  }
  function vs(t, l) {
    if (ft) {
      var e = At.formState;
      if (e !== null) {
        t: {
          var a = P;
          if (ft) {
            if (Et) {
              l: {
                for (var u = Et, n = Tl; u.nodeType !== 8; ) {
                  if (!n) {
                    u = null;
                    break l;
                  }
                  if (u = El(
                    u.nextSibling
                  ), u === null) {
                    u = null;
                    break l;
                  }
                }
                n = u.data, u = n === "F!" || n === "F" ? u : null;
              }
              if (u) {
                Et = El(
                  u.nextSibling
                ), a = u.data === "F!";
                break t;
              }
            }
            ne(a);
          }
          a = !1;
        }
        a && (l = e[0]);
      }
    }
    return e = Ft(), e.memoizedState = e.baseState = l, a = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: hs,
      lastRenderedState: l
    }, e.queue = a, e = Bs.bind(
      null,
      P,
      a
    ), a.dispatch = e, a = rc(!1), n = bc.bind(
      null,
      P,
      !1,
      a.queue
    ), a = Ft(), u = {
      state: l,
      dispatch: null,
      action: t,
      pending: null
    }, a.queue = u, e = O0.bind(
      null,
      P,
      u,
      n,
      e
    ), u.dispatch = e, a.memoizedState = t, [l, e, !1];
  }
  function gs(t) {
    var l = Ct();
    return bs(l, _t, t);
  }
  function bs(t, l, e) {
    if (l = oc(
      t,
      l,
      hs
    )[0], t = yn(Vl)[0], typeof l == "object" && l !== null && typeof l.then == "function")
      try {
        var a = eu(l);
      } catch (i) {
        throw i === da ? en : i;
      }
    else a = l;
    l = Ct();
    var u = l.queue, n = u.dispatch;
    return e !== l.memoizedState && (P.flags |= 2048, ga(
      9,
      { destroy: void 0 },
      D0.bind(null, u, e),
      null
    )), [a, n, t];
  }
  function D0(t, l) {
    t.action = l;
  }
  function Ss(t) {
    var l = Ct(), e = _t;
    if (e !== null)
      return bs(l, e, t);
    Ct(), l = l.memoizedState, e = Ct();
    var a = e.queue.dispatch;
    return e.memoizedState = t, [l, a, !1];
  }
  function ga(t, l, e, a) {
    return t = { tag: t, create: e, deps: a, inst: l, next: null }, l = P.updateQueue, l === null && (l = rn(), P.updateQueue = l), e = l.lastEffect, e === null ? l.lastEffect = t.next = t : (a = e.next, e.next = t, t.next = a, l.lastEffect = t), t;
  }
  function ps() {
    return Ct().memoizedState;
  }
  function mn(t, l, e, a) {
    var u = Ft();
    P.flags |= t, u.memoizedState = ga(
      1 | l,
      { destroy: void 0 },
      e,
      a === void 0 ? null : a
    );
  }
  function hn(t, l, e, a) {
    var u = Ct();
    a = a === void 0 ? null : a;
    var n = u.memoizedState.inst;
    _t !== null && a !== null && ac(a, _t.memoizedState.deps) ? u.memoizedState = ga(l, n, e, a) : (P.flags |= t, u.memoizedState = ga(
      1 | l,
      n,
      e,
      a
    ));
  }
  function _s(t, l) {
    mn(8390656, 8, t, l);
  }
  function yc(t, l) {
    hn(2048, 8, t, l);
  }
  function U0(t) {
    P.flags |= 4;
    var l = P.updateQueue;
    if (l === null)
      l = rn(), P.updateQueue = l, l.events = [t];
    else {
      var e = l.events;
      e === null ? l.events = [t] : e.push(t);
    }
  }
  function zs(t) {
    var l = Ct().memoizedState;
    return U0({ ref: l, nextImpl: t }), function() {
      if ((mt & 2) !== 0) throw Error(o(440));
      return l.impl.apply(void 0, arguments);
    };
  }
  function Ts(t, l) {
    return hn(4, 2, t, l);
  }
  function As(t, l) {
    return hn(4, 4, t, l);
  }
  function Es(t, l) {
    if (typeof l == "function") {
      t = t();
      var e = l(t);
      return function() {
        typeof e == "function" ? e() : l(null);
      };
    }
    if (l != null)
      return t = t(), l.current = t, function() {
        l.current = null;
      };
  }
  function Ms(t, l, e) {
    e = e != null ? e.concat([t]) : null, hn(4, 4, Es.bind(null, l, t), e);
  }
  function mc() {
  }
  function Os(t, l) {
    var e = Ct();
    l = l === void 0 ? null : l;
    var a = e.memoizedState;
    return l !== null && ac(l, a[1]) ? a[0] : (e.memoizedState = [t, l], t);
  }
  function Ds(t, l) {
    var e = Ct();
    l = l === void 0 ? null : l;
    var a = e.memoizedState;
    if (l !== null && ac(l, a[1]))
      return a[0];
    if (a = t(), Xe) {
      te(!0);
      try {
        t();
      } finally {
        te(!1);
      }
    }
    return e.memoizedState = [a, l], a;
  }
  function hc(t, l, e) {
    return e === void 0 || (Ll & 1073741824) !== 0 && (it & 261930) === 0 ? t.memoizedState = l : (t.memoizedState = e, t = Ur(), P.lanes |= t, me |= t, e);
  }
  function Us(t, l, e, a) {
    return sl(e, l) ? e : ma.current !== null ? (t = hc(t, e, a), sl(t, l) || (Bt = !0), t) : (Ll & 42) === 0 || (Ll & 1073741824) !== 0 && (it & 261930) === 0 ? (Bt = !0, t.memoizedState = e) : (t = Ur(), P.lanes |= t, me |= t, l);
  }
  function Rs(t, l, e, a, u) {
    var n = x.p;
    x.p = n !== 0 && 8 > n ? n : 8;
    var i = E.T, f = {};
    E.T = f, bc(t, !1, l, e);
    try {
      var s = u(), b = E.S;
      if (b !== null && b(f, s), s !== null && typeof s == "object" && typeof s.then == "function") {
        var A = A0(
          s,
          a
        );
        au(
          t,
          l,
          A,
          vl(t)
        );
      } else
        au(
          t,
          l,
          a,
          vl(t)
        );
    } catch (O) {
      au(
        t,
        l,
        { then: function() {
        }, status: "rejected", reason: O },
        vl()
      );
    } finally {
      x.p = n, i !== null && f.types !== null && (i.types = f.types), E.T = i;
    }
  }
  function R0() {
  }
  function vc(t, l, e, a) {
    if (t.tag !== 5) throw Error(o(476));
    var u = Ns(t).queue;
    Rs(
      t,
      u,
      l,
      T,
      e === null ? R0 : function() {
        return Cs(t), e(a);
      }
    );
  }
  function Ns(t) {
    var l = t.memoizedState;
    if (l !== null) return l;
    l = {
      memoizedState: T,
      baseState: T,
      baseQueue: null,
      queue: {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: Vl,
        lastRenderedState: T
      },
      next: null
    };
    var e = {};
    return l.next = {
      memoizedState: e,
      baseState: e,
      baseQueue: null,
      queue: {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: Vl,
        lastRenderedState: e
      },
      next: null
    }, t.memoizedState = l, t = t.alternate, t !== null && (t.memoizedState = l), l;
  }
  function Cs(t) {
    var l = Ns(t);
    l.next === null && (l = t.alternate.memoizedState), au(
      t,
      l.next.queue,
      {},
      vl()
    );
  }
  function gc() {
    return Vt(pu);
  }
  function Hs() {
    return Ct().memoizedState;
  }
  function xs() {
    return Ct().memoizedState;
  }
  function N0(t) {
    for (var l = t.return; l !== null; ) {
      switch (l.tag) {
        case 24:
        case 3:
          var e = vl();
          t = fe(e);
          var a = oe(l, t, e);
          a !== null && (il(a, l, e), Ia(a, l, e)), l = { cache: Ji() }, t.payload = l;
          return;
      }
      l = l.return;
    }
  }
  function C0(t, l, e) {
    var a = vl();
    e = {
      lane: a,
      revertLane: 0,
      gesture: null,
      action: e,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, vn(t) ? js(l, e) : (e = Bi(t, l, e, a), e !== null && (il(e, t, a), qs(e, l, a)));
  }
  function Bs(t, l, e) {
    var a = vl();
    au(t, l, e, a);
  }
  function au(t, l, e, a) {
    var u = {
      lane: a,
      revertLane: 0,
      gesture: null,
      action: e,
      hasEagerState: !1,
      eagerState: null,
      next: null
    };
    if (vn(t)) js(l, u);
    else {
      var n = t.alternate;
      if (t.lanes === 0 && (n === null || n.lanes === 0) && (n = l.lastRenderedReducer, n !== null))
        try {
          var i = l.lastRenderedState, f = n(i, e);
          if (u.hasEagerState = !0, u.eagerState = f, sl(f, i))
            return Wu(t, l, u, 0), At === null && ku(), !1;
        } catch {
        }
      if (e = Bi(t, l, u, a), e !== null)
        return il(e, t, a), qs(e, l, a), !0;
    }
    return !1;
  }
  function bc(t, l, e, a) {
    if (a = {
      lane: 2,
      revertLane: $c(),
      gesture: null,
      action: a,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, vn(t)) {
      if (l) throw Error(o(479));
    } else
      l = Bi(
        t,
        e,
        a,
        2
      ), l !== null && il(l, t, 2);
  }
  function vn(t) {
    var l = t.alternate;
    return t === P || l !== null && l === P;
  }
  function js(t, l) {
    ha = on = !0;
    var e = t.pending;
    e === null ? l.next = l : (l.next = e.next, e.next = l), t.pending = l;
  }
  function qs(t, l, e) {
    if ((e & 4194048) !== 0) {
      var a = l.lanes;
      a &= t.pendingLanes, e |= a, l.lanes = e, Qf(t, e);
    }
  }
  var uu = {
    readContext: Vt,
    use: dn,
    useCallback: Dt,
    useContext: Dt,
    useEffect: Dt,
    useImperativeHandle: Dt,
    useLayoutEffect: Dt,
    useInsertionEffect: Dt,
    useMemo: Dt,
    useReducer: Dt,
    useRef: Dt,
    useState: Dt,
    useDebugValue: Dt,
    useDeferredValue: Dt,
    useTransition: Dt,
    useSyncExternalStore: Dt,
    useId: Dt,
    useHostTransitionStatus: Dt,
    useFormState: Dt,
    useActionState: Dt,
    useOptimistic: Dt,
    useMemoCache: Dt,
    useCacheRefresh: Dt
  };
  uu.useEffectEvent = Dt;
  var Ys = {
    readContext: Vt,
    use: dn,
    useCallback: function(t, l) {
      return Ft().memoizedState = [
        t,
        l === void 0 ? null : l
      ], t;
    },
    useContext: Vt,
    useEffect: _s,
    useImperativeHandle: function(t, l, e) {
      e = e != null ? e.concat([t]) : null, mn(
        4194308,
        4,
        Es.bind(null, l, t),
        e
      );
    },
    useLayoutEffect: function(t, l) {
      return mn(4194308, 4, t, l);
    },
    useInsertionEffect: function(t, l) {
      mn(4, 2, t, l);
    },
    useMemo: function(t, l) {
      var e = Ft();
      l = l === void 0 ? null : l;
      var a = t();
      if (Xe) {
        te(!0);
        try {
          t();
        } finally {
          te(!1);
        }
      }
      return e.memoizedState = [a, l], a;
    },
    useReducer: function(t, l, e) {
      var a = Ft();
      if (e !== void 0) {
        var u = e(l);
        if (Xe) {
          te(!0);
          try {
            e(l);
          } finally {
            te(!1);
          }
        }
      } else u = l;
      return a.memoizedState = a.baseState = u, t = {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: t,
        lastRenderedState: u
      }, a.queue = t, t = t.dispatch = C0.bind(
        null,
        P,
        t
      ), [a.memoizedState, t];
    },
    useRef: function(t) {
      var l = Ft();
      return t = { current: t }, l.memoizedState = t;
    },
    useState: function(t) {
      t = rc(t);
      var l = t.queue, e = Bs.bind(null, P, l);
      return l.dispatch = e, [t.memoizedState, e];
    },
    useDebugValue: mc,
    useDeferredValue: function(t, l) {
      var e = Ft();
      return hc(e, t, l);
    },
    useTransition: function() {
      var t = rc(!1);
      return t = Rs.bind(
        null,
        P,
        t.queue,
        !0,
        !1
      ), Ft().memoizedState = t, [!1, t];
    },
    useSyncExternalStore: function(t, l, e) {
      var a = P, u = Ft();
      if (ft) {
        if (e === void 0)
          throw Error(o(407));
        e = e();
      } else {
        if (e = l(), At === null)
          throw Error(o(349));
        (it & 127) !== 0 || ns(a, l, e);
      }
      u.memoizedState = e;
      var n = { value: e, getSnapshot: l };
      return u.queue = n, _s(cs.bind(null, a, n, t), [
        t
      ]), a.flags |= 2048, ga(
        9,
        { destroy: void 0 },
        is.bind(
          null,
          a,
          n,
          e,
          l
        ),
        null
      ), e;
    },
    useId: function() {
      var t = Ft(), l = At.identifierPrefix;
      if (ft) {
        var e = Cl, a = Nl;
        e = (a & ~(1 << 32 - ol(a) - 1)).toString(32) + e, l = "_" + l + "R_" + e, e = sn++, 0 < e && (l += "H" + e.toString(32)), l += "_";
      } else
        e = E0++, l = "_" + l + "r_" + e.toString(32) + "_";
      return t.memoizedState = l;
    },
    useHostTransitionStatus: gc,
    useFormState: vs,
    useActionState: vs,
    useOptimistic: function(t) {
      var l = Ft();
      l.memoizedState = l.baseState = t;
      var e = {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: null,
        lastRenderedState: null
      };
      return l.queue = e, l = bc.bind(
        null,
        P,
        !0,
        e
      ), e.dispatch = l, [t, l];
    },
    useMemoCache: fc,
    useCacheRefresh: function() {
      return Ft().memoizedState = N0.bind(
        null,
        P
      );
    },
    useEffectEvent: function(t) {
      var l = Ft(), e = { impl: t };
      return l.memoizedState = e, function() {
        if ((mt & 2) !== 0)
          throw Error(o(440));
        return e.impl.apply(void 0, arguments);
      };
    }
  }, Sc = {
    readContext: Vt,
    use: dn,
    useCallback: Os,
    useContext: Vt,
    useEffect: yc,
    useImperativeHandle: Ms,
    useInsertionEffect: Ts,
    useLayoutEffect: As,
    useMemo: Ds,
    useReducer: yn,
    useRef: ps,
    useState: function() {
      return yn(Vl);
    },
    useDebugValue: mc,
    useDeferredValue: function(t, l) {
      var e = Ct();
      return Us(
        e,
        _t.memoizedState,
        t,
        l
      );
    },
    useTransition: function() {
      var t = yn(Vl)[0], l = Ct().memoizedState;
      return [
        typeof t == "boolean" ? t : eu(t),
        l
      ];
    },
    useSyncExternalStore: us,
    useId: Hs,
    useHostTransitionStatus: gc,
    useFormState: gs,
    useActionState: gs,
    useOptimistic: function(t, l) {
      var e = Ct();
      return ss(e, _t, t, l);
    },
    useMemoCache: fc,
    useCacheRefresh: xs
  };
  Sc.useEffectEvent = zs;
  var Gs = {
    readContext: Vt,
    use: dn,
    useCallback: Os,
    useContext: Vt,
    useEffect: yc,
    useImperativeHandle: Ms,
    useInsertionEffect: Ts,
    useLayoutEffect: As,
    useMemo: Ds,
    useReducer: sc,
    useRef: ps,
    useState: function() {
      return sc(Vl);
    },
    useDebugValue: mc,
    useDeferredValue: function(t, l) {
      var e = Ct();
      return _t === null ? hc(e, t, l) : Us(
        e,
        _t.memoizedState,
        t,
        l
      );
    },
    useTransition: function() {
      var t = sc(Vl)[0], l = Ct().memoizedState;
      return [
        typeof t == "boolean" ? t : eu(t),
        l
      ];
    },
    useSyncExternalStore: us,
    useId: Hs,
    useHostTransitionStatus: gc,
    useFormState: Ss,
    useActionState: Ss,
    useOptimistic: function(t, l) {
      var e = Ct();
      return _t !== null ? ss(e, _t, t, l) : (e.baseState = t, [t, e.queue.dispatch]);
    },
    useMemoCache: fc,
    useCacheRefresh: xs
  };
  Gs.useEffectEvent = zs;
  function pc(t, l, e, a) {
    l = t.memoizedState, e = e(a, l), e = e == null ? l : N({}, l, e), t.memoizedState = e, t.lanes === 0 && (t.updateQueue.baseState = e);
  }
  var _c = {
    enqueueSetState: function(t, l, e) {
      t = t._reactInternals;
      var a = vl(), u = fe(a);
      u.payload = l, e != null && (u.callback = e), l = oe(t, u, a), l !== null && (il(l, t, a), Ia(l, t, a));
    },
    enqueueReplaceState: function(t, l, e) {
      t = t._reactInternals;
      var a = vl(), u = fe(a);
      u.tag = 1, u.payload = l, e != null && (u.callback = e), l = oe(t, u, a), l !== null && (il(l, t, a), Ia(l, t, a));
    },
    enqueueForceUpdate: function(t, l) {
      t = t._reactInternals;
      var e = vl(), a = fe(e);
      a.tag = 2, l != null && (a.callback = l), l = oe(t, a, e), l !== null && (il(l, t, e), Ia(l, t, e));
    }
  };
  function Xs(t, l, e, a, u, n, i) {
    return t = t.stateNode, typeof t.shouldComponentUpdate == "function" ? t.shouldComponentUpdate(a, n, i) : l.prototype && l.prototype.isPureReactComponent ? !Va(e, a) || !Va(u, n) : !0;
  }
  function Qs(t, l, e, a) {
    t = l.state, typeof l.componentWillReceiveProps == "function" && l.componentWillReceiveProps(e, a), typeof l.UNSAFE_componentWillReceiveProps == "function" && l.UNSAFE_componentWillReceiveProps(e, a), l.state !== t && _c.enqueueReplaceState(l, l.state, null);
  }
  function Qe(t, l) {
    var e = l;
    if ("ref" in l) {
      e = {};
      for (var a in l)
        a !== "ref" && (e[a] = l[a]);
    }
    if (t = t.defaultProps) {
      e === l && (e = N({}, e));
      for (var u in t)
        e[u] === void 0 && (e[u] = t[u]);
    }
    return e;
  }
  function Zs(t) {
    wu(t);
  }
  function Ls(t) {
    console.error(t);
  }
  function Vs(t) {
    wu(t);
  }
  function gn(t, l) {
    try {
      var e = t.onUncaughtError;
      e(l.value, { componentStack: l.stack });
    } catch (a) {
      setTimeout(function() {
        throw a;
      });
    }
  }
  function Ks(t, l, e) {
    try {
      var a = t.onCaughtError;
      a(e.value, {
        componentStack: e.stack,
        errorBoundary: l.tag === 1 ? l.stateNode : null
      });
    } catch (u) {
      setTimeout(function() {
        throw u;
      });
    }
  }
  function zc(t, l, e) {
    return e = fe(e), e.tag = 3, e.payload = { element: null }, e.callback = function() {
      gn(t, l);
    }, e;
  }
  function Js(t) {
    return t = fe(t), t.tag = 3, t;
  }
  function ws(t, l, e, a) {
    var u = e.type.getDerivedStateFromError;
    if (typeof u == "function") {
      var n = a.value;
      t.payload = function() {
        return u(n);
      }, t.callback = function() {
        Ks(l, e, a);
      };
    }
    var i = e.stateNode;
    i !== null && typeof i.componentDidCatch == "function" && (t.callback = function() {
      Ks(l, e, a), typeof u != "function" && (he === null ? he = /* @__PURE__ */ new Set([this]) : he.add(this));
      var f = a.stack;
      this.componentDidCatch(a.value, {
        componentStack: f !== null ? f : ""
      });
    });
  }
  function H0(t, l, e, a, u) {
    if (e.flags |= 32768, a !== null && typeof a == "object" && typeof a.then == "function") {
      if (l = e.alternate, l !== null && oa(
        l,
        e,
        u,
        !0
      ), e = dl.current, e !== null) {
        switch (e.tag) {
          case 31:
          case 13:
            return Al === null ? Un() : e.alternate === null && Ut === 0 && (Ut = 3), e.flags &= -257, e.flags |= 65536, e.lanes = u, a === an ? e.flags |= 16384 : (l = e.updateQueue, l === null ? e.updateQueue = /* @__PURE__ */ new Set([a]) : l.add(a), wc(t, a, u)), !1;
          case 22:
            return e.flags |= 65536, a === an ? e.flags |= 16384 : (l = e.updateQueue, l === null ? (l = {
              transitions: null,
              markerInstances: null,
              retryQueue: /* @__PURE__ */ new Set([a])
            }, e.updateQueue = l) : (e = l.retryQueue, e === null ? l.retryQueue = /* @__PURE__ */ new Set([a]) : e.add(a)), wc(t, a, u)), !1;
        }
        throw Error(o(435, e.tag));
      }
      return wc(t, a, u), Un(), !1;
    }
    if (ft)
      return l = dl.current, l !== null ? ((l.flags & 65536) === 0 && (l.flags |= 256), l.flags |= 65536, l.lanes = u, a !== Qi && (t = Error(o(422), { cause: a }), wa(pl(t, e)))) : (a !== Qi && (l = Error(o(423), {
        cause: a
      }), wa(
        pl(l, e)
      )), t = t.current.alternate, t.flags |= 65536, u &= -u, t.lanes |= u, a = pl(a, e), u = zc(
        t.stateNode,
        a,
        u
      ), Ii(t, u), Ut !== 4 && (Ut = 2)), !1;
    var n = Error(o(520), { cause: a });
    if (n = pl(n, e), du === null ? du = [n] : du.push(n), Ut !== 4 && (Ut = 2), l === null) return !0;
    a = pl(a, e), e = l;
    do {
      switch (e.tag) {
        case 3:
          return e.flags |= 65536, t = u & -u, e.lanes |= t, t = zc(e.stateNode, a, t), Ii(e, t), !1;
        case 1:
          if (l = e.type, n = e.stateNode, (e.flags & 128) === 0 && (typeof l.getDerivedStateFromError == "function" || n !== null && typeof n.componentDidCatch == "function" && (he === null || !he.has(n))))
            return e.flags |= 65536, u &= -u, e.lanes |= u, u = Js(u), ws(
              u,
              t,
              e,
              a
            ), Ii(e, u), !1;
      }
      e = e.return;
    } while (e !== null);
    return !1;
  }
  var Tc = Error(o(461)), Bt = !1;
  function Kt(t, l, e, a) {
    l.child = t === null ? Fo(l, null, e, a) : Ge(
      l,
      t.child,
      e,
      a
    );
  }
  function ks(t, l, e, a, u) {
    e = e.render;
    var n = l.ref;
    if ("ref" in a) {
      var i = {};
      for (var f in a)
        f !== "ref" && (i[f] = a[f]);
    } else i = a;
    return Be(l), a = uc(
      t,
      l,
      e,
      i,
      n,
      u
    ), f = nc(), t !== null && !Bt ? (ic(t, l, u), Kl(t, l, u)) : (ft && f && Gi(l), l.flags |= 1, Kt(t, l, a, u), l.child);
  }
  function Ws(t, l, e, a, u) {
    if (t === null) {
      var n = e.type;
      return typeof n == "function" && !ji(n) && n.defaultProps === void 0 && e.compare === null ? (l.tag = 15, l.type = n, $s(
        t,
        l,
        n,
        a,
        u
      )) : (t = Fu(
        e.type,
        null,
        a,
        l,
        l.mode,
        u
      ), t.ref = l.ref, t.return = l, l.child = t);
    }
    if (n = t.child, !Nc(t, u)) {
      var i = n.memoizedProps;
      if (e = e.compare, e = e !== null ? e : Va, e(i, a) && t.ref === l.ref)
        return Kl(t, l, u);
    }
    return l.flags |= 1, t = Gl(n, a), t.ref = l.ref, t.return = l, l.child = t;
  }
  function $s(t, l, e, a, u) {
    if (t !== null) {
      var n = t.memoizedProps;
      if (Va(n, a) && t.ref === l.ref)
        if (Bt = !1, l.pendingProps = a = n, Nc(t, u))
          (t.flags & 131072) !== 0 && (Bt = !0);
        else
          return l.lanes = t.lanes, Kl(t, l, u);
    }
    return Ac(
      t,
      l,
      e,
      a,
      u
    );
  }
  function Fs(t, l, e, a) {
    var u = a.children, n = t !== null ? t.memoizedState : null;
    if (t === null && l.stateNode === null && (l.stateNode = {
      _visibility: 1,
      _pendingMarkers: null,
      _retryCache: null,
      _transitions: null
    }), a.mode === "hidden") {
      if ((l.flags & 128) !== 0) {
        if (n = n !== null ? n.baseLanes | e : e, t !== null) {
          for (a = l.child = t.child, u = 0; a !== null; )
            u = u | a.lanes | a.childLanes, a = a.sibling;
          a = u & ~n;
        } else a = 0, l.child = null;
        return Is(
          t,
          l,
          n,
          e,
          a
        );
      }
      if ((e & 536870912) !== 0)
        l.memoizedState = { baseLanes: 0, cachePool: null }, t !== null && ln(
          l,
          n !== null ? n.cachePool : null
        ), n !== null ? ts(l, n) : tc(), ls(l);
      else
        return a = l.lanes = 536870912, Is(
          t,
          l,
          n !== null ? n.baseLanes | e : e,
          e,
          a
        );
    } else
      n !== null ? (ln(l, n.cachePool), ts(l, n), re(), l.memoizedState = null) : (t !== null && ln(l, null), tc(), re());
    return Kt(t, l, u, e), l.child;
  }
  function nu(t, l) {
    return t !== null && t.tag === 22 || l.stateNode !== null || (l.stateNode = {
      _visibility: 1,
      _pendingMarkers: null,
      _retryCache: null,
      _transitions: null
    }), l.sibling;
  }
  function Is(t, l, e, a, u) {
    var n = ki();
    return n = n === null ? null : { parent: Ht._currentValue, pool: n }, l.memoizedState = {
      baseLanes: e,
      cachePool: n
    }, t !== null && ln(l, null), tc(), ls(l), t !== null && oa(t, l, a, !0), l.childLanes = u, null;
  }
  function bn(t, l) {
    return l = pn(
      { mode: l.mode, children: l.children },
      t.mode
    ), l.ref = t.ref, t.child = l, l.return = t, l;
  }
  function Ps(t, l, e) {
    return Ge(l, t.child, null, e), t = bn(l, l.pendingProps), t.flags |= 2, yl(l), l.memoizedState = null, t;
  }
  function x0(t, l, e) {
    var a = l.pendingProps, u = (l.flags & 128) !== 0;
    if (l.flags &= -129, t === null) {
      if (ft) {
        if (a.mode === "hidden")
          return t = bn(l, a), l.lanes = 536870912, nu(null, t);
        if (ec(l), (t = Et) ? (t = rd(
          t,
          Tl
        ), t = t !== null && t.data === "&" ? t : null, t !== null && (l.memoizedState = {
          dehydrated: t,
          treeContext: ae !== null ? { id: Nl, overflow: Cl } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = jo(t), e.return = l, l.child = e, Lt = l, Et = null)) : t = null, t === null) throw ne(l);
        return l.lanes = 536870912, null;
      }
      return bn(l, a);
    }
    var n = t.memoizedState;
    if (n !== null) {
      var i = n.dehydrated;
      if (ec(l), u)
        if (l.flags & 256)
          l.flags &= -257, l = Ps(
            t,
            l,
            e
          );
        else if (l.memoizedState !== null)
          l.child = t.child, l.flags |= 128, l = null;
        else throw Error(o(558));
      else if (Bt || oa(t, l, e, !1), u = (e & t.childLanes) !== 0, Bt || u) {
        if (a = At, a !== null && (i = Zf(a, e), i !== 0 && i !== n.retryLane))
          throw n.retryLane = i, Ne(t, i), il(a, t, i), Tc;
        Un(), l = Ps(
          t,
          l,
          e
        );
      } else
        t = n.treeContext, Et = El(i.nextSibling), Lt = l, ft = !0, ue = null, Tl = !1, t !== null && Go(l, t), l = bn(l, a), l.flags |= 4096;
      return l;
    }
    return t = Gl(t.child, {
      mode: a.mode,
      children: a.children
    }), t.ref = l.ref, l.child = t, t.return = l, t;
  }
  function Sn(t, l) {
    var e = l.ref;
    if (e === null)
      t !== null && t.ref !== null && (l.flags |= 4194816);
    else {
      if (typeof e != "function" && typeof e != "object")
        throw Error(o(284));
      (t === null || t.ref !== e) && (l.flags |= 4194816);
    }
  }
  function Ac(t, l, e, a, u) {
    return Be(l), e = uc(
      t,
      l,
      e,
      a,
      void 0,
      u
    ), a = nc(), t !== null && !Bt ? (ic(t, l, u), Kl(t, l, u)) : (ft && a && Gi(l), l.flags |= 1, Kt(t, l, e, u), l.child);
  }
  function tr(t, l, e, a, u, n) {
    return Be(l), l.updateQueue = null, e = as(
      l,
      a,
      e,
      u
    ), es(t), a = nc(), t !== null && !Bt ? (ic(t, l, n), Kl(t, l, n)) : (ft && a && Gi(l), l.flags |= 1, Kt(t, l, e, n), l.child);
  }
  function lr(t, l, e, a, u) {
    if (Be(l), l.stateNode === null) {
      var n = na, i = e.contextType;
      typeof i == "object" && i !== null && (n = Vt(i)), n = new e(a, n), l.memoizedState = n.state !== null && n.state !== void 0 ? n.state : null, n.updater = _c, l.stateNode = n, n._reactInternals = l, n = l.stateNode, n.props = a, n.state = l.memoizedState, n.refs = {}, $i(l), i = e.contextType, n.context = typeof i == "object" && i !== null ? Vt(i) : na, n.state = l.memoizedState, i = e.getDerivedStateFromProps, typeof i == "function" && (pc(
        l,
        e,
        i,
        a
      ), n.state = l.memoizedState), typeof e.getDerivedStateFromProps == "function" || typeof n.getSnapshotBeforeUpdate == "function" || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (i = n.state, typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount(), i !== n.state && _c.enqueueReplaceState(n, n.state, null), tu(l, a, n, u), Pa(), n.state = l.memoizedState), typeof n.componentDidMount == "function" && (l.flags |= 4194308), a = !0;
    } else if (t === null) {
      n = l.stateNode;
      var f = l.memoizedProps, s = Qe(e, f);
      n.props = s;
      var b = n.context, A = e.contextType;
      i = na, typeof A == "object" && A !== null && (i = Vt(A));
      var O = e.getDerivedStateFromProps;
      A = typeof O == "function" || typeof n.getSnapshotBeforeUpdate == "function", f = l.pendingProps !== f, A || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (f || b !== i) && Qs(
        l,
        n,
        a,
        i
      ), ce = !1;
      var S = l.memoizedState;
      n.state = S, tu(l, a, n, u), Pa(), b = l.memoizedState, f || S !== b || ce ? (typeof O == "function" && (pc(
        l,
        e,
        O,
        a
      ), b = l.memoizedState), (s = ce || Xs(
        l,
        e,
        s,
        a,
        S,
        b,
        i
      )) ? (A || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount()), typeof n.componentDidMount == "function" && (l.flags |= 4194308)) : (typeof n.componentDidMount == "function" && (l.flags |= 4194308), l.memoizedProps = a, l.memoizedState = b), n.props = a, n.state = b, n.context = i, a = s) : (typeof n.componentDidMount == "function" && (l.flags |= 4194308), a = !1);
    } else {
      n = l.stateNode, Fi(t, l), i = l.memoizedProps, A = Qe(e, i), n.props = A, O = l.pendingProps, S = n.context, b = e.contextType, s = na, typeof b == "object" && b !== null && (s = Vt(b)), f = e.getDerivedStateFromProps, (b = typeof f == "function" || typeof n.getSnapshotBeforeUpdate == "function") || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (i !== O || S !== s) && Qs(
        l,
        n,
        a,
        s
      ), ce = !1, S = l.memoizedState, n.state = S, tu(l, a, n, u), Pa();
      var p = l.memoizedState;
      i !== O || S !== p || ce || t !== null && t.dependencies !== null && Pu(t.dependencies) ? (typeof f == "function" && (pc(
        l,
        e,
        f,
        a
      ), p = l.memoizedState), (A = ce || Xs(
        l,
        e,
        A,
        a,
        S,
        p,
        s
      ) || t !== null && t.dependencies !== null && Pu(t.dependencies)) ? (b || typeof n.UNSAFE_componentWillUpdate != "function" && typeof n.componentWillUpdate != "function" || (typeof n.componentWillUpdate == "function" && n.componentWillUpdate(a, p, s), typeof n.UNSAFE_componentWillUpdate == "function" && n.UNSAFE_componentWillUpdate(
        a,
        p,
        s
      )), typeof n.componentDidUpdate == "function" && (l.flags |= 4), typeof n.getSnapshotBeforeUpdate == "function" && (l.flags |= 1024)) : (typeof n.componentDidUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 1024), l.memoizedProps = a, l.memoizedState = p), n.props = a, n.state = p, n.context = s, a = A) : (typeof n.componentDidUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 1024), a = !1);
    }
    return n = a, Sn(t, l), a = (l.flags & 128) !== 0, n || a ? (n = l.stateNode, e = a && typeof e.getDerivedStateFromError != "function" ? null : n.render(), l.flags |= 1, t !== null && a ? (l.child = Ge(
      l,
      t.child,
      null,
      u
    ), l.child = Ge(
      l,
      null,
      e,
      u
    )) : Kt(t, l, e, u), l.memoizedState = n.state, t = l.child) : t = Kl(
      t,
      l,
      u
    ), t;
  }
  function er(t, l, e, a) {
    return He(), l.flags |= 256, Kt(t, l, e, a), l.child;
  }
  var Ec = {
    dehydrated: null,
    treeContext: null,
    retryLane: 0,
    hydrationErrors: null
  };
  function Mc(t) {
    return { baseLanes: t, cachePool: Ko() };
  }
  function Oc(t, l, e) {
    return t = t !== null ? t.childLanes & ~e : 0, l && (t |= hl), t;
  }
  function ar(t, l, e) {
    var a = l.pendingProps, u = !1, n = (l.flags & 128) !== 0, i;
    if ((i = n) || (i = t !== null && t.memoizedState === null ? !1 : (Nt.current & 2) !== 0), i && (u = !0, l.flags &= -129), i = (l.flags & 32) !== 0, l.flags &= -33, t === null) {
      if (ft) {
        if (u ? se(l) : re(), (t = Et) ? (t = rd(
          t,
          Tl
        ), t = t !== null && t.data !== "&" ? t : null, t !== null && (l.memoizedState = {
          dehydrated: t,
          treeContext: ae !== null ? { id: Nl, overflow: Cl } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = jo(t), e.return = l, l.child = e, Lt = l, Et = null)) : t = null, t === null) throw ne(l);
        return sf(t) ? l.lanes = 32 : l.lanes = 536870912, null;
      }
      var f = a.children;
      return a = a.fallback, u ? (re(), u = l.mode, f = pn(
        { mode: "hidden", children: f },
        u
      ), a = Ce(
        a,
        u,
        e,
        null
      ), f.return = l, a.return = l, f.sibling = a, l.child = f, a = l.child, a.memoizedState = Mc(e), a.childLanes = Oc(
        t,
        i,
        e
      ), l.memoizedState = Ec, nu(null, a)) : (se(l), Dc(l, f));
    }
    var s = t.memoizedState;
    if (s !== null && (f = s.dehydrated, f !== null)) {
      if (n)
        l.flags & 256 ? (se(l), l.flags &= -257, l = Uc(
          t,
          l,
          e
        )) : l.memoizedState !== null ? (re(), l.child = t.child, l.flags |= 128, l = null) : (re(), f = a.fallback, u = l.mode, a = pn(
          { mode: "visible", children: a.children },
          u
        ), f = Ce(
          f,
          u,
          e,
          null
        ), f.flags |= 2, a.return = l, f.return = l, a.sibling = f, l.child = a, Ge(
          l,
          t.child,
          null,
          e
        ), a = l.child, a.memoizedState = Mc(e), a.childLanes = Oc(
          t,
          i,
          e
        ), l.memoizedState = Ec, l = nu(null, a));
      else if (se(l), sf(f)) {
        if (i = f.nextSibling && f.nextSibling.dataset, i) var b = i.dgst;
        i = b, a = Error(o(419)), a.stack = "", a.digest = i, wa({ value: a, source: null, stack: null }), l = Uc(
          t,
          l,
          e
        );
      } else if (Bt || oa(t, l, e, !1), i = (e & t.childLanes) !== 0, Bt || i) {
        if (i = At, i !== null && (a = Zf(i, e), a !== 0 && a !== s.retryLane))
          throw s.retryLane = a, Ne(t, a), il(i, t, a), Tc;
        of(f) || Un(), l = Uc(
          t,
          l,
          e
        );
      } else
        of(f) ? (l.flags |= 192, l.child = t.child, l = null) : (t = s.treeContext, Et = El(
          f.nextSibling
        ), Lt = l, ft = !0, ue = null, Tl = !1, t !== null && Go(l, t), l = Dc(
          l,
          a.children
        ), l.flags |= 4096);
      return l;
    }
    return u ? (re(), f = a.fallback, u = l.mode, s = t.child, b = s.sibling, a = Gl(s, {
      mode: "hidden",
      children: a.children
    }), a.subtreeFlags = s.subtreeFlags & 65011712, b !== null ? f = Gl(
      b,
      f
    ) : (f = Ce(
      f,
      u,
      e,
      null
    ), f.flags |= 2), f.return = l, a.return = l, a.sibling = f, l.child = a, nu(null, a), a = l.child, f = t.child.memoizedState, f === null ? f = Mc(e) : (u = f.cachePool, u !== null ? (s = Ht._currentValue, u = u.parent !== s ? { parent: s, pool: s } : u) : u = Ko(), f = {
      baseLanes: f.baseLanes | e,
      cachePool: u
    }), a.memoizedState = f, a.childLanes = Oc(
      t,
      i,
      e
    ), l.memoizedState = Ec, nu(t.child, a)) : (se(l), e = t.child, t = e.sibling, e = Gl(e, {
      mode: "visible",
      children: a.children
    }), e.return = l, e.sibling = null, t !== null && (i = l.deletions, i === null ? (l.deletions = [t], l.flags |= 16) : i.push(t)), l.child = e, l.memoizedState = null, e);
  }
  function Dc(t, l) {
    return l = pn(
      { mode: "visible", children: l },
      t.mode
    ), l.return = t, t.child = l;
  }
  function pn(t, l) {
    return t = rl(22, t, null, l), t.lanes = 0, t;
  }
  function Uc(t, l, e) {
    return Ge(l, t.child, null, e), t = Dc(
      l,
      l.pendingProps.children
    ), t.flags |= 2, l.memoizedState = null, t;
  }
  function ur(t, l, e) {
    t.lanes |= l;
    var a = t.alternate;
    a !== null && (a.lanes |= l), Vi(t.return, l, e);
  }
  function Rc(t, l, e, a, u, n) {
    var i = t.memoizedState;
    i === null ? t.memoizedState = {
      isBackwards: l,
      rendering: null,
      renderingStartTime: 0,
      last: a,
      tail: e,
      tailMode: u,
      treeForkCount: n
    } : (i.isBackwards = l, i.rendering = null, i.renderingStartTime = 0, i.last = a, i.tail = e, i.tailMode = u, i.treeForkCount = n);
  }
  function nr(t, l, e) {
    var a = l.pendingProps, u = a.revealOrder, n = a.tail;
    a = a.children;
    var i = Nt.current, f = (i & 2) !== 0;
    if (f ? (i = i & 1 | 2, l.flags |= 128) : i &= 1, B(Nt, i), Kt(t, l, a, e), a = ft ? Ja : 0, !f && t !== null && (t.flags & 128) !== 0)
      t: for (t = l.child; t !== null; ) {
        if (t.tag === 13)
          t.memoizedState !== null && ur(t, e, l);
        else if (t.tag === 19)
          ur(t, e, l);
        else if (t.child !== null) {
          t.child.return = t, t = t.child;
          continue;
        }
        if (t === l) break t;
        for (; t.sibling === null; ) {
          if (t.return === null || t.return === l)
            break t;
          t = t.return;
        }
        t.sibling.return = t.return, t = t.sibling;
      }
    switch (u) {
      case "forwards":
        for (e = l.child, u = null; e !== null; )
          t = e.alternate, t !== null && fn(t) === null && (u = e), e = e.sibling;
        e = u, e === null ? (u = l.child, l.child = null) : (u = e.sibling, e.sibling = null), Rc(
          l,
          !1,
          u,
          e,
          n,
          a
        );
        break;
      case "backwards":
      case "unstable_legacy-backwards":
        for (e = null, u = l.child, l.child = null; u !== null; ) {
          if (t = u.alternate, t !== null && fn(t) === null) {
            l.child = u;
            break;
          }
          t = u.sibling, u.sibling = e, e = u, u = t;
        }
        Rc(
          l,
          !0,
          e,
          null,
          n,
          a
        );
        break;
      case "together":
        Rc(
          l,
          !1,
          null,
          null,
          void 0,
          a
        );
        break;
      default:
        l.memoizedState = null;
    }
    return l.child;
  }
  function Kl(t, l, e) {
    if (t !== null && (l.dependencies = t.dependencies), me |= l.lanes, (e & l.childLanes) === 0)
      if (t !== null) {
        if (oa(
          t,
          l,
          e,
          !1
        ), (e & l.childLanes) === 0)
          return null;
      } else return null;
    if (t !== null && l.child !== t.child)
      throw Error(o(153));
    if (l.child !== null) {
      for (t = l.child, e = Gl(t, t.pendingProps), l.child = e, e.return = l; t.sibling !== null; )
        t = t.sibling, e = e.sibling = Gl(t, t.pendingProps), e.return = l;
      e.sibling = null;
    }
    return l.child;
  }
  function Nc(t, l) {
    return (t.lanes & l) !== 0 ? !0 : (t = t.dependencies, !!(t !== null && Pu(t)));
  }
  function B0(t, l, e) {
    switch (l.tag) {
      case 3:
        $t(l, l.stateNode.containerInfo), ie(l, Ht, t.memoizedState.cache), He();
        break;
      case 27:
      case 5:
        Na(l);
        break;
      case 4:
        $t(l, l.stateNode.containerInfo);
        break;
      case 10:
        ie(
          l,
          l.type,
          l.memoizedProps.value
        );
        break;
      case 31:
        if (l.memoizedState !== null)
          return l.flags |= 128, ec(l), null;
        break;
      case 13:
        var a = l.memoizedState;
        if (a !== null)
          return a.dehydrated !== null ? (se(l), l.flags |= 128, null) : (e & l.child.childLanes) !== 0 ? ar(t, l, e) : (se(l), t = Kl(
            t,
            l,
            e
          ), t !== null ? t.sibling : null);
        se(l);
        break;
      case 19:
        var u = (t.flags & 128) !== 0;
        if (a = (e & l.childLanes) !== 0, a || (oa(
          t,
          l,
          e,
          !1
        ), a = (e & l.childLanes) !== 0), u) {
          if (a)
            return nr(
              t,
              l,
              e
            );
          l.flags |= 128;
        }
        if (u = l.memoizedState, u !== null && (u.rendering = null, u.tail = null, u.lastEffect = null), B(Nt, Nt.current), a) break;
        return null;
      case 22:
        return l.lanes = 0, Fs(
          t,
          l,
          e,
          l.pendingProps
        );
      case 24:
        ie(l, Ht, t.memoizedState.cache);
    }
    return Kl(t, l, e);
  }
  function ir(t, l, e) {
    if (t !== null)
      if (t.memoizedProps !== l.pendingProps)
        Bt = !0;
      else {
        if (!Nc(t, e) && (l.flags & 128) === 0)
          return Bt = !1, B0(
            t,
            l,
            e
          );
        Bt = (t.flags & 131072) !== 0;
      }
    else
      Bt = !1, ft && (l.flags & 1048576) !== 0 && Yo(l, Ja, l.index);
    switch (l.lanes = 0, l.tag) {
      case 16:
        t: {
          var a = l.pendingProps;
          if (t = qe(l.elementType), l.type = t, typeof t == "function")
            ji(t) ? (a = Qe(t, a), l.tag = 1, l = lr(
              null,
              l,
              t,
              a,
              e
            )) : (l.tag = 0, l = Ac(
              null,
              l,
              t,
              a,
              e
            ));
          else {
            if (t != null) {
              var u = t.$$typeof;
              if (u === ht) {
                l.tag = 11, l = ks(
                  null,
                  l,
                  t,
                  a,
                  e
                );
                break t;
              } else if (u === K) {
                l.tag = 14, l = Ws(
                  null,
                  l,
                  t,
                  a,
                  e
                );
                break t;
              }
            }
            throw l = Ol(t) || t, Error(o(306, l, ""));
          }
        }
        return l;
      case 0:
        return Ac(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 1:
        return a = l.type, u = Qe(
          a,
          l.pendingProps
        ), lr(
          t,
          l,
          a,
          u,
          e
        );
      case 3:
        t: {
          if ($t(
            l,
            l.stateNode.containerInfo
          ), t === null) throw Error(o(387));
          a = l.pendingProps;
          var n = l.memoizedState;
          u = n.element, Fi(t, l), tu(l, a, null, e);
          var i = l.memoizedState;
          if (a = i.cache, ie(l, Ht, a), a !== n.cache && Ki(
            l,
            [Ht],
            e,
            !0
          ), Pa(), a = i.element, n.isDehydrated)
            if (n = {
              element: a,
              isDehydrated: !1,
              cache: i.cache
            }, l.updateQueue.baseState = n, l.memoizedState = n, l.flags & 256) {
              l = er(
                t,
                l,
                a,
                e
              );
              break t;
            } else if (a !== u) {
              u = pl(
                Error(o(424)),
                l
              ), wa(u), l = er(
                t,
                l,
                a,
                e
              );
              break t;
            } else
              for (t = l.stateNode.containerInfo, t.nodeType === 9 ? t = t.body : t = t.nodeName === "HTML" ? t.ownerDocument.body : t, Et = El(t.firstChild), Lt = l, ft = !0, ue = null, Tl = !0, e = Fo(
                l,
                null,
                a,
                e
              ), l.child = e; e; )
                e.flags = e.flags & -3 | 4096, e = e.sibling;
          else {
            if (He(), a === u) {
              l = Kl(
                t,
                l,
                e
              );
              break t;
            }
            Kt(t, l, a, e);
          }
          l = l.child;
        }
        return l;
      case 26:
        return Sn(t, l), t === null ? (e = gd(
          l.type,
          null,
          l.pendingProps,
          null
        )) ? l.memoizedState = e : ft || (e = l.type, t = l.pendingProps, a = jn(
          at.current
        ).createElement(e), a[Zt] = l, a[tl] = t, Jt(a, e, t), Xt(a), l.stateNode = a) : l.memoizedState = gd(
          l.type,
          t.memoizedProps,
          l.pendingProps,
          t.memoizedState
        ), null;
      case 27:
        return Na(l), t === null && ft && (a = l.stateNode = md(
          l.type,
          l.pendingProps,
          at.current
        ), Lt = l, Tl = !0, u = Et, Se(l.type) ? (rf = u, Et = El(a.firstChild)) : Et = u), Kt(
          t,
          l,
          l.pendingProps.children,
          e
        ), Sn(t, l), t === null && (l.flags |= 4194304), l.child;
      case 5:
        return t === null && ft && ((u = a = Et) && (a = rm(
          a,
          l.type,
          l.pendingProps,
          Tl
        ), a !== null ? (l.stateNode = a, Lt = l, Et = El(a.firstChild), Tl = !1, u = !0) : u = !1), u || ne(l)), Na(l), u = l.type, n = l.pendingProps, i = t !== null ? t.memoizedProps : null, a = n.children, nf(u, n) ? a = null : i !== null && nf(u, i) && (l.flags |= 32), l.memoizedState !== null && (u = uc(
          t,
          l,
          M0,
          null,
          null,
          e
        ), pu._currentValue = u), Sn(t, l), Kt(t, l, a, e), l.child;
      case 6:
        return t === null && ft && ((t = e = Et) && (e = dm(
          e,
          l.pendingProps,
          Tl
        ), e !== null ? (l.stateNode = e, Lt = l, Et = null, t = !0) : t = !1), t || ne(l)), null;
      case 13:
        return ar(t, l, e);
      case 4:
        return $t(
          l,
          l.stateNode.containerInfo
        ), a = l.pendingProps, t === null ? l.child = Ge(
          l,
          null,
          a,
          e
        ) : Kt(t, l, a, e), l.child;
      case 11:
        return ks(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 7:
        return Kt(
          t,
          l,
          l.pendingProps,
          e
        ), l.child;
      case 8:
        return Kt(
          t,
          l,
          l.pendingProps.children,
          e
        ), l.child;
      case 12:
        return Kt(
          t,
          l,
          l.pendingProps.children,
          e
        ), l.child;
      case 10:
        return a = l.pendingProps, ie(l, l.type, a.value), Kt(t, l, a.children, e), l.child;
      case 9:
        return u = l.type._context, a = l.pendingProps.children, Be(l), u = Vt(u), a = a(u), l.flags |= 1, Kt(t, l, a, e), l.child;
      case 14:
        return Ws(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 15:
        return $s(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 19:
        return nr(t, l, e);
      case 31:
        return x0(t, l, e);
      case 22:
        return Fs(
          t,
          l,
          e,
          l.pendingProps
        );
      case 24:
        return Be(l), a = Vt(Ht), t === null ? (u = ki(), u === null && (u = At, n = Ji(), u.pooledCache = n, n.refCount++, n !== null && (u.pooledCacheLanes |= e), u = n), l.memoizedState = { parent: a, cache: u }, $i(l), ie(l, Ht, u)) : ((t.lanes & e) !== 0 && (Fi(t, l), tu(l, null, null, e), Pa()), u = t.memoizedState, n = l.memoizedState, u.parent !== a ? (u = { parent: a, cache: a }, l.memoizedState = u, l.lanes === 0 && (l.memoizedState = l.updateQueue.baseState = u), ie(l, Ht, a)) : (a = n.cache, ie(l, Ht, a), a !== u.cache && Ki(
          l,
          [Ht],
          e,
          !0
        ))), Kt(
          t,
          l,
          l.pendingProps.children,
          e
        ), l.child;
      case 29:
        throw l.pendingProps;
    }
    throw Error(o(156, l.tag));
  }
  function Jl(t) {
    t.flags |= 4;
  }
  function Cc(t, l, e, a, u) {
    if ((l = (t.mode & 32) !== 0) && (l = !1), l) {
      if (t.flags |= 16777216, (u & 335544128) === u)
        if (t.stateNode.complete) t.flags |= 8192;
        else if (Hr()) t.flags |= 8192;
        else
          throw Ye = an, Wi;
    } else t.flags &= -16777217;
  }
  function cr(t, l) {
    if (l.type !== "stylesheet" || (l.state.loading & 4) !== 0)
      t.flags &= -16777217;
    else if (t.flags |= 16777216, !zd(l))
      if (Hr()) t.flags |= 8192;
      else
        throw Ye = an, Wi;
  }
  function _n(t, l) {
    l !== null && (t.flags |= 4), t.flags & 16384 && (l = t.tag !== 22 ? Gf() : 536870912, t.lanes |= l, _a |= l);
  }
  function iu(t, l) {
    if (!ft)
      switch (t.tailMode) {
        case "hidden":
          l = t.tail;
          for (var e = null; l !== null; )
            l.alternate !== null && (e = l), l = l.sibling;
          e === null ? t.tail = null : e.sibling = null;
          break;
        case "collapsed":
          e = t.tail;
          for (var a = null; e !== null; )
            e.alternate !== null && (a = e), e = e.sibling;
          a === null ? l || t.tail === null ? t.tail = null : t.tail.sibling = null : a.sibling = null;
      }
  }
  function Mt(t) {
    var l = t.alternate !== null && t.alternate.child === t.child, e = 0, a = 0;
    if (l)
      for (var u = t.child; u !== null; )
        e |= u.lanes | u.childLanes, a |= u.subtreeFlags & 65011712, a |= u.flags & 65011712, u.return = t, u = u.sibling;
    else
      for (u = t.child; u !== null; )
        e |= u.lanes | u.childLanes, a |= u.subtreeFlags, a |= u.flags, u.return = t, u = u.sibling;
    return t.subtreeFlags |= a, t.childLanes = e, l;
  }
  function j0(t, l, e) {
    var a = l.pendingProps;
    switch (Xi(l), l.tag) {
      case 16:
      case 15:
      case 0:
      case 11:
      case 7:
      case 8:
      case 12:
      case 9:
      case 14:
        return Mt(l), null;
      case 1:
        return Mt(l), null;
      case 3:
        return e = l.stateNode, a = null, t !== null && (a = t.memoizedState.cache), l.memoizedState.cache !== a && (l.flags |= 2048), Zl(Ht), Rt(), e.pendingContext && (e.context = e.pendingContext, e.pendingContext = null), (t === null || t.child === null) && (fa(l) ? Jl(l) : t === null || t.memoizedState.isDehydrated && (l.flags & 256) === 0 || (l.flags |= 1024, Zi())), Mt(l), null;
      case 26:
        var u = l.type, n = l.memoizedState;
        return t === null ? (Jl(l), n !== null ? (Mt(l), cr(l, n)) : (Mt(l), Cc(
          l,
          u,
          null,
          a,
          e
        ))) : n ? n !== t.memoizedState ? (Jl(l), Mt(l), cr(l, n)) : (Mt(l), l.flags &= -16777217) : (t = t.memoizedProps, t !== a && Jl(l), Mt(l), Cc(
          l,
          u,
          t,
          a,
          e
        )), null;
      case 27:
        if (Nu(l), e = at.current, u = l.type, t !== null && l.stateNode != null)
          t.memoizedProps !== a && Jl(l);
        else {
          if (!a) {
            if (l.stateNode === null)
              throw Error(o(166));
            return Mt(l), null;
          }
          t = q.current, fa(l) ? Xo(l) : (t = md(u, a, e), l.stateNode = t, Jl(l));
        }
        return Mt(l), null;
      case 5:
        if (Nu(l), u = l.type, t !== null && l.stateNode != null)
          t.memoizedProps !== a && Jl(l);
        else {
          if (!a) {
            if (l.stateNode === null)
              throw Error(o(166));
            return Mt(l), null;
          }
          if (n = q.current, fa(l))
            Xo(l);
          else {
            var i = jn(
              at.current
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
            n[Zt] = l, n[tl] = a;
            t: for (i = l.child; i !== null; ) {
              if (i.tag === 5 || i.tag === 6)
                n.appendChild(i.stateNode);
              else if (i.tag !== 4 && i.tag !== 27 && i.child !== null) {
                i.child.return = i, i = i.child;
                continue;
              }
              if (i === l) break t;
              for (; i.sibling === null; ) {
                if (i.return === null || i.return === l)
                  break t;
                i = i.return;
              }
              i.sibling.return = i.return, i = i.sibling;
            }
            l.stateNode = n;
            t: switch (Jt(n, u, a), u) {
              case "button":
              case "input":
              case "select":
              case "textarea":
                a = !!a.autoFocus;
                break t;
              case "img":
                a = !0;
                break t;
              default:
                a = !1;
            }
            a && Jl(l);
          }
        }
        return Mt(l), Cc(
          l,
          l.type,
          t === null ? null : t.memoizedProps,
          l.pendingProps,
          e
        ), null;
      case 6:
        if (t && l.stateNode != null)
          t.memoizedProps !== a && Jl(l);
        else {
          if (typeof a != "string" && l.stateNode === null)
            throw Error(o(166));
          if (t = at.current, fa(l)) {
            if (t = l.stateNode, e = l.memoizedProps, a = null, u = Lt, u !== null)
              switch (u.tag) {
                case 27:
                case 5:
                  a = u.memoizedProps;
              }
            t[Zt] = l, t = !!(t.nodeValue === e || a !== null && a.suppressHydrationWarning === !0 || ad(t.nodeValue, e)), t || ne(l, !0);
          } else
            t = jn(t).createTextNode(
              a
            ), t[Zt] = l, l.stateNode = t;
        }
        return Mt(l), null;
      case 31:
        if (e = l.memoizedState, t === null || t.memoizedState !== null) {
          if (a = fa(l), e !== null) {
            if (t === null) {
              if (!a) throw Error(o(318));
              if (t = l.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(o(557));
              t[Zt] = l;
            } else
              He(), (l.flags & 128) === 0 && (l.memoizedState = null), l.flags |= 4;
            Mt(l), t = !1;
          } else
            e = Zi(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = e), t = !0;
          if (!t)
            return l.flags & 256 ? (yl(l), l) : (yl(l), null);
          if ((l.flags & 128) !== 0)
            throw Error(o(558));
        }
        return Mt(l), null;
      case 13:
        if (a = l.memoizedState, t === null || t.memoizedState !== null && t.memoizedState.dehydrated !== null) {
          if (u = fa(l), a !== null && a.dehydrated !== null) {
            if (t === null) {
              if (!u) throw Error(o(318));
              if (u = l.memoizedState, u = u !== null ? u.dehydrated : null, !u) throw Error(o(317));
              u[Zt] = l;
            } else
              He(), (l.flags & 128) === 0 && (l.memoizedState = null), l.flags |= 4;
            Mt(l), u = !1;
          } else
            u = Zi(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = u), u = !0;
          if (!u)
            return l.flags & 256 ? (yl(l), l) : (yl(l), null);
        }
        return yl(l), (l.flags & 128) !== 0 ? (l.lanes = e, l) : (e = a !== null, t = t !== null && t.memoizedState !== null, e && (a = l.child, u = null, a.alternate !== null && a.alternate.memoizedState !== null && a.alternate.memoizedState.cachePool !== null && (u = a.alternate.memoizedState.cachePool.pool), n = null, a.memoizedState !== null && a.memoizedState.cachePool !== null && (n = a.memoizedState.cachePool.pool), n !== u && (a.flags |= 2048)), e !== t && e && (l.child.flags |= 8192), _n(l, l.updateQueue), Mt(l), null);
      case 4:
        return Rt(), t === null && tf(l.stateNode.containerInfo), Mt(l), null;
      case 10:
        return Zl(l.type), Mt(l), null;
      case 19:
        if (D(Nt), a = l.memoizedState, a === null) return Mt(l), null;
        if (u = (l.flags & 128) !== 0, n = a.rendering, n === null)
          if (u) iu(a, !1);
          else {
            if (Ut !== 0 || t !== null && (t.flags & 128) !== 0)
              for (t = l.child; t !== null; ) {
                if (n = fn(t), n !== null) {
                  for (l.flags |= 128, iu(a, !1), t = n.updateQueue, l.updateQueue = t, _n(l, t), l.subtreeFlags = 0, t = e, e = l.child; e !== null; )
                    Bo(e, t), e = e.sibling;
                  return B(
                    Nt,
                    Nt.current & 1 | 2
                  ), ft && Xl(l, a.treeForkCount), l.child;
                }
                t = t.sibling;
              }
            a.tail !== null && cl() > Mn && (l.flags |= 128, u = !0, iu(a, !1), l.lanes = 4194304);
          }
        else {
          if (!u)
            if (t = fn(n), t !== null) {
              if (l.flags |= 128, u = !0, t = t.updateQueue, l.updateQueue = t, _n(l, t), iu(a, !0), a.tail === null && a.tailMode === "hidden" && !n.alternate && !ft)
                return Mt(l), null;
            } else
              2 * cl() - a.renderingStartTime > Mn && e !== 536870912 && (l.flags |= 128, u = !0, iu(a, !1), l.lanes = 4194304);
          a.isBackwards ? (n.sibling = l.child, l.child = n) : (t = a.last, t !== null ? t.sibling = n : l.child = n, a.last = n);
        }
        return a.tail !== null ? (t = a.tail, a.rendering = t, a.tail = t.sibling, a.renderingStartTime = cl(), t.sibling = null, e = Nt.current, B(
          Nt,
          u ? e & 1 | 2 : e & 1
        ), ft && Xl(l, a.treeForkCount), t) : (Mt(l), null);
      case 22:
      case 23:
        return yl(l), lc(), a = l.memoizedState !== null, t !== null ? t.memoizedState !== null !== a && (l.flags |= 8192) : a && (l.flags |= 8192), a ? (e & 536870912) !== 0 && (l.flags & 128) === 0 && (Mt(l), l.subtreeFlags & 6 && (l.flags |= 8192)) : Mt(l), e = l.updateQueue, e !== null && _n(l, e.retryQueue), e = null, t !== null && t.memoizedState !== null && t.memoizedState.cachePool !== null && (e = t.memoizedState.cachePool.pool), a = null, l.memoizedState !== null && l.memoizedState.cachePool !== null && (a = l.memoizedState.cachePool.pool), a !== e && (l.flags |= 2048), t !== null && D(je), null;
      case 24:
        return e = null, t !== null && (e = t.memoizedState.cache), l.memoizedState.cache !== e && (l.flags |= 2048), Zl(Ht), Mt(l), null;
      case 25:
        return null;
      case 30:
        return null;
    }
    throw Error(o(156, l.tag));
  }
  function q0(t, l) {
    switch (Xi(l), l.tag) {
      case 1:
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 3:
        return Zl(Ht), Rt(), t = l.flags, (t & 65536) !== 0 && (t & 128) === 0 ? (l.flags = t & -65537 | 128, l) : null;
      case 26:
      case 27:
      case 5:
        return Nu(l), null;
      case 31:
        if (l.memoizedState !== null) {
          if (yl(l), l.alternate === null)
            throw Error(o(340));
          He();
        }
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 13:
        if (yl(l), t = l.memoizedState, t !== null && t.dehydrated !== null) {
          if (l.alternate === null)
            throw Error(o(340));
          He();
        }
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 19:
        return D(Nt), null;
      case 4:
        return Rt(), null;
      case 10:
        return Zl(l.type), null;
      case 22:
      case 23:
        return yl(l), lc(), t !== null && D(je), t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 24:
        return Zl(Ht), null;
      case 25:
        return null;
      default:
        return null;
    }
  }
  function fr(t, l) {
    switch (Xi(l), l.tag) {
      case 3:
        Zl(Ht), Rt();
        break;
      case 26:
      case 27:
      case 5:
        Nu(l);
        break;
      case 4:
        Rt();
        break;
      case 31:
        l.memoizedState !== null && yl(l);
        break;
      case 13:
        yl(l);
        break;
      case 19:
        D(Nt);
        break;
      case 10:
        Zl(l.type);
        break;
      case 22:
      case 23:
        yl(l), lc(), t !== null && D(je);
        break;
      case 24:
        Zl(Ht);
    }
  }
  function cu(t, l) {
    try {
      var e = l.updateQueue, a = e !== null ? e.lastEffect : null;
      if (a !== null) {
        var u = a.next;
        e = u;
        do {
          if ((e.tag & t) === t) {
            a = void 0;
            var n = e.create, i = e.inst;
            a = n(), i.destroy = a;
          }
          e = e.next;
        } while (e !== u);
      }
    } catch (f) {
      St(l, l.return, f);
    }
  }
  function de(t, l, e) {
    try {
      var a = l.updateQueue, u = a !== null ? a.lastEffect : null;
      if (u !== null) {
        var n = u.next;
        a = n;
        do {
          if ((a.tag & t) === t) {
            var i = a.inst, f = i.destroy;
            if (f !== void 0) {
              i.destroy = void 0, u = l;
              var s = e, b = f;
              try {
                b();
              } catch (A) {
                St(
                  u,
                  s,
                  A
                );
              }
            }
          }
          a = a.next;
        } while (a !== n);
      }
    } catch (A) {
      St(l, l.return, A);
    }
  }
  function or(t) {
    var l = t.updateQueue;
    if (l !== null) {
      var e = t.stateNode;
      try {
        Po(l, e);
      } catch (a) {
        St(t, t.return, a);
      }
    }
  }
  function sr(t, l, e) {
    e.props = Qe(
      t.type,
      t.memoizedProps
    ), e.state = t.memoizedState;
    try {
      e.componentWillUnmount();
    } catch (a) {
      St(t, l, a);
    }
  }
  function fu(t, l) {
    try {
      var e = t.ref;
      if (e !== null) {
        switch (t.tag) {
          case 26:
          case 27:
          case 5:
            var a = t.stateNode;
            break;
          case 30:
            a = t.stateNode;
            break;
          default:
            a = t.stateNode;
        }
        typeof e == "function" ? t.refCleanup = e(a) : e.current = a;
      }
    } catch (u) {
      St(t, l, u);
    }
  }
  function Hl(t, l) {
    var e = t.ref, a = t.refCleanup;
    if (e !== null)
      if (typeof a == "function")
        try {
          a();
        } catch (u) {
          St(t, l, u);
        } finally {
          t.refCleanup = null, t = t.alternate, t != null && (t.refCleanup = null);
        }
      else if (typeof e == "function")
        try {
          e(null);
        } catch (u) {
          St(t, l, u);
        }
      else e.current = null;
  }
  function rr(t) {
    var l = t.type, e = t.memoizedProps, a = t.stateNode;
    try {
      t: switch (l) {
        case "button":
        case "input":
        case "select":
        case "textarea":
          e.autoFocus && a.focus();
          break t;
        case "img":
          e.src ? a.src = e.src : e.srcSet && (a.srcset = e.srcSet);
      }
    } catch (u) {
      St(t, t.return, u);
    }
  }
  function Hc(t, l, e) {
    try {
      var a = t.stateNode;
      nm(a, t.type, e, l), a[tl] = l;
    } catch (u) {
      St(t, t.return, u);
    }
  }
  function dr(t) {
    return t.tag === 5 || t.tag === 3 || t.tag === 26 || t.tag === 27 && Se(t.type) || t.tag === 4;
  }
  function xc(t) {
    t: for (; ; ) {
      for (; t.sibling === null; ) {
        if (t.return === null || dr(t.return)) return null;
        t = t.return;
      }
      for (t.sibling.return = t.return, t = t.sibling; t.tag !== 5 && t.tag !== 6 && t.tag !== 18; ) {
        if (t.tag === 27 && Se(t.type) || t.flags & 2 || t.child === null || t.tag === 4) continue t;
        t.child.return = t, t = t.child;
      }
      if (!(t.flags & 2)) return t.stateNode;
    }
  }
  function Bc(t, l, e) {
    var a = t.tag;
    if (a === 5 || a === 6)
      t = t.stateNode, l ? (e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e).insertBefore(t, l) : (l = e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e, l.appendChild(t), e = e._reactRootContainer, e != null || l.onclick !== null || (l.onclick = ql));
    else if (a !== 4 && (a === 27 && Se(t.type) && (e = t.stateNode, l = null), t = t.child, t !== null))
      for (Bc(t, l, e), t = t.sibling; t !== null; )
        Bc(t, l, e), t = t.sibling;
  }
  function zn(t, l, e) {
    var a = t.tag;
    if (a === 5 || a === 6)
      t = t.stateNode, l ? e.insertBefore(t, l) : e.appendChild(t);
    else if (a !== 4 && (a === 27 && Se(t.type) && (e = t.stateNode), t = t.child, t !== null))
      for (zn(t, l, e), t = t.sibling; t !== null; )
        zn(t, l, e), t = t.sibling;
  }
  function yr(t) {
    var l = t.stateNode, e = t.memoizedProps;
    try {
      for (var a = t.type, u = l.attributes; u.length; )
        l.removeAttributeNode(u[0]);
      Jt(l, a, e), l[Zt] = t, l[tl] = e;
    } catch (n) {
      St(t, t.return, n);
    }
  }
  var wl = !1, jt = !1, jc = !1, mr = typeof WeakSet == "function" ? WeakSet : Set, Qt = null;
  function Y0(t, l) {
    if (t = t.containerInfo, af = Ln, t = Mo(t), Ui(t)) {
      if ("selectionStart" in t)
        var e = {
          start: t.selectionStart,
          end: t.selectionEnd
        };
      else
        t: {
          e = (e = t.ownerDocument) && e.defaultView || window;
          var a = e.getSelection && e.getSelection();
          if (a && a.rangeCount !== 0) {
            e = a.anchorNode;
            var u = a.anchorOffset, n = a.focusNode;
            a = a.focusOffset;
            try {
              e.nodeType, n.nodeType;
            } catch {
              e = null;
              break t;
            }
            var i = 0, f = -1, s = -1, b = 0, A = 0, O = t, S = null;
            l: for (; ; ) {
              for (var p; O !== e || u !== 0 && O.nodeType !== 3 || (f = i + u), O !== n || a !== 0 && O.nodeType !== 3 || (s = i + a), O.nodeType === 3 && (i += O.nodeValue.length), (p = O.firstChild) !== null; )
                S = O, O = p;
              for (; ; ) {
                if (O === t) break l;
                if (S === e && ++b === u && (f = i), S === n && ++A === a && (s = i), (p = O.nextSibling) !== null) break;
                O = S, S = O.parentNode;
              }
              O = p;
            }
            e = f === -1 || s === -1 ? null : { start: f, end: s };
          } else e = null;
        }
      e = e || { start: 0, end: 0 };
    } else e = null;
    for (uf = { focusedElem: t, selectionRange: e }, Ln = !1, Qt = l; Qt !== null; )
      if (l = Qt, t = l.child, (l.subtreeFlags & 1028) !== 0 && t !== null)
        t.return = l, Qt = t;
      else
        for (; Qt !== null; ) {
          switch (l = Qt, n = l.alternate, t = l.flags, l.tag) {
            case 0:
              if ((t & 4) !== 0 && (t = l.updateQueue, t = t !== null ? t.events : null, t !== null))
                for (e = 0; e < t.length; e++)
                  u = t[e], u.ref.impl = u.nextImpl;
              break;
            case 11:
            case 15:
              break;
            case 1:
              if ((t & 1024) !== 0 && n !== null) {
                t = void 0, e = l, u = n.memoizedProps, n = n.memoizedState, a = e.stateNode;
                try {
                  var j = Qe(
                    e.type,
                    u
                  );
                  t = a.getSnapshotBeforeUpdate(
                    j,
                    n
                  ), a.__reactInternalSnapshotBeforeUpdate = t;
                } catch (J) {
                  St(
                    e,
                    e.return,
                    J
                  );
                }
              }
              break;
            case 3:
              if ((t & 1024) !== 0) {
                if (t = l.stateNode.containerInfo, e = t.nodeType, e === 9)
                  ff(t);
                else if (e === 1)
                  switch (t.nodeName) {
                    case "HEAD":
                    case "HTML":
                    case "BODY":
                      ff(t);
                      break;
                    default:
                      t.textContent = "";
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
              if ((t & 1024) !== 0) throw Error(o(163));
          }
          if (t = l.sibling, t !== null) {
            t.return = l.return, Qt = t;
            break;
          }
          Qt = l.return;
        }
  }
  function hr(t, l, e) {
    var a = e.flags;
    switch (e.tag) {
      case 0:
      case 11:
      case 15:
        Wl(t, e), a & 4 && cu(5, e);
        break;
      case 1:
        if (Wl(t, e), a & 4)
          if (t = e.stateNode, l === null)
            try {
              t.componentDidMount();
            } catch (i) {
              St(e, e.return, i);
            }
          else {
            var u = Qe(
              e.type,
              l.memoizedProps
            );
            l = l.memoizedState;
            try {
              t.componentDidUpdate(
                u,
                l,
                t.__reactInternalSnapshotBeforeUpdate
              );
            } catch (i) {
              St(
                e,
                e.return,
                i
              );
            }
          }
        a & 64 && or(e), a & 512 && fu(e, e.return);
        break;
      case 3:
        if (Wl(t, e), a & 64 && (t = e.updateQueue, t !== null)) {
          if (l = null, e.child !== null)
            switch (e.child.tag) {
              case 27:
              case 5:
                l = e.child.stateNode;
                break;
              case 1:
                l = e.child.stateNode;
            }
          try {
            Po(t, l);
          } catch (i) {
            St(e, e.return, i);
          }
        }
        break;
      case 27:
        l === null && a & 4 && yr(e);
      case 26:
      case 5:
        Wl(t, e), l === null && a & 4 && rr(e), a & 512 && fu(e, e.return);
        break;
      case 12:
        Wl(t, e);
        break;
      case 31:
        Wl(t, e), a & 4 && br(t, e);
        break;
      case 13:
        Wl(t, e), a & 4 && Sr(t, e), a & 64 && (t = e.memoizedState, t !== null && (t = t.dehydrated, t !== null && (e = w0.bind(
          null,
          e
        ), ym(t, e))));
        break;
      case 22:
        if (a = e.memoizedState !== null || wl, !a) {
          l = l !== null && l.memoizedState !== null || jt, u = wl;
          var n = jt;
          wl = a, (jt = l) && !n ? $l(
            t,
            e,
            (e.subtreeFlags & 8772) !== 0
          ) : Wl(t, e), wl = u, jt = n;
        }
        break;
      case 30:
        break;
      default:
        Wl(t, e);
    }
  }
  function vr(t) {
    var l = t.alternate;
    l !== null && (t.alternate = null, vr(l)), t.child = null, t.deletions = null, t.sibling = null, t.tag === 5 && (l = t.stateNode, l !== null && di(l)), t.stateNode = null, t.return = null, t.dependencies = null, t.memoizedProps = null, t.memoizedState = null, t.pendingProps = null, t.stateNode = null, t.updateQueue = null;
  }
  var Ot = null, el = !1;
  function kl(t, l, e) {
    for (e = e.child; e !== null; )
      gr(t, l, e), e = e.sibling;
  }
  function gr(t, l, e) {
    if (fl && typeof fl.onCommitFiberUnmount == "function")
      try {
        fl.onCommitFiberUnmount(Ca, e);
      } catch {
      }
    switch (e.tag) {
      case 26:
        jt || Hl(e, l), kl(
          t,
          l,
          e
        ), e.memoizedState ? e.memoizedState.count-- : e.stateNode && (e = e.stateNode, e.parentNode.removeChild(e));
        break;
      case 27:
        jt || Hl(e, l);
        var a = Ot, u = el;
        Se(e.type) && (Ot = e.stateNode, el = !1), kl(
          t,
          l,
          e
        ), gu(e.stateNode), Ot = a, el = u;
        break;
      case 5:
        jt || Hl(e, l);
      case 6:
        if (a = Ot, u = el, Ot = null, kl(
          t,
          l,
          e
        ), Ot = a, el = u, Ot !== null)
          if (el)
            try {
              (Ot.nodeType === 9 ? Ot.body : Ot.nodeName === "HTML" ? Ot.ownerDocument.body : Ot).removeChild(e.stateNode);
            } catch (n) {
              St(
                e,
                l,
                n
              );
            }
          else
            try {
              Ot.removeChild(e.stateNode);
            } catch (n) {
              St(
                e,
                l,
                n
              );
            }
        break;
      case 18:
        Ot !== null && (el ? (t = Ot, od(
          t.nodeType === 9 ? t.body : t.nodeName === "HTML" ? t.ownerDocument.body : t,
          e.stateNode
        ), Ua(t)) : od(Ot, e.stateNode));
        break;
      case 4:
        a = Ot, u = el, Ot = e.stateNode.containerInfo, el = !0, kl(
          t,
          l,
          e
        ), Ot = a, el = u;
        break;
      case 0:
      case 11:
      case 14:
      case 15:
        de(2, e, l), jt || de(4, e, l), kl(
          t,
          l,
          e
        );
        break;
      case 1:
        jt || (Hl(e, l), a = e.stateNode, typeof a.componentWillUnmount == "function" && sr(
          e,
          l,
          a
        )), kl(
          t,
          l,
          e
        );
        break;
      case 21:
        kl(
          t,
          l,
          e
        );
        break;
      case 22:
        jt = (a = jt) || e.memoizedState !== null, kl(
          t,
          l,
          e
        ), jt = a;
        break;
      default:
        kl(
          t,
          l,
          e
        );
    }
  }
  function br(t, l) {
    if (l.memoizedState === null && (t = l.alternate, t !== null && (t = t.memoizedState, t !== null))) {
      t = t.dehydrated;
      try {
        Ua(t);
      } catch (e) {
        St(l, l.return, e);
      }
    }
  }
  function Sr(t, l) {
    if (l.memoizedState === null && (t = l.alternate, t !== null && (t = t.memoizedState, t !== null && (t = t.dehydrated, t !== null))))
      try {
        Ua(t);
      } catch (e) {
        St(l, l.return, e);
      }
  }
  function G0(t) {
    switch (t.tag) {
      case 31:
      case 13:
      case 19:
        var l = t.stateNode;
        return l === null && (l = t.stateNode = new mr()), l;
      case 22:
        return t = t.stateNode, l = t._retryCache, l === null && (l = t._retryCache = new mr()), l;
      default:
        throw Error(o(435, t.tag));
    }
  }
  function Tn(t, l) {
    var e = G0(t);
    l.forEach(function(a) {
      if (!e.has(a)) {
        e.add(a);
        var u = k0.bind(null, t, a);
        a.then(u, u);
      }
    });
  }
  function al(t, l) {
    var e = l.deletions;
    if (e !== null)
      for (var a = 0; a < e.length; a++) {
        var u = e[a], n = t, i = l, f = i;
        t: for (; f !== null; ) {
          switch (f.tag) {
            case 27:
              if (Se(f.type)) {
                Ot = f.stateNode, el = !1;
                break t;
              }
              break;
            case 5:
              Ot = f.stateNode, el = !1;
              break t;
            case 3:
            case 4:
              Ot = f.stateNode.containerInfo, el = !0;
              break t;
          }
          f = f.return;
        }
        if (Ot === null) throw Error(o(160));
        gr(n, i, u), Ot = null, el = !1, n = u.alternate, n !== null && (n.return = null), u.return = null;
      }
    if (l.subtreeFlags & 13886)
      for (l = l.child; l !== null; )
        pr(l, t), l = l.sibling;
  }
  var Ul = null;
  function pr(t, l) {
    var e = t.alternate, a = t.flags;
    switch (t.tag) {
      case 0:
      case 11:
      case 14:
      case 15:
        al(l, t), ul(t), a & 4 && (de(3, t, t.return), cu(3, t), de(5, t, t.return));
        break;
      case 1:
        al(l, t), ul(t), a & 512 && (jt || e === null || Hl(e, e.return)), a & 64 && wl && (t = t.updateQueue, t !== null && (a = t.callbacks, a !== null && (e = t.shared.hiddenCallbacks, t.shared.hiddenCallbacks = e === null ? a : e.concat(a))));
        break;
      case 26:
        var u = Ul;
        if (al(l, t), ul(t), a & 512 && (jt || e === null || Hl(e, e.return)), a & 4) {
          var n = e !== null ? e.memoizedState : null;
          if (a = t.memoizedState, e === null)
            if (a === null)
              if (t.stateNode === null) {
                t: {
                  a = t.type, e = t.memoizedProps, u = u.ownerDocument || u;
                  l: switch (a) {
                    case "title":
                      n = u.getElementsByTagName("title")[0], (!n || n[Ba] || n[Zt] || n.namespaceURI === "http://www.w3.org/2000/svg" || n.hasAttribute("itemprop")) && (n = u.createElement(a), u.head.insertBefore(
                        n,
                        u.querySelector("head > title")
                      )), Jt(n, a, e), n[Zt] = t, Xt(n), a = n;
                      break t;
                    case "link":
                      var i = pd(
                        "link",
                        "href",
                        u
                      ).get(a + (e.href || ""));
                      if (i) {
                        for (var f = 0; f < i.length; f++)
                          if (n = i[f], n.getAttribute("href") === (e.href == null || e.href === "" ? null : e.href) && n.getAttribute("rel") === (e.rel == null ? null : e.rel) && n.getAttribute("title") === (e.title == null ? null : e.title) && n.getAttribute("crossorigin") === (e.crossOrigin == null ? null : e.crossOrigin)) {
                            i.splice(f, 1);
                            break l;
                          }
                      }
                      n = u.createElement(a), Jt(n, a, e), u.head.appendChild(n);
                      break;
                    case "meta":
                      if (i = pd(
                        "meta",
                        "content",
                        u
                      ).get(a + (e.content || ""))) {
                        for (f = 0; f < i.length; f++)
                          if (n = i[f], n.getAttribute("content") === (e.content == null ? null : "" + e.content) && n.getAttribute("name") === (e.name == null ? null : e.name) && n.getAttribute("property") === (e.property == null ? null : e.property) && n.getAttribute("http-equiv") === (e.httpEquiv == null ? null : e.httpEquiv) && n.getAttribute("charset") === (e.charSet == null ? null : e.charSet)) {
                            i.splice(f, 1);
                            break l;
                          }
                      }
                      n = u.createElement(a), Jt(n, a, e), u.head.appendChild(n);
                      break;
                    default:
                      throw Error(o(468, a));
                  }
                  n[Zt] = t, Xt(n), a = n;
                }
                t.stateNode = a;
              } else
                _d(
                  u,
                  t.type,
                  t.stateNode
                );
            else
              t.stateNode = Sd(
                u,
                a,
                t.memoizedProps
              );
          else
            n !== a ? (n === null ? e.stateNode !== null && (e = e.stateNode, e.parentNode.removeChild(e)) : n.count--, a === null ? _d(
              u,
              t.type,
              t.stateNode
            ) : Sd(
              u,
              a,
              t.memoizedProps
            )) : a === null && t.stateNode !== null && Hc(
              t,
              t.memoizedProps,
              e.memoizedProps
            );
        }
        break;
      case 27:
        al(l, t), ul(t), a & 512 && (jt || e === null || Hl(e, e.return)), e !== null && a & 4 && Hc(
          t,
          t.memoizedProps,
          e.memoizedProps
        );
        break;
      case 5:
        if (al(l, t), ul(t), a & 512 && (jt || e === null || Hl(e, e.return)), t.flags & 32) {
          u = t.stateNode;
          try {
            Ie(u, "");
          } catch (j) {
            St(t, t.return, j);
          }
        }
        a & 4 && t.stateNode != null && (u = t.memoizedProps, Hc(
          t,
          u,
          e !== null ? e.memoizedProps : u
        )), a & 1024 && (jc = !0);
        break;
      case 6:
        if (al(l, t), ul(t), a & 4) {
          if (t.stateNode === null)
            throw Error(o(162));
          a = t.memoizedProps, e = t.stateNode;
          try {
            e.nodeValue = a;
          } catch (j) {
            St(t, t.return, j);
          }
        }
        break;
      case 3:
        if (Gn = null, u = Ul, Ul = qn(l.containerInfo), al(l, t), Ul = u, ul(t), a & 4 && e !== null && e.memoizedState.isDehydrated)
          try {
            Ua(l.containerInfo);
          } catch (j) {
            St(t, t.return, j);
          }
        jc && (jc = !1, _r(t));
        break;
      case 4:
        a = Ul, Ul = qn(
          t.stateNode.containerInfo
        ), al(l, t), ul(t), Ul = a;
        break;
      case 12:
        al(l, t), ul(t);
        break;
      case 31:
        al(l, t), ul(t), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, Tn(t, a)));
        break;
      case 13:
        al(l, t), ul(t), t.child.flags & 8192 && t.memoizedState !== null != (e !== null && e.memoizedState !== null) && (En = cl()), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, Tn(t, a)));
        break;
      case 22:
        u = t.memoizedState !== null;
        var s = e !== null && e.memoizedState !== null, b = wl, A = jt;
        if (wl = b || u, jt = A || s, al(l, t), jt = A, wl = b, ul(t), a & 8192)
          t: for (l = t.stateNode, l._visibility = u ? l._visibility & -2 : l._visibility | 1, u && (e === null || s || wl || jt || Ze(t)), e = null, l = t; ; ) {
            if (l.tag === 5 || l.tag === 26) {
              if (e === null) {
                s = e = l;
                try {
                  if (n = s.stateNode, u)
                    i = n.style, typeof i.setProperty == "function" ? i.setProperty("display", "none", "important") : i.display = "none";
                  else {
                    f = s.stateNode;
                    var O = s.memoizedProps.style, S = O != null && O.hasOwnProperty("display") ? O.display : null;
                    f.style.display = S == null || typeof S == "boolean" ? "" : ("" + S).trim();
                  }
                } catch (j) {
                  St(s, s.return, j);
                }
              }
            } else if (l.tag === 6) {
              if (e === null) {
                s = l;
                try {
                  s.stateNode.nodeValue = u ? "" : s.memoizedProps;
                } catch (j) {
                  St(s, s.return, j);
                }
              }
            } else if (l.tag === 18) {
              if (e === null) {
                s = l;
                try {
                  var p = s.stateNode;
                  u ? sd(p, !0) : sd(s.stateNode, !1);
                } catch (j) {
                  St(s, s.return, j);
                }
              }
            } else if ((l.tag !== 22 && l.tag !== 23 || l.memoizedState === null || l === t) && l.child !== null) {
              l.child.return = l, l = l.child;
              continue;
            }
            if (l === t) break t;
            for (; l.sibling === null; ) {
              if (l.return === null || l.return === t) break t;
              e === l && (e = null), l = l.return;
            }
            e === l && (e = null), l.sibling.return = l.return, l = l.sibling;
          }
        a & 4 && (a = t.updateQueue, a !== null && (e = a.retryQueue, e !== null && (a.retryQueue = null, Tn(t, e))));
        break;
      case 19:
        al(l, t), ul(t), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, Tn(t, a)));
        break;
      case 30:
        break;
      case 21:
        break;
      default:
        al(l, t), ul(t);
    }
  }
  function ul(t) {
    var l = t.flags;
    if (l & 2) {
      try {
        for (var e, a = t.return; a !== null; ) {
          if (dr(a)) {
            e = a;
            break;
          }
          a = a.return;
        }
        if (e == null) throw Error(o(160));
        switch (e.tag) {
          case 27:
            var u = e.stateNode, n = xc(t);
            zn(t, n, u);
            break;
          case 5:
            var i = e.stateNode;
            e.flags & 32 && (Ie(i, ""), e.flags &= -33);
            var f = xc(t);
            zn(t, f, i);
            break;
          case 3:
          case 4:
            var s = e.stateNode.containerInfo, b = xc(t);
            Bc(
              t,
              b,
              s
            );
            break;
          default:
            throw Error(o(161));
        }
      } catch (A) {
        St(t, t.return, A);
      }
      t.flags &= -3;
    }
    l & 4096 && (t.flags &= -4097);
  }
  function _r(t) {
    if (t.subtreeFlags & 1024)
      for (t = t.child; t !== null; ) {
        var l = t;
        _r(l), l.tag === 5 && l.flags & 1024 && l.stateNode.reset(), t = t.sibling;
      }
  }
  function Wl(t, l) {
    if (l.subtreeFlags & 8772)
      for (l = l.child; l !== null; )
        hr(t, l.alternate, l), l = l.sibling;
  }
  function Ze(t) {
    for (t = t.child; t !== null; ) {
      var l = t;
      switch (l.tag) {
        case 0:
        case 11:
        case 14:
        case 15:
          de(4, l, l.return), Ze(l);
          break;
        case 1:
          Hl(l, l.return);
          var e = l.stateNode;
          typeof e.componentWillUnmount == "function" && sr(
            l,
            l.return,
            e
          ), Ze(l);
          break;
        case 27:
          gu(l.stateNode);
        case 26:
        case 5:
          Hl(l, l.return), Ze(l);
          break;
        case 22:
          l.memoizedState === null && Ze(l);
          break;
        case 30:
          Ze(l);
          break;
        default:
          Ze(l);
      }
      t = t.sibling;
    }
  }
  function $l(t, l, e) {
    for (e = e && (l.subtreeFlags & 8772) !== 0, l = l.child; l !== null; ) {
      var a = l.alternate, u = t, n = l, i = n.flags;
      switch (n.tag) {
        case 0:
        case 11:
        case 15:
          $l(
            u,
            n,
            e
          ), cu(4, n);
          break;
        case 1:
          if ($l(
            u,
            n,
            e
          ), a = n, u = a.stateNode, typeof u.componentDidMount == "function")
            try {
              u.componentDidMount();
            } catch (b) {
              St(a, a.return, b);
            }
          if (a = n, u = a.updateQueue, u !== null) {
            var f = a.stateNode;
            try {
              var s = u.shared.hiddenCallbacks;
              if (s !== null)
                for (u.shared.hiddenCallbacks = null, u = 0; u < s.length; u++)
                  Io(s[u], f);
            } catch (b) {
              St(a, a.return, b);
            }
          }
          e && i & 64 && or(n), fu(n, n.return);
          break;
        case 27:
          yr(n);
        case 26:
        case 5:
          $l(
            u,
            n,
            e
          ), e && a === null && i & 4 && rr(n), fu(n, n.return);
          break;
        case 12:
          $l(
            u,
            n,
            e
          );
          break;
        case 31:
          $l(
            u,
            n,
            e
          ), e && i & 4 && br(u, n);
          break;
        case 13:
          $l(
            u,
            n,
            e
          ), e && i & 4 && Sr(u, n);
          break;
        case 22:
          n.memoizedState === null && $l(
            u,
            n,
            e
          ), fu(n, n.return);
          break;
        case 30:
          break;
        default:
          $l(
            u,
            n,
            e
          );
      }
      l = l.sibling;
    }
  }
  function qc(t, l) {
    var e = null;
    t !== null && t.memoizedState !== null && t.memoizedState.cachePool !== null && (e = t.memoizedState.cachePool.pool), t = null, l.memoizedState !== null && l.memoizedState.cachePool !== null && (t = l.memoizedState.cachePool.pool), t !== e && (t != null && t.refCount++, e != null && ka(e));
  }
  function Yc(t, l) {
    t = null, l.alternate !== null && (t = l.alternate.memoizedState.cache), l = l.memoizedState.cache, l !== t && (l.refCount++, t != null && ka(t));
  }
  function Rl(t, l, e, a) {
    if (l.subtreeFlags & 10256)
      for (l = l.child; l !== null; )
        zr(
          t,
          l,
          e,
          a
        ), l = l.sibling;
  }
  function zr(t, l, e, a) {
    var u = l.flags;
    switch (l.tag) {
      case 0:
      case 11:
      case 15:
        Rl(
          t,
          l,
          e,
          a
        ), u & 2048 && cu(9, l);
        break;
      case 1:
        Rl(
          t,
          l,
          e,
          a
        );
        break;
      case 3:
        Rl(
          t,
          l,
          e,
          a
        ), u & 2048 && (t = null, l.alternate !== null && (t = l.alternate.memoizedState.cache), l = l.memoizedState.cache, l !== t && (l.refCount++, t != null && ka(t)));
        break;
      case 12:
        if (u & 2048) {
          Rl(
            t,
            l,
            e,
            a
          ), t = l.stateNode;
          try {
            var n = l.memoizedProps, i = n.id, f = n.onPostCommit;
            typeof f == "function" && f(
              i,
              l.alternate === null ? "mount" : "update",
              t.passiveEffectDuration,
              -0
            );
          } catch (s) {
            St(l, l.return, s);
          }
        } else
          Rl(
            t,
            l,
            e,
            a
          );
        break;
      case 31:
        Rl(
          t,
          l,
          e,
          a
        );
        break;
      case 13:
        Rl(
          t,
          l,
          e,
          a
        );
        break;
      case 23:
        break;
      case 22:
        n = l.stateNode, i = l.alternate, l.memoizedState !== null ? n._visibility & 2 ? Rl(
          t,
          l,
          e,
          a
        ) : ou(t, l) : n._visibility & 2 ? Rl(
          t,
          l,
          e,
          a
        ) : (n._visibility |= 2, ba(
          t,
          l,
          e,
          a,
          (l.subtreeFlags & 10256) !== 0 || !1
        )), u & 2048 && qc(i, l);
        break;
      case 24:
        Rl(
          t,
          l,
          e,
          a
        ), u & 2048 && Yc(l.alternate, l);
        break;
      default:
        Rl(
          t,
          l,
          e,
          a
        );
    }
  }
  function ba(t, l, e, a, u) {
    for (u = u && ((l.subtreeFlags & 10256) !== 0 || !1), l = l.child; l !== null; ) {
      var n = t, i = l, f = e, s = a, b = i.flags;
      switch (i.tag) {
        case 0:
        case 11:
        case 15:
          ba(
            n,
            i,
            f,
            s,
            u
          ), cu(8, i);
          break;
        case 23:
          break;
        case 22:
          var A = i.stateNode;
          i.memoizedState !== null ? A._visibility & 2 ? ba(
            n,
            i,
            f,
            s,
            u
          ) : ou(
            n,
            i
          ) : (A._visibility |= 2, ba(
            n,
            i,
            f,
            s,
            u
          )), u && b & 2048 && qc(
            i.alternate,
            i
          );
          break;
        case 24:
          ba(
            n,
            i,
            f,
            s,
            u
          ), u && b & 2048 && Yc(i.alternate, i);
          break;
        default:
          ba(
            n,
            i,
            f,
            s,
            u
          );
      }
      l = l.sibling;
    }
  }
  function ou(t, l) {
    if (l.subtreeFlags & 10256)
      for (l = l.child; l !== null; ) {
        var e = t, a = l, u = a.flags;
        switch (a.tag) {
          case 22:
            ou(e, a), u & 2048 && qc(
              a.alternate,
              a
            );
            break;
          case 24:
            ou(e, a), u & 2048 && Yc(a.alternate, a);
            break;
          default:
            ou(e, a);
        }
        l = l.sibling;
      }
  }
  var su = 8192;
  function Sa(t, l, e) {
    if (t.subtreeFlags & su)
      for (t = t.child; t !== null; )
        Tr(
          t,
          l,
          e
        ), t = t.sibling;
  }
  function Tr(t, l, e) {
    switch (t.tag) {
      case 26:
        Sa(
          t,
          l,
          e
        ), t.flags & su && t.memoizedState !== null && Em(
          e,
          Ul,
          t.memoizedState,
          t.memoizedProps
        );
        break;
      case 5:
        Sa(
          t,
          l,
          e
        );
        break;
      case 3:
      case 4:
        var a = Ul;
        Ul = qn(t.stateNode.containerInfo), Sa(
          t,
          l,
          e
        ), Ul = a;
        break;
      case 22:
        t.memoizedState === null && (a = t.alternate, a !== null && a.memoizedState !== null ? (a = su, su = 16777216, Sa(
          t,
          l,
          e
        ), su = a) : Sa(
          t,
          l,
          e
        ));
        break;
      default:
        Sa(
          t,
          l,
          e
        );
    }
  }
  function Ar(t) {
    var l = t.alternate;
    if (l !== null && (t = l.child, t !== null)) {
      l.child = null;
      do
        l = t.sibling, t.sibling = null, t = l;
      while (t !== null);
    }
  }
  function ru(t) {
    var l = t.deletions;
    if ((t.flags & 16) !== 0) {
      if (l !== null)
        for (var e = 0; e < l.length; e++) {
          var a = l[e];
          Qt = a, Mr(
            a,
            t
          );
        }
      Ar(t);
    }
    if (t.subtreeFlags & 10256)
      for (t = t.child; t !== null; )
        Er(t), t = t.sibling;
  }
  function Er(t) {
    switch (t.tag) {
      case 0:
      case 11:
      case 15:
        ru(t), t.flags & 2048 && de(9, t, t.return);
        break;
      case 3:
        ru(t);
        break;
      case 12:
        ru(t);
        break;
      case 22:
        var l = t.stateNode;
        t.memoizedState !== null && l._visibility & 2 && (t.return === null || t.return.tag !== 13) ? (l._visibility &= -3, An(t)) : ru(t);
        break;
      default:
        ru(t);
    }
  }
  function An(t) {
    var l = t.deletions;
    if ((t.flags & 16) !== 0) {
      if (l !== null)
        for (var e = 0; e < l.length; e++) {
          var a = l[e];
          Qt = a, Mr(
            a,
            t
          );
        }
      Ar(t);
    }
    for (t = t.child; t !== null; ) {
      switch (l = t, l.tag) {
        case 0:
        case 11:
        case 15:
          de(8, l, l.return), An(l);
          break;
        case 22:
          e = l.stateNode, e._visibility & 2 && (e._visibility &= -3, An(l));
          break;
        default:
          An(l);
      }
      t = t.sibling;
    }
  }
  function Mr(t, l) {
    for (; Qt !== null; ) {
      var e = Qt;
      switch (e.tag) {
        case 0:
        case 11:
        case 15:
          de(8, e, l);
          break;
        case 23:
        case 22:
          if (e.memoizedState !== null && e.memoizedState.cachePool !== null) {
            var a = e.memoizedState.cachePool.pool;
            a != null && a.refCount++;
          }
          break;
        case 24:
          ka(e.memoizedState.cache);
      }
      if (a = e.child, a !== null) a.return = e, Qt = a;
      else
        t: for (e = t; Qt !== null; ) {
          a = Qt;
          var u = a.sibling, n = a.return;
          if (vr(a), a === e) {
            Qt = null;
            break t;
          }
          if (u !== null) {
            u.return = n, Qt = u;
            break t;
          }
          Qt = n;
        }
    }
  }
  var X0 = {
    getCacheForType: function(t) {
      var l = Vt(Ht), e = l.data.get(t);
      return e === void 0 && (e = t(), l.data.set(t, e)), e;
    },
    cacheSignal: function() {
      return Vt(Ht).controller.signal;
    }
  }, Q0 = typeof WeakMap == "function" ? WeakMap : Map, mt = 0, At = null, ut = null, it = 0, bt = 0, ml = null, ye = !1, pa = !1, Gc = !1, Fl = 0, Ut = 0, me = 0, Le = 0, Xc = 0, hl = 0, _a = 0, du = null, nl = null, Qc = !1, En = 0, Or = 0, Mn = 1 / 0, On = null, he = null, qt = 0, ve = null, za = null, Il = 0, Zc = 0, Lc = null, Dr = null, yu = 0, Vc = null;
  function vl() {
    return (mt & 2) !== 0 && it !== 0 ? it & -it : E.T !== null ? $c() : Lf();
  }
  function Ur() {
    if (hl === 0)
      if ((it & 536870912) === 0 || ft) {
        var t = xu;
        xu <<= 1, (xu & 3932160) === 0 && (xu = 262144), hl = t;
      } else hl = 536870912;
    return t = dl.current, t !== null && (t.flags |= 32), hl;
  }
  function il(t, l, e) {
    (t === At && (bt === 2 || bt === 9) || t.cancelPendingCommit !== null) && (Ta(t, 0), ge(
      t,
      it,
      hl,
      !1
    )), xa(t, e), ((mt & 2) === 0 || t !== At) && (t === At && ((mt & 2) === 0 && (Le |= e), Ut === 4 && ge(
      t,
      it,
      hl,
      !1
    )), xl(t));
  }
  function Rr(t, l, e) {
    if ((mt & 6) !== 0) throw Error(o(327));
    var a = !e && (l & 127) === 0 && (l & t.expiredLanes) === 0 || Ha(t, l), u = a ? V0(t, l) : Jc(t, l, !0), n = a;
    do {
      if (u === 0) {
        pa && !a && ge(t, l, 0, !1);
        break;
      } else {
        if (e = t.current.alternate, n && !Z0(e)) {
          u = Jc(t, l, !1), n = !1;
          continue;
        }
        if (u === 2) {
          if (n = l, t.errorRecoveryDisabledLanes & n)
            var i = 0;
          else
            i = t.pendingLanes & -536870913, i = i !== 0 ? i : i & 536870912 ? 536870912 : 0;
          if (i !== 0) {
            l = i;
            t: {
              var f = t;
              u = du;
              var s = f.current.memoizedState.isDehydrated;
              if (s && (Ta(f, i).flags |= 256), i = Jc(
                f,
                i,
                !1
              ), i !== 2) {
                if (Gc && !s) {
                  f.errorRecoveryDisabledLanes |= n, Le |= n, u = 4;
                  break t;
                }
                n = nl, nl = u, n !== null && (nl === null ? nl = n : nl.push.apply(
                  nl,
                  n
                ));
              }
              u = i;
            }
            if (n = !1, u !== 2) continue;
          }
        }
        if (u === 1) {
          Ta(t, 0), ge(t, l, 0, !0);
          break;
        }
        t: {
          switch (a = t, n = u, n) {
            case 0:
            case 1:
              throw Error(o(345));
            case 4:
              if ((l & 4194048) !== l) break;
            case 6:
              ge(
                a,
                l,
                hl,
                !ye
              );
              break t;
            case 2:
              nl = null;
              break;
            case 3:
            case 5:
              break;
            default:
              throw Error(o(329));
          }
          if ((l & 62914560) === l && (u = En + 300 - cl(), 10 < u)) {
            if (ge(
              a,
              l,
              hl,
              !ye
            ), ju(a, 0, !0) !== 0) break t;
            Il = l, a.timeoutHandle = cd(
              Nr.bind(
                null,
                a,
                e,
                nl,
                On,
                Qc,
                l,
                hl,
                Le,
                _a,
                ye,
                n,
                "Throttled",
                -0,
                0
              ),
              u
            );
            break t;
          }
          Nr(
            a,
            e,
            nl,
            On,
            Qc,
            l,
            hl,
            Le,
            _a,
            ye,
            n,
            null,
            -0,
            0
          );
        }
      }
      break;
    } while (!0);
    xl(t);
  }
  function Nr(t, l, e, a, u, n, i, f, s, b, A, O, S, p) {
    if (t.timeoutHandle = -1, O = l.subtreeFlags, O & 8192 || (O & 16785408) === 16785408) {
      O = {
        stylesheets: null,
        count: 0,
        imgCount: 0,
        imgBytes: 0,
        suspenseyImages: [],
        waitingForImages: !0,
        waitingForViewTransition: !1,
        unsuspend: ql
      }, Tr(
        l,
        n,
        O
      );
      var j = (n & 62914560) === n ? En - cl() : (n & 4194048) === n ? Or - cl() : 0;
      if (j = Mm(
        O,
        j
      ), j !== null) {
        Il = n, t.cancelPendingCommit = j(
          Gr.bind(
            null,
            t,
            l,
            n,
            e,
            a,
            u,
            i,
            f,
            s,
            A,
            O,
            null,
            S,
            p
          )
        ), ge(t, n, i, !b);
        return;
      }
    }
    Gr(
      t,
      l,
      n,
      e,
      a,
      u,
      i,
      f,
      s
    );
  }
  function Z0(t) {
    for (var l = t; ; ) {
      var e = l.tag;
      if ((e === 0 || e === 11 || e === 15) && l.flags & 16384 && (e = l.updateQueue, e !== null && (e = e.stores, e !== null)))
        for (var a = 0; a < e.length; a++) {
          var u = e[a], n = u.getSnapshot;
          u = u.value;
          try {
            if (!sl(n(), u)) return !1;
          } catch {
            return !1;
          }
        }
      if (e = l.child, l.subtreeFlags & 16384 && e !== null)
        e.return = l, l = e;
      else {
        if (l === t) break;
        for (; l.sibling === null; ) {
          if (l.return === null || l.return === t) return !0;
          l = l.return;
        }
        l.sibling.return = l.return, l = l.sibling;
      }
    }
    return !0;
  }
  function ge(t, l, e, a) {
    l &= ~Xc, l &= ~Le, t.suspendedLanes |= l, t.pingedLanes &= ~l, a && (t.warmLanes |= l), a = t.expirationTimes;
    for (var u = l; 0 < u; ) {
      var n = 31 - ol(u), i = 1 << n;
      a[n] = -1, u &= ~i;
    }
    e !== 0 && Xf(t, e, l);
  }
  function Dn() {
    return (mt & 6) === 0 ? (mu(0), !1) : !0;
  }
  function Kc() {
    if (ut !== null) {
      if (bt === 0)
        var t = ut.return;
      else
        t = ut, Ql = xe = null, cc(t), ya = null, $a = 0, t = ut;
      for (; t !== null; )
        fr(t.alternate, t), t = t.return;
      ut = null;
    }
  }
  function Ta(t, l) {
    var e = t.timeoutHandle;
    e !== -1 && (t.timeoutHandle = -1, fm(e)), e = t.cancelPendingCommit, e !== null && (t.cancelPendingCommit = null, e()), Il = 0, Kc(), At = t, ut = e = Gl(t.current, null), it = l, bt = 0, ml = null, ye = !1, pa = Ha(t, l), Gc = !1, _a = hl = Xc = Le = me = Ut = 0, nl = du = null, Qc = !1, (l & 8) !== 0 && (l |= l & 32);
    var a = t.entangledLanes;
    if (a !== 0)
      for (t = t.entanglements, a &= l; 0 < a; ) {
        var u = 31 - ol(a), n = 1 << u;
        l |= t[u], a &= ~n;
      }
    return Fl = l, ku(), e;
  }
  function Cr(t, l) {
    P = null, E.H = uu, l === da || l === en ? (l = ko(), bt = 3) : l === Wi ? (l = ko(), bt = 4) : bt = l === Tc ? 8 : l !== null && typeof l == "object" && typeof l.then == "function" ? 6 : 1, ml = l, ut === null && (Ut = 1, gn(
      t,
      pl(l, t.current)
    ));
  }
  function Hr() {
    var t = dl.current;
    return t === null ? !0 : (it & 4194048) === it ? Al === null : (it & 62914560) === it || (it & 536870912) !== 0 ? t === Al : !1;
  }
  function xr() {
    var t = E.H;
    return E.H = uu, t === null ? uu : t;
  }
  function Br() {
    var t = E.A;
    return E.A = X0, t;
  }
  function Un() {
    Ut = 4, ye || (it & 4194048) !== it && dl.current !== null || (pa = !0), (me & 134217727) === 0 && (Le & 134217727) === 0 || At === null || ge(
      At,
      it,
      hl,
      !1
    );
  }
  function Jc(t, l, e) {
    var a = mt;
    mt |= 2;
    var u = xr(), n = Br();
    (At !== t || it !== l) && (On = null, Ta(t, l)), l = !1;
    var i = Ut;
    t: do
      try {
        if (bt !== 0 && ut !== null) {
          var f = ut, s = ml;
          switch (bt) {
            case 8:
              Kc(), i = 6;
              break t;
            case 3:
            case 2:
            case 9:
            case 6:
              dl.current === null && (l = !0);
              var b = bt;
              if (bt = 0, ml = null, Aa(t, f, s, b), e && pa) {
                i = 0;
                break t;
              }
              break;
            default:
              b = bt, bt = 0, ml = null, Aa(t, f, s, b);
          }
        }
        L0(), i = Ut;
        break;
      } catch (A) {
        Cr(t, A);
      }
    while (!0);
    return l && t.shellSuspendCounter++, Ql = xe = null, mt = a, E.H = u, E.A = n, ut === null && (At = null, it = 0, ku()), i;
  }
  function L0() {
    for (; ut !== null; ) jr(ut);
  }
  function V0(t, l) {
    var e = mt;
    mt |= 2;
    var a = xr(), u = Br();
    At !== t || it !== l ? (On = null, Mn = cl() + 500, Ta(t, l)) : pa = Ha(
      t,
      l
    );
    t: do
      try {
        if (bt !== 0 && ut !== null) {
          l = ut;
          var n = ml;
          l: switch (bt) {
            case 1:
              bt = 0, ml = null, Aa(t, l, n, 1);
              break;
            case 2:
            case 9:
              if (Jo(n)) {
                bt = 0, ml = null, qr(l);
                break;
              }
              l = function() {
                bt !== 2 && bt !== 9 || At !== t || (bt = 7), xl(t);
              }, n.then(l, l);
              break t;
            case 3:
              bt = 7;
              break t;
            case 4:
              bt = 5;
              break t;
            case 7:
              Jo(n) ? (bt = 0, ml = null, qr(l)) : (bt = 0, ml = null, Aa(t, l, n, 7));
              break;
            case 5:
              var i = null;
              switch (ut.tag) {
                case 26:
                  i = ut.memoizedState;
                case 5:
                case 27:
                  var f = ut;
                  if (i ? zd(i) : f.stateNode.complete) {
                    bt = 0, ml = null;
                    var s = f.sibling;
                    if (s !== null) ut = s;
                    else {
                      var b = f.return;
                      b !== null ? (ut = b, Rn(b)) : ut = null;
                    }
                    break l;
                  }
              }
              bt = 0, ml = null, Aa(t, l, n, 5);
              break;
            case 6:
              bt = 0, ml = null, Aa(t, l, n, 6);
              break;
            case 8:
              Kc(), Ut = 6;
              break t;
            default:
              throw Error(o(462));
          }
        }
        K0();
        break;
      } catch (A) {
        Cr(t, A);
      }
    while (!0);
    return Ql = xe = null, E.H = a, E.A = u, mt = e, ut !== null ? 0 : (At = null, it = 0, ku(), Ut);
  }
  function K0() {
    for (; ut !== null && !my(); )
      jr(ut);
  }
  function jr(t) {
    var l = ir(t.alternate, t, Fl);
    t.memoizedProps = t.pendingProps, l === null ? Rn(t) : ut = l;
  }
  function qr(t) {
    var l = t, e = l.alternate;
    switch (l.tag) {
      case 15:
      case 0:
        l = tr(
          e,
          l,
          l.pendingProps,
          l.type,
          void 0,
          it
        );
        break;
      case 11:
        l = tr(
          e,
          l,
          l.pendingProps,
          l.type.render,
          l.ref,
          it
        );
        break;
      case 5:
        cc(l);
      default:
        fr(e, l), l = ut = Bo(l, Fl), l = ir(e, l, Fl);
    }
    t.memoizedProps = t.pendingProps, l === null ? Rn(t) : ut = l;
  }
  function Aa(t, l, e, a) {
    Ql = xe = null, cc(l), ya = null, $a = 0;
    var u = l.return;
    try {
      if (H0(
        t,
        u,
        l,
        e,
        it
      )) {
        Ut = 1, gn(
          t,
          pl(e, t.current)
        ), ut = null;
        return;
      }
    } catch (n) {
      if (u !== null) throw ut = u, n;
      Ut = 1, gn(
        t,
        pl(e, t.current)
      ), ut = null;
      return;
    }
    l.flags & 32768 ? (ft || a === 1 ? t = !0 : pa || (it & 536870912) !== 0 ? t = !1 : (ye = t = !0, (a === 2 || a === 9 || a === 3 || a === 6) && (a = dl.current, a !== null && a.tag === 13 && (a.flags |= 16384))), Yr(l, t)) : Rn(l);
  }
  function Rn(t) {
    var l = t;
    do {
      if ((l.flags & 32768) !== 0) {
        Yr(
          l,
          ye
        );
        return;
      }
      t = l.return;
      var e = j0(
        l.alternate,
        l,
        Fl
      );
      if (e !== null) {
        ut = e;
        return;
      }
      if (l = l.sibling, l !== null) {
        ut = l;
        return;
      }
      ut = l = t;
    } while (l !== null);
    Ut === 0 && (Ut = 5);
  }
  function Yr(t, l) {
    do {
      var e = q0(t.alternate, t);
      if (e !== null) {
        e.flags &= 32767, ut = e;
        return;
      }
      if (e = t.return, e !== null && (e.flags |= 32768, e.subtreeFlags = 0, e.deletions = null), !l && (t = t.sibling, t !== null)) {
        ut = t;
        return;
      }
      ut = t = e;
    } while (t !== null);
    Ut = 6, ut = null;
  }
  function Gr(t, l, e, a, u, n, i, f, s) {
    t.cancelPendingCommit = null;
    do
      Nn();
    while (qt !== 0);
    if ((mt & 6) !== 0) throw Error(o(327));
    if (l !== null) {
      if (l === t.current) throw Error(o(177));
      if (n = l.lanes | l.childLanes, n |= xi, Ay(
        t,
        e,
        n,
        i,
        f,
        s
      ), t === At && (ut = At = null, it = 0), za = l, ve = t, Il = e, Zc = n, Lc = u, Dr = a, (l.subtreeFlags & 10256) !== 0 || (l.flags & 10256) !== 0 ? (t.callbackNode = null, t.callbackPriority = 0, W0(Cu, function() {
        return Vr(), null;
      })) : (t.callbackNode = null, t.callbackPriority = 0), a = (l.flags & 13878) !== 0, (l.subtreeFlags & 13878) !== 0 || a) {
        a = E.T, E.T = null, u = x.p, x.p = 2, i = mt, mt |= 4;
        try {
          Y0(t, l, e);
        } finally {
          mt = i, x.p = u, E.T = a;
        }
      }
      qt = 1, Xr(), Qr(), Zr();
    }
  }
  function Xr() {
    if (qt === 1) {
      qt = 0;
      var t = ve, l = za, e = (l.flags & 13878) !== 0;
      if ((l.subtreeFlags & 13878) !== 0 || e) {
        e = E.T, E.T = null;
        var a = x.p;
        x.p = 2;
        var u = mt;
        mt |= 4;
        try {
          pr(l, t);
          var n = uf, i = Mo(t.containerInfo), f = n.focusedElem, s = n.selectionRange;
          if (i !== f && f && f.ownerDocument && Eo(
            f.ownerDocument.documentElement,
            f
          )) {
            if (s !== null && Ui(f)) {
              var b = s.start, A = s.end;
              if (A === void 0 && (A = b), "selectionStart" in f)
                f.selectionStart = b, f.selectionEnd = Math.min(
                  A,
                  f.value.length
                );
              else {
                var O = f.ownerDocument || document, S = O && O.defaultView || window;
                if (S.getSelection) {
                  var p = S.getSelection(), j = f.textContent.length, J = Math.min(s.start, j), Tt = s.end === void 0 ? J : Math.min(s.end, j);
                  !p.extend && J > Tt && (i = Tt, Tt = J, J = i);
                  var m = Ao(
                    f,
                    J
                  ), r = Ao(
                    f,
                    Tt
                  );
                  if (m && r && (p.rangeCount !== 1 || p.anchorNode !== m.node || p.anchorOffset !== m.offset || p.focusNode !== r.node || p.focusOffset !== r.offset)) {
                    var g = O.createRange();
                    g.setStart(m.node, m.offset), p.removeAllRanges(), J > Tt ? (p.addRange(g), p.extend(r.node, r.offset)) : (g.setEnd(r.node, r.offset), p.addRange(g));
                  }
                }
              }
            }
            for (O = [], p = f; p = p.parentNode; )
              p.nodeType === 1 && O.push({
                element: p,
                left: p.scrollLeft,
                top: p.scrollTop
              });
            for (typeof f.focus == "function" && f.focus(), f = 0; f < O.length; f++) {
              var M = O[f];
              M.element.scrollLeft = M.left, M.element.scrollTop = M.top;
            }
          }
          Ln = !!af, uf = af = null;
        } finally {
          mt = u, x.p = a, E.T = e;
        }
      }
      t.current = l, qt = 2;
    }
  }
  function Qr() {
    if (qt === 2) {
      qt = 0;
      var t = ve, l = za, e = (l.flags & 8772) !== 0;
      if ((l.subtreeFlags & 8772) !== 0 || e) {
        e = E.T, E.T = null;
        var a = x.p;
        x.p = 2;
        var u = mt;
        mt |= 4;
        try {
          hr(t, l.alternate, l);
        } finally {
          mt = u, x.p = a, E.T = e;
        }
      }
      qt = 3;
    }
  }
  function Zr() {
    if (qt === 4 || qt === 3) {
      qt = 0, hy();
      var t = ve, l = za, e = Il, a = Dr;
      (l.subtreeFlags & 10256) !== 0 || (l.flags & 10256) !== 0 ? qt = 5 : (qt = 0, za = ve = null, Lr(t, t.pendingLanes));
      var u = t.pendingLanes;
      if (u === 0 && (he = null), si(e), l = l.stateNode, fl && typeof fl.onCommitFiberRoot == "function")
        try {
          fl.onCommitFiberRoot(
            Ca,
            l,
            void 0,
            (l.current.flags & 128) === 128
          );
        } catch {
        }
      if (a !== null) {
        l = E.T, u = x.p, x.p = 2, E.T = null;
        try {
          for (var n = t.onRecoverableError, i = 0; i < a.length; i++) {
            var f = a[i];
            n(f.value, {
              componentStack: f.stack
            });
          }
        } finally {
          E.T = l, x.p = u;
        }
      }
      (Il & 3) !== 0 && Nn(), xl(t), u = t.pendingLanes, (e & 261930) !== 0 && (u & 42) !== 0 ? t === Vc ? yu++ : (yu = 0, Vc = t) : yu = 0, mu(0);
    }
  }
  function Lr(t, l) {
    (t.pooledCacheLanes &= l) === 0 && (l = t.pooledCache, l != null && (t.pooledCache = null, ka(l)));
  }
  function Nn() {
    return Xr(), Qr(), Zr(), Vr();
  }
  function Vr() {
    if (qt !== 5) return !1;
    var t = ve, l = Zc;
    Zc = 0;
    var e = si(Il), a = E.T, u = x.p;
    try {
      x.p = 32 > e ? 32 : e, E.T = null, e = Lc, Lc = null;
      var n = ve, i = Il;
      if (qt = 0, za = ve = null, Il = 0, (mt & 6) !== 0) throw Error(o(331));
      var f = mt;
      if (mt |= 4, Er(n.current), zr(
        n,
        n.current,
        i,
        e
      ), mt = f, mu(0, !1), fl && typeof fl.onPostCommitFiberRoot == "function")
        try {
          fl.onPostCommitFiberRoot(Ca, n);
        } catch {
        }
      return !0;
    } finally {
      x.p = u, E.T = a, Lr(t, l);
    }
  }
  function Kr(t, l, e) {
    l = pl(e, l), l = zc(t.stateNode, l, 2), t = oe(t, l, 2), t !== null && (xa(t, 2), xl(t));
  }
  function St(t, l, e) {
    if (t.tag === 3)
      Kr(t, t, e);
    else
      for (; l !== null; ) {
        if (l.tag === 3) {
          Kr(
            l,
            t,
            e
          );
          break;
        } else if (l.tag === 1) {
          var a = l.stateNode;
          if (typeof l.type.getDerivedStateFromError == "function" || typeof a.componentDidCatch == "function" && (he === null || !he.has(a))) {
            t = pl(e, t), e = Js(2), a = oe(l, e, 2), a !== null && (ws(
              e,
              a,
              l,
              t
            ), xa(a, 2), xl(a));
            break;
          }
        }
        l = l.return;
      }
  }
  function wc(t, l, e) {
    var a = t.pingCache;
    if (a === null) {
      a = t.pingCache = new Q0();
      var u = /* @__PURE__ */ new Set();
      a.set(l, u);
    } else
      u = a.get(l), u === void 0 && (u = /* @__PURE__ */ new Set(), a.set(l, u));
    u.has(e) || (Gc = !0, u.add(e), t = J0.bind(null, t, l, e), l.then(t, t));
  }
  function J0(t, l, e) {
    var a = t.pingCache;
    a !== null && a.delete(l), t.pingedLanes |= t.suspendedLanes & e, t.warmLanes &= ~e, At === t && (it & e) === e && (Ut === 4 || Ut === 3 && (it & 62914560) === it && 300 > cl() - En ? (mt & 2) === 0 && Ta(t, 0) : Xc |= e, _a === it && (_a = 0)), xl(t);
  }
  function Jr(t, l) {
    l === 0 && (l = Gf()), t = Ne(t, l), t !== null && (xa(t, l), xl(t));
  }
  function w0(t) {
    var l = t.memoizedState, e = 0;
    l !== null && (e = l.retryLane), Jr(t, e);
  }
  function k0(t, l) {
    var e = 0;
    switch (t.tag) {
      case 31:
      case 13:
        var a = t.stateNode, u = t.memoizedState;
        u !== null && (e = u.retryLane);
        break;
      case 19:
        a = t.stateNode;
        break;
      case 22:
        a = t.stateNode._retryCache;
        break;
      default:
        throw Error(o(314));
    }
    a !== null && a.delete(l), Jr(t, e);
  }
  function W0(t, l) {
    return ii(t, l);
  }
  var Cn = null, Ea = null, kc = !1, Hn = !1, Wc = !1, be = 0;
  function xl(t) {
    t !== Ea && t.next === null && (Ea === null ? Cn = Ea = t : Ea = Ea.next = t), Hn = !0, kc || (kc = !0, F0());
  }
  function mu(t, l) {
    if (!Wc && Hn) {
      Wc = !0;
      do
        for (var e = !1, a = Cn; a !== null; ) {
          if (t !== 0) {
            var u = a.pendingLanes;
            if (u === 0) var n = 0;
            else {
              var i = a.suspendedLanes, f = a.pingedLanes;
              n = (1 << 31 - ol(42 | t) + 1) - 1, n &= u & ~(i & ~f), n = n & 201326741 ? n & 201326741 | 1 : n ? n | 2 : 0;
            }
            n !== 0 && (e = !0, $r(a, n));
          } else
            n = it, n = ju(
              a,
              a === At ? n : 0,
              a.cancelPendingCommit !== null || a.timeoutHandle !== -1
            ), (n & 3) === 0 || Ha(a, n) || (e = !0, $r(a, n));
          a = a.next;
        }
      while (e);
      Wc = !1;
    }
  }
  function $0() {
    wr();
  }
  function wr() {
    Hn = kc = !1;
    var t = 0;
    be !== 0 && cm() && (t = be);
    for (var l = cl(), e = null, a = Cn; a !== null; ) {
      var u = a.next, n = kr(a, l);
      n === 0 ? (a.next = null, e === null ? Cn = u : e.next = u, u === null && (Ea = e)) : (e = a, (t !== 0 || (n & 3) !== 0) && (Hn = !0)), a = u;
    }
    qt !== 0 && qt !== 5 || mu(t), be !== 0 && (be = 0);
  }
  function kr(t, l) {
    for (var e = t.suspendedLanes, a = t.pingedLanes, u = t.expirationTimes, n = t.pendingLanes & -62914561; 0 < n; ) {
      var i = 31 - ol(n), f = 1 << i, s = u[i];
      s === -1 ? ((f & e) === 0 || (f & a) !== 0) && (u[i] = Ty(f, l)) : s <= l && (t.expiredLanes |= f), n &= ~f;
    }
    if (l = At, e = it, e = ju(
      t,
      t === l ? e : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), a = t.callbackNode, e === 0 || t === l && (bt === 2 || bt === 9) || t.cancelPendingCommit !== null)
      return a !== null && a !== null && ci(a), t.callbackNode = null, t.callbackPriority = 0;
    if ((e & 3) === 0 || Ha(t, e)) {
      if (l = e & -e, l === t.callbackPriority) return l;
      switch (a !== null && ci(a), si(e)) {
        case 2:
        case 8:
          e = qf;
          break;
        case 32:
          e = Cu;
          break;
        case 268435456:
          e = Yf;
          break;
        default:
          e = Cu;
      }
      return a = Wr.bind(null, t), e = ii(e, a), t.callbackPriority = l, t.callbackNode = e, l;
    }
    return a !== null && a !== null && ci(a), t.callbackPriority = 2, t.callbackNode = null, 2;
  }
  function Wr(t, l) {
    if (qt !== 0 && qt !== 5)
      return t.callbackNode = null, t.callbackPriority = 0, null;
    var e = t.callbackNode;
    if (Nn() && t.callbackNode !== e)
      return null;
    var a = it;
    return a = ju(
      t,
      t === At ? a : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), a === 0 ? null : (Rr(t, a, l), kr(t, cl()), t.callbackNode != null && t.callbackNode === e ? Wr.bind(null, t) : null);
  }
  function $r(t, l) {
    if (Nn()) return null;
    Rr(t, l, !0);
  }
  function F0() {
    om(function() {
      (mt & 6) !== 0 ? ii(
        jf,
        $0
      ) : wr();
    });
  }
  function $c() {
    if (be === 0) {
      var t = sa;
      t === 0 && (t = Hu, Hu <<= 1, (Hu & 261888) === 0 && (Hu = 256)), be = t;
    }
    return be;
  }
  function Fr(t) {
    return t == null || typeof t == "symbol" || typeof t == "boolean" ? null : typeof t == "function" ? t : Xu("" + t);
  }
  function Ir(t, l) {
    var e = l.ownerDocument.createElement("input");
    return e.name = l.name, e.value = l.value, t.id && e.setAttribute("form", t.id), l.parentNode.insertBefore(e, l), t = new FormData(t), e.parentNode.removeChild(e), t;
  }
  function I0(t, l, e, a, u) {
    if (l === "submit" && e && e.stateNode === u) {
      var n = Fr(
        (u[tl] || null).action
      ), i = a.submitter;
      i && (l = (l = i[tl] || null) ? Fr(l.formAction) : i.getAttribute("formAction"), l !== null && (n = l, i = null));
      var f = new Vu(
        "action",
        "action",
        null,
        a,
        u
      );
      t.push({
        event: f,
        listeners: [
          {
            instance: null,
            listener: function() {
              if (a.defaultPrevented) {
                if (be !== 0) {
                  var s = i ? Ir(u, i) : new FormData(u);
                  vc(
                    e,
                    {
                      pending: !0,
                      data: s,
                      method: u.method,
                      action: n
                    },
                    null,
                    s
                  );
                }
              } else
                typeof n == "function" && (f.preventDefault(), s = i ? Ir(u, i) : new FormData(u), vc(
                  e,
                  {
                    pending: !0,
                    data: s,
                    method: u.method,
                    action: n
                  },
                  n,
                  s
                ));
            },
            currentTarget: u
          }
        ]
      });
    }
  }
  for (var Fc = 0; Fc < Hi.length; Fc++) {
    var Ic = Hi[Fc], P0 = Ic.toLowerCase(), tm = Ic[0].toUpperCase() + Ic.slice(1);
    Dl(
      P0,
      "on" + tm
    );
  }
  Dl(Uo, "onAnimationEnd"), Dl(Ro, "onAnimationIteration"), Dl(No, "onAnimationStart"), Dl("dblclick", "onDoubleClick"), Dl("focusin", "onFocus"), Dl("focusout", "onBlur"), Dl(v0, "onTransitionRun"), Dl(g0, "onTransitionStart"), Dl(b0, "onTransitionCancel"), Dl(Co, "onTransitionEnd"), $e("onMouseEnter", ["mouseout", "mouseover"]), $e("onMouseLeave", ["mouseout", "mouseover"]), $e("onPointerEnter", ["pointerout", "pointerover"]), $e("onPointerLeave", ["pointerout", "pointerover"]), Oe(
    "onChange",
    "change click focusin focusout input keydown keyup selectionchange".split(" ")
  ), Oe(
    "onSelect",
    "focusout contextmenu dragend focusin keydown keyup mousedown mouseup selectionchange".split(
      " "
    )
  ), Oe("onBeforeInput", [
    "compositionend",
    "keypress",
    "textInput",
    "paste"
  ]), Oe(
    "onCompositionEnd",
    "compositionend focusout keydown keypress keyup mousedown".split(" ")
  ), Oe(
    "onCompositionStart",
    "compositionstart focusout keydown keypress keyup mousedown".split(" ")
  ), Oe(
    "onCompositionUpdate",
    "compositionupdate focusout keydown keypress keyup mousedown".split(" ")
  );
  var hu = "abort canplay canplaythrough durationchange emptied encrypted ended error loadeddata loadedmetadata loadstart pause play playing progress ratechange resize seeked seeking stalled suspend timeupdate volumechange waiting".split(
    " "
  ), lm = new Set(
    "beforetoggle cancel close invalid load scroll scrollend toggle".split(" ").concat(hu)
  );
  function Pr(t, l) {
    l = (l & 4) !== 0;
    for (var e = 0; e < t.length; e++) {
      var a = t[e], u = a.event;
      a = a.listeners;
      t: {
        var n = void 0;
        if (l)
          for (var i = a.length - 1; 0 <= i; i--) {
            var f = a[i], s = f.instance, b = f.currentTarget;
            if (f = f.listener, s !== n && u.isPropagationStopped())
              break t;
            n = f, u.currentTarget = b;
            try {
              n(u);
            } catch (A) {
              wu(A);
            }
            u.currentTarget = null, n = s;
          }
        else
          for (i = 0; i < a.length; i++) {
            if (f = a[i], s = f.instance, b = f.currentTarget, f = f.listener, s !== n && u.isPropagationStopped())
              break t;
            n = f, u.currentTarget = b;
            try {
              n(u);
            } catch (A) {
              wu(A);
            }
            u.currentTarget = null, n = s;
          }
      }
    }
  }
  function nt(t, l) {
    var e = l[ri];
    e === void 0 && (e = l[ri] = /* @__PURE__ */ new Set());
    var a = t + "__bubble";
    e.has(a) || (td(l, t, 2, !1), e.add(a));
  }
  function Pc(t, l, e) {
    var a = 0;
    l && (a |= 4), td(
      e,
      t,
      a,
      l
    );
  }
  var xn = "_reactListening" + Math.random().toString(36).slice(2);
  function tf(t) {
    if (!t[xn]) {
      t[xn] = !0, Jf.forEach(function(e) {
        e !== "selectionchange" && (lm.has(e) || Pc(e, !1, t), Pc(e, !0, t));
      });
      var l = t.nodeType === 9 ? t : t.ownerDocument;
      l === null || l[xn] || (l[xn] = !0, Pc("selectionchange", !1, l));
    }
  }
  function td(t, l, e, a) {
    switch (Ud(l)) {
      case 2:
        var u = Um;
        break;
      case 8:
        u = Rm;
        break;
      default:
        u = vf;
    }
    e = u.bind(
      null,
      l,
      e,
      t
    ), u = void 0, !pi || l !== "touchstart" && l !== "touchmove" && l !== "wheel" || (u = !0), a ? u !== void 0 ? t.addEventListener(l, e, {
      capture: !0,
      passive: u
    }) : t.addEventListener(l, e, !0) : u !== void 0 ? t.addEventListener(l, e, {
      passive: u
    }) : t.addEventListener(l, e, !1);
  }
  function lf(t, l, e, a, u) {
    var n = a;
    if ((l & 1) === 0 && (l & 2) === 0 && a !== null)
      t: for (; ; ) {
        if (a === null) return;
        var i = a.tag;
        if (i === 3 || i === 4) {
          var f = a.stateNode.containerInfo;
          if (f === u) break;
          if (i === 4)
            for (i = a.return; i !== null; ) {
              var s = i.tag;
              if ((s === 3 || s === 4) && i.stateNode.containerInfo === u)
                return;
              i = i.return;
            }
          for (; f !== null; ) {
            if (i = we(f), i === null) return;
            if (s = i.tag, s === 5 || s === 6 || s === 26 || s === 27) {
              a = n = i;
              continue t;
            }
            f = f.parentNode;
          }
        }
        a = a.return;
      }
    uo(function() {
      var b = n, A = bi(e), O = [];
      t: {
        var S = Ho.get(t);
        if (S !== void 0) {
          var p = Vu, j = t;
          switch (t) {
            case "keypress":
              if (Zu(e) === 0) break t;
            case "keydown":
            case "keyup":
              p = ky;
              break;
            case "focusin":
              j = "focus", p = Ai;
              break;
            case "focusout":
              j = "blur", p = Ai;
              break;
            case "beforeblur":
            case "afterblur":
              p = Ai;
              break;
            case "click":
              if (e.button === 2) break t;
            case "auxclick":
            case "dblclick":
            case "mousedown":
            case "mousemove":
            case "mouseup":
            case "mouseout":
            case "mouseover":
            case "contextmenu":
              p = co;
              break;
            case "drag":
            case "dragend":
            case "dragenter":
            case "dragexit":
            case "dragleave":
            case "dragover":
            case "dragstart":
            case "drop":
              p = jy;
              break;
            case "touchcancel":
            case "touchend":
            case "touchmove":
            case "touchstart":
              p = Fy;
              break;
            case Uo:
            case Ro:
            case No:
              p = Gy;
              break;
            case Co:
              p = Py;
              break;
            case "scroll":
            case "scrollend":
              p = xy;
              break;
            case "wheel":
              p = l0;
              break;
            case "copy":
            case "cut":
            case "paste":
              p = Qy;
              break;
            case "gotpointercapture":
            case "lostpointercapture":
            case "pointercancel":
            case "pointerdown":
            case "pointermove":
            case "pointerout":
            case "pointerover":
            case "pointerup":
              p = oo;
              break;
            case "toggle":
            case "beforetoggle":
              p = a0;
          }
          var J = (l & 4) !== 0, Tt = !J && (t === "scroll" || t === "scrollend"), m = J ? S !== null ? S + "Capture" : null : S;
          J = [];
          for (var r = b, g; r !== null; ) {
            var M = r;
            if (g = M.stateNode, M = M.tag, M !== 5 && M !== 26 && M !== 27 || g === null || m === null || (M = qa(r, m), M != null && J.push(
              vu(r, M, g)
            )), Tt) break;
            r = r.return;
          }
          0 < J.length && (S = new p(
            S,
            j,
            null,
            e,
            A
          ), O.push({ event: S, listeners: J }));
        }
      }
      if ((l & 7) === 0) {
        t: {
          if (S = t === "mouseover" || t === "pointerover", p = t === "mouseout" || t === "pointerout", S && e !== gi && (j = e.relatedTarget || e.fromElement) && (we(j) || j[Je]))
            break t;
          if ((p || S) && (S = A.window === A ? A : (S = A.ownerDocument) ? S.defaultView || S.parentWindow : window, p ? (j = e.relatedTarget || e.toElement, p = b, j = j ? we(j) : null, j !== null && (Tt = U(j), J = j.tag, j !== Tt || J !== 5 && J !== 27 && J !== 6) && (j = null)) : (p = null, j = b), p !== j)) {
            if (J = co, M = "onMouseLeave", m = "onMouseEnter", r = "mouse", (t === "pointerout" || t === "pointerover") && (J = oo, M = "onPointerLeave", m = "onPointerEnter", r = "pointer"), Tt = p == null ? S : ja(p), g = j == null ? S : ja(j), S = new J(
              M,
              r + "leave",
              p,
              e,
              A
            ), S.target = Tt, S.relatedTarget = g, M = null, we(A) === b && (J = new J(
              m,
              r + "enter",
              j,
              e,
              A
            ), J.target = g, J.relatedTarget = Tt, M = J), Tt = M, p && j)
              l: {
                for (J = em, m = p, r = j, g = 0, M = m; M; M = J(M))
                  g++;
                M = 0;
                for (var V = r; V; V = J(V))
                  M++;
                for (; 0 < g - M; )
                  m = J(m), g--;
                for (; 0 < M - g; )
                  r = J(r), M--;
                for (; g--; ) {
                  if (m === r || r !== null && m === r.alternate) {
                    J = m;
                    break l;
                  }
                  m = J(m), r = J(r);
                }
                J = null;
              }
            else J = null;
            p !== null && ld(
              O,
              S,
              p,
              J,
              !1
            ), j !== null && Tt !== null && ld(
              O,
              Tt,
              j,
              J,
              !0
            );
          }
        }
        t: {
          if (S = b ? ja(b) : window, p = S.nodeName && S.nodeName.toLowerCase(), p === "select" || p === "input" && S.type === "file")
            var st = bo;
          else if (vo(S))
            if (So)
              st = y0;
            else {
              st = r0;
              var Y = s0;
            }
          else
            p = S.nodeName, !p || p.toLowerCase() !== "input" || S.type !== "checkbox" && S.type !== "radio" ? b && vi(b.elementType) && (st = bo) : st = d0;
          if (st && (st = st(t, b))) {
            go(
              O,
              st,
              e,
              A
            );
            break t;
          }
          Y && Y(t, S, b), t === "focusout" && b && S.type === "number" && b.memoizedProps.value != null && hi(S, "number", S.value);
        }
        switch (Y = b ? ja(b) : window, t) {
          case "focusin":
            (vo(Y) || Y.contentEditable === "true") && (ea = Y, Ri = b, Ka = null);
            break;
          case "focusout":
            Ka = Ri = ea = null;
            break;
          case "mousedown":
            Ni = !0;
            break;
          case "contextmenu":
          case "mouseup":
          case "dragend":
            Ni = !1, Oo(O, e, A);
            break;
          case "selectionchange":
            if (h0) break;
          case "keydown":
          case "keyup":
            Oo(O, e, A);
        }
        var tt;
        if (Mi)
          t: {
            switch (t) {
              case "compositionstart":
                var ct = "onCompositionStart";
                break t;
              case "compositionend":
                ct = "onCompositionEnd";
                break t;
              case "compositionupdate":
                ct = "onCompositionUpdate";
                break t;
            }
            ct = void 0;
          }
        else
          la ? mo(t, e) && (ct = "onCompositionEnd") : t === "keydown" && e.keyCode === 229 && (ct = "onCompositionStart");
        ct && (so && e.locale !== "ko" && (la || ct !== "onCompositionStart" ? ct === "onCompositionEnd" && la && (tt = no()) : (ee = A, _i = "value" in ee ? ee.value : ee.textContent, la = !0)), Y = Bn(b, ct), 0 < Y.length && (ct = new fo(
          ct,
          t,
          null,
          e,
          A
        ), O.push({ event: ct, listeners: Y }), tt ? ct.data = tt : (tt = ho(e), tt !== null && (ct.data = tt)))), (tt = n0 ? i0(t, e) : c0(t, e)) && (ct = Bn(b, "onBeforeInput"), 0 < ct.length && (Y = new fo(
          "onBeforeInput",
          "beforeinput",
          null,
          e,
          A
        ), O.push({
          event: Y,
          listeners: ct
        }), Y.data = tt)), I0(
          O,
          t,
          b,
          e,
          A
        );
      }
      Pr(O, l);
    });
  }
  function vu(t, l, e) {
    return {
      instance: t,
      listener: l,
      currentTarget: e
    };
  }
  function Bn(t, l) {
    for (var e = l + "Capture", a = []; t !== null; ) {
      var u = t, n = u.stateNode;
      if (u = u.tag, u !== 5 && u !== 26 && u !== 27 || n === null || (u = qa(t, e), u != null && a.unshift(
        vu(t, u, n)
      ), u = qa(t, l), u != null && a.push(
        vu(t, u, n)
      )), t.tag === 3) return a;
      t = t.return;
    }
    return [];
  }
  function em(t) {
    if (t === null) return null;
    do
      t = t.return;
    while (t && t.tag !== 5 && t.tag !== 27);
    return t || null;
  }
  function ld(t, l, e, a, u) {
    for (var n = l._reactName, i = []; e !== null && e !== a; ) {
      var f = e, s = f.alternate, b = f.stateNode;
      if (f = f.tag, s !== null && s === a) break;
      f !== 5 && f !== 26 && f !== 27 || b === null || (s = b, u ? (b = qa(e, n), b != null && i.unshift(
        vu(e, b, s)
      )) : u || (b = qa(e, n), b != null && i.push(
        vu(e, b, s)
      ))), e = e.return;
    }
    i.length !== 0 && t.push({ event: l, listeners: i });
  }
  var am = /\r\n?/g, um = /\u0000|\uFFFD/g;
  function ed(t) {
    return (typeof t == "string" ? t : "" + t).replace(am, `
`).replace(um, "");
  }
  function ad(t, l) {
    return l = ed(l), ed(t) === l;
  }
  function zt(t, l, e, a, u, n) {
    switch (e) {
      case "children":
        typeof a == "string" ? l === "body" || l === "textarea" && a === "" || Ie(t, a) : (typeof a == "number" || typeof a == "bigint") && l !== "body" && Ie(t, "" + a);
        break;
      case "className":
        Yu(t, "class", a);
        break;
      case "tabIndex":
        Yu(t, "tabindex", a);
        break;
      case "dir":
      case "role":
      case "viewBox":
      case "width":
      case "height":
        Yu(t, e, a);
        break;
      case "style":
        eo(t, a, n);
        break;
      case "data":
        if (l !== "object") {
          Yu(t, "data", a);
          break;
        }
      case "src":
      case "href":
        if (a === "" && (l !== "a" || e !== "href")) {
          t.removeAttribute(e);
          break;
        }
        if (a == null || typeof a == "function" || typeof a == "symbol" || typeof a == "boolean") {
          t.removeAttribute(e);
          break;
        }
        a = Xu("" + a), t.setAttribute(e, a);
        break;
      case "action":
      case "formAction":
        if (typeof a == "function") {
          t.setAttribute(
            e,
            "javascript:throw new Error('A React form was unexpectedly submitted. If you called form.submit() manually, consider using form.requestSubmit() instead. If you\\'re trying to use event.stopPropagation() in a submit event handler, consider also calling event.preventDefault().')"
          );
          break;
        } else
          typeof n == "function" && (e === "formAction" ? (l !== "input" && zt(t, l, "name", u.name, u, null), zt(
            t,
            l,
            "formEncType",
            u.formEncType,
            u,
            null
          ), zt(
            t,
            l,
            "formMethod",
            u.formMethod,
            u,
            null
          ), zt(
            t,
            l,
            "formTarget",
            u.formTarget,
            u,
            null
          )) : (zt(t, l, "encType", u.encType, u, null), zt(t, l, "method", u.method, u, null), zt(t, l, "target", u.target, u, null)));
        if (a == null || typeof a == "symbol" || typeof a == "boolean") {
          t.removeAttribute(e);
          break;
        }
        a = Xu("" + a), t.setAttribute(e, a);
        break;
      case "onClick":
        a != null && (t.onclick = ql);
        break;
      case "onScroll":
        a != null && nt("scroll", t);
        break;
      case "onScrollEnd":
        a != null && nt("scrollend", t);
        break;
      case "dangerouslySetInnerHTML":
        if (a != null) {
          if (typeof a != "object" || !("__html" in a))
            throw Error(o(61));
          if (e = a.__html, e != null) {
            if (u.children != null) throw Error(o(60));
            t.innerHTML = e;
          }
        }
        break;
      case "multiple":
        t.multiple = a && typeof a != "function" && typeof a != "symbol";
        break;
      case "muted":
        t.muted = a && typeof a != "function" && typeof a != "symbol";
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
          t.removeAttribute("xlink:href");
          break;
        }
        e = Xu("" + a), t.setAttributeNS(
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
        a != null && typeof a != "function" && typeof a != "symbol" ? t.setAttribute(e, "" + a) : t.removeAttribute(e);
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
        a && typeof a != "function" && typeof a != "symbol" ? t.setAttribute(e, "") : t.removeAttribute(e);
        break;
      case "capture":
      case "download":
        a === !0 ? t.setAttribute(e, "") : a !== !1 && a != null && typeof a != "function" && typeof a != "symbol" ? t.setAttribute(e, a) : t.removeAttribute(e);
        break;
      case "cols":
      case "rows":
      case "size":
      case "span":
        a != null && typeof a != "function" && typeof a != "symbol" && !isNaN(a) && 1 <= a ? t.setAttribute(e, a) : t.removeAttribute(e);
        break;
      case "rowSpan":
      case "start":
        a == null || typeof a == "function" || typeof a == "symbol" || isNaN(a) ? t.removeAttribute(e) : t.setAttribute(e, a);
        break;
      case "popover":
        nt("beforetoggle", t), nt("toggle", t), qu(t, "popover", a);
        break;
      case "xlinkActuate":
        jl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:actuate",
          a
        );
        break;
      case "xlinkArcrole":
        jl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:arcrole",
          a
        );
        break;
      case "xlinkRole":
        jl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:role",
          a
        );
        break;
      case "xlinkShow":
        jl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:show",
          a
        );
        break;
      case "xlinkTitle":
        jl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:title",
          a
        );
        break;
      case "xlinkType":
        jl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:type",
          a
        );
        break;
      case "xmlBase":
        jl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:base",
          a
        );
        break;
      case "xmlLang":
        jl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:lang",
          a
        );
        break;
      case "xmlSpace":
        jl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:space",
          a
        );
        break;
      case "is":
        qu(t, "is", a);
        break;
      case "innerText":
      case "textContent":
        break;
      default:
        (!(2 < e.length) || e[0] !== "o" && e[0] !== "O" || e[1] !== "n" && e[1] !== "N") && (e = Cy.get(e) || e, qu(t, e, a));
    }
  }
  function ef(t, l, e, a, u, n) {
    switch (e) {
      case "style":
        eo(t, a, n);
        break;
      case "dangerouslySetInnerHTML":
        if (a != null) {
          if (typeof a != "object" || !("__html" in a))
            throw Error(o(61));
          if (e = a.__html, e != null) {
            if (u.children != null) throw Error(o(60));
            t.innerHTML = e;
          }
        }
        break;
      case "children":
        typeof a == "string" ? Ie(t, a) : (typeof a == "number" || typeof a == "bigint") && Ie(t, "" + a);
        break;
      case "onScroll":
        a != null && nt("scroll", t);
        break;
      case "onScrollEnd":
        a != null && nt("scrollend", t);
        break;
      case "onClick":
        a != null && (t.onclick = ql);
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
        if (!wf.hasOwnProperty(e))
          t: {
            if (e[0] === "o" && e[1] === "n" && (u = e.endsWith("Capture"), l = e.slice(2, u ? e.length - 7 : void 0), n = t[tl] || null, n = n != null ? n[e] : null, typeof n == "function" && t.removeEventListener(l, n, u), typeof a == "function")) {
              typeof n != "function" && n !== null && (e in t ? t[e] = null : t.hasAttribute(e) && t.removeAttribute(e)), t.addEventListener(l, a, u);
              break t;
            }
            e in t ? t[e] = a : a === !0 ? t.setAttribute(e, "") : qu(t, e, a);
          }
    }
  }
  function Jt(t, l, e) {
    switch (l) {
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
        nt("error", t), nt("load", t);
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
                  throw Error(o(137, l));
                default:
                  zt(t, l, n, i, e, null);
              }
          }
        u && zt(t, l, "srcSet", e.srcSet, e, null), a && zt(t, l, "src", e.src, e, null);
        return;
      case "input":
        nt("invalid", t);
        var f = n = i = u = null, s = null, b = null;
        for (a in e)
          if (e.hasOwnProperty(a)) {
            var A = e[a];
            if (A != null)
              switch (a) {
                case "name":
                  u = A;
                  break;
                case "type":
                  i = A;
                  break;
                case "checked":
                  s = A;
                  break;
                case "defaultChecked":
                  b = A;
                  break;
                case "value":
                  n = A;
                  break;
                case "defaultValue":
                  f = A;
                  break;
                case "children":
                case "dangerouslySetInnerHTML":
                  if (A != null)
                    throw Error(o(137, l));
                  break;
                default:
                  zt(t, l, a, A, e, null);
              }
          }
        If(
          t,
          n,
          f,
          s,
          b,
          i,
          u,
          !1
        );
        return;
      case "select":
        nt("invalid", t), a = i = n = null;
        for (u in e)
          if (e.hasOwnProperty(u) && (f = e[u], f != null))
            switch (u) {
              case "value":
                n = f;
                break;
              case "defaultValue":
                i = f;
                break;
              case "multiple":
                a = f;
              default:
                zt(t, l, u, f, e, null);
            }
        l = n, e = i, t.multiple = !!a, l != null ? Fe(t, !!a, l, !1) : e != null && Fe(t, !!a, e, !0);
        return;
      case "textarea":
        nt("invalid", t), n = u = a = null;
        for (i in e)
          if (e.hasOwnProperty(i) && (f = e[i], f != null))
            switch (i) {
              case "value":
                a = f;
                break;
              case "defaultValue":
                u = f;
                break;
              case "children":
                n = f;
                break;
              case "dangerouslySetInnerHTML":
                if (f != null) throw Error(o(91));
                break;
              default:
                zt(t, l, i, f, e, null);
            }
        to(t, a, u, n);
        return;
      case "option":
        for (s in e)
          e.hasOwnProperty(s) && (a = e[s], a != null) && (s === "selected" ? t.selected = a && typeof a != "function" && typeof a != "symbol" : zt(t, l, s, a, e, null));
        return;
      case "dialog":
        nt("beforetoggle", t), nt("toggle", t), nt("cancel", t), nt("close", t);
        break;
      case "iframe":
      case "object":
        nt("load", t);
        break;
      case "video":
      case "audio":
        for (a = 0; a < hu.length; a++)
          nt(hu[a], t);
        break;
      case "image":
        nt("error", t), nt("load", t);
        break;
      case "details":
        nt("toggle", t);
        break;
      case "embed":
      case "source":
      case "link":
        nt("error", t), nt("load", t);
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
        for (b in e)
          if (e.hasOwnProperty(b) && (a = e[b], a != null))
            switch (b) {
              case "children":
              case "dangerouslySetInnerHTML":
                throw Error(o(137, l));
              default:
                zt(t, l, b, a, e, null);
            }
        return;
      default:
        if (vi(l)) {
          for (A in e)
            e.hasOwnProperty(A) && (a = e[A], a !== void 0 && ef(
              t,
              l,
              A,
              a,
              e,
              void 0
            ));
          return;
        }
    }
    for (f in e)
      e.hasOwnProperty(f) && (a = e[f], a != null && zt(t, l, f, a, e, null));
  }
  function nm(t, l, e, a) {
    switch (l) {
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
        var u = null, n = null, i = null, f = null, s = null, b = null, A = null;
        for (p in e) {
          var O = e[p];
          if (e.hasOwnProperty(p) && O != null)
            switch (p) {
              case "checked":
                break;
              case "value":
                break;
              case "defaultValue":
                s = O;
              default:
                a.hasOwnProperty(p) || zt(t, l, p, null, a, O);
            }
        }
        for (var S in a) {
          var p = a[S];
          if (O = e[S], a.hasOwnProperty(S) && (p != null || O != null))
            switch (S) {
              case "type":
                n = p;
                break;
              case "name":
                u = p;
                break;
              case "checked":
                b = p;
                break;
              case "defaultChecked":
                A = p;
                break;
              case "value":
                i = p;
                break;
              case "defaultValue":
                f = p;
                break;
              case "children":
              case "dangerouslySetInnerHTML":
                if (p != null)
                  throw Error(o(137, l));
                break;
              default:
                p !== O && zt(
                  t,
                  l,
                  S,
                  p,
                  a,
                  O
                );
            }
        }
        mi(
          t,
          i,
          f,
          s,
          b,
          A,
          n,
          u
        );
        return;
      case "select":
        p = i = f = S = null;
        for (n in e)
          if (s = e[n], e.hasOwnProperty(n) && s != null)
            switch (n) {
              case "value":
                break;
              case "multiple":
                p = s;
              default:
                a.hasOwnProperty(n) || zt(
                  t,
                  l,
                  n,
                  null,
                  a,
                  s
                );
            }
        for (u in a)
          if (n = a[u], s = e[u], a.hasOwnProperty(u) && (n != null || s != null))
            switch (u) {
              case "value":
                S = n;
                break;
              case "defaultValue":
                f = n;
                break;
              case "multiple":
                i = n;
              default:
                n !== s && zt(
                  t,
                  l,
                  u,
                  n,
                  a,
                  s
                );
            }
        l = f, e = i, a = p, S != null ? Fe(t, !!e, S, !1) : !!a != !!e && (l != null ? Fe(t, !!e, l, !0) : Fe(t, !!e, e ? [] : "", !1));
        return;
      case "textarea":
        p = S = null;
        for (f in e)
          if (u = e[f], e.hasOwnProperty(f) && u != null && !a.hasOwnProperty(f))
            switch (f) {
              case "value":
                break;
              case "children":
                break;
              default:
                zt(t, l, f, null, a, u);
            }
        for (i in a)
          if (u = a[i], n = e[i], a.hasOwnProperty(i) && (u != null || n != null))
            switch (i) {
              case "value":
                S = u;
                break;
              case "defaultValue":
                p = u;
                break;
              case "children":
                break;
              case "dangerouslySetInnerHTML":
                if (u != null) throw Error(o(91));
                break;
              default:
                u !== n && zt(t, l, i, u, a, n);
            }
        Pf(t, S, p);
        return;
      case "option":
        for (var j in e)
          S = e[j], e.hasOwnProperty(j) && S != null && !a.hasOwnProperty(j) && (j === "selected" ? t.selected = !1 : zt(
            t,
            l,
            j,
            null,
            a,
            S
          ));
        for (s in a)
          S = a[s], p = e[s], a.hasOwnProperty(s) && S !== p && (S != null || p != null) && (s === "selected" ? t.selected = S && typeof S != "function" && typeof S != "symbol" : zt(
            t,
            l,
            s,
            S,
            a,
            p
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
        for (var J in e)
          S = e[J], e.hasOwnProperty(J) && S != null && !a.hasOwnProperty(J) && zt(t, l, J, null, a, S);
        for (b in a)
          if (S = a[b], p = e[b], a.hasOwnProperty(b) && S !== p && (S != null || p != null))
            switch (b) {
              case "children":
              case "dangerouslySetInnerHTML":
                if (S != null)
                  throw Error(o(137, l));
                break;
              default:
                zt(
                  t,
                  l,
                  b,
                  S,
                  a,
                  p
                );
            }
        return;
      default:
        if (vi(l)) {
          for (var Tt in e)
            S = e[Tt], e.hasOwnProperty(Tt) && S !== void 0 && !a.hasOwnProperty(Tt) && ef(
              t,
              l,
              Tt,
              void 0,
              a,
              S
            );
          for (A in a)
            S = a[A], p = e[A], !a.hasOwnProperty(A) || S === p || S === void 0 && p === void 0 || ef(
              t,
              l,
              A,
              S,
              a,
              p
            );
          return;
        }
    }
    for (var m in e)
      S = e[m], e.hasOwnProperty(m) && S != null && !a.hasOwnProperty(m) && zt(t, l, m, null, a, S);
    for (O in a)
      S = a[O], p = e[O], !a.hasOwnProperty(O) || S === p || S == null && p == null || zt(t, l, O, S, a, p);
  }
  function ud(t) {
    switch (t) {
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
  function im() {
    if (typeof performance.getEntriesByType == "function") {
      for (var t = 0, l = 0, e = performance.getEntriesByType("resource"), a = 0; a < e.length; a++) {
        var u = e[a], n = u.transferSize, i = u.initiatorType, f = u.duration;
        if (n && f && ud(i)) {
          for (i = 0, f = u.responseEnd, a += 1; a < e.length; a++) {
            var s = e[a], b = s.startTime;
            if (b > f) break;
            var A = s.transferSize, O = s.initiatorType;
            A && ud(O) && (s = s.responseEnd, i += A * (s < f ? 1 : (f - b) / (s - b)));
          }
          if (--a, l += 8 * (n + i) / (u.duration / 1e3), t++, 10 < t) break;
        }
      }
      if (0 < t) return l / t / 1e6;
    }
    return navigator.connection && (t = navigator.connection.downlink, typeof t == "number") ? t : 5;
  }
  var af = null, uf = null;
  function jn(t) {
    return t.nodeType === 9 ? t : t.ownerDocument;
  }
  function nd(t) {
    switch (t) {
      case "http://www.w3.org/2000/svg":
        return 1;
      case "http://www.w3.org/1998/Math/MathML":
        return 2;
      default:
        return 0;
    }
  }
  function id(t, l) {
    if (t === 0)
      switch (l) {
        case "svg":
          return 1;
        case "math":
          return 2;
        default:
          return 0;
      }
    return t === 1 && l === "foreignObject" ? 0 : t;
  }
  function nf(t, l) {
    return t === "textarea" || t === "noscript" || typeof l.children == "string" || typeof l.children == "number" || typeof l.children == "bigint" || typeof l.dangerouslySetInnerHTML == "object" && l.dangerouslySetInnerHTML !== null && l.dangerouslySetInnerHTML.__html != null;
  }
  var cf = null;
  function cm() {
    var t = window.event;
    return t && t.type === "popstate" ? t === cf ? !1 : (cf = t, !0) : (cf = null, !1);
  }
  var cd = typeof setTimeout == "function" ? setTimeout : void 0, fm = typeof clearTimeout == "function" ? clearTimeout : void 0, fd = typeof Promise == "function" ? Promise : void 0, om = typeof queueMicrotask == "function" ? queueMicrotask : typeof fd < "u" ? function(t) {
    return fd.resolve(null).then(t).catch(sm);
  } : cd;
  function sm(t) {
    setTimeout(function() {
      throw t;
    });
  }
  function Se(t) {
    return t === "head";
  }
  function od(t, l) {
    var e = l, a = 0;
    do {
      var u = e.nextSibling;
      if (t.removeChild(e), u && u.nodeType === 8)
        if (e = u.data, e === "/$" || e === "/&") {
          if (a === 0) {
            t.removeChild(u), Ua(l);
            return;
          }
          a--;
        } else if (e === "$" || e === "$?" || e === "$~" || e === "$!" || e === "&")
          a++;
        else if (e === "html")
          gu(t.ownerDocument.documentElement);
        else if (e === "head") {
          e = t.ownerDocument.head, gu(e);
          for (var n = e.firstChild; n; ) {
            var i = n.nextSibling, f = n.nodeName;
            n[Ba] || f === "SCRIPT" || f === "STYLE" || f === "LINK" && n.rel.toLowerCase() === "stylesheet" || e.removeChild(n), n = i;
          }
        } else
          e === "body" && gu(t.ownerDocument.body);
      e = u;
    } while (e);
    Ua(l);
  }
  function sd(t, l) {
    var e = t;
    t = 0;
    do {
      var a = e.nextSibling;
      if (e.nodeType === 1 ? l ? (e._stashedDisplay = e.style.display, e.style.display = "none") : (e.style.display = e._stashedDisplay || "", e.getAttribute("style") === "" && e.removeAttribute("style")) : e.nodeType === 3 && (l ? (e._stashedText = e.nodeValue, e.nodeValue = "") : e.nodeValue = e._stashedText || ""), a && a.nodeType === 8)
        if (e = a.data, e === "/$") {
          if (t === 0) break;
          t--;
        } else
          e !== "$" && e !== "$?" && e !== "$~" && e !== "$!" || t++;
      e = a;
    } while (e);
  }
  function ff(t) {
    var l = t.firstChild;
    for (l && l.nodeType === 10 && (l = l.nextSibling); l; ) {
      var e = l;
      switch (l = l.nextSibling, e.nodeName) {
        case "HTML":
        case "HEAD":
        case "BODY":
          ff(e), di(e);
          continue;
        case "SCRIPT":
        case "STYLE":
          continue;
        case "LINK":
          if (e.rel.toLowerCase() === "stylesheet") continue;
      }
      t.removeChild(e);
    }
  }
  function rm(t, l, e, a) {
    for (; t.nodeType === 1; ) {
      var u = e;
      if (t.nodeName.toLowerCase() !== l.toLowerCase()) {
        if (!a && (t.nodeName !== "INPUT" || t.type !== "hidden"))
          break;
      } else if (a) {
        if (!t[Ba])
          switch (l) {
            case "meta":
              if (!t.hasAttribute("itemprop")) break;
              return t;
            case "link":
              if (n = t.getAttribute("rel"), n === "stylesheet" && t.hasAttribute("data-precedence"))
                break;
              if (n !== u.rel || t.getAttribute("href") !== (u.href == null || u.href === "" ? null : u.href) || t.getAttribute("crossorigin") !== (u.crossOrigin == null ? null : u.crossOrigin) || t.getAttribute("title") !== (u.title == null ? null : u.title))
                break;
              return t;
            case "style":
              if (t.hasAttribute("data-precedence")) break;
              return t;
            case "script":
              if (n = t.getAttribute("src"), (n !== (u.src == null ? null : u.src) || t.getAttribute("type") !== (u.type == null ? null : u.type) || t.getAttribute("crossorigin") !== (u.crossOrigin == null ? null : u.crossOrigin)) && n && t.hasAttribute("async") && !t.hasAttribute("itemprop"))
                break;
              return t;
            default:
              return t;
          }
      } else if (l === "input" && t.type === "hidden") {
        var n = u.name == null ? null : "" + u.name;
        if (u.type === "hidden" && t.getAttribute("name") === n)
          return t;
      } else return t;
      if (t = El(t.nextSibling), t === null) break;
    }
    return null;
  }
  function dm(t, l, e) {
    if (l === "") return null;
    for (; t.nodeType !== 3; )
      if ((t.nodeType !== 1 || t.nodeName !== "INPUT" || t.type !== "hidden") && !e || (t = El(t.nextSibling), t === null)) return null;
    return t;
  }
  function rd(t, l) {
    for (; t.nodeType !== 8; )
      if ((t.nodeType !== 1 || t.nodeName !== "INPUT" || t.type !== "hidden") && !l || (t = El(t.nextSibling), t === null)) return null;
    return t;
  }
  function of(t) {
    return t.data === "$?" || t.data === "$~";
  }
  function sf(t) {
    return t.data === "$!" || t.data === "$?" && t.ownerDocument.readyState !== "loading";
  }
  function ym(t, l) {
    var e = t.ownerDocument;
    if (t.data === "$~") t._reactRetry = l;
    else if (t.data !== "$?" || e.readyState !== "loading")
      l();
    else {
      var a = function() {
        l(), e.removeEventListener("DOMContentLoaded", a);
      };
      e.addEventListener("DOMContentLoaded", a), t._reactRetry = a;
    }
  }
  function El(t) {
    for (; t != null; t = t.nextSibling) {
      var l = t.nodeType;
      if (l === 1 || l === 3) break;
      if (l === 8) {
        if (l = t.data, l === "$" || l === "$!" || l === "$?" || l === "$~" || l === "&" || l === "F!" || l === "F")
          break;
        if (l === "/$" || l === "/&") return null;
      }
    }
    return t;
  }
  var rf = null;
  function dd(t) {
    t = t.nextSibling;
    for (var l = 0; t; ) {
      if (t.nodeType === 8) {
        var e = t.data;
        if (e === "/$" || e === "/&") {
          if (l === 0)
            return El(t.nextSibling);
          l--;
        } else
          e !== "$" && e !== "$!" && e !== "$?" && e !== "$~" && e !== "&" || l++;
      }
      t = t.nextSibling;
    }
    return null;
  }
  function yd(t) {
    t = t.previousSibling;
    for (var l = 0; t; ) {
      if (t.nodeType === 8) {
        var e = t.data;
        if (e === "$" || e === "$!" || e === "$?" || e === "$~" || e === "&") {
          if (l === 0) return t;
          l--;
        } else e !== "/$" && e !== "/&" || l++;
      }
      t = t.previousSibling;
    }
    return null;
  }
  function md(t, l, e) {
    switch (l = jn(e), t) {
      case "html":
        if (t = l.documentElement, !t) throw Error(o(452));
        return t;
      case "head":
        if (t = l.head, !t) throw Error(o(453));
        return t;
      case "body":
        if (t = l.body, !t) throw Error(o(454));
        return t;
      default:
        throw Error(o(451));
    }
  }
  function gu(t) {
    for (var l = t.attributes; l.length; )
      t.removeAttributeNode(l[0]);
    di(t);
  }
  var Ml = /* @__PURE__ */ new Map(), hd = /* @__PURE__ */ new Set();
  function qn(t) {
    return typeof t.getRootNode == "function" ? t.getRootNode() : t.nodeType === 9 ? t : t.ownerDocument;
  }
  var Pl = x.d;
  x.d = {
    f: mm,
    r: hm,
    D: vm,
    C: gm,
    L: bm,
    m: Sm,
    X: _m,
    S: pm,
    M: zm
  };
  function mm() {
    var t = Pl.f(), l = Dn();
    return t || l;
  }
  function hm(t) {
    var l = ke(t);
    l !== null && l.tag === 5 && l.type === "form" ? Cs(l) : Pl.r(t);
  }
  var Ma = typeof document > "u" ? null : document;
  function vd(t, l, e) {
    var a = Ma;
    if (a && typeof l == "string" && l) {
      var u = bl(l);
      u = 'link[rel="' + t + '"][href="' + u + '"]', typeof e == "string" && (u += '[crossorigin="' + e + '"]'), hd.has(u) || (hd.add(u), t = { rel: t, crossOrigin: e, href: l }, a.querySelector(u) === null && (l = a.createElement("link"), Jt(l, "link", t), Xt(l), a.head.appendChild(l)));
    }
  }
  function vm(t) {
    Pl.D(t), vd("dns-prefetch", t, null);
  }
  function gm(t, l) {
    Pl.C(t, l), vd("preconnect", t, l);
  }
  function bm(t, l, e) {
    Pl.L(t, l, e);
    var a = Ma;
    if (a && t && l) {
      var u = 'link[rel="preload"][as="' + bl(l) + '"]';
      l === "image" && e && e.imageSrcSet ? (u += '[imagesrcset="' + bl(
        e.imageSrcSet
      ) + '"]', typeof e.imageSizes == "string" && (u += '[imagesizes="' + bl(
        e.imageSizes
      ) + '"]')) : u += '[href="' + bl(t) + '"]';
      var n = u;
      switch (l) {
        case "style":
          n = Oa(t);
          break;
        case "script":
          n = Da(t);
      }
      Ml.has(n) || (t = N(
        {
          rel: "preload",
          href: l === "image" && e && e.imageSrcSet ? void 0 : t,
          as: l
        },
        e
      ), Ml.set(n, t), a.querySelector(u) !== null || l === "style" && a.querySelector(bu(n)) || l === "script" && a.querySelector(Su(n)) || (l = a.createElement("link"), Jt(l, "link", t), Xt(l), a.head.appendChild(l)));
    }
  }
  function Sm(t, l) {
    Pl.m(t, l);
    var e = Ma;
    if (e && t) {
      var a = l && typeof l.as == "string" ? l.as : "script", u = 'link[rel="modulepreload"][as="' + bl(a) + '"][href="' + bl(t) + '"]', n = u;
      switch (a) {
        case "audioworklet":
        case "paintworklet":
        case "serviceworker":
        case "sharedworker":
        case "worker":
        case "script":
          n = Da(t);
      }
      if (!Ml.has(n) && (t = N({ rel: "modulepreload", href: t }, l), Ml.set(n, t), e.querySelector(u) === null)) {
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
        a = e.createElement("link"), Jt(a, "link", t), Xt(a), e.head.appendChild(a);
      }
    }
  }
  function pm(t, l, e) {
    Pl.S(t, l, e);
    var a = Ma;
    if (a && t) {
      var u = We(a).hoistableStyles, n = Oa(t);
      l = l || "default";
      var i = u.get(n);
      if (!i) {
        var f = { loading: 0, preload: null };
        if (i = a.querySelector(
          bu(n)
        ))
          f.loading = 5;
        else {
          t = N(
            { rel: "stylesheet", href: t, "data-precedence": l },
            e
          ), (e = Ml.get(n)) && df(t, e);
          var s = i = a.createElement("link");
          Xt(s), Jt(s, "link", t), s._p = new Promise(function(b, A) {
            s.onload = b, s.onerror = A;
          }), s.addEventListener("load", function() {
            f.loading |= 1;
          }), s.addEventListener("error", function() {
            f.loading |= 2;
          }), f.loading |= 4, Yn(i, l, a);
        }
        i = {
          type: "stylesheet",
          instance: i,
          count: 1,
          state: f
        }, u.set(n, i);
      }
    }
  }
  function _m(t, l) {
    Pl.X(t, l);
    var e = Ma;
    if (e && t) {
      var a = We(e).hoistableScripts, u = Da(t), n = a.get(u);
      n || (n = e.querySelector(Su(u)), n || (t = N({ src: t, async: !0 }, l), (l = Ml.get(u)) && yf(t, l), n = e.createElement("script"), Xt(n), Jt(n, "link", t), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function zm(t, l) {
    Pl.M(t, l);
    var e = Ma;
    if (e && t) {
      var a = We(e).hoistableScripts, u = Da(t), n = a.get(u);
      n || (n = e.querySelector(Su(u)), n || (t = N({ src: t, async: !0, type: "module" }, l), (l = Ml.get(u)) && yf(t, l), n = e.createElement("script"), Xt(n), Jt(n, "link", t), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function gd(t, l, e, a) {
    var u = (u = at.current) ? qn(u) : null;
    if (!u) throw Error(o(446));
    switch (t) {
      case "meta":
      case "title":
        return null;
      case "style":
        return typeof e.precedence == "string" && typeof e.href == "string" ? (l = Oa(e.href), e = We(
          u
        ).hoistableStyles, a = e.get(l), a || (a = {
          type: "style",
          instance: null,
          count: 0,
          state: null
        }, e.set(l, a)), a) : { type: "void", instance: null, count: 0, state: null };
      case "link":
        if (e.rel === "stylesheet" && typeof e.href == "string" && typeof e.precedence == "string") {
          t = Oa(e.href);
          var n = We(
            u
          ).hoistableStyles, i = n.get(t);
          if (i || (u = u.ownerDocument || u, i = {
            type: "stylesheet",
            instance: null,
            count: 0,
            state: { loading: 0, preload: null }
          }, n.set(t, i), (n = u.querySelector(
            bu(t)
          )) && !n._p && (i.instance = n, i.state.loading = 5), Ml.has(t) || (e = {
            rel: "preload",
            as: "style",
            href: e.href,
            crossOrigin: e.crossOrigin,
            integrity: e.integrity,
            media: e.media,
            hrefLang: e.hrefLang,
            referrerPolicy: e.referrerPolicy
          }, Ml.set(t, e), n || Tm(
            u,
            t,
            e,
            i.state
          ))), l && a === null)
            throw Error(o(528, ""));
          return i;
        }
        if (l && a !== null)
          throw Error(o(529, ""));
        return null;
      case "script":
        return l = e.async, e = e.src, typeof e == "string" && l && typeof l != "function" && typeof l != "symbol" ? (l = Da(e), e = We(
          u
        ).hoistableScripts, a = e.get(l), a || (a = {
          type: "script",
          instance: null,
          count: 0,
          state: null
        }, e.set(l, a)), a) : { type: "void", instance: null, count: 0, state: null };
      default:
        throw Error(o(444, t));
    }
  }
  function Oa(t) {
    return 'href="' + bl(t) + '"';
  }
  function bu(t) {
    return 'link[rel="stylesheet"][' + t + "]";
  }
  function bd(t) {
    return N({}, t, {
      "data-precedence": t.precedence,
      precedence: null
    });
  }
  function Tm(t, l, e, a) {
    t.querySelector('link[rel="preload"][as="style"][' + l + "]") ? a.loading = 1 : (l = t.createElement("link"), a.preload = l, l.addEventListener("load", function() {
      return a.loading |= 1;
    }), l.addEventListener("error", function() {
      return a.loading |= 2;
    }), Jt(l, "link", e), Xt(l), t.head.appendChild(l));
  }
  function Da(t) {
    return '[src="' + bl(t) + '"]';
  }
  function Su(t) {
    return "script[async]" + t;
  }
  function Sd(t, l, e) {
    if (l.count++, l.instance === null)
      switch (l.type) {
        case "style":
          var a = t.querySelector(
            'style[data-href~="' + bl(e.href) + '"]'
          );
          if (a)
            return l.instance = a, Xt(a), a;
          var u = N({}, e, {
            "data-href": e.href,
            "data-precedence": e.precedence,
            href: null,
            precedence: null
          });
          return a = (t.ownerDocument || t).createElement(
            "style"
          ), Xt(a), Jt(a, "style", u), Yn(a, e.precedence, t), l.instance = a;
        case "stylesheet":
          u = Oa(e.href);
          var n = t.querySelector(
            bu(u)
          );
          if (n)
            return l.state.loading |= 4, l.instance = n, Xt(n), n;
          a = bd(e), (u = Ml.get(u)) && df(a, u), n = (t.ownerDocument || t).createElement("link"), Xt(n);
          var i = n;
          return i._p = new Promise(function(f, s) {
            i.onload = f, i.onerror = s;
          }), Jt(n, "link", a), l.state.loading |= 4, Yn(n, e.precedence, t), l.instance = n;
        case "script":
          return n = Da(e.src), (u = t.querySelector(
            Su(n)
          )) ? (l.instance = u, Xt(u), u) : (a = e, (u = Ml.get(n)) && (a = N({}, e), yf(a, u)), t = t.ownerDocument || t, u = t.createElement("script"), Xt(u), Jt(u, "link", a), t.head.appendChild(u), l.instance = u);
        case "void":
          return null;
        default:
          throw Error(o(443, l.type));
      }
    else
      l.type === "stylesheet" && (l.state.loading & 4) === 0 && (a = l.instance, l.state.loading |= 4, Yn(a, e.precedence, t));
    return l.instance;
  }
  function Yn(t, l, e) {
    for (var a = e.querySelectorAll(
      'link[rel="stylesheet"][data-precedence],style[data-precedence]'
    ), u = a.length ? a[a.length - 1] : null, n = u, i = 0; i < a.length; i++) {
      var f = a[i];
      if (f.dataset.precedence === l) n = f;
      else if (n !== u) break;
    }
    n ? n.parentNode.insertBefore(t, n.nextSibling) : (l = e.nodeType === 9 ? e.head : e, l.insertBefore(t, l.firstChild));
  }
  function df(t, l) {
    t.crossOrigin == null && (t.crossOrigin = l.crossOrigin), t.referrerPolicy == null && (t.referrerPolicy = l.referrerPolicy), t.title == null && (t.title = l.title);
  }
  function yf(t, l) {
    t.crossOrigin == null && (t.crossOrigin = l.crossOrigin), t.referrerPolicy == null && (t.referrerPolicy = l.referrerPolicy), t.integrity == null && (t.integrity = l.integrity);
  }
  var Gn = null;
  function pd(t, l, e) {
    if (Gn === null) {
      var a = /* @__PURE__ */ new Map(), u = Gn = /* @__PURE__ */ new Map();
      u.set(e, a);
    } else
      u = Gn, a = u.get(e), a || (a = /* @__PURE__ */ new Map(), u.set(e, a));
    if (a.has(t)) return a;
    for (a.set(t, null), e = e.getElementsByTagName(t), u = 0; u < e.length; u++) {
      var n = e[u];
      if (!(n[Ba] || n[Zt] || t === "link" && n.getAttribute("rel") === "stylesheet") && n.namespaceURI !== "http://www.w3.org/2000/svg") {
        var i = n.getAttribute(l) || "";
        i = t + i;
        var f = a.get(i);
        f ? f.push(n) : a.set(i, [n]);
      }
    }
    return a;
  }
  function _d(t, l, e) {
    t = t.ownerDocument || t, t.head.insertBefore(
      e,
      l === "title" ? t.querySelector("head > title") : null
    );
  }
  function Am(t, l, e) {
    if (e === 1 || l.itemProp != null) return !1;
    switch (t) {
      case "meta":
      case "title":
        return !0;
      case "style":
        if (typeof l.precedence != "string" || typeof l.href != "string" || l.href === "")
          break;
        return !0;
      case "link":
        if (typeof l.rel != "string" || typeof l.href != "string" || l.href === "" || l.onLoad || l.onError)
          break;
        return l.rel === "stylesheet" ? (t = l.disabled, typeof l.precedence == "string" && t == null) : !0;
      case "script":
        if (l.async && typeof l.async != "function" && typeof l.async != "symbol" && !l.onLoad && !l.onError && l.src && typeof l.src == "string")
          return !0;
    }
    return !1;
  }
  function zd(t) {
    return !(t.type === "stylesheet" && (t.state.loading & 3) === 0);
  }
  function Em(t, l, e, a) {
    if (e.type === "stylesheet" && (typeof a.media != "string" || matchMedia(a.media).matches !== !1) && (e.state.loading & 4) === 0) {
      if (e.instance === null) {
        var u = Oa(a.href), n = l.querySelector(
          bu(u)
        );
        if (n) {
          l = n._p, l !== null && typeof l == "object" && typeof l.then == "function" && (t.count++, t = Xn.bind(t), l.then(t, t)), e.state.loading |= 4, e.instance = n, Xt(n);
          return;
        }
        n = l.ownerDocument || l, a = bd(a), (u = Ml.get(u)) && df(a, u), n = n.createElement("link"), Xt(n);
        var i = n;
        i._p = new Promise(function(f, s) {
          i.onload = f, i.onerror = s;
        }), Jt(n, "link", a), e.instance = n;
      }
      t.stylesheets === null && (t.stylesheets = /* @__PURE__ */ new Map()), t.stylesheets.set(e, l), (l = e.state.preload) && (e.state.loading & 3) === 0 && (t.count++, e = Xn.bind(t), l.addEventListener("load", e), l.addEventListener("error", e));
    }
  }
  var mf = 0;
  function Mm(t, l) {
    return t.stylesheets && t.count === 0 && Zn(t, t.stylesheets), 0 < t.count || 0 < t.imgCount ? function(e) {
      var a = setTimeout(function() {
        if (t.stylesheets && Zn(t, t.stylesheets), t.unsuspend) {
          var n = t.unsuspend;
          t.unsuspend = null, n();
        }
      }, 6e4 + l);
      0 < t.imgBytes && mf === 0 && (mf = 62500 * im());
      var u = setTimeout(
        function() {
          if (t.waitingForImages = !1, t.count === 0 && (t.stylesheets && Zn(t, t.stylesheets), t.unsuspend)) {
            var n = t.unsuspend;
            t.unsuspend = null, n();
          }
        },
        (t.imgBytes > mf ? 50 : 800) + l
      );
      return t.unsuspend = e, function() {
        t.unsuspend = null, clearTimeout(a), clearTimeout(u);
      };
    } : null;
  }
  function Xn() {
    if (this.count--, this.count === 0 && (this.imgCount === 0 || !this.waitingForImages)) {
      if (this.stylesheets) Zn(this, this.stylesheets);
      else if (this.unsuspend) {
        var t = this.unsuspend;
        this.unsuspend = null, t();
      }
    }
  }
  var Qn = null;
  function Zn(t, l) {
    t.stylesheets = null, t.unsuspend !== null && (t.count++, Qn = /* @__PURE__ */ new Map(), l.forEach(Om, t), Qn = null, Xn.call(t));
  }
  function Om(t, l) {
    if (!(l.state.loading & 4)) {
      var e = Qn.get(t);
      if (e) var a = e.get(null);
      else {
        e = /* @__PURE__ */ new Map(), Qn.set(t, e);
        for (var u = t.querySelectorAll(
          "link[data-precedence],style[data-precedence]"
        ), n = 0; n < u.length; n++) {
          var i = u[n];
          (i.nodeName === "LINK" || i.getAttribute("media") !== "not all") && (e.set(i.dataset.precedence, i), a = i);
        }
        a && e.set(null, a);
      }
      u = l.instance, i = u.getAttribute("data-precedence"), n = e.get(i) || a, n === a && e.set(null, u), e.set(i, u), this.count++, a = Xn.bind(this), u.addEventListener("load", a), u.addEventListener("error", a), n ? n.parentNode.insertBefore(u, n.nextSibling) : (t = t.nodeType === 9 ? t.head : t, t.insertBefore(u, t.firstChild)), l.state.loading |= 4;
    }
  }
  var pu = {
    $$typeof: Z,
    Provider: null,
    Consumer: null,
    _currentValue: T,
    _currentValue2: T,
    _threadCount: 0
  };
  function Dm(t, l, e, a, u, n, i, f, s) {
    this.tag = 1, this.containerInfo = t, this.pingCache = this.current = this.pendingChildren = null, this.timeoutHandle = -1, this.callbackNode = this.next = this.pendingContext = this.context = this.cancelPendingCommit = null, this.callbackPriority = 0, this.expirationTimes = fi(-1), this.entangledLanes = this.shellSuspendCounter = this.errorRecoveryDisabledLanes = this.expiredLanes = this.warmLanes = this.pingedLanes = this.suspendedLanes = this.pendingLanes = 0, this.entanglements = fi(0), this.hiddenUpdates = fi(null), this.identifierPrefix = a, this.onUncaughtError = u, this.onCaughtError = n, this.onRecoverableError = i, this.pooledCache = null, this.pooledCacheLanes = 0, this.formState = s, this.incompleteTransitions = /* @__PURE__ */ new Map();
  }
  function Td(t, l, e, a, u, n, i, f, s, b, A, O) {
    return t = new Dm(
      t,
      l,
      e,
      i,
      s,
      b,
      A,
      O,
      f
    ), l = 1, n === !0 && (l |= 24), n = rl(3, null, null, l), t.current = n, n.stateNode = t, l = Ji(), l.refCount++, t.pooledCache = l, l.refCount++, n.memoizedState = {
      element: a,
      isDehydrated: e,
      cache: l
    }, $i(n), t;
  }
  function Ad(t) {
    return t ? (t = na, t) : na;
  }
  function Ed(t, l, e, a, u, n) {
    u = Ad(u), a.context === null ? a.context = u : a.pendingContext = u, a = fe(l), a.payload = { element: e }, n = n === void 0 ? null : n, n !== null && (a.callback = n), e = oe(t, a, l), e !== null && (il(e, t, l), Ia(e, t, l));
  }
  function Md(t, l) {
    if (t = t.memoizedState, t !== null && t.dehydrated !== null) {
      var e = t.retryLane;
      t.retryLane = e !== 0 && e < l ? e : l;
    }
  }
  function hf(t, l) {
    Md(t, l), (t = t.alternate) && Md(t, l);
  }
  function Od(t) {
    if (t.tag === 13 || t.tag === 31) {
      var l = Ne(t, 67108864);
      l !== null && il(l, t, 67108864), hf(t, 67108864);
    }
  }
  function Dd(t) {
    if (t.tag === 13 || t.tag === 31) {
      var l = vl();
      l = oi(l);
      var e = Ne(t, l);
      e !== null && il(e, t, l), hf(t, l);
    }
  }
  var Ln = !0;
  function Um(t, l, e, a) {
    var u = E.T;
    E.T = null;
    var n = x.p;
    try {
      x.p = 2, vf(t, l, e, a);
    } finally {
      x.p = n, E.T = u;
    }
  }
  function Rm(t, l, e, a) {
    var u = E.T;
    E.T = null;
    var n = x.p;
    try {
      x.p = 8, vf(t, l, e, a);
    } finally {
      x.p = n, E.T = u;
    }
  }
  function vf(t, l, e, a) {
    if (Ln) {
      var u = gf(a);
      if (u === null)
        lf(
          t,
          l,
          a,
          Vn,
          e
        ), Rd(t, a);
      else if (Cm(
        u,
        t,
        l,
        e,
        a
      ))
        a.stopPropagation();
      else if (Rd(t, a), l & 4 && -1 < Nm.indexOf(t)) {
        for (; u !== null; ) {
          var n = ke(u);
          if (n !== null)
            switch (n.tag) {
              case 3:
                if (n = n.stateNode, n.current.memoizedState.isDehydrated) {
                  var i = Me(n.pendingLanes);
                  if (i !== 0) {
                    var f = n;
                    for (f.pendingLanes |= 2, f.entangledLanes |= 2; i; ) {
                      var s = 1 << 31 - ol(i);
                      f.entanglements[1] |= s, i &= ~s;
                    }
                    xl(n), (mt & 6) === 0 && (Mn = cl() + 500, mu(0));
                  }
                }
                break;
              case 31:
              case 13:
                f = Ne(n, 2), f !== null && il(f, n, 2), Dn(), hf(n, 2);
            }
          if (n = gf(a), n === null && lf(
            t,
            l,
            a,
            Vn,
            e
          ), n === u) break;
          u = n;
        }
        u !== null && a.stopPropagation();
      } else
        lf(
          t,
          l,
          a,
          null,
          e
        );
    }
  }
  function gf(t) {
    return t = bi(t), bf(t);
  }
  var Vn = null;
  function bf(t) {
    if (Vn = null, t = we(t), t !== null) {
      var l = U(t);
      if (l === null) t = null;
      else {
        var e = l.tag;
        if (e === 13) {
          if (t = R(l), t !== null) return t;
          t = null;
        } else if (e === 31) {
          if (t = C(l), t !== null) return t;
          t = null;
        } else if (e === 3) {
          if (l.stateNode.current.memoizedState.isDehydrated)
            return l.tag === 3 ? l.stateNode.containerInfo : null;
          t = null;
        } else l !== t && (t = null);
      }
    }
    return Vn = t, null;
  }
  function Ud(t) {
    switch (t) {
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
        switch (vy()) {
          case jf:
            return 2;
          case qf:
            return 8;
          case Cu:
          case gy:
            return 32;
          case Yf:
            return 268435456;
          default:
            return 32;
        }
      default:
        return 32;
    }
  }
  var Sf = !1, pe = null, _e = null, ze = null, _u = /* @__PURE__ */ new Map(), zu = /* @__PURE__ */ new Map(), Te = [], Nm = "mousedown mouseup touchcancel touchend touchstart auxclick dblclick pointercancel pointerdown pointerup dragend dragstart drop compositionend compositionstart keydown keypress keyup input textInput copy cut paste click change contextmenu reset".split(
    " "
  );
  function Rd(t, l) {
    switch (t) {
      case "focusin":
      case "focusout":
        pe = null;
        break;
      case "dragenter":
      case "dragleave":
        _e = null;
        break;
      case "mouseover":
      case "mouseout":
        ze = null;
        break;
      case "pointerover":
      case "pointerout":
        _u.delete(l.pointerId);
        break;
      case "gotpointercapture":
      case "lostpointercapture":
        zu.delete(l.pointerId);
    }
  }
  function Tu(t, l, e, a, u, n) {
    return t === null || t.nativeEvent !== n ? (t = {
      blockedOn: l,
      domEventName: e,
      eventSystemFlags: a,
      nativeEvent: n,
      targetContainers: [u]
    }, l !== null && (l = ke(l), l !== null && Od(l)), t) : (t.eventSystemFlags |= a, l = t.targetContainers, u !== null && l.indexOf(u) === -1 && l.push(u), t);
  }
  function Cm(t, l, e, a, u) {
    switch (l) {
      case "focusin":
        return pe = Tu(
          pe,
          t,
          l,
          e,
          a,
          u
        ), !0;
      case "dragenter":
        return _e = Tu(
          _e,
          t,
          l,
          e,
          a,
          u
        ), !0;
      case "mouseover":
        return ze = Tu(
          ze,
          t,
          l,
          e,
          a,
          u
        ), !0;
      case "pointerover":
        var n = u.pointerId;
        return _u.set(
          n,
          Tu(
            _u.get(n) || null,
            t,
            l,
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
            t,
            l,
            e,
            a,
            u
          )
        ), !0;
    }
    return !1;
  }
  function Nd(t) {
    var l = we(t.target);
    if (l !== null) {
      var e = U(l);
      if (e !== null) {
        if (l = e.tag, l === 13) {
          if (l = R(e), l !== null) {
            t.blockedOn = l, Vf(t.priority, function() {
              Dd(e);
            });
            return;
          }
        } else if (l === 31) {
          if (l = C(e), l !== null) {
            t.blockedOn = l, Vf(t.priority, function() {
              Dd(e);
            });
            return;
          }
        } else if (l === 3 && e.stateNode.current.memoizedState.isDehydrated) {
          t.blockedOn = e.tag === 3 ? e.stateNode.containerInfo : null;
          return;
        }
      }
    }
    t.blockedOn = null;
  }
  function Kn(t) {
    if (t.blockedOn !== null) return !1;
    for (var l = t.targetContainers; 0 < l.length; ) {
      var e = gf(t.nativeEvent);
      if (e === null) {
        e = t.nativeEvent;
        var a = new e.constructor(
          e.type,
          e
        );
        gi = a, e.target.dispatchEvent(a), gi = null;
      } else
        return l = ke(e), l !== null && Od(l), t.blockedOn = e, !1;
      l.shift();
    }
    return !0;
  }
  function Cd(t, l, e) {
    Kn(t) && e.delete(l);
  }
  function Hm() {
    Sf = !1, pe !== null && Kn(pe) && (pe = null), _e !== null && Kn(_e) && (_e = null), ze !== null && Kn(ze) && (ze = null), _u.forEach(Cd), zu.forEach(Cd);
  }
  function Jn(t, l) {
    t.blockedOn === l && (t.blockedOn = null, Sf || (Sf = !0, c.unstable_scheduleCallback(
      c.unstable_NormalPriority,
      Hm
    )));
  }
  var wn = null;
  function Hd(t) {
    wn !== t && (wn = t, c.unstable_scheduleCallback(
      c.unstable_NormalPriority,
      function() {
        wn === t && (wn = null);
        for (var l = 0; l < t.length; l += 3) {
          var e = t[l], a = t[l + 1], u = t[l + 2];
          if (typeof a != "function") {
            if (bf(a || e) === null)
              continue;
            break;
          }
          var n = ke(e);
          n !== null && (t.splice(l, 3), l -= 3, vc(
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
  function Ua(t) {
    function l(s) {
      return Jn(s, t);
    }
    pe !== null && Jn(pe, t), _e !== null && Jn(_e, t), ze !== null && Jn(ze, t), _u.forEach(l), zu.forEach(l);
    for (var e = 0; e < Te.length; e++) {
      var a = Te[e];
      a.blockedOn === t && (a.blockedOn = null);
    }
    for (; 0 < Te.length && (e = Te[0], e.blockedOn === null); )
      Nd(e), e.blockedOn === null && Te.shift();
    if (e = (t.ownerDocument || t).$$reactFormReplay, e != null)
      for (a = 0; a < e.length; a += 3) {
        var u = e[a], n = e[a + 1], i = u[tl] || null;
        if (typeof n == "function")
          i || Hd(e);
        else if (i) {
          var f = null;
          if (n && n.hasAttribute("formAction")) {
            if (u = n, i = n[tl] || null)
              f = i.formAction;
            else if (bf(u) !== null) continue;
          } else f = i.action;
          typeof f == "function" ? e[a + 1] = f : (e.splice(a, 3), a -= 3), Hd(e);
        }
      }
  }
  function xd() {
    function t(n) {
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
    function l() {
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
      return navigation.addEventListener("navigate", t), navigation.addEventListener("navigatesuccess", l), navigation.addEventListener("navigateerror", l), setTimeout(e, 100), function() {
        a = !0, navigation.removeEventListener("navigate", t), navigation.removeEventListener("navigatesuccess", l), navigation.removeEventListener("navigateerror", l), u !== null && (u(), u = null);
      };
    }
  }
  function pf(t) {
    this._internalRoot = t;
  }
  kn.prototype.render = pf.prototype.render = function(t) {
    var l = this._internalRoot;
    if (l === null) throw Error(o(409));
    var e = l.current, a = vl();
    Ed(e, a, t, l, null, null);
  }, kn.prototype.unmount = pf.prototype.unmount = function() {
    var t = this._internalRoot;
    if (t !== null) {
      this._internalRoot = null;
      var l = t.containerInfo;
      Ed(t.current, 2, null, t, null, null), Dn(), l[Je] = null;
    }
  };
  function kn(t) {
    this._internalRoot = t;
  }
  kn.prototype.unstable_scheduleHydration = function(t) {
    if (t) {
      var l = Lf();
      t = { blockedOn: null, target: t, priority: l };
      for (var e = 0; e < Te.length && l !== 0 && l < Te[e].priority; e++) ;
      Te.splice(e, 0, t), e === 0 && Nd(t);
    }
  };
  var Bd = y.version;
  if (Bd !== "19.2.9")
    throw Error(
      o(
        527,
        Bd,
        "19.2.9"
      )
    );
  x.findDOMNode = function(t) {
    var l = t._reactInternals;
    if (l === void 0)
      throw typeof t.render == "function" ? Error(o(188)) : (t = Object.keys(t).join(","), Error(o(268, t)));
    return t = v(l), t = t !== null ? H(t) : null, t = t === null ? null : t.stateNode, t;
  };
  var xm = {
    bundleType: 0,
    version: "19.2.9",
    rendererPackageName: "react-dom",
    currentDispatcherRef: E,
    reconcilerVersion: "19.2.9"
  };
  if (typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ < "u") {
    var Wn = __REACT_DEVTOOLS_GLOBAL_HOOK__;
    if (!Wn.isDisabled && Wn.supportsFiber)
      try {
        Ca = Wn.inject(
          xm
        ), fl = Wn;
      } catch {
      }
  }
  return Eu.createRoot = function(t, l) {
    if (!_(t)) throw Error(o(299));
    var e = !1, a = "", u = Zs, n = Ls, i = Vs;
    return l != null && (l.unstable_strictMode === !0 && (e = !0), l.identifierPrefix !== void 0 && (a = l.identifierPrefix), l.onUncaughtError !== void 0 && (u = l.onUncaughtError), l.onCaughtError !== void 0 && (n = l.onCaughtError), l.onRecoverableError !== void 0 && (i = l.onRecoverableError)), l = Td(
      t,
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
      xd
    ), t[Je] = l.current, tf(t), new pf(l);
  }, Eu.hydrateRoot = function(t, l, e) {
    if (!_(t)) throw Error(o(299));
    var a = !1, u = "", n = Zs, i = Ls, f = Vs, s = null;
    return e != null && (e.unstable_strictMode === !0 && (a = !0), e.identifierPrefix !== void 0 && (u = e.identifierPrefix), e.onUncaughtError !== void 0 && (n = e.onUncaughtError), e.onCaughtError !== void 0 && (i = e.onCaughtError), e.onRecoverableError !== void 0 && (f = e.onRecoverableError), e.formState !== void 0 && (s = e.formState)), l = Td(
      t,
      1,
      !0,
      l,
      e ?? null,
      a,
      u,
      s,
      n,
      i,
      f,
      xd
    ), l.context = Ad(null), e = l.current, a = vl(), a = oi(a), u = fe(a), u.callback = null, oe(e, u, a), e = a, l.current.lanes = e, xa(l, e), xl(l), t[Je] = l.current, tf(t), new kn(l);
  }, Eu.version = "19.2.9", Eu;
}
var Kd;
function Km() {
  if (Kd) return Tf.exports;
  Kd = 1;
  function c() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(c);
      } catch (y) {
        console.error(y);
      }
  }
  return c(), Tf.exports = Vm(), Tf.exports;
}
var ny = Km();
function Of(c) {
  return Array.isArray(c?.results) ? c.results : Array.isArray(c?.rows) ? c.rows : [];
}
function Jm(c) {
  if (!c) return "";
  const y = [
    String(c.id ?? ""),
    String(c.encoding ?? ""),
    String(c.row_count ?? c.rowCount ?? ""),
    String(c.refreshed_at ?? c.refreshedAt ?? ""),
    String(c.generated_at ?? c.generatedAt ?? ""),
    String(c.status ?? ""),
    String(c.query ?? "")
  ], h = c.payload;
  return h != null ? typeof h == "string" ? y.push(`s:${h.length}`) : typeof h.byteLength == "number" && y.push(`b:${h.byteLength}`) : typeof c.payload_base64 == "string" && y.push(`p64:${c.payload_base64.length}`), y.join("|");
}
function Fn(c) {
  return String(c?.encoding || "") === "arrow_ipc";
}
function wm(c) {
  if (!c) return new Uint8Array();
  const y = c.payload;
  return y instanceof Uint8Array ? y : y instanceof ArrayBuffer ? new Uint8Array(y) : ArrayBuffer.isView(y) ? new Uint8Array(y.buffer, y.byteOffset, y.byteLength) : typeof y == "string" && c.payload_encoding === "base64" ? Jd(y) : typeof c.payload_base64 == "string" ? Jd(c.payload_base64) : new Uint8Array();
}
function Jd(c) {
  const y = String(c || "");
  if (typeof atob == "function") {
    const h = atob(y), o = new Uint8Array(h.length);
    for (let _ = 0; _ < h.length; _ += 1)
      o[_] = h.charCodeAt(_);
    return o;
  }
  if (typeof Buffer < "u")
    return new Uint8Array(Buffer.from(y, "base64"));
  throw new Error("base64 decoding is unavailable in this runtime");
}
let Df = null;
async function km() {
  return Df || (Df = $m()), Df;
}
async function Wm(c) {
  if (!Fn(c))
    throw new Error(`dashboard frame ${c?.id || "unknown"} is ${c?.encoding || "unencoded"}, not arrow_ipc`);
  const y = wm(c);
  return !y || y.byteLength === 0 ? { table: null, rows: [] } : (await km())(y, c);
}
async function $m() {
  const c = "apache-arrow";
  let y;
  try {
    y = await Fm(c);
  } catch (h) {
    const o = new Error(
      "ServiceRadar dashboard SDK could not load apache-arrow. Install apache-arrow as a dependency of your dashboard package, or call setArrowDecoder() to provide a custom decoder."
    );
    throw o.cause = h, o;
  }
  return (h) => {
    const o = y.tableFromIPC(h);
    return { table: o, rows: Im(o) };
  };
}
const Fm = (c) => import(
  /* @vite-ignore */
  /* webpackIgnore: true */
  c
);
function Im(c) {
  if (!c || typeof c.numRows != "number") return [];
  const y = c.numRows, h = new Array(y), _ = (c.schema?.fields || []).map((U) => U?.name).filter(Boolean);
  for (let U = 0; U < y; U += 1) {
    const R = c.get ? c.get(U) : null;
    if (!R) {
      h[U] = {};
      continue;
    }
    if (typeof R.toJSON == "function") {
      h[U] = R.toJSON();
      continue;
    }
    const C = {};
    for (const z of _) C[z] = R[z];
    h[U] = C;
  }
  return h;
}
function Pm({ map: c, mapboxgl: y, createRoot: h, options: o = {} }) {
  let _ = null, U = null, R = null;
  const C = {
    closeOnClick: o.closeOnClick !== !1,
    closeButton: o.closeButton !== !1,
    offset: o.offset,
    className: o.className,
    anchor: o.anchor,
    maxWidth: o.maxWidth,
    wrapContent: o.wrapContent
  };
  function z() {
    if (U) {
      try {
        U.unmount();
      } catch {
      }
      U = null;
    }
  }
  function v() {
    if (_) {
      if (R) {
        try {
          _.off?.("close", R);
        } catch {
        }
        R = null;
      }
      try {
        _.remove();
      } catch {
      }
      _ = null;
    }
  }
  function H() {
    z(), v();
  }
  function N($) {
    if (!c || !y?.Popup) return;
    const et = Array.isArray($?.coordinates) ? $.coordinates : null, ot = $?.content;
    if (_) {
      if (et && typeof _.setLngLat == "function") {
        const X = typeof _.getLngLat == "function" ? _.getLngLat() : null;
        (!X || X.lng !== et[0] || X.lat !== et[1]) && _.setLngLat(et);
      }
    } else {
      _ = new y.Popup({
        closeOnClick: C.closeOnClick,
        closeButton: C.closeButton,
        offset: C.offset,
        className: C.className,
        anchor: C.anchor,
        maxWidth: C.maxWidth
      }), R = () => {
        if (z(), _) {
          try {
            _.off?.("close", R);
          } catch {
          }
          R = null, _ = null;
        }
        o.onClose?.();
      }, _.on?.("close", R);
      const X = lh();
      typeof _.setDOMContent == "function" && _.setDOMContent(X), et && typeof _.setLngLat == "function" && _.setLngLat(et), typeof _.addTo == "function" && _.addTo(c), U = h(X);
    }
    U && U.render(eh(ot, C));
  }
  function G() {
    return _ !== null;
  }
  return { open: N, close: H, isOpen: G, get popup() {
    return _;
  } };
}
function th(c, y = {}) {
  const h = ti(), o = ah(), _ = uh(), U = Q.useRef(y);
  U.current = y;
  const R = Q.useRef(null), C = Q.useRef(!1), z = Q.useCallback(() => {
    if (R.current) return R.current;
    if (!c) return null;
    const N = h?.mapboxgl;
    return N?.Popup ? (R.current = Pm({
      map: c,
      mapboxgl: N,
      createRoot: U.current.createRoot || ny.createRoot,
      options: {
        ...U.current,
        wrapContent: (G) => In.createElement(
          cy,
          { host: o, api: _ },
          typeof U.current.wrapContent == "function" ? U.current.wrapContent(G) : G
        )
      }
    }), R.current) : (C.current || (C.current = !0, console.warn("[serviceradar-sdk] useMapPopup requires libraries.mapboxgl.Popup; popup is a no-op")), null);
  }, [c, h, o, _]), v = Q.useCallback((N) => {
    z()?.open(N);
  }, [z]), H = Q.useCallback(() => {
    R.current?.close();
  }, []);
  return Q.useEffect(() => () => {
    R.current?.close(), R.current = null;
  }, [c]), Q.useMemo(() => ({
    open: v,
    close: H,
    get popup() {
      return R.current?.popup ?? null;
    },
    get isOpen() {
      return !!R.current?.isOpen();
    }
  }), [v, H]);
}
function lh() {
  return typeof document < "u" && typeof document.createElement == "function" ? document.createElement("div") : { nodeType: 1, children: [], appendChild() {
  } };
}
function eh(c, y) {
  return typeof y.wrapContent == "function" ? y.wrapContent(c) : c;
}
const iy = Q.createContext(null);
function cy({ host: c, api: y, lifecycle: h, children: o }) {
  const _ = Q.useMemo(() => ({ host: c, api: y, lifecycle: h }), [c, y, h]);
  return In.createElement(iy.Provider, { value: _ }, o);
}
function ah() {
  return Ke().host;
}
function uh() {
  return Ke().api;
}
function nh() {
  const { api: c } = Ke(), y = Q.useRef({ frames: [], digests: [] }), h = Q.useCallback((U) => {
    const R = Array.isArray(U) ? U : [], C = R.map(Jm), z = y.current;
    if (z.frames.length === R.length) {
      let H = !0;
      for (let N = 0; N < R.length; N += 1)
        if (z.digests[N] !== C[N]) {
          H = !1;
          break;
        }
      if (H) return z.frames;
    }
    const v = R.map((H, N) => {
      const G = z.digests.indexOf(C[N]);
      return G >= 0 ? z.frames[G] : H;
    });
    return y.current = { frames: v, digests: C }, v;
  }, []), [o, _] = Q.useState(() => h(Uf(c)));
  return Q.useEffect(() => (_(h(Uf(c))), c?.onFrameUpdate?.(({ frames: U }) => {
    const R = Array.isArray(U) ? U : Uf(c), C = h(R);
    _((z) => z === C ? z : C);
  })), [c, h]), o;
}
function ih(c) {
  const y = nh(), h = String(c);
  return Q.useMemo(() => y.find((o) => String(o?.id) === h), [y, h]);
}
function Ve(c, y) {
  const h = ih(c);
  return oh(h, y);
}
function fy() {
  const { api: c } = Ke(), [y, h] = Q.useState(() => Rf(c));
  return Q.useEffect(() => (h(Rf(c)), c?.onThemeChange?.((o) => h(o || Rf(c)))), [c]), y;
}
function ch() {
  const { host: c } = Ke();
  return c?.settings || c?.instance?.settings || {};
}
function oy() {
  const { host: c, api: y } = Ke();
  return Q.useMemo(() => typeof y?.mapbox == "function" ? y.mapbox() || {} : c?.mapbox || {}, [c, y]);
}
function ti() {
  return Ke().api?.libraries || {};
}
function fh(c, y = {}) {
  return async function(o, _, U) {
    const R = !!y.waitForReady, C = y.signal;
    if (C?.aborted)
      return { destroy() {
      } };
    let z = null, v = !1, H = null, N = null;
    const G = R ? new Promise((Z, ht) => {
      H = Z, N = ht;
    }) : null;
    let $ = null, et = !1;
    function ot() {
      if (!et) {
        et = !0;
        try {
          wd(z);
        } finally {
          z = null, $?.unmount?.();
        }
      }
    }
    const X = () => {
      v || (v = !0, H?.()), ot();
    };
    C?.addEventListener?.("abort", X, { once: !0 });
    const k = R ? {
      onUncaughtError(Z) {
        if (!v) {
          v = !0, N(Z);
          return;
        }
        typeof reportError == "function" ? reportError(Z) : console.error(Z);
      }
    } : void 0;
    $ = ny.createRoot(o, k);
    const w = {
      ready(Z) {
        if (v) {
          Z && Z !== z && wd(Z);
          return;
        }
        v = !0, z = Z || null, H?.();
      }
    };
    if ($.render(
      In.createElement(
        cy,
        { host: _, api: U, lifecycle: w },
        In.createElement(c, { host: _, api: U })
      )
    ), R)
      try {
        await G;
      } catch (Z) {
        throw ot(), Z;
      } finally {
        C?.removeEventListener?.("abort", X);
      }
    else C?.aborted ? ot() : C?.removeEventListener?.("abort", X);
    return {
      destroy: ot
    };
  };
}
function Ke() {
  const c = Q.useContext(iy);
  if (!c) throw new Error("ServiceRadar dashboard hooks must be used inside DashboardProvider");
  return c;
}
function Uf(c) {
  return Array.isArray(c?.frames?.()) ? [...c.frames()] : [];
}
function Rf(c) {
  return c?.theme?.() || (c?.isDarkMode?.() ? "dark" : "light");
}
function wd(c) {
  c && (typeof c == "function" ? c() : typeof c.destroy == "function" && c.destroy());
}
const kd = /* @__PURE__ */ new WeakMap(), $n = /* @__PURE__ */ new WeakMap(), sy = Object.freeze([]);
function oh(c, y) {
  const h = y?.decode || "auto", o = y?.shape || null, _ = Array.isArray(y?.fallback) ? y.fallback : sy, U = Q.useMemo(() => c ? h === "arrow" ? $n.get(c) || _ : h === "json" || !Fn(c) ? Mu(c, Of(c), o) : $n.get(c) || _ : _, [c, h, o, _]), [R, C] = Q.useState(U);
  return Q.useEffect(() => {
    if (!c) {
      C(_);
      return;
    }
    if (h === "json" || h === "auto" && !Fn(c)) {
      C(Mu(c, Of(c), o));
      return;
    }
    if (!Fn(c)) {
      C(Mu(c, Of(c), o));
      return;
    }
    const z = $n.get(c);
    if (Array.isArray(z)) {
      C(Mu(c, z, o));
      return;
    }
    let v = !1;
    return Wm(c).then(({ rows: H }) => {
      v || ($n.set(c, H), C(Mu(c, H, o)));
    }).catch(() => {
      v || C(_);
    }), () => {
      v = !0;
    };
  }, [c, h, o, _]), R;
}
function Mu(c, y, h) {
  const o = Array.isArray(y) ? y : sy;
  if (!h) return o;
  let _ = kd.get(c);
  _ || (_ = /* @__PURE__ */ new Map(), kd.set(c, _));
  const U = _.get(h);
  if (U) return U;
  const R = o.map((C) => sh(C, h));
  return _.set(h, R), R;
}
function sh(c, y) {
  if (!c || typeof c != "object") return {};
  const h = {};
  for (const o of Object.keys(y)) {
    const _ = y[o];
    typeof _ == "function" ? h[o] = _(c) : typeof _ == "string" ? h[o] = c[_] : h[o] = c[o];
  }
  return h;
}
const Wd = Object.freeze({
  dark: Object.freeze({
    version: 8,
    name: "ServiceRadar dark fallback",
    sources: {},
    layers: [
      { id: "background", type: "background", paint: { "background-color": "#0f172a" } }
    ]
  }),
  light: Object.freeze({
    version: 8,
    name: "ServiceRadar light fallback",
    sources: {},
    layers: [
      { id: "background", type: "background", paint: { "background-color": "#f8fafc" } }
    ]
  })
}), rh = "pk.eyJ1Ijoic2VydmljZXJhZGFyIiwiYSI6ImNsb2NhbCJ9.local";
function dh(c = {}) {
  const y = ti(), h = oy(), o = fy(), _ = y.mapboxgl, U = ry(h.access_token || h.accessToken), R = bh(U), C = Q.useRef(null), z = Q.useRef({ map: null, viewState: null }), v = Q.useRef(c);
  v.current = c;
  const H = Q.useRef(null);
  Q.useRef(!1);
  const [N, G] = Q.useState(!1), [$, et] = Q.useState(() => Cf(c.initialViewState)), ot = Q.useCallback(() => {
    const X = [
      _ ? null : "mapboxgl"
    ].filter(Boolean);
    if (X.length > 0)
      throw new Error(`useMapboxMap: missing host libraries (${X.join(", ")}). The host must inject mapboxgl.`);
  }, [_]);
  return Q.useEffect(() => {
  }, [R]), Q.useEffect(() => {
    const X = C.current;
    if (!X) return;
    ot();
    const k = Cf(v.current.initialViewState), w = Fd(v.current.style, h, o, { hasAccessToken: R }), Z = Pd(w);
    Z && Id(_, { accessToken: U, hasMapboxToken: R, styleNeedsMapboxToken: Z }), H.current = ty(w);
    const ht = new _.Map({
      container: X,
      style: w,
      center: k.center,
      zoom: k.zoom,
      bearing: k.bearing,
      pitch: k.pitch,
      ...v.current.mapOptions
    });
    z.current = { map: ht, viewState: k };
    const dt = () => G(!0);
    ht.on("load", dt);
    const yt = Math.max(0, Number(v.current.viewportThrottleMs) || 0), K = () => {
      if (!z.current.map) return;
      const Yt = z.current.map.getCenter(), Gt = {
        center: [Yt.lng, Yt.lat],
        zoom: z.current.map.getZoom(),
        bearing: z.current.map.getBearing(),
        pitch: z.current.map.getPitch()
      };
      z.current.viewState = Gt, et(Gt), v.current.onViewStateChange?.(Gt);
    }, pt = yt > 0 ? Sh(K, yt) : K;
    return ht.on("moveend", pt), ht.on("zoomend", pt), () => {
      try {
        ht.off("load", dt), ht.off("moveend", pt), ht.off("zoomend", pt), pt.cancel?.(), ht.remove();
      } catch {
      }
      z.current = { map: null, viewState: null }, H.current = null, G(!1);
    };
  }, [_, ot]), Q.useEffect(() => {
    const X = z.current;
    if (!X.map || !N) return;
    const k = Fd(c.style, h, o, { hasAccessToken: R }), w = Pd(k);
    w && Id(_, { accessToken: U, hasMapboxToken: R, styleNeedsMapboxToken: w });
    const Z = ty(k);
    H.current !== Z && (X.map.setStyle(k, { diff: !0 }), H.current = Z);
  }, [c.style, h, o, N, R, U, _]), Q.useMemo(() => ({
    containerRef: C,
    ready: N,
    viewState: $,
    get map() {
      return z.current.map;
    },
    flyTo(X) {
      const k = z.current;
      if (!k.map || !X) return;
      const w = Cf(X, k.viewState || X);
      k.map.flyTo({
        center: w.center,
        zoom: w.zoom,
        bearing: w.bearing,
        pitch: w.pitch,
        ...X.options
      });
    }
  }), [N, $]);
}
function yh(c = {}) {
  const h = ti().MapboxOverlay, o = dh(c), _ = o.map, U = c.interleaved === !0, R = Q.useRef(null), [C, z] = Q.useState(0);
  return Q.useEffect(() => {
    if (!_) return;
    if (!h)
      throw new Error("useDeckMap: missing host libraries (MapboxOverlay). The host must inject @deck.gl/mapbox.");
    const v = new h({
      interleaved: U,
      layers: []
    });
    return _.addControl(v), R.current = v, z((H) => H + 1), () => {
      try {
        _.removeControl?.(v);
      } catch {
      }
      R.current = null, z((H) => H + 1);
    };
  }, [_, h, U]), Q.useMemo(() => ({
    containerRef: o.containerRef,
    ready: o.ready && !!R.current,
    viewState: o.viewState,
    get map() {
      return o.map;
    },
    get overlay() {
      return R.current;
    },
    flyTo: o.flyTo
  }), [o, C]);
}
function mh(c, y) {
  const h = ti(), o = Q.useRef(/* @__PURE__ */ new Map()), _ = Q.useRef(/* @__PURE__ */ new Map()), U = Q.useMemo(() => {
    if (!y) return [];
    const R = gh(y), C = /* @__PURE__ */ new Map();
    for (const z of R) {
      const v = z.id, H = h[z.kind];
      if (!H)
        throw new Error(`useDeckLayers: missing host library ${z.kind} for layer "${v}"`);
      const N = o.current.get(v);
      if (N && N.kind === z.kind && N.data === z.data && N.accessors === z.accessors && N.visualProps === z.visualProps && N.constructorRef === H) {
        C.set(v, N);
        continue;
      }
      const $ = ph(_, v, z.events), et = new H({
        id: v,
        data: z.data,
        ...Nf(z.accessors),
        ...Nf(z.visualProps),
        ...Nf($)
      });
      C.set(v, {
        kind: z.kind,
        data: z.data,
        accessors: z.accessors,
        visualProps: z.visualProps,
        constructorRef: H,
        layer: et
      });
    }
    return o.current = C, Array.from(C.values()).map((z) => z.layer);
  }, [y, h]);
  return Q.useEffect(() => {
    const R = c?.overlay;
    R && R.setProps({ layers: U });
  }, [c, U]), Q.useEffect(() => () => {
    o.current.clear(), _.current.clear();
  }, []), U;
}
function $d(c, y) {
  return { id: c, kind: "ScatterplotLayer", ...y };
}
function hh(c, y) {
  return { id: c, kind: "PolygonLayer", ...y };
}
function vh(c, y) {
  return { id: c, kind: "PathLayer", ...y };
}
function gh(c) {
  return Array.isArray(c) ? c.filter((y) => y && y.id && y.kind) : c && typeof c == "object" ? Object.entries(c).filter(([y, h]) => y && h && h.kind).map(([y, h]) => ({ id: y, ...h })) : [];
}
function Nf(c) {
  return !c || typeof c != "object" ? {} : c;
}
function Cf(c, y) {
  const h = y || { center: [-95, 40], zoom: 3, bearing: 0, pitch: 0 };
  return c ? {
    center: Array.isArray(c.center) && c.center.length === 2 ? [Number(c.center[0]), Number(c.center[1])] : h.center,
    zoom: Number.isFinite(c.zoom) ? c.zoom : h.zoom,
    bearing: Number.isFinite(c.bearing) ? c.bearing : h.bearing,
    pitch: Number.isFinite(c.pitch) ? c.pitch : h.pitch
  } : { ...h };
}
function Fd(c, y, h, o = {}) {
  if (Ra(c)) return Ru(c);
  if (typeof c == "string" && c.trim()) return Ou(c, h, o);
  if (Ra(y?.style)) return Ru(y.style);
  if (y?.style && typeof y.style == "string") return Ou(y.style, h, o);
  if (y?.styles && typeof y.styles == "object") {
    const U = y.styles[h] || y.styles.default;
    if (Ra(U)) return Ru(U);
    if (typeof U == "string" && U.trim()) return Ou(U, h, o);
  }
  const _ = h === "dark" ? y?.style_dark || y?.styleDark : y?.style_light || y?.styleLight;
  return Ra(_) ? Ru(_) : typeof _ == "string" && _.trim() ? Ou(_, h, o) : Ou(h === "dark" ? "mapbox://styles/mapbox/dark-v11" : "mapbox://styles/mapbox/light-v11", h, o);
}
function Ou(c, y, h) {
  return !h.hasAccessToken && /^mapbox:\/\//.test(String(c || "")) ? Ru(y === "dark" ? Wd.dark : Wd.light) : c;
}
function ry(c) {
  return String(c || "").trim();
}
function bh(c) {
  return /^pk\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(ry(c));
}
function Id(c, { accessToken: y, hasMapboxToken: h, styleNeedsMapboxToken: o }) {
  const _ = h ? y : rh;
  c.accessToken !== _ && (c.accessToken = _);
}
function Pd(c) {
  return typeof c == "string" ? /^mapbox:\/\//.test(c) : Ra(c) ? /(?:mapbox:\/\/|api\.mapbox\.com|tiles\.mapbox\.com)/.test(JSON.stringify(c)) : !1;
}
function ty(c) {
  return typeof c == "string" ? `url:${c}` : Ra(c) ? `json:${JSON.stringify(c)}` : String(c || "");
}
function Ra(c) {
  return c && typeof c == "object" && !Array.isArray(c);
}
function Ru(c) {
  return JSON.parse(JSON.stringify(c));
}
function Sh(c, y) {
  let h = null, o = null;
  function _(...U) {
    if (h != null) {
      o = U;
      return;
    }
    c.apply(null, U), h = setTimeout(() => {
      if (h = null, o) {
        const R = o;
        o = null, c.apply(null, R);
      }
    }, y);
  }
  return _.cancel = () => {
    h != null && clearTimeout(h), h = null, o = null;
  }, _;
}
function ph(c, y, h) {
  if (!h || typeof h != "object") return {};
  let o = c.current.get(y);
  o || (o = { handlers: {}, wrappers: {} }, c.current.set(y, o));
  const _ = {};
  for (const U of Object.keys(h))
    o.handlers[U] = h[U], o.wrappers[U] || (o.wrappers[U] = (...R) => o.handlers[U]?.(...R)), _[U] = o.wrappers[U];
  return _;
}
const _h = 37.7749, zh = -122.4194, Th = 15, Ah = 20, ly = 6371e3, Eh = 1, Mh = 1e5, ey = 48;
function Oh(c) {
  return !c || typeof c != "object" ? {} : c.tags && typeof c.tags == "object" ? c.tags : {};
}
function It(c, y, h) {
  if (c && c[y] !== void 0 && c[y] !== null && c[y] !== "") return c[y];
  const o = Oh(c);
  return o[y] !== void 0 && o[y] !== null && o[y] !== "" ? o[y] : h;
}
function Pt(c) {
  if (c == null || c === "") return null;
  const y = Number(c);
  return Number.isFinite(y) ? y : null;
}
function Pn(c, y) {
  return c !== null && y !== null && c >= -90 && c <= 90 && y >= -180 && y <= 180;
}
function dy(c, y) {
  const h = Pt(c);
  return h === null ? y : h > 0;
}
function li(c) {
  if (!c) return 0;
  const y = Date.parse(String(c));
  return Number.isFinite(y) ? y : 0;
}
function ay(c) {
  const y = li(c);
  return y ? new Date(y).toLocaleString() : "Unknown";
}
function Dh(c, y, h) {
  const o = c * Math.PI / 180, _ = Math.max(0.01, Math.cos(o)), U = [];
  for (let R = 0; R <= ey; R += 1) {
    const C = R / ey * Math.PI * 2, z = h * Math.sin(C) / ly * (180 / Math.PI), v = h * Math.cos(C) / (ly * _) * (180 / Math.PI);
    U.push([y + v, c + z]);
  }
  return U;
}
function Uh(c, y) {
  if (!c || typeof c != "object") return null;
  const h = String(c.id || `zone-${y + 1}`), o = String(c.name || h), _ = Array.isArray(c.pet_ids) ? c.pet_ids.map((H) => String(H)) : null, U = c.center_lat !== void 0 && c.center_lat !== null || c.center_lon !== void 0 && c.center_lon !== null || c.radius_m !== void 0 && c.radius_m !== null, R = c.polygon !== void 0 && c.polygon !== null;
  if (U === R) return null;
  if (R) {
    if (!Array.isArray(c.polygon) || c.polygon.length < 3) return null;
    const H = [];
    for (const $ of c.polygon) {
      if (!Array.isArray($) || $.length !== 2) return null;
      const et = Pt($[0]), ot = Pt($[1]);
      if (!Pn(ot, et)) return null;
      H.push([et, ot]);
    }
    const N = H[0], G = H[H.length - 1];
    return (N[0] !== G[0] || N[1] !== G[1]) && H.push([N[0], N[1]]), { id: h, name: o, petIds: _, ring: H, kind: "polygon" };
  }
  const C = Pt(c.center_lat), z = Pt(c.center_lon), v = Pt(c.radius_m);
  return !Pn(C, z) || v === null || v < Eh || v > Mh ? null : {
    id: h,
    name: o,
    petIds: _,
    ring: Dh(C, z, v),
    kind: "circle",
    radiusM: v
  };
}
function Rh(c) {
  let y = [];
  if (Array.isArray(c))
    y = c;
  else if (typeof c == "string" && c.trim() !== "")
    try {
      const h = JSON.parse(c);
      Array.isArray(h) && (y = h);
    } catch {
      y = [];
    }
  return y.map(Uh).filter(Boolean);
}
function Du(c, y) {
  const h = /* @__PURE__ */ new Map(), o = /* @__PURE__ */ new Map();
  for (const _ of c) {
    const U = It(_, y, null);
    if (U === null) continue;
    const R = String(U).trim();
    if (!R) continue;
    const C = li(_.timestamp), z = Pt(_.value);
    if (z === null) continue;
    const v = `${R}\0${C}`;
    o.has(v) || o.set(v, z);
    const H = h.get(R);
    (!H || C >= H.ts) && h.set(R, { value: z, ts: C });
  }
  return { latest: h, byObservation: o };
}
function Uu(c, y, h) {
  const o = c.byObservation.get(`${y}\0${h}`);
  if (o !== void 0) return o;
  const _ = c.latest.get(y);
  return _ ? _.value : null;
}
function Nh(c, y, h, o, _, U, R) {
  const C = Du(y, "pet_id"), z = Du(h, "pet_id"), v = Du(o, "pet_id"), H = Du(_, "pet_id"), N = Du(U, "pet_id"), G = /* @__PURE__ */ new Map();
  for (const X of c) {
    const k = It(X, "pet_id", null);
    if (k === null) continue;
    const w = String(k).trim();
    if (!w) continue;
    const Z = Pt(It(X, "latitude", null)), ht = Pt(It(X, "longitude", null));
    if (!Pn(Z, ht)) continue;
    const dt = li(X.timestamp), yt = dy(X.value, !0), K = Uu(v, w, dt), pt = Uu(H, w, dt), Yt = Uu(N, w, dt), Gt = {
      pet_id: w,
      pet_name: String(It(X, "pet_name", w)),
      household_id: String(It(X, "household_id", "")),
      area_name: String(It(X, "area_name", "Unknown")),
      zone_name: String(It(X, "zone_name", "Default")),
      activity_type: String(It(X, "activity_type", "UNKNOWN")),
      connection_type: String(It(X, "connection_type", "UNKNOWN")),
      in_allowed_zone: yt,
      lost_mode: K !== null && K > 0,
      distance_outside_zone_m: pt !== null && pt > 0 ? pt : 0,
      error_radius_m: Yt,
      latitude: Z,
      longitude: ht,
      timestamp: X.timestamp || "",
      ts: dt
    };
    G.has(w) || G.set(w, []), G.get(w).push(Gt);
  }
  const $ = [], et = [];
  for (const [X, k] of G.entries()) {
    k.sort((K, pt) => K.ts - pt.ts);
    const w = k[k.length - 1], Z = Uu(C, X, w.ts), ht = Uu(z, X, w.ts), dt = Z !== null && Z <= R;
    let yt = "ok";
    w.lost_mode ? yt = "lost" : w.in_allowed_zone ? dt && (yt = "low_battery") : yt = "breach", $.push({
      ...w,
      battery_percent: Z,
      daily_steps: ht,
      low_battery: dt,
      status: yt
    }), k.length >= 2 && et.push({
      pet_id: X,
      pet_name: w.pet_name,
      status: yt,
      path: k.map((K) => [K.longitude, K.latitude])
    });
  }
  const ot = { lost: 0, breach: 1, low_battery: 2, ok: 3 };
  return $.sort((X, k) => {
    const w = (ot[X.status] ?? 9) - (ot[k.status] ?? 9);
    return w !== 0 ? w : X.pet_name.localeCompare(k.pet_name);
  }), { pets: $, trails: et };
}
function Ch(c) {
  const y = /* @__PURE__ */ new Map();
  for (const h of c) {
    const o = It(h, "base_id", null);
    if (o === null) continue;
    const _ = String(o).trim();
    if (!_) continue;
    const U = Pt(It(h, "latitude", null)), R = Pt(It(h, "longitude", null));
    if (!Pn(U, R)) continue;
    const C = li(h.timestamp), z = y.get(_);
    (!z || C >= z.ts) && y.set(_, {
      base_id: _,
      base_name: String(It(h, "base_name", _)),
      household_id: String(It(h, "household_id", "")),
      online: dy(h.value, !1),
      latitude: U,
      longitude: R,
      timestamp: h.timestamp || "",
      ts: C
    });
  }
  return Array.from(y.values());
}
function Hh(c) {
  return c === "lost" || c === "breach" ? [220, 38, 38, 240] : c === "low_battery" ? [217, 119, 6, 240] : [16, 185, 129, 240];
}
function xh(c) {
  return c === "lost" || c === "breach" ? [239, 68, 68, 200] : c === "low_battery" ? [245, 158, 11, 185] : [52, 211, 153, 180];
}
function Bh(c) {
  return c === "lost" ? { label: "Lost Mode", bg: "rgba(220, 38, 38, 0.18)", fg: "#fca5a5", border: "rgba(220, 38, 38, 0.55)" } : c === "breach" ? { label: "Geofence Breach", bg: "rgba(220, 38, 38, 0.16)", fg: "#fca5a5", border: "rgba(220, 38, 38, 0.5)" } : c === "low_battery" ? { label: "Low Battery", bg: "rgba(217, 119, 6, 0.18)", fg: "#fcd34d", border: "rgba(217, 119, 6, 0.5)" } : { label: "Inside Zone", bg: "rgba(16, 185, 129, 0.16)", fg: "#6ee7b7", border: "rgba(16, 185, 129, 0.45)" };
}
function uy(c) {
  return c === "lost" || c === "breach" ? { label: c === "lost" ? "Lost Mode" : "Geofence Breach", bg: "#fee2e2", fg: "#991b1b", border: "#fca5a5" } : c === "low_battery" ? { label: "Low Battery", bg: "#fef3c7", fg: "#92400e", border: "#fcd34d" } : { label: "Inside Zone", bg: "#d1fae5", fg: "#065f46", border: "#6ee7b7" };
}
function jh() {
  const c = Ve("pet_locations", { decode: "auto" }), y = Ve("pet_battery", { decode: "auto" }), h = Ve("pet_steps", { decode: "auto" }), o = Ve("pet_lost_mode", { decode: "auto" }), _ = Ve("pet_distance_outside", { decode: "auto" }), U = Ve("pet_error_radius", { decode: "auto" }), R = Ve("base_stations", { decode: "auto" }), C = ch() || {}, z = oy() || {}, v = fy() === "dark", [H, N] = Q.useState(!0), [G, $] = Q.useState(null), et = Pt(C.low_battery_warn_pct) ?? Ah, ot = Pt(C.default_center_lat) ?? _h, X = Pt(C.default_center_lon) ?? zh, k = Pt(C.default_zoom) ?? Th, w = Q.useMemo(() => Rh(C.allowed_zones), [C.allowed_zones]), { pets: Z, trails: ht } = Q.useMemo(
    () => Nh(c, y, h, o, _, U, et),
    [c, y, h, o, _, U, et]
  ), dt = Q.useMemo(() => Ch(R), [R]), yt = Q.useMemo(() => {
    if (!G) return null;
    if (G.kind === "base") {
      const L = dt.find((lt) => lt.base_id === G.id);
      return L ? { kind: "base", item: L } : null;
    }
    const T = Z.find((L) => L.pet_id === G.id);
    return T ? { kind: "pet", item: T } : null;
  }, [G, Z, dt]), K = Q.useMemo(
    () => Z.filter((T) => T.status === "breach" || T.status === "lost"),
    [Z]
  ), pt = Q.useMemo(() => {
    const T = K.length > 0;
    return w.map((L) => {
      const lt = T && K.some((d) => L.petIds && L.petIds.length > 0 ? L.petIds.includes(d.pet_id) : d.zone_name === L.name || d.zone_name === "Default");
      return { ...L, breached: lt };
    });
  }, [w, K]), Yt = Q.useMemo(() => Z.length > 0 ? [Z[0].longitude, Z[0].latitude] : dt.length > 0 ? [dt[0].longitude, dt[0].latitude] : [X, ot], [Z, dt, X, ot]), Gt = yh({
    initialViewState: {
      center: Yt,
      zoom: k,
      bearing: 0,
      pitch: 0
    },
    viewportThrottleMs: 120
  }), Wt = th(Gt.map, {
    closeOnClick: !1,
    offset: 14,
    onClose: () => $(null)
  }), wt = Q.useCallback((T) => {
    const L = T?.object;
    L && $({ kind: "pet", id: L.pet_id });
  }, []), Bl = Q.useCallback((T) => {
    const L = T?.object;
    L && $({ kind: "base", id: L.base_id });
  }, []);
  mh(Gt, {
    allowed_zones: hh("tryfi-allowed-zones", {
      data: H ? pt : [],
      accessors: {
        getPolygon: (T) => T.ring,
        getFillColor: (T) => T.breached ? [239, 68, 68, 42] : [16, 185, 129, 36],
        getLineColor: (T) => T.breached ? [220, 38, 38, 220] : [16, 185, 129, 210],
        getLineWidth: 2
      },
      visualProps: {
        pickable: !1,
        filled: !0,
        stroked: !0,
        lineWidthUnits: "pixels",
        updateTriggers: {
          getFillColor: [K.length],
          getLineColor: [K.length]
        }
      }
    }),
    pet_trails: vh("tryfi-pet-trails", {
      data: ht,
      accessors: {
        getPath: (T) => T.path,
        getColor: (T) => xh(T.status),
        getWidth: 3
      },
      visualProps: {
        pickable: !1,
        widthUnits: "pixels",
        capRounded: !0,
        jointRounded: !0
      }
    }),
    base_stations: $d("tryfi-base-stations", {
      data: dt,
      accessors: {
        getPosition: (T) => [T.longitude, T.latitude],
        getRadius: 7,
        getFillColor: (T) => T.online ? [56, 189, 248, 235] : [100, 116, 139, 220],
        getLineColor: v ? [15, 23, 42, 255] : [255, 255, 255, 255]
      },
      visualProps: {
        pickable: !0,
        radiusUnits: "pixels",
        filled: !0,
        stroked: !0,
        lineWidthUnits: "pixels",
        getLineWidth: 2,
        updateTriggers: { getLineColor: [v] }
      },
      events: { onClick: Bl }
    }),
    pet_markers: $d("tryfi-pet-markers", {
      data: Z,
      accessors: {
        getPosition: (T) => [T.longitude, T.latitude],
        getRadius: (T) => T.status === "lost" || T.status === "breach" ? 11 : 9,
        getFillColor: (T) => Hh(T.status),
        getLineColor: v ? [15, 23, 42, 255] : [255, 255, 255, 255]
      },
      visualProps: {
        pickable: !0,
        radiusUnits: "pixels",
        filled: !0,
        stroked: !0,
        lineWidthUnits: "pixels",
        getLineWidth: 2.5,
        updateTriggers: { getLineColor: [v] }
      },
      events: { onClick: wt }
    })
  }), Q.useEffect(() => {
    if (!yt) {
      Wt.close(), G && $(null);
      return;
    }
    if (yt.kind === "base") {
      const lt = yt.item;
      Wt.open({
        coordinates: [lt.longitude, lt.latitude],
        content: /* @__PURE__ */ W.jsxs("div", { style: { minWidth: 190, fontSize: 12, lineHeight: 1.45, color: "#0f172a" }, children: [
          /* @__PURE__ */ W.jsx("div", { style: { fontWeight: 700, fontSize: 13 }, children: lt.base_name }),
          /* @__PURE__ */ W.jsxs("div", { style: { marginTop: 4 }, children: [
            "Status: ",
            /* @__PURE__ */ W.jsx("strong", { children: lt.online ? "Online" : "Offline" })
          ] }),
          /* @__PURE__ */ W.jsxs("div", { style: { color: "#475569", marginTop: 4 }, children: [
            "Last report: ",
            ay(lt.timestamp)
          ] })
        ] })
      });
      return;
    }
    const T = yt.item, L = uy(T.status);
    Wt.open({
      coordinates: [T.longitude, T.latitude],
      content: /* @__PURE__ */ W.jsxs("div", { style: { minWidth: 220, fontSize: 12, lineHeight: 1.45, color: "#0f172a" }, children: [
        /* @__PURE__ */ W.jsxs("div", { style: { display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8 }, children: [
          /* @__PURE__ */ W.jsx("strong", { style: { fontSize: 13 }, children: T.pet_name }),
          /* @__PURE__ */ W.jsx(
            "span",
            {
              style: {
                fontSize: 10,
                fontWeight: 600,
                padding: "2px 6px",
                borderRadius: 999,
                background: L.bg,
                color: L.fg,
                border: `1px solid ${L.border}`
              },
              children: L.label
            }
          )
        ] }),
        /* @__PURE__ */ W.jsxs("div", { style: { marginTop: 6, display: "grid", gridTemplateColumns: "1fr 1fr", gap: 4 }, children: [
          /* @__PURE__ */ W.jsxs("div", { children: [
            "Battery: ",
            /* @__PURE__ */ W.jsx("strong", { children: T.battery_percent !== null ? `${Math.round(T.battery_percent)}%` : "N/A" })
          ] }),
          /* @__PURE__ */ W.jsxs("div", { children: [
            "Steps: ",
            /* @__PURE__ */ W.jsx("strong", { children: T.daily_steps !== null ? Math.round(T.daily_steps).toLocaleString() : "N/A" })
          ] }),
          /* @__PURE__ */ W.jsxs("div", { children: [
            "Activity: ",
            /* @__PURE__ */ W.jsx("strong", { children: T.activity_type })
          ] }),
          /* @__PURE__ */ W.jsxs("div", { children: [
            "Link: ",
            /* @__PURE__ */ W.jsx("strong", { children: T.connection_type })
          ] })
        ] }),
        T.distance_outside_zone_m > 0 ? /* @__PURE__ */ W.jsxs("div", { style: { marginTop: 4, color: "#991b1b", fontWeight: 600 }, children: [
          "Outside zone by ",
          Math.round(T.distance_outside_zone_m),
          " m"
        ] }) : null,
        T.error_radius_m !== null ? /* @__PURE__ */ W.jsxs("div", { style: { marginTop: 4, color: "#475569" }, children: [
          "GPS accuracy: +/-",
          Math.round(T.error_radius_m),
          " m"
        ] }) : null,
        /* @__PURE__ */ W.jsxs("div", { style: { marginTop: 4, color: "#334155" }, children: [
          "Area: ",
          T.area_name,
          " (",
          T.zone_name,
          ")"
        ] }),
        /* @__PURE__ */ W.jsxs("div", { style: { marginTop: 2, color: "#64748b", fontSize: 11 }, children: [
          "Last report: ",
          ay(T.timestamp)
        ] })
      ] })
    });
  }, [G, yt, Wt]);
  const Ol = Q.useCallback((T) => {
    $({ kind: "pet", id: T.pet_id }), Gt.flyTo({ center: [T.longitude, T.latitude], zoom: Math.max(k, 15) });
  }, [Gt, k]), gt = v ? {
    bg: "#0f172a",
    panel: "rgba(15, 23, 42, 0.92)",
    card: "rgba(30, 41, 59, 0.88)",
    border: "rgba(148, 163, 184, 0.25)",
    text: "#e2e8f0",
    muted: "#94a3b8"
  } : {
    bg: "#e2e8f0",
    panel: "rgba(255, 255, 255, 0.94)",
    card: "rgba(248, 250, 252, 0.96)",
    border: "rgba(15, 23, 42, 0.14)",
    text: "#0f172a",
    muted: "#475569"
  }, E = !!(z && z.access_token), x = dt.filter((T) => T.online).length;
  return /* @__PURE__ */ W.jsxs(
    "div",
    {
      style: {
        position: "relative",
        height: "100%",
        width: "100%",
        minHeight: 480,
        background: gt.bg,
        color: gt.text,
        fontFamily: "ui-sans-serif, system-ui, sans-serif"
      },
      children: [
        /* @__PURE__ */ W.jsx("div", { ref: Gt.containerRef, style: { position: "absolute", inset: 0 } }),
        E ? null : /* @__PURE__ */ W.jsx(
          "div",
          {
            style: {
              position: "absolute",
              right: 16,
              bottom: 16,
              maxWidth: 300,
              padding: "8px 12px",
              borderRadius: 8,
              background: gt.panel,
              border: `1px solid ${gt.border}`,
              fontSize: 11,
              color: gt.muted
            },
            children: "Configure a Mapbox token in dashboard settings to display street basemap tiles."
          }
        ),
        /* @__PURE__ */ W.jsxs(
          "aside",
          {
            style: {
              position: "absolute",
              top: 16,
              left: 16,
              width: 296,
              maxHeight: "calc(100% - 32px)",
              overflow: "auto",
              display: "flex",
              flexDirection: "column",
              gap: 10,
              padding: 12,
              borderRadius: 10,
              background: gt.panel,
              border: `1px solid ${gt.border}`,
              boxShadow: "0 10px 30px rgba(0, 0, 0, 0.25)"
            },
            children: [
              /* @__PURE__ */ W.jsxs("div", { style: { display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8 }, children: [
                /* @__PURE__ */ W.jsxs("div", { children: [
                  /* @__PURE__ */ W.jsx("h1", { style: { margin: 0, fontSize: 14, fontWeight: 700 }, children: "TryFi Pet Map & Geofences" }),
                  /* @__PURE__ */ W.jsxs("div", { style: { fontSize: 11, color: gt.muted, marginTop: 2 }, children: [
                    Z.length,
                    " pets, ",
                    x,
                    "/",
                    dt.length,
                    " bases online"
                  ] })
                ] }),
                /* @__PURE__ */ W.jsx(
                  "button",
                  {
                    type: "button",
                    onClick: () => N((T) => !T),
                    style: {
                      padding: "4px 8px",
                      fontSize: 11,
                      fontWeight: 600,
                      borderRadius: 6,
                      border: `1px solid ${gt.border}`,
                      background: H ? "rgba(16, 185, 129, 0.18)" : "transparent",
                      color: gt.text,
                      cursor: "pointer"
                    },
                    children: H ? "Hide Zones" : "Show Zones"
                  }
                )
              ] }),
              K.length > 0 ? /* @__PURE__ */ W.jsxs(
                "div",
                {
                  role: "alert",
                  style: {
                    padding: "8px 10px",
                    borderRadius: 8,
                    background: v ? "rgba(127, 29, 29, 0.55)" : "#fee2e2",
                    border: "1px solid rgba(220, 38, 38, 0.55)",
                    color: v ? "#fecaca" : "#991b1b",
                    fontSize: 12
                  },
                  children: [
                    /* @__PURE__ */ W.jsx("strong", { children: "Active Alert:" }),
                    " ",
                    K.map((T) => T.status === "lost" ? `${T.pet_name} (Lost Mode)` : `${T.pet_name} (${Math.round(T.distance_outside_zone_m)} m outside zone)`).join(", ")
                  ]
                }
              ) : null,
              /* @__PURE__ */ W.jsxs("div", { style: { display: "flex", flexDirection: "column", gap: 8 }, children: [
                Z.length === 0 ? /* @__PURE__ */ W.jsx("div", { style: { fontSize: 12, color: gt.muted, padding: "8px 0" }, children: "No pet collar telemetry received in the selected window." }) : null,
                Z.map((T) => {
                  const L = v ? Bh(T.status) : uy(T.status), lt = G?.kind === "pet" && G.id === T.pet_id;
                  return /* @__PURE__ */ W.jsxs(
                    "button",
                    {
                      type: "button",
                      onClick: () => Ol(T),
                      style: {
                        textAlign: "left",
                        width: "100%",
                        padding: "9px 10px",
                        borderRadius: 8,
                        border: lt ? "1px solid #38bdf8" : `1px solid ${gt.border}`,
                        background: gt.card,
                        color: gt.text,
                        cursor: "pointer"
                      },
                      children: [
                        /* @__PURE__ */ W.jsxs("div", { style: { display: "flex", alignItems: "center", justifyContent: "space-between", gap: 6 }, children: [
                          /* @__PURE__ */ W.jsx("span", { style: { fontWeight: 700, fontSize: 13 }, children: T.pet_name }),
                          /* @__PURE__ */ W.jsx(
                            "span",
                            {
                              style: {
                                fontSize: 10,
                                fontWeight: 600,
                                padding: "2px 6px",
                                borderRadius: 999,
                                background: L.bg,
                                color: L.fg,
                                border: `1px solid ${L.border}`
                              },
                              children: L.label
                            }
                          )
                        ] }),
                        /* @__PURE__ */ W.jsxs(
                          "div",
                          {
                            style: {
                              marginTop: 5,
                              display: "flex",
                              flexWrap: "wrap",
                              gap: "4px 10px",
                              fontSize: 11,
                              color: gt.muted
                            },
                            children: [
                              /* @__PURE__ */ W.jsxs("span", { children: [
                                "Bat: ",
                                T.battery_percent !== null ? `${Math.round(T.battery_percent)}%` : "N/A"
                              ] }),
                              /* @__PURE__ */ W.jsxs("span", { children: [
                                "Steps: ",
                                T.daily_steps !== null ? Math.round(T.daily_steps).toLocaleString() : "N/A"
                              ] }),
                              /* @__PURE__ */ W.jsx("span", { children: T.area_name })
                            ]
                          }
                        ),
                        T.distance_outside_zone_m > 0 ? /* @__PURE__ */ W.jsxs("div", { style: { marginTop: 4, fontSize: 11, fontWeight: 600, color: v ? "#fca5a5" : "#991b1b" }, children: [
                          Math.round(T.distance_outside_zone_m),
                          " m outside allowed zone"
                        ] }) : null
                      ]
                    },
                    T.pet_id
                  );
                })
              ] }),
              /* @__PURE__ */ W.jsxs("div", { style: { fontSize: 11, color: gt.muted, borderTop: `1px solid ${gt.border}`, paddingTop: 8 }, children: [
                w.length,
                " configured geofence zone",
                w.length === 1 ? "" : "s",
                ". Click a pet or base to inspect details."
              ] })
            ]
          }
        )
      ]
    }
  );
}
const qh = fh(jh, { waitForReady: !0 });
export {
  qh as default,
  qh as mountDashboard
};

function Zm(c) {
  return c && c.__esModule && Object.prototype.hasOwnProperty.call(c, "default") ? c.default : c;
}
var Sf = { exports: {} }, Tu = {};
var qd;
function Vm() {
  if (qd) return Tu;
  qd = 1;
  var c = /* @__PURE__ */ Symbol.for("react.transitional.element"), y = /* @__PURE__ */ Symbol.for("react.fragment");
  function h(o, p, U) {
    var D = null;
    if (U !== void 0 && (D = "" + U), p.key !== void 0 && (D = "" + p.key), "key" in p) {
      U = {};
      for (var C in p)
        C !== "key" && (U[C] = p[C]);
    } else U = p;
    return p = U.ref, {
      $$typeof: c,
      type: o,
      key: D,
      ref: p !== void 0 ? p : null,
      props: U
    };
  }
  return Tu.Fragment = y, Tu.jsx = h, Tu.jsxs = h, Tu;
}
var Yd;
function Km() {
  return Yd || (Yd = 1, Sf.exports = Vm()), Sf.exports;
}
var J = Km(), pf = { exports: {} }, w = {};
var Gd;
function Jm() {
  if (Gd) return w;
  Gd = 1;
  var c = /* @__PURE__ */ Symbol.for("react.transitional.element"), y = /* @__PURE__ */ Symbol.for("react.portal"), h = /* @__PURE__ */ Symbol.for("react.fragment"), o = /* @__PURE__ */ Symbol.for("react.strict_mode"), p = /* @__PURE__ */ Symbol.for("react.profiler"), U = /* @__PURE__ */ Symbol.for("react.consumer"), D = /* @__PURE__ */ Symbol.for("react.context"), C = /* @__PURE__ */ Symbol.for("react.forward_ref"), z = /* @__PURE__ */ Symbol.for("react.suspense"), v = /* @__PURE__ */ Symbol.for("react.memo"), N = /* @__PURE__ */ Symbol.for("react.lazy"), R = /* @__PURE__ */ Symbol.for("react.activity"), q = Symbol.iterator;
  function $(d) {
    return d === null || typeof d != "object" ? null : (d = q && d[q] || d["@@iterator"], typeof d == "function" ? d : null);
  }
  var P = {
    isMounted: function() {
      return !1;
    },
    enqueueForceUpdate: function() {
    },
    enqueueReplaceState: function() {
    },
    enqueueSetState: function() {
    }
  }, et = Object.assign, X = {};
  function k(d, O, j) {
    this.props = d, this.context = O, this.refs = X, this.updater = j || P;
  }
  k.prototype.isReactComponent = {}, k.prototype.setState = function(d, O) {
    if (typeof d != "object" && typeof d != "function" && d != null)
      throw Error(
        "takes an object of state variables to update or a function which returns an object of state variables."
      );
    this.updater.enqueueSetState(this, d, O, "setState");
  }, k.prototype.forceUpdate = function(d) {
    this.updater.enqueueForceUpdate(this, d, "forceUpdate");
  };
  function at() {
  }
  at.prototype = k.prototype;
  function V(d, O, j) {
    this.props = d, this.context = O, this.refs = X, this.updater = j || P;
  }
  var lt = V.prototype = new at();
  lt.constructor = V, et(lt, k.prototype), lt.isPureReactComponent = !0;
  var Xt = Array.isArray;
  function zt() {
  }
  var W = { H: null, A: null, T: null, S: null }, Dt = Object.prototype.hasOwnProperty;
  function kt(d, O, j) {
    var Y = j.ref;
    return {
      $$typeof: c,
      type: d,
      key: O,
      ref: Y !== void 0 ? Y : null,
      props: j
    };
  }
  function gl(d, O) {
    return kt(d.type, O, d.props);
  }
  function gt(d) {
    return typeof d == "object" && d !== null && d.$$typeof === c;
  }
  function Wt(d) {
    var O = { "=": "=0", ":": "=2" };
    return "$" + d.replace(/[=:]/g, function(j) {
      return O[j];
    });
  }
  var jl = /\/+/g;
  function H(d, O) {
    return typeof d == "object" && d !== null && d.key != null ? Wt("" + d.key) : O.toString(36);
  }
  function st(d) {
    switch (d.status) {
      case "fulfilled":
        return d.value;
      case "rejected":
        throw d.reason;
      default:
        switch (typeof d.status == "string" ? d.then(zt, zt) : (d.status = "pending", d.then(
          function(O) {
            d.status === "pending" && (d.status = "fulfilled", d.value = O);
          },
          function(O) {
            d.status === "pending" && (d.status = "rejected", d.reason = O);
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
  function T(d, O, j, Y, F) {
    var ut = typeof d;
    (ut === "undefined" || ut === "boolean") && (d = null);
    var mt = !1;
    if (d === null) mt = !0;
    else
      switch (ut) {
        case "bigint":
        case "string":
        case "number":
          mt = !0;
          break;
        case "object":
          switch (d.$$typeof) {
            case c:
            case y:
              mt = !0;
              break;
            case N:
              return mt = d._init, T(
                mt(d._payload),
                O,
                j,
                Y,
                F
              );
          }
      }
    if (mt)
      return F = F(d), mt = Y === "" ? "." + H(d, 0) : Y, Xt(F) ? (j = "", mt != null && (j = mt.replace(jl, "$&/") + "/"), T(F, O, j, "", function(Ra) {
        return Ra;
      })) : F != null && (gt(F) && (F = gl(
        F,
        j + (F.key == null || d && d.key === F.key ? "" : ("" + F.key).replace(
          jl,
          "$&/"
        ) + "/") + mt
      )), O.push(F)), 1;
    mt = 0;
    var It = Y === "" ? "." : Y + ":";
    if (Xt(d))
      for (var Nt = 0; Nt < d.length; Nt++)
        Y = d[Nt], ut = It + H(Y, Nt), mt += T(
          Y,
          O,
          j,
          ut,
          F
        );
    else if (Nt = $(d), typeof Nt == "function")
      for (d = Nt.call(d), Nt = 0; !(Y = d.next()).done; )
        Y = Y.value, ut = It + H(Y, Nt++), mt += T(
          Y,
          O,
          j,
          ut,
          F
        );
    else if (ut === "object") {
      if (typeof d.then == "function")
        return T(
          st(d),
          O,
          j,
          Y,
          F
        );
      throw O = String(d), Error(
        "Objects are not valid as a React child (found: " + (O === "[object Object]" ? "object with keys {" + Object.keys(d).join(", ") + "}" : O) + "). If you meant to render a collection of children, use an array instead."
      );
    }
    return mt;
  }
  function B(d, O, j) {
    if (d == null) return d;
    var Y = [], F = 0;
    return T(d, Y, "", "", function(ut) {
      return O.call(j, ut, F++);
    }), Y;
  }
  function K(d) {
    if (d._status === -1) {
      var O = d._result;
      O = O(), O.then(
        function(j) {
          (d._status === 0 || d._status === -1) && (d._status = 1, d._result = j);
        },
        function(j) {
          (d._status === 0 || d._status === -1) && (d._status = 2, d._result = j);
        }
      ), d._status === -1 && (d._status = 0, d._result = O);
    }
    if (d._status === 1) return d._result.default;
    throw d._result;
  }
  var bt = typeof reportError == "function" ? reportError : function(d) {
    if (typeof window == "object" && typeof window.ErrorEvent == "function") {
      var O = new window.ErrorEvent("error", {
        bubbles: !0,
        cancelable: !0,
        message: typeof d == "object" && d !== null && typeof d.message == "string" ? String(d.message) : String(d),
        error: d
      });
      if (!window.dispatchEvent(O)) return;
    } else if (typeof process == "object" && typeof process.emit == "function") {
      process.emit("uncaughtException", d);
      return;
    }
    console.error(d);
  }, Tt = {
    map: B,
    forEach: function(d, O, j) {
      B(
        d,
        function() {
          O.apply(this, arguments);
        },
        j
      );
    },
    count: function(d) {
      var O = 0;
      return B(d, function() {
        O++;
      }), O;
    },
    toArray: function(d) {
      return B(d, function(O) {
        return O;
      }) || [];
    },
    only: function(d) {
      if (!gt(d))
        throw Error(
          "React.Children.only expected to receive a single React element child."
        );
      return d;
    }
  };
  return w.Activity = R, w.Children = Tt, w.Component = k, w.Fragment = h, w.Profiler = p, w.PureComponent = V, w.StrictMode = o, w.Suspense = z, w.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = W, w.__COMPILER_RUNTIME = {
    __proto__: null,
    c: function(d) {
      return W.H.useMemoCache(d);
    }
  }, w.cache = function(d) {
    return function() {
      return d.apply(null, arguments);
    };
  }, w.cacheSignal = function() {
    return null;
  }, w.cloneElement = function(d, O, j) {
    if (d == null)
      throw Error(
        "The argument must be a React element, but you passed " + d + "."
      );
    var Y = et({}, d.props), F = d.key;
    if (O != null)
      for (ut in O.key !== void 0 && (F = "" + O.key), O)
        !Dt.call(O, ut) || ut === "key" || ut === "__self" || ut === "__source" || ut === "ref" && O.ref === void 0 || (Y[ut] = O[ut]);
    var ut = arguments.length - 2;
    if (ut === 1) Y.children = j;
    else if (1 < ut) {
      for (var mt = Array(ut), It = 0; It < ut; It++)
        mt[It] = arguments[It + 2];
      Y.children = mt;
    }
    return kt(d.type, F, Y);
  }, w.createContext = function(d) {
    return d = {
      $$typeof: D,
      _currentValue: d,
      _currentValue2: d,
      _threadCount: 0,
      Provider: null,
      Consumer: null
    }, d.Provider = d, d.Consumer = {
      $$typeof: U,
      _context: d
    }, d;
  }, w.createElement = function(d, O, j) {
    var Y, F = {}, ut = null;
    if (O != null)
      for (Y in O.key !== void 0 && (ut = "" + O.key), O)
        Dt.call(O, Y) && Y !== "key" && Y !== "__self" && Y !== "__source" && (F[Y] = O[Y]);
    var mt = arguments.length - 2;
    if (mt === 1) F.children = j;
    else if (1 < mt) {
      for (var It = Array(mt), Nt = 0; Nt < mt; Nt++)
        It[Nt] = arguments[Nt + 2];
      F.children = It;
    }
    if (d && d.defaultProps)
      for (Y in mt = d.defaultProps, mt)
        F[Y] === void 0 && (F[Y] = mt[Y]);
    return kt(d, ut, F);
  }, w.createRef = function() {
    return { current: null };
  }, w.forwardRef = function(d) {
    return { $$typeof: C, render: d };
  }, w.isValidElement = gt, w.lazy = function(d) {
    return {
      $$typeof: N,
      _payload: { _status: -1, _result: d },
      _init: K
    };
  }, w.memo = function(d, O) {
    return {
      $$typeof: v,
      type: d,
      compare: O === void 0 ? null : O
    };
  }, w.startTransition = function(d) {
    var O = W.T, j = {};
    W.T = j;
    try {
      var Y = d(), F = W.S;
      F !== null && F(j, Y), typeof Y == "object" && Y !== null && typeof Y.then == "function" && Y.then(zt, bt);
    } catch (ut) {
      bt(ut);
    } finally {
      O !== null && j.types !== null && (O.types = j.types), W.T = O;
    }
  }, w.unstable_useCacheRefresh = function() {
    return W.H.useCacheRefresh();
  }, w.use = function(d) {
    return W.H.use(d);
  }, w.useActionState = function(d, O, j) {
    return W.H.useActionState(d, O, j);
  }, w.useCallback = function(d, O) {
    return W.H.useCallback(d, O);
  }, w.useContext = function(d) {
    return W.H.useContext(d);
  }, w.useDebugValue = function() {
  }, w.useDeferredValue = function(d, O) {
    return W.H.useDeferredValue(d, O);
  }, w.useEffect = function(d, O) {
    return W.H.useEffect(d, O);
  }, w.useEffectEvent = function(d) {
    return W.H.useEffectEvent(d);
  }, w.useId = function() {
    return W.H.useId();
  }, w.useImperativeHandle = function(d, O, j) {
    return W.H.useImperativeHandle(d, O, j);
  }, w.useInsertionEffect = function(d, O) {
    return W.H.useInsertionEffect(d, O);
  }, w.useLayoutEffect = function(d, O) {
    return W.H.useLayoutEffect(d, O);
  }, w.useMemo = function(d, O) {
    return W.H.useMemo(d, O);
  }, w.useOptimistic = function(d, O) {
    return W.H.useOptimistic(d, O);
  }, w.useReducer = function(d, O, j) {
    return W.H.useReducer(d, O, j);
  }, w.useRef = function(d) {
    return W.H.useRef(d);
  }, w.useState = function(d) {
    return W.H.useState(d);
  }, w.useSyncExternalStore = function(d, O, j) {
    return W.H.useSyncExternalStore(
      d,
      O,
      j
    );
  }, w.useTransition = function() {
    return W.H.useTransition();
  }, w.version = "19.2.9", w;
}
var Xd;
function Hf() {
  return Xd || (Xd = 1, pf.exports = Jm()), pf.exports;
}
var Q = Hf();
const Fn = /* @__PURE__ */ Zm(Q);
var _f = { exports: {} }, Au = {}, zf = { exports: {} }, Tf = {};
var Qd;
function wm() {
  return Qd || (Qd = 1, (function(c) {
    function y(T, B) {
      var K = T.length;
      T.push(B);
      t: for (; 0 < K; ) {
        var bt = K - 1 >>> 1, Tt = T[bt];
        if (0 < p(Tt, B))
          T[bt] = B, T[K] = Tt, K = bt;
        else break t;
      }
    }
    function h(T) {
      return T.length === 0 ? null : T[0];
    }
    function o(T) {
      if (T.length === 0) return null;
      var B = T[0], K = T.pop();
      if (K !== B) {
        T[0] = K;
        t: for (var bt = 0, Tt = T.length, d = Tt >>> 1; bt < d; ) {
          var O = 2 * (bt + 1) - 1, j = T[O], Y = O + 1, F = T[Y];
          if (0 > p(j, K))
            Y < Tt && 0 > p(F, j) ? (T[bt] = F, T[Y] = K, bt = Y) : (T[bt] = j, T[O] = K, bt = O);
          else if (Y < Tt && 0 > p(F, K))
            T[bt] = F, T[Y] = K, bt = Y;
          else break t;
        }
      }
      return B;
    }
    function p(T, B) {
      var K = T.sortIndex - B.sortIndex;
      return K !== 0 ? K : T.id - B.id;
    }
    if (c.unstable_now = void 0, typeof performance == "object" && typeof performance.now == "function") {
      var U = performance;
      c.unstable_now = function() {
        return U.now();
      };
    } else {
      var D = Date, C = D.now();
      c.unstable_now = function() {
        return D.now() - C;
      };
    }
    var z = [], v = [], N = 1, R = null, q = 3, $ = !1, P = !1, et = !1, X = !1, k = typeof setTimeout == "function" ? setTimeout : null, at = typeof clearTimeout == "function" ? clearTimeout : null, V = typeof setImmediate < "u" ? setImmediate : null;
    function lt(T) {
      for (var B = h(v); B !== null; ) {
        if (B.callback === null) o(v);
        else if (B.startTime <= T)
          o(v), B.sortIndex = B.expirationTime, y(z, B);
        else break;
        B = h(v);
      }
    }
    function Xt(T) {
      if (et = !1, lt(T), !P)
        if (h(z) !== null)
          P = !0, zt || (zt = !0, Wt());
        else {
          var B = h(v);
          B !== null && st(Xt, B.startTime - T);
        }
    }
    var zt = !1, W = -1, Dt = 5, kt = -1;
    function gl() {
      return X ? !0 : !(c.unstable_now() - kt < Dt);
    }
    function gt() {
      if (X = !1, zt) {
        var T = c.unstable_now();
        kt = T;
        var B = !0;
        try {
          t: {
            P = !1, et && (et = !1, at(W), W = -1), $ = !0;
            var K = q;
            try {
              l: {
                for (lt(T), R = h(z); R !== null && !(R.expirationTime > T && gl()); ) {
                  var bt = R.callback;
                  if (typeof bt == "function") {
                    R.callback = null, q = R.priorityLevel;
                    var Tt = bt(
                      R.expirationTime <= T
                    );
                    if (T = c.unstable_now(), typeof Tt == "function") {
                      R.callback = Tt, lt(T), B = !0;
                      break l;
                    }
                    R === h(z) && o(z), lt(T);
                  } else o(z);
                  R = h(z);
                }
                if (R !== null) B = !0;
                else {
                  var d = h(v);
                  d !== null && st(
                    Xt,
                    d.startTime - T
                  ), B = !1;
                }
              }
              break t;
            } finally {
              R = null, q = K, $ = !1;
            }
            B = void 0;
          }
        } finally {
          B ? Wt() : zt = !1;
        }
      }
    }
    var Wt;
    if (typeof V == "function")
      Wt = function() {
        V(gt);
      };
    else if (typeof MessageChannel < "u") {
      var jl = new MessageChannel(), H = jl.port2;
      jl.port1.onmessage = gt, Wt = function() {
        H.postMessage(null);
      };
    } else
      Wt = function() {
        k(gt, 0);
      };
    function st(T, B) {
      W = k(function() {
        T(c.unstable_now());
      }, B);
    }
    c.unstable_IdlePriority = 5, c.unstable_ImmediatePriority = 1, c.unstable_LowPriority = 4, c.unstable_NormalPriority = 3, c.unstable_Profiling = null, c.unstable_UserBlockingPriority = 2, c.unstable_cancelCallback = function(T) {
      T.callback = null;
    }, c.unstable_forceFrameRate = function(T) {
      0 > T || 125 < T ? console.error(
        "forceFrameRate takes a positive int between 0 and 125, forcing frame rates higher than 125 fps is not supported"
      ) : Dt = 0 < T ? Math.floor(1e3 / T) : 5;
    }, c.unstable_getCurrentPriorityLevel = function() {
      return q;
    }, c.unstable_next = function(T) {
      switch (q) {
        case 1:
        case 2:
        case 3:
          var B = 3;
          break;
        default:
          B = q;
      }
      var K = q;
      q = B;
      try {
        return T();
      } finally {
        q = K;
      }
    }, c.unstable_requestPaint = function() {
      X = !0;
    }, c.unstable_runWithPriority = function(T, B) {
      switch (T) {
        case 1:
        case 2:
        case 3:
        case 4:
        case 5:
          break;
        default:
          T = 3;
      }
      var K = q;
      q = T;
      try {
        return B();
      } finally {
        q = K;
      }
    }, c.unstable_scheduleCallback = function(T, B, K) {
      var bt = c.unstable_now();
      switch (typeof K == "object" && K !== null ? (K = K.delay, K = typeof K == "number" && 0 < K ? bt + K : bt) : K = bt, T) {
        case 1:
          var Tt = -1;
          break;
        case 2:
          Tt = 250;
          break;
        case 5:
          Tt = 1073741823;
          break;
        case 4:
          Tt = 1e4;
          break;
        default:
          Tt = 5e3;
      }
      return Tt = K + Tt, T = {
        id: N++,
        callback: B,
        priorityLevel: T,
        startTime: K,
        expirationTime: Tt,
        sortIndex: -1
      }, K > bt ? (T.sortIndex = K, y(v, T), h(z) === null && T === h(v) && (et ? (at(W), W = -1) : et = !0, st(Xt, K - bt))) : (T.sortIndex = Tt, y(z, T), P || $ || (P = !0, zt || (zt = !0, Wt()))), T;
    }, c.unstable_shouldYield = gl, c.unstable_wrapCallback = function(T) {
      var B = q;
      return function() {
        var K = q;
        q = B;
        try {
          return T.apply(this, arguments);
        } finally {
          q = K;
        }
      };
    };
  })(Tf)), Tf;
}
var Ld;
function km() {
  return Ld || (Ld = 1, zf.exports = wm()), zf.exports;
}
var Af = { exports: {} }, $t = {};
var Zd;
function Wm() {
  if (Zd) return $t;
  Zd = 1;
  var c = Hf();
  function y(z) {
    var v = "https://react.dev/errors/" + z;
    if (1 < arguments.length) {
      v += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var N = 2; N < arguments.length; N++)
        v += "&args[]=" + encodeURIComponent(arguments[N]);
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
  }, p = /* @__PURE__ */ Symbol.for("react.portal");
  function U(z, v, N) {
    var R = 3 < arguments.length && arguments[3] !== void 0 ? arguments[3] : null;
    return {
      $$typeof: p,
      key: R == null ? null : "" + R,
      children: z,
      containerInfo: v,
      implementation: N
    };
  }
  var D = c.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE;
  function C(z, v) {
    if (z === "font") return "";
    if (typeof v == "string")
      return v === "use-credentials" ? v : "";
  }
  return $t.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = o, $t.createPortal = function(z, v) {
    var N = 2 < arguments.length && arguments[2] !== void 0 ? arguments[2] : null;
    if (!v || v.nodeType !== 1 && v.nodeType !== 9 && v.nodeType !== 11)
      throw Error(y(299));
    return U(z, v, null, N);
  }, $t.flushSync = function(z) {
    var v = D.T, N = o.p;
    try {
      if (D.T = null, o.p = 2, z) return z();
    } finally {
      D.T = v, o.p = N, o.d.f();
    }
  }, $t.preconnect = function(z, v) {
    typeof z == "string" && (v ? (v = v.crossOrigin, v = typeof v == "string" ? v === "use-credentials" ? v : "" : void 0) : v = null, o.d.C(z, v));
  }, $t.prefetchDNS = function(z) {
    typeof z == "string" && o.d.D(z);
  }, $t.preinit = function(z, v) {
    if (typeof z == "string" && v && typeof v.as == "string") {
      var N = v.as, R = C(N, v.crossOrigin), q = typeof v.integrity == "string" ? v.integrity : void 0, $ = typeof v.fetchPriority == "string" ? v.fetchPriority : void 0;
      N === "style" ? o.d.S(
        z,
        typeof v.precedence == "string" ? v.precedence : void 0,
        {
          crossOrigin: R,
          integrity: q,
          fetchPriority: $
        }
      ) : N === "script" && o.d.X(z, {
        crossOrigin: R,
        integrity: q,
        fetchPriority: $,
        nonce: typeof v.nonce == "string" ? v.nonce : void 0
      });
    }
  }, $t.preinitModule = function(z, v) {
    if (typeof z == "string")
      if (typeof v == "object" && v !== null) {
        if (v.as == null || v.as === "script") {
          var N = C(
            v.as,
            v.crossOrigin
          );
          o.d.M(z, {
            crossOrigin: N,
            integrity: typeof v.integrity == "string" ? v.integrity : void 0,
            nonce: typeof v.nonce == "string" ? v.nonce : void 0
          });
        }
      } else v == null && o.d.M(z);
  }, $t.preload = function(z, v) {
    if (typeof z == "string" && typeof v == "object" && v !== null && typeof v.as == "string") {
      var N = v.as, R = C(N, v.crossOrigin);
      o.d.L(z, N, {
        crossOrigin: R,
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
  }, $t.preloadModule = function(z, v) {
    if (typeof z == "string")
      if (v) {
        var N = C(v.as, v.crossOrigin);
        o.d.m(z, {
          as: typeof v.as == "string" && v.as !== "script" ? v.as : void 0,
          crossOrigin: N,
          integrity: typeof v.integrity == "string" ? v.integrity : void 0
        });
      } else o.d.m(z);
  }, $t.requestFormReset = function(z) {
    o.d.r(z);
  }, $t.unstable_batchedUpdates = function(z, v) {
    return z(v);
  }, $t.useFormState = function(z, v, N) {
    return D.H.useFormState(z, v, N);
  }, $t.useFormStatus = function() {
    return D.H.useHostTransitionStatus();
  }, $t.version = "19.2.9", $t;
}
var Vd;
function $m() {
  if (Vd) return Af.exports;
  Vd = 1;
  function c() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(c);
      } catch (y) {
        console.error(y);
      }
  }
  return c(), Af.exports = Wm(), Af.exports;
}
var Kd;
function Fm() {
  if (Kd) return Au;
  Kd = 1;
  var c = km(), y = Hf(), h = $m();
  function o(t) {
    var l = "https://react.dev/errors/" + t;
    if (1 < arguments.length) {
      l += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var e = 2; e < arguments.length; e++)
        l += "&args[]=" + encodeURIComponent(arguments[e]);
    }
    return "Minified React error #" + t + "; visit " + l + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function p(t) {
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
  function D(t) {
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
  function N(t) {
    var l = t.tag;
    if (l === 5 || l === 26 || l === 27 || l === 6) return t;
    for (t = t.child; t !== null; ) {
      if (l = N(t), l !== null) return l;
      t = t.sibling;
    }
    return null;
  }
  var R = Object.assign, q = /* @__PURE__ */ Symbol.for("react.element"), $ = /* @__PURE__ */ Symbol.for("react.transitional.element"), P = /* @__PURE__ */ Symbol.for("react.portal"), et = /* @__PURE__ */ Symbol.for("react.fragment"), X = /* @__PURE__ */ Symbol.for("react.strict_mode"), k = /* @__PURE__ */ Symbol.for("react.profiler"), at = /* @__PURE__ */ Symbol.for("react.consumer"), V = /* @__PURE__ */ Symbol.for("react.context"), lt = /* @__PURE__ */ Symbol.for("react.forward_ref"), Xt = /* @__PURE__ */ Symbol.for("react.suspense"), zt = /* @__PURE__ */ Symbol.for("react.suspense_list"), W = /* @__PURE__ */ Symbol.for("react.memo"), Dt = /* @__PURE__ */ Symbol.for("react.lazy"), kt = /* @__PURE__ */ Symbol.for("react.activity"), gl = /* @__PURE__ */ Symbol.for("react.memo_cache_sentinel"), gt = Symbol.iterator;
  function Wt(t) {
    return t === null || typeof t != "object" ? null : (t = gt && t[gt] || t["@@iterator"], typeof t == "function" ? t : null);
  }
  var jl = /* @__PURE__ */ Symbol.for("react.client.reference");
  function H(t) {
    if (t == null) return null;
    if (typeof t == "function")
      return t.$$typeof === jl ? null : t.displayName || t.name || null;
    if (typeof t == "string") return t;
    switch (t) {
      case et:
        return "Fragment";
      case k:
        return "Profiler";
      case X:
        return "StrictMode";
      case Xt:
        return "Suspense";
      case zt:
        return "SuspenseList";
      case kt:
        return "Activity";
    }
    if (typeof t == "object")
      switch (t.$$typeof) {
        case P:
          return "Portal";
        case V:
          return t.displayName || "Context";
        case at:
          return (t._context.displayName || "Context") + ".Consumer";
        case lt:
          var l = t.render;
          return t = t.displayName, t || (t = l.displayName || l.name || "", t = t !== "" ? "ForwardRef(" + t + ")" : "ForwardRef"), t;
        case W:
          return l = t.displayName || null, l !== null ? l : H(t.type) || "Memo";
        case Dt:
          l = t._payload, t = t._init;
          try {
            return H(t(l));
          } catch {
          }
      }
    return null;
  }
  var st = Array.isArray, T = y.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, B = h.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, K = {
    pending: !1,
    data: null,
    method: null,
    action: null
  }, bt = [], Tt = -1;
  function d(t) {
    return { current: t };
  }
  function O(t) {
    0 > Tt || (t.current = bt[Tt], bt[Tt] = null, Tt--);
  }
  function j(t, l) {
    Tt++, bt[Tt] = t.current, t.current = l;
  }
  var Y = d(null), F = d(null), ut = d(null), mt = d(null);
  function It(t, l) {
    switch (j(ut, l), j(F, t), j(Y, null), l.nodeType) {
      case 9:
      case 11:
        t = (t = l.documentElement) && (t = t.namespaceURI) ? id(t) : 0;
        break;
      default:
        if (t = l.tagName, l = l.namespaceURI)
          l = id(l), t = cd(l, t);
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
    O(Y), j(Y, t);
  }
  function Nt() {
    O(Y), O(F), O(ut);
  }
  function Ra(t) {
    t.memoizedState !== null && j(mt, t);
    var l = Y.current, e = cd(l, t.type);
    l !== e && (j(F, t), j(Y, e));
  }
  function Du(t) {
    F.current === t && (O(Y), O(F)), mt.current === t && (O(mt), Su._currentValue = K);
  }
  var ti, jf;
  function Ee(t) {
    if (ti === void 0)
      try {
        throw Error();
      } catch (e) {
        var l = e.stack.trim().match(/\n( *(at )?)/);
        ti = l && l[1] || "", jf = -1 < e.stack.indexOf(`
    at`) ? " (<anonymous>)" : -1 < e.stack.indexOf("@") ? "@unknown:0:0" : "";
      }
    return `
` + ti + t + jf;
  }
  var li = !1;
  function ei(t, l) {
    if (!t || li) return "";
    li = !0;
    var e = Error.prepareStackTrace;
    Error.prepareStackTrace = void 0;
    try {
      var a = {
        DetermineComponentFrameRoot: function() {
          try {
            if (l) {
              var M = function() {
                throw Error();
              };
              if (Object.defineProperty(M.prototype, "props", {
                set: function() {
                  throw Error();
                }
              }), typeof Reflect == "object" && Reflect.construct) {
                try {
                  Reflect.construct(M, []);
                } catch (_) {
                  var S = _;
                }
                Reflect.construct(t, [], M);
              } else {
                try {
                  M.call();
                } catch (_) {
                  S = _;
                }
                t.call(M.prototype);
              }
            } else {
              try {
                throw Error();
              } catch (_) {
                S = _;
              }
              (M = t()) && typeof M.catch == "function" && M.catch(function() {
              });
            }
          } catch (_) {
            if (_ && S && typeof _.stack == "string")
              return [_.stack, S.stack];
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
      li = !1, Error.prepareStackTrace = e;
    }
    return (e = t ? t.displayName || t.name : "") ? Ee(e) : "";
  }
  function py(t, l) {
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
        return ei(t.type, !1);
      case 11:
        return ei(t.type.render, !1);
      case 1:
        return ei(t.type, !0);
      case 31:
        return Ee("Activity");
      default:
        return "";
    }
  }
  function xf(t) {
    try {
      var l = "", e = null;
      do
        l += py(t, e), e = t, t = t.return;
      while (t);
      return l;
    } catch (a) {
      return `
Error generating stack: ` + a.message + `
` + a.stack;
    }
  }
  var ai = Object.prototype.hasOwnProperty, ui = c.unstable_scheduleCallback, ni = c.unstable_cancelCallback, _y = c.unstable_shouldYield, zy = c.unstable_requestPaint, cl = c.unstable_now, Ty = c.unstable_getCurrentPriorityLevel, qf = c.unstable_ImmediatePriority, Yf = c.unstable_UserBlockingPriority, Uu = c.unstable_NormalPriority, Ay = c.unstable_LowPriority, Gf = c.unstable_IdlePriority, Ey = c.log, My = c.unstable_setDisableYieldValue, Na = null, fl = null;
  function te(t) {
    if (typeof Ey == "function" && My(t), fl && typeof fl.setStrictMode == "function")
      try {
        fl.setStrictMode(Na, t);
      } catch {
      }
  }
  var ol = Math.clz32 ? Math.clz32 : Uy, Oy = Math.log, Dy = Math.LN2;
  function Uy(t) {
    return t >>>= 0, t === 0 ? 32 : 31 - (Oy(t) / Dy | 0) | 0;
  }
  var Ru = 256, Nu = 262144, Cu = 4194304;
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
  function Hu(t, l, e) {
    var a = t.pendingLanes;
    if (a === 0) return 0;
    var u = 0, n = t.suspendedLanes, i = t.pingedLanes;
    t = t.warmLanes;
    var f = a & 134217727;
    return f !== 0 ? (a = f & ~n, a !== 0 ? u = Me(a) : (i &= f, i !== 0 ? u = Me(i) : e || (e = f & ~t, e !== 0 && (u = Me(e))))) : (f = a & ~n, f !== 0 ? u = Me(f) : i !== 0 ? u = Me(i) : e || (e = a & ~t, e !== 0 && (u = Me(e)))), u === 0 ? 0 : l !== 0 && l !== u && (l & n) === 0 && (n = u & -u, e = l & -l, n >= e || n === 32 && (e & 4194048) !== 0) ? l : u;
  }
  function Ca(t, l) {
    return (t.pendingLanes & ~(t.suspendedLanes & ~t.pingedLanes) & l) === 0;
  }
  function Ry(t, l) {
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
  function Xf() {
    var t = Cu;
    return Cu <<= 1, (Cu & 62914560) === 0 && (Cu = 4194304), t;
  }
  function ii(t) {
    for (var l = [], e = 0; 31 > e; e++) l.push(t);
    return l;
  }
  function Ha(t, l) {
    t.pendingLanes |= l, l !== 268435456 && (t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0);
  }
  function Ny(t, l, e, a, u, n) {
    var i = t.pendingLanes;
    t.pendingLanes = e, t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0, t.expiredLanes &= e, t.entangledLanes &= e, t.errorRecoveryDisabledLanes &= e, t.shellSuspendCounter = 0;
    var f = t.entanglements, s = t.expirationTimes, b = t.hiddenUpdates;
    for (e = i & ~e; 0 < e; ) {
      var A = 31 - ol(e), M = 1 << A;
      f[A] = 0, s[A] = -1;
      var S = b[A];
      if (S !== null)
        for (b[A] = null, A = 0; A < S.length; A++) {
          var _ = S[A];
          _ !== null && (_.lane &= -536870913);
        }
      e &= ~M;
    }
    a !== 0 && Qf(t, a, 0), n !== 0 && u === 0 && t.tag !== 0 && (t.suspendedLanes |= n & ~(i & ~l));
  }
  function Qf(t, l, e) {
    t.pendingLanes |= l, t.suspendedLanes &= ~l;
    var a = 31 - ol(l);
    t.entangledLanes |= l, t.entanglements[a] = t.entanglements[a] | 1073741824 | e & 261930;
  }
  function Lf(t, l) {
    var e = t.entangledLanes |= l;
    for (t = t.entanglements; e; ) {
      var a = 31 - ol(e), u = 1 << a;
      u & l | t[a] & l && (t[a] |= l), e &= ~u;
    }
  }
  function Zf(t, l) {
    var e = l & -l;
    return e = (e & 42) !== 0 ? 1 : ci(e), (e & (t.suspendedLanes | l)) !== 0 ? 0 : e;
  }
  function ci(t) {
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
  function fi(t) {
    return t &= -t, 2 < t ? 8 < t ? (t & 134217727) !== 0 ? 32 : 268435456 : 8 : 2;
  }
  function Vf() {
    var t = B.p;
    return t !== 0 ? t : (t = window.event, t === void 0 ? 32 : Rd(t.type));
  }
  function Kf(t, l) {
    var e = B.p;
    try {
      return B.p = t, l();
    } finally {
      B.p = e;
    }
  }
  var le = Math.random().toString(36).slice(2), Zt = "__reactFiber$" + le, tl = "__reactProps$" + le, Ke = "__reactContainer$" + le, oi = "__reactEvents$" + le, Cy = "__reactListeners$" + le, Hy = "__reactHandles$" + le, Jf = "__reactResources$" + le, Ba = "__reactMarker$" + le;
  function si(t) {
    delete t[Zt], delete t[tl], delete t[oi], delete t[Cy], delete t[Hy];
  }
  function Je(t) {
    var l = t[Zt];
    if (l) return l;
    for (var e = t.parentNode; e; ) {
      if (l = e[Ke] || e[Zt]) {
        if (e = l.alternate, l.child !== null || e !== null && e.child !== null)
          for (t = md(t); t !== null; ) {
            if (e = t[Zt]) return e;
            t = md(t);
          }
        return l;
      }
      t = e, e = t.parentNode;
    }
    return null;
  }
  function we(t) {
    if (t = t[Zt] || t[Ke]) {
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
  function ke(t) {
    var l = t[Jf];
    return l || (l = t[Jf] = { hoistableStyles: /* @__PURE__ */ new Map(), hoistableScripts: /* @__PURE__ */ new Map() }), l;
  }
  function Qt(t) {
    t[Ba] = !0;
  }
  var wf = /* @__PURE__ */ new Set(), kf = {};
  function Oe(t, l) {
    We(t, l), We(t + "Capture", l);
  }
  function We(t, l) {
    for (kf[t] = l, t = 0; t < l.length; t++)
      wf.add(l[t]);
  }
  var By = RegExp(
    "^[:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD][:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD\\-.0-9\\u00B7\\u0300-\\u036F\\u203F-\\u2040]*$"
  ), Wf = {}, $f = {};
  function jy(t) {
    return ai.call($f, t) ? !0 : ai.call(Wf, t) ? !1 : By.test(t) ? $f[t] = !0 : (Wf[t] = !0, !1);
  }
  function Bu(t, l, e) {
    if (jy(l))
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
  function ju(t, l, e) {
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
  function xl(t, l, e, a) {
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
  function bl(t) {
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
  function Ff(t) {
    var l = t.type;
    return (t = t.nodeName) && t.toLowerCase() === "input" && (l === "checkbox" || l === "radio");
  }
  function xy(t, l, e) {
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
  function ri(t) {
    if (!t._valueTracker) {
      var l = Ff(t) ? "checked" : "value";
      t._valueTracker = xy(
        t,
        l,
        "" + t[l]
      );
    }
  }
  function If(t) {
    if (!t) return !1;
    var l = t._valueTracker;
    if (!l) return !0;
    var e = l.getValue(), a = "";
    return t && (a = Ff(t) ? t.checked ? "true" : "false" : t.value), t = a, t !== e ? (l.setValue(t), !0) : !1;
  }
  function xu(t) {
    if (t = t || (typeof document < "u" ? document : void 0), typeof t > "u") return null;
    try {
      return t.activeElement || t.body;
    } catch {
      return t.body;
    }
  }
  var qy = /[\n"\\]/g;
  function Sl(t) {
    return t.replace(
      qy,
      function(l) {
        return "\\" + l.charCodeAt(0).toString(16) + " ";
      }
    );
  }
  function di(t, l, e, a, u, n, i, f) {
    t.name = "", i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" ? t.type = i : t.removeAttribute("type"), l != null ? i === "number" ? (l === 0 && t.value === "" || t.value != l) && (t.value = "" + bl(l)) : t.value !== "" + bl(l) && (t.value = "" + bl(l)) : i !== "submit" && i !== "reset" || t.removeAttribute("value"), l != null ? yi(t, i, bl(l)) : e != null ? yi(t, i, bl(e)) : a != null && t.removeAttribute("value"), u == null && n != null && (t.defaultChecked = !!n), u != null && (t.checked = u && typeof u != "function" && typeof u != "symbol"), f != null && typeof f != "function" && typeof f != "symbol" && typeof f != "boolean" ? t.name = "" + bl(f) : t.removeAttribute("name");
  }
  function Pf(t, l, e, a, u, n, i, f) {
    if (n != null && typeof n != "function" && typeof n != "symbol" && typeof n != "boolean" && (t.type = n), l != null || e != null) {
      if (!(n !== "submit" && n !== "reset" || l != null)) {
        ri(t);
        return;
      }
      e = e != null ? "" + bl(e) : "", l = l != null ? "" + bl(l) : e, f || l === t.value || (t.value = l), t.defaultValue = l;
    }
    a = a ?? u, a = typeof a != "function" && typeof a != "symbol" && !!a, t.checked = f ? t.checked : !!a, t.defaultChecked = !!a, i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" && (t.name = i), ri(t);
  }
  function yi(t, l, e) {
    l === "number" && xu(t.ownerDocument) === t || t.defaultValue === "" + e || (t.defaultValue = "" + e);
  }
  function $e(t, l, e, a) {
    if (t = t.options, l) {
      l = {};
      for (var u = 0; u < e.length; u++)
        l["$" + e[u]] = !0;
      for (e = 0; e < t.length; e++)
        u = l.hasOwnProperty("$" + t[e].value), t[e].selected !== u && (t[e].selected = u), u && a && (t[e].defaultSelected = !0);
    } else {
      for (e = "" + bl(e), l = null, u = 0; u < t.length; u++) {
        if (t[u].value === e) {
          t[u].selected = !0, a && (t[u].defaultSelected = !0);
          return;
        }
        l !== null || t[u].disabled || (l = t[u]);
      }
      l !== null && (l.selected = !0);
    }
  }
  function to(t, l, e) {
    if (l != null && (l = "" + bl(l), l !== t.value && (t.value = l), e == null)) {
      t.defaultValue !== l && (t.defaultValue = l);
      return;
    }
    t.defaultValue = e != null ? "" + bl(e) : "";
  }
  function lo(t, l, e, a) {
    if (l == null) {
      if (a != null) {
        if (e != null) throw Error(o(92));
        if (st(a)) {
          if (1 < a.length) throw Error(o(93));
          a = a[0];
        }
        e = a;
      }
      e == null && (e = ""), l = e;
    }
    e = bl(l), t.defaultValue = e, a = t.textContent, a === e && a !== "" && a !== null && (t.value = a), ri(t);
  }
  function Fe(t, l) {
    if (l) {
      var e = t.firstChild;
      if (e && e === t.lastChild && e.nodeType === 3) {
        e.nodeValue = l;
        return;
      }
    }
    t.textContent = l;
  }
  var Yy = new Set(
    "animationIterationCount aspectRatio borderImageOutset borderImageSlice borderImageWidth boxFlex boxFlexGroup boxOrdinalGroup columnCount columns flex flexGrow flexPositive flexShrink flexNegative flexOrder gridArea gridRow gridRowEnd gridRowSpan gridRowStart gridColumn gridColumnEnd gridColumnSpan gridColumnStart fontWeight lineClamp lineHeight opacity order orphans scale tabSize widows zIndex zoom fillOpacity floodOpacity stopOpacity strokeDasharray strokeDashoffset strokeMiterlimit strokeOpacity strokeWidth MozAnimationIterationCount MozBoxFlex MozBoxFlexGroup MozLineClamp msAnimationIterationCount msFlex msZoom msFlexGrow msFlexNegative msFlexOrder msFlexPositive msFlexShrink msGridColumn msGridColumnSpan msGridRow msGridRowSpan WebkitAnimationIterationCount WebkitBoxFlex WebKitBoxFlexGroup WebkitBoxOrdinalGroup WebkitColumnCount WebkitColumns WebkitFlex WebkitFlexGrow WebkitFlexPositive WebkitFlexShrink WebkitLineClamp".split(
      " "
    )
  );
  function eo(t, l, e) {
    var a = l.indexOf("--") === 0;
    e == null || typeof e == "boolean" || e === "" ? a ? t.setProperty(l, "") : l === "float" ? t.cssFloat = "" : t[l] = "" : a ? t.setProperty(l, e) : typeof e != "number" || e === 0 || Yy.has(l) ? l === "float" ? t.cssFloat = e : t[l] = ("" + e).trim() : t[l] = e + "px";
  }
  function ao(t, l, e) {
    if (l != null && typeof l != "object")
      throw Error(o(62));
    if (t = t.style, e != null) {
      for (var a in e)
        !e.hasOwnProperty(a) || l != null && l.hasOwnProperty(a) || (a.indexOf("--") === 0 ? t.setProperty(a, "") : a === "float" ? t.cssFloat = "" : t[a] = "");
      for (var u in l)
        a = l[u], l.hasOwnProperty(u) && e[u] !== a && eo(t, u, a);
    } else
      for (var n in l)
        l.hasOwnProperty(n) && eo(t, n, l[n]);
  }
  function mi(t) {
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
  var Gy = /* @__PURE__ */ new Map([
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
  ]), Xy = /^[\u0000-\u001F ]*j[\r\n\t]*a[\r\n\t]*v[\r\n\t]*a[\r\n\t]*s[\r\n\t]*c[\r\n\t]*r[\r\n\t]*i[\r\n\t]*p[\r\n\t]*t[\r\n\t]*:/i;
  function qu(t) {
    return Xy.test("" + t) ? "javascript:throw new Error('React has blocked a javascript: URL as a security precaution.')" : t;
  }
  function ql() {
  }
  var hi = null;
  function vi(t) {
    return t = t.target || t.srcElement || window, t.correspondingUseElement && (t = t.correspondingUseElement), t.nodeType === 3 ? t.parentNode : t;
  }
  var Ie = null, Pe = null;
  function uo(t) {
    var l = we(t);
    if (l && (t = l.stateNode)) {
      var e = t[tl] || null;
      t: switch (t = l.stateNode, l.type) {
        case "input":
          if (di(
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
              'input[name="' + Sl(
                "" + l
              ) + '"][type="radio"]'
            ), l = 0; l < e.length; l++) {
              var a = e[l];
              if (a !== t && a.form === t.form) {
                var u = a[tl] || null;
                if (!u) throw Error(o(90));
                di(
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
              a = e[l], a.form === t.form && If(a);
          }
          break t;
        case "textarea":
          to(t, e.value, e.defaultValue);
          break t;
        case "select":
          l = e.value, l != null && $e(t, !!e.multiple, l, !1);
      }
    }
  }
  var gi = !1;
  function no(t, l, e) {
    if (gi) return t(l, e);
    gi = !0;
    try {
      var a = t(l);
      return a;
    } finally {
      if (gi = !1, (Ie !== null || Pe !== null) && (En(), Ie && (l = Ie, t = Pe, Pe = Ie = null, uo(l), t)))
        for (l = 0; l < t.length; l++) uo(t[l]);
    }
  }
  function xa(t, l) {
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
  var Yl = !(typeof window > "u" || typeof window.document > "u" || typeof window.document.createElement > "u"), bi = !1;
  if (Yl)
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
  var ee = null, Si = null, Yu = null;
  function io() {
    if (Yu) return Yu;
    var t, l = Si, e = l.length, a, u = "value" in ee ? ee.value : ee.textContent, n = u.length;
    for (t = 0; t < e && l[t] === u[t]; t++) ;
    var i = e - t;
    for (a = 1; a <= i && l[e - a] === u[n - a]; a++) ;
    return Yu = u.slice(t, 1 < a ? 1 - a : void 0);
  }
  function Gu(t) {
    var l = t.keyCode;
    return "charCode" in t ? (t = t.charCode, t === 0 && l === 13 && (t = 13)) : t = l, t === 10 && (t = 13), 32 <= t || t === 13 ? t : 0;
  }
  function Xu() {
    return !0;
  }
  function co() {
    return !1;
  }
  function ll(t) {
    function l(e, a, u, n, i) {
      this._reactName = e, this._targetInst = u, this.type = a, this.nativeEvent = n, this.target = i, this.currentTarget = null;
      for (var f in t)
        t.hasOwnProperty(f) && (e = t[f], this[f] = e ? e(n) : n[f]);
      return this.isDefaultPrevented = (n.defaultPrevented != null ? n.defaultPrevented : n.returnValue === !1) ? Xu : co, this.isPropagationStopped = co, this;
    }
    return R(l.prototype, {
      preventDefault: function() {
        this.defaultPrevented = !0;
        var e = this.nativeEvent;
        e && (e.preventDefault ? e.preventDefault() : typeof e.returnValue != "unknown" && (e.returnValue = !1), this.isDefaultPrevented = Xu);
      },
      stopPropagation: function() {
        var e = this.nativeEvent;
        e && (e.stopPropagation ? e.stopPropagation() : typeof e.cancelBubble != "unknown" && (e.cancelBubble = !0), this.isPropagationStopped = Xu);
      },
      persist: function() {
      },
      isPersistent: Xu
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
  }, Qu = ll(De), Ya = R({}, De, { view: 0, detail: 0 }), Qy = ll(Ya), pi, _i, Ga, Lu = R({}, Ya, {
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
    getModifierState: Ti,
    button: 0,
    buttons: 0,
    relatedTarget: function(t) {
      return t.relatedTarget === void 0 ? t.fromElement === t.srcElement ? t.toElement : t.fromElement : t.relatedTarget;
    },
    movementX: function(t) {
      return "movementX" in t ? t.movementX : (t !== Ga && (Ga && t.type === "mousemove" ? (pi = t.screenX - Ga.screenX, _i = t.screenY - Ga.screenY) : _i = pi = 0, Ga = t), pi);
    },
    movementY: function(t) {
      return "movementY" in t ? t.movementY : _i;
    }
  }), fo = ll(Lu), Ly = R({}, Lu, { dataTransfer: 0 }), Zy = ll(Ly), Vy = R({}, Ya, { relatedTarget: 0 }), zi = ll(Vy), Ky = R({}, De, {
    animationName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), Jy = ll(Ky), wy = R({}, De, {
    clipboardData: function(t) {
      return "clipboardData" in t ? t.clipboardData : window.clipboardData;
    }
  }), ky = ll(wy), Wy = R({}, De, { data: 0 }), oo = ll(Wy), $y = {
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
  }, Fy = {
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
  }, Iy = {
    Alt: "altKey",
    Control: "ctrlKey",
    Meta: "metaKey",
    Shift: "shiftKey"
  };
  function Py(t) {
    var l = this.nativeEvent;
    return l.getModifierState ? l.getModifierState(t) : (t = Iy[t]) ? !!l[t] : !1;
  }
  function Ti() {
    return Py;
  }
  var t0 = R({}, Ya, {
    key: function(t) {
      if (t.key) {
        var l = $y[t.key] || t.key;
        if (l !== "Unidentified") return l;
      }
      return t.type === "keypress" ? (t = Gu(t), t === 13 ? "Enter" : String.fromCharCode(t)) : t.type === "keydown" || t.type === "keyup" ? Fy[t.keyCode] || "Unidentified" : "";
    },
    code: 0,
    location: 0,
    ctrlKey: 0,
    shiftKey: 0,
    altKey: 0,
    metaKey: 0,
    repeat: 0,
    locale: 0,
    getModifierState: Ti,
    charCode: function(t) {
      return t.type === "keypress" ? Gu(t) : 0;
    },
    keyCode: function(t) {
      return t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    },
    which: function(t) {
      return t.type === "keypress" ? Gu(t) : t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    }
  }), l0 = ll(t0), e0 = R({}, Lu, {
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
  }), so = ll(e0), a0 = R({}, Ya, {
    touches: 0,
    targetTouches: 0,
    changedTouches: 0,
    altKey: 0,
    metaKey: 0,
    ctrlKey: 0,
    shiftKey: 0,
    getModifierState: Ti
  }), u0 = ll(a0), n0 = R({}, De, {
    propertyName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), i0 = ll(n0), c0 = R({}, Lu, {
    deltaX: function(t) {
      return "deltaX" in t ? t.deltaX : "wheelDeltaX" in t ? -t.wheelDeltaX : 0;
    },
    deltaY: function(t) {
      return "deltaY" in t ? t.deltaY : "wheelDeltaY" in t ? -t.wheelDeltaY : "wheelDelta" in t ? -t.wheelDelta : 0;
    },
    deltaZ: 0,
    deltaMode: 0
  }), f0 = ll(c0), o0 = R({}, De, {
    newState: 0,
    oldState: 0
  }), s0 = ll(o0), r0 = [9, 13, 27, 32], Ai = Yl && "CompositionEvent" in window, Xa = null;
  Yl && "documentMode" in document && (Xa = document.documentMode);
  var d0 = Yl && "TextEvent" in window && !Xa, ro = Yl && (!Ai || Xa && 8 < Xa && 11 >= Xa), yo = " ", mo = !1;
  function ho(t, l) {
    switch (t) {
      case "keyup":
        return r0.indexOf(l.keyCode) !== -1;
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
  function vo(t) {
    return t = t.detail, typeof t == "object" && "data" in t ? t.data : null;
  }
  var ta = !1;
  function y0(t, l) {
    switch (t) {
      case "compositionend":
        return vo(l);
      case "keypress":
        return l.which !== 32 ? null : (mo = !0, yo);
      case "textInput":
        return t = l.data, t === yo && mo ? null : t;
      default:
        return null;
    }
  }
  function m0(t, l) {
    if (ta)
      return t === "compositionend" || !Ai && ho(t, l) ? (t = io(), Yu = Si = ee = null, ta = !1, t) : null;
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
        return ro && l.locale !== "ko" ? null : l.data;
      default:
        return null;
    }
  }
  var h0 = {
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
  function go(t) {
    var l = t && t.nodeName && t.nodeName.toLowerCase();
    return l === "input" ? !!h0[t.type] : l === "textarea";
  }
  function bo(t, l, e, a) {
    Ie ? Pe ? Pe.push(a) : Pe = [a] : Ie = a, l = Cn(l, "onChange"), 0 < l.length && (e = new Qu(
      "onChange",
      "change",
      null,
      e,
      a
    ), t.push({ event: e, listeners: l }));
  }
  var Qa = null, La = null;
  function v0(t) {
    td(t, 0);
  }
  function Zu(t) {
    var l = ja(t);
    if (If(l)) return t;
  }
  function So(t, l) {
    if (t === "change") return l;
  }
  var po = !1;
  if (Yl) {
    var Ei;
    if (Yl) {
      var Mi = "oninput" in document;
      if (!Mi) {
        var _o = document.createElement("div");
        _o.setAttribute("oninput", "return;"), Mi = typeof _o.oninput == "function";
      }
      Ei = Mi;
    } else Ei = !1;
    po = Ei && (!document.documentMode || 9 < document.documentMode);
  }
  function zo() {
    Qa && (Qa.detachEvent("onpropertychange", To), La = Qa = null);
  }
  function To(t) {
    if (t.propertyName === "value" && Zu(La)) {
      var l = [];
      bo(
        l,
        La,
        t,
        vi(t)
      ), no(v0, l);
    }
  }
  function g0(t, l, e) {
    t === "focusin" ? (zo(), Qa = l, La = e, Qa.attachEvent("onpropertychange", To)) : t === "focusout" && zo();
  }
  function b0(t) {
    if (t === "selectionchange" || t === "keyup" || t === "keydown")
      return Zu(La);
  }
  function S0(t, l) {
    if (t === "click") return Zu(l);
  }
  function p0(t, l) {
    if (t === "input" || t === "change")
      return Zu(l);
  }
  function _0(t, l) {
    return t === l && (t !== 0 || 1 / t === 1 / l) || t !== t && l !== l;
  }
  var sl = typeof Object.is == "function" ? Object.is : _0;
  function Za(t, l) {
    if (sl(t, l)) return !0;
    if (typeof t != "object" || t === null || typeof l != "object" || l === null)
      return !1;
    var e = Object.keys(t), a = Object.keys(l);
    if (e.length !== a.length) return !1;
    for (a = 0; a < e.length; a++) {
      var u = e[a];
      if (!ai.call(l, u) || !sl(t[u], l[u]))
        return !1;
    }
    return !0;
  }
  function Ao(t) {
    for (; t && t.firstChild; ) t = t.firstChild;
    return t;
  }
  function Eo(t, l) {
    var e = Ao(t);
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
      e = Ao(e);
    }
  }
  function Mo(t, l) {
    return t && l ? t === l ? !0 : t && t.nodeType === 3 ? !1 : l && l.nodeType === 3 ? Mo(t, l.parentNode) : "contains" in t ? t.contains(l) : t.compareDocumentPosition ? !!(t.compareDocumentPosition(l) & 16) : !1 : !1;
  }
  function Oo(t) {
    t = t != null && t.ownerDocument != null && t.ownerDocument.defaultView != null ? t.ownerDocument.defaultView : window;
    for (var l = xu(t.document); l instanceof t.HTMLIFrameElement; ) {
      try {
        var e = typeof l.contentWindow.location.href == "string";
      } catch {
        e = !1;
      }
      if (e) t = l.contentWindow;
      else break;
      l = xu(t.document);
    }
    return l;
  }
  function Oi(t) {
    var l = t && t.nodeName && t.nodeName.toLowerCase();
    return l && (l === "input" && (t.type === "text" || t.type === "search" || t.type === "tel" || t.type === "url" || t.type === "password") || l === "textarea" || t.contentEditable === "true");
  }
  var z0 = Yl && "documentMode" in document && 11 >= document.documentMode, la = null, Di = null, Va = null, Ui = !1;
  function Do(t, l, e) {
    var a = e.window === e ? e.document : e.nodeType === 9 ? e : e.ownerDocument;
    Ui || la == null || la !== xu(a) || (a = la, "selectionStart" in a && Oi(a) ? a = { start: a.selectionStart, end: a.selectionEnd } : (a = (a.ownerDocument && a.ownerDocument.defaultView || window).getSelection(), a = {
      anchorNode: a.anchorNode,
      anchorOffset: a.anchorOffset,
      focusNode: a.focusNode,
      focusOffset: a.focusOffset
    }), Va && Za(Va, a) || (Va = a, a = Cn(Di, "onSelect"), 0 < a.length && (l = new Qu(
      "onSelect",
      "select",
      null,
      l,
      e
    ), t.push({ event: l, listeners: a }), l.target = la)));
  }
  function Ue(t, l) {
    var e = {};
    return e[t.toLowerCase()] = l.toLowerCase(), e["Webkit" + t] = "webkit" + l, e["Moz" + t] = "moz" + l, e;
  }
  var ea = {
    animationend: Ue("Animation", "AnimationEnd"),
    animationiteration: Ue("Animation", "AnimationIteration"),
    animationstart: Ue("Animation", "AnimationStart"),
    transitionrun: Ue("Transition", "TransitionRun"),
    transitionstart: Ue("Transition", "TransitionStart"),
    transitioncancel: Ue("Transition", "TransitionCancel"),
    transitionend: Ue("Transition", "TransitionEnd")
  }, Ri = {}, Uo = {};
  Yl && (Uo = document.createElement("div").style, "AnimationEvent" in window || (delete ea.animationend.animation, delete ea.animationiteration.animation, delete ea.animationstart.animation), "TransitionEvent" in window || delete ea.transitionend.transition);
  function Re(t) {
    if (Ri[t]) return Ri[t];
    if (!ea[t]) return t;
    var l = ea[t], e;
    for (e in l)
      if (l.hasOwnProperty(e) && e in Uo)
        return Ri[t] = l[e];
    return t;
  }
  var Ro = Re("animationend"), No = Re("animationiteration"), Co = Re("animationstart"), T0 = Re("transitionrun"), A0 = Re("transitionstart"), E0 = Re("transitioncancel"), Ho = Re("transitionend"), Bo = /* @__PURE__ */ new Map(), Ni = "abort auxClick beforeToggle cancel canPlay canPlayThrough click close contextMenu copy cut drag dragEnd dragEnter dragExit dragLeave dragOver dragStart drop durationChange emptied encrypted ended error gotPointerCapture input invalid keyDown keyPress keyUp load loadedData loadedMetadata loadStart lostPointerCapture mouseDown mouseMove mouseOut mouseOver mouseUp paste pause play playing pointerCancel pointerDown pointerMove pointerOut pointerOver pointerUp progress rateChange reset resize seeked seeking stalled submit suspend timeUpdate touchCancel touchEnd touchStart volumeChange scroll toggle touchMove waiting wheel".split(
    " "
  );
  Ni.push("scrollEnd");
  function Dl(t, l) {
    Bo.set(t, l), Oe(l, [t]);
  }
  var Vu = typeof reportError == "function" ? reportError : function(t) {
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
  }, pl = [], aa = 0, Ci = 0;
  function Ku() {
    for (var t = aa, l = Ci = aa = 0; l < t; ) {
      var e = pl[l];
      pl[l++] = null;
      var a = pl[l];
      pl[l++] = null;
      var u = pl[l];
      pl[l++] = null;
      var n = pl[l];
      if (pl[l++] = null, a !== null && u !== null) {
        var i = a.pending;
        i === null ? u.next = u : (u.next = i.next, i.next = u), a.pending = u;
      }
      n !== 0 && jo(e, u, n);
    }
  }
  function Ju(t, l, e, a) {
    pl[aa++] = t, pl[aa++] = l, pl[aa++] = e, pl[aa++] = a, Ci |= a, t.lanes |= a, t = t.alternate, t !== null && (t.lanes |= a);
  }
  function Hi(t, l, e, a) {
    return Ju(t, l, e, a), wu(t);
  }
  function Ne(t, l) {
    return Ju(t, null, null, l), wu(t);
  }
  function jo(t, l, e) {
    t.lanes |= e;
    var a = t.alternate;
    a !== null && (a.lanes |= e);
    for (var u = !1, n = t.return; n !== null; )
      n.childLanes |= e, a = n.alternate, a !== null && (a.childLanes |= e), n.tag === 22 && (t = n.stateNode, t === null || t._visibility & 1 || (u = !0)), t = n, n = n.return;
    return t.tag === 3 ? (n = t.stateNode, u && l !== null && (u = 31 - ol(e), t = n.hiddenUpdates, a = t[u], a === null ? t[u] = [l] : a.push(l), l.lane = e | 536870912), n) : null;
  }
  function wu(t) {
    if (50 < du)
      throw du = 0, Lc = null, Error(o(185));
    for (var l = t.return; l !== null; )
      t = l, l = t.return;
    return t.tag === 3 ? t.stateNode : null;
  }
  var ua = {};
  function M0(t, l, e, a) {
    this.tag = t, this.key = e, this.sibling = this.child = this.return = this.stateNode = this.type = this.elementType = null, this.index = 0, this.refCleanup = this.ref = null, this.pendingProps = l, this.dependencies = this.memoizedState = this.updateQueue = this.memoizedProps = null, this.mode = a, this.subtreeFlags = this.flags = 0, this.deletions = null, this.childLanes = this.lanes = 0, this.alternate = null;
  }
  function rl(t, l, e, a) {
    return new M0(t, l, e, a);
  }
  function Bi(t) {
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
  function xo(t, l) {
    t.flags &= 65011714;
    var e = t.alternate;
    return e === null ? (t.childLanes = 0, t.lanes = l, t.child = null, t.subtreeFlags = 0, t.memoizedProps = null, t.memoizedState = null, t.updateQueue = null, t.dependencies = null, t.stateNode = null) : (t.childLanes = e.childLanes, t.lanes = e.lanes, t.child = e.child, t.subtreeFlags = 0, t.deletions = null, t.memoizedProps = e.memoizedProps, t.memoizedState = e.memoizedState, t.updateQueue = e.updateQueue, t.type = e.type, l = e.dependencies, t.dependencies = l === null ? null : {
      lanes: l.lanes,
      firstContext: l.firstContext
    }), t;
  }
  function ku(t, l, e, a, u, n) {
    var i = 0;
    if (a = t, typeof t == "function") Bi(t) && (i = 1);
    else if (typeof t == "string")
      i = Nm(
        t,
        e,
        Y.current
      ) ? 26 : t === "html" || t === "head" || t === "body" ? 27 : 5;
    else
      t: switch (t) {
        case kt:
          return t = rl(31, e, l, u), t.elementType = kt, t.lanes = n, t;
        case et:
          return Ce(e.children, u, n, l);
        case X:
          i = 8, u |= 24;
          break;
        case k:
          return t = rl(12, e, l, u | 2), t.elementType = k, t.lanes = n, t;
        case Xt:
          return t = rl(13, e, l, u), t.elementType = Xt, t.lanes = n, t;
        case zt:
          return t = rl(19, e, l, u), t.elementType = zt, t.lanes = n, t;
        default:
          if (typeof t == "object" && t !== null)
            switch (t.$$typeof) {
              case V:
                i = 10;
                break t;
              case at:
                i = 9;
                break t;
              case lt:
                i = 11;
                break t;
              case W:
                i = 14;
                break t;
              case Dt:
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
  function ji(t, l, e) {
    return t = rl(6, t, null, l), t.lanes = e, t;
  }
  function qo(t) {
    var l = rl(18, null, null, 0);
    return l.stateNode = t, l;
  }
  function xi(t, l, e) {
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
  var Yo = /* @__PURE__ */ new WeakMap();
  function _l(t, l) {
    if (typeof t == "object" && t !== null) {
      var e = Yo.get(t);
      return e !== void 0 ? e : (l = {
        value: t,
        source: l,
        stack: xf(l)
      }, Yo.set(t, l), l);
    }
    return {
      value: t,
      source: l,
      stack: xf(l)
    };
  }
  var na = [], ia = 0, Wu = null, Ka = 0, zl = [], Tl = 0, ae = null, Nl = 1, Cl = "";
  function Xl(t, l) {
    na[ia++] = Ka, na[ia++] = Wu, Wu = t, Ka = l;
  }
  function Go(t, l, e) {
    zl[Tl++] = Nl, zl[Tl++] = Cl, zl[Tl++] = ae, ae = t;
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
  function qi(t) {
    t.return !== null && (Xl(t, 1), Go(t, 1, 0));
  }
  function Yi(t) {
    for (; t === Wu; )
      Wu = na[--ia], na[ia] = null, Ka = na[--ia], na[ia] = null;
    for (; t === ae; )
      ae = zl[--Tl], zl[Tl] = null, Cl = zl[--Tl], zl[Tl] = null, Nl = zl[--Tl], zl[Tl] = null;
  }
  function Xo(t, l) {
    zl[Tl++] = Nl, zl[Tl++] = Cl, zl[Tl++] = ae, Nl = l.id, Cl = l.overflow, ae = t;
  }
  var Vt = null, Et = null, ot = !1, ue = null, Al = !1, Gi = Error(o(519));
  function ne(t) {
    var l = Error(
      o(
        418,
        1 < arguments.length && arguments[1] !== void 0 && arguments[1] ? "text" : "HTML",
        ""
      )
    );
    throw Ja(_l(l, t)), Gi;
  }
  function Qo(t) {
    var l = t.stateNode, e = t.type, a = t.memoizedProps;
    switch (l[Zt] = t, l[tl] = a, e) {
      case "dialog":
        it("cancel", l), it("close", l);
        break;
      case "iframe":
      case "object":
      case "embed":
        it("load", l);
        break;
      case "video":
      case "audio":
        for (e = 0; e < mu.length; e++)
          it(mu[e], l);
        break;
      case "source":
        it("error", l);
        break;
      case "img":
      case "image":
      case "link":
        it("error", l), it("load", l);
        break;
      case "details":
        it("toggle", l);
        break;
      case "input":
        it("invalid", l), Pf(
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
        it("invalid", l);
        break;
      case "textarea":
        it("invalid", l), lo(l, a.value, a.defaultValue, a.children);
    }
    e = a.children, typeof e != "string" && typeof e != "number" && typeof e != "bigint" || l.textContent === "" + e || a.suppressHydrationWarning === !0 || ud(l.textContent, e) ? (a.popover != null && (it("beforetoggle", l), it("toggle", l)), a.onScroll != null && it("scroll", l), a.onScrollEnd != null && it("scrollend", l), a.onClick != null && (l.onclick = ql), l = !0) : l = !1, l || ne(t, !0);
  }
  function Lo(t) {
    for (Vt = t.return; Vt; )
      switch (Vt.tag) {
        case 5:
        case 31:
        case 13:
          Al = !1;
          return;
        case 27:
        case 3:
          Al = !0;
          return;
        default:
          Vt = Vt.return;
      }
  }
  function ca(t) {
    if (t !== Vt) return !1;
    if (!ot) return Lo(t), ot = !0, !1;
    var l = t.tag, e;
    if ((e = l !== 3 && l !== 27) && ((e = l === 5) && (e = t.type, e = !(e !== "form" && e !== "button") || af(t.type, t.memoizedProps)), e = !e), e && Et && ne(t), Lo(t), l === 13) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(o(317));
      Et = yd(t);
    } else if (l === 31) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(o(317));
      Et = yd(t);
    } else
      l === 27 ? (l = Et, Se(t.type) ? (t = of, of = null, Et = t) : Et = l) : Et = Vt ? Ml(t.stateNode.nextSibling) : null;
    return !0;
  }
  function He() {
    Et = Vt = null, ot = !1;
  }
  function Xi() {
    var t = ue;
    return t !== null && (nl === null ? nl = t : nl.push.apply(
      nl,
      t
    ), ue = null), t;
  }
  function Ja(t) {
    ue === null ? ue = [t] : ue.push(t);
  }
  var Qi = d(null), Be = null, Ql = null;
  function ie(t, l, e) {
    j(Qi, l._currentValue), l._currentValue = e;
  }
  function Ll(t) {
    t._currentValue = Qi.current, O(Qi);
  }
  function Li(t, l, e) {
    for (; t !== null; ) {
      var a = t.alternate;
      if ((t.childLanes & l) !== l ? (t.childLanes |= l, a !== null && (a.childLanes |= l)) : a !== null && (a.childLanes & l) !== l && (a.childLanes |= l), t === e) break;
      t = t.return;
    }
  }
  function Zi(t, l, e, a) {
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
              n.lanes |= e, f = n.alternate, f !== null && (f.lanes |= e), Li(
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
        i.lanes |= e, n = i.alternate, n !== null && (n.lanes |= e), Li(i, e, t), i = null;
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
  function fa(t, l, e, a) {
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
      } else if (u === mt.current) {
        if (i = u.alternate, i === null) throw Error(o(387));
        i.memoizedState.memoizedState !== u.memoizedState.memoizedState && (t !== null ? t.push(Su) : t = [Su]);
      }
      u = u.return;
    }
    t !== null && Zi(
      l,
      t,
      e,
      a
    ), l.flags |= 262144;
  }
  function $u(t) {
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
  function je(t) {
    Be = t, Ql = null, t = t.dependencies, t !== null && (t.firstContext = null);
  }
  function Kt(t) {
    return Zo(Be, t);
  }
  function Fu(t, l) {
    return Be === null && je(t), Zo(t, l);
  }
  function Zo(t, l) {
    var e = l._currentValue;
    if (l = { context: l, memoizedValue: e, next: null }, Ql === null) {
      if (t === null) throw Error(o(308));
      Ql = l, t.dependencies = { lanes: 0, firstContext: l }, t.flags |= 524288;
    } else Ql = Ql.next = l;
    return e;
  }
  var O0 = typeof AbortController < "u" ? AbortController : function() {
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
  }, D0 = c.unstable_scheduleCallback, U0 = c.unstable_NormalPriority, Bt = {
    $$typeof: V,
    Consumer: null,
    Provider: null,
    _currentValue: null,
    _currentValue2: null,
    _threadCount: 0
  };
  function Vi() {
    return {
      controller: new O0(),
      data: /* @__PURE__ */ new Map(),
      refCount: 0
    };
  }
  function wa(t) {
    t.refCount--, t.refCount === 0 && D0(U0, function() {
      t.controller.abort();
    });
  }
  var ka = null, Ki = 0, oa = 0, sa = null;
  function R0(t, l) {
    if (ka === null) {
      var e = ka = [];
      Ki = 0, oa = kc(), sa = {
        status: "pending",
        value: void 0,
        then: function(a) {
          e.push(a);
        }
      };
    }
    return Ki++, l.then(Vo, Vo), l;
  }
  function Vo() {
    if (--Ki === 0 && ka !== null) {
      sa !== null && (sa.status = "fulfilled");
      var t = ka;
      ka = null, oa = 0, sa = null;
      for (var l = 0; l < t.length; l++) (0, t[l])();
    }
  }
  function N0(t, l) {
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
  var Ko = T.S;
  T.S = function(t, l) {
    Dr = cl(), typeof l == "object" && l !== null && typeof l.then == "function" && R0(t, l), Ko !== null && Ko(t, l);
  };
  var xe = d(null);
  function Ji() {
    var t = xe.current;
    return t !== null ? t : At.pooledCache;
  }
  function Iu(t, l) {
    l === null ? j(xe, xe.current) : j(xe, l.pool);
  }
  function Jo() {
    var t = Ji();
    return t === null ? null : { parent: Bt._currentValue, pool: t };
  }
  var ra = Error(o(460)), wi = Error(o(474)), Pu = Error(o(542)), tn = { then: function() {
  } };
  function wo(t) {
    return t = t.status, t === "fulfilled" || t === "rejected";
  }
  function ko(t, l, e) {
    switch (e = t[e], e === void 0 ? t.push(l) : e !== l && (l.then(ql, ql), l = e), l.status) {
      case "fulfilled":
        return l.value;
      case "rejected":
        throw t = l.reason, $o(t), t;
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
            throw t = l.reason, $o(t), t;
        }
        throw Ye = l, ra;
    }
  }
  function qe(t) {
    try {
      var l = t._init;
      return l(t._payload);
    } catch (e) {
      throw e !== null && typeof e == "object" && typeof e.then == "function" ? (Ye = e, ra) : e;
    }
  }
  var Ye = null;
  function Wo() {
    if (Ye === null) throw Error(o(459));
    var t = Ye;
    return Ye = null, t;
  }
  function $o(t) {
    if (t === ra || t === Pu)
      throw Error(o(483));
  }
  var da = null, Wa = 0;
  function ln(t) {
    var l = Wa;
    return Wa += 1, da === null && (da = []), ko(da, t, l);
  }
  function $a(t, l) {
    l = l.props.ref, t.ref = l !== void 0 ? l : null;
  }
  function en(t, l) {
    throw l.$$typeof === q ? Error(o(525)) : (t = Object.prototype.toString.call(l), Error(
      o(
        31,
        t === "[object Object]" ? "object with keys {" + Object.keys(l).join(", ") + "}" : t
      )
    ));
  }
  function Fo(t) {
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
    function f(m, r, g, E) {
      return r === null || r.tag !== 6 ? (r = ji(g, m.mode, E), r.return = m, r) : (r = u(r, g), r.return = m, r);
    }
    function s(m, r, g, E) {
      var L = g.type;
      return L === et ? A(
        m,
        r,
        g.props.children,
        E,
        g.key
      ) : r !== null && (r.elementType === L || typeof L == "object" && L !== null && L.$$typeof === Dt && qe(L) === r.type) ? (r = u(r, g.props), $a(r, g), r.return = m, r) : (r = ku(
        g.type,
        g.key,
        g.props,
        null,
        m.mode,
        E
      ), $a(r, g), r.return = m, r);
    }
    function b(m, r, g, E) {
      return r === null || r.tag !== 4 || r.stateNode.containerInfo !== g.containerInfo || r.stateNode.implementation !== g.implementation ? (r = xi(g, m.mode, E), r.return = m, r) : (r = u(r, g.children || []), r.return = m, r);
    }
    function A(m, r, g, E, L) {
      return r === null || r.tag !== 7 ? (r = Ce(
        g,
        m.mode,
        E,
        L
      ), r.return = m, r) : (r = u(r, g), r.return = m, r);
    }
    function M(m, r, g) {
      if (typeof r == "string" && r !== "" || typeof r == "number" || typeof r == "bigint")
        return r = ji(
          "" + r,
          m.mode,
          g
        ), r.return = m, r;
      if (typeof r == "object" && r !== null) {
        switch (r.$$typeof) {
          case $:
            return g = ku(
              r.type,
              r.key,
              r.props,
              null,
              m.mode,
              g
            ), $a(g, r), g.return = m, g;
          case P:
            return r = xi(
              r,
              m.mode,
              g
            ), r.return = m, r;
          case Dt:
            return r = qe(r), M(m, r, g);
        }
        if (st(r) || Wt(r))
          return r = Ce(
            r,
            m.mode,
            g,
            null
          ), r.return = m, r;
        if (typeof r.then == "function")
          return M(m, ln(r), g);
        if (r.$$typeof === V)
          return M(
            m,
            Fu(m, r),
            g
          );
        en(m, r);
      }
      return null;
    }
    function S(m, r, g, E) {
      var L = r !== null ? r.key : null;
      if (typeof g == "string" && g !== "" || typeof g == "number" || typeof g == "bigint")
        return L !== null ? null : f(m, r, "" + g, E);
      if (typeof g == "object" && g !== null) {
        switch (g.$$typeof) {
          case $:
            return g.key === L ? s(m, r, g, E) : null;
          case P:
            return g.key === L ? b(m, r, g, E) : null;
          case Dt:
            return g = qe(g), S(m, r, g, E);
        }
        if (st(g) || Wt(g))
          return L !== null ? null : A(m, r, g, E, null);
        if (typeof g.then == "function")
          return S(
            m,
            r,
            ln(g),
            E
          );
        if (g.$$typeof === V)
          return S(
            m,
            r,
            Fu(m, g),
            E
          );
        en(m, g);
      }
      return null;
    }
    function _(m, r, g, E, L) {
      if (typeof E == "string" && E !== "" || typeof E == "number" || typeof E == "bigint")
        return m = m.get(g) || null, f(r, m, "" + E, L);
      if (typeof E == "object" && E !== null) {
        switch (E.$$typeof) {
          case $:
            return m = m.get(
              E.key === null ? g : E.key
            ) || null, s(r, m, E, L);
          case P:
            return m = m.get(
              E.key === null ? g : E.key
            ) || null, b(r, m, E, L);
          case Dt:
            return E = qe(E), _(
              m,
              r,
              g,
              E,
              L
            );
        }
        if (st(E) || Wt(E))
          return m = m.get(g) || null, A(r, m, E, L, null);
        if (typeof E.then == "function")
          return _(
            m,
            r,
            g,
            ln(E),
            L
          );
        if (E.$$typeof === V)
          return _(
            m,
            r,
            g,
            Fu(r, E),
            L
          );
        en(r, E);
      }
      return null;
    }
    function x(m, r, g, E) {
      for (var L = null, rt = null, G = r, tt = r = 0, ft = null; G !== null && tt < g.length; tt++) {
        G.index > tt ? (ft = G, G = null) : ft = G.sibling;
        var dt = S(
          m,
          G,
          g[tt],
          E
        );
        if (dt === null) {
          G === null && (G = ft);
          break;
        }
        t && G && dt.alternate === null && l(m, G), r = n(dt, r, tt), rt === null ? L = dt : rt.sibling = dt, rt = dt, G = ft;
      }
      if (tt === g.length)
        return e(m, G), ot && Xl(m, tt), L;
      if (G === null) {
        for (; tt < g.length; tt++)
          G = M(m, g[tt], E), G !== null && (r = n(
            G,
            r,
            tt
          ), rt === null ? L = G : rt.sibling = G, rt = G);
        return ot && Xl(m, tt), L;
      }
      for (G = a(G); tt < g.length; tt++)
        ft = _(
          G,
          m,
          tt,
          g[tt],
          E
        ), ft !== null && (t && ft.alternate !== null && G.delete(
          ft.key === null ? tt : ft.key
        ), r = n(
          ft,
          r,
          tt
        ), rt === null ? L = ft : rt.sibling = ft, rt = ft);
      return t && G.forEach(function(Ae) {
        return l(m, Ae);
      }), ot && Xl(m, tt), L;
    }
    function Z(m, r, g, E) {
      if (g == null) throw Error(o(151));
      for (var L = null, rt = null, G = r, tt = r = 0, ft = null, dt = g.next(); G !== null && !dt.done; tt++, dt = g.next()) {
        G.index > tt ? (ft = G, G = null) : ft = G.sibling;
        var Ae = S(m, G, dt.value, E);
        if (Ae === null) {
          G === null && (G = ft);
          break;
        }
        t && G && Ae.alternate === null && l(m, G), r = n(Ae, r, tt), rt === null ? L = Ae : rt.sibling = Ae, rt = Ae, G = ft;
      }
      if (dt.done)
        return e(m, G), ot && Xl(m, tt), L;
      if (G === null) {
        for (; !dt.done; tt++, dt = g.next())
          dt = M(m, dt.value, E), dt !== null && (r = n(dt, r, tt), rt === null ? L = dt : rt.sibling = dt, rt = dt);
        return ot && Xl(m, tt), L;
      }
      for (G = a(G); !dt.done; tt++, dt = g.next())
        dt = _(G, m, tt, dt.value, E), dt !== null && (t && dt.alternate !== null && G.delete(dt.key === null ? tt : dt.key), r = n(dt, r, tt), rt === null ? L = dt : rt.sibling = dt, rt = dt);
      return t && G.forEach(function(Lm) {
        return l(m, Lm);
      }), ot && Xl(m, tt), L;
    }
    function _t(m, r, g, E) {
      if (typeof g == "object" && g !== null && g.type === et && g.key === null && (g = g.props.children), typeof g == "object" && g !== null) {
        switch (g.$$typeof) {
          case $:
            t: {
              for (var L = g.key; r !== null; ) {
                if (r.key === L) {
                  if (L = g.type, L === et) {
                    if (r.tag === 7) {
                      e(
                        m,
                        r.sibling
                      ), E = u(
                        r,
                        g.props.children
                      ), E.return = m, m = E;
                      break t;
                    }
                  } else if (r.elementType === L || typeof L == "object" && L !== null && L.$$typeof === Dt && qe(L) === r.type) {
                    e(
                      m,
                      r.sibling
                    ), E = u(r, g.props), $a(E, g), E.return = m, m = E;
                    break t;
                  }
                  e(m, r);
                  break;
                } else l(m, r);
                r = r.sibling;
              }
              g.type === et ? (E = Ce(
                g.props.children,
                m.mode,
                E,
                g.key
              ), E.return = m, m = E) : (E = ku(
                g.type,
                g.key,
                g.props,
                null,
                m.mode,
                E
              ), $a(E, g), E.return = m, m = E);
            }
            return i(m);
          case P:
            t: {
              for (L = g.key; r !== null; ) {
                if (r.key === L)
                  if (r.tag === 4 && r.stateNode.containerInfo === g.containerInfo && r.stateNode.implementation === g.implementation) {
                    e(
                      m,
                      r.sibling
                    ), E = u(r, g.children || []), E.return = m, m = E;
                    break t;
                  } else {
                    e(m, r);
                    break;
                  }
                else l(m, r);
                r = r.sibling;
              }
              E = xi(g, m.mode, E), E.return = m, m = E;
            }
            return i(m);
          case Dt:
            return g = qe(g), _t(
              m,
              r,
              g,
              E
            );
        }
        if (st(g))
          return x(
            m,
            r,
            g,
            E
          );
        if (Wt(g)) {
          if (L = Wt(g), typeof L != "function") throw Error(o(150));
          return g = L.call(g), Z(
            m,
            r,
            g,
            E
          );
        }
        if (typeof g.then == "function")
          return _t(
            m,
            r,
            ln(g),
            E
          );
        if (g.$$typeof === V)
          return _t(
            m,
            r,
            Fu(m, g),
            E
          );
        en(m, g);
      }
      return typeof g == "string" && g !== "" || typeof g == "number" || typeof g == "bigint" ? (g = "" + g, r !== null && r.tag === 6 ? (e(m, r.sibling), E = u(r, g), E.return = m, m = E) : (e(m, r), E = ji(g, m.mode, E), E.return = m, m = E), i(m)) : e(m, r);
    }
    return function(m, r, g, E) {
      try {
        Wa = 0;
        var L = _t(
          m,
          r,
          g,
          E
        );
        return da = null, L;
      } catch (G) {
        if (G === ra || G === Pu) throw G;
        var rt = rl(29, G, null, m.mode);
        return rt.lanes = E, rt.return = m, rt;
      }
    };
  }
  var Ge = Fo(!0), Io = Fo(!1), ce = !1;
  function ki(t) {
    t.updateQueue = {
      baseState: t.memoizedState,
      firstBaseUpdate: null,
      lastBaseUpdate: null,
      shared: { pending: null, lanes: 0, hiddenCallbacks: null },
      callbacks: null
    };
  }
  function Wi(t, l) {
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
    if (a = a.shared, (yt & 2) !== 0) {
      var u = a.pending;
      return u === null ? l.next = l : (l.next = u.next, u.next = l), a.pending = l, l = wu(t), jo(t, null, e), l;
    }
    return Ju(t, a, l, e), wu(t);
  }
  function Fa(t, l, e) {
    if (l = l.updateQueue, l !== null && (l = l.shared, (e & 4194048) !== 0)) {
      var a = l.lanes;
      a &= t.pendingLanes, e |= a, l.lanes = e, Lf(t, e);
    }
  }
  function $i(t, l) {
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
  var Fi = !1;
  function Ia() {
    if (Fi) {
      var t = sa;
      if (t !== null) throw t;
    }
  }
  function Pa(t, l, e, a) {
    Fi = !1;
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
      var M = u.baseState;
      i = 0, A = b = s = null, f = n;
      do {
        var S = f.lane & -536870913, _ = S !== f.lane;
        if (_ ? (ct & S) === S : (a & S) === S) {
          S !== 0 && S === oa && (Fi = !0), A !== null && (A = A.next = {
            lane: 0,
            tag: f.tag,
            payload: f.payload,
            callback: null,
            next: null
          });
          t: {
            var x = t, Z = f;
            S = l;
            var _t = e;
            switch (Z.tag) {
              case 1:
                if (x = Z.payload, typeof x == "function") {
                  M = x.call(_t, M, S);
                  break t;
                }
                M = x;
                break t;
              case 3:
                x.flags = x.flags & -65537 | 128;
              case 0:
                if (x = Z.payload, S = typeof x == "function" ? x.call(_t, M, S) : x, S == null) break t;
                M = R({}, M, S);
                break t;
              case 2:
                ce = !0;
            }
          }
          S = f.callback, S !== null && (t.flags |= 64, _ && (t.flags |= 8192), _ = u.callbacks, _ === null ? u.callbacks = [S] : _.push(S));
        } else
          _ = {
            lane: S,
            tag: f.tag,
            payload: f.payload,
            callback: f.callback,
            next: null
          }, A === null ? (b = A = _, s = M) : A = A.next = _, i |= S;
        if (f = f.next, f === null) {
          if (f = u.shared.pending, f === null)
            break;
          _ = f, f = _.next, _.next = null, u.lastBaseUpdate = _, u.shared.pending = null;
        }
      } while (!0);
      A === null && (s = M), u.baseState = s, u.firstBaseUpdate = b, u.lastBaseUpdate = A, n === null && (u.shared.lanes = 0), me |= i, t.lanes = i, t.memoizedState = M;
    }
  }
  function Po(t, l) {
    if (typeof t != "function")
      throw Error(o(191, t));
    t.call(l);
  }
  function ts(t, l) {
    var e = t.callbacks;
    if (e !== null)
      for (t.callbacks = null, t = 0; t < e.length; t++)
        Po(e[t], l);
  }
  var ya = d(null), an = d(0);
  function ls(t, l) {
    t = Fl, j(an, t), j(ya, l), Fl = t | l.baseLanes;
  }
  function Ii() {
    j(an, Fl), j(ya, ya.current);
  }
  function Pi() {
    Fl = an.current, O(ya), O(an);
  }
  var dl = d(null), El = null;
  function se(t) {
    var l = t.alternate;
    j(Ct, Ct.current & 1), j(dl, t), El === null && (l === null || ya.current !== null || l.memoizedState !== null) && (El = t);
  }
  function tc(t) {
    j(Ct, Ct.current), j(dl, t), El === null && (El = t);
  }
  function es(t) {
    t.tag === 22 ? (j(Ct, Ct.current), j(dl, t), El === null && (El = t)) : re();
  }
  function re() {
    j(Ct, Ct.current), j(dl, dl.current);
  }
  function yl(t) {
    O(dl), El === t && (El = null), O(Ct);
  }
  var Ct = d(0);
  function un(t) {
    for (var l = t; l !== null; ) {
      if (l.tag === 13) {
        var e = l.memoizedState;
        if (e !== null && (e = e.dehydrated, e === null || cf(e) || ff(e)))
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
  var Zl = 0, I = null, St = null, jt = null, nn = !1, ma = !1, Xe = !1, cn = 0, tu = 0, ha = null, C0 = 0;
  function Ut() {
    throw Error(o(321));
  }
  function lc(t, l) {
    if (l === null) return !1;
    for (var e = 0; e < l.length && e < t.length; e++)
      if (!sl(t[e], l[e])) return !1;
    return !0;
  }
  function ec(t, l, e, a, u, n) {
    return Zl = n, I = l, l.memoizedState = null, l.updateQueue = null, l.lanes = 0, T.H = t === null || t.memoizedState === null ? Gs : gc, Xe = !1, n = e(a, u), Xe = !1, ma && (n = us(
      l,
      e,
      a,
      u
    )), as(t), n;
  }
  function as(t) {
    T.H = au;
    var l = St !== null && St.next !== null;
    if (Zl = 0, jt = St = I = null, nn = !1, tu = 0, ha = null, l) throw Error(o(300));
    t === null || xt || (t = t.dependencies, t !== null && $u(t) && (xt = !0));
  }
  function us(t, l, e, a) {
    I = t;
    var u = 0;
    do {
      if (ma && (ha = null), tu = 0, ma = !1, 25 <= u) throw Error(o(301));
      if (u += 1, jt = St = null, t.updateQueue != null) {
        var n = t.updateQueue;
        n.lastEffect = null, n.events = null, n.stores = null, n.memoCache != null && (n.memoCache.index = 0);
      }
      T.H = Xs, n = l(e, a);
    } while (ma);
    return n;
  }
  function H0() {
    var t = T.H, l = t.useState()[0];
    return l = typeof l.then == "function" ? lu(l) : l, t = t.useState()[0], (St !== null ? St.memoizedState : null) !== t && (I.flags |= 1024), l;
  }
  function ac() {
    var t = cn !== 0;
    return cn = 0, t;
  }
  function uc(t, l, e) {
    l.updateQueue = t.updateQueue, l.flags &= -2053, t.lanes &= ~e;
  }
  function nc(t) {
    if (nn) {
      for (t = t.memoizedState; t !== null; ) {
        var l = t.queue;
        l !== null && (l.pending = null), t = t.next;
      }
      nn = !1;
    }
    Zl = 0, jt = St = I = null, ma = !1, tu = cn = 0, ha = null;
  }
  function Pt() {
    var t = {
      memoizedState: null,
      baseState: null,
      baseQueue: null,
      queue: null,
      next: null
    };
    return jt === null ? I.memoizedState = jt = t : jt = jt.next = t, jt;
  }
  function Ht() {
    if (St === null) {
      var t = I.alternate;
      t = t !== null ? t.memoizedState : null;
    } else t = St.next;
    var l = jt === null ? I.memoizedState : jt.next;
    if (l !== null)
      jt = l, St = t;
    else {
      if (t === null)
        throw I.alternate === null ? Error(o(467)) : Error(o(310));
      St = t, t = {
        memoizedState: St.memoizedState,
        baseState: St.baseState,
        baseQueue: St.baseQueue,
        queue: St.queue,
        next: null
      }, jt === null ? I.memoizedState = jt = t : jt = jt.next = t;
    }
    return jt;
  }
  function fn() {
    return { lastEffect: null, events: null, stores: null, memoCache: null };
  }
  function lu(t) {
    var l = tu;
    return tu += 1, ha === null && (ha = []), t = ko(ha, t, l), l = I, (jt === null ? l.memoizedState : jt.next) === null && (l = l.alternate, T.H = l === null || l.memoizedState === null ? Gs : gc), t;
  }
  function on(t) {
    if (t !== null && typeof t == "object") {
      if (typeof t.then == "function") return lu(t);
      if (t.$$typeof === V) return Kt(t);
    }
    throw Error(o(438, String(t)));
  }
  function ic(t) {
    var l = null, e = I.updateQueue;
    if (e !== null && (l = e.memoCache), l == null) {
      var a = I.alternate;
      a !== null && (a = a.updateQueue, a !== null && (a = a.memoCache, a != null && (l = {
        data: a.data.map(function(u) {
          return u.slice();
        }),
        index: 0
      })));
    }
    if (l == null && (l = { data: [], index: 0 }), e === null && (e = fn(), I.updateQueue = e), e.memoCache = l, e = l.data[l.index], e === void 0)
      for (e = l.data[l.index] = Array(t), a = 0; a < t; a++)
        e[a] = gl;
    return l.index++, e;
  }
  function Vl(t, l) {
    return typeof l == "function" ? l(t) : l;
  }
  function sn(t) {
    var l = Ht();
    return cc(l, St, t);
  }
  function cc(t, l, e) {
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
        var M = b.lane & -536870913;
        if (M !== b.lane ? (ct & M) === M : (Zl & M) === M) {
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
            }), M === oa && (A = !0);
          else if ((Zl & S) === S) {
            b = b.next, S === oa && (A = !0);
            continue;
          } else
            M = {
              lane: 0,
              revertLane: b.revertLane,
              gesture: null,
              action: b.action,
              hasEagerState: b.hasEagerState,
              eagerState: b.eagerState,
              next: null
            }, s === null ? (f = s = M, i = n) : s = s.next = M, I.lanes |= S, me |= S;
          M = b.action, Xe && e(n, M), n = b.hasEagerState ? b.eagerState : e(n, M);
        } else
          S = {
            lane: M,
            revertLane: b.revertLane,
            gesture: b.gesture,
            action: b.action,
            hasEagerState: b.hasEagerState,
            eagerState: b.eagerState,
            next: null
          }, s === null ? (f = s = S, i = n) : s = s.next = S, I.lanes |= M, me |= M;
        b = b.next;
      } while (b !== null && b !== l);
      if (s === null ? i = n : s.next = f, !sl(n, t.memoizedState) && (xt = !0, A && (e = sa, e !== null)))
        throw e;
      t.memoizedState = n, t.baseState = i, t.baseQueue = s, a.lastRenderedState = n;
    }
    return u === null && (a.lanes = 0), [t.memoizedState, a.dispatch];
  }
  function fc(t) {
    var l = Ht(), e = l.queue;
    if (e === null) throw Error(o(311));
    e.lastRenderedReducer = t;
    var a = e.dispatch, u = e.pending, n = l.memoizedState;
    if (u !== null) {
      e.pending = null;
      var i = u = u.next;
      do
        n = t(n, i.action), i = i.next;
      while (i !== u);
      sl(n, l.memoizedState) || (xt = !0), l.memoizedState = n, l.baseQueue === null && (l.baseState = n), e.lastRenderedState = n;
    }
    return [n, a];
  }
  function ns(t, l, e) {
    var a = I, u = Ht(), n = ot;
    if (n) {
      if (e === void 0) throw Error(o(407));
      e = e();
    } else e = l();
    var i = !sl(
      (St || u).memoizedState,
      e
    );
    if (i && (u.memoizedState = e, xt = !0), u = u.queue, rc(fs.bind(null, a, u, t), [
      t
    ]), u.getSnapshot !== l || i || jt !== null && jt.memoizedState.tag & 1) {
      if (a.flags |= 2048, va(
        9,
        { destroy: void 0 },
        cs.bind(
          null,
          a,
          u,
          e,
          l
        ),
        null
      ), At === null) throw Error(o(349));
      n || (Zl & 127) !== 0 || is(a, l, e);
    }
    return e;
  }
  function is(t, l, e) {
    t.flags |= 16384, t = { getSnapshot: l, value: e }, l = I.updateQueue, l === null ? (l = fn(), I.updateQueue = l, l.stores = [t]) : (e = l.stores, e === null ? l.stores = [t] : e.push(t));
  }
  function cs(t, l, e, a) {
    l.value = e, l.getSnapshot = a, os(l) && ss(t);
  }
  function fs(t, l, e) {
    return e(function() {
      os(l) && ss(t);
    });
  }
  function os(t) {
    var l = t.getSnapshot;
    t = t.value;
    try {
      var e = l();
      return !sl(t, e);
    } catch {
      return !0;
    }
  }
  function ss(t) {
    var l = Ne(t, 2);
    l !== null && il(l, t, 2);
  }
  function oc(t) {
    var l = Pt();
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
  function rs(t, l, e, a) {
    return t.baseState = e, cc(
      t,
      St,
      typeof a == "function" ? a : Vl
    );
  }
  function B0(t, l, e, a, u) {
    if (yn(t)) throw Error(o(485));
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
      T.T !== null ? e(!0) : n.isTransition = !1, a(n), e = l.pending, e === null ? (n.next = l.pending = n, ds(l, n)) : (n.next = e.next, l.pending = e.next = n);
    }
  }
  function ds(t, l) {
    var e = l.action, a = l.payload, u = t.state;
    if (l.isTransition) {
      var n = T.T, i = {};
      T.T = i;
      try {
        var f = e(u, a), s = T.S;
        s !== null && s(i, f), ys(t, l, f);
      } catch (b) {
        sc(t, l, b);
      } finally {
        n !== null && i.types !== null && (n.types = i.types), T.T = n;
      }
    } else
      try {
        n = e(u, a), ys(t, l, n);
      } catch (b) {
        sc(t, l, b);
      }
  }
  function ys(t, l, e) {
    e !== null && typeof e == "object" && typeof e.then == "function" ? e.then(
      function(a) {
        ms(t, l, a);
      },
      function(a) {
        return sc(t, l, a);
      }
    ) : ms(t, l, e);
  }
  function ms(t, l, e) {
    l.status = "fulfilled", l.value = e, hs(l), t.state = e, l = t.pending, l !== null && (e = l.next, e === l ? t.pending = null : (e = e.next, l.next = e, ds(t, e)));
  }
  function sc(t, l, e) {
    var a = t.pending;
    if (t.pending = null, a !== null) {
      a = a.next;
      do
        l.status = "rejected", l.reason = e, hs(l), l = l.next;
      while (l !== a);
    }
    t.action = null;
  }
  function hs(t) {
    t = t.listeners;
    for (var l = 0; l < t.length; l++) (0, t[l])();
  }
  function vs(t, l) {
    return l;
  }
  function gs(t, l) {
    if (ot) {
      var e = At.formState;
      if (e !== null) {
        t: {
          var a = I;
          if (ot) {
            if (Et) {
              l: {
                for (var u = Et, n = Al; u.nodeType !== 8; ) {
                  if (!n) {
                    u = null;
                    break l;
                  }
                  if (u = Ml(
                    u.nextSibling
                  ), u === null) {
                    u = null;
                    break l;
                  }
                }
                n = u.data, u = n === "F!" || n === "F" ? u : null;
              }
              if (u) {
                Et = Ml(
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
    return e = Pt(), e.memoizedState = e.baseState = l, a = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: vs,
      lastRenderedState: l
    }, e.queue = a, e = xs.bind(
      null,
      I,
      a
    ), a.dispatch = e, a = oc(!1), n = vc.bind(
      null,
      I,
      !1,
      a.queue
    ), a = Pt(), u = {
      state: l,
      dispatch: null,
      action: t,
      pending: null
    }, a.queue = u, e = B0.bind(
      null,
      I,
      u,
      n,
      e
    ), u.dispatch = e, a.memoizedState = t, [l, e, !1];
  }
  function bs(t) {
    var l = Ht();
    return Ss(l, St, t);
  }
  function Ss(t, l, e) {
    if (l = cc(
      t,
      l,
      vs
    )[0], t = sn(Vl)[0], typeof l == "object" && l !== null && typeof l.then == "function")
      try {
        var a = lu(l);
      } catch (i) {
        throw i === ra ? Pu : i;
      }
    else a = l;
    l = Ht();
    var u = l.queue, n = u.dispatch;
    return e !== l.memoizedState && (I.flags |= 2048, va(
      9,
      { destroy: void 0 },
      j0.bind(null, u, e),
      null
    )), [a, n, t];
  }
  function j0(t, l) {
    t.action = l;
  }
  function ps(t) {
    var l = Ht(), e = St;
    if (e !== null)
      return Ss(l, e, t);
    Ht(), l = l.memoizedState, e = Ht();
    var a = e.queue.dispatch;
    return e.memoizedState = t, [l, a, !1];
  }
  function va(t, l, e, a) {
    return t = { tag: t, create: e, deps: a, inst: l, next: null }, l = I.updateQueue, l === null && (l = fn(), I.updateQueue = l), e = l.lastEffect, e === null ? l.lastEffect = t.next = t : (a = e.next, e.next = t, t.next = a, l.lastEffect = t), t;
  }
  function _s() {
    return Ht().memoizedState;
  }
  function rn(t, l, e, a) {
    var u = Pt();
    I.flags |= t, u.memoizedState = va(
      1 | l,
      { destroy: void 0 },
      e,
      a === void 0 ? null : a
    );
  }
  function dn(t, l, e, a) {
    var u = Ht();
    a = a === void 0 ? null : a;
    var n = u.memoizedState.inst;
    St !== null && a !== null && lc(a, St.memoizedState.deps) ? u.memoizedState = va(l, n, e, a) : (I.flags |= t, u.memoizedState = va(
      1 | l,
      n,
      e,
      a
    ));
  }
  function zs(t, l) {
    rn(8390656, 8, t, l);
  }
  function rc(t, l) {
    dn(2048, 8, t, l);
  }
  function x0(t) {
    I.flags |= 4;
    var l = I.updateQueue;
    if (l === null)
      l = fn(), I.updateQueue = l, l.events = [t];
    else {
      var e = l.events;
      e === null ? l.events = [t] : e.push(t);
    }
  }
  function Ts(t) {
    var l = Ht().memoizedState;
    return x0({ ref: l, nextImpl: t }), function() {
      if ((yt & 2) !== 0) throw Error(o(440));
      return l.impl.apply(void 0, arguments);
    };
  }
  function As(t, l) {
    return dn(4, 2, t, l);
  }
  function Es(t, l) {
    return dn(4, 4, t, l);
  }
  function Ms(t, l) {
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
  function Os(t, l, e) {
    e = e != null ? e.concat([t]) : null, dn(4, 4, Ms.bind(null, l, t), e);
  }
  function dc() {
  }
  function Ds(t, l) {
    var e = Ht();
    l = l === void 0 ? null : l;
    var a = e.memoizedState;
    return l !== null && lc(l, a[1]) ? a[0] : (e.memoizedState = [t, l], t);
  }
  function Us(t, l) {
    var e = Ht();
    l = l === void 0 ? null : l;
    var a = e.memoizedState;
    if (l !== null && lc(l, a[1]))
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
  function yc(t, l, e) {
    return e === void 0 || (Zl & 1073741824) !== 0 && (ct & 261930) === 0 ? t.memoizedState = l : (t.memoizedState = e, t = Rr(), I.lanes |= t, me |= t, e);
  }
  function Rs(t, l, e, a) {
    return sl(e, l) ? e : ya.current !== null ? (t = yc(t, e, a), sl(t, l) || (xt = !0), t) : (Zl & 42) === 0 || (Zl & 1073741824) !== 0 && (ct & 261930) === 0 ? (xt = !0, t.memoizedState = e) : (t = Rr(), I.lanes |= t, me |= t, l);
  }
  function Ns(t, l, e, a, u) {
    var n = B.p;
    B.p = n !== 0 && 8 > n ? n : 8;
    var i = T.T, f = {};
    T.T = f, vc(t, !1, l, e);
    try {
      var s = u(), b = T.S;
      if (b !== null && b(f, s), s !== null && typeof s == "object" && typeof s.then == "function") {
        var A = N0(
          s,
          a
        );
        eu(
          t,
          l,
          A,
          vl(t)
        );
      } else
        eu(
          t,
          l,
          a,
          vl(t)
        );
    } catch (M) {
      eu(
        t,
        l,
        { then: function() {
        }, status: "rejected", reason: M },
        vl()
      );
    } finally {
      B.p = n, i !== null && f.types !== null && (i.types = f.types), T.T = i;
    }
  }
  function q0() {
  }
  function mc(t, l, e, a) {
    if (t.tag !== 5) throw Error(o(476));
    var u = Cs(t).queue;
    Ns(
      t,
      u,
      l,
      K,
      e === null ? q0 : function() {
        return Hs(t), e(a);
      }
    );
  }
  function Cs(t) {
    var l = t.memoizedState;
    if (l !== null) return l;
    l = {
      memoizedState: K,
      baseState: K,
      baseQueue: null,
      queue: {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: Vl,
        lastRenderedState: K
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
  function Hs(t) {
    var l = Cs(t);
    l.next === null && (l = t.alternate.memoizedState), eu(
      t,
      l.next.queue,
      {},
      vl()
    );
  }
  function hc() {
    return Kt(Su);
  }
  function Bs() {
    return Ht().memoizedState;
  }
  function js() {
    return Ht().memoizedState;
  }
  function Y0(t) {
    for (var l = t.return; l !== null; ) {
      switch (l.tag) {
        case 24:
        case 3:
          var e = vl();
          t = fe(e);
          var a = oe(l, t, e);
          a !== null && (il(a, l, e), Fa(a, l, e)), l = { cache: Vi() }, t.payload = l;
          return;
      }
      l = l.return;
    }
  }
  function G0(t, l, e) {
    var a = vl();
    e = {
      lane: a,
      revertLane: 0,
      gesture: null,
      action: e,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, yn(t) ? qs(l, e) : (e = Hi(t, l, e, a), e !== null && (il(e, t, a), Ys(e, l, a)));
  }
  function xs(t, l, e) {
    var a = vl();
    eu(t, l, e, a);
  }
  function eu(t, l, e, a) {
    var u = {
      lane: a,
      revertLane: 0,
      gesture: null,
      action: e,
      hasEagerState: !1,
      eagerState: null,
      next: null
    };
    if (yn(t)) qs(l, u);
    else {
      var n = t.alternate;
      if (t.lanes === 0 && (n === null || n.lanes === 0) && (n = l.lastRenderedReducer, n !== null))
        try {
          var i = l.lastRenderedState, f = n(i, e);
          if (u.hasEagerState = !0, u.eagerState = f, sl(f, i))
            return Ju(t, l, u, 0), At === null && Ku(), !1;
        } catch {
        }
      if (e = Hi(t, l, u, a), e !== null)
        return il(e, t, a), Ys(e, l, a), !0;
    }
    return !1;
  }
  function vc(t, l, e, a) {
    if (a = {
      lane: 2,
      revertLane: kc(),
      gesture: null,
      action: a,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, yn(t)) {
      if (l) throw Error(o(479));
    } else
      l = Hi(
        t,
        e,
        a,
        2
      ), l !== null && il(l, t, 2);
  }
  function yn(t) {
    var l = t.alternate;
    return t === I || l !== null && l === I;
  }
  function qs(t, l) {
    ma = nn = !0;
    var e = t.pending;
    e === null ? l.next = l : (l.next = e.next, e.next = l), t.pending = l;
  }
  function Ys(t, l, e) {
    if ((e & 4194048) !== 0) {
      var a = l.lanes;
      a &= t.pendingLanes, e |= a, l.lanes = e, Lf(t, e);
    }
  }
  var au = {
    readContext: Kt,
    use: on,
    useCallback: Ut,
    useContext: Ut,
    useEffect: Ut,
    useImperativeHandle: Ut,
    useLayoutEffect: Ut,
    useInsertionEffect: Ut,
    useMemo: Ut,
    useReducer: Ut,
    useRef: Ut,
    useState: Ut,
    useDebugValue: Ut,
    useDeferredValue: Ut,
    useTransition: Ut,
    useSyncExternalStore: Ut,
    useId: Ut,
    useHostTransitionStatus: Ut,
    useFormState: Ut,
    useActionState: Ut,
    useOptimistic: Ut,
    useMemoCache: Ut,
    useCacheRefresh: Ut
  };
  au.useEffectEvent = Ut;
  var Gs = {
    readContext: Kt,
    use: on,
    useCallback: function(t, l) {
      return Pt().memoizedState = [
        t,
        l === void 0 ? null : l
      ], t;
    },
    useContext: Kt,
    useEffect: zs,
    useImperativeHandle: function(t, l, e) {
      e = e != null ? e.concat([t]) : null, rn(
        4194308,
        4,
        Ms.bind(null, l, t),
        e
      );
    },
    useLayoutEffect: function(t, l) {
      return rn(4194308, 4, t, l);
    },
    useInsertionEffect: function(t, l) {
      rn(4, 2, t, l);
    },
    useMemo: function(t, l) {
      var e = Pt();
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
      var a = Pt();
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
      }, a.queue = t, t = t.dispatch = G0.bind(
        null,
        I,
        t
      ), [a.memoizedState, t];
    },
    useRef: function(t) {
      var l = Pt();
      return t = { current: t }, l.memoizedState = t;
    },
    useState: function(t) {
      t = oc(t);
      var l = t.queue, e = xs.bind(null, I, l);
      return l.dispatch = e, [t.memoizedState, e];
    },
    useDebugValue: dc,
    useDeferredValue: function(t, l) {
      var e = Pt();
      return yc(e, t, l);
    },
    useTransition: function() {
      var t = oc(!1);
      return t = Ns.bind(
        null,
        I,
        t.queue,
        !0,
        !1
      ), Pt().memoizedState = t, [!1, t];
    },
    useSyncExternalStore: function(t, l, e) {
      var a = I, u = Pt();
      if (ot) {
        if (e === void 0)
          throw Error(o(407));
        e = e();
      } else {
        if (e = l(), At === null)
          throw Error(o(349));
        (ct & 127) !== 0 || is(a, l, e);
      }
      u.memoizedState = e;
      var n = { value: e, getSnapshot: l };
      return u.queue = n, zs(fs.bind(null, a, n, t), [
        t
      ]), a.flags |= 2048, va(
        9,
        { destroy: void 0 },
        cs.bind(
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
      var t = Pt(), l = At.identifierPrefix;
      if (ot) {
        var e = Cl, a = Nl;
        e = (a & ~(1 << 32 - ol(a) - 1)).toString(32) + e, l = "_" + l + "R_" + e, e = cn++, 0 < e && (l += "H" + e.toString(32)), l += "_";
      } else
        e = C0++, l = "_" + l + "r_" + e.toString(32) + "_";
      return t.memoizedState = l;
    },
    useHostTransitionStatus: hc,
    useFormState: gs,
    useActionState: gs,
    useOptimistic: function(t) {
      var l = Pt();
      l.memoizedState = l.baseState = t;
      var e = {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: null,
        lastRenderedState: null
      };
      return l.queue = e, l = vc.bind(
        null,
        I,
        !0,
        e
      ), e.dispatch = l, [t, l];
    },
    useMemoCache: ic,
    useCacheRefresh: function() {
      return Pt().memoizedState = Y0.bind(
        null,
        I
      );
    },
    useEffectEvent: function(t) {
      var l = Pt(), e = { impl: t };
      return l.memoizedState = e, function() {
        if ((yt & 2) !== 0)
          throw Error(o(440));
        return e.impl.apply(void 0, arguments);
      };
    }
  }, gc = {
    readContext: Kt,
    use: on,
    useCallback: Ds,
    useContext: Kt,
    useEffect: rc,
    useImperativeHandle: Os,
    useInsertionEffect: As,
    useLayoutEffect: Es,
    useMemo: Us,
    useReducer: sn,
    useRef: _s,
    useState: function() {
      return sn(Vl);
    },
    useDebugValue: dc,
    useDeferredValue: function(t, l) {
      var e = Ht();
      return Rs(
        e,
        St.memoizedState,
        t,
        l
      );
    },
    useTransition: function() {
      var t = sn(Vl)[0], l = Ht().memoizedState;
      return [
        typeof t == "boolean" ? t : lu(t),
        l
      ];
    },
    useSyncExternalStore: ns,
    useId: Bs,
    useHostTransitionStatus: hc,
    useFormState: bs,
    useActionState: bs,
    useOptimistic: function(t, l) {
      var e = Ht();
      return rs(e, St, t, l);
    },
    useMemoCache: ic,
    useCacheRefresh: js
  };
  gc.useEffectEvent = Ts;
  var Xs = {
    readContext: Kt,
    use: on,
    useCallback: Ds,
    useContext: Kt,
    useEffect: rc,
    useImperativeHandle: Os,
    useInsertionEffect: As,
    useLayoutEffect: Es,
    useMemo: Us,
    useReducer: fc,
    useRef: _s,
    useState: function() {
      return fc(Vl);
    },
    useDebugValue: dc,
    useDeferredValue: function(t, l) {
      var e = Ht();
      return St === null ? yc(e, t, l) : Rs(
        e,
        St.memoizedState,
        t,
        l
      );
    },
    useTransition: function() {
      var t = fc(Vl)[0], l = Ht().memoizedState;
      return [
        typeof t == "boolean" ? t : lu(t),
        l
      ];
    },
    useSyncExternalStore: ns,
    useId: Bs,
    useHostTransitionStatus: hc,
    useFormState: ps,
    useActionState: ps,
    useOptimistic: function(t, l) {
      var e = Ht();
      return St !== null ? rs(e, St, t, l) : (e.baseState = t, [t, e.queue.dispatch]);
    },
    useMemoCache: ic,
    useCacheRefresh: js
  };
  Xs.useEffectEvent = Ts;
  function bc(t, l, e, a) {
    l = t.memoizedState, e = e(a, l), e = e == null ? l : R({}, l, e), t.memoizedState = e, t.lanes === 0 && (t.updateQueue.baseState = e);
  }
  var Sc = {
    enqueueSetState: function(t, l, e) {
      t = t._reactInternals;
      var a = vl(), u = fe(a);
      u.payload = l, e != null && (u.callback = e), l = oe(t, u, a), l !== null && (il(l, t, a), Fa(l, t, a));
    },
    enqueueReplaceState: function(t, l, e) {
      t = t._reactInternals;
      var a = vl(), u = fe(a);
      u.tag = 1, u.payload = l, e != null && (u.callback = e), l = oe(t, u, a), l !== null && (il(l, t, a), Fa(l, t, a));
    },
    enqueueForceUpdate: function(t, l) {
      t = t._reactInternals;
      var e = vl(), a = fe(e);
      a.tag = 2, l != null && (a.callback = l), l = oe(t, a, e), l !== null && (il(l, t, e), Fa(l, t, e));
    }
  };
  function Qs(t, l, e, a, u, n, i) {
    return t = t.stateNode, typeof t.shouldComponentUpdate == "function" ? t.shouldComponentUpdate(a, n, i) : l.prototype && l.prototype.isPureReactComponent ? !Za(e, a) || !Za(u, n) : !0;
  }
  function Ls(t, l, e, a) {
    t = l.state, typeof l.componentWillReceiveProps == "function" && l.componentWillReceiveProps(e, a), typeof l.UNSAFE_componentWillReceiveProps == "function" && l.UNSAFE_componentWillReceiveProps(e, a), l.state !== t && Sc.enqueueReplaceState(l, l.state, null);
  }
  function Qe(t, l) {
    var e = l;
    if ("ref" in l) {
      e = {};
      for (var a in l)
        a !== "ref" && (e[a] = l[a]);
    }
    if (t = t.defaultProps) {
      e === l && (e = R({}, e));
      for (var u in t)
        e[u] === void 0 && (e[u] = t[u]);
    }
    return e;
  }
  function Zs(t) {
    Vu(t);
  }
  function Vs(t) {
    console.error(t);
  }
  function Ks(t) {
    Vu(t);
  }
  function mn(t, l) {
    try {
      var e = t.onUncaughtError;
      e(l.value, { componentStack: l.stack });
    } catch (a) {
      setTimeout(function() {
        throw a;
      });
    }
  }
  function Js(t, l, e) {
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
  function pc(t, l, e) {
    return e = fe(e), e.tag = 3, e.payload = { element: null }, e.callback = function() {
      mn(t, l);
    }, e;
  }
  function ws(t) {
    return t = fe(t), t.tag = 3, t;
  }
  function ks(t, l, e, a) {
    var u = e.type.getDerivedStateFromError;
    if (typeof u == "function") {
      var n = a.value;
      t.payload = function() {
        return u(n);
      }, t.callback = function() {
        Js(l, e, a);
      };
    }
    var i = e.stateNode;
    i !== null && typeof i.componentDidCatch == "function" && (t.callback = function() {
      Js(l, e, a), typeof u != "function" && (he === null ? he = /* @__PURE__ */ new Set([this]) : he.add(this));
      var f = a.stack;
      this.componentDidCatch(a.value, {
        componentStack: f !== null ? f : ""
      });
    });
  }
  function X0(t, l, e, a, u) {
    if (e.flags |= 32768, a !== null && typeof a == "object" && typeof a.then == "function") {
      if (l = e.alternate, l !== null && fa(
        l,
        e,
        u,
        !0
      ), e = dl.current, e !== null) {
        switch (e.tag) {
          case 31:
          case 13:
            return El === null ? Mn() : e.alternate === null && Rt === 0 && (Rt = 3), e.flags &= -257, e.flags |= 65536, e.lanes = u, a === tn ? e.flags |= 16384 : (l = e.updateQueue, l === null ? e.updateQueue = /* @__PURE__ */ new Set([a]) : l.add(a), Kc(t, a, u)), !1;
          case 22:
            return e.flags |= 65536, a === tn ? e.flags |= 16384 : (l = e.updateQueue, l === null ? (l = {
              transitions: null,
              markerInstances: null,
              retryQueue: /* @__PURE__ */ new Set([a])
            }, e.updateQueue = l) : (e = l.retryQueue, e === null ? l.retryQueue = /* @__PURE__ */ new Set([a]) : e.add(a)), Kc(t, a, u)), !1;
        }
        throw Error(o(435, e.tag));
      }
      return Kc(t, a, u), Mn(), !1;
    }
    if (ot)
      return l = dl.current, l !== null ? ((l.flags & 65536) === 0 && (l.flags |= 256), l.flags |= 65536, l.lanes = u, a !== Gi && (t = Error(o(422), { cause: a }), Ja(_l(t, e)))) : (a !== Gi && (l = Error(o(423), {
        cause: a
      }), Ja(
        _l(l, e)
      )), t = t.current.alternate, t.flags |= 65536, u &= -u, t.lanes |= u, a = _l(a, e), u = pc(
        t.stateNode,
        a,
        u
      ), $i(t, u), Rt !== 4 && (Rt = 2)), !1;
    var n = Error(o(520), { cause: a });
    if (n = _l(n, e), ru === null ? ru = [n] : ru.push(n), Rt !== 4 && (Rt = 2), l === null) return !0;
    a = _l(a, e), e = l;
    do {
      switch (e.tag) {
        case 3:
          return e.flags |= 65536, t = u & -u, e.lanes |= t, t = pc(e.stateNode, a, t), $i(e, t), !1;
        case 1:
          if (l = e.type, n = e.stateNode, (e.flags & 128) === 0 && (typeof l.getDerivedStateFromError == "function" || n !== null && typeof n.componentDidCatch == "function" && (he === null || !he.has(n))))
            return e.flags |= 65536, u &= -u, e.lanes |= u, u = ws(u), ks(
              u,
              t,
              e,
              a
            ), $i(e, u), !1;
      }
      e = e.return;
    } while (e !== null);
    return !1;
  }
  var _c = Error(o(461)), xt = !1;
  function Jt(t, l, e, a) {
    l.child = t === null ? Io(l, null, e, a) : Ge(
      l,
      t.child,
      e,
      a
    );
  }
  function Ws(t, l, e, a, u) {
    e = e.render;
    var n = l.ref;
    if ("ref" in a) {
      var i = {};
      for (var f in a)
        f !== "ref" && (i[f] = a[f]);
    } else i = a;
    return je(l), a = ec(
      t,
      l,
      e,
      i,
      n,
      u
    ), f = ac(), t !== null && !xt ? (uc(t, l, u), Kl(t, l, u)) : (ot && f && qi(l), l.flags |= 1, Jt(t, l, a, u), l.child);
  }
  function $s(t, l, e, a, u) {
    if (t === null) {
      var n = e.type;
      return typeof n == "function" && !Bi(n) && n.defaultProps === void 0 && e.compare === null ? (l.tag = 15, l.type = n, Fs(
        t,
        l,
        n,
        a,
        u
      )) : (t = ku(
        e.type,
        null,
        a,
        l,
        l.mode,
        u
      ), t.ref = l.ref, t.return = l, l.child = t);
    }
    if (n = t.child, !Uc(t, u)) {
      var i = n.memoizedProps;
      if (e = e.compare, e = e !== null ? e : Za, e(i, a) && t.ref === l.ref)
        return Kl(t, l, u);
    }
    return l.flags |= 1, t = Gl(n, a), t.ref = l.ref, t.return = l, l.child = t;
  }
  function Fs(t, l, e, a, u) {
    if (t !== null) {
      var n = t.memoizedProps;
      if (Za(n, a) && t.ref === l.ref)
        if (xt = !1, l.pendingProps = a = n, Uc(t, u))
          (t.flags & 131072) !== 0 && (xt = !0);
        else
          return l.lanes = t.lanes, Kl(t, l, u);
    }
    return zc(
      t,
      l,
      e,
      a,
      u
    );
  }
  function Is(t, l, e, a) {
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
        return Ps(
          t,
          l,
          n,
          e,
          a
        );
      }
      if ((e & 536870912) !== 0)
        l.memoizedState = { baseLanes: 0, cachePool: null }, t !== null && Iu(
          l,
          n !== null ? n.cachePool : null
        ), n !== null ? ls(l, n) : Ii(), es(l);
      else
        return a = l.lanes = 536870912, Ps(
          t,
          l,
          n !== null ? n.baseLanes | e : e,
          e,
          a
        );
    } else
      n !== null ? (Iu(l, n.cachePool), ls(l, n), re(), l.memoizedState = null) : (t !== null && Iu(l, null), Ii(), re());
    return Jt(t, l, u, e), l.child;
  }
  function uu(t, l) {
    return t !== null && t.tag === 22 || l.stateNode !== null || (l.stateNode = {
      _visibility: 1,
      _pendingMarkers: null,
      _retryCache: null,
      _transitions: null
    }), l.sibling;
  }
  function Ps(t, l, e, a, u) {
    var n = Ji();
    return n = n === null ? null : { parent: Bt._currentValue, pool: n }, l.memoizedState = {
      baseLanes: e,
      cachePool: n
    }, t !== null && Iu(l, null), Ii(), es(l), t !== null && fa(t, l, a, !0), l.childLanes = u, null;
  }
  function hn(t, l) {
    return l = gn(
      { mode: l.mode, children: l.children },
      t.mode
    ), l.ref = t.ref, t.child = l, l.return = t, l;
  }
  function tr(t, l, e) {
    return Ge(l, t.child, null, e), t = hn(l, l.pendingProps), t.flags |= 2, yl(l), l.memoizedState = null, t;
  }
  function Q0(t, l, e) {
    var a = l.pendingProps, u = (l.flags & 128) !== 0;
    if (l.flags &= -129, t === null) {
      if (ot) {
        if (a.mode === "hidden")
          return t = hn(l, a), l.lanes = 536870912, uu(null, t);
        if (tc(l), (t = Et) ? (t = dd(
          t,
          Al
        ), t = t !== null && t.data === "&" ? t : null, t !== null && (l.memoizedState = {
          dehydrated: t,
          treeContext: ae !== null ? { id: Nl, overflow: Cl } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = qo(t), e.return = l, l.child = e, Vt = l, Et = null)) : t = null, t === null) throw ne(l);
        return l.lanes = 536870912, null;
      }
      return hn(l, a);
    }
    var n = t.memoizedState;
    if (n !== null) {
      var i = n.dehydrated;
      if (tc(l), u)
        if (l.flags & 256)
          l.flags &= -257, l = tr(
            t,
            l,
            e
          );
        else if (l.memoizedState !== null)
          l.child = t.child, l.flags |= 128, l = null;
        else throw Error(o(558));
      else if (xt || fa(t, l, e, !1), u = (e & t.childLanes) !== 0, xt || u) {
        if (a = At, a !== null && (i = Zf(a, e), i !== 0 && i !== n.retryLane))
          throw n.retryLane = i, Ne(t, i), il(a, t, i), _c;
        Mn(), l = tr(
          t,
          l,
          e
        );
      } else
        t = n.treeContext, Et = Ml(i.nextSibling), Vt = l, ot = !0, ue = null, Al = !1, t !== null && Xo(l, t), l = hn(l, a), l.flags |= 4096;
      return l;
    }
    return t = Gl(t.child, {
      mode: a.mode,
      children: a.children
    }), t.ref = l.ref, l.child = t, t.return = l, t;
  }
  function vn(t, l) {
    var e = l.ref;
    if (e === null)
      t !== null && t.ref !== null && (l.flags |= 4194816);
    else {
      if (typeof e != "function" && typeof e != "object")
        throw Error(o(284));
      (t === null || t.ref !== e) && (l.flags |= 4194816);
    }
  }
  function zc(t, l, e, a, u) {
    return je(l), e = ec(
      t,
      l,
      e,
      a,
      void 0,
      u
    ), a = ac(), t !== null && !xt ? (uc(t, l, u), Kl(t, l, u)) : (ot && a && qi(l), l.flags |= 1, Jt(t, l, e, u), l.child);
  }
  function lr(t, l, e, a, u, n) {
    return je(l), l.updateQueue = null, e = us(
      l,
      a,
      e,
      u
    ), as(t), a = ac(), t !== null && !xt ? (uc(t, l, n), Kl(t, l, n)) : (ot && a && qi(l), l.flags |= 1, Jt(t, l, e, n), l.child);
  }
  function er(t, l, e, a, u) {
    if (je(l), l.stateNode === null) {
      var n = ua, i = e.contextType;
      typeof i == "object" && i !== null && (n = Kt(i)), n = new e(a, n), l.memoizedState = n.state !== null && n.state !== void 0 ? n.state : null, n.updater = Sc, l.stateNode = n, n._reactInternals = l, n = l.stateNode, n.props = a, n.state = l.memoizedState, n.refs = {}, ki(l), i = e.contextType, n.context = typeof i == "object" && i !== null ? Kt(i) : ua, n.state = l.memoizedState, i = e.getDerivedStateFromProps, typeof i == "function" && (bc(
        l,
        e,
        i,
        a
      ), n.state = l.memoizedState), typeof e.getDerivedStateFromProps == "function" || typeof n.getSnapshotBeforeUpdate == "function" || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (i = n.state, typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount(), i !== n.state && Sc.enqueueReplaceState(n, n.state, null), Pa(l, a, n, u), Ia(), n.state = l.memoizedState), typeof n.componentDidMount == "function" && (l.flags |= 4194308), a = !0;
    } else if (t === null) {
      n = l.stateNode;
      var f = l.memoizedProps, s = Qe(e, f);
      n.props = s;
      var b = n.context, A = e.contextType;
      i = ua, typeof A == "object" && A !== null && (i = Kt(A));
      var M = e.getDerivedStateFromProps;
      A = typeof M == "function" || typeof n.getSnapshotBeforeUpdate == "function", f = l.pendingProps !== f, A || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (f || b !== i) && Ls(
        l,
        n,
        a,
        i
      ), ce = !1;
      var S = l.memoizedState;
      n.state = S, Pa(l, a, n, u), Ia(), b = l.memoizedState, f || S !== b || ce ? (typeof M == "function" && (bc(
        l,
        e,
        M,
        a
      ), b = l.memoizedState), (s = ce || Qs(
        l,
        e,
        s,
        a,
        S,
        b,
        i
      )) ? (A || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount()), typeof n.componentDidMount == "function" && (l.flags |= 4194308)) : (typeof n.componentDidMount == "function" && (l.flags |= 4194308), l.memoizedProps = a, l.memoizedState = b), n.props = a, n.state = b, n.context = i, a = s) : (typeof n.componentDidMount == "function" && (l.flags |= 4194308), a = !1);
    } else {
      n = l.stateNode, Wi(t, l), i = l.memoizedProps, A = Qe(e, i), n.props = A, M = l.pendingProps, S = n.context, b = e.contextType, s = ua, typeof b == "object" && b !== null && (s = Kt(b)), f = e.getDerivedStateFromProps, (b = typeof f == "function" || typeof n.getSnapshotBeforeUpdate == "function") || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (i !== M || S !== s) && Ls(
        l,
        n,
        a,
        s
      ), ce = !1, S = l.memoizedState, n.state = S, Pa(l, a, n, u), Ia();
      var _ = l.memoizedState;
      i !== M || S !== _ || ce || t !== null && t.dependencies !== null && $u(t.dependencies) ? (typeof f == "function" && (bc(
        l,
        e,
        f,
        a
      ), _ = l.memoizedState), (A = ce || Qs(
        l,
        e,
        A,
        a,
        S,
        _,
        s
      ) || t !== null && t.dependencies !== null && $u(t.dependencies)) ? (b || typeof n.UNSAFE_componentWillUpdate != "function" && typeof n.componentWillUpdate != "function" || (typeof n.componentWillUpdate == "function" && n.componentWillUpdate(a, _, s), typeof n.UNSAFE_componentWillUpdate == "function" && n.UNSAFE_componentWillUpdate(
        a,
        _,
        s
      )), typeof n.componentDidUpdate == "function" && (l.flags |= 4), typeof n.getSnapshotBeforeUpdate == "function" && (l.flags |= 1024)) : (typeof n.componentDidUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 1024), l.memoizedProps = a, l.memoizedState = _), n.props = a, n.state = _, n.context = s, a = A) : (typeof n.componentDidUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 1024), a = !1);
    }
    return n = a, vn(t, l), a = (l.flags & 128) !== 0, n || a ? (n = l.stateNode, e = a && typeof e.getDerivedStateFromError != "function" ? null : n.render(), l.flags |= 1, t !== null && a ? (l.child = Ge(
      l,
      t.child,
      null,
      u
    ), l.child = Ge(
      l,
      null,
      e,
      u
    )) : Jt(t, l, e, u), l.memoizedState = n.state, t = l.child) : t = Kl(
      t,
      l,
      u
    ), t;
  }
  function ar(t, l, e, a) {
    return He(), l.flags |= 256, Jt(t, l, e, a), l.child;
  }
  var Tc = {
    dehydrated: null,
    treeContext: null,
    retryLane: 0,
    hydrationErrors: null
  };
  function Ac(t) {
    return { baseLanes: t, cachePool: Jo() };
  }
  function Ec(t, l, e) {
    return t = t !== null ? t.childLanes & ~e : 0, l && (t |= hl), t;
  }
  function ur(t, l, e) {
    var a = l.pendingProps, u = !1, n = (l.flags & 128) !== 0, i;
    if ((i = n) || (i = t !== null && t.memoizedState === null ? !1 : (Ct.current & 2) !== 0), i && (u = !0, l.flags &= -129), i = (l.flags & 32) !== 0, l.flags &= -33, t === null) {
      if (ot) {
        if (u ? se(l) : re(), (t = Et) ? (t = dd(
          t,
          Al
        ), t = t !== null && t.data !== "&" ? t : null, t !== null && (l.memoizedState = {
          dehydrated: t,
          treeContext: ae !== null ? { id: Nl, overflow: Cl } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = qo(t), e.return = l, l.child = e, Vt = l, Et = null)) : t = null, t === null) throw ne(l);
        return ff(t) ? l.lanes = 32 : l.lanes = 536870912, null;
      }
      var f = a.children;
      return a = a.fallback, u ? (re(), u = l.mode, f = gn(
        { mode: "hidden", children: f },
        u
      ), a = Ce(
        a,
        u,
        e,
        null
      ), f.return = l, a.return = l, f.sibling = a, l.child = f, a = l.child, a.memoizedState = Ac(e), a.childLanes = Ec(
        t,
        i,
        e
      ), l.memoizedState = Tc, uu(null, a)) : (se(l), Mc(l, f));
    }
    var s = t.memoizedState;
    if (s !== null && (f = s.dehydrated, f !== null)) {
      if (n)
        l.flags & 256 ? (se(l), l.flags &= -257, l = Oc(
          t,
          l,
          e
        )) : l.memoizedState !== null ? (re(), l.child = t.child, l.flags |= 128, l = null) : (re(), f = a.fallback, u = l.mode, a = gn(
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
        ), a = l.child, a.memoizedState = Ac(e), a.childLanes = Ec(
          t,
          i,
          e
        ), l.memoizedState = Tc, l = uu(null, a));
      else if (se(l), ff(f)) {
        if (i = f.nextSibling && f.nextSibling.dataset, i) var b = i.dgst;
        i = b, a = Error(o(419)), a.stack = "", a.digest = i, Ja({ value: a, source: null, stack: null }), l = Oc(
          t,
          l,
          e
        );
      } else if (xt || fa(t, l, e, !1), i = (e & t.childLanes) !== 0, xt || i) {
        if (i = At, i !== null && (a = Zf(i, e), a !== 0 && a !== s.retryLane))
          throw s.retryLane = a, Ne(t, a), il(i, t, a), _c;
        cf(f) || Mn(), l = Oc(
          t,
          l,
          e
        );
      } else
        cf(f) ? (l.flags |= 192, l.child = t.child, l = null) : (t = s.treeContext, Et = Ml(
          f.nextSibling
        ), Vt = l, ot = !0, ue = null, Al = !1, t !== null && Xo(l, t), l = Mc(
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
    ), f.flags |= 2), f.return = l, a.return = l, a.sibling = f, l.child = a, uu(null, a), a = l.child, f = t.child.memoizedState, f === null ? f = Ac(e) : (u = f.cachePool, u !== null ? (s = Bt._currentValue, u = u.parent !== s ? { parent: s, pool: s } : u) : u = Jo(), f = {
      baseLanes: f.baseLanes | e,
      cachePool: u
    }), a.memoizedState = f, a.childLanes = Ec(
      t,
      i,
      e
    ), l.memoizedState = Tc, uu(t.child, a)) : (se(l), e = t.child, t = e.sibling, e = Gl(e, {
      mode: "visible",
      children: a.children
    }), e.return = l, e.sibling = null, t !== null && (i = l.deletions, i === null ? (l.deletions = [t], l.flags |= 16) : i.push(t)), l.child = e, l.memoizedState = null, e);
  }
  function Mc(t, l) {
    return l = gn(
      { mode: "visible", children: l },
      t.mode
    ), l.return = t, t.child = l;
  }
  function gn(t, l) {
    return t = rl(22, t, null, l), t.lanes = 0, t;
  }
  function Oc(t, l, e) {
    return Ge(l, t.child, null, e), t = Mc(
      l,
      l.pendingProps.children
    ), t.flags |= 2, l.memoizedState = null, t;
  }
  function nr(t, l, e) {
    t.lanes |= l;
    var a = t.alternate;
    a !== null && (a.lanes |= l), Li(t.return, l, e);
  }
  function Dc(t, l, e, a, u, n) {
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
  function ir(t, l, e) {
    var a = l.pendingProps, u = a.revealOrder, n = a.tail;
    a = a.children;
    var i = Ct.current, f = (i & 2) !== 0;
    if (f ? (i = i & 1 | 2, l.flags |= 128) : i &= 1, j(Ct, i), Jt(t, l, a, e), a = ot ? Ka : 0, !f && t !== null && (t.flags & 128) !== 0)
      t: for (t = l.child; t !== null; ) {
        if (t.tag === 13)
          t.memoizedState !== null && nr(t, e, l);
        else if (t.tag === 19)
          nr(t, e, l);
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
          t = e.alternate, t !== null && un(t) === null && (u = e), e = e.sibling;
        e = u, e === null ? (u = l.child, l.child = null) : (u = e.sibling, e.sibling = null), Dc(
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
          if (t = u.alternate, t !== null && un(t) === null) {
            l.child = u;
            break;
          }
          t = u.sibling, u.sibling = e, e = u, u = t;
        }
        Dc(
          l,
          !0,
          e,
          null,
          n,
          a
        );
        break;
      case "together":
        Dc(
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
        if (fa(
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
  function Uc(t, l) {
    return (t.lanes & l) !== 0 ? !0 : (t = t.dependencies, !!(t !== null && $u(t)));
  }
  function L0(t, l, e) {
    switch (l.tag) {
      case 3:
        It(l, l.stateNode.containerInfo), ie(l, Bt, t.memoizedState.cache), He();
        break;
      case 27:
      case 5:
        Ra(l);
        break;
      case 4:
        It(l, l.stateNode.containerInfo);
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
          return l.flags |= 128, tc(l), null;
        break;
      case 13:
        var a = l.memoizedState;
        if (a !== null)
          return a.dehydrated !== null ? (se(l), l.flags |= 128, null) : (e & l.child.childLanes) !== 0 ? ur(t, l, e) : (se(l), t = Kl(
            t,
            l,
            e
          ), t !== null ? t.sibling : null);
        se(l);
        break;
      case 19:
        var u = (t.flags & 128) !== 0;
        if (a = (e & l.childLanes) !== 0, a || (fa(
          t,
          l,
          e,
          !1
        ), a = (e & l.childLanes) !== 0), u) {
          if (a)
            return ir(
              t,
              l,
              e
            );
          l.flags |= 128;
        }
        if (u = l.memoizedState, u !== null && (u.rendering = null, u.tail = null, u.lastEffect = null), j(Ct, Ct.current), a) break;
        return null;
      case 22:
        return l.lanes = 0, Is(
          t,
          l,
          e,
          l.pendingProps
        );
      case 24:
        ie(l, Bt, t.memoizedState.cache);
    }
    return Kl(t, l, e);
  }
  function cr(t, l, e) {
    if (t !== null)
      if (t.memoizedProps !== l.pendingProps)
        xt = !0;
      else {
        if (!Uc(t, e) && (l.flags & 128) === 0)
          return xt = !1, L0(
            t,
            l,
            e
          );
        xt = (t.flags & 131072) !== 0;
      }
    else
      xt = !1, ot && (l.flags & 1048576) !== 0 && Go(l, Ka, l.index);
    switch (l.lanes = 0, l.tag) {
      case 16:
        t: {
          var a = l.pendingProps;
          if (t = qe(l.elementType), l.type = t, typeof t == "function")
            Bi(t) ? (a = Qe(t, a), l.tag = 1, l = er(
              null,
              l,
              t,
              a,
              e
            )) : (l.tag = 0, l = zc(
              null,
              l,
              t,
              a,
              e
            ));
          else {
            if (t != null) {
              var u = t.$$typeof;
              if (u === lt) {
                l.tag = 11, l = Ws(
                  null,
                  l,
                  t,
                  a,
                  e
                );
                break t;
              } else if (u === W) {
                l.tag = 14, l = $s(
                  null,
                  l,
                  t,
                  a,
                  e
                );
                break t;
              }
            }
            throw l = H(t) || t, Error(o(306, l, ""));
          }
        }
        return l;
      case 0:
        return zc(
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
        ), er(
          t,
          l,
          a,
          u,
          e
        );
      case 3:
        t: {
          if (It(
            l,
            l.stateNode.containerInfo
          ), t === null) throw Error(o(387));
          a = l.pendingProps;
          var n = l.memoizedState;
          u = n.element, Wi(t, l), Pa(l, a, null, e);
          var i = l.memoizedState;
          if (a = i.cache, ie(l, Bt, a), a !== n.cache && Zi(
            l,
            [Bt],
            e,
            !0
          ), Ia(), a = i.element, n.isDehydrated)
            if (n = {
              element: a,
              isDehydrated: !1,
              cache: i.cache
            }, l.updateQueue.baseState = n, l.memoizedState = n, l.flags & 256) {
              l = ar(
                t,
                l,
                a,
                e
              );
              break t;
            } else if (a !== u) {
              u = _l(
                Error(o(424)),
                l
              ), Ja(u), l = ar(
                t,
                l,
                a,
                e
              );
              break t;
            } else
              for (t = l.stateNode.containerInfo, t.nodeType === 9 ? t = t.body : t = t.nodeName === "HTML" ? t.ownerDocument.body : t, Et = Ml(t.firstChild), Vt = l, ot = !0, ue = null, Al = !0, e = Io(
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
            Jt(t, l, a, e);
          }
          l = l.child;
        }
        return l;
      case 26:
        return vn(t, l), t === null ? (e = bd(
          l.type,
          null,
          l.pendingProps,
          null
        )) ? l.memoizedState = e : ot || (e = l.type, t = l.pendingProps, a = Hn(
          ut.current
        ).createElement(e), a[Zt] = l, a[tl] = t, wt(a, e, t), Qt(a), l.stateNode = a) : l.memoizedState = bd(
          l.type,
          t.memoizedProps,
          l.pendingProps,
          t.memoizedState
        ), null;
      case 27:
        return Ra(l), t === null && ot && (a = l.stateNode = hd(
          l.type,
          l.pendingProps,
          ut.current
        ), Vt = l, Al = !0, u = Et, Se(l.type) ? (of = u, Et = Ml(a.firstChild)) : Et = u), Jt(
          t,
          l,
          l.pendingProps.children,
          e
        ), vn(t, l), t === null && (l.flags |= 4194304), l.child;
      case 5:
        return t === null && ot && ((u = a = Et) && (a = bm(
          a,
          l.type,
          l.pendingProps,
          Al
        ), a !== null ? (l.stateNode = a, Vt = l, Et = Ml(a.firstChild), Al = !1, u = !0) : u = !1), u || ne(l)), Ra(l), u = l.type, n = l.pendingProps, i = t !== null ? t.memoizedProps : null, a = n.children, af(u, n) ? a = null : i !== null && af(u, i) && (l.flags |= 32), l.memoizedState !== null && (u = ec(
          t,
          l,
          H0,
          null,
          null,
          e
        ), Su._currentValue = u), vn(t, l), Jt(t, l, a, e), l.child;
      case 6:
        return t === null && ot && ((t = e = Et) && (e = Sm(
          e,
          l.pendingProps,
          Al
        ), e !== null ? (l.stateNode = e, Vt = l, Et = null, t = !0) : t = !1), t || ne(l)), null;
      case 13:
        return ur(t, l, e);
      case 4:
        return It(
          l,
          l.stateNode.containerInfo
        ), a = l.pendingProps, t === null ? l.child = Ge(
          l,
          null,
          a,
          e
        ) : Jt(t, l, a, e), l.child;
      case 11:
        return Ws(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 7:
        return Jt(
          t,
          l,
          l.pendingProps,
          e
        ), l.child;
      case 8:
        return Jt(
          t,
          l,
          l.pendingProps.children,
          e
        ), l.child;
      case 12:
        return Jt(
          t,
          l,
          l.pendingProps.children,
          e
        ), l.child;
      case 10:
        return a = l.pendingProps, ie(l, l.type, a.value), Jt(t, l, a.children, e), l.child;
      case 9:
        return u = l.type._context, a = l.pendingProps.children, je(l), u = Kt(u), a = a(u), l.flags |= 1, Jt(t, l, a, e), l.child;
      case 14:
        return $s(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 15:
        return Fs(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 19:
        return ir(t, l, e);
      case 31:
        return Q0(t, l, e);
      case 22:
        return Is(
          t,
          l,
          e,
          l.pendingProps
        );
      case 24:
        return je(l), a = Kt(Bt), t === null ? (u = Ji(), u === null && (u = At, n = Vi(), u.pooledCache = n, n.refCount++, n !== null && (u.pooledCacheLanes |= e), u = n), l.memoizedState = { parent: a, cache: u }, ki(l), ie(l, Bt, u)) : ((t.lanes & e) !== 0 && (Wi(t, l), Pa(l, null, null, e), Ia()), u = t.memoizedState, n = l.memoizedState, u.parent !== a ? (u = { parent: a, cache: a }, l.memoizedState = u, l.lanes === 0 && (l.memoizedState = l.updateQueue.baseState = u), ie(l, Bt, a)) : (a = n.cache, ie(l, Bt, a), a !== u.cache && Zi(
          l,
          [Bt],
          e,
          !0
        ))), Jt(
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
  function Rc(t, l, e, a, u) {
    if ((l = (t.mode & 32) !== 0) && (l = !1), l) {
      if (t.flags |= 16777216, (u & 335544128) === u)
        if (t.stateNode.complete) t.flags |= 8192;
        else if (Br()) t.flags |= 8192;
        else
          throw Ye = tn, wi;
    } else t.flags &= -16777217;
  }
  function fr(t, l) {
    if (l.type !== "stylesheet" || (l.state.loading & 4) !== 0)
      t.flags &= -16777217;
    else if (t.flags |= 16777216, !Td(l))
      if (Br()) t.flags |= 8192;
      else
        throw Ye = tn, wi;
  }
  function bn(t, l) {
    l !== null && (t.flags |= 4), t.flags & 16384 && (l = t.tag !== 22 ? Xf() : 536870912, t.lanes |= l, pa |= l);
  }
  function nu(t, l) {
    if (!ot)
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
  function Z0(t, l, e) {
    var a = l.pendingProps;
    switch (Yi(l), l.tag) {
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
        return e = l.stateNode, a = null, t !== null && (a = t.memoizedState.cache), l.memoizedState.cache !== a && (l.flags |= 2048), Ll(Bt), Nt(), e.pendingContext && (e.context = e.pendingContext, e.pendingContext = null), (t === null || t.child === null) && (ca(l) ? Jl(l) : t === null || t.memoizedState.isDehydrated && (l.flags & 256) === 0 || (l.flags |= 1024, Xi())), Mt(l), null;
      case 26:
        var u = l.type, n = l.memoizedState;
        return t === null ? (Jl(l), n !== null ? (Mt(l), fr(l, n)) : (Mt(l), Rc(
          l,
          u,
          null,
          a,
          e
        ))) : n ? n !== t.memoizedState ? (Jl(l), Mt(l), fr(l, n)) : (Mt(l), l.flags &= -16777217) : (t = t.memoizedProps, t !== a && Jl(l), Mt(l), Rc(
          l,
          u,
          t,
          a,
          e
        )), null;
      case 27:
        if (Du(l), e = ut.current, u = l.type, t !== null && l.stateNode != null)
          t.memoizedProps !== a && Jl(l);
        else {
          if (!a) {
            if (l.stateNode === null)
              throw Error(o(166));
            return Mt(l), null;
          }
          t = Y.current, ca(l) ? Qo(l) : (t = hd(u, a, e), l.stateNode = t, Jl(l));
        }
        return Mt(l), null;
      case 5:
        if (Du(l), u = l.type, t !== null && l.stateNode != null)
          t.memoizedProps !== a && Jl(l);
        else {
          if (!a) {
            if (l.stateNode === null)
              throw Error(o(166));
            return Mt(l), null;
          }
          if (n = Y.current, ca(l))
            Qo(l);
          else {
            var i = Hn(
              ut.current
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
            t: switch (wt(n, u, a), u) {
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
        return Mt(l), Rc(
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
          if (t = ut.current, ca(l)) {
            if (t = l.stateNode, e = l.memoizedProps, a = null, u = Vt, u !== null)
              switch (u.tag) {
                case 27:
                case 5:
                  a = u.memoizedProps;
              }
            t[Zt] = l, t = !!(t.nodeValue === e || a !== null && a.suppressHydrationWarning === !0 || ud(t.nodeValue, e)), t || ne(l, !0);
          } else
            t = Hn(t).createTextNode(
              a
            ), t[Zt] = l, l.stateNode = t;
        }
        return Mt(l), null;
      case 31:
        if (e = l.memoizedState, t === null || t.memoizedState !== null) {
          if (a = ca(l), e !== null) {
            if (t === null) {
              if (!a) throw Error(o(318));
              if (t = l.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(o(557));
              t[Zt] = l;
            } else
              He(), (l.flags & 128) === 0 && (l.memoizedState = null), l.flags |= 4;
            Mt(l), t = !1;
          } else
            e = Xi(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = e), t = !0;
          if (!t)
            return l.flags & 256 ? (yl(l), l) : (yl(l), null);
          if ((l.flags & 128) !== 0)
            throw Error(o(558));
        }
        return Mt(l), null;
      case 13:
        if (a = l.memoizedState, t === null || t.memoizedState !== null && t.memoizedState.dehydrated !== null) {
          if (u = ca(l), a !== null && a.dehydrated !== null) {
            if (t === null) {
              if (!u) throw Error(o(318));
              if (u = l.memoizedState, u = u !== null ? u.dehydrated : null, !u) throw Error(o(317));
              u[Zt] = l;
            } else
              He(), (l.flags & 128) === 0 && (l.memoizedState = null), l.flags |= 4;
            Mt(l), u = !1;
          } else
            u = Xi(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = u), u = !0;
          if (!u)
            return l.flags & 256 ? (yl(l), l) : (yl(l), null);
        }
        return yl(l), (l.flags & 128) !== 0 ? (l.lanes = e, l) : (e = a !== null, t = t !== null && t.memoizedState !== null, e && (a = l.child, u = null, a.alternate !== null && a.alternate.memoizedState !== null && a.alternate.memoizedState.cachePool !== null && (u = a.alternate.memoizedState.cachePool.pool), n = null, a.memoizedState !== null && a.memoizedState.cachePool !== null && (n = a.memoizedState.cachePool.pool), n !== u && (a.flags |= 2048)), e !== t && e && (l.child.flags |= 8192), bn(l, l.updateQueue), Mt(l), null);
      case 4:
        return Nt(), t === null && Ic(l.stateNode.containerInfo), Mt(l), null;
      case 10:
        return Ll(l.type), Mt(l), null;
      case 19:
        if (O(Ct), a = l.memoizedState, a === null) return Mt(l), null;
        if (u = (l.flags & 128) !== 0, n = a.rendering, n === null)
          if (u) nu(a, !1);
          else {
            if (Rt !== 0 || t !== null && (t.flags & 128) !== 0)
              for (t = l.child; t !== null; ) {
                if (n = un(t), n !== null) {
                  for (l.flags |= 128, nu(a, !1), t = n.updateQueue, l.updateQueue = t, bn(l, t), l.subtreeFlags = 0, t = e, e = l.child; e !== null; )
                    xo(e, t), e = e.sibling;
                  return j(
                    Ct,
                    Ct.current & 1 | 2
                  ), ot && Xl(l, a.treeForkCount), l.child;
                }
                t = t.sibling;
              }
            a.tail !== null && cl() > Tn && (l.flags |= 128, u = !0, nu(a, !1), l.lanes = 4194304);
          }
        else {
          if (!u)
            if (t = un(n), t !== null) {
              if (l.flags |= 128, u = !0, t = t.updateQueue, l.updateQueue = t, bn(l, t), nu(a, !0), a.tail === null && a.tailMode === "hidden" && !n.alternate && !ot)
                return Mt(l), null;
            } else
              2 * cl() - a.renderingStartTime > Tn && e !== 536870912 && (l.flags |= 128, u = !0, nu(a, !1), l.lanes = 4194304);
          a.isBackwards ? (n.sibling = l.child, l.child = n) : (t = a.last, t !== null ? t.sibling = n : l.child = n, a.last = n);
        }
        return a.tail !== null ? (t = a.tail, a.rendering = t, a.tail = t.sibling, a.renderingStartTime = cl(), t.sibling = null, e = Ct.current, j(
          Ct,
          u ? e & 1 | 2 : e & 1
        ), ot && Xl(l, a.treeForkCount), t) : (Mt(l), null);
      case 22:
      case 23:
        return yl(l), Pi(), a = l.memoizedState !== null, t !== null ? t.memoizedState !== null !== a && (l.flags |= 8192) : a && (l.flags |= 8192), a ? (e & 536870912) !== 0 && (l.flags & 128) === 0 && (Mt(l), l.subtreeFlags & 6 && (l.flags |= 8192)) : Mt(l), e = l.updateQueue, e !== null && bn(l, e.retryQueue), e = null, t !== null && t.memoizedState !== null && t.memoizedState.cachePool !== null && (e = t.memoizedState.cachePool.pool), a = null, l.memoizedState !== null && l.memoizedState.cachePool !== null && (a = l.memoizedState.cachePool.pool), a !== e && (l.flags |= 2048), t !== null && O(xe), null;
      case 24:
        return e = null, t !== null && (e = t.memoizedState.cache), l.memoizedState.cache !== e && (l.flags |= 2048), Ll(Bt), Mt(l), null;
      case 25:
        return null;
      case 30:
        return null;
    }
    throw Error(o(156, l.tag));
  }
  function V0(t, l) {
    switch (Yi(l), l.tag) {
      case 1:
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 3:
        return Ll(Bt), Nt(), t = l.flags, (t & 65536) !== 0 && (t & 128) === 0 ? (l.flags = t & -65537 | 128, l) : null;
      case 26:
      case 27:
      case 5:
        return Du(l), null;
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
        return O(Ct), null;
      case 4:
        return Nt(), null;
      case 10:
        return Ll(l.type), null;
      case 22:
      case 23:
        return yl(l), Pi(), t !== null && O(xe), t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 24:
        return Ll(Bt), null;
      case 25:
        return null;
      default:
        return null;
    }
  }
  function or(t, l) {
    switch (Yi(l), l.tag) {
      case 3:
        Ll(Bt), Nt();
        break;
      case 26:
      case 27:
      case 5:
        Du(l);
        break;
      case 4:
        Nt();
        break;
      case 31:
        l.memoizedState !== null && yl(l);
        break;
      case 13:
        yl(l);
        break;
      case 19:
        O(Ct);
        break;
      case 10:
        Ll(l.type);
        break;
      case 22:
      case 23:
        yl(l), Pi(), t !== null && O(xe);
        break;
      case 24:
        Ll(Bt);
    }
  }
  function iu(t, l) {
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
      vt(l, l.return, f);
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
                vt(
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
      vt(l, l.return, A);
    }
  }
  function sr(t) {
    var l = t.updateQueue;
    if (l !== null) {
      var e = t.stateNode;
      try {
        ts(l, e);
      } catch (a) {
        vt(t, t.return, a);
      }
    }
  }
  function rr(t, l, e) {
    e.props = Qe(
      t.type,
      t.memoizedProps
    ), e.state = t.memoizedState;
    try {
      e.componentWillUnmount();
    } catch (a) {
      vt(t, l, a);
    }
  }
  function cu(t, l) {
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
      vt(t, l, u);
    }
  }
  function Hl(t, l) {
    var e = t.ref, a = t.refCleanup;
    if (e !== null)
      if (typeof a == "function")
        try {
          a();
        } catch (u) {
          vt(t, l, u);
        } finally {
          t.refCleanup = null, t = t.alternate, t != null && (t.refCleanup = null);
        }
      else if (typeof e == "function")
        try {
          e(null);
        } catch (u) {
          vt(t, l, u);
        }
      else e.current = null;
  }
  function dr(t) {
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
      vt(t, t.return, u);
    }
  }
  function Nc(t, l, e) {
    try {
      var a = t.stateNode;
      dm(a, t.type, e, l), a[tl] = l;
    } catch (u) {
      vt(t, t.return, u);
    }
  }
  function yr(t) {
    return t.tag === 5 || t.tag === 3 || t.tag === 26 || t.tag === 27 && Se(t.type) || t.tag === 4;
  }
  function Cc(t) {
    t: for (; ; ) {
      for (; t.sibling === null; ) {
        if (t.return === null || yr(t.return)) return null;
        t = t.return;
      }
      for (t.sibling.return = t.return, t = t.sibling; t.tag !== 5 && t.tag !== 6 && t.tag !== 18; ) {
        if (t.tag === 27 && Se(t.type) || t.flags & 2 || t.child === null || t.tag === 4) continue t;
        t.child.return = t, t = t.child;
      }
      if (!(t.flags & 2)) return t.stateNode;
    }
  }
  function Hc(t, l, e) {
    var a = t.tag;
    if (a === 5 || a === 6)
      t = t.stateNode, l ? (e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e).insertBefore(t, l) : (l = e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e, l.appendChild(t), e = e._reactRootContainer, e != null || l.onclick !== null || (l.onclick = ql));
    else if (a !== 4 && (a === 27 && Se(t.type) && (e = t.stateNode, l = null), t = t.child, t !== null))
      for (Hc(t, l, e), t = t.sibling; t !== null; )
        Hc(t, l, e), t = t.sibling;
  }
  function Sn(t, l, e) {
    var a = t.tag;
    if (a === 5 || a === 6)
      t = t.stateNode, l ? e.insertBefore(t, l) : e.appendChild(t);
    else if (a !== 4 && (a === 27 && Se(t.type) && (e = t.stateNode), t = t.child, t !== null))
      for (Sn(t, l, e), t = t.sibling; t !== null; )
        Sn(t, l, e), t = t.sibling;
  }
  function mr(t) {
    var l = t.stateNode, e = t.memoizedProps;
    try {
      for (var a = t.type, u = l.attributes; u.length; )
        l.removeAttributeNode(u[0]);
      wt(l, a, e), l[Zt] = t, l[tl] = e;
    } catch (n) {
      vt(t, t.return, n);
    }
  }
  var wl = !1, qt = !1, Bc = !1, hr = typeof WeakSet == "function" ? WeakSet : Set, Lt = null;
  function K0(t, l) {
    if (t = t.containerInfo, lf = Xn, t = Oo(t), Oi(t)) {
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
            var i = 0, f = -1, s = -1, b = 0, A = 0, M = t, S = null;
            l: for (; ; ) {
              for (var _; M !== e || u !== 0 && M.nodeType !== 3 || (f = i + u), M !== n || a !== 0 && M.nodeType !== 3 || (s = i + a), M.nodeType === 3 && (i += M.nodeValue.length), (_ = M.firstChild) !== null; )
                S = M, M = _;
              for (; ; ) {
                if (M === t) break l;
                if (S === e && ++b === u && (f = i), S === n && ++A === a && (s = i), (_ = M.nextSibling) !== null) break;
                M = S, S = M.parentNode;
              }
              M = _;
            }
            e = f === -1 || s === -1 ? null : { start: f, end: s };
          } else e = null;
        }
      e = e || { start: 0, end: 0 };
    } else e = null;
    for (ef = { focusedElem: t, selectionRange: e }, Xn = !1, Lt = l; Lt !== null; )
      if (l = Lt, t = l.child, (l.subtreeFlags & 1028) !== 0 && t !== null)
        t.return = l, Lt = t;
      else
        for (; Lt !== null; ) {
          switch (l = Lt, n = l.alternate, t = l.flags, l.tag) {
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
                  var x = Qe(
                    e.type,
                    u
                  );
                  t = a.getSnapshotBeforeUpdate(
                    x,
                    n
                  ), a.__reactInternalSnapshotBeforeUpdate = t;
                } catch (Z) {
                  vt(
                    e,
                    e.return,
                    Z
                  );
                }
              }
              break;
            case 3:
              if ((t & 1024) !== 0) {
                if (t = l.stateNode.containerInfo, e = t.nodeType, e === 9)
                  nf(t);
                else if (e === 1)
                  switch (t.nodeName) {
                    case "HEAD":
                    case "HTML":
                    case "BODY":
                      nf(t);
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
            t.return = l.return, Lt = t;
            break;
          }
          Lt = l.return;
        }
  }
  function vr(t, l, e) {
    var a = e.flags;
    switch (e.tag) {
      case 0:
      case 11:
      case 15:
        Wl(t, e), a & 4 && iu(5, e);
        break;
      case 1:
        if (Wl(t, e), a & 4)
          if (t = e.stateNode, l === null)
            try {
              t.componentDidMount();
            } catch (i) {
              vt(e, e.return, i);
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
              vt(
                e,
                e.return,
                i
              );
            }
          }
        a & 64 && sr(e), a & 512 && cu(e, e.return);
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
            ts(t, l);
          } catch (i) {
            vt(e, e.return, i);
          }
        }
        break;
      case 27:
        l === null && a & 4 && mr(e);
      case 26:
      case 5:
        Wl(t, e), l === null && a & 4 && dr(e), a & 512 && cu(e, e.return);
        break;
      case 12:
        Wl(t, e);
        break;
      case 31:
        Wl(t, e), a & 4 && Sr(t, e);
        break;
      case 13:
        Wl(t, e), a & 4 && pr(t, e), a & 64 && (t = e.memoizedState, t !== null && (t = t.dehydrated, t !== null && (e = tm.bind(
          null,
          e
        ), pm(t, e))));
        break;
      case 22:
        if (a = e.memoizedState !== null || wl, !a) {
          l = l !== null && l.memoizedState !== null || qt, u = wl;
          var n = qt;
          wl = a, (qt = l) && !n ? $l(
            t,
            e,
            (e.subtreeFlags & 8772) !== 0
          ) : Wl(t, e), wl = u, qt = n;
        }
        break;
      case 30:
        break;
      default:
        Wl(t, e);
    }
  }
  function gr(t) {
    var l = t.alternate;
    l !== null && (t.alternate = null, gr(l)), t.child = null, t.deletions = null, t.sibling = null, t.tag === 5 && (l = t.stateNode, l !== null && si(l)), t.stateNode = null, t.return = null, t.dependencies = null, t.memoizedProps = null, t.memoizedState = null, t.pendingProps = null, t.stateNode = null, t.updateQueue = null;
  }
  var Ot = null, el = !1;
  function kl(t, l, e) {
    for (e = e.child; e !== null; )
      br(t, l, e), e = e.sibling;
  }
  function br(t, l, e) {
    if (fl && typeof fl.onCommitFiberUnmount == "function")
      try {
        fl.onCommitFiberUnmount(Na, e);
      } catch {
      }
    switch (e.tag) {
      case 26:
        qt || Hl(e, l), kl(
          t,
          l,
          e
        ), e.memoizedState ? e.memoizedState.count-- : e.stateNode && (e = e.stateNode, e.parentNode.removeChild(e));
        break;
      case 27:
        qt || Hl(e, l);
        var a = Ot, u = el;
        Se(e.type) && (Ot = e.stateNode, el = !1), kl(
          t,
          l,
          e
        ), vu(e.stateNode), Ot = a, el = u;
        break;
      case 5:
        qt || Hl(e, l);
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
              vt(
                e,
                l,
                n
              );
            }
          else
            try {
              Ot.removeChild(e.stateNode);
            } catch (n) {
              vt(
                e,
                l,
                n
              );
            }
        break;
      case 18:
        Ot !== null && (el ? (t = Ot, sd(
          t.nodeType === 9 ? t.body : t.nodeName === "HTML" ? t.ownerDocument.body : t,
          e.stateNode
        ), Da(t)) : sd(Ot, e.stateNode));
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
        de(2, e, l), qt || de(4, e, l), kl(
          t,
          l,
          e
        );
        break;
      case 1:
        qt || (Hl(e, l), a = e.stateNode, typeof a.componentWillUnmount == "function" && rr(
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
        qt = (a = qt) || e.memoizedState !== null, kl(
          t,
          l,
          e
        ), qt = a;
        break;
      default:
        kl(
          t,
          l,
          e
        );
    }
  }
  function Sr(t, l) {
    if (l.memoizedState === null && (t = l.alternate, t !== null && (t = t.memoizedState, t !== null))) {
      t = t.dehydrated;
      try {
        Da(t);
      } catch (e) {
        vt(l, l.return, e);
      }
    }
  }
  function pr(t, l) {
    if (l.memoizedState === null && (t = l.alternate, t !== null && (t = t.memoizedState, t !== null && (t = t.dehydrated, t !== null))))
      try {
        Da(t);
      } catch (e) {
        vt(l, l.return, e);
      }
  }
  function J0(t) {
    switch (t.tag) {
      case 31:
      case 13:
      case 19:
        var l = t.stateNode;
        return l === null && (l = t.stateNode = new hr()), l;
      case 22:
        return t = t.stateNode, l = t._retryCache, l === null && (l = t._retryCache = new hr()), l;
      default:
        throw Error(o(435, t.tag));
    }
  }
  function pn(t, l) {
    var e = J0(t);
    l.forEach(function(a) {
      if (!e.has(a)) {
        e.add(a);
        var u = lm.bind(null, t, a);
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
        br(n, i, u), Ot = null, el = !1, n = u.alternate, n !== null && (n.return = null), u.return = null;
      }
    if (l.subtreeFlags & 13886)
      for (l = l.child; l !== null; )
        _r(l, t), l = l.sibling;
  }
  var Ul = null;
  function _r(t, l) {
    var e = t.alternate, a = t.flags;
    switch (t.tag) {
      case 0:
      case 11:
      case 14:
      case 15:
        al(l, t), ul(t), a & 4 && (de(3, t, t.return), iu(3, t), de(5, t, t.return));
        break;
      case 1:
        al(l, t), ul(t), a & 512 && (qt || e === null || Hl(e, e.return)), a & 64 && wl && (t = t.updateQueue, t !== null && (a = t.callbacks, a !== null && (e = t.shared.hiddenCallbacks, t.shared.hiddenCallbacks = e === null ? a : e.concat(a))));
        break;
      case 26:
        var u = Ul;
        if (al(l, t), ul(t), a & 512 && (qt || e === null || Hl(e, e.return)), a & 4) {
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
                      )), wt(n, a, e), n[Zt] = t, Qt(n), a = n;
                      break t;
                    case "link":
                      var i = _d(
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
                      n = u.createElement(a), wt(n, a, e), u.head.appendChild(n);
                      break;
                    case "meta":
                      if (i = _d(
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
                      n = u.createElement(a), wt(n, a, e), u.head.appendChild(n);
                      break;
                    default:
                      throw Error(o(468, a));
                  }
                  n[Zt] = t, Qt(n), a = n;
                }
                t.stateNode = a;
              } else
                zd(
                  u,
                  t.type,
                  t.stateNode
                );
            else
              t.stateNode = pd(
                u,
                a,
                t.memoizedProps
              );
          else
            n !== a ? (n === null ? e.stateNode !== null && (e = e.stateNode, e.parentNode.removeChild(e)) : n.count--, a === null ? zd(
              u,
              t.type,
              t.stateNode
            ) : pd(
              u,
              a,
              t.memoizedProps
            )) : a === null && t.stateNode !== null && Nc(
              t,
              t.memoizedProps,
              e.memoizedProps
            );
        }
        break;
      case 27:
        al(l, t), ul(t), a & 512 && (qt || e === null || Hl(e, e.return)), e !== null && a & 4 && Nc(
          t,
          t.memoizedProps,
          e.memoizedProps
        );
        break;
      case 5:
        if (al(l, t), ul(t), a & 512 && (qt || e === null || Hl(e, e.return)), t.flags & 32) {
          u = t.stateNode;
          try {
            Fe(u, "");
          } catch (x) {
            vt(t, t.return, x);
          }
        }
        a & 4 && t.stateNode != null && (u = t.memoizedProps, Nc(
          t,
          u,
          e !== null ? e.memoizedProps : u
        )), a & 1024 && (Bc = !0);
        break;
      case 6:
        if (al(l, t), ul(t), a & 4) {
          if (t.stateNode === null)
            throw Error(o(162));
          a = t.memoizedProps, e = t.stateNode;
          try {
            e.nodeValue = a;
          } catch (x) {
            vt(t, t.return, x);
          }
        }
        break;
      case 3:
        if (xn = null, u = Ul, Ul = Bn(l.containerInfo), al(l, t), Ul = u, ul(t), a & 4 && e !== null && e.memoizedState.isDehydrated)
          try {
            Da(l.containerInfo);
          } catch (x) {
            vt(t, t.return, x);
          }
        Bc && (Bc = !1, zr(t));
        break;
      case 4:
        a = Ul, Ul = Bn(
          t.stateNode.containerInfo
        ), al(l, t), ul(t), Ul = a;
        break;
      case 12:
        al(l, t), ul(t);
        break;
      case 31:
        al(l, t), ul(t), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, pn(t, a)));
        break;
      case 13:
        al(l, t), ul(t), t.child.flags & 8192 && t.memoizedState !== null != (e !== null && e.memoizedState !== null) && (zn = cl()), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, pn(t, a)));
        break;
      case 22:
        u = t.memoizedState !== null;
        var s = e !== null && e.memoizedState !== null, b = wl, A = qt;
        if (wl = b || u, qt = A || s, al(l, t), qt = A, wl = b, ul(t), a & 8192)
          t: for (l = t.stateNode, l._visibility = u ? l._visibility & -2 : l._visibility | 1, u && (e === null || s || wl || qt || Le(t)), e = null, l = t; ; ) {
            if (l.tag === 5 || l.tag === 26) {
              if (e === null) {
                s = e = l;
                try {
                  if (n = s.stateNode, u)
                    i = n.style, typeof i.setProperty == "function" ? i.setProperty("display", "none", "important") : i.display = "none";
                  else {
                    f = s.stateNode;
                    var M = s.memoizedProps.style, S = M != null && M.hasOwnProperty("display") ? M.display : null;
                    f.style.display = S == null || typeof S == "boolean" ? "" : ("" + S).trim();
                  }
                } catch (x) {
                  vt(s, s.return, x);
                }
              }
            } else if (l.tag === 6) {
              if (e === null) {
                s = l;
                try {
                  s.stateNode.nodeValue = u ? "" : s.memoizedProps;
                } catch (x) {
                  vt(s, s.return, x);
                }
              }
            } else if (l.tag === 18) {
              if (e === null) {
                s = l;
                try {
                  var _ = s.stateNode;
                  u ? rd(_, !0) : rd(s.stateNode, !1);
                } catch (x) {
                  vt(s, s.return, x);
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
        a & 4 && (a = t.updateQueue, a !== null && (e = a.retryQueue, e !== null && (a.retryQueue = null, pn(t, e))));
        break;
      case 19:
        al(l, t), ul(t), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, pn(t, a)));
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
          if (yr(a)) {
            e = a;
            break;
          }
          a = a.return;
        }
        if (e == null) throw Error(o(160));
        switch (e.tag) {
          case 27:
            var u = e.stateNode, n = Cc(t);
            Sn(t, n, u);
            break;
          case 5:
            var i = e.stateNode;
            e.flags & 32 && (Fe(i, ""), e.flags &= -33);
            var f = Cc(t);
            Sn(t, f, i);
            break;
          case 3:
          case 4:
            var s = e.stateNode.containerInfo, b = Cc(t);
            Hc(
              t,
              b,
              s
            );
            break;
          default:
            throw Error(o(161));
        }
      } catch (A) {
        vt(t, t.return, A);
      }
      t.flags &= -3;
    }
    l & 4096 && (t.flags &= -4097);
  }
  function zr(t) {
    if (t.subtreeFlags & 1024)
      for (t = t.child; t !== null; ) {
        var l = t;
        zr(l), l.tag === 5 && l.flags & 1024 && l.stateNode.reset(), t = t.sibling;
      }
  }
  function Wl(t, l) {
    if (l.subtreeFlags & 8772)
      for (l = l.child; l !== null; )
        vr(t, l.alternate, l), l = l.sibling;
  }
  function Le(t) {
    for (t = t.child; t !== null; ) {
      var l = t;
      switch (l.tag) {
        case 0:
        case 11:
        case 14:
        case 15:
          de(4, l, l.return), Le(l);
          break;
        case 1:
          Hl(l, l.return);
          var e = l.stateNode;
          typeof e.componentWillUnmount == "function" && rr(
            l,
            l.return,
            e
          ), Le(l);
          break;
        case 27:
          vu(l.stateNode);
        case 26:
        case 5:
          Hl(l, l.return), Le(l);
          break;
        case 22:
          l.memoizedState === null && Le(l);
          break;
        case 30:
          Le(l);
          break;
        default:
          Le(l);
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
          ), iu(4, n);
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
              vt(a, a.return, b);
            }
          if (a = n, u = a.updateQueue, u !== null) {
            var f = a.stateNode;
            try {
              var s = u.shared.hiddenCallbacks;
              if (s !== null)
                for (u.shared.hiddenCallbacks = null, u = 0; u < s.length; u++)
                  Po(s[u], f);
            } catch (b) {
              vt(a, a.return, b);
            }
          }
          e && i & 64 && sr(n), cu(n, n.return);
          break;
        case 27:
          mr(n);
        case 26:
        case 5:
          $l(
            u,
            n,
            e
          ), e && a === null && i & 4 && dr(n), cu(n, n.return);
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
          ), e && i & 4 && Sr(u, n);
          break;
        case 13:
          $l(
            u,
            n,
            e
          ), e && i & 4 && pr(u, n);
          break;
        case 22:
          n.memoizedState === null && $l(
            u,
            n,
            e
          ), cu(n, n.return);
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
  function jc(t, l) {
    var e = null;
    t !== null && t.memoizedState !== null && t.memoizedState.cachePool !== null && (e = t.memoizedState.cachePool.pool), t = null, l.memoizedState !== null && l.memoizedState.cachePool !== null && (t = l.memoizedState.cachePool.pool), t !== e && (t != null && t.refCount++, e != null && wa(e));
  }
  function xc(t, l) {
    t = null, l.alternate !== null && (t = l.alternate.memoizedState.cache), l = l.memoizedState.cache, l !== t && (l.refCount++, t != null && wa(t));
  }
  function Rl(t, l, e, a) {
    if (l.subtreeFlags & 10256)
      for (l = l.child; l !== null; )
        Tr(
          t,
          l,
          e,
          a
        ), l = l.sibling;
  }
  function Tr(t, l, e, a) {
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
        ), u & 2048 && iu(9, l);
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
        ), u & 2048 && (t = null, l.alternate !== null && (t = l.alternate.memoizedState.cache), l = l.memoizedState.cache, l !== t && (l.refCount++, t != null && wa(t)));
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
            vt(l, l.return, s);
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
        ) : fu(t, l) : n._visibility & 2 ? Rl(
          t,
          l,
          e,
          a
        ) : (n._visibility |= 2, ga(
          t,
          l,
          e,
          a,
          (l.subtreeFlags & 10256) !== 0 || !1
        )), u & 2048 && jc(i, l);
        break;
      case 24:
        Rl(
          t,
          l,
          e,
          a
        ), u & 2048 && xc(l.alternate, l);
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
  function ga(t, l, e, a, u) {
    for (u = u && ((l.subtreeFlags & 10256) !== 0 || !1), l = l.child; l !== null; ) {
      var n = t, i = l, f = e, s = a, b = i.flags;
      switch (i.tag) {
        case 0:
        case 11:
        case 15:
          ga(
            n,
            i,
            f,
            s,
            u
          ), iu(8, i);
          break;
        case 23:
          break;
        case 22:
          var A = i.stateNode;
          i.memoizedState !== null ? A._visibility & 2 ? ga(
            n,
            i,
            f,
            s,
            u
          ) : fu(
            n,
            i
          ) : (A._visibility |= 2, ga(
            n,
            i,
            f,
            s,
            u
          )), u && b & 2048 && jc(
            i.alternate,
            i
          );
          break;
        case 24:
          ga(
            n,
            i,
            f,
            s,
            u
          ), u && b & 2048 && xc(i.alternate, i);
          break;
        default:
          ga(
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
  function fu(t, l) {
    if (l.subtreeFlags & 10256)
      for (l = l.child; l !== null; ) {
        var e = t, a = l, u = a.flags;
        switch (a.tag) {
          case 22:
            fu(e, a), u & 2048 && jc(
              a.alternate,
              a
            );
            break;
          case 24:
            fu(e, a), u & 2048 && xc(a.alternate, a);
            break;
          default:
            fu(e, a);
        }
        l = l.sibling;
      }
  }
  var ou = 8192;
  function ba(t, l, e) {
    if (t.subtreeFlags & ou)
      for (t = t.child; t !== null; )
        Ar(
          t,
          l,
          e
        ), t = t.sibling;
  }
  function Ar(t, l, e) {
    switch (t.tag) {
      case 26:
        ba(
          t,
          l,
          e
        ), t.flags & ou && t.memoizedState !== null && Cm(
          e,
          Ul,
          t.memoizedState,
          t.memoizedProps
        );
        break;
      case 5:
        ba(
          t,
          l,
          e
        );
        break;
      case 3:
      case 4:
        var a = Ul;
        Ul = Bn(t.stateNode.containerInfo), ba(
          t,
          l,
          e
        ), Ul = a;
        break;
      case 22:
        t.memoizedState === null && (a = t.alternate, a !== null && a.memoizedState !== null ? (a = ou, ou = 16777216, ba(
          t,
          l,
          e
        ), ou = a) : ba(
          t,
          l,
          e
        ));
        break;
      default:
        ba(
          t,
          l,
          e
        );
    }
  }
  function Er(t) {
    var l = t.alternate;
    if (l !== null && (t = l.child, t !== null)) {
      l.child = null;
      do
        l = t.sibling, t.sibling = null, t = l;
      while (t !== null);
    }
  }
  function su(t) {
    var l = t.deletions;
    if ((t.flags & 16) !== 0) {
      if (l !== null)
        for (var e = 0; e < l.length; e++) {
          var a = l[e];
          Lt = a, Or(
            a,
            t
          );
        }
      Er(t);
    }
    if (t.subtreeFlags & 10256)
      for (t = t.child; t !== null; )
        Mr(t), t = t.sibling;
  }
  function Mr(t) {
    switch (t.tag) {
      case 0:
      case 11:
      case 15:
        su(t), t.flags & 2048 && de(9, t, t.return);
        break;
      case 3:
        su(t);
        break;
      case 12:
        su(t);
        break;
      case 22:
        var l = t.stateNode;
        t.memoizedState !== null && l._visibility & 2 && (t.return === null || t.return.tag !== 13) ? (l._visibility &= -3, _n(t)) : su(t);
        break;
      default:
        su(t);
    }
  }
  function _n(t) {
    var l = t.deletions;
    if ((t.flags & 16) !== 0) {
      if (l !== null)
        for (var e = 0; e < l.length; e++) {
          var a = l[e];
          Lt = a, Or(
            a,
            t
          );
        }
      Er(t);
    }
    for (t = t.child; t !== null; ) {
      switch (l = t, l.tag) {
        case 0:
        case 11:
        case 15:
          de(8, l, l.return), _n(l);
          break;
        case 22:
          e = l.stateNode, e._visibility & 2 && (e._visibility &= -3, _n(l));
          break;
        default:
          _n(l);
      }
      t = t.sibling;
    }
  }
  function Or(t, l) {
    for (; Lt !== null; ) {
      var e = Lt;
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
          wa(e.memoizedState.cache);
      }
      if (a = e.child, a !== null) a.return = e, Lt = a;
      else
        t: for (e = t; Lt !== null; ) {
          a = Lt;
          var u = a.sibling, n = a.return;
          if (gr(a), a === e) {
            Lt = null;
            break t;
          }
          if (u !== null) {
            u.return = n, Lt = u;
            break t;
          }
          Lt = n;
        }
    }
  }
  var w0 = {
    getCacheForType: function(t) {
      var l = Kt(Bt), e = l.data.get(t);
      return e === void 0 && (e = t(), l.data.set(t, e)), e;
    },
    cacheSignal: function() {
      return Kt(Bt).controller.signal;
    }
  }, k0 = typeof WeakMap == "function" ? WeakMap : Map, yt = 0, At = null, nt = null, ct = 0, ht = 0, ml = null, ye = !1, Sa = !1, qc = !1, Fl = 0, Rt = 0, me = 0, Ze = 0, Yc = 0, hl = 0, pa = 0, ru = null, nl = null, Gc = !1, zn = 0, Dr = 0, Tn = 1 / 0, An = null, he = null, Gt = 0, ve = null, _a = null, Il = 0, Xc = 0, Qc = null, Ur = null, du = 0, Lc = null;
  function vl() {
    return (yt & 2) !== 0 && ct !== 0 ? ct & -ct : T.T !== null ? kc() : Vf();
  }
  function Rr() {
    if (hl === 0)
      if ((ct & 536870912) === 0 || ot) {
        var t = Nu;
        Nu <<= 1, (Nu & 3932160) === 0 && (Nu = 262144), hl = t;
      } else hl = 536870912;
    return t = dl.current, t !== null && (t.flags |= 32), hl;
  }
  function il(t, l, e) {
    (t === At && (ht === 2 || ht === 9) || t.cancelPendingCommit !== null) && (za(t, 0), ge(
      t,
      ct,
      hl,
      !1
    )), Ha(t, e), ((yt & 2) === 0 || t !== At) && (t === At && ((yt & 2) === 0 && (Ze |= e), Rt === 4 && ge(
      t,
      ct,
      hl,
      !1
    )), Bl(t));
  }
  function Nr(t, l, e) {
    if ((yt & 6) !== 0) throw Error(o(327));
    var a = !e && (l & 127) === 0 && (l & t.expiredLanes) === 0 || Ca(t, l), u = a ? F0(t, l) : Vc(t, l, !0), n = a;
    do {
      if (u === 0) {
        Sa && !a && ge(t, l, 0, !1);
        break;
      } else {
        if (e = t.current.alternate, n && !W0(e)) {
          u = Vc(t, l, !1), n = !1;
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
              u = ru;
              var s = f.current.memoizedState.isDehydrated;
              if (s && (za(f, i).flags |= 256), i = Vc(
                f,
                i,
                !1
              ), i !== 2) {
                if (qc && !s) {
                  f.errorRecoveryDisabledLanes |= n, Ze |= n, u = 4;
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
          za(t, 0), ge(t, l, 0, !0);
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
          if ((l & 62914560) === l && (u = zn + 300 - cl(), 10 < u)) {
            if (ge(
              a,
              l,
              hl,
              !ye
            ), Hu(a, 0, !0) !== 0) break t;
            Il = l, a.timeoutHandle = fd(
              Cr.bind(
                null,
                a,
                e,
                nl,
                An,
                Gc,
                l,
                hl,
                Ze,
                pa,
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
          Cr(
            a,
            e,
            nl,
            An,
            Gc,
            l,
            hl,
            Ze,
            pa,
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
    Bl(t);
  }
  function Cr(t, l, e, a, u, n, i, f, s, b, A, M, S, _) {
    if (t.timeoutHandle = -1, M = l.subtreeFlags, M & 8192 || (M & 16785408) === 16785408) {
      M = {
        stylesheets: null,
        count: 0,
        imgCount: 0,
        imgBytes: 0,
        suspenseyImages: [],
        waitingForImages: !0,
        waitingForViewTransition: !1,
        unsuspend: ql
      }, Ar(
        l,
        n,
        M
      );
      var x = (n & 62914560) === n ? zn - cl() : (n & 4194048) === n ? Dr - cl() : 0;
      if (x = Hm(
        M,
        x
      ), x !== null) {
        Il = n, t.cancelPendingCommit = x(
          Xr.bind(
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
            M,
            null,
            S,
            _
          )
        ), ge(t, n, i, !b);
        return;
      }
    }
    Xr(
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
  function W0(t) {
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
    l &= ~Yc, l &= ~Ze, t.suspendedLanes |= l, t.pingedLanes &= ~l, a && (t.warmLanes |= l), a = t.expirationTimes;
    for (var u = l; 0 < u; ) {
      var n = 31 - ol(u), i = 1 << n;
      a[n] = -1, u &= ~i;
    }
    e !== 0 && Qf(t, e, l);
  }
  function En() {
    return (yt & 6) === 0 ? (yu(0), !1) : !0;
  }
  function Zc() {
    if (nt !== null) {
      if (ht === 0)
        var t = nt.return;
      else
        t = nt, Ql = Be = null, nc(t), da = null, Wa = 0, t = nt;
      for (; t !== null; )
        or(t.alternate, t), t = t.return;
      nt = null;
    }
  }
  function za(t, l) {
    var e = t.timeoutHandle;
    e !== -1 && (t.timeoutHandle = -1, hm(e)), e = t.cancelPendingCommit, e !== null && (t.cancelPendingCommit = null, e()), Il = 0, Zc(), At = t, nt = e = Gl(t.current, null), ct = l, ht = 0, ml = null, ye = !1, Sa = Ca(t, l), qc = !1, pa = hl = Yc = Ze = me = Rt = 0, nl = ru = null, Gc = !1, (l & 8) !== 0 && (l |= l & 32);
    var a = t.entangledLanes;
    if (a !== 0)
      for (t = t.entanglements, a &= l; 0 < a; ) {
        var u = 31 - ol(a), n = 1 << u;
        l |= t[u], a &= ~n;
      }
    return Fl = l, Ku(), e;
  }
  function Hr(t, l) {
    I = null, T.H = au, l === ra || l === Pu ? (l = Wo(), ht = 3) : l === wi ? (l = Wo(), ht = 4) : ht = l === _c ? 8 : l !== null && typeof l == "object" && typeof l.then == "function" ? 6 : 1, ml = l, nt === null && (Rt = 1, mn(
      t,
      _l(l, t.current)
    ));
  }
  function Br() {
    var t = dl.current;
    return t === null ? !0 : (ct & 4194048) === ct ? El === null : (ct & 62914560) === ct || (ct & 536870912) !== 0 ? t === El : !1;
  }
  function jr() {
    var t = T.H;
    return T.H = au, t === null ? au : t;
  }
  function xr() {
    var t = T.A;
    return T.A = w0, t;
  }
  function Mn() {
    Rt = 4, ye || (ct & 4194048) !== ct && dl.current !== null || (Sa = !0), (me & 134217727) === 0 && (Ze & 134217727) === 0 || At === null || ge(
      At,
      ct,
      hl,
      !1
    );
  }
  function Vc(t, l, e) {
    var a = yt;
    yt |= 2;
    var u = jr(), n = xr();
    (At !== t || ct !== l) && (An = null, za(t, l)), l = !1;
    var i = Rt;
    t: do
      try {
        if (ht !== 0 && nt !== null) {
          var f = nt, s = ml;
          switch (ht) {
            case 8:
              Zc(), i = 6;
              break t;
            case 3:
            case 2:
            case 9:
            case 6:
              dl.current === null && (l = !0);
              var b = ht;
              if (ht = 0, ml = null, Ta(t, f, s, b), e && Sa) {
                i = 0;
                break t;
              }
              break;
            default:
              b = ht, ht = 0, ml = null, Ta(t, f, s, b);
          }
        }
        $0(), i = Rt;
        break;
      } catch (A) {
        Hr(t, A);
      }
    while (!0);
    return l && t.shellSuspendCounter++, Ql = Be = null, yt = a, T.H = u, T.A = n, nt === null && (At = null, ct = 0, Ku()), i;
  }
  function $0() {
    for (; nt !== null; ) qr(nt);
  }
  function F0(t, l) {
    var e = yt;
    yt |= 2;
    var a = jr(), u = xr();
    At !== t || ct !== l ? (An = null, Tn = cl() + 500, za(t, l)) : Sa = Ca(
      t,
      l
    );
    t: do
      try {
        if (ht !== 0 && nt !== null) {
          l = nt;
          var n = ml;
          l: switch (ht) {
            case 1:
              ht = 0, ml = null, Ta(t, l, n, 1);
              break;
            case 2:
            case 9:
              if (wo(n)) {
                ht = 0, ml = null, Yr(l);
                break;
              }
              l = function() {
                ht !== 2 && ht !== 9 || At !== t || (ht = 7), Bl(t);
              }, n.then(l, l);
              break t;
            case 3:
              ht = 7;
              break t;
            case 4:
              ht = 5;
              break t;
            case 7:
              wo(n) ? (ht = 0, ml = null, Yr(l)) : (ht = 0, ml = null, Ta(t, l, n, 7));
              break;
            case 5:
              var i = null;
              switch (nt.tag) {
                case 26:
                  i = nt.memoizedState;
                case 5:
                case 27:
                  var f = nt;
                  if (i ? Td(i) : f.stateNode.complete) {
                    ht = 0, ml = null;
                    var s = f.sibling;
                    if (s !== null) nt = s;
                    else {
                      var b = f.return;
                      b !== null ? (nt = b, On(b)) : nt = null;
                    }
                    break l;
                  }
              }
              ht = 0, ml = null, Ta(t, l, n, 5);
              break;
            case 6:
              ht = 0, ml = null, Ta(t, l, n, 6);
              break;
            case 8:
              Zc(), Rt = 6;
              break t;
            default:
              throw Error(o(462));
          }
        }
        I0();
        break;
      } catch (A) {
        Hr(t, A);
      }
    while (!0);
    return Ql = Be = null, T.H = a, T.A = u, yt = e, nt !== null ? 0 : (At = null, ct = 0, Ku(), Rt);
  }
  function I0() {
    for (; nt !== null && !_y(); )
      qr(nt);
  }
  function qr(t) {
    var l = cr(t.alternate, t, Fl);
    t.memoizedProps = t.pendingProps, l === null ? On(t) : nt = l;
  }
  function Yr(t) {
    var l = t, e = l.alternate;
    switch (l.tag) {
      case 15:
      case 0:
        l = lr(
          e,
          l,
          l.pendingProps,
          l.type,
          void 0,
          ct
        );
        break;
      case 11:
        l = lr(
          e,
          l,
          l.pendingProps,
          l.type.render,
          l.ref,
          ct
        );
        break;
      case 5:
        nc(l);
      default:
        or(e, l), l = nt = xo(l, Fl), l = cr(e, l, Fl);
    }
    t.memoizedProps = t.pendingProps, l === null ? On(t) : nt = l;
  }
  function Ta(t, l, e, a) {
    Ql = Be = null, nc(l), da = null, Wa = 0;
    var u = l.return;
    try {
      if (X0(
        t,
        u,
        l,
        e,
        ct
      )) {
        Rt = 1, mn(
          t,
          _l(e, t.current)
        ), nt = null;
        return;
      }
    } catch (n) {
      if (u !== null) throw nt = u, n;
      Rt = 1, mn(
        t,
        _l(e, t.current)
      ), nt = null;
      return;
    }
    l.flags & 32768 ? (ot || a === 1 ? t = !0 : Sa || (ct & 536870912) !== 0 ? t = !1 : (ye = t = !0, (a === 2 || a === 9 || a === 3 || a === 6) && (a = dl.current, a !== null && a.tag === 13 && (a.flags |= 16384))), Gr(l, t)) : On(l);
  }
  function On(t) {
    var l = t;
    do {
      if ((l.flags & 32768) !== 0) {
        Gr(
          l,
          ye
        );
        return;
      }
      t = l.return;
      var e = Z0(
        l.alternate,
        l,
        Fl
      );
      if (e !== null) {
        nt = e;
        return;
      }
      if (l = l.sibling, l !== null) {
        nt = l;
        return;
      }
      nt = l = t;
    } while (l !== null);
    Rt === 0 && (Rt = 5);
  }
  function Gr(t, l) {
    do {
      var e = V0(t.alternate, t);
      if (e !== null) {
        e.flags &= 32767, nt = e;
        return;
      }
      if (e = t.return, e !== null && (e.flags |= 32768, e.subtreeFlags = 0, e.deletions = null), !l && (t = t.sibling, t !== null)) {
        nt = t;
        return;
      }
      nt = t = e;
    } while (t !== null);
    Rt = 6, nt = null;
  }
  function Xr(t, l, e, a, u, n, i, f, s) {
    t.cancelPendingCommit = null;
    do
      Dn();
    while (Gt !== 0);
    if ((yt & 6) !== 0) throw Error(o(327));
    if (l !== null) {
      if (l === t.current) throw Error(o(177));
      if (n = l.lanes | l.childLanes, n |= Ci, Ny(
        t,
        e,
        n,
        i,
        f,
        s
      ), t === At && (nt = At = null, ct = 0), _a = l, ve = t, Il = e, Xc = n, Qc = u, Ur = a, (l.subtreeFlags & 10256) !== 0 || (l.flags & 10256) !== 0 ? (t.callbackNode = null, t.callbackPriority = 0, em(Uu, function() {
        return Kr(), null;
      })) : (t.callbackNode = null, t.callbackPriority = 0), a = (l.flags & 13878) !== 0, (l.subtreeFlags & 13878) !== 0 || a) {
        a = T.T, T.T = null, u = B.p, B.p = 2, i = yt, yt |= 4;
        try {
          K0(t, l, e);
        } finally {
          yt = i, B.p = u, T.T = a;
        }
      }
      Gt = 1, Qr(), Lr(), Zr();
    }
  }
  function Qr() {
    if (Gt === 1) {
      Gt = 0;
      var t = ve, l = _a, e = (l.flags & 13878) !== 0;
      if ((l.subtreeFlags & 13878) !== 0 || e) {
        e = T.T, T.T = null;
        var a = B.p;
        B.p = 2;
        var u = yt;
        yt |= 4;
        try {
          _r(l, t);
          var n = ef, i = Oo(t.containerInfo), f = n.focusedElem, s = n.selectionRange;
          if (i !== f && f && f.ownerDocument && Mo(
            f.ownerDocument.documentElement,
            f
          )) {
            if (s !== null && Oi(f)) {
              var b = s.start, A = s.end;
              if (A === void 0 && (A = b), "selectionStart" in f)
                f.selectionStart = b, f.selectionEnd = Math.min(
                  A,
                  f.value.length
                );
              else {
                var M = f.ownerDocument || document, S = M && M.defaultView || window;
                if (S.getSelection) {
                  var _ = S.getSelection(), x = f.textContent.length, Z = Math.min(s.start, x), _t = s.end === void 0 ? Z : Math.min(s.end, x);
                  !_.extend && Z > _t && (i = _t, _t = Z, Z = i);
                  var m = Eo(
                    f,
                    Z
                  ), r = Eo(
                    f,
                    _t
                  );
                  if (m && r && (_.rangeCount !== 1 || _.anchorNode !== m.node || _.anchorOffset !== m.offset || _.focusNode !== r.node || _.focusOffset !== r.offset)) {
                    var g = M.createRange();
                    g.setStart(m.node, m.offset), _.removeAllRanges(), Z > _t ? (_.addRange(g), _.extend(r.node, r.offset)) : (g.setEnd(r.node, r.offset), _.addRange(g));
                  }
                }
              }
            }
            for (M = [], _ = f; _ = _.parentNode; )
              _.nodeType === 1 && M.push({
                element: _,
                left: _.scrollLeft,
                top: _.scrollTop
              });
            for (typeof f.focus == "function" && f.focus(), f = 0; f < M.length; f++) {
              var E = M[f];
              E.element.scrollLeft = E.left, E.element.scrollTop = E.top;
            }
          }
          Xn = !!lf, ef = lf = null;
        } finally {
          yt = u, B.p = a, T.T = e;
        }
      }
      t.current = l, Gt = 2;
    }
  }
  function Lr() {
    if (Gt === 2) {
      Gt = 0;
      var t = ve, l = _a, e = (l.flags & 8772) !== 0;
      if ((l.subtreeFlags & 8772) !== 0 || e) {
        e = T.T, T.T = null;
        var a = B.p;
        B.p = 2;
        var u = yt;
        yt |= 4;
        try {
          vr(t, l.alternate, l);
        } finally {
          yt = u, B.p = a, T.T = e;
        }
      }
      Gt = 3;
    }
  }
  function Zr() {
    if (Gt === 4 || Gt === 3) {
      Gt = 0, zy();
      var t = ve, l = _a, e = Il, a = Ur;
      (l.subtreeFlags & 10256) !== 0 || (l.flags & 10256) !== 0 ? Gt = 5 : (Gt = 0, _a = ve = null, Vr(t, t.pendingLanes));
      var u = t.pendingLanes;
      if (u === 0 && (he = null), fi(e), l = l.stateNode, fl && typeof fl.onCommitFiberRoot == "function")
        try {
          fl.onCommitFiberRoot(
            Na,
            l,
            void 0,
            (l.current.flags & 128) === 128
          );
        } catch {
        }
      if (a !== null) {
        l = T.T, u = B.p, B.p = 2, T.T = null;
        try {
          for (var n = t.onRecoverableError, i = 0; i < a.length; i++) {
            var f = a[i];
            n(f.value, {
              componentStack: f.stack
            });
          }
        } finally {
          T.T = l, B.p = u;
        }
      }
      (Il & 3) !== 0 && Dn(), Bl(t), u = t.pendingLanes, (e & 261930) !== 0 && (u & 42) !== 0 ? t === Lc ? du++ : (du = 0, Lc = t) : du = 0, yu(0);
    }
  }
  function Vr(t, l) {
    (t.pooledCacheLanes &= l) === 0 && (l = t.pooledCache, l != null && (t.pooledCache = null, wa(l)));
  }
  function Dn() {
    return Qr(), Lr(), Zr(), Kr();
  }
  function Kr() {
    if (Gt !== 5) return !1;
    var t = ve, l = Xc;
    Xc = 0;
    var e = fi(Il), a = T.T, u = B.p;
    try {
      B.p = 32 > e ? 32 : e, T.T = null, e = Qc, Qc = null;
      var n = ve, i = Il;
      if (Gt = 0, _a = ve = null, Il = 0, (yt & 6) !== 0) throw Error(o(331));
      var f = yt;
      if (yt |= 4, Mr(n.current), Tr(
        n,
        n.current,
        i,
        e
      ), yt = f, yu(0, !1), fl && typeof fl.onPostCommitFiberRoot == "function")
        try {
          fl.onPostCommitFiberRoot(Na, n);
        } catch {
        }
      return !0;
    } finally {
      B.p = u, T.T = a, Vr(t, l);
    }
  }
  function Jr(t, l, e) {
    l = _l(e, l), l = pc(t.stateNode, l, 2), t = oe(t, l, 2), t !== null && (Ha(t, 2), Bl(t));
  }
  function vt(t, l, e) {
    if (t.tag === 3)
      Jr(t, t, e);
    else
      for (; l !== null; ) {
        if (l.tag === 3) {
          Jr(
            l,
            t,
            e
          );
          break;
        } else if (l.tag === 1) {
          var a = l.stateNode;
          if (typeof l.type.getDerivedStateFromError == "function" || typeof a.componentDidCatch == "function" && (he === null || !he.has(a))) {
            t = _l(e, t), e = ws(2), a = oe(l, e, 2), a !== null && (ks(
              e,
              a,
              l,
              t
            ), Ha(a, 2), Bl(a));
            break;
          }
        }
        l = l.return;
      }
  }
  function Kc(t, l, e) {
    var a = t.pingCache;
    if (a === null) {
      a = t.pingCache = new k0();
      var u = /* @__PURE__ */ new Set();
      a.set(l, u);
    } else
      u = a.get(l), u === void 0 && (u = /* @__PURE__ */ new Set(), a.set(l, u));
    u.has(e) || (qc = !0, u.add(e), t = P0.bind(null, t, l, e), l.then(t, t));
  }
  function P0(t, l, e) {
    var a = t.pingCache;
    a !== null && a.delete(l), t.pingedLanes |= t.suspendedLanes & e, t.warmLanes &= ~e, At === t && (ct & e) === e && (Rt === 4 || Rt === 3 && (ct & 62914560) === ct && 300 > cl() - zn ? (yt & 2) === 0 && za(t, 0) : Yc |= e, pa === ct && (pa = 0)), Bl(t);
  }
  function wr(t, l) {
    l === 0 && (l = Xf()), t = Ne(t, l), t !== null && (Ha(t, l), Bl(t));
  }
  function tm(t) {
    var l = t.memoizedState, e = 0;
    l !== null && (e = l.retryLane), wr(t, e);
  }
  function lm(t, l) {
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
    a !== null && a.delete(l), wr(t, e);
  }
  function em(t, l) {
    return ui(t, l);
  }
  var Un = null, Aa = null, Jc = !1, Rn = !1, wc = !1, be = 0;
  function Bl(t) {
    t !== Aa && t.next === null && (Aa === null ? Un = Aa = t : Aa = Aa.next = t), Rn = !0, Jc || (Jc = !0, um());
  }
  function yu(t, l) {
    if (!wc && Rn) {
      wc = !0;
      do
        for (var e = !1, a = Un; a !== null; ) {
          if (t !== 0) {
            var u = a.pendingLanes;
            if (u === 0) var n = 0;
            else {
              var i = a.suspendedLanes, f = a.pingedLanes;
              n = (1 << 31 - ol(42 | t) + 1) - 1, n &= u & ~(i & ~f), n = n & 201326741 ? n & 201326741 | 1 : n ? n | 2 : 0;
            }
            n !== 0 && (e = !0, Fr(a, n));
          } else
            n = ct, n = Hu(
              a,
              a === At ? n : 0,
              a.cancelPendingCommit !== null || a.timeoutHandle !== -1
            ), (n & 3) === 0 || Ca(a, n) || (e = !0, Fr(a, n));
          a = a.next;
        }
      while (e);
      wc = !1;
    }
  }
  function am() {
    kr();
  }
  function kr() {
    Rn = Jc = !1;
    var t = 0;
    be !== 0 && mm() && (t = be);
    for (var l = cl(), e = null, a = Un; a !== null; ) {
      var u = a.next, n = Wr(a, l);
      n === 0 ? (a.next = null, e === null ? Un = u : e.next = u, u === null && (Aa = e)) : (e = a, (t !== 0 || (n & 3) !== 0) && (Rn = !0)), a = u;
    }
    Gt !== 0 && Gt !== 5 || yu(t), be !== 0 && (be = 0);
  }
  function Wr(t, l) {
    for (var e = t.suspendedLanes, a = t.pingedLanes, u = t.expirationTimes, n = t.pendingLanes & -62914561; 0 < n; ) {
      var i = 31 - ol(n), f = 1 << i, s = u[i];
      s === -1 ? ((f & e) === 0 || (f & a) !== 0) && (u[i] = Ry(f, l)) : s <= l && (t.expiredLanes |= f), n &= ~f;
    }
    if (l = At, e = ct, e = Hu(
      t,
      t === l ? e : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), a = t.callbackNode, e === 0 || t === l && (ht === 2 || ht === 9) || t.cancelPendingCommit !== null)
      return a !== null && a !== null && ni(a), t.callbackNode = null, t.callbackPriority = 0;
    if ((e & 3) === 0 || Ca(t, e)) {
      if (l = e & -e, l === t.callbackPriority) return l;
      switch (a !== null && ni(a), fi(e)) {
        case 2:
        case 8:
          e = Yf;
          break;
        case 32:
          e = Uu;
          break;
        case 268435456:
          e = Gf;
          break;
        default:
          e = Uu;
      }
      return a = $r.bind(null, t), e = ui(e, a), t.callbackPriority = l, t.callbackNode = e, l;
    }
    return a !== null && a !== null && ni(a), t.callbackPriority = 2, t.callbackNode = null, 2;
  }
  function $r(t, l) {
    if (Gt !== 0 && Gt !== 5)
      return t.callbackNode = null, t.callbackPriority = 0, null;
    var e = t.callbackNode;
    if (Dn() && t.callbackNode !== e)
      return null;
    var a = ct;
    return a = Hu(
      t,
      t === At ? a : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), a === 0 ? null : (Nr(t, a, l), Wr(t, cl()), t.callbackNode != null && t.callbackNode === e ? $r.bind(null, t) : null);
  }
  function Fr(t, l) {
    if (Dn()) return null;
    Nr(t, l, !0);
  }
  function um() {
    vm(function() {
      (yt & 6) !== 0 ? ui(
        qf,
        am
      ) : kr();
    });
  }
  function kc() {
    if (be === 0) {
      var t = oa;
      t === 0 && (t = Ru, Ru <<= 1, (Ru & 261888) === 0 && (Ru = 256)), be = t;
    }
    return be;
  }
  function Ir(t) {
    return t == null || typeof t == "symbol" || typeof t == "boolean" ? null : typeof t == "function" ? t : qu("" + t);
  }
  function Pr(t, l) {
    var e = l.ownerDocument.createElement("input");
    return e.name = l.name, e.value = l.value, t.id && e.setAttribute("form", t.id), l.parentNode.insertBefore(e, l), t = new FormData(t), e.parentNode.removeChild(e), t;
  }
  function nm(t, l, e, a, u) {
    if (l === "submit" && e && e.stateNode === u) {
      var n = Ir(
        (u[tl] || null).action
      ), i = a.submitter;
      i && (l = (l = i[tl] || null) ? Ir(l.formAction) : i.getAttribute("formAction"), l !== null && (n = l, i = null));
      var f = new Qu(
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
                  var s = i ? Pr(u, i) : new FormData(u);
                  mc(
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
                typeof n == "function" && (f.preventDefault(), s = i ? Pr(u, i) : new FormData(u), mc(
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
  for (var Wc = 0; Wc < Ni.length; Wc++) {
    var $c = Ni[Wc], im = $c.toLowerCase(), cm = $c[0].toUpperCase() + $c.slice(1);
    Dl(
      im,
      "on" + cm
    );
  }
  Dl(Ro, "onAnimationEnd"), Dl(No, "onAnimationIteration"), Dl(Co, "onAnimationStart"), Dl("dblclick", "onDoubleClick"), Dl("focusin", "onFocus"), Dl("focusout", "onBlur"), Dl(T0, "onTransitionRun"), Dl(A0, "onTransitionStart"), Dl(E0, "onTransitionCancel"), Dl(Ho, "onTransitionEnd"), We("onMouseEnter", ["mouseout", "mouseover"]), We("onMouseLeave", ["mouseout", "mouseover"]), We("onPointerEnter", ["pointerout", "pointerover"]), We("onPointerLeave", ["pointerout", "pointerover"]), Oe(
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
  var mu = "abort canplay canplaythrough durationchange emptied encrypted ended error loadeddata loadedmetadata loadstart pause play playing progress ratechange resize seeked seeking stalled suspend timeupdate volumechange waiting".split(
    " "
  ), fm = new Set(
    "beforetoggle cancel close invalid load scroll scrollend toggle".split(" ").concat(mu)
  );
  function td(t, l) {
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
              Vu(A);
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
              Vu(A);
            }
            u.currentTarget = null, n = s;
          }
      }
    }
  }
  function it(t, l) {
    var e = l[oi];
    e === void 0 && (e = l[oi] = /* @__PURE__ */ new Set());
    var a = t + "__bubble";
    e.has(a) || (ld(l, t, 2, !1), e.add(a));
  }
  function Fc(t, l, e) {
    var a = 0;
    l && (a |= 4), ld(
      e,
      t,
      a,
      l
    );
  }
  var Nn = "_reactListening" + Math.random().toString(36).slice(2);
  function Ic(t) {
    if (!t[Nn]) {
      t[Nn] = !0, wf.forEach(function(e) {
        e !== "selectionchange" && (fm.has(e) || Fc(e, !1, t), Fc(e, !0, t));
      });
      var l = t.nodeType === 9 ? t : t.ownerDocument;
      l === null || l[Nn] || (l[Nn] = !0, Fc("selectionchange", !1, l));
    }
  }
  function ld(t, l, e, a) {
    switch (Rd(l)) {
      case 2:
        var u = xm;
        break;
      case 8:
        u = qm;
        break;
      default:
        u = mf;
    }
    e = u.bind(
      null,
      l,
      e,
      t
    ), u = void 0, !bi || l !== "touchstart" && l !== "touchmove" && l !== "wheel" || (u = !0), a ? u !== void 0 ? t.addEventListener(l, e, {
      capture: !0,
      passive: u
    }) : t.addEventListener(l, e, !0) : u !== void 0 ? t.addEventListener(l, e, {
      passive: u
    }) : t.addEventListener(l, e, !1);
  }
  function Pc(t, l, e, a, u) {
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
            if (i = Je(f), i === null) return;
            if (s = i.tag, s === 5 || s === 6 || s === 26 || s === 27) {
              a = n = i;
              continue t;
            }
            f = f.parentNode;
          }
        }
        a = a.return;
      }
    no(function() {
      var b = n, A = vi(e), M = [];
      t: {
        var S = Bo.get(t);
        if (S !== void 0) {
          var _ = Qu, x = t;
          switch (t) {
            case "keypress":
              if (Gu(e) === 0) break t;
            case "keydown":
            case "keyup":
              _ = l0;
              break;
            case "focusin":
              x = "focus", _ = zi;
              break;
            case "focusout":
              x = "blur", _ = zi;
              break;
            case "beforeblur":
            case "afterblur":
              _ = zi;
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
              _ = fo;
              break;
            case "drag":
            case "dragend":
            case "dragenter":
            case "dragexit":
            case "dragleave":
            case "dragover":
            case "dragstart":
            case "drop":
              _ = Zy;
              break;
            case "touchcancel":
            case "touchend":
            case "touchmove":
            case "touchstart":
              _ = u0;
              break;
            case Ro:
            case No:
            case Co:
              _ = Jy;
              break;
            case Ho:
              _ = i0;
              break;
            case "scroll":
            case "scrollend":
              _ = Qy;
              break;
            case "wheel":
              _ = f0;
              break;
            case "copy":
            case "cut":
            case "paste":
              _ = ky;
              break;
            case "gotpointercapture":
            case "lostpointercapture":
            case "pointercancel":
            case "pointerdown":
            case "pointermove":
            case "pointerout":
            case "pointerover":
            case "pointerup":
              _ = so;
              break;
            case "toggle":
            case "beforetoggle":
              _ = s0;
          }
          var Z = (l & 4) !== 0, _t = !Z && (t === "scroll" || t === "scrollend"), m = Z ? S !== null ? S + "Capture" : null : S;
          Z = [];
          for (var r = b, g; r !== null; ) {
            var E = r;
            if (g = E.stateNode, E = E.tag, E !== 5 && E !== 26 && E !== 27 || g === null || m === null || (E = xa(r, m), E != null && Z.push(
              hu(r, E, g)
            )), _t) break;
            r = r.return;
          }
          0 < Z.length && (S = new _(
            S,
            x,
            null,
            e,
            A
          ), M.push({ event: S, listeners: Z }));
        }
      }
      if ((l & 7) === 0) {
        t: {
          if (S = t === "mouseover" || t === "pointerover", _ = t === "mouseout" || t === "pointerout", S && e !== hi && (x = e.relatedTarget || e.fromElement) && (Je(x) || x[Ke]))
            break t;
          if ((_ || S) && (S = A.window === A ? A : (S = A.ownerDocument) ? S.defaultView || S.parentWindow : window, _ ? (x = e.relatedTarget || e.toElement, _ = b, x = x ? Je(x) : null, x !== null && (_t = U(x), Z = x.tag, x !== _t || Z !== 5 && Z !== 27 && Z !== 6) && (x = null)) : (_ = null, x = b), _ !== x)) {
            if (Z = fo, E = "onMouseLeave", m = "onMouseEnter", r = "mouse", (t === "pointerout" || t === "pointerover") && (Z = so, E = "onPointerLeave", m = "onPointerEnter", r = "pointer"), _t = _ == null ? S : ja(_), g = x == null ? S : ja(x), S = new Z(
              E,
              r + "leave",
              _,
              e,
              A
            ), S.target = _t, S.relatedTarget = g, E = null, Je(A) === b && (Z = new Z(
              m,
              r + "enter",
              x,
              e,
              A
            ), Z.target = g, Z.relatedTarget = _t, E = Z), _t = E, _ && x)
              l: {
                for (Z = om, m = _, r = x, g = 0, E = m; E; E = Z(E))
                  g++;
                E = 0;
                for (var L = r; L; L = Z(L))
                  E++;
                for (; 0 < g - E; )
                  m = Z(m), g--;
                for (; 0 < E - g; )
                  r = Z(r), E--;
                for (; g--; ) {
                  if (m === r || r !== null && m === r.alternate) {
                    Z = m;
                    break l;
                  }
                  m = Z(m), r = Z(r);
                }
                Z = null;
              }
            else Z = null;
            _ !== null && ed(
              M,
              S,
              _,
              Z,
              !1
            ), x !== null && _t !== null && ed(
              M,
              _t,
              x,
              Z,
              !0
            );
          }
        }
        t: {
          if (S = b ? ja(b) : window, _ = S.nodeName && S.nodeName.toLowerCase(), _ === "select" || _ === "input" && S.type === "file")
            var rt = So;
          else if (go(S))
            if (po)
              rt = p0;
            else {
              rt = b0;
              var G = g0;
            }
          else
            _ = S.nodeName, !_ || _.toLowerCase() !== "input" || S.type !== "checkbox" && S.type !== "radio" ? b && mi(b.elementType) && (rt = So) : rt = S0;
          if (rt && (rt = rt(t, b))) {
            bo(
              M,
              rt,
              e,
              A
            );
            break t;
          }
          G && G(t, S, b), t === "focusout" && b && S.type === "number" && b.memoizedProps.value != null && yi(S, "number", S.value);
        }
        switch (G = b ? ja(b) : window, t) {
          case "focusin":
            (go(G) || G.contentEditable === "true") && (la = G, Di = b, Va = null);
            break;
          case "focusout":
            Va = Di = la = null;
            break;
          case "mousedown":
            Ui = !0;
            break;
          case "contextmenu":
          case "mouseup":
          case "dragend":
            Ui = !1, Do(M, e, A);
            break;
          case "selectionchange":
            if (z0) break;
          case "keydown":
          case "keyup":
            Do(M, e, A);
        }
        var tt;
        if (Ai)
          t: {
            switch (t) {
              case "compositionstart":
                var ft = "onCompositionStart";
                break t;
              case "compositionend":
                ft = "onCompositionEnd";
                break t;
              case "compositionupdate":
                ft = "onCompositionUpdate";
                break t;
            }
            ft = void 0;
          }
        else
          ta ? ho(t, e) && (ft = "onCompositionEnd") : t === "keydown" && e.keyCode === 229 && (ft = "onCompositionStart");
        ft && (ro && e.locale !== "ko" && (ta || ft !== "onCompositionStart" ? ft === "onCompositionEnd" && ta && (tt = io()) : (ee = A, Si = "value" in ee ? ee.value : ee.textContent, ta = !0)), G = Cn(b, ft), 0 < G.length && (ft = new oo(
          ft,
          t,
          null,
          e,
          A
        ), M.push({ event: ft, listeners: G }), tt ? ft.data = tt : (tt = vo(e), tt !== null && (ft.data = tt)))), (tt = d0 ? y0(t, e) : m0(t, e)) && (ft = Cn(b, "onBeforeInput"), 0 < ft.length && (G = new oo(
          "onBeforeInput",
          "beforeinput",
          null,
          e,
          A
        ), M.push({
          event: G,
          listeners: ft
        }), G.data = tt)), nm(
          M,
          t,
          b,
          e,
          A
        );
      }
      td(M, l);
    });
  }
  function hu(t, l, e) {
    return {
      instance: t,
      listener: l,
      currentTarget: e
    };
  }
  function Cn(t, l) {
    for (var e = l + "Capture", a = []; t !== null; ) {
      var u = t, n = u.stateNode;
      if (u = u.tag, u !== 5 && u !== 26 && u !== 27 || n === null || (u = xa(t, e), u != null && a.unshift(
        hu(t, u, n)
      ), u = xa(t, l), u != null && a.push(
        hu(t, u, n)
      )), t.tag === 3) return a;
      t = t.return;
    }
    return [];
  }
  function om(t) {
    if (t === null) return null;
    do
      t = t.return;
    while (t && t.tag !== 5 && t.tag !== 27);
    return t || null;
  }
  function ed(t, l, e, a, u) {
    for (var n = l._reactName, i = []; e !== null && e !== a; ) {
      var f = e, s = f.alternate, b = f.stateNode;
      if (f = f.tag, s !== null && s === a) break;
      f !== 5 && f !== 26 && f !== 27 || b === null || (s = b, u ? (b = xa(e, n), b != null && i.unshift(
        hu(e, b, s)
      )) : u || (b = xa(e, n), b != null && i.push(
        hu(e, b, s)
      ))), e = e.return;
    }
    i.length !== 0 && t.push({ event: l, listeners: i });
  }
  var sm = /\r\n?/g, rm = /\u0000|\uFFFD/g;
  function ad(t) {
    return (typeof t == "string" ? t : "" + t).replace(sm, `
`).replace(rm, "");
  }
  function ud(t, l) {
    return l = ad(l), ad(t) === l;
  }
  function pt(t, l, e, a, u, n) {
    switch (e) {
      case "children":
        typeof a == "string" ? l === "body" || l === "textarea" && a === "" || Fe(t, a) : (typeof a == "number" || typeof a == "bigint") && l !== "body" && Fe(t, "" + a);
        break;
      case "className":
        ju(t, "class", a);
        break;
      case "tabIndex":
        ju(t, "tabindex", a);
        break;
      case "dir":
      case "role":
      case "viewBox":
      case "width":
      case "height":
        ju(t, e, a);
        break;
      case "style":
        ao(t, a, n);
        break;
      case "data":
        if (l !== "object") {
          ju(t, "data", a);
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
        a = qu("" + a), t.setAttribute(e, a);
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
          typeof n == "function" && (e === "formAction" ? (l !== "input" && pt(t, l, "name", u.name, u, null), pt(
            t,
            l,
            "formEncType",
            u.formEncType,
            u,
            null
          ), pt(
            t,
            l,
            "formMethod",
            u.formMethod,
            u,
            null
          ), pt(
            t,
            l,
            "formTarget",
            u.formTarget,
            u,
            null
          )) : (pt(t, l, "encType", u.encType, u, null), pt(t, l, "method", u.method, u, null), pt(t, l, "target", u.target, u, null)));
        if (a == null || typeof a == "symbol" || typeof a == "boolean") {
          t.removeAttribute(e);
          break;
        }
        a = qu("" + a), t.setAttribute(e, a);
        break;
      case "onClick":
        a != null && (t.onclick = ql);
        break;
      case "onScroll":
        a != null && it("scroll", t);
        break;
      case "onScrollEnd":
        a != null && it("scrollend", t);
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
        e = qu("" + a), t.setAttributeNS(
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
        it("beforetoggle", t), it("toggle", t), Bu(t, "popover", a);
        break;
      case "xlinkActuate":
        xl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:actuate",
          a
        );
        break;
      case "xlinkArcrole":
        xl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:arcrole",
          a
        );
        break;
      case "xlinkRole":
        xl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:role",
          a
        );
        break;
      case "xlinkShow":
        xl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:show",
          a
        );
        break;
      case "xlinkTitle":
        xl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:title",
          a
        );
        break;
      case "xlinkType":
        xl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:type",
          a
        );
        break;
      case "xmlBase":
        xl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:base",
          a
        );
        break;
      case "xmlLang":
        xl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:lang",
          a
        );
        break;
      case "xmlSpace":
        xl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:space",
          a
        );
        break;
      case "is":
        Bu(t, "is", a);
        break;
      case "innerText":
      case "textContent":
        break;
      default:
        (!(2 < e.length) || e[0] !== "o" && e[0] !== "O" || e[1] !== "n" && e[1] !== "N") && (e = Gy.get(e) || e, Bu(t, e, a));
    }
  }
  function tf(t, l, e, a, u, n) {
    switch (e) {
      case "style":
        ao(t, a, n);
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
        typeof a == "string" ? Fe(t, a) : (typeof a == "number" || typeof a == "bigint") && Fe(t, "" + a);
        break;
      case "onScroll":
        a != null && it("scroll", t);
        break;
      case "onScrollEnd":
        a != null && it("scrollend", t);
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
        if (!kf.hasOwnProperty(e))
          t: {
            if (e[0] === "o" && e[1] === "n" && (u = e.endsWith("Capture"), l = e.slice(2, u ? e.length - 7 : void 0), n = t[tl] || null, n = n != null ? n[e] : null, typeof n == "function" && t.removeEventListener(l, n, u), typeof a == "function")) {
              typeof n != "function" && n !== null && (e in t ? t[e] = null : t.hasAttribute(e) && t.removeAttribute(e)), t.addEventListener(l, a, u);
              break t;
            }
            e in t ? t[e] = a : a === !0 ? t.setAttribute(e, "") : Bu(t, e, a);
          }
    }
  }
  function wt(t, l, e) {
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
        it("error", t), it("load", t);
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
                  pt(t, l, n, i, e, null);
              }
          }
        u && pt(t, l, "srcSet", e.srcSet, e, null), a && pt(t, l, "src", e.src, e, null);
        return;
      case "input":
        it("invalid", t);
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
                  pt(t, l, a, A, e, null);
              }
          }
        Pf(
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
        it("invalid", t), a = i = n = null;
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
                pt(t, l, u, f, e, null);
            }
        l = n, e = i, t.multiple = !!a, l != null ? $e(t, !!a, l, !1) : e != null && $e(t, !!a, e, !0);
        return;
      case "textarea":
        it("invalid", t), n = u = a = null;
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
                pt(t, l, i, f, e, null);
            }
        lo(t, a, u, n);
        return;
      case "option":
        for (s in e)
          e.hasOwnProperty(s) && (a = e[s], a != null) && (s === "selected" ? t.selected = a && typeof a != "function" && typeof a != "symbol" : pt(t, l, s, a, e, null));
        return;
      case "dialog":
        it("beforetoggle", t), it("toggle", t), it("cancel", t), it("close", t);
        break;
      case "iframe":
      case "object":
        it("load", t);
        break;
      case "video":
      case "audio":
        for (a = 0; a < mu.length; a++)
          it(mu[a], t);
        break;
      case "image":
        it("error", t), it("load", t);
        break;
      case "details":
        it("toggle", t);
        break;
      case "embed":
      case "source":
      case "link":
        it("error", t), it("load", t);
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
                pt(t, l, b, a, e, null);
            }
        return;
      default:
        if (mi(l)) {
          for (A in e)
            e.hasOwnProperty(A) && (a = e[A], a !== void 0 && tf(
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
      e.hasOwnProperty(f) && (a = e[f], a != null && pt(t, l, f, a, e, null));
  }
  function dm(t, l, e, a) {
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
        for (_ in e) {
          var M = e[_];
          if (e.hasOwnProperty(_) && M != null)
            switch (_) {
              case "checked":
                break;
              case "value":
                break;
              case "defaultValue":
                s = M;
              default:
                a.hasOwnProperty(_) || pt(t, l, _, null, a, M);
            }
        }
        for (var S in a) {
          var _ = a[S];
          if (M = e[S], a.hasOwnProperty(S) && (_ != null || M != null))
            switch (S) {
              case "type":
                n = _;
                break;
              case "name":
                u = _;
                break;
              case "checked":
                b = _;
                break;
              case "defaultChecked":
                A = _;
                break;
              case "value":
                i = _;
                break;
              case "defaultValue":
                f = _;
                break;
              case "children":
              case "dangerouslySetInnerHTML":
                if (_ != null)
                  throw Error(o(137, l));
                break;
              default:
                _ !== M && pt(
                  t,
                  l,
                  S,
                  _,
                  a,
                  M
                );
            }
        }
        di(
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
        _ = i = f = S = null;
        for (n in e)
          if (s = e[n], e.hasOwnProperty(n) && s != null)
            switch (n) {
              case "value":
                break;
              case "multiple":
                _ = s;
              default:
                a.hasOwnProperty(n) || pt(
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
                n !== s && pt(
                  t,
                  l,
                  u,
                  n,
                  a,
                  s
                );
            }
        l = f, e = i, a = _, S != null ? $e(t, !!e, S, !1) : !!a != !!e && (l != null ? $e(t, !!e, l, !0) : $e(t, !!e, e ? [] : "", !1));
        return;
      case "textarea":
        _ = S = null;
        for (f in e)
          if (u = e[f], e.hasOwnProperty(f) && u != null && !a.hasOwnProperty(f))
            switch (f) {
              case "value":
                break;
              case "children":
                break;
              default:
                pt(t, l, f, null, a, u);
            }
        for (i in a)
          if (u = a[i], n = e[i], a.hasOwnProperty(i) && (u != null || n != null))
            switch (i) {
              case "value":
                S = u;
                break;
              case "defaultValue":
                _ = u;
                break;
              case "children":
                break;
              case "dangerouslySetInnerHTML":
                if (u != null) throw Error(o(91));
                break;
              default:
                u !== n && pt(t, l, i, u, a, n);
            }
        to(t, S, _);
        return;
      case "option":
        for (var x in e)
          S = e[x], e.hasOwnProperty(x) && S != null && !a.hasOwnProperty(x) && (x === "selected" ? t.selected = !1 : pt(
            t,
            l,
            x,
            null,
            a,
            S
          ));
        for (s in a)
          S = a[s], _ = e[s], a.hasOwnProperty(s) && S !== _ && (S != null || _ != null) && (s === "selected" ? t.selected = S && typeof S != "function" && typeof S != "symbol" : pt(
            t,
            l,
            s,
            S,
            a,
            _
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
        for (var Z in e)
          S = e[Z], e.hasOwnProperty(Z) && S != null && !a.hasOwnProperty(Z) && pt(t, l, Z, null, a, S);
        for (b in a)
          if (S = a[b], _ = e[b], a.hasOwnProperty(b) && S !== _ && (S != null || _ != null))
            switch (b) {
              case "children":
              case "dangerouslySetInnerHTML":
                if (S != null)
                  throw Error(o(137, l));
                break;
              default:
                pt(
                  t,
                  l,
                  b,
                  S,
                  a,
                  _
                );
            }
        return;
      default:
        if (mi(l)) {
          for (var _t in e)
            S = e[_t], e.hasOwnProperty(_t) && S !== void 0 && !a.hasOwnProperty(_t) && tf(
              t,
              l,
              _t,
              void 0,
              a,
              S
            );
          for (A in a)
            S = a[A], _ = e[A], !a.hasOwnProperty(A) || S === _ || S === void 0 && _ === void 0 || tf(
              t,
              l,
              A,
              S,
              a,
              _
            );
          return;
        }
    }
    for (var m in e)
      S = e[m], e.hasOwnProperty(m) && S != null && !a.hasOwnProperty(m) && pt(t, l, m, null, a, S);
    for (M in a)
      S = a[M], _ = e[M], !a.hasOwnProperty(M) || S === _ || S == null && _ == null || pt(t, l, M, S, a, _);
  }
  function nd(t) {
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
  function ym() {
    if (typeof performance.getEntriesByType == "function") {
      for (var t = 0, l = 0, e = performance.getEntriesByType("resource"), a = 0; a < e.length; a++) {
        var u = e[a], n = u.transferSize, i = u.initiatorType, f = u.duration;
        if (n && f && nd(i)) {
          for (i = 0, f = u.responseEnd, a += 1; a < e.length; a++) {
            var s = e[a], b = s.startTime;
            if (b > f) break;
            var A = s.transferSize, M = s.initiatorType;
            A && nd(M) && (s = s.responseEnd, i += A * (s < f ? 1 : (f - b) / (s - b)));
          }
          if (--a, l += 8 * (n + i) / (u.duration / 1e3), t++, 10 < t) break;
        }
      }
      if (0 < t) return l / t / 1e6;
    }
    return navigator.connection && (t = navigator.connection.downlink, typeof t == "number") ? t : 5;
  }
  var lf = null, ef = null;
  function Hn(t) {
    return t.nodeType === 9 ? t : t.ownerDocument;
  }
  function id(t) {
    switch (t) {
      case "http://www.w3.org/2000/svg":
        return 1;
      case "http://www.w3.org/1998/Math/MathML":
        return 2;
      default:
        return 0;
    }
  }
  function cd(t, l) {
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
  function af(t, l) {
    return t === "textarea" || t === "noscript" || typeof l.children == "string" || typeof l.children == "number" || typeof l.children == "bigint" || typeof l.dangerouslySetInnerHTML == "object" && l.dangerouslySetInnerHTML !== null && l.dangerouslySetInnerHTML.__html != null;
  }
  var uf = null;
  function mm() {
    var t = window.event;
    return t && t.type === "popstate" ? t === uf ? !1 : (uf = t, !0) : (uf = null, !1);
  }
  var fd = typeof setTimeout == "function" ? setTimeout : void 0, hm = typeof clearTimeout == "function" ? clearTimeout : void 0, od = typeof Promise == "function" ? Promise : void 0, vm = typeof queueMicrotask == "function" ? queueMicrotask : typeof od < "u" ? function(t) {
    return od.resolve(null).then(t).catch(gm);
  } : fd;
  function gm(t) {
    setTimeout(function() {
      throw t;
    });
  }
  function Se(t) {
    return t === "head";
  }
  function sd(t, l) {
    var e = l, a = 0;
    do {
      var u = e.nextSibling;
      if (t.removeChild(e), u && u.nodeType === 8)
        if (e = u.data, e === "/$" || e === "/&") {
          if (a === 0) {
            t.removeChild(u), Da(l);
            return;
          }
          a--;
        } else if (e === "$" || e === "$?" || e === "$~" || e === "$!" || e === "&")
          a++;
        else if (e === "html")
          vu(t.ownerDocument.documentElement);
        else if (e === "head") {
          e = t.ownerDocument.head, vu(e);
          for (var n = e.firstChild; n; ) {
            var i = n.nextSibling, f = n.nodeName;
            n[Ba] || f === "SCRIPT" || f === "STYLE" || f === "LINK" && n.rel.toLowerCase() === "stylesheet" || e.removeChild(n), n = i;
          }
        } else
          e === "body" && vu(t.ownerDocument.body);
      e = u;
    } while (e);
    Da(l);
  }
  function rd(t, l) {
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
  function nf(t) {
    var l = t.firstChild;
    for (l && l.nodeType === 10 && (l = l.nextSibling); l; ) {
      var e = l;
      switch (l = l.nextSibling, e.nodeName) {
        case "HTML":
        case "HEAD":
        case "BODY":
          nf(e), si(e);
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
  function bm(t, l, e, a) {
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
      if (t = Ml(t.nextSibling), t === null) break;
    }
    return null;
  }
  function Sm(t, l, e) {
    if (l === "") return null;
    for (; t.nodeType !== 3; )
      if ((t.nodeType !== 1 || t.nodeName !== "INPUT" || t.type !== "hidden") && !e || (t = Ml(t.nextSibling), t === null)) return null;
    return t;
  }
  function dd(t, l) {
    for (; t.nodeType !== 8; )
      if ((t.nodeType !== 1 || t.nodeName !== "INPUT" || t.type !== "hidden") && !l || (t = Ml(t.nextSibling), t === null)) return null;
    return t;
  }
  function cf(t) {
    return t.data === "$?" || t.data === "$~";
  }
  function ff(t) {
    return t.data === "$!" || t.data === "$?" && t.ownerDocument.readyState !== "loading";
  }
  function pm(t, l) {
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
  function Ml(t) {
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
  var of = null;
  function yd(t) {
    t = t.nextSibling;
    for (var l = 0; t; ) {
      if (t.nodeType === 8) {
        var e = t.data;
        if (e === "/$" || e === "/&") {
          if (l === 0)
            return Ml(t.nextSibling);
          l--;
        } else
          e !== "$" && e !== "$!" && e !== "$?" && e !== "$~" && e !== "&" || l++;
      }
      t = t.nextSibling;
    }
    return null;
  }
  function md(t) {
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
  function hd(t, l, e) {
    switch (l = Hn(e), t) {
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
  function vu(t) {
    for (var l = t.attributes; l.length; )
      t.removeAttributeNode(l[0]);
    si(t);
  }
  var Ol = /* @__PURE__ */ new Map(), vd = /* @__PURE__ */ new Set();
  function Bn(t) {
    return typeof t.getRootNode == "function" ? t.getRootNode() : t.nodeType === 9 ? t : t.ownerDocument;
  }
  var Pl = B.d;
  B.d = {
    f: _m,
    r: zm,
    D: Tm,
    C: Am,
    L: Em,
    m: Mm,
    X: Dm,
    S: Om,
    M: Um
  };
  function _m() {
    var t = Pl.f(), l = En();
    return t || l;
  }
  function zm(t) {
    var l = we(t);
    l !== null && l.tag === 5 && l.type === "form" ? Hs(l) : Pl.r(t);
  }
  var Ea = typeof document > "u" ? null : document;
  function gd(t, l, e) {
    var a = Ea;
    if (a && typeof l == "string" && l) {
      var u = Sl(l);
      u = 'link[rel="' + t + '"][href="' + u + '"]', typeof e == "string" && (u += '[crossorigin="' + e + '"]'), vd.has(u) || (vd.add(u), t = { rel: t, crossOrigin: e, href: l }, a.querySelector(u) === null && (l = a.createElement("link"), wt(l, "link", t), Qt(l), a.head.appendChild(l)));
    }
  }
  function Tm(t) {
    Pl.D(t), gd("dns-prefetch", t, null);
  }
  function Am(t, l) {
    Pl.C(t, l), gd("preconnect", t, l);
  }
  function Em(t, l, e) {
    Pl.L(t, l, e);
    var a = Ea;
    if (a && t && l) {
      var u = 'link[rel="preload"][as="' + Sl(l) + '"]';
      l === "image" && e && e.imageSrcSet ? (u += '[imagesrcset="' + Sl(
        e.imageSrcSet
      ) + '"]', typeof e.imageSizes == "string" && (u += '[imagesizes="' + Sl(
        e.imageSizes
      ) + '"]')) : u += '[href="' + Sl(t) + '"]';
      var n = u;
      switch (l) {
        case "style":
          n = Ma(t);
          break;
        case "script":
          n = Oa(t);
      }
      Ol.has(n) || (t = R(
        {
          rel: "preload",
          href: l === "image" && e && e.imageSrcSet ? void 0 : t,
          as: l
        },
        e
      ), Ol.set(n, t), a.querySelector(u) !== null || l === "style" && a.querySelector(gu(n)) || l === "script" && a.querySelector(bu(n)) || (l = a.createElement("link"), wt(l, "link", t), Qt(l), a.head.appendChild(l)));
    }
  }
  function Mm(t, l) {
    Pl.m(t, l);
    var e = Ea;
    if (e && t) {
      var a = l && typeof l.as == "string" ? l.as : "script", u = 'link[rel="modulepreload"][as="' + Sl(a) + '"][href="' + Sl(t) + '"]', n = u;
      switch (a) {
        case "audioworklet":
        case "paintworklet":
        case "serviceworker":
        case "sharedworker":
        case "worker":
        case "script":
          n = Oa(t);
      }
      if (!Ol.has(n) && (t = R({ rel: "modulepreload", href: t }, l), Ol.set(n, t), e.querySelector(u) === null)) {
        switch (a) {
          case "audioworklet":
          case "paintworklet":
          case "serviceworker":
          case "sharedworker":
          case "worker":
          case "script":
            if (e.querySelector(bu(n)))
              return;
        }
        a = e.createElement("link"), wt(a, "link", t), Qt(a), e.head.appendChild(a);
      }
    }
  }
  function Om(t, l, e) {
    Pl.S(t, l, e);
    var a = Ea;
    if (a && t) {
      var u = ke(a).hoistableStyles, n = Ma(t);
      l = l || "default";
      var i = u.get(n);
      if (!i) {
        var f = { loading: 0, preload: null };
        if (i = a.querySelector(
          gu(n)
        ))
          f.loading = 5;
        else {
          t = R(
            { rel: "stylesheet", href: t, "data-precedence": l },
            e
          ), (e = Ol.get(n)) && sf(t, e);
          var s = i = a.createElement("link");
          Qt(s), wt(s, "link", t), s._p = new Promise(function(b, A) {
            s.onload = b, s.onerror = A;
          }), s.addEventListener("load", function() {
            f.loading |= 1;
          }), s.addEventListener("error", function() {
            f.loading |= 2;
          }), f.loading |= 4, jn(i, l, a);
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
  function Dm(t, l) {
    Pl.X(t, l);
    var e = Ea;
    if (e && t) {
      var a = ke(e).hoistableScripts, u = Oa(t), n = a.get(u);
      n || (n = e.querySelector(bu(u)), n || (t = R({ src: t, async: !0 }, l), (l = Ol.get(u)) && rf(t, l), n = e.createElement("script"), Qt(n), wt(n, "link", t), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function Um(t, l) {
    Pl.M(t, l);
    var e = Ea;
    if (e && t) {
      var a = ke(e).hoistableScripts, u = Oa(t), n = a.get(u);
      n || (n = e.querySelector(bu(u)), n || (t = R({ src: t, async: !0, type: "module" }, l), (l = Ol.get(u)) && rf(t, l), n = e.createElement("script"), Qt(n), wt(n, "link", t), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function bd(t, l, e, a) {
    var u = (u = ut.current) ? Bn(u) : null;
    if (!u) throw Error(o(446));
    switch (t) {
      case "meta":
      case "title":
        return null;
      case "style":
        return typeof e.precedence == "string" && typeof e.href == "string" ? (l = Ma(e.href), e = ke(
          u
        ).hoistableStyles, a = e.get(l), a || (a = {
          type: "style",
          instance: null,
          count: 0,
          state: null
        }, e.set(l, a)), a) : { type: "void", instance: null, count: 0, state: null };
      case "link":
        if (e.rel === "stylesheet" && typeof e.href == "string" && typeof e.precedence == "string") {
          t = Ma(e.href);
          var n = ke(
            u
          ).hoistableStyles, i = n.get(t);
          if (i || (u = u.ownerDocument || u, i = {
            type: "stylesheet",
            instance: null,
            count: 0,
            state: { loading: 0, preload: null }
          }, n.set(t, i), (n = u.querySelector(
            gu(t)
          )) && !n._p && (i.instance = n, i.state.loading = 5), Ol.has(t) || (e = {
            rel: "preload",
            as: "style",
            href: e.href,
            crossOrigin: e.crossOrigin,
            integrity: e.integrity,
            media: e.media,
            hrefLang: e.hrefLang,
            referrerPolicy: e.referrerPolicy
          }, Ol.set(t, e), n || Rm(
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
        return l = e.async, e = e.src, typeof e == "string" && l && typeof l != "function" && typeof l != "symbol" ? (l = Oa(e), e = ke(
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
  function Ma(t) {
    return 'href="' + Sl(t) + '"';
  }
  function gu(t) {
    return 'link[rel="stylesheet"][' + t + "]";
  }
  function Sd(t) {
    return R({}, t, {
      "data-precedence": t.precedence,
      precedence: null
    });
  }
  function Rm(t, l, e, a) {
    t.querySelector('link[rel="preload"][as="style"][' + l + "]") ? a.loading = 1 : (l = t.createElement("link"), a.preload = l, l.addEventListener("load", function() {
      return a.loading |= 1;
    }), l.addEventListener("error", function() {
      return a.loading |= 2;
    }), wt(l, "link", e), Qt(l), t.head.appendChild(l));
  }
  function Oa(t) {
    return '[src="' + Sl(t) + '"]';
  }
  function bu(t) {
    return "script[async]" + t;
  }
  function pd(t, l, e) {
    if (l.count++, l.instance === null)
      switch (l.type) {
        case "style":
          var a = t.querySelector(
            'style[data-href~="' + Sl(e.href) + '"]'
          );
          if (a)
            return l.instance = a, Qt(a), a;
          var u = R({}, e, {
            "data-href": e.href,
            "data-precedence": e.precedence,
            href: null,
            precedence: null
          });
          return a = (t.ownerDocument || t).createElement(
            "style"
          ), Qt(a), wt(a, "style", u), jn(a, e.precedence, t), l.instance = a;
        case "stylesheet":
          u = Ma(e.href);
          var n = t.querySelector(
            gu(u)
          );
          if (n)
            return l.state.loading |= 4, l.instance = n, Qt(n), n;
          a = Sd(e), (u = Ol.get(u)) && sf(a, u), n = (t.ownerDocument || t).createElement("link"), Qt(n);
          var i = n;
          return i._p = new Promise(function(f, s) {
            i.onload = f, i.onerror = s;
          }), wt(n, "link", a), l.state.loading |= 4, jn(n, e.precedence, t), l.instance = n;
        case "script":
          return n = Oa(e.src), (u = t.querySelector(
            bu(n)
          )) ? (l.instance = u, Qt(u), u) : (a = e, (u = Ol.get(n)) && (a = R({}, e), rf(a, u)), t = t.ownerDocument || t, u = t.createElement("script"), Qt(u), wt(u, "link", a), t.head.appendChild(u), l.instance = u);
        case "void":
          return null;
        default:
          throw Error(o(443, l.type));
      }
    else
      l.type === "stylesheet" && (l.state.loading & 4) === 0 && (a = l.instance, l.state.loading |= 4, jn(a, e.precedence, t));
    return l.instance;
  }
  function jn(t, l, e) {
    for (var a = e.querySelectorAll(
      'link[rel="stylesheet"][data-precedence],style[data-precedence]'
    ), u = a.length ? a[a.length - 1] : null, n = u, i = 0; i < a.length; i++) {
      var f = a[i];
      if (f.dataset.precedence === l) n = f;
      else if (n !== u) break;
    }
    n ? n.parentNode.insertBefore(t, n.nextSibling) : (l = e.nodeType === 9 ? e.head : e, l.insertBefore(t, l.firstChild));
  }
  function sf(t, l) {
    t.crossOrigin == null && (t.crossOrigin = l.crossOrigin), t.referrerPolicy == null && (t.referrerPolicy = l.referrerPolicy), t.title == null && (t.title = l.title);
  }
  function rf(t, l) {
    t.crossOrigin == null && (t.crossOrigin = l.crossOrigin), t.referrerPolicy == null && (t.referrerPolicy = l.referrerPolicy), t.integrity == null && (t.integrity = l.integrity);
  }
  var xn = null;
  function _d(t, l, e) {
    if (xn === null) {
      var a = /* @__PURE__ */ new Map(), u = xn = /* @__PURE__ */ new Map();
      u.set(e, a);
    } else
      u = xn, a = u.get(e), a || (a = /* @__PURE__ */ new Map(), u.set(e, a));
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
  function zd(t, l, e) {
    t = t.ownerDocument || t, t.head.insertBefore(
      e,
      l === "title" ? t.querySelector("head > title") : null
    );
  }
  function Nm(t, l, e) {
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
  function Td(t) {
    return !(t.type === "stylesheet" && (t.state.loading & 3) === 0);
  }
  function Cm(t, l, e, a) {
    if (e.type === "stylesheet" && (typeof a.media != "string" || matchMedia(a.media).matches !== !1) && (e.state.loading & 4) === 0) {
      if (e.instance === null) {
        var u = Ma(a.href), n = l.querySelector(
          gu(u)
        );
        if (n) {
          l = n._p, l !== null && typeof l == "object" && typeof l.then == "function" && (t.count++, t = qn.bind(t), l.then(t, t)), e.state.loading |= 4, e.instance = n, Qt(n);
          return;
        }
        n = l.ownerDocument || l, a = Sd(a), (u = Ol.get(u)) && sf(a, u), n = n.createElement("link"), Qt(n);
        var i = n;
        i._p = new Promise(function(f, s) {
          i.onload = f, i.onerror = s;
        }), wt(n, "link", a), e.instance = n;
      }
      t.stylesheets === null && (t.stylesheets = /* @__PURE__ */ new Map()), t.stylesheets.set(e, l), (l = e.state.preload) && (e.state.loading & 3) === 0 && (t.count++, e = qn.bind(t), l.addEventListener("load", e), l.addEventListener("error", e));
    }
  }
  var df = 0;
  function Hm(t, l) {
    return t.stylesheets && t.count === 0 && Gn(t, t.stylesheets), 0 < t.count || 0 < t.imgCount ? function(e) {
      var a = setTimeout(function() {
        if (t.stylesheets && Gn(t, t.stylesheets), t.unsuspend) {
          var n = t.unsuspend;
          t.unsuspend = null, n();
        }
      }, 6e4 + l);
      0 < t.imgBytes && df === 0 && (df = 62500 * ym());
      var u = setTimeout(
        function() {
          if (t.waitingForImages = !1, t.count === 0 && (t.stylesheets && Gn(t, t.stylesheets), t.unsuspend)) {
            var n = t.unsuspend;
            t.unsuspend = null, n();
          }
        },
        (t.imgBytes > df ? 50 : 800) + l
      );
      return t.unsuspend = e, function() {
        t.unsuspend = null, clearTimeout(a), clearTimeout(u);
      };
    } : null;
  }
  function qn() {
    if (this.count--, this.count === 0 && (this.imgCount === 0 || !this.waitingForImages)) {
      if (this.stylesheets) Gn(this, this.stylesheets);
      else if (this.unsuspend) {
        var t = this.unsuspend;
        this.unsuspend = null, t();
      }
    }
  }
  var Yn = null;
  function Gn(t, l) {
    t.stylesheets = null, t.unsuspend !== null && (t.count++, Yn = /* @__PURE__ */ new Map(), l.forEach(Bm, t), Yn = null, qn.call(t));
  }
  function Bm(t, l) {
    if (!(l.state.loading & 4)) {
      var e = Yn.get(t);
      if (e) var a = e.get(null);
      else {
        e = /* @__PURE__ */ new Map(), Yn.set(t, e);
        for (var u = t.querySelectorAll(
          "link[data-precedence],style[data-precedence]"
        ), n = 0; n < u.length; n++) {
          var i = u[n];
          (i.nodeName === "LINK" || i.getAttribute("media") !== "not all") && (e.set(i.dataset.precedence, i), a = i);
        }
        a && e.set(null, a);
      }
      u = l.instance, i = u.getAttribute("data-precedence"), n = e.get(i) || a, n === a && e.set(null, u), e.set(i, u), this.count++, a = qn.bind(this), u.addEventListener("load", a), u.addEventListener("error", a), n ? n.parentNode.insertBefore(u, n.nextSibling) : (t = t.nodeType === 9 ? t.head : t, t.insertBefore(u, t.firstChild)), l.state.loading |= 4;
    }
  }
  var Su = {
    $$typeof: V,
    Provider: null,
    Consumer: null,
    _currentValue: K,
    _currentValue2: K,
    _threadCount: 0
  };
  function jm(t, l, e, a, u, n, i, f, s) {
    this.tag = 1, this.containerInfo = t, this.pingCache = this.current = this.pendingChildren = null, this.timeoutHandle = -1, this.callbackNode = this.next = this.pendingContext = this.context = this.cancelPendingCommit = null, this.callbackPriority = 0, this.expirationTimes = ii(-1), this.entangledLanes = this.shellSuspendCounter = this.errorRecoveryDisabledLanes = this.expiredLanes = this.warmLanes = this.pingedLanes = this.suspendedLanes = this.pendingLanes = 0, this.entanglements = ii(0), this.hiddenUpdates = ii(null), this.identifierPrefix = a, this.onUncaughtError = u, this.onCaughtError = n, this.onRecoverableError = i, this.pooledCache = null, this.pooledCacheLanes = 0, this.formState = s, this.incompleteTransitions = /* @__PURE__ */ new Map();
  }
  function Ad(t, l, e, a, u, n, i, f, s, b, A, M) {
    return t = new jm(
      t,
      l,
      e,
      i,
      s,
      b,
      A,
      M,
      f
    ), l = 1, n === !0 && (l |= 24), n = rl(3, null, null, l), t.current = n, n.stateNode = t, l = Vi(), l.refCount++, t.pooledCache = l, l.refCount++, n.memoizedState = {
      element: a,
      isDehydrated: e,
      cache: l
    }, ki(n), t;
  }
  function Ed(t) {
    return t ? (t = ua, t) : ua;
  }
  function Md(t, l, e, a, u, n) {
    u = Ed(u), a.context === null ? a.context = u : a.pendingContext = u, a = fe(l), a.payload = { element: e }, n = n === void 0 ? null : n, n !== null && (a.callback = n), e = oe(t, a, l), e !== null && (il(e, t, l), Fa(e, t, l));
  }
  function Od(t, l) {
    if (t = t.memoizedState, t !== null && t.dehydrated !== null) {
      var e = t.retryLane;
      t.retryLane = e !== 0 && e < l ? e : l;
    }
  }
  function yf(t, l) {
    Od(t, l), (t = t.alternate) && Od(t, l);
  }
  function Dd(t) {
    if (t.tag === 13 || t.tag === 31) {
      var l = Ne(t, 67108864);
      l !== null && il(l, t, 67108864), yf(t, 67108864);
    }
  }
  function Ud(t) {
    if (t.tag === 13 || t.tag === 31) {
      var l = vl();
      l = ci(l);
      var e = Ne(t, l);
      e !== null && il(e, t, l), yf(t, l);
    }
  }
  var Xn = !0;
  function xm(t, l, e, a) {
    var u = T.T;
    T.T = null;
    var n = B.p;
    try {
      B.p = 2, mf(t, l, e, a);
    } finally {
      B.p = n, T.T = u;
    }
  }
  function qm(t, l, e, a) {
    var u = T.T;
    T.T = null;
    var n = B.p;
    try {
      B.p = 8, mf(t, l, e, a);
    } finally {
      B.p = n, T.T = u;
    }
  }
  function mf(t, l, e, a) {
    if (Xn) {
      var u = hf(a);
      if (u === null)
        Pc(
          t,
          l,
          a,
          Qn,
          e
        ), Nd(t, a);
      else if (Gm(
        u,
        t,
        l,
        e,
        a
      ))
        a.stopPropagation();
      else if (Nd(t, a), l & 4 && -1 < Ym.indexOf(t)) {
        for (; u !== null; ) {
          var n = we(u);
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
                    Bl(n), (yt & 6) === 0 && (Tn = cl() + 500, yu(0));
                  }
                }
                break;
              case 31:
              case 13:
                f = Ne(n, 2), f !== null && il(f, n, 2), En(), yf(n, 2);
            }
          if (n = hf(a), n === null && Pc(
            t,
            l,
            a,
            Qn,
            e
          ), n === u) break;
          u = n;
        }
        u !== null && a.stopPropagation();
      } else
        Pc(
          t,
          l,
          a,
          null,
          e
        );
    }
  }
  function hf(t) {
    return t = vi(t), vf(t);
  }
  var Qn = null;
  function vf(t) {
    if (Qn = null, t = Je(t), t !== null) {
      var l = U(t);
      if (l === null) t = null;
      else {
        var e = l.tag;
        if (e === 13) {
          if (t = D(l), t !== null) return t;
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
    return Qn = t, null;
  }
  function Rd(t) {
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
        switch (Ty()) {
          case qf:
            return 2;
          case Yf:
            return 8;
          case Uu:
          case Ay:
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
  var gf = !1, pe = null, _e = null, ze = null, pu = /* @__PURE__ */ new Map(), _u = /* @__PURE__ */ new Map(), Te = [], Ym = "mousedown mouseup touchcancel touchend touchstart auxclick dblclick pointercancel pointerdown pointerup dragend dragstart drop compositionend compositionstart keydown keypress keyup input textInput copy cut paste click change contextmenu reset".split(
    " "
  );
  function Nd(t, l) {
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
        pu.delete(l.pointerId);
        break;
      case "gotpointercapture":
      case "lostpointercapture":
        _u.delete(l.pointerId);
    }
  }
  function zu(t, l, e, a, u, n) {
    return t === null || t.nativeEvent !== n ? (t = {
      blockedOn: l,
      domEventName: e,
      eventSystemFlags: a,
      nativeEvent: n,
      targetContainers: [u]
    }, l !== null && (l = we(l), l !== null && Dd(l)), t) : (t.eventSystemFlags |= a, l = t.targetContainers, u !== null && l.indexOf(u) === -1 && l.push(u), t);
  }
  function Gm(t, l, e, a, u) {
    switch (l) {
      case "focusin":
        return pe = zu(
          pe,
          t,
          l,
          e,
          a,
          u
        ), !0;
      case "dragenter":
        return _e = zu(
          _e,
          t,
          l,
          e,
          a,
          u
        ), !0;
      case "mouseover":
        return ze = zu(
          ze,
          t,
          l,
          e,
          a,
          u
        ), !0;
      case "pointerover":
        var n = u.pointerId;
        return pu.set(
          n,
          zu(
            pu.get(n) || null,
            t,
            l,
            e,
            a,
            u
          )
        ), !0;
      case "gotpointercapture":
        return n = u.pointerId, _u.set(
          n,
          zu(
            _u.get(n) || null,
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
  function Cd(t) {
    var l = Je(t.target);
    if (l !== null) {
      var e = U(l);
      if (e !== null) {
        if (l = e.tag, l === 13) {
          if (l = D(e), l !== null) {
            t.blockedOn = l, Kf(t.priority, function() {
              Ud(e);
            });
            return;
          }
        } else if (l === 31) {
          if (l = C(e), l !== null) {
            t.blockedOn = l, Kf(t.priority, function() {
              Ud(e);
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
  function Ln(t) {
    if (t.blockedOn !== null) return !1;
    for (var l = t.targetContainers; 0 < l.length; ) {
      var e = hf(t.nativeEvent);
      if (e === null) {
        e = t.nativeEvent;
        var a = new e.constructor(
          e.type,
          e
        );
        hi = a, e.target.dispatchEvent(a), hi = null;
      } else
        return l = we(e), l !== null && Dd(l), t.blockedOn = e, !1;
      l.shift();
    }
    return !0;
  }
  function Hd(t, l, e) {
    Ln(t) && e.delete(l);
  }
  function Xm() {
    gf = !1, pe !== null && Ln(pe) && (pe = null), _e !== null && Ln(_e) && (_e = null), ze !== null && Ln(ze) && (ze = null), pu.forEach(Hd), _u.forEach(Hd);
  }
  function Zn(t, l) {
    t.blockedOn === l && (t.blockedOn = null, gf || (gf = !0, c.unstable_scheduleCallback(
      c.unstable_NormalPriority,
      Xm
    )));
  }
  var Vn = null;
  function Bd(t) {
    Vn !== t && (Vn = t, c.unstable_scheduleCallback(
      c.unstable_NormalPriority,
      function() {
        Vn === t && (Vn = null);
        for (var l = 0; l < t.length; l += 3) {
          var e = t[l], a = t[l + 1], u = t[l + 2];
          if (typeof a != "function") {
            if (vf(a || e) === null)
              continue;
            break;
          }
          var n = we(e);
          n !== null && (t.splice(l, 3), l -= 3, mc(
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
  function Da(t) {
    function l(s) {
      return Zn(s, t);
    }
    pe !== null && Zn(pe, t), _e !== null && Zn(_e, t), ze !== null && Zn(ze, t), pu.forEach(l), _u.forEach(l);
    for (var e = 0; e < Te.length; e++) {
      var a = Te[e];
      a.blockedOn === t && (a.blockedOn = null);
    }
    for (; 0 < Te.length && (e = Te[0], e.blockedOn === null); )
      Cd(e), e.blockedOn === null && Te.shift();
    if (e = (t.ownerDocument || t).$$reactFormReplay, e != null)
      for (a = 0; a < e.length; a += 3) {
        var u = e[a], n = e[a + 1], i = u[tl] || null;
        if (typeof n == "function")
          i || Bd(e);
        else if (i) {
          var f = null;
          if (n && n.hasAttribute("formAction")) {
            if (u = n, i = n[tl] || null)
              f = i.formAction;
            else if (vf(u) !== null) continue;
          } else f = i.action;
          typeof f == "function" ? e[a + 1] = f : (e.splice(a, 3), a -= 3), Bd(e);
        }
      }
  }
  function jd() {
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
  function bf(t) {
    this._internalRoot = t;
  }
  Kn.prototype.render = bf.prototype.render = function(t) {
    var l = this._internalRoot;
    if (l === null) throw Error(o(409));
    var e = l.current, a = vl();
    Md(e, a, t, l, null, null);
  }, Kn.prototype.unmount = bf.prototype.unmount = function() {
    var t = this._internalRoot;
    if (t !== null) {
      this._internalRoot = null;
      var l = t.containerInfo;
      Md(t.current, 2, null, t, null, null), En(), l[Ke] = null;
    }
  };
  function Kn(t) {
    this._internalRoot = t;
  }
  Kn.prototype.unstable_scheduleHydration = function(t) {
    if (t) {
      var l = Vf();
      t = { blockedOn: null, target: t, priority: l };
      for (var e = 0; e < Te.length && l !== 0 && l < Te[e].priority; e++) ;
      Te.splice(e, 0, t), e === 0 && Cd(t);
    }
  };
  var xd = y.version;
  if (xd !== "19.2.9")
    throw Error(
      o(
        527,
        xd,
        "19.2.9"
      )
    );
  B.findDOMNode = function(t) {
    var l = t._reactInternals;
    if (l === void 0)
      throw typeof t.render == "function" ? Error(o(188)) : (t = Object.keys(t).join(","), Error(o(268, t)));
    return t = v(l), t = t !== null ? N(t) : null, t = t === null ? null : t.stateNode, t;
  };
  var Qm = {
    bundleType: 0,
    version: "19.2.9",
    rendererPackageName: "react-dom",
    currentDispatcherRef: T,
    reconcilerVersion: "19.2.9"
  };
  if (typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ < "u") {
    var Jn = __REACT_DEVTOOLS_GLOBAL_HOOK__;
    if (!Jn.isDisabled && Jn.supportsFiber)
      try {
        Na = Jn.inject(
          Qm
        ), fl = Jn;
      } catch {
      }
  }
  return Au.createRoot = function(t, l) {
    if (!p(t)) throw Error(o(299));
    var e = !1, a = "", u = Zs, n = Vs, i = Ks;
    return l != null && (l.unstable_strictMode === !0 && (e = !0), l.identifierPrefix !== void 0 && (a = l.identifierPrefix), l.onUncaughtError !== void 0 && (u = l.onUncaughtError), l.onCaughtError !== void 0 && (n = l.onCaughtError), l.onRecoverableError !== void 0 && (i = l.onRecoverableError)), l = Ad(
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
      jd
    ), t[Ke] = l.current, Ic(t), new bf(l);
  }, Au.hydrateRoot = function(t, l, e) {
    if (!p(t)) throw Error(o(299));
    var a = !1, u = "", n = Zs, i = Vs, f = Ks, s = null;
    return e != null && (e.unstable_strictMode === !0 && (a = !0), e.identifierPrefix !== void 0 && (u = e.identifierPrefix), e.onUncaughtError !== void 0 && (n = e.onUncaughtError), e.onCaughtError !== void 0 && (i = e.onCaughtError), e.onRecoverableError !== void 0 && (f = e.onRecoverableError), e.formState !== void 0 && (s = e.formState)), l = Ad(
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
      jd
    ), l.context = Ed(null), e = l.current, a = vl(), a = ci(a), u = fe(a), u.callback = null, oe(e, u, a), e = a, l.current.lanes = e, Ha(l, e), Bl(l), t[Ke] = l.current, Ic(t), new Kn(l);
  }, Au.version = "19.2.9", Au;
}
var Jd;
function Im() {
  if (Jd) return _f.exports;
  Jd = 1;
  function c() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(c);
      } catch (y) {
        console.error(y);
      }
  }
  return c(), _f.exports = Fm(), _f.exports;
}
var ry = Im();
function Ef(c) {
  return Array.isArray(c?.results) ? c.results : Array.isArray(c?.rows) ? c.rows : [];
}
function Pm(c) {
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
function $n(c) {
  return String(c?.encoding || "") === "arrow_ipc";
}
function th(c) {
  if (!c) return new Uint8Array();
  const y = c.payload;
  return y instanceof Uint8Array ? y : y instanceof ArrayBuffer ? new Uint8Array(y) : ArrayBuffer.isView(y) ? new Uint8Array(y.buffer, y.byteOffset, y.byteLength) : typeof y == "string" && c.payload_encoding === "base64" ? wd(y) : typeof c.payload_base64 == "string" ? wd(c.payload_base64) : new Uint8Array();
}
function wd(c) {
  const y = String(c || "");
  if (typeof atob == "function") {
    const h = atob(y), o = new Uint8Array(h.length);
    for (let p = 0; p < h.length; p += 1)
      o[p] = h.charCodeAt(p);
    return o;
  }
  if (typeof Buffer < "u")
    return new Uint8Array(Buffer.from(y, "base64"));
  throw new Error("base64 decoding is unavailable in this runtime");
}
let Mf = null;
async function lh() {
  return Mf || (Mf = ah()), Mf;
}
async function eh(c) {
  if (!$n(c))
    throw new Error(`dashboard frame ${c?.id || "unknown"} is ${c?.encoding || "unencoded"}, not arrow_ipc`);
  const y = th(c);
  return !y || y.byteLength === 0 ? { table: null, rows: [] } : (await lh())(y, c);
}
async function ah() {
  const c = "apache-arrow";
  let y;
  try {
    y = await uh(c);
  } catch (h) {
    const o = new Error(
      "ServiceRadar dashboard SDK could not load apache-arrow. Install apache-arrow as a dependency of your dashboard package, or call setArrowDecoder() to provide a custom decoder."
    );
    throw o.cause = h, o;
  }
  return (h) => {
    const o = y.tableFromIPC(h);
    return { table: o, rows: nh(o) };
  };
}
const uh = (c) => import(
  /* @vite-ignore */
  /* webpackIgnore: true */
  c
);
function nh(c) {
  if (!c || typeof c.numRows != "number") return [];
  const y = c.numRows, h = new Array(y), p = (c.schema?.fields || []).map((U) => U?.name).filter(Boolean);
  for (let U = 0; U < y; U += 1) {
    const D = c.get ? c.get(U) : null;
    if (!D) {
      h[U] = {};
      continue;
    }
    if (typeof D.toJSON == "function") {
      h[U] = D.toJSON();
      continue;
    }
    const C = {};
    for (const z of p) C[z] = D[z];
    h[U] = C;
  }
  return h;
}
function ih({ map: c, mapboxgl: y, createRoot: h, options: o = {} }) {
  let p = null, U = null, D = null;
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
    if (p) {
      if (D) {
        try {
          p.off?.("close", D);
        } catch {
        }
        D = null;
      }
      try {
        p.remove();
      } catch {
      }
      p = null;
    }
  }
  function N() {
    z(), v();
  }
  function R($) {
    if (!c || !y?.Popup) return;
    const P = Array.isArray($?.coordinates) ? $.coordinates : null, et = $?.content;
    if (p) {
      if (P && typeof p.setLngLat == "function") {
        const X = typeof p.getLngLat == "function" ? p.getLngLat() : null;
        (!X || X.lng !== P[0] || X.lat !== P[1]) && p.setLngLat(P);
      }
    } else {
      p = new y.Popup({
        closeOnClick: C.closeOnClick,
        closeButton: C.closeButton,
        offset: C.offset,
        className: C.className,
        anchor: C.anchor,
        maxWidth: C.maxWidth
      }), D = () => {
        if (z(), p) {
          try {
            p.off?.("close", D);
          } catch {
          }
          D = null, p = null;
        }
        o.onClose?.();
      }, p.on?.("close", D);
      const X = fh();
      typeof p.setDOMContent == "function" && p.setDOMContent(X), P && typeof p.setLngLat == "function" && p.setLngLat(P), typeof p.addTo == "function" && p.addTo(c), U = h(X);
    }
    U && U.render(oh(et, C));
  }
  function q() {
    return p !== null;
  }
  return { open: R, close: N, isOpen: q, get popup() {
    return p;
  } };
}
function ch(c, y = {}) {
  const h = In(), o = sh(), p = rh(), U = Q.useRef(y);
  U.current = y;
  const D = Q.useRef(null), C = Q.useRef(!1), z = Q.useCallback(() => {
    if (D.current) return D.current;
    if (!c) return null;
    const R = h?.mapboxgl;
    return R?.Popup ? (D.current = ih({
      map: c,
      mapboxgl: R,
      createRoot: U.current.createRoot || ry.createRoot,
      options: {
        ...U.current,
        wrapContent: (q) => Fn.createElement(
          yy,
          { host: o, api: p },
          typeof U.current.wrapContent == "function" ? U.current.wrapContent(q) : q
        )
      }
    }), D.current) : (C.current || (C.current = !0, console.warn("[serviceradar-sdk] useMapPopup requires libraries.mapboxgl.Popup; popup is a no-op")), null);
  }, [c, h, o, p]), v = Q.useCallback((R) => {
    z()?.open(R);
  }, [z]), N = Q.useCallback(() => {
    D.current?.close();
  }, []);
  return Q.useEffect(() => () => {
    D.current?.close(), D.current = null;
  }, [c]), Q.useMemo(() => ({
    open: v,
    close: N,
    get popup() {
      return D.current?.popup ?? null;
    },
    get isOpen() {
      return !!D.current?.isOpen();
    }
  }), [v, N]);
}
function fh() {
  return typeof document < "u" && typeof document.createElement == "function" ? document.createElement("div") : { nodeType: 1, children: [], appendChild() {
  } };
}
function oh(c, y) {
  return typeof y.wrapContent == "function" ? y.wrapContent(c) : c;
}
const dy = Q.createContext(null);
function yy({ host: c, api: y, lifecycle: h, children: o }) {
  const p = Q.useMemo(() => ({ host: c, api: y, lifecycle: h }), [c, y, h]);
  return Fn.createElement(dy.Provider, { value: p }, o);
}
function sh() {
  return Ve().host;
}
function rh() {
  return Ve().api;
}
function dh() {
  const { api: c } = Ve(), y = Q.useRef({ frames: [], digests: [] }), h = Q.useCallback((U) => {
    const D = Array.isArray(U) ? U : [], C = D.map(Pm), z = y.current;
    if (z.frames.length === D.length) {
      let N = !0;
      for (let R = 0; R < D.length; R += 1)
        if (z.digests[R] !== C[R]) {
          N = !1;
          break;
        }
      if (N) return z.frames;
    }
    const v = D.map((N, R) => {
      const q = z.digests.indexOf(C[R]);
      return q >= 0 ? z.frames[q] : N;
    });
    return y.current = { frames: v, digests: C }, v;
  }, []), [o, p] = Q.useState(() => h(Of(c)));
  return Q.useEffect(() => (p(h(Of(c))), c?.onFrameUpdate?.(({ frames: U }) => {
    const D = Array.isArray(U) ? U : Of(c), C = h(D);
    p((z) => z === C ? z : C);
  })), [c, h]), o;
}
function yh(c) {
  const y = dh(), h = String(c);
  return Q.useMemo(() => y.find((o) => String(o?.id) === h), [y, h]);
}
function wn(c, y) {
  const h = yh(c);
  return vh(h, y);
}
function my() {
  const { api: c } = Ve(), [y, h] = Q.useState(() => Df(c));
  return Q.useEffect(() => (h(Df(c)), c?.onThemeChange?.((o) => h(o || Df(c)))), [c]), y;
}
function mh() {
  const { host: c } = Ve();
  return c?.settings || c?.instance?.settings || {};
}
function hy() {
  const { host: c, api: y } = Ve();
  return Q.useMemo(() => typeof y?.mapbox == "function" ? y.mapbox() || {} : c?.mapbox || {}, [c, y]);
}
function In() {
  return Ve().api?.libraries || {};
}
function hh(c, y = {}) {
  return async function(o, p, U) {
    const D = !!y.waitForReady, C = y.signal;
    if (C?.aborted)
      return { destroy() {
      } };
    let z = null, v = !1, N = null, R = null;
    const q = D ? new Promise((V, lt) => {
      N = V, R = lt;
    }) : null;
    let $ = null, P = !1;
    function et() {
      if (!P) {
        P = !0;
        try {
          kd(z);
        } finally {
          z = null, $?.unmount?.();
        }
      }
    }
    const X = () => {
      v || (v = !0, N?.()), et();
    };
    C?.addEventListener?.("abort", X, { once: !0 });
    const k = D ? {
      onUncaughtError(V) {
        if (!v) {
          v = !0, R(V);
          return;
        }
        typeof reportError == "function" ? reportError(V) : console.error(V);
      }
    } : void 0;
    $ = ry.createRoot(o, k);
    const at = {
      ready(V) {
        if (v) {
          V && V !== z && kd(V);
          return;
        }
        v = !0, z = V || null, N?.();
      }
    };
    if ($.render(
      Fn.createElement(
        yy,
        { host: p, api: U, lifecycle: at },
        Fn.createElement(c, { host: p, api: U })
      )
    ), D)
      try {
        await q;
      } catch (V) {
        throw et(), V;
      } finally {
        C?.removeEventListener?.("abort", X);
      }
    else C?.aborted ? et() : C?.removeEventListener?.("abort", X);
    return {
      destroy: et
    };
  };
}
function Ve() {
  const c = Q.useContext(dy);
  if (!c) throw new Error("ServiceRadar dashboard hooks must be used inside DashboardProvider");
  return c;
}
function Of(c) {
  return Array.isArray(c?.frames?.()) ? [...c.frames()] : [];
}
function Df(c) {
  return c?.theme?.() || (c?.isDarkMode?.() ? "dark" : "light");
}
function kd(c) {
  c && (typeof c == "function" ? c() : typeof c.destroy == "function" && c.destroy());
}
const Wd = /* @__PURE__ */ new WeakMap(), kn = /* @__PURE__ */ new WeakMap(), vy = Object.freeze([]);
function vh(c, y) {
  const h = y?.decode || "auto", o = y?.shape || null, p = Array.isArray(y?.fallback) ? y.fallback : vy, U = Q.useMemo(() => c ? h === "arrow" ? kn.get(c) || p : h === "json" || !$n(c) ? Eu(c, Ef(c), o) : kn.get(c) || p : p, [c, h, o, p]), [D, C] = Q.useState(U);
  return Q.useEffect(() => {
    if (!c) {
      C(p);
      return;
    }
    if (h === "json" || h === "auto" && !$n(c)) {
      C(Eu(c, Ef(c), o));
      return;
    }
    if (!$n(c)) {
      C(Eu(c, Ef(c), o));
      return;
    }
    const z = kn.get(c);
    if (Array.isArray(z)) {
      C(Eu(c, z, o));
      return;
    }
    let v = !1;
    return eh(c).then(({ rows: N }) => {
      v || (kn.set(c, N), C(Eu(c, N, o)));
    }).catch(() => {
      v || C(p);
    }), () => {
      v = !0;
    };
  }, [c, h, o, p]), D;
}
function Eu(c, y, h) {
  const o = Array.isArray(y) ? y : vy;
  if (!h) return o;
  let p = Wd.get(c);
  p || (p = /* @__PURE__ */ new Map(), Wd.set(c, p));
  const U = p.get(h);
  if (U) return U;
  const D = o.map((C) => gh(C, h));
  return p.set(h, D), D;
}
function gh(c, y) {
  if (!c || typeof c != "object") return {};
  const h = {};
  for (const o of Object.keys(y)) {
    const p = y[o];
    typeof p == "function" ? h[o] = p(c) : typeof p == "string" ? h[o] = c[p] : h[o] = c[o];
  }
  return h;
}
const $d = Object.freeze({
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
}), bh = "pk.eyJ1Ijoic2VydmljZXJhZGFyIiwiYSI6ImNsb2NhbCJ9.local";
function Sh(c = {}) {
  const y = In(), h = hy(), o = my(), p = y.mapboxgl, U = gy(h.access_token || h.accessToken), D = Eh(U), C = Q.useRef(null), z = Q.useRef({ map: null, viewState: null }), v = Q.useRef(c);
  v.current = c;
  const N = Q.useRef(null);
  Q.useRef(!1);
  const [R, q] = Q.useState(!1), [$, P] = Q.useState(() => Rf(c.initialViewState)), et = Q.useCallback(() => {
    const X = [
      p ? null : "mapboxgl"
    ].filter(Boolean);
    if (X.length > 0)
      throw new Error(`useMapboxMap: missing host libraries (${X.join(", ")}). The host must inject mapboxgl.`);
  }, [p]);
  return Q.useEffect(() => {
  }, [D]), Q.useEffect(() => {
    const X = C.current;
    if (!X) return;
    et();
    const k = Rf(v.current.initialViewState), at = Id(v.current.style, h, o, { hasAccessToken: D }), V = ty(at);
    V && Pd(p, { accessToken: U, hasMapboxToken: D, styleNeedsMapboxToken: V }), N.current = ly(at);
    const lt = new p.Map({
      container: X,
      style: at,
      center: k.center,
      zoom: k.zoom,
      bearing: k.bearing,
      pitch: k.pitch,
      ...v.current.mapOptions
    });
    z.current = { map: lt, viewState: k };
    const Xt = () => q(!0);
    lt.on("load", Xt);
    const zt = Math.max(0, Number(v.current.viewportThrottleMs) || 0), W = () => {
      if (!z.current.map) return;
      const kt = z.current.map.getCenter(), gl = {
        center: [kt.lng, kt.lat],
        zoom: z.current.map.getZoom(),
        bearing: z.current.map.getBearing(),
        pitch: z.current.map.getPitch()
      };
      z.current.viewState = gl, P(gl), v.current.onViewStateChange?.(gl);
    }, Dt = zt > 0 ? Mh(W, zt) : W;
    return lt.on("moveend", Dt), lt.on("zoomend", Dt), () => {
      try {
        lt.off("load", Xt), lt.off("moveend", Dt), lt.off("zoomend", Dt), Dt.cancel?.(), lt.remove();
      } catch {
      }
      z.current = { map: null, viewState: null }, N.current = null, q(!1);
    };
  }, [p, et]), Q.useEffect(() => {
    const X = z.current;
    if (!X.map || !R) return;
    const k = Id(c.style, h, o, { hasAccessToken: D }), at = ty(k);
    at && Pd(p, { accessToken: U, hasMapboxToken: D, styleNeedsMapboxToken: at });
    const V = ly(k);
    N.current !== V && (X.map.setStyle(k, { diff: !0 }), N.current = V);
  }, [c.style, h, o, R, D, U, p]), Q.useMemo(() => ({
    containerRef: C,
    ready: R,
    viewState: $,
    get map() {
      return z.current.map;
    },
    flyTo(X) {
      const k = z.current;
      if (!k.map || !X) return;
      const at = Rf(X, k.viewState || X);
      k.map.flyTo({
        center: at.center,
        zoom: at.zoom,
        bearing: at.bearing,
        pitch: at.pitch,
        ...X.options
      });
    }
  }), [R, $]);
}
function ph(c = {}) {
  const h = In().MapboxOverlay, o = Sh(c), p = o.map, U = c.interleaved === !0, D = Q.useRef(null), [C, z] = Q.useState(0);
  return Q.useEffect(() => {
    if (!p) return;
    if (!h)
      throw new Error("useDeckMap: missing host libraries (MapboxOverlay). The host must inject @deck.gl/mapbox.");
    const v = new h({
      interleaved: U,
      layers: []
    });
    return p.addControl(v), D.current = v, z((N) => N + 1), () => {
      try {
        p.removeControl?.(v);
      } catch {
      }
      D.current = null, z((N) => N + 1);
    };
  }, [p, h, U]), Q.useMemo(() => ({
    containerRef: o.containerRef,
    ready: o.ready && !!D.current,
    viewState: o.viewState,
    get map() {
      return o.map;
    },
    get overlay() {
      return D.current;
    },
    flyTo: o.flyTo
  }), [o, C]);
}
function _h(c, y) {
  const h = In(), o = Q.useRef(/* @__PURE__ */ new Map()), p = Q.useRef(/* @__PURE__ */ new Map()), U = Q.useMemo(() => {
    if (!y) return [];
    const D = Ah(y), C = /* @__PURE__ */ new Map();
    for (const z of D) {
      const v = z.id, N = h[z.kind];
      if (!N)
        throw new Error(`useDeckLayers: missing host library ${z.kind} for layer "${v}"`);
      const R = o.current.get(v);
      if (R && R.kind === z.kind && R.data === z.data && R.accessors === z.accessors && R.visualProps === z.visualProps && R.constructorRef === N) {
        C.set(v, R);
        continue;
      }
      const $ = Oh(p, v, z.events), P = new N({
        id: v,
        data: z.data,
        ...Uf(z.accessors),
        ...Uf(z.visualProps),
        ...Uf($)
      });
      C.set(v, {
        kind: z.kind,
        data: z.data,
        accessors: z.accessors,
        visualProps: z.visualProps,
        constructorRef: N,
        layer: P
      });
    }
    return o.current = C, Array.from(C.values()).map((z) => z.layer);
  }, [y, h]);
  return Q.useEffect(() => {
    const D = c?.overlay;
    D && D.setProps({ layers: U });
  }, [c, U]), Q.useEffect(() => () => {
    o.current.clear(), p.current.clear();
  }, []), U;
}
function Fd(c, y) {
  return { id: c, kind: "ScatterplotLayer", ...y };
}
function zh(c, y) {
  return { id: c, kind: "PolygonLayer", ...y };
}
function Th(c, y) {
  return { id: c, kind: "PathLayer", ...y };
}
function Ah(c) {
  return Array.isArray(c) ? c.filter((y) => y && y.id && y.kind) : c && typeof c == "object" ? Object.entries(c).filter(([y, h]) => y && h && h.kind).map(([y, h]) => ({ id: y, ...h })) : [];
}
function Uf(c) {
  return !c || typeof c != "object" ? {} : c;
}
function Rf(c, y) {
  const h = y || { center: [-95, 40], zoom: 3, bearing: 0, pitch: 0 };
  return c ? {
    center: Array.isArray(c.center) && c.center.length === 2 ? [Number(c.center[0]), Number(c.center[1])] : h.center,
    zoom: Number.isFinite(c.zoom) ? c.zoom : h.zoom,
    bearing: Number.isFinite(c.bearing) ? c.bearing : h.bearing,
    pitch: Number.isFinite(c.pitch) ? c.pitch : h.pitch
  } : { ...h };
}
function Id(c, y, h, o = {}) {
  if (Ua(c)) return Ou(c);
  if (typeof c == "string" && c.trim()) return Mu(c, h, o);
  if (Ua(y?.style)) return Ou(y.style);
  if (y?.style && typeof y.style == "string") return Mu(y.style, h, o);
  if (y?.styles && typeof y.styles == "object") {
    const U = y.styles[h] || y.styles.default;
    if (Ua(U)) return Ou(U);
    if (typeof U == "string" && U.trim()) return Mu(U, h, o);
  }
  const p = h === "dark" ? y?.style_dark || y?.styleDark : y?.style_light || y?.styleLight;
  return Ua(p) ? Ou(p) : typeof p == "string" && p.trim() ? Mu(p, h, o) : Mu(h === "dark" ? "mapbox://styles/mapbox/dark-v11" : "mapbox://styles/mapbox/light-v11", h, o);
}
function Mu(c, y, h) {
  return !h.hasAccessToken && /^mapbox:\/\//.test(String(c || "")) ? Ou(y === "dark" ? $d.dark : $d.light) : c;
}
function gy(c) {
  return String(c || "").trim();
}
function Eh(c) {
  return /^pk\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(gy(c));
}
function Pd(c, { accessToken: y, hasMapboxToken: h, styleNeedsMapboxToken: o }) {
  const p = h ? y : bh;
  c.accessToken !== p && (c.accessToken = p);
}
function ty(c) {
  return typeof c == "string" ? /^mapbox:\/\//.test(c) : Ua(c) ? /(?:mapbox:\/\/|api\.mapbox\.com|tiles\.mapbox\.com)/.test(JSON.stringify(c)) : !1;
}
function ly(c) {
  return typeof c == "string" ? `url:${c}` : Ua(c) ? `json:${JSON.stringify(c)}` : String(c || "");
}
function Ua(c) {
  return c && typeof c == "object" && !Array.isArray(c);
}
function Ou(c) {
  return JSON.parse(JSON.stringify(c));
}
function Mh(c, y) {
  let h = null, o = null;
  function p(...U) {
    if (h != null) {
      o = U;
      return;
    }
    c.apply(null, U), h = setTimeout(() => {
      if (h = null, o) {
        const D = o;
        o = null, c.apply(null, D);
      }
    }, y);
  }
  return p.cancel = () => {
    h != null && clearTimeout(h), h = null, o = null;
  }, p;
}
function Oh(c, y, h) {
  if (!h || typeof h != "object") return {};
  let o = c.current.get(y);
  o || (o = { handlers: {}, wrappers: {} }, c.current.set(y, o));
  const p = {};
  for (const U of Object.keys(h))
    o.handlers[U] = h[U], o.wrappers[U] || (o.wrappers[U] = (...D) => o.handlers[U]?.(...D)), p[U] = o.wrappers[U];
  return p;
}
const Dh = 37.7749, Uh = -122.4194, Rh = 15, Nh = 20, ey = 6371e3, ay = 48;
function Ch(c) {
  return !c || typeof c != "object" ? {} : c.tags && typeof c.tags == "object" ? c.tags : c.attributes && typeof c.attributes == "object" ? c.attributes : c.metadata && typeof c.metadata == "object" ? c.metadata : {};
}
function Yt(c, y, h) {
  if (c && c[y] !== void 0 && c[y] !== null && c[y] !== "") return c[y];
  const o = Ch(c);
  return o[y] !== void 0 && o[y] !== null && o[y] !== "" ? o[y] : h;
}
function Ft(c) {
  if (c == null || c === "") return null;
  const y = Number(c);
  return Number.isFinite(y) ? y : null;
}
function Nf(c, y) {
  if (c == null || c === "") return y;
  if (typeof c == "boolean") return c;
  const h = Number(c);
  if (Number.isFinite(h)) return h > 0;
  const o = String(c).trim().toLowerCase();
  return o === "true" || o === "yes" || o === "ok" ? !0 : o === "false" || o === "no" ? !1 : y;
}
function Pn(c) {
  if (!c) return 0;
  const y = Date.parse(String(c));
  return Number.isFinite(y) ? y : 0;
}
function uy(c) {
  const y = Pn(c);
  return y ? new Date(y).toLocaleString() : "Unknown";
}
function Hh(c, y, h) {
  const o = c * Math.PI / 180, p = Math.max(0.01, Math.cos(o)), U = [];
  for (let D = 0; D <= ay; D += 1) {
    const C = D / ay * Math.PI * 2, z = h * Math.sin(C) / ey * (180 / Math.PI), v = h * Math.cos(C) / (ey * p) * (180 / Math.PI);
    U.push([y + v, c + z]);
  }
  return U;
}
function Bh(c, y) {
  if (!c || typeof c != "object") return null;
  const h = String(c.id || `zone-${y + 1}`), o = String(c.name || h), p = Array.isArray(c.pet_ids) ? c.pet_ids.map((z) => String(z)) : null;
  if (Array.isArray(c.polygon) && c.polygon.length >= 3) {
    const z = c.polygon.map((v) => Array.isArray(v) && v.length >= 2 ? [Ft(v[0]), Ft(v[1])] : null).filter((v) => v && v[0] !== null && v[1] !== null);
    if (z.length >= 3) {
      const v = z[0], N = z[z.length - 1];
      return (v[0] !== N[0] || v[1] !== N[1]) && z.push([v[0], v[1]]), { id: h, name: o, petIds: p, ring: z, kind: "polygon" };
    }
  }
  const U = Ft(c.center_lat), D = Ft(c.center_lon), C = Ft(c.radius_m);
  return U !== null && D !== null && C !== null && C > 0 ? {
    id: h,
    name: o,
    petIds: p,
    ring: Hh(U, D, C),
    kind: "circle",
    radiusM: C
  } : null;
}
function jh(c) {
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
  return y.map(Bh).filter(Boolean);
}
function ny(c, y) {
  const h = /* @__PURE__ */ new Map();
  for (const o of c) {
    const p = Yt(o, y, null);
    if (!p) continue;
    const U = String(p), D = Pn(o.timestamp), C = Ft(o.value);
    if (C === null) continue;
    const z = h.get(U);
    (!z || D >= z.ts) && h.set(U, { value: C, ts: D });
  }
  return h;
}
function xh(c, y, h, o) {
  const p = ny(y, "pet_id"), U = ny(h, "pet_id"), D = /* @__PURE__ */ new Map();
  for (const N of c) {
    const R = String(Yt(N, "pet_id", Yt(N, "pet_name", "unknown-pet"))), q = Ft(Yt(N, "latitude", null)), $ = Ft(Yt(N, "longitude", null));
    if (q === null || $ === null) continue;
    const P = Pn(N.timestamp), et = Nf(N.value, !0), X = Nf(Yt(N, "lost_mode", 0), !1), k = Ft(Yt(N, "distance_outside_zone_m", 0)) || 0, at = Ft(Yt(N, "error_radius_m", null)), V = {
      pet_id: R,
      pet_name: String(Yt(N, "pet_name", R)),
      household_id: String(Yt(N, "household_id", "")),
      area_name: String(Yt(N, "area_name", "Unknown")),
      zone_name: String(Yt(N, "zone_name", "Default")),
      activity_type: String(Yt(N, "activity_type", "UNKNOWN")),
      connection_type: String(Yt(N, "connection_type", "UNKNOWN")),
      in_allowed_zone: et,
      lost_mode: X,
      distance_outside_zone_m: k,
      error_radius_m: at,
      latitude: q,
      longitude: $,
      timestamp: N.timestamp || "",
      ts: P
    };
    D.has(R) || D.set(R, []), D.get(R).push(V);
  }
  const C = [], z = [];
  for (const [N, R] of D.entries()) {
    R.sort((k, at) => k.ts - at.ts);
    const q = R[R.length - 1], $ = p.has(N) ? p.get(N).value : null, P = U.has(N) ? U.get(N).value : null, et = $ !== null && $ <= o;
    let X = "ok";
    q.lost_mode ? X = "lost" : q.in_allowed_zone ? et && (X = "low_battery") : X = "breach", C.push({
      ...q,
      battery_percent: $,
      daily_steps: P,
      low_battery: et,
      status: X
    }), R.length >= 2 && z.push({
      pet_id: N,
      pet_name: q.pet_name,
      status: X,
      path: R.map((k) => [k.longitude, k.latitude])
    });
  }
  const v = { lost: 0, breach: 1, low_battery: 2, ok: 3 };
  return C.sort((N, R) => {
    const q = (v[N.status] ?? 9) - (v[R.status] ?? 9);
    return q !== 0 ? q : N.pet_name.localeCompare(R.pet_name);
  }), { pets: C, trails: z };
}
function qh(c) {
  const y = /* @__PURE__ */ new Map();
  for (const h of c) {
    const o = String(Yt(h, "base_id", Yt(h, "base_name", "base"))), p = Ft(Yt(h, "latitude", null)), U = Ft(Yt(h, "longitude", null));
    if (p === null || U === null) continue;
    const D = Pn(h.timestamp), C = y.get(o);
    (!C || D >= C.ts) && y.set(o, {
      base_id: o,
      base_name: String(Yt(h, "base_name", o)),
      household_id: String(Yt(h, "household_id", "")),
      online: Nf(h.value, !1),
      latitude: p,
      longitude: U,
      timestamp: h.timestamp || "",
      ts: D
    });
  }
  return Array.from(y.values());
}
function Yh(c) {
  return c === "lost" || c === "breach" ? [220, 38, 38, 240] : c === "low_battery" ? [217, 119, 6, 240] : [16, 185, 129, 240];
}
function Gh(c) {
  return c === "lost" || c === "breach" ? [239, 68, 68, 200] : c === "low_battery" ? [245, 158, 11, 185] : [52, 211, 153, 180];
}
function Xh(c) {
  return c === "lost" ? { label: "Lost Mode", bg: "rgba(220, 38, 38, 0.18)", fg: "#fca5a5", border: "rgba(220, 38, 38, 0.55)" } : c === "breach" ? { label: "Geofence Breach", bg: "rgba(220, 38, 38, 0.16)", fg: "#fca5a5", border: "rgba(220, 38, 38, 0.5)" } : c === "low_battery" ? { label: "Low Battery", bg: "rgba(217, 119, 6, 0.18)", fg: "#fcd34d", border: "rgba(217, 119, 6, 0.5)" } : { label: "Inside Zone", bg: "rgba(16, 185, 129, 0.16)", fg: "#6ee7b7", border: "rgba(16, 185, 129, 0.45)" };
}
function iy(c) {
  return c === "lost" || c === "breach" ? { label: c === "lost" ? "Lost Mode" : "Geofence Breach", bg: "#fee2e2", fg: "#991b1b", border: "#fca5a5" } : c === "low_battery" ? { label: "Low Battery", bg: "#fef3c7", fg: "#92400e", border: "#fcd34d" } : { label: "Inside Zone", bg: "#d1fae5", fg: "#065f46", border: "#6ee7b7" };
}
function Qh() {
  const c = wn("pet_locations", { decode: "auto" }), y = wn("pet_battery", { decode: "auto" }), h = wn("pet_steps", { decode: "auto" }), o = wn("base_stations", { decode: "auto" }), p = mh() || {}, U = hy() || {}, D = my() === "dark", [C, z] = Q.useState(!0), [v, N] = Q.useState(null), R = Ft(p.low_battery_warn_pct) ?? Nh, q = Ft(p.default_center_lat) ?? Dh, $ = Ft(p.default_center_lon) ?? Uh, P = Ft(p.default_zoom) ?? Rh, et = Q.useMemo(() => jh(p.allowed_zones), [p.allowed_zones]), { pets: X, trails: k } = Q.useMemo(
    () => xh(c, y, h, R),
    [c, y, h, R]
  ), at = Q.useMemo(() => qh(o), [o]), V = Q.useMemo(
    () => X.filter((H) => H.status === "breach" || H.status === "lost"),
    [X]
  ), lt = Q.useMemo(() => {
    const H = V.length > 0;
    return et.map((st) => {
      const T = H && V.some((B) => st.petIds && st.petIds.length > 0 ? st.petIds.includes(B.pet_id) : B.zone_name === st.name || B.zone_name === "Default");
      return { ...st, breached: T };
    });
  }, [et, V]), Xt = Q.useMemo(() => X.length > 0 ? [X[0].longitude, X[0].latitude] : at.length > 0 ? [at[0].longitude, at[0].latitude] : [$, q], [X, at, $, q]), zt = ph({
    initialViewState: {
      center: Xt,
      zoom: P,
      bearing: 0,
      pitch: 0
    },
    viewportThrottleMs: 120
  }), W = ch(zt.map, {
    closeOnClick: !1,
    offset: 14,
    onClose: () => N(null)
  }), Dt = Q.useCallback((H) => {
    const st = H?.object;
    st && N({ kind: "pet", item: st });
  }, []), kt = Q.useCallback((H) => {
    const st = H?.object;
    st && N({ kind: "base", item: st });
  }, []);
  _h(zt, {
    allowed_zones: zh("tryfi-allowed-zones", {
      data: C ? lt : [],
      accessors: {
        getPolygon: (H) => H.ring,
        getFillColor: (H) => H.breached ? [239, 68, 68, 42] : [16, 185, 129, 36],
        getLineColor: (H) => H.breached ? [220, 38, 38, 220] : [16, 185, 129, 210],
        getLineWidth: 2
      },
      visualProps: {
        pickable: !1,
        filled: !0,
        stroked: !0,
        lineWidthUnits: "pixels",
        updateTriggers: {
          getFillColor: [V.length],
          getLineColor: [V.length]
        }
      }
    }),
    pet_trails: Th("tryfi-pet-trails", {
      data: k,
      accessors: {
        getPath: (H) => H.path,
        getColor: (H) => Gh(H.status),
        getWidth: 3
      },
      visualProps: {
        pickable: !1,
        widthUnits: "pixels",
        capRounded: !0,
        jointRounded: !0
      }
    }),
    base_stations: Fd("tryfi-base-stations", {
      data: at,
      accessors: {
        getPosition: (H) => [H.longitude, H.latitude],
        getRadius: 7,
        getFillColor: (H) => H.online ? [56, 189, 248, 235] : [100, 116, 139, 220],
        getLineColor: D ? [15, 23, 42, 255] : [255, 255, 255, 255]
      },
      visualProps: {
        pickable: !0,
        radiusUnits: "pixels",
        filled: !0,
        stroked: !0,
        lineWidthUnits: "pixels",
        getLineWidth: 2,
        updateTriggers: { getLineColor: [D] }
      },
      events: { onClick: kt }
    }),
    pet_markers: Fd("tryfi-pet-markers", {
      data: X,
      accessors: {
        getPosition: (H) => [H.longitude, H.latitude],
        getRadius: (H) => H.status === "lost" || H.status === "breach" ? 11 : 9,
        getFillColor: (H) => Yh(H.status),
        getLineColor: D ? [15, 23, 42, 255] : [255, 255, 255, 255]
      },
      visualProps: {
        pickable: !0,
        radiusUnits: "pixels",
        filled: !0,
        stroked: !0,
        lineWidthUnits: "pixels",
        getLineWidth: 2.5,
        updateTriggers: { getLineColor: [D] }
      },
      events: { onClick: Dt }
    })
  }), Q.useEffect(() => {
    if (!v) {
      W.close();
      return;
    }
    if (v.kind === "base") {
      const T = v.item;
      W.open({
        coordinates: [T.longitude, T.latitude],
        content: /* @__PURE__ */ J.jsxs("div", { style: { minWidth: 190, fontSize: 12, lineHeight: 1.45, color: "#0f172a" }, children: [
          /* @__PURE__ */ J.jsx("div", { style: { fontWeight: 700, fontSize: 13 }, children: T.base_name }),
          /* @__PURE__ */ J.jsxs("div", { style: { marginTop: 4 }, children: [
            "Status: ",
            /* @__PURE__ */ J.jsx("strong", { children: T.online ? "Online" : "Offline" })
          ] }),
          /* @__PURE__ */ J.jsxs("div", { style: { color: "#475569", marginTop: 4 }, children: [
            "Last report: ",
            uy(T.timestamp)
          ] })
        ] })
      });
      return;
    }
    const H = v.item, st = iy(H.status);
    W.open({
      coordinates: [H.longitude, H.latitude],
      content: /* @__PURE__ */ J.jsxs("div", { style: { minWidth: 220, fontSize: 12, lineHeight: 1.45, color: "#0f172a" }, children: [
        /* @__PURE__ */ J.jsxs("div", { style: { display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8 }, children: [
          /* @__PURE__ */ J.jsx("strong", { style: { fontSize: 13 }, children: H.pet_name }),
          /* @__PURE__ */ J.jsx(
            "span",
            {
              style: {
                fontSize: 10,
                fontWeight: 600,
                padding: "2px 6px",
                borderRadius: 999,
                background: st.bg,
                color: st.fg,
                border: `1px solid ${st.border}`
              },
              children: st.label
            }
          )
        ] }),
        /* @__PURE__ */ J.jsxs("div", { style: { marginTop: 6, display: "grid", gridTemplateColumns: "1fr 1fr", gap: 4 }, children: [
          /* @__PURE__ */ J.jsxs("div", { children: [
            "Battery: ",
            /* @__PURE__ */ J.jsx("strong", { children: H.battery_percent !== null ? `${Math.round(H.battery_percent)}%` : "N/A" })
          ] }),
          /* @__PURE__ */ J.jsxs("div", { children: [
            "Steps: ",
            /* @__PURE__ */ J.jsx("strong", { children: H.daily_steps !== null ? Math.round(H.daily_steps).toLocaleString() : "N/A" })
          ] }),
          /* @__PURE__ */ J.jsxs("div", { children: [
            "Activity: ",
            /* @__PURE__ */ J.jsx("strong", { children: H.activity_type })
          ] }),
          /* @__PURE__ */ J.jsxs("div", { children: [
            "Link: ",
            /* @__PURE__ */ J.jsx("strong", { children: H.connection_type })
          ] })
        ] }),
        H.distance_outside_zone_m > 0 ? /* @__PURE__ */ J.jsxs("div", { style: { marginTop: 4, color: "#991b1b", fontWeight: 600 }, children: [
          "Outside zone by ",
          Math.round(H.distance_outside_zone_m),
          " m"
        ] }) : null,
        /* @__PURE__ */ J.jsxs("div", { style: { marginTop: 4, color: "#334155" }, children: [
          "Area: ",
          H.area_name,
          " (",
          H.zone_name,
          ")"
        ] }),
        /* @__PURE__ */ J.jsxs("div", { style: { marginTop: 2, color: "#64748b", fontSize: 11 }, children: [
          "Last report: ",
          uy(H.timestamp)
        ] })
      ] })
    });
  }, [v, W]);
  const gl = Q.useCallback((H) => {
    N({ kind: "pet", item: H }), zt.flyTo({ center: [H.longitude, H.latitude], zoom: Math.max(P, 15) });
  }, [zt, P]), gt = D ? {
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
  }, Wt = !!(U && U.access_token), jl = at.filter((H) => H.online).length;
  return /* @__PURE__ */ J.jsxs(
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
        /* @__PURE__ */ J.jsx("div", { ref: zt.containerRef, style: { position: "absolute", inset: 0 } }),
        Wt ? null : /* @__PURE__ */ J.jsx(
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
        /* @__PURE__ */ J.jsxs(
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
              /* @__PURE__ */ J.jsxs("div", { style: { display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8 }, children: [
                /* @__PURE__ */ J.jsxs("div", { children: [
                  /* @__PURE__ */ J.jsx("h1", { style: { margin: 0, fontSize: 14, fontWeight: 700 }, children: "TryFi Pet Map & Geofences" }),
                  /* @__PURE__ */ J.jsxs("div", { style: { fontSize: 11, color: gt.muted, marginTop: 2 }, children: [
                    X.length,
                    " pets, ",
                    jl,
                    "/",
                    at.length,
                    " bases online"
                  ] })
                ] }),
                /* @__PURE__ */ J.jsx(
                  "button",
                  {
                    type: "button",
                    onClick: () => z((H) => !H),
                    style: {
                      padding: "4px 8px",
                      fontSize: 11,
                      fontWeight: 600,
                      borderRadius: 6,
                      border: `1px solid ${gt.border}`,
                      background: C ? "rgba(16, 185, 129, 0.18)" : "transparent",
                      color: gt.text,
                      cursor: "pointer"
                    },
                    children: C ? "Hide Zones" : "Show Zones"
                  }
                )
              ] }),
              V.length > 0 ? /* @__PURE__ */ J.jsxs(
                "div",
                {
                  role: "alert",
                  style: {
                    padding: "8px 10px",
                    borderRadius: 8,
                    background: D ? "rgba(127, 29, 29, 0.55)" : "#fee2e2",
                    border: "1px solid rgba(220, 38, 38, 0.55)",
                    color: D ? "#fecaca" : "#991b1b",
                    fontSize: 12
                  },
                  children: [
                    /* @__PURE__ */ J.jsx("strong", { children: "Active Alert:" }),
                    " ",
                    V.map((H) => H.status === "lost" ? `${H.pet_name} (Lost Mode)` : `${H.pet_name} (${Math.round(H.distance_outside_zone_m)} m outside zone)`).join(", ")
                  ]
                }
              ) : null,
              /* @__PURE__ */ J.jsxs("div", { style: { display: "flex", flexDirection: "column", gap: 8 }, children: [
                X.length === 0 ? /* @__PURE__ */ J.jsx("div", { style: { fontSize: 12, color: gt.muted, padding: "8px 0" }, children: "No pet collar telemetry received in the selected window." }) : null,
                X.map((H) => {
                  const st = D ? Xh(H.status) : iy(H.status), T = v?.kind === "pet" && v?.item?.pet_id === H.pet_id;
                  return /* @__PURE__ */ J.jsxs(
                    "button",
                    {
                      type: "button",
                      onClick: () => gl(H),
                      style: {
                        textAlign: "left",
                        width: "100%",
                        padding: "9px 10px",
                        borderRadius: 8,
                        border: T ? "1px solid #38bdf8" : `1px solid ${gt.border}`,
                        background: gt.card,
                        color: gt.text,
                        cursor: "pointer"
                      },
                      children: [
                        /* @__PURE__ */ J.jsxs("div", { style: { display: "flex", alignItems: "center", justifyContent: "space-between", gap: 6 }, children: [
                          /* @__PURE__ */ J.jsx("span", { style: { fontWeight: 700, fontSize: 13 }, children: H.pet_name }),
                          /* @__PURE__ */ J.jsx(
                            "span",
                            {
                              style: {
                                fontSize: 10,
                                fontWeight: 600,
                                padding: "2px 6px",
                                borderRadius: 999,
                                background: st.bg,
                                color: st.fg,
                                border: `1px solid ${st.border}`
                              },
                              children: st.label
                            }
                          )
                        ] }),
                        /* @__PURE__ */ J.jsxs(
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
                              /* @__PURE__ */ J.jsxs("span", { children: [
                                "Bat: ",
                                H.battery_percent !== null ? `${Math.round(H.battery_percent)}%` : "N/A"
                              ] }),
                              /* @__PURE__ */ J.jsxs("span", { children: [
                                "Steps: ",
                                H.daily_steps !== null ? Math.round(H.daily_steps).toLocaleString() : "N/A"
                              ] }),
                              /* @__PURE__ */ J.jsx("span", { children: H.area_name })
                            ]
                          }
                        ),
                        H.distance_outside_zone_m > 0 ? /* @__PURE__ */ J.jsxs("div", { style: { marginTop: 4, fontSize: 11, fontWeight: 600, color: D ? "#fca5a5" : "#991b1b" }, children: [
                          Math.round(H.distance_outside_zone_m),
                          " m outside allowed zone"
                        ] }) : null
                      ]
                    },
                    H.pet_id
                  );
                })
              ] }),
              /* @__PURE__ */ J.jsxs("div", { style: { fontSize: 11, color: gt.muted, borderTop: `1px solid ${gt.border}`, paddingTop: 8 }, children: [
                et.length,
                " configured geofence zone",
                et.length === 1 ? "" : "s",
                ". Click a pet or base to inspect details."
              ] })
            ]
          }
        )
      ]
    }
  );
}
const by = hh(Qh, { waitForReady: !0 }), Bf = /* @__PURE__ */ new Map(), cy = /* @__PURE__ */ new WeakMap(), Wn = /* @__PURE__ */ new WeakMap(), fy = /* @__PURE__ */ new WeakMap(), oy = /* @__PURE__ */ new Set();
Bf.set("__bundle__", "");
function Lh() {
  for (const c of Bf.values())
    if (c) return !0;
  return !1;
}
function Zh() {
  const c = [];
  for (const y of Bf.values())
    y && c.push(y);
  return c.join(`
`);
}
function Cf(c) {
  if (c) {
    if (typeof c.remove == "function") {
      c.remove();
      return;
    }
    c.parentNode?.removeChild?.(c);
  }
}
function Vh(c) {
  if (c?.children)
    for (const y of Array.from(c.children))
      (y?.hasAttribute?.("data-sr-dashboard-styles") || y?.hasAttribute?.("data-sr-dashboard-mount")) && Cf(y);
}
function sy(c) {
  typeof c == "function" ? c() : c?.destroy?.();
}
function Sy(c) {
  if (typeof c != "function") return c;
  const y = cy.get(c);
  if (y) return y;
  const h = function(p, U, D) {
    if (!p || typeof p.ownerDocument?.createElement != "function")
      return c(p, U, D);
    const C = Wn.get(p);
    C && C.destroy(), Vh(p);
    const z = /* @__PURE__ */ Symbol("sr-dashboard-mount");
    fy.set(p, z);
    const v = p.ownerDocument, N = Lh();
    let R = null, q = null, $ = p;
    N && (R = v.createElement("style"), R.setAttribute("data-sr-dashboard-styles", "true"), R.textContent = Zh(), p.appendChild(R), q = v.createElement("div"), q.setAttribute("data-sr-dashboard-mount", "true"), q.style && (q.style.cssText = "width:100%;height:100%;min-height:inherit"), p.appendChild(q), $ = q);
    const P = { root: p, styleEl: R };
    oy.add(P);
    let et = !1, X = !1;
    const k = () => {
      oy.delete(P), Cf(q), Cf(P.styleEl), P.styleEl = null, R = null, q = null;
    }, at = (lt) => {
      if (fy.get(p) !== z) {
        try {
          sy(lt);
        } finally {
          k();
        }
        return { destroy() {
        } };
      }
      et = !0;
      const Xt = () => {
        if (!X) {
          X = !0, Wn.get(p) === zt && Wn.delete(p);
          try {
            sy(lt);
          } finally {
            k();
          }
        }
      }, zt = lt && typeof lt == "object" ? { ...lt, destroy: Xt } : { destroy: Xt };
      return Wn.set(p, zt), zt;
    }, V = (lt) => {
      throw et || k(), lt;
    };
    try {
      const lt = c($, U, D);
      return lt && typeof lt.then == "function" ? lt.then(at, V) : at(lt);
    } catch (lt) {
      V(lt);
    }
  };
  return cy.set(c, h), h;
}
const Kh = Sy(by), Jh = Sy(by);
export {
  Jh as default,
  Kh as mountDashboard
};

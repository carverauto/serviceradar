function Bm(f) {
  return f && f.__esModule && Object.prototype.hasOwnProperty.call(f, "default") ? f.default : f;
}
var pf = { exports: {} }, Au = {};
var Gd;
function qm() {
  if (Gd) return Au;
  Gd = 1;
  var f = /* @__PURE__ */ Symbol.for("react.transitional.element"), r = /* @__PURE__ */ Symbol.for("react.fragment");
  function T(s, A, D) {
    var G = null;
    if (D !== void 0 && (G = "" + D), A.key !== void 0 && (G = "" + A.key), "key" in A) {
      D = {};
      for (var Y in A)
        Y !== "key" && (D[Y] = A[Y]);
    } else D = A;
    return A = D.ref, {
      $$typeof: f,
      type: s,
      key: G,
      ref: A !== void 0 ? A : null,
      props: D
    };
  }
  return Au.Fragment = r, Au.jsx = T, Au.jsxs = T, Au;
}
var Zd;
function Ym() {
  return Zd || (Zd = 1, pf.exports = qm()), pf.exports;
}
var U = Ym(), Tf = { exports: {} }, w = {};
var Ld;
function Qm() {
  if (Ld) return w;
  Ld = 1;
  var f = /* @__PURE__ */ Symbol.for("react.transitional.element"), r = /* @__PURE__ */ Symbol.for("react.portal"), T = /* @__PURE__ */ Symbol.for("react.fragment"), s = /* @__PURE__ */ Symbol.for("react.strict_mode"), A = /* @__PURE__ */ Symbol.for("react.profiler"), D = /* @__PURE__ */ Symbol.for("react.consumer"), G = /* @__PURE__ */ Symbol.for("react.context"), Y = /* @__PURE__ */ Symbol.for("react.forward_ref"), z = /* @__PURE__ */ Symbol.for("react.suspense"), b = /* @__PURE__ */ Symbol.for("react.memo"), B = /* @__PURE__ */ Symbol.for("react.lazy"), j = /* @__PURE__ */ Symbol.for("react.activity"), q = Symbol.iterator;
  function ct(y) {
    return y === null || typeof y != "object" ? null : (y = q && y[q] || y["@@iterator"], typeof y == "function" ? y : null);
  }
  var ht = {
    isMounted: function() {
      return !1;
    },
    enqueueForceUpdate: function() {
    },
    enqueueReplaceState: function() {
    },
    enqueueSetState: function() {
    }
  }, dt = Object.assign, Qt = {};
  function zt(y, M, N) {
    this.props = y, this.context = M, this.refs = Qt, this.updater = N || ht;
  }
  zt.prototype.isReactComponent = {}, zt.prototype.setState = function(y, M) {
    if (typeof y != "object" && typeof y != "function" && y != null)
      throw Error(
        "takes an object of state variables to update or a function which returns an object of state variables."
      );
    this.updater.enqueueSetState(this, y, M, "setState");
  }, zt.prototype.forceUpdate = function(y) {
    this.updater.enqueueForceUpdate(this, y, "forceUpdate");
  };
  function Et() {
  }
  Et.prototype = zt.prototype;
  function ut(y, M, N) {
    this.props = y, this.context = M, this.refs = Qt, this.updater = N || ht;
  }
  var F = ut.prototype = new Et();
  F.constructor = ut, dt(F, zt.prototype), F.isPureReactComponent = !0;
  var At = Array.isArray;
  function J() {
  }
  var H = { H: null, A: null, T: null, S: null }, jt = Object.prototype.hasOwnProperty;
  function $t(y, M, N) {
    var Q = N.ref;
    return {
      $$typeof: f,
      type: y,
      key: M,
      ref: Q !== void 0 ? Q : null,
      props: N
    };
  }
  function Ml(y, M) {
    return $t(y.type, M, y.props);
  }
  function Ft(y) {
    return typeof y == "object" && y !== null && y.$$typeof === f;
  }
  function Mt(y) {
    var M = { "=": "=0", ":": "=2" };
    return "$" + y.replace(/[=:]/g, function(N) {
      return M[N];
    });
  }
  var hl = /\/+/g;
  function Z(y, M) {
    return typeof y == "object" && y !== null && y.key != null ? Mt("" + y.key) : M.toString(36);
  }
  function x(y) {
    switch (y.status) {
      case "fulfilled":
        return y.value;
      case "rejected":
        throw y.reason;
      default:
        switch (typeof y.status == "string" ? y.then(J, J) : (y.status = "pending", y.then(
          function(M) {
            y.status === "pending" && (y.status = "fulfilled", y.value = M);
          },
          function(M) {
            y.status === "pending" && (y.status = "rejected", y.reason = M);
          }
        )), y.status) {
          case "fulfilled":
            return y.value;
          case "rejected":
            throw y.reason;
        }
    }
    throw y;
  }
  function p(y, M, N, Q, $) {
    var I = typeof y;
    (I === "undefined" || I === "boolean") && (y = null);
    var rt = !1;
    if (y === null) rt = !0;
    else
      switch (I) {
        case "bigint":
        case "string":
        case "number":
          rt = !0;
          break;
        case "object":
          switch (y.$$typeof) {
            case f:
            case r:
              rt = !0;
              break;
            case B:
              return rt = y._init, p(
                rt(y._payload),
                M,
                N,
                Q,
                $
              );
          }
      }
    if (rt)
      return $ = $(y), rt = Q === "" ? "." + Z(y, 0) : Q, At($) ? (N = "", rt != null && (N = rt.replace(hl, "$&/") + "/"), p($, M, N, "", function(Ua) {
        return Ua;
      })) : $ != null && (Ft($) && ($ = Ml(
        $,
        N + ($.key == null || y && y.key === $.key ? "" : ("" + $.key).replace(
          hl,
          "$&/"
        ) + "/") + rt
      )), M.push($)), 1;
    rt = 0;
    var Wt = Q === "" ? "." : Q + ":";
    if (At(y))
      for (var xt = 0; xt < y.length; xt++)
        Q = y[xt], I = Wt + Z(Q, xt), rt += p(
          Q,
          M,
          N,
          I,
          $
        );
    else if (xt = ct(y), typeof xt == "function")
      for (y = xt.call(y), xt = 0; !(Q = y.next()).done; )
        Q = Q.value, I = Wt + Z(Q, xt++), rt += p(
          Q,
          M,
          N,
          I,
          $
        );
    else if (I === "object") {
      if (typeof y.then == "function")
        return p(
          x(y),
          M,
          N,
          Q,
          $
        );
      throw M = String(y), Error(
        "Objects are not valid as a React child (found: " + (M === "[object Object]" ? "object with keys {" + Object.keys(y).join(", ") + "}" : M) + "). If you meant to render a collection of children, use an array instead."
      );
    }
    return rt;
  }
  function R(y, M, N) {
    if (y == null) return y;
    var Q = [], $ = 0;
    return p(y, Q, "", "", function(I) {
      return M.call(N, I, $++);
    }), Q;
  }
  function V(y) {
    if (y._status === -1) {
      var M = y._result;
      M = M(), M.then(
        function(N) {
          (y._status === 0 || y._status === -1) && (y._status = 1, y._result = N);
        },
        function(N) {
          (y._status === 0 || y._status === -1) && (y._status = 2, y._result = N);
        }
      ), y._status === -1 && (y._status = 0, y._result = M);
    }
    if (y._status === 1) return y._result.default;
    throw y._result;
  }
  var ft = typeof reportError == "function" ? reportError : function(y) {
    if (typeof window == "object" && typeof window.ErrorEvent == "function") {
      var M = new window.ErrorEvent("error", {
        bubbles: !0,
        cancelable: !0,
        message: typeof y == "object" && y !== null && typeof y.message == "string" ? String(y.message) : String(y),
        error: y
      });
      if (!window.dispatchEvent(M)) return;
    } else if (typeof process == "object" && typeof process.emit == "function") {
      process.emit("uncaughtException", y);
      return;
    }
    console.error(y);
  }, st = {
    map: R,
    forEach: function(y, M, N) {
      R(
        y,
        function() {
          M.apply(this, arguments);
        },
        N
      );
    },
    count: function(y) {
      var M = 0;
      return R(y, function() {
        M++;
      }), M;
    },
    toArray: function(y) {
      return R(y, function(M) {
        return M;
      }) || [];
    },
    only: function(y) {
      if (!Ft(y))
        throw Error(
          "React.Children.only expected to receive a single React element child."
        );
      return y;
    }
  };
  return w.Activity = j, w.Children = st, w.Component = zt, w.Fragment = T, w.Profiler = A, w.PureComponent = ut, w.StrictMode = s, w.Suspense = z, w.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = H, w.__COMPILER_RUNTIME = {
    __proto__: null,
    c: function(y) {
      return H.H.useMemoCache(y);
    }
  }, w.cache = function(y) {
    return function() {
      return y.apply(null, arguments);
    };
  }, w.cacheSignal = function() {
    return null;
  }, w.cloneElement = function(y, M, N) {
    if (y == null)
      throw Error(
        "The argument must be a React element, but you passed " + y + "."
      );
    var Q = dt({}, y.props), $ = y.key;
    if (M != null)
      for (I in M.key !== void 0 && ($ = "" + M.key), M)
        !jt.call(M, I) || I === "key" || I === "__self" || I === "__source" || I === "ref" && M.ref === void 0 || (Q[I] = M[I]);
    var I = arguments.length - 2;
    if (I === 1) Q.children = N;
    else if (1 < I) {
      for (var rt = Array(I), Wt = 0; Wt < I; Wt++)
        rt[Wt] = arguments[Wt + 2];
      Q.children = rt;
    }
    return $t(y.type, $, Q);
  }, w.createContext = function(y) {
    return y = {
      $$typeof: G,
      _currentValue: y,
      _currentValue2: y,
      _threadCount: 0,
      Provider: null,
      Consumer: null
    }, y.Provider = y, y.Consumer = {
      $$typeof: D,
      _context: y
    }, y;
  }, w.createElement = function(y, M, N) {
    var Q, $ = {}, I = null;
    if (M != null)
      for (Q in M.key !== void 0 && (I = "" + M.key), M)
        jt.call(M, Q) && Q !== "key" && Q !== "__self" && Q !== "__source" && ($[Q] = M[Q]);
    var rt = arguments.length - 2;
    if (rt === 1) $.children = N;
    else if (1 < rt) {
      for (var Wt = Array(rt), xt = 0; xt < rt; xt++)
        Wt[xt] = arguments[xt + 2];
      $.children = Wt;
    }
    if (y && y.defaultProps)
      for (Q in rt = y.defaultProps, rt)
        $[Q] === void 0 && ($[Q] = rt[Q]);
    return $t(y, I, $);
  }, w.createRef = function() {
    return { current: null };
  }, w.forwardRef = function(y) {
    return { $$typeof: Y, render: y };
  }, w.isValidElement = Ft, w.lazy = function(y) {
    return {
      $$typeof: B,
      _payload: { _status: -1, _result: y },
      _init: V
    };
  }, w.memo = function(y, M) {
    return {
      $$typeof: b,
      type: y,
      compare: M === void 0 ? null : M
    };
  }, w.startTransition = function(y) {
    var M = H.T, N = {};
    H.T = N;
    try {
      var Q = y(), $ = H.S;
      $ !== null && $(N, Q), typeof Q == "object" && Q !== null && typeof Q.then == "function" && Q.then(J, ft);
    } catch (I) {
      ft(I);
    } finally {
      M !== null && N.types !== null && (M.types = N.types), H.T = M;
    }
  }, w.unstable_useCacheRefresh = function() {
    return H.H.useCacheRefresh();
  }, w.use = function(y) {
    return H.H.use(y);
  }, w.useActionState = function(y, M, N) {
    return H.H.useActionState(y, M, N);
  }, w.useCallback = function(y, M) {
    return H.H.useCallback(y, M);
  }, w.useContext = function(y) {
    return H.H.useContext(y);
  }, w.useDebugValue = function() {
  }, w.useDeferredValue = function(y, M) {
    return H.H.useDeferredValue(y, M);
  }, w.useEffect = function(y, M) {
    return H.H.useEffect(y, M);
  }, w.useEffectEvent = function(y) {
    return H.H.useEffectEvent(y);
  }, w.useId = function() {
    return H.H.useId();
  }, w.useImperativeHandle = function(y, M, N) {
    return H.H.useImperativeHandle(y, M, N);
  }, w.useInsertionEffect = function(y, M) {
    return H.H.useInsertionEffect(y, M);
  }, w.useLayoutEffect = function(y, M) {
    return H.H.useLayoutEffect(y, M);
  }, w.useMemo = function(y, M) {
    return H.H.useMemo(y, M);
  }, w.useOptimistic = function(y, M) {
    return H.H.useOptimistic(y, M);
  }, w.useReducer = function(y, M, N) {
    return H.H.useReducer(y, M, N);
  }, w.useRef = function(y) {
    return H.H.useRef(y);
  }, w.useState = function(y) {
    return H.H.useState(y);
  }, w.useSyncExternalStore = function(y, M, N) {
    return H.H.useSyncExternalStore(
      y,
      M,
      N
    );
  }, w.useTransition = function() {
    return H.H.useTransition();
  }, w.version = "19.2.9", w;
}
var Vd;
function Cf() {
  return Vd || (Vd = 1, Tf.exports = Qm()), Tf.exports;
}
var qt = Cf();
const Rf = /* @__PURE__ */ Bm(qt);
var zf = { exports: {} }, _u = {}, Af = { exports: {} }, _f = {};
var Kd;
function Xm() {
  return Kd || (Kd = 1, (function(f) {
    function r(p, R) {
      var V = p.length;
      p.push(R);
      t: for (; 0 < V; ) {
        var ft = V - 1 >>> 1, st = p[ft];
        if (0 < A(st, R))
          p[ft] = R, p[V] = st, V = ft;
        else break t;
      }
    }
    function T(p) {
      return p.length === 0 ? null : p[0];
    }
    function s(p) {
      if (p.length === 0) return null;
      var R = p[0], V = p.pop();
      if (V !== R) {
        p[0] = V;
        t: for (var ft = 0, st = p.length, y = st >>> 1; ft < y; ) {
          var M = 2 * (ft + 1) - 1, N = p[M], Q = M + 1, $ = p[Q];
          if (0 > A(N, V))
            Q < st && 0 > A($, N) ? (p[ft] = $, p[Q] = V, ft = Q) : (p[ft] = N, p[M] = V, ft = M);
          else if (Q < st && 0 > A($, V))
            p[ft] = $, p[Q] = V, ft = Q;
          else break t;
        }
      }
      return R;
    }
    function A(p, R) {
      var V = p.sortIndex - R.sortIndex;
      return V !== 0 ? V : p.id - R.id;
    }
    if (f.unstable_now = void 0, typeof performance == "object" && typeof performance.now == "function") {
      var D = performance;
      f.unstable_now = function() {
        return D.now();
      };
    } else {
      var G = Date, Y = G.now();
      f.unstable_now = function() {
        return G.now() - Y;
      };
    }
    var z = [], b = [], B = 1, j = null, q = 3, ct = !1, ht = !1, dt = !1, Qt = !1, zt = typeof setTimeout == "function" ? setTimeout : null, Et = typeof clearTimeout == "function" ? clearTimeout : null, ut = typeof setImmediate < "u" ? setImmediate : null;
    function F(p) {
      for (var R = T(b); R !== null; ) {
        if (R.callback === null) s(b);
        else if (R.startTime <= p)
          s(b), R.sortIndex = R.expirationTime, r(z, R);
        else break;
        R = T(b);
      }
    }
    function At(p) {
      if (dt = !1, F(p), !ht)
        if (T(z) !== null)
          ht = !0, J || (J = !0, Mt());
        else {
          var R = T(b);
          R !== null && x(At, R.startTime - p);
        }
    }
    var J = !1, H = -1, jt = 5, $t = -1;
    function Ml() {
      return Qt ? !0 : !(f.unstable_now() - $t < jt);
    }
    function Ft() {
      if (Qt = !1, J) {
        var p = f.unstable_now();
        $t = p;
        var R = !0;
        try {
          t: {
            ht = !1, dt && (dt = !1, Et(H), H = -1), ct = !0;
            var V = q;
            try {
              l: {
                for (F(p), j = T(z); j !== null && !(j.expirationTime > p && Ml()); ) {
                  var ft = j.callback;
                  if (typeof ft == "function") {
                    j.callback = null, q = j.priorityLevel;
                    var st = ft(
                      j.expirationTime <= p
                    );
                    if (p = f.unstable_now(), typeof st == "function") {
                      j.callback = st, F(p), R = !0;
                      break l;
                    }
                    j === T(z) && s(z), F(p);
                  } else s(z);
                  j = T(z);
                }
                if (j !== null) R = !0;
                else {
                  var y = T(b);
                  y !== null && x(
                    At,
                    y.startTime - p
                  ), R = !1;
                }
              }
              break t;
            } finally {
              j = null, q = V, ct = !1;
            }
            R = void 0;
          }
        } finally {
          R ? Mt() : J = !1;
        }
      }
    }
    var Mt;
    if (typeof ut == "function")
      Mt = function() {
        ut(Ft);
      };
    else if (typeof MessageChannel < "u") {
      var hl = new MessageChannel(), Z = hl.port2;
      hl.port1.onmessage = Ft, Mt = function() {
        Z.postMessage(null);
      };
    } else
      Mt = function() {
        zt(Ft, 0);
      };
    function x(p, R) {
      H = zt(function() {
        p(f.unstable_now());
      }, R);
    }
    f.unstable_IdlePriority = 5, f.unstable_ImmediatePriority = 1, f.unstable_LowPriority = 4, f.unstable_NormalPriority = 3, f.unstable_Profiling = null, f.unstable_UserBlockingPriority = 2, f.unstable_cancelCallback = function(p) {
      p.callback = null;
    }, f.unstable_forceFrameRate = function(p) {
      0 > p || 125 < p ? console.error(
        "forceFrameRate takes a positive int between 0 and 125, forcing frame rates higher than 125 fps is not supported"
      ) : jt = 0 < p ? Math.floor(1e3 / p) : 5;
    }, f.unstable_getCurrentPriorityLevel = function() {
      return q;
    }, f.unstable_next = function(p) {
      switch (q) {
        case 1:
        case 2:
        case 3:
          var R = 3;
          break;
        default:
          R = q;
      }
      var V = q;
      q = R;
      try {
        return p();
      } finally {
        q = V;
      }
    }, f.unstable_requestPaint = function() {
      Qt = !0;
    }, f.unstable_runWithPriority = function(p, R) {
      switch (p) {
        case 1:
        case 2:
        case 3:
        case 4:
        case 5:
          break;
        default:
          p = 3;
      }
      var V = q;
      q = p;
      try {
        return R();
      } finally {
        q = V;
      }
    }, f.unstable_scheduleCallback = function(p, R, V) {
      var ft = f.unstable_now();
      switch (typeof V == "object" && V !== null ? (V = V.delay, V = typeof V == "number" && 0 < V ? ft + V : ft) : V = ft, p) {
        case 1:
          var st = -1;
          break;
        case 2:
          st = 250;
          break;
        case 5:
          st = 1073741823;
          break;
        case 4:
          st = 1e4;
          break;
        default:
          st = 5e3;
      }
      return st = V + st, p = {
        id: B++,
        callback: R,
        priorityLevel: p,
        startTime: V,
        expirationTime: st,
        sortIndex: -1
      }, V > ft ? (p.sortIndex = V, r(b, p), T(z) === null && p === T(b) && (dt ? (Et(H), H = -1) : dt = !0, x(At, V - ft))) : (p.sortIndex = st, r(z, p), ht || ct || (ht = !0, J || (J = !0, Mt()))), p;
    }, f.unstable_shouldYield = Ml, f.unstable_wrapCallback = function(p) {
      var R = q;
      return function() {
        var V = q;
        q = R;
        try {
          return p.apply(this, arguments);
        } finally {
          q = V;
        }
      };
    };
  })(_f)), _f;
}
var Jd;
function Gm() {
  return Jd || (Jd = 1, Af.exports = Xm()), Af.exports;
}
var Ef = { exports: {} }, wt = {};
var wd;
function Zm() {
  if (wd) return wt;
  wd = 1;
  var f = Cf();
  function r(z) {
    var b = "https://react.dev/errors/" + z;
    if (1 < arguments.length) {
      b += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var B = 2; B < arguments.length; B++)
        b += "&args[]=" + encodeURIComponent(arguments[B]);
    }
    return "Minified React error #" + z + "; visit " + b + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function T() {
  }
  var s = {
    d: {
      f: T,
      r: function() {
        throw Error(r(522));
      },
      D: T,
      C: T,
      L: T,
      m: T,
      X: T,
      S: T,
      M: T
    },
    p: 0,
    findDOMNode: null
  }, A = /* @__PURE__ */ Symbol.for("react.portal");
  function D(z, b, B) {
    var j = 3 < arguments.length && arguments[3] !== void 0 ? arguments[3] : null;
    return {
      $$typeof: A,
      key: j == null ? null : "" + j,
      children: z,
      containerInfo: b,
      implementation: B
    };
  }
  var G = f.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE;
  function Y(z, b) {
    if (z === "font") return "";
    if (typeof b == "string")
      return b === "use-credentials" ? b : "";
  }
  return wt.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = s, wt.createPortal = function(z, b) {
    var B = 2 < arguments.length && arguments[2] !== void 0 ? arguments[2] : null;
    if (!b || b.nodeType !== 1 && b.nodeType !== 9 && b.nodeType !== 11)
      throw Error(r(299));
    return D(z, b, null, B);
  }, wt.flushSync = function(z) {
    var b = G.T, B = s.p;
    try {
      if (G.T = null, s.p = 2, z) return z();
    } finally {
      G.T = b, s.p = B, s.d.f();
    }
  }, wt.preconnect = function(z, b) {
    typeof z == "string" && (b ? (b = b.crossOrigin, b = typeof b == "string" ? b === "use-credentials" ? b : "" : void 0) : b = null, s.d.C(z, b));
  }, wt.prefetchDNS = function(z) {
    typeof z == "string" && s.d.D(z);
  }, wt.preinit = function(z, b) {
    if (typeof z == "string" && b && typeof b.as == "string") {
      var B = b.as, j = Y(B, b.crossOrigin), q = typeof b.integrity == "string" ? b.integrity : void 0, ct = typeof b.fetchPriority == "string" ? b.fetchPriority : void 0;
      B === "style" ? s.d.S(
        z,
        typeof b.precedence == "string" ? b.precedence : void 0,
        {
          crossOrigin: j,
          integrity: q,
          fetchPriority: ct
        }
      ) : B === "script" && s.d.X(z, {
        crossOrigin: j,
        integrity: q,
        fetchPriority: ct,
        nonce: typeof b.nonce == "string" ? b.nonce : void 0
      });
    }
  }, wt.preinitModule = function(z, b) {
    if (typeof z == "string")
      if (typeof b == "object" && b !== null) {
        if (b.as == null || b.as === "script") {
          var B = Y(
            b.as,
            b.crossOrigin
          );
          s.d.M(z, {
            crossOrigin: B,
            integrity: typeof b.integrity == "string" ? b.integrity : void 0,
            nonce: typeof b.nonce == "string" ? b.nonce : void 0
          });
        }
      } else b == null && s.d.M(z);
  }, wt.preload = function(z, b) {
    if (typeof z == "string" && typeof b == "object" && b !== null && typeof b.as == "string") {
      var B = b.as, j = Y(B, b.crossOrigin);
      s.d.L(z, B, {
        crossOrigin: j,
        integrity: typeof b.integrity == "string" ? b.integrity : void 0,
        nonce: typeof b.nonce == "string" ? b.nonce : void 0,
        type: typeof b.type == "string" ? b.type : void 0,
        fetchPriority: typeof b.fetchPriority == "string" ? b.fetchPriority : void 0,
        referrerPolicy: typeof b.referrerPolicy == "string" ? b.referrerPolicy : void 0,
        imageSrcSet: typeof b.imageSrcSet == "string" ? b.imageSrcSet : void 0,
        imageSizes: typeof b.imageSizes == "string" ? b.imageSizes : void 0,
        media: typeof b.media == "string" ? b.media : void 0
      });
    }
  }, wt.preloadModule = function(z, b) {
    if (typeof z == "string")
      if (b) {
        var B = Y(b.as, b.crossOrigin);
        s.d.m(z, {
          as: typeof b.as == "string" && b.as !== "script" ? b.as : void 0,
          crossOrigin: B,
          integrity: typeof b.integrity == "string" ? b.integrity : void 0
        });
      } else s.d.m(z);
  }, wt.requestFormReset = function(z) {
    s.d.r(z);
  }, wt.unstable_batchedUpdates = function(z, b) {
    return z(b);
  }, wt.useFormState = function(z, b, B) {
    return G.H.useFormState(z, b, B);
  }, wt.useFormStatus = function() {
    return G.H.useHostTransitionStatus();
  }, wt.version = "19.2.9", wt;
}
var $d;
function Lm() {
  if ($d) return Ef.exports;
  $d = 1;
  function f() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(f);
      } catch (r) {
        console.error(r);
      }
  }
  return f(), Ef.exports = Zm(), Ef.exports;
}
var Wd;
function Vm() {
  if (Wd) return _u;
  Wd = 1;
  var f = Gm(), r = Cf(), T = Lm();
  function s(t) {
    var l = "https://react.dev/errors/" + t;
    if (1 < arguments.length) {
      l += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var e = 2; e < arguments.length; e++)
        l += "&args[]=" + encodeURIComponent(arguments[e]);
    }
    return "Minified React error #" + t + "; visit " + l + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function A(t) {
    return !(!t || t.nodeType !== 1 && t.nodeType !== 9 && t.nodeType !== 11);
  }
  function D(t) {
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
  function G(t) {
    if (t.tag === 13) {
      var l = t.memoizedState;
      if (l === null && (t = t.alternate, t !== null && (l = t.memoizedState)), l !== null) return l.dehydrated;
    }
    return null;
  }
  function Y(t) {
    if (t.tag === 31) {
      var l = t.memoizedState;
      if (l === null && (t = t.alternate, t !== null && (l = t.memoizedState)), l !== null) return l.dehydrated;
    }
    return null;
  }
  function z(t) {
    if (D(t) !== t)
      throw Error(s(188));
  }
  function b(t) {
    var l = t.alternate;
    if (!l) {
      if (l = D(t), l === null) throw Error(s(188));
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
    return e.stateNode.current === e ? t : l;
  }
  function B(t) {
    var l = t.tag;
    if (l === 5 || l === 26 || l === 27 || l === 6) return t;
    for (t = t.child; t !== null; ) {
      if (l = B(t), l !== null) return l;
      t = t.sibling;
    }
    return null;
  }
  var j = Object.assign, q = /* @__PURE__ */ Symbol.for("react.element"), ct = /* @__PURE__ */ Symbol.for("react.transitional.element"), ht = /* @__PURE__ */ Symbol.for("react.portal"), dt = /* @__PURE__ */ Symbol.for("react.fragment"), Qt = /* @__PURE__ */ Symbol.for("react.strict_mode"), zt = /* @__PURE__ */ Symbol.for("react.profiler"), Et = /* @__PURE__ */ Symbol.for("react.consumer"), ut = /* @__PURE__ */ Symbol.for("react.context"), F = /* @__PURE__ */ Symbol.for("react.forward_ref"), At = /* @__PURE__ */ Symbol.for("react.suspense"), J = /* @__PURE__ */ Symbol.for("react.suspense_list"), H = /* @__PURE__ */ Symbol.for("react.memo"), jt = /* @__PURE__ */ Symbol.for("react.lazy"), $t = /* @__PURE__ */ Symbol.for("react.activity"), Ml = /* @__PURE__ */ Symbol.for("react.memo_cache_sentinel"), Ft = Symbol.iterator;
  function Mt(t) {
    return t === null || typeof t != "object" ? null : (t = Ft && t[Ft] || t["@@iterator"], typeof t == "function" ? t : null);
  }
  var hl = /* @__PURE__ */ Symbol.for("react.client.reference");
  function Z(t) {
    if (t == null) return null;
    if (typeof t == "function")
      return t.$$typeof === hl ? null : t.displayName || t.name || null;
    if (typeof t == "string") return t;
    switch (t) {
      case dt:
        return "Fragment";
      case zt:
        return "Profiler";
      case Qt:
        return "StrictMode";
      case At:
        return "Suspense";
      case J:
        return "SuspenseList";
      case $t:
        return "Activity";
    }
    if (typeof t == "object")
      switch (t.$$typeof) {
        case ht:
          return "Portal";
        case ut:
          return t.displayName || "Context";
        case Et:
          return (t._context.displayName || "Context") + ".Consumer";
        case F:
          var l = t.render;
          return t = t.displayName, t || (t = l.displayName || l.name || "", t = t !== "" ? "ForwardRef(" + t + ")" : "ForwardRef"), t;
        case H:
          return l = t.displayName || null, l !== null ? l : Z(t.type) || "Memo";
        case jt:
          l = t._payload, t = t._init;
          try {
            return Z(t(l));
          } catch {
          }
      }
    return null;
  }
  var x = Array.isArray, p = r.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, R = T.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, V = {
    pending: !1,
    data: null,
    method: null,
    action: null
  }, ft = [], st = -1;
  function y(t) {
    return { current: t };
  }
  function M(t) {
    0 > st || (t.current = ft[st], ft[st] = null, st--);
  }
  function N(t, l) {
    st++, ft[st] = t.current, t.current = l;
  }
  var Q = y(null), $ = y(null), I = y(null), rt = y(null);
  function Wt(t, l) {
    switch (N(I, l), N($, t), N(Q, null), l.nodeType) {
      case 9:
      case 11:
        t = (t = l.documentElement) && (t = t.namespaceURI) ? od(t) : 0;
        break;
      default:
        if (t = l.tagName, l = l.namespaceURI)
          l = od(l), t = rd(l, t);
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
    M(Q), N(Q, t);
  }
  function xt() {
    M(Q), M($), M(I);
  }
  function Ua(t) {
    t.memoizedState !== null && N(rt, t);
    var l = Q.current, e = rd(l, t.type);
    l !== e && (N($, t), N(Q, e));
  }
  function Du(t) {
    $.current === t && (M(Q), M($)), rt.current === t && (M(rt), bu._currentValue = V);
  }
  var li, Qf;
  function Ee(t) {
    if (li === void 0)
      try {
        throw Error();
      } catch (e) {
        var l = e.stack.trim().match(/\n( *(at )?)/);
        li = l && l[1] || "", Qf = -1 < e.stack.indexOf(`
    at`) ? " (<anonymous>)" : -1 < e.stack.indexOf("@") ? "@unknown:0:0" : "";
      }
    return `
` + li + t + Qf;
  }
  var ei = !1;
  function ai(t, l) {
    if (!t || ei) return "";
    ei = !0;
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
                } catch (S) {
                  var g = S;
                }
                Reflect.construct(t, [], O);
              } else {
                try {
                  O.call();
                } catch (S) {
                  g = S;
                }
                t.call(O.prototype);
              }
            } else {
              try {
                throw Error();
              } catch (S) {
                g = S;
              }
              (O = t()) && typeof O.catch == "function" && O.catch(function() {
              });
            }
          } catch (S) {
            if (S && g && typeof S.stack == "string")
              return [S.stack, g.stack];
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
`), v = c.split(`
`);
        for (u = a = 0; a < o.length && !o[a].includes("DetermineComponentFrameRoot"); )
          a++;
        for (; u < v.length && !v[u].includes(
          "DetermineComponentFrameRoot"
        ); )
          u++;
        if (a === o.length || u === v.length)
          for (a = o.length - 1, u = v.length - 1; 1 <= a && 0 <= u && o[a] !== v[u]; )
            u--;
        for (; 1 <= a && 0 <= u; a--, u--)
          if (o[a] !== v[u]) {
            if (a !== 1 || u !== 1)
              do
                if (a--, u--, 0 > u || o[a] !== v[u]) {
                  var _ = `
` + o[a].replace(" at new ", " at ");
                  return t.displayName && _.includes("<anonymous>") && (_ = _.replace("<anonymous>", t.displayName)), _;
                }
              while (1 <= a && 0 <= u);
            break;
          }
      }
    } finally {
      ei = !1, Error.prepareStackTrace = e;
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
        return ai(t.type, !1);
      case 11:
        return ai(t.type.render, !1);
      case 1:
        return ai(t.type, !0);
      case 31:
        return Ee("Activity");
      default:
        return "";
    }
  }
  function Xf(t) {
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
  var ui = Object.prototype.hasOwnProperty, ni = f.unstable_scheduleCallback, ii = f.unstable_cancelCallback, my = f.unstable_shouldYield, hy = f.unstable_requestPaint, nl = f.unstable_now, vy = f.unstable_getCurrentPriorityLevel, Gf = f.unstable_ImmediatePriority, Zf = f.unstable_UserBlockingPriority, xu = f.unstable_NormalPriority, gy = f.unstable_LowPriority, Lf = f.unstable_IdlePriority, Sy = f.log, by = f.unstable_setDisableYieldValue, Ra = null, il = null;
  function Pl(t) {
    if (typeof Sy == "function" && by(t), il && typeof il.setStrictMode == "function")
      try {
        il.setStrictMode(Ra, t);
      } catch {
      }
  }
  var cl = Math.clz32 ? Math.clz32 : zy, py = Math.log, Ty = Math.LN2;
  function zy(t) {
    return t >>>= 0, t === 0 ? 32 : 31 - (py(t) / Ty | 0) | 0;
  }
  var Uu = 256, Ru = 262144, ju = 4194304;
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
  function Nu(t, l, e) {
    var a = t.pendingLanes;
    if (a === 0) return 0;
    var u = 0, n = t.suspendedLanes, i = t.pingedLanes;
    t = t.warmLanes;
    var c = a & 134217727;
    return c !== 0 ? (a = c & ~n, a !== 0 ? u = Me(a) : (i &= c, i !== 0 ? u = Me(i) : e || (e = c & ~t, e !== 0 && (u = Me(e))))) : (c = a & ~n, c !== 0 ? u = Me(c) : i !== 0 ? u = Me(i) : e || (e = a & ~t, e !== 0 && (u = Me(e)))), u === 0 ? 0 : l !== 0 && l !== u && (l & n) === 0 && (n = u & -u, e = l & -l, n >= e || n === 32 && (e & 4194048) !== 0) ? l : u;
  }
  function ja(t, l) {
    return (t.pendingLanes & ~(t.suspendedLanes & ~t.pingedLanes) & l) === 0;
  }
  function Ay(t, l) {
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
  function Vf() {
    var t = ju;
    return ju <<= 1, (ju & 62914560) === 0 && (ju = 4194304), t;
  }
  function ci(t) {
    for (var l = [], e = 0; 31 > e; e++) l.push(t);
    return l;
  }
  function Na(t, l) {
    t.pendingLanes |= l, l !== 268435456 && (t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0);
  }
  function _y(t, l, e, a, u, n) {
    var i = t.pendingLanes;
    t.pendingLanes = e, t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0, t.expiredLanes &= e, t.entangledLanes &= e, t.errorRecoveryDisabledLanes &= e, t.shellSuspendCounter = 0;
    var c = t.entanglements, o = t.expirationTimes, v = t.hiddenUpdates;
    for (e = i & ~e; 0 < e; ) {
      var _ = 31 - cl(e), O = 1 << _;
      c[_] = 0, o[_] = -1;
      var g = v[_];
      if (g !== null)
        for (v[_] = null, _ = 0; _ < g.length; _++) {
          var S = g[_];
          S !== null && (S.lane &= -536870913);
        }
      e &= ~O;
    }
    a !== 0 && Kf(t, a, 0), n !== 0 && u === 0 && t.tag !== 0 && (t.suspendedLanes |= n & ~(i & ~l));
  }
  function Kf(t, l, e) {
    t.pendingLanes |= l, t.suspendedLanes &= ~l;
    var a = 31 - cl(l);
    t.entangledLanes |= l, t.entanglements[a] = t.entanglements[a] | 1073741824 | e & 261930;
  }
  function Jf(t, l) {
    var e = t.entangledLanes |= l;
    for (t = t.entanglements; e; ) {
      var a = 31 - cl(e), u = 1 << a;
      u & l | t[a] & l && (t[a] |= l), e &= ~u;
    }
  }
  function wf(t, l) {
    var e = l & -l;
    return e = (e & 42) !== 0 ? 1 : fi(e), (e & (t.suspendedLanes | l)) !== 0 ? 0 : e;
  }
  function fi(t) {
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
  function $f() {
    var t = R.p;
    return t !== 0 ? t : (t = window.event, t === void 0 ? 32 : Hd(t.type));
  }
  function Wf(t, l) {
    var e = R.p;
    try {
      return R.p = t, l();
    } finally {
      R.p = e;
    }
  }
  var te = Math.random().toString(36).slice(2), Zt = "__reactFiber$" + te, It = "__reactProps$" + te, Ve = "__reactContainer$" + te, oi = "__reactEvents$" + te, Ey = "__reactListeners$" + te, My = "__reactHandles$" + te, kf = "__reactResources$" + te, Ha = "__reactMarker$" + te;
  function ri(t) {
    delete t[Zt], delete t[It], delete t[oi], delete t[Ey], delete t[My];
  }
  function Ke(t) {
    var l = t[Zt];
    if (l) return l;
    for (var e = t.parentNode; e; ) {
      if (l = e[Ve] || e[Zt]) {
        if (e = l.alternate, l.child !== null || e !== null && e.child !== null)
          for (t = Sd(t); t !== null; ) {
            if (e = t[Zt]) return e;
            t = Sd(t);
          }
        return l;
      }
      t = e, e = t.parentNode;
    }
    return null;
  }
  function Je(t) {
    if (t = t[Zt] || t[Ve]) {
      var l = t.tag;
      if (l === 5 || l === 6 || l === 13 || l === 31 || l === 26 || l === 27 || l === 3)
        return t;
    }
    return null;
  }
  function Ca(t) {
    var l = t.tag;
    if (l === 5 || l === 26 || l === 27 || l === 6) return t.stateNode;
    throw Error(s(33));
  }
  function we(t) {
    var l = t[kf];
    return l || (l = t[kf] = { hoistableStyles: /* @__PURE__ */ new Map(), hoistableScripts: /* @__PURE__ */ new Map() }), l;
  }
  function Xt(t) {
    t[Ha] = !0;
  }
  var Ff = /* @__PURE__ */ new Set(), If = {};
  function Oe(t, l) {
    $e(t, l), $e(t + "Capture", l);
  }
  function $e(t, l) {
    for (If[t] = l, t = 0; t < l.length; t++)
      Ff.add(l[t]);
  }
  var Oy = RegExp(
    "^[:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD][:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD\\-.0-9\\u00B7\\u0300-\\u036F\\u203F-\\u2040]*$"
  ), Pf = {}, ts = {};
  function Dy(t) {
    return ui.call(ts, t) ? !0 : ui.call(Pf, t) ? !1 : Oy.test(t) ? ts[t] = !0 : (Pf[t] = !0, !1);
  }
  function Hu(t, l, e) {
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
  function Cu(t, l, e) {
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
  function Hl(t, l, e, a) {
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
  function vl(t) {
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
  function ls(t) {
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
  function di(t) {
    if (!t._valueTracker) {
      var l = ls(t) ? "checked" : "value";
      t._valueTracker = xy(
        t,
        l,
        "" + t[l]
      );
    }
  }
  function es(t) {
    if (!t) return !1;
    var l = t._valueTracker;
    if (!l) return !0;
    var e = l.getValue(), a = "";
    return t && (a = ls(t) ? t.checked ? "true" : "false" : t.value), t = a, t !== e ? (l.setValue(t), !0) : !1;
  }
  function Bu(t) {
    if (t = t || (typeof document < "u" ? document : void 0), typeof t > "u") return null;
    try {
      return t.activeElement || t.body;
    } catch {
      return t.body;
    }
  }
  var Uy = /[\n"\\]/g;
  function gl(t) {
    return t.replace(
      Uy,
      function(l) {
        return "\\" + l.charCodeAt(0).toString(16) + " ";
      }
    );
  }
  function yi(t, l, e, a, u, n, i, c) {
    t.name = "", i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" ? t.type = i : t.removeAttribute("type"), l != null ? i === "number" ? (l === 0 && t.value === "" || t.value != l) && (t.value = "" + vl(l)) : t.value !== "" + vl(l) && (t.value = "" + vl(l)) : i !== "submit" && i !== "reset" || t.removeAttribute("value"), l != null ? mi(t, i, vl(l)) : e != null ? mi(t, i, vl(e)) : a != null && t.removeAttribute("value"), u == null && n != null && (t.defaultChecked = !!n), u != null && (t.checked = u && typeof u != "function" && typeof u != "symbol"), c != null && typeof c != "function" && typeof c != "symbol" && typeof c != "boolean" ? t.name = "" + vl(c) : t.removeAttribute("name");
  }
  function as(t, l, e, a, u, n, i, c) {
    if (n != null && typeof n != "function" && typeof n != "symbol" && typeof n != "boolean" && (t.type = n), l != null || e != null) {
      if (!(n !== "submit" && n !== "reset" || l != null)) {
        di(t);
        return;
      }
      e = e != null ? "" + vl(e) : "", l = l != null ? "" + vl(l) : e, c || l === t.value || (t.value = l), t.defaultValue = l;
    }
    a = a ?? u, a = typeof a != "function" && typeof a != "symbol" && !!a, t.checked = c ? t.checked : !!a, t.defaultChecked = !!a, i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" && (t.name = i), di(t);
  }
  function mi(t, l, e) {
    l === "number" && Bu(t.ownerDocument) === t || t.defaultValue === "" + e || (t.defaultValue = "" + e);
  }
  function We(t, l, e, a) {
    if (t = t.options, l) {
      l = {};
      for (var u = 0; u < e.length; u++)
        l["$" + e[u]] = !0;
      for (e = 0; e < t.length; e++)
        u = l.hasOwnProperty("$" + t[e].value), t[e].selected !== u && (t[e].selected = u), u && a && (t[e].defaultSelected = !0);
    } else {
      for (e = "" + vl(e), l = null, u = 0; u < t.length; u++) {
        if (t[u].value === e) {
          t[u].selected = !0, a && (t[u].defaultSelected = !0);
          return;
        }
        l !== null || t[u].disabled || (l = t[u]);
      }
      l !== null && (l.selected = !0);
    }
  }
  function us(t, l, e) {
    if (l != null && (l = "" + vl(l), l !== t.value && (t.value = l), e == null)) {
      t.defaultValue !== l && (t.defaultValue = l);
      return;
    }
    t.defaultValue = e != null ? "" + vl(e) : "";
  }
  function ns(t, l, e, a) {
    if (l == null) {
      if (a != null) {
        if (e != null) throw Error(s(92));
        if (x(a)) {
          if (1 < a.length) throw Error(s(93));
          a = a[0];
        }
        e = a;
      }
      e == null && (e = ""), l = e;
    }
    e = vl(l), t.defaultValue = e, a = t.textContent, a === e && a !== "" && a !== null && (t.value = a), di(t);
  }
  function ke(t, l) {
    if (l) {
      var e = t.firstChild;
      if (e && e === t.lastChild && e.nodeType === 3) {
        e.nodeValue = l;
        return;
      }
    }
    t.textContent = l;
  }
  var Ry = new Set(
    "animationIterationCount aspectRatio borderImageOutset borderImageSlice borderImageWidth boxFlex boxFlexGroup boxOrdinalGroup columnCount columns flex flexGrow flexPositive flexShrink flexNegative flexOrder gridArea gridRow gridRowEnd gridRowSpan gridRowStart gridColumn gridColumnEnd gridColumnSpan gridColumnStart fontWeight lineClamp lineHeight opacity order orphans scale tabSize widows zIndex zoom fillOpacity floodOpacity stopOpacity strokeDasharray strokeDashoffset strokeMiterlimit strokeOpacity strokeWidth MozAnimationIterationCount MozBoxFlex MozBoxFlexGroup MozLineClamp msAnimationIterationCount msFlex msZoom msFlexGrow msFlexNegative msFlexOrder msFlexPositive msFlexShrink msGridColumn msGridColumnSpan msGridRow msGridRowSpan WebkitAnimationIterationCount WebkitBoxFlex WebKitBoxFlexGroup WebkitBoxOrdinalGroup WebkitColumnCount WebkitColumns WebkitFlex WebkitFlexGrow WebkitFlexPositive WebkitFlexShrink WebkitLineClamp".split(
      " "
    )
  );
  function is(t, l, e) {
    var a = l.indexOf("--") === 0;
    e == null || typeof e == "boolean" || e === "" ? a ? t.setProperty(l, "") : l === "float" ? t.cssFloat = "" : t[l] = "" : a ? t.setProperty(l, e) : typeof e != "number" || e === 0 || Ry.has(l) ? l === "float" ? t.cssFloat = e : t[l] = ("" + e).trim() : t[l] = e + "px";
  }
  function cs(t, l, e) {
    if (l != null && typeof l != "object")
      throw Error(s(62));
    if (t = t.style, e != null) {
      for (var a in e)
        !e.hasOwnProperty(a) || l != null && l.hasOwnProperty(a) || (a.indexOf("--") === 0 ? t.setProperty(a, "") : a === "float" ? t.cssFloat = "" : t[a] = "");
      for (var u in l)
        a = l[u], l.hasOwnProperty(u) && e[u] !== a && is(t, u, a);
    } else
      for (var n in l)
        l.hasOwnProperty(n) && is(t, n, l[n]);
  }
  function hi(t) {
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
  var jy = /* @__PURE__ */ new Map([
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
  ]), Ny = /^[\u0000-\u001F ]*j[\r\n\t]*a[\r\n\t]*v[\r\n\t]*a[\r\n\t]*s[\r\n\t]*c[\r\n\t]*r[\r\n\t]*i[\r\n\t]*p[\r\n\t]*t[\r\n\t]*:/i;
  function qu(t) {
    return Ny.test("" + t) ? "javascript:throw new Error('React has blocked a javascript: URL as a security precaution.')" : t;
  }
  function Cl() {
  }
  var vi = null;
  function gi(t) {
    return t = t.target || t.srcElement || window, t.correspondingUseElement && (t = t.correspondingUseElement), t.nodeType === 3 ? t.parentNode : t;
  }
  var Fe = null, Ie = null;
  function fs(t) {
    var l = Je(t);
    if (l && (t = l.stateNode)) {
      var e = t[It] || null;
      t: switch (t = l.stateNode, l.type) {
        case "input":
          if (yi(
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
              'input[name="' + gl(
                "" + l
              ) + '"][type="radio"]'
            ), l = 0; l < e.length; l++) {
              var a = e[l];
              if (a !== t && a.form === t.form) {
                var u = a[It] || null;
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
            for (l = 0; l < e.length; l++)
              a = e[l], a.form === t.form && es(a);
          }
          break t;
        case "textarea":
          us(t, e.value, e.defaultValue);
          break t;
        case "select":
          l = e.value, l != null && We(t, !!e.multiple, l, !1);
      }
    }
  }
  var Si = !1;
  function ss(t, l, e) {
    if (Si) return t(l, e);
    Si = !0;
    try {
      var a = t(l);
      return a;
    } finally {
      if (Si = !1, (Fe !== null || Ie !== null) && (En(), Fe && (l = Fe, t = Ie, Ie = Fe = null, fs(l), t)))
        for (l = 0; l < t.length; l++) fs(t[l]);
    }
  }
  function Ba(t, l) {
    var e = t.stateNode;
    if (e === null) return null;
    var a = e[It] || null;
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
        s(231, l, typeof e)
      );
    return e;
  }
  var Bl = !(typeof window > "u" || typeof window.document > "u" || typeof window.document.createElement > "u"), bi = !1;
  if (Bl)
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
  var le = null, pi = null, Yu = null;
  function os() {
    if (Yu) return Yu;
    var t, l = pi, e = l.length, a, u = "value" in le ? le.value : le.textContent, n = u.length;
    for (t = 0; t < e && l[t] === u[t]; t++) ;
    var i = e - t;
    for (a = 1; a <= i && l[e - a] === u[n - a]; a++) ;
    return Yu = u.slice(t, 1 < a ? 1 - a : void 0);
  }
  function Qu(t) {
    var l = t.keyCode;
    return "charCode" in t ? (t = t.charCode, t === 0 && l === 13 && (t = 13)) : t = l, t === 10 && (t = 13), 32 <= t || t === 13 ? t : 0;
  }
  function Xu() {
    return !0;
  }
  function rs() {
    return !1;
  }
  function Pt(t) {
    function l(e, a, u, n, i) {
      this._reactName = e, this._targetInst = u, this.type = a, this.nativeEvent = n, this.target = i, this.currentTarget = null;
      for (var c in t)
        t.hasOwnProperty(c) && (e = t[c], this[c] = e ? e(n) : n[c]);
      return this.isDefaultPrevented = (n.defaultPrevented != null ? n.defaultPrevented : n.returnValue === !1) ? Xu : rs, this.isPropagationStopped = rs, this;
    }
    return j(l.prototype, {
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
  }, Gu = Pt(De), Ya = j({}, De, { view: 0, detail: 0 }), Hy = Pt(Ya), Ti, zi, Qa, Zu = j({}, Ya, {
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
    getModifierState: _i,
    button: 0,
    buttons: 0,
    relatedTarget: function(t) {
      return t.relatedTarget === void 0 ? t.fromElement === t.srcElement ? t.toElement : t.fromElement : t.relatedTarget;
    },
    movementX: function(t) {
      return "movementX" in t ? t.movementX : (t !== Qa && (Qa && t.type === "mousemove" ? (Ti = t.screenX - Qa.screenX, zi = t.screenY - Qa.screenY) : zi = Ti = 0, Qa = t), Ti);
    },
    movementY: function(t) {
      return "movementY" in t ? t.movementY : zi;
    }
  }), ds = Pt(Zu), Cy = j({}, Zu, { dataTransfer: 0 }), By = Pt(Cy), qy = j({}, Ya, { relatedTarget: 0 }), Ai = Pt(qy), Yy = j({}, De, {
    animationName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), Qy = Pt(Yy), Xy = j({}, De, {
    clipboardData: function(t) {
      return "clipboardData" in t ? t.clipboardData : window.clipboardData;
    }
  }), Gy = Pt(Xy), Zy = j({}, De, { data: 0 }), ys = Pt(Zy), Ly = {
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
  function _i() {
    return Jy;
  }
  var wy = j({}, Ya, {
    key: function(t) {
      if (t.key) {
        var l = Ly[t.key] || t.key;
        if (l !== "Unidentified") return l;
      }
      return t.type === "keypress" ? (t = Qu(t), t === 13 ? "Enter" : String.fromCharCode(t)) : t.type === "keydown" || t.type === "keyup" ? Vy[t.keyCode] || "Unidentified" : "";
    },
    code: 0,
    location: 0,
    ctrlKey: 0,
    shiftKey: 0,
    altKey: 0,
    metaKey: 0,
    repeat: 0,
    locale: 0,
    getModifierState: _i,
    charCode: function(t) {
      return t.type === "keypress" ? Qu(t) : 0;
    },
    keyCode: function(t) {
      return t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    },
    which: function(t) {
      return t.type === "keypress" ? Qu(t) : t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    }
  }), $y = Pt(wy), Wy = j({}, Zu, {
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
  }), ms = Pt(Wy), ky = j({}, Ya, {
    touches: 0,
    targetTouches: 0,
    changedTouches: 0,
    altKey: 0,
    metaKey: 0,
    ctrlKey: 0,
    shiftKey: 0,
    getModifierState: _i
  }), Fy = Pt(ky), Iy = j({}, De, {
    propertyName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), Py = Pt(Iy), t0 = j({}, Zu, {
    deltaX: function(t) {
      return "deltaX" in t ? t.deltaX : "wheelDeltaX" in t ? -t.wheelDeltaX : 0;
    },
    deltaY: function(t) {
      return "deltaY" in t ? t.deltaY : "wheelDeltaY" in t ? -t.wheelDeltaY : "wheelDelta" in t ? -t.wheelDelta : 0;
    },
    deltaZ: 0,
    deltaMode: 0
  }), l0 = Pt(t0), e0 = j({}, De, {
    newState: 0,
    oldState: 0
  }), a0 = Pt(e0), u0 = [9, 13, 27, 32], Ei = Bl && "CompositionEvent" in window, Xa = null;
  Bl && "documentMode" in document && (Xa = document.documentMode);
  var n0 = Bl && "TextEvent" in window && !Xa, hs = Bl && (!Ei || Xa && 8 < Xa && 11 >= Xa), vs = " ", gs = !1;
  function Ss(t, l) {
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
  function bs(t) {
    return t = t.detail, typeof t == "object" && "data" in t ? t.data : null;
  }
  var Pe = !1;
  function i0(t, l) {
    switch (t) {
      case "compositionend":
        return bs(l);
      case "keypress":
        return l.which !== 32 ? null : (gs = !0, vs);
      case "textInput":
        return t = l.data, t === vs && gs ? null : t;
      default:
        return null;
    }
  }
  function c0(t, l) {
    if (Pe)
      return t === "compositionend" || !Ei && Ss(t, l) ? (t = os(), Yu = pi = le = null, Pe = !1, t) : null;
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
        return hs && l.locale !== "ko" ? null : l.data;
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
  function ps(t) {
    var l = t && t.nodeName && t.nodeName.toLowerCase();
    return l === "input" ? !!f0[t.type] : l === "textarea";
  }
  function Ts(t, l, e, a) {
    Fe ? Ie ? Ie.push(a) : Ie = [a] : Fe = a, l = jn(l, "onChange"), 0 < l.length && (e = new Gu(
      "onChange",
      "change",
      null,
      e,
      a
    ), t.push({ event: e, listeners: l }));
  }
  var Ga = null, Za = null;
  function s0(t) {
    ud(t, 0);
  }
  function Lu(t) {
    var l = Ca(t);
    if (es(l)) return t;
  }
  function zs(t, l) {
    if (t === "change") return l;
  }
  var As = !1;
  if (Bl) {
    var Mi;
    if (Bl) {
      var Oi = "oninput" in document;
      if (!Oi) {
        var _s = document.createElement("div");
        _s.setAttribute("oninput", "return;"), Oi = typeof _s.oninput == "function";
      }
      Mi = Oi;
    } else Mi = !1;
    As = Mi && (!document.documentMode || 9 < document.documentMode);
  }
  function Es() {
    Ga && (Ga.detachEvent("onpropertychange", Ms), Za = Ga = null);
  }
  function Ms(t) {
    if (t.propertyName === "value" && Lu(Za)) {
      var l = [];
      Ts(
        l,
        Za,
        t,
        gi(t)
      ), ss(s0, l);
    }
  }
  function o0(t, l, e) {
    t === "focusin" ? (Es(), Ga = l, Za = e, Ga.attachEvent("onpropertychange", Ms)) : t === "focusout" && Es();
  }
  function r0(t) {
    if (t === "selectionchange" || t === "keyup" || t === "keydown")
      return Lu(Za);
  }
  function d0(t, l) {
    if (t === "click") return Lu(l);
  }
  function y0(t, l) {
    if (t === "input" || t === "change")
      return Lu(l);
  }
  function m0(t, l) {
    return t === l && (t !== 0 || 1 / t === 1 / l) || t !== t && l !== l;
  }
  var fl = typeof Object.is == "function" ? Object.is : m0;
  function La(t, l) {
    if (fl(t, l)) return !0;
    if (typeof t != "object" || t === null || typeof l != "object" || l === null)
      return !1;
    var e = Object.keys(t), a = Object.keys(l);
    if (e.length !== a.length) return !1;
    for (a = 0; a < e.length; a++) {
      var u = e[a];
      if (!ui.call(l, u) || !fl(t[u], l[u]))
        return !1;
    }
    return !0;
  }
  function Os(t) {
    for (; t && t.firstChild; ) t = t.firstChild;
    return t;
  }
  function Ds(t, l) {
    var e = Os(t);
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
      e = Os(e);
    }
  }
  function xs(t, l) {
    return t && l ? t === l ? !0 : t && t.nodeType === 3 ? !1 : l && l.nodeType === 3 ? xs(t, l.parentNode) : "contains" in t ? t.contains(l) : t.compareDocumentPosition ? !!(t.compareDocumentPosition(l) & 16) : !1 : !1;
  }
  function Us(t) {
    t = t != null && t.ownerDocument != null && t.ownerDocument.defaultView != null ? t.ownerDocument.defaultView : window;
    for (var l = Bu(t.document); l instanceof t.HTMLIFrameElement; ) {
      try {
        var e = typeof l.contentWindow.location.href == "string";
      } catch {
        e = !1;
      }
      if (e) t = l.contentWindow;
      else break;
      l = Bu(t.document);
    }
    return l;
  }
  function Di(t) {
    var l = t && t.nodeName && t.nodeName.toLowerCase();
    return l && (l === "input" && (t.type === "text" || t.type === "search" || t.type === "tel" || t.type === "url" || t.type === "password") || l === "textarea" || t.contentEditable === "true");
  }
  var h0 = Bl && "documentMode" in document && 11 >= document.documentMode, ta = null, xi = null, Va = null, Ui = !1;
  function Rs(t, l, e) {
    var a = e.window === e ? e.document : e.nodeType === 9 ? e : e.ownerDocument;
    Ui || ta == null || ta !== Bu(a) || (a = ta, "selectionStart" in a && Di(a) ? a = { start: a.selectionStart, end: a.selectionEnd } : (a = (a.ownerDocument && a.ownerDocument.defaultView || window).getSelection(), a = {
      anchorNode: a.anchorNode,
      anchorOffset: a.anchorOffset,
      focusNode: a.focusNode,
      focusOffset: a.focusOffset
    }), Va && La(Va, a) || (Va = a, a = jn(xi, "onSelect"), 0 < a.length && (l = new Gu(
      "onSelect",
      "select",
      null,
      l,
      e
    ), t.push({ event: l, listeners: a }), l.target = ta)));
  }
  function xe(t, l) {
    var e = {};
    return e[t.toLowerCase()] = l.toLowerCase(), e["Webkit" + t] = "webkit" + l, e["Moz" + t] = "moz" + l, e;
  }
  var la = {
    animationend: xe("Animation", "AnimationEnd"),
    animationiteration: xe("Animation", "AnimationIteration"),
    animationstart: xe("Animation", "AnimationStart"),
    transitionrun: xe("Transition", "TransitionRun"),
    transitionstart: xe("Transition", "TransitionStart"),
    transitioncancel: xe("Transition", "TransitionCancel"),
    transitionend: xe("Transition", "TransitionEnd")
  }, Ri = {}, js = {};
  Bl && (js = document.createElement("div").style, "AnimationEvent" in window || (delete la.animationend.animation, delete la.animationiteration.animation, delete la.animationstart.animation), "TransitionEvent" in window || delete la.transitionend.transition);
  function Ue(t) {
    if (Ri[t]) return Ri[t];
    if (!la[t]) return t;
    var l = la[t], e;
    for (e in l)
      if (l.hasOwnProperty(e) && e in js)
        return Ri[t] = l[e];
    return t;
  }
  var Ns = Ue("animationend"), Hs = Ue("animationiteration"), Cs = Ue("animationstart"), v0 = Ue("transitionrun"), g0 = Ue("transitionstart"), S0 = Ue("transitioncancel"), Bs = Ue("transitionend"), qs = /* @__PURE__ */ new Map(), ji = "abort auxClick beforeToggle cancel canPlay canPlayThrough click close contextMenu copy cut drag dragEnd dragEnter dragExit dragLeave dragOver dragStart drop durationChange emptied encrypted ended error gotPointerCapture input invalid keyDown keyPress keyUp load loadedData loadedMetadata loadStart lostPointerCapture mouseDown mouseMove mouseOut mouseOver mouseUp paste pause play playing pointerCancel pointerDown pointerMove pointerOut pointerOver pointerUp progress rateChange reset resize seeked seeking stalled submit suspend timeUpdate touchCancel touchEnd touchStart volumeChange scroll toggle touchMove waiting wheel".split(
    " "
  );
  ji.push("scrollEnd");
  function Ol(t, l) {
    qs.set(t, l), Oe(l, [t]);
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
  }, Sl = [], ea = 0, Ni = 0;
  function Ku() {
    for (var t = ea, l = Ni = ea = 0; l < t; ) {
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
      n !== 0 && Ys(e, u, n);
    }
  }
  function Ju(t, l, e, a) {
    Sl[ea++] = t, Sl[ea++] = l, Sl[ea++] = e, Sl[ea++] = a, Ni |= a, t.lanes |= a, t = t.alternate, t !== null && (t.lanes |= a);
  }
  function Hi(t, l, e, a) {
    return Ju(t, l, e, a), wu(t);
  }
  function Re(t, l) {
    return Ju(t, null, null, l), wu(t);
  }
  function Ys(t, l, e) {
    t.lanes |= e;
    var a = t.alternate;
    a !== null && (a.lanes |= e);
    for (var u = !1, n = t.return; n !== null; )
      n.childLanes |= e, a = n.alternate, a !== null && (a.childLanes |= e), n.tag === 22 && (t = n.stateNode, t === null || t._visibility & 1 || (u = !0)), t = n, n = n.return;
    return t.tag === 3 ? (n = t.stateNode, u && l !== null && (u = 31 - cl(e), t = n.hiddenUpdates, a = t[u], a === null ? t[u] = [l] : a.push(l), l.lane = e | 536870912), n) : null;
  }
  function wu(t) {
    if (50 < du)
      throw du = 0, Lc = null, Error(s(185));
    for (var l = t.return; l !== null; )
      t = l, l = t.return;
    return t.tag === 3 ? t.stateNode : null;
  }
  var aa = {};
  function b0(t, l, e, a) {
    this.tag = t, this.key = e, this.sibling = this.child = this.return = this.stateNode = this.type = this.elementType = null, this.index = 0, this.refCleanup = this.ref = null, this.pendingProps = l, this.dependencies = this.memoizedState = this.updateQueue = this.memoizedProps = null, this.mode = a, this.subtreeFlags = this.flags = 0, this.deletions = null, this.childLanes = this.lanes = 0, this.alternate = null;
  }
  function sl(t, l, e, a) {
    return new b0(t, l, e, a);
  }
  function Ci(t) {
    return t = t.prototype, !(!t || !t.isReactComponent);
  }
  function ql(t, l) {
    var e = t.alternate;
    return e === null ? (e = sl(
      t.tag,
      l,
      t.key,
      t.mode
    ), e.elementType = t.elementType, e.type = t.type, e.stateNode = t.stateNode, e.alternate = t, t.alternate = e) : (e.pendingProps = l, e.type = t.type, e.flags = 0, e.subtreeFlags = 0, e.deletions = null), e.flags = t.flags & 65011712, e.childLanes = t.childLanes, e.lanes = t.lanes, e.child = t.child, e.memoizedProps = t.memoizedProps, e.memoizedState = t.memoizedState, e.updateQueue = t.updateQueue, l = t.dependencies, e.dependencies = l === null ? null : { lanes: l.lanes, firstContext: l.firstContext }, e.sibling = t.sibling, e.index = t.index, e.ref = t.ref, e.refCleanup = t.refCleanup, e;
  }
  function Qs(t, l) {
    t.flags &= 65011714;
    var e = t.alternate;
    return e === null ? (t.childLanes = 0, t.lanes = l, t.child = null, t.subtreeFlags = 0, t.memoizedProps = null, t.memoizedState = null, t.updateQueue = null, t.dependencies = null, t.stateNode = null) : (t.childLanes = e.childLanes, t.lanes = e.lanes, t.child = e.child, t.subtreeFlags = 0, t.deletions = null, t.memoizedProps = e.memoizedProps, t.memoizedState = e.memoizedState, t.updateQueue = e.updateQueue, t.type = e.type, l = e.dependencies, t.dependencies = l === null ? null : {
      lanes: l.lanes,
      firstContext: l.firstContext
    }), t;
  }
  function $u(t, l, e, a, u, n) {
    var i = 0;
    if (a = t, typeof t == "function") Ci(t) && (i = 1);
    else if (typeof t == "string")
      i = _m(
        t,
        e,
        Q.current
      ) ? 26 : t === "html" || t === "head" || t === "body" ? 27 : 5;
    else
      t: switch (t) {
        case $t:
          return t = sl(31, e, l, u), t.elementType = $t, t.lanes = n, t;
        case dt:
          return je(e.children, u, n, l);
        case Qt:
          i = 8, u |= 24;
          break;
        case zt:
          return t = sl(12, e, l, u | 2), t.elementType = zt, t.lanes = n, t;
        case At:
          return t = sl(13, e, l, u), t.elementType = At, t.lanes = n, t;
        case J:
          return t = sl(19, e, l, u), t.elementType = J, t.lanes = n, t;
        default:
          if (typeof t == "object" && t !== null)
            switch (t.$$typeof) {
              case ut:
                i = 10;
                break t;
              case Et:
                i = 9;
                break t;
              case F:
                i = 11;
                break t;
              case H:
                i = 14;
                break t;
              case jt:
                i = 16, a = null;
                break t;
            }
          i = 29, e = Error(
            s(130, t === null ? "null" : typeof t, "")
          ), a = null;
      }
    return l = sl(i, e, l, u), l.elementType = t, l.type = a, l.lanes = n, l;
  }
  function je(t, l, e, a) {
    return t = sl(7, t, a, l), t.lanes = e, t;
  }
  function Bi(t, l, e) {
    return t = sl(6, t, null, l), t.lanes = e, t;
  }
  function Xs(t) {
    var l = sl(18, null, null, 0);
    return l.stateNode = t, l;
  }
  function qi(t, l, e) {
    return l = sl(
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
  var Gs = /* @__PURE__ */ new WeakMap();
  function bl(t, l) {
    if (typeof t == "object" && t !== null) {
      var e = Gs.get(t);
      return e !== void 0 ? e : (l = {
        value: t,
        source: l,
        stack: Xf(l)
      }, Gs.set(t, l), l);
    }
    return {
      value: t,
      source: l,
      stack: Xf(l)
    };
  }
  var ua = [], na = 0, Wu = null, Ka = 0, pl = [], Tl = 0, ee = null, Ul = 1, Rl = "";
  function Yl(t, l) {
    ua[na++] = Ka, ua[na++] = Wu, Wu = t, Ka = l;
  }
  function Zs(t, l, e) {
    pl[Tl++] = Ul, pl[Tl++] = Rl, pl[Tl++] = ee, ee = t;
    var a = Ul;
    t = Rl;
    var u = 32 - cl(a) - 1;
    a &= ~(1 << u), e += 1;
    var n = 32 - cl(l) + u;
    if (30 < n) {
      var i = u - u % 5;
      n = (a & (1 << i) - 1).toString(32), a >>= i, u -= i, Ul = 1 << 32 - cl(l) + u | e << u | a, Rl = n + t;
    } else
      Ul = 1 << n | e << u | a, Rl = t;
  }
  function Yi(t) {
    t.return !== null && (Yl(t, 1), Zs(t, 1, 0));
  }
  function Qi(t) {
    for (; t === Wu; )
      Wu = ua[--na], ua[na] = null, Ka = ua[--na], ua[na] = null;
    for (; t === ee; )
      ee = pl[--Tl], pl[Tl] = null, Rl = pl[--Tl], pl[Tl] = null, Ul = pl[--Tl], pl[Tl] = null;
  }
  function Ls(t, l) {
    pl[Tl++] = Ul, pl[Tl++] = Rl, pl[Tl++] = ee, Ul = l.id, Rl = l.overflow, ee = t;
  }
  var Lt = null, pt = null, at = !1, ae = null, zl = !1, Xi = Error(s(519));
  function ue(t) {
    var l = Error(
      s(
        418,
        1 < arguments.length && arguments[1] !== void 0 && arguments[1] ? "text" : "HTML",
        ""
      )
    );
    throw Ja(bl(l, t)), Xi;
  }
  function Vs(t) {
    var l = t.stateNode, e = t.type, a = t.memoizedProps;
    switch (l[Zt] = t, l[It] = a, e) {
      case "dialog":
        tt("cancel", l), tt("close", l);
        break;
      case "iframe":
      case "object":
      case "embed":
        tt("load", l);
        break;
      case "video":
      case "audio":
        for (e = 0; e < mu.length; e++)
          tt(mu[e], l);
        break;
      case "source":
        tt("error", l);
        break;
      case "img":
      case "image":
      case "link":
        tt("error", l), tt("load", l);
        break;
      case "details":
        tt("toggle", l);
        break;
      case "input":
        tt("invalid", l), as(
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
        tt("invalid", l);
        break;
      case "textarea":
        tt("invalid", l), ns(l, a.value, a.defaultValue, a.children);
    }
    e = a.children, typeof e != "string" && typeof e != "number" && typeof e != "bigint" || l.textContent === "" + e || a.suppressHydrationWarning === !0 || fd(l.textContent, e) ? (a.popover != null && (tt("beforetoggle", l), tt("toggle", l)), a.onScroll != null && tt("scroll", l), a.onScrollEnd != null && tt("scrollend", l), a.onClick != null && (l.onclick = Cl), l = !0) : l = !1, l || ue(t, !0);
  }
  function Ks(t) {
    for (Lt = t.return; Lt; )
      switch (Lt.tag) {
        case 5:
        case 31:
        case 13:
          zl = !1;
          return;
        case 27:
        case 3:
          zl = !0;
          return;
        default:
          Lt = Lt.return;
      }
  }
  function ia(t) {
    if (t !== Lt) return !1;
    if (!at) return Ks(t), at = !0, !1;
    var l = t.tag, e;
    if ((e = l !== 3 && l !== 27) && ((e = l === 5) && (e = t.type, e = !(e !== "form" && e !== "button") || uf(t.type, t.memoizedProps)), e = !e), e && pt && ue(t), Ks(t), l === 13) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(s(317));
      pt = gd(t);
    } else if (l === 31) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(s(317));
      pt = gd(t);
    } else
      l === 27 ? (l = pt, Se(t.type) ? (t = of, of = null, pt = t) : pt = l) : pt = Lt ? _l(t.stateNode.nextSibling) : null;
    return !0;
  }
  function Ne() {
    pt = Lt = null, at = !1;
  }
  function Gi() {
    var t = ae;
    return t !== null && (al === null ? al = t : al.push.apply(
      al,
      t
    ), ae = null), t;
  }
  function Ja(t) {
    ae === null ? ae = [t] : ae.push(t);
  }
  var Zi = y(null), He = null, Ql = null;
  function ne(t, l, e) {
    N(Zi, l._currentValue), l._currentValue = e;
  }
  function Xl(t) {
    t._currentValue = Zi.current, M(Zi);
  }
  function Li(t, l, e) {
    for (; t !== null; ) {
      var a = t.alternate;
      if ((t.childLanes & l) !== l ? (t.childLanes |= l, a !== null && (a.childLanes |= l)) : a !== null && (a.childLanes & l) !== l && (a.childLanes |= l), t === e) break;
      t = t.return;
    }
  }
  function Vi(t, l, e, a) {
    var u = t.child;
    for (u !== null && (u.return = t); u !== null; ) {
      var n = u.dependencies;
      if (n !== null) {
        var i = u.child;
        n = n.firstContext;
        t: for (; n !== null; ) {
          var c = n;
          n = u;
          for (var o = 0; o < l.length; o++)
            if (c.context === l[o]) {
              n.lanes |= e, c = n.alternate, c !== null && (c.lanes |= e), Li(
                n.return,
                e,
                t
              ), a || (i = null);
              break t;
            }
          n = c.next;
        }
      } else if (u.tag === 18) {
        if (i = u.return, i === null) throw Error(s(341));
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
  function ca(t, l, e, a) {
    t = null;
    for (var u = l, n = !1; u !== null; ) {
      if (!n) {
        if ((u.flags & 524288) !== 0) n = !0;
        else if ((u.flags & 262144) !== 0) break;
      }
      if (u.tag === 10) {
        var i = u.alternate;
        if (i === null) throw Error(s(387));
        if (i = i.memoizedProps, i !== null) {
          var c = u.type;
          fl(u.pendingProps.value, i.value) || (t !== null ? t.push(c) : t = [c]);
        }
      } else if (u === rt.current) {
        if (i = u.alternate, i === null) throw Error(s(387));
        i.memoizedState.memoizedState !== u.memoizedState.memoizedState && (t !== null ? t.push(bu) : t = [bu]);
      }
      u = u.return;
    }
    t !== null && Vi(
      l,
      t,
      e,
      a
    ), l.flags |= 262144;
  }
  function ku(t) {
    for (t = t.firstContext; t !== null; ) {
      if (!fl(
        t.context._currentValue,
        t.memoizedValue
      ))
        return !0;
      t = t.next;
    }
    return !1;
  }
  function Ce(t) {
    He = t, Ql = null, t = t.dependencies, t !== null && (t.firstContext = null);
  }
  function Vt(t) {
    return Js(He, t);
  }
  function Fu(t, l) {
    return He === null && Ce(t), Js(t, l);
  }
  function Js(t, l) {
    var e = l._currentValue;
    if (l = { context: l, memoizedValue: e, next: null }, Ql === null) {
      if (t === null) throw Error(s(308));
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
  }, T0 = f.unstable_scheduleCallback, z0 = f.unstable_NormalPriority, Nt = {
    $$typeof: ut,
    Consumer: null,
    Provider: null,
    _currentValue: null,
    _currentValue2: null,
    _threadCount: 0
  };
  function Ki() {
    return {
      controller: new p0(),
      data: /* @__PURE__ */ new Map(),
      refCount: 0
    };
  }
  function wa(t) {
    t.refCount--, t.refCount === 0 && T0(z0, function() {
      t.controller.abort();
    });
  }
  var $a = null, Ji = 0, fa = 0, sa = null;
  function A0(t, l) {
    if ($a === null) {
      var e = $a = [];
      Ji = 0, fa = Wc(), sa = {
        status: "pending",
        value: void 0,
        then: function(a) {
          e.push(a);
        }
      };
    }
    return Ji++, l.then(ws, ws), l;
  }
  function ws() {
    if (--Ji === 0 && $a !== null) {
      sa !== null && (sa.status = "fulfilled");
      var t = $a;
      $a = null, fa = 0, sa = null;
      for (var l = 0; l < t.length; l++) (0, t[l])();
    }
  }
  function _0(t, l) {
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
  var $s = p.S;
  p.S = function(t, l) {
    jr = nl(), typeof l == "object" && l !== null && typeof l.then == "function" && A0(t, l), $s !== null && $s(t, l);
  };
  var Be = y(null);
  function wi() {
    var t = Be.current;
    return t !== null ? t : bt.pooledCache;
  }
  function Iu(t, l) {
    l === null ? N(Be, Be.current) : N(Be, l.pool);
  }
  function Ws() {
    var t = wi();
    return t === null ? null : { parent: Nt._currentValue, pool: t };
  }
  var oa = Error(s(460)), $i = Error(s(474)), Pu = Error(s(542)), tn = { then: function() {
  } };
  function ks(t) {
    return t = t.status, t === "fulfilled" || t === "rejected";
  }
  function Fs(t, l, e) {
    switch (e = t[e], e === void 0 ? t.push(l) : e !== l && (l.then(Cl, Cl), l = e), l.status) {
      case "fulfilled":
        return l.value;
      case "rejected":
        throw t = l.reason, Ps(t), t;
      default:
        if (typeof l.status == "string") l.then(Cl, Cl);
        else {
          if (t = bt, t !== null && 100 < t.shellSuspendCounter)
            throw Error(s(482));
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
            throw t = l.reason, Ps(t), t;
        }
        throw Ye = l, oa;
    }
  }
  function qe(t) {
    try {
      var l = t._init;
      return l(t._payload);
    } catch (e) {
      throw e !== null && typeof e == "object" && typeof e.then == "function" ? (Ye = e, oa) : e;
    }
  }
  var Ye = null;
  function Is() {
    if (Ye === null) throw Error(s(459));
    var t = Ye;
    return Ye = null, t;
  }
  function Ps(t) {
    if (t === oa || t === Pu)
      throw Error(s(483));
  }
  var ra = null, Wa = 0;
  function ln(t) {
    var l = Wa;
    return Wa += 1, ra === null && (ra = []), Fs(ra, t, l);
  }
  function ka(t, l) {
    l = l.props.ref, t.ref = l !== void 0 ? l : null;
  }
  function en(t, l) {
    throw l.$$typeof === q ? Error(s(525)) : (t = Object.prototype.toString.call(l), Error(
      s(
        31,
        t === "[object Object]" ? "object with keys {" + Object.keys(l).join(", ") + "}" : t
      )
    ));
  }
  function to(t) {
    function l(m, d) {
      if (t) {
        var h = m.deletions;
        h === null ? (m.deletions = [d], m.flags |= 16) : h.push(d);
      }
    }
    function e(m, d) {
      if (!t) return null;
      for (; d !== null; )
        l(m, d), d = d.sibling;
      return null;
    }
    function a(m) {
      for (var d = /* @__PURE__ */ new Map(); m !== null; )
        m.key !== null ? d.set(m.key, m) : d.set(m.index, m), m = m.sibling;
      return d;
    }
    function u(m, d) {
      return m = ql(m, d), m.index = 0, m.sibling = null, m;
    }
    function n(m, d, h) {
      return m.index = h, t ? (h = m.alternate, h !== null ? (h = h.index, h < d ? (m.flags |= 67108866, d) : h) : (m.flags |= 67108866, d)) : (m.flags |= 1048576, d);
    }
    function i(m) {
      return t && m.alternate === null && (m.flags |= 67108866), m;
    }
    function c(m, d, h, E) {
      return d === null || d.tag !== 6 ? (d = Bi(h, m.mode, E), d.return = m, d) : (d = u(d, h), d.return = m, d);
    }
    function o(m, d, h, E) {
      var L = h.type;
      return L === dt ? _(
        m,
        d,
        h.props.children,
        E,
        h.key
      ) : d !== null && (d.elementType === L || typeof L == "object" && L !== null && L.$$typeof === jt && qe(L) === d.type) ? (d = u(d, h.props), ka(d, h), d.return = m, d) : (d = $u(
        h.type,
        h.key,
        h.props,
        null,
        m.mode,
        E
      ), ka(d, h), d.return = m, d);
    }
    function v(m, d, h, E) {
      return d === null || d.tag !== 4 || d.stateNode.containerInfo !== h.containerInfo || d.stateNode.implementation !== h.implementation ? (d = qi(h, m.mode, E), d.return = m, d) : (d = u(d, h.children || []), d.return = m, d);
    }
    function _(m, d, h, E, L) {
      return d === null || d.tag !== 7 ? (d = je(
        h,
        m.mode,
        E,
        L
      ), d.return = m, d) : (d = u(d, h), d.return = m, d);
    }
    function O(m, d, h) {
      if (typeof d == "string" && d !== "" || typeof d == "number" || typeof d == "bigint")
        return d = Bi(
          "" + d,
          m.mode,
          h
        ), d.return = m, d;
      if (typeof d == "object" && d !== null) {
        switch (d.$$typeof) {
          case ct:
            return h = $u(
              d.type,
              d.key,
              d.props,
              null,
              m.mode,
              h
            ), ka(h, d), h.return = m, h;
          case ht:
            return d = qi(
              d,
              m.mode,
              h
            ), d.return = m, d;
          case jt:
            return d = qe(d), O(m, d, h);
        }
        if (x(d) || Mt(d))
          return d = je(
            d,
            m.mode,
            h,
            null
          ), d.return = m, d;
        if (typeof d.then == "function")
          return O(m, ln(d), h);
        if (d.$$typeof === ut)
          return O(
            m,
            Fu(m, d),
            h
          );
        en(m, d);
      }
      return null;
    }
    function g(m, d, h, E) {
      var L = d !== null ? d.key : null;
      if (typeof h == "string" && h !== "" || typeof h == "number" || typeof h == "bigint")
        return L !== null ? null : c(m, d, "" + h, E);
      if (typeof h == "object" && h !== null) {
        switch (h.$$typeof) {
          case ct:
            return h.key === L ? o(m, d, h, E) : null;
          case ht:
            return h.key === L ? v(m, d, h, E) : null;
          case jt:
            return h = qe(h), g(m, d, h, E);
        }
        if (x(h) || Mt(h))
          return L !== null ? null : _(m, d, h, E, null);
        if (typeof h.then == "function")
          return g(
            m,
            d,
            ln(h),
            E
          );
        if (h.$$typeof === ut)
          return g(
            m,
            d,
            Fu(m, h),
            E
          );
        en(m, h);
      }
      return null;
    }
    function S(m, d, h, E, L) {
      if (typeof E == "string" && E !== "" || typeof E == "number" || typeof E == "bigint")
        return m = m.get(h) || null, c(d, m, "" + E, L);
      if (typeof E == "object" && E !== null) {
        switch (E.$$typeof) {
          case ct:
            return m = m.get(
              E.key === null ? h : E.key
            ) || null, o(d, m, E, L);
          case ht:
            return m = m.get(
              E.key === null ? h : E.key
            ) || null, v(d, m, E, L);
          case jt:
            return E = qe(E), S(
              m,
              d,
              h,
              E,
              L
            );
        }
        if (x(E) || Mt(E))
          return m = m.get(h) || null, _(d, m, E, L, null);
        if (typeof E.then == "function")
          return S(
            m,
            d,
            h,
            ln(E),
            L
          );
        if (E.$$typeof === ut)
          return S(
            m,
            d,
            h,
            Fu(d, E),
            L
          );
        en(d, E);
      }
      return null;
    }
    function C(m, d, h, E) {
      for (var L = null, nt = null, X = d, k = d = 0, et = null; X !== null && k < h.length; k++) {
        X.index > k ? (et = X, X = null) : et = X.sibling;
        var it = g(
          m,
          X,
          h[k],
          E
        );
        if (it === null) {
          X === null && (X = et);
          break;
        }
        t && X && it.alternate === null && l(m, X), d = n(it, d, k), nt === null ? L = it : nt.sibling = it, nt = it, X = et;
      }
      if (k === h.length)
        return e(m, X), at && Yl(m, k), L;
      if (X === null) {
        for (; k < h.length; k++)
          X = O(m, h[k], E), X !== null && (d = n(
            X,
            d,
            k
          ), nt === null ? L = X : nt.sibling = X, nt = X);
        return at && Yl(m, k), L;
      }
      for (X = a(X); k < h.length; k++)
        et = S(
          X,
          m,
          k,
          h[k],
          E
        ), et !== null && (t && et.alternate !== null && X.delete(
          et.key === null ? k : et.key
        ), d = n(
          et,
          d,
          k
        ), nt === null ? L = et : nt.sibling = et, nt = et);
      return t && X.forEach(function(Ae) {
        return l(m, Ae);
      }), at && Yl(m, k), L;
    }
    function K(m, d, h, E) {
      if (h == null) throw Error(s(151));
      for (var L = null, nt = null, X = d, k = d = 0, et = null, it = h.next(); X !== null && !it.done; k++, it = h.next()) {
        X.index > k ? (et = X, X = null) : et = X.sibling;
        var Ae = g(m, X, it.value, E);
        if (Ae === null) {
          X === null && (X = et);
          break;
        }
        t && X && Ae.alternate === null && l(m, X), d = n(Ae, d, k), nt === null ? L = Ae : nt.sibling = Ae, nt = Ae, X = et;
      }
      if (it.done)
        return e(m, X), at && Yl(m, k), L;
      if (X === null) {
        for (; !it.done; k++, it = h.next())
          it = O(m, it.value, E), it !== null && (d = n(it, d, k), nt === null ? L = it : nt.sibling = it, nt = it);
        return at && Yl(m, k), L;
      }
      for (X = a(X); !it.done; k++, it = h.next())
        it = S(X, m, k, it.value, E), it !== null && (t && it.alternate !== null && X.delete(it.key === null ? k : it.key), d = n(it, d, k), nt === null ? L = it : nt.sibling = it, nt = it);
      return t && X.forEach(function(Cm) {
        return l(m, Cm);
      }), at && Yl(m, k), L;
    }
    function St(m, d, h, E) {
      if (typeof h == "object" && h !== null && h.type === dt && h.key === null && (h = h.props.children), typeof h == "object" && h !== null) {
        switch (h.$$typeof) {
          case ct:
            t: {
              for (var L = h.key; d !== null; ) {
                if (d.key === L) {
                  if (L = h.type, L === dt) {
                    if (d.tag === 7) {
                      e(
                        m,
                        d.sibling
                      ), E = u(
                        d,
                        h.props.children
                      ), E.return = m, m = E;
                      break t;
                    }
                  } else if (d.elementType === L || typeof L == "object" && L !== null && L.$$typeof === jt && qe(L) === d.type) {
                    e(
                      m,
                      d.sibling
                    ), E = u(d, h.props), ka(E, h), E.return = m, m = E;
                    break t;
                  }
                  e(m, d);
                  break;
                } else l(m, d);
                d = d.sibling;
              }
              h.type === dt ? (E = je(
                h.props.children,
                m.mode,
                E,
                h.key
              ), E.return = m, m = E) : (E = $u(
                h.type,
                h.key,
                h.props,
                null,
                m.mode,
                E
              ), ka(E, h), E.return = m, m = E);
            }
            return i(m);
          case ht:
            t: {
              for (L = h.key; d !== null; ) {
                if (d.key === L)
                  if (d.tag === 4 && d.stateNode.containerInfo === h.containerInfo && d.stateNode.implementation === h.implementation) {
                    e(
                      m,
                      d.sibling
                    ), E = u(d, h.children || []), E.return = m, m = E;
                    break t;
                  } else {
                    e(m, d);
                    break;
                  }
                else l(m, d);
                d = d.sibling;
              }
              E = qi(h, m.mode, E), E.return = m, m = E;
            }
            return i(m);
          case jt:
            return h = qe(h), St(
              m,
              d,
              h,
              E
            );
        }
        if (x(h))
          return C(
            m,
            d,
            h,
            E
          );
        if (Mt(h)) {
          if (L = Mt(h), typeof L != "function") throw Error(s(150));
          return h = L.call(h), K(
            m,
            d,
            h,
            E
          );
        }
        if (typeof h.then == "function")
          return St(
            m,
            d,
            ln(h),
            E
          );
        if (h.$$typeof === ut)
          return St(
            m,
            d,
            Fu(m, h),
            E
          );
        en(m, h);
      }
      return typeof h == "string" && h !== "" || typeof h == "number" || typeof h == "bigint" ? (h = "" + h, d !== null && d.tag === 6 ? (e(m, d.sibling), E = u(d, h), E.return = m, m = E) : (e(m, d), E = Bi(h, m.mode, E), E.return = m, m = E), i(m)) : e(m, d);
    }
    return function(m, d, h, E) {
      try {
        Wa = 0;
        var L = St(
          m,
          d,
          h,
          E
        );
        return ra = null, L;
      } catch (X) {
        if (X === oa || X === Pu) throw X;
        var nt = sl(29, X, null, m.mode);
        return nt.lanes = E, nt.return = m, nt;
      }
    };
  }
  var Qe = to(!0), lo = to(!1), ie = !1;
  function Wi(t) {
    t.updateQueue = {
      baseState: t.memoizedState,
      firstBaseUpdate: null,
      lastBaseUpdate: null,
      shared: { pending: null, lanes: 0, hiddenCallbacks: null },
      callbacks: null
    };
  }
  function ki(t, l) {
    t = t.updateQueue, l.updateQueue === t && (l.updateQueue = {
      baseState: t.baseState,
      firstBaseUpdate: t.firstBaseUpdate,
      lastBaseUpdate: t.lastBaseUpdate,
      shared: t.shared,
      callbacks: null
    });
  }
  function ce(t) {
    return { lane: t, tag: 0, payload: null, callback: null, next: null };
  }
  function fe(t, l, e) {
    var a = t.updateQueue;
    if (a === null) return null;
    if (a = a.shared, (ot & 2) !== 0) {
      var u = a.pending;
      return u === null ? l.next = l : (l.next = u.next, u.next = l), a.pending = l, l = wu(t), Ys(t, null, e), l;
    }
    return Ju(t, a, l, e), wu(t);
  }
  function Fa(t, l, e) {
    if (l = l.updateQueue, l !== null && (l = l.shared, (e & 4194048) !== 0)) {
      var a = l.lanes;
      a &= t.pendingLanes, e |= a, l.lanes = e, Jf(t, e);
    }
  }
  function Fi(t, l) {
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
  var Ii = !1;
  function Ia() {
    if (Ii) {
      var t = sa;
      if (t !== null) throw t;
    }
  }
  function Pa(t, l, e, a) {
    Ii = !1;
    var u = t.updateQueue;
    ie = !1;
    var n = u.firstBaseUpdate, i = u.lastBaseUpdate, c = u.shared.pending;
    if (c !== null) {
      u.shared.pending = null;
      var o = c, v = o.next;
      o.next = null, i === null ? n = v : i.next = v, i = o;
      var _ = t.alternate;
      _ !== null && (_ = _.updateQueue, c = _.lastBaseUpdate, c !== i && (c === null ? _.firstBaseUpdate = v : c.next = v, _.lastBaseUpdate = o));
    }
    if (n !== null) {
      var O = u.baseState;
      i = 0, _ = v = o = null, c = n;
      do {
        var g = c.lane & -536870913, S = g !== c.lane;
        if (S ? (lt & g) === g : (a & g) === g) {
          g !== 0 && g === fa && (Ii = !0), _ !== null && (_ = _.next = {
            lane: 0,
            tag: c.tag,
            payload: c.payload,
            callback: null,
            next: null
          });
          t: {
            var C = t, K = c;
            g = l;
            var St = e;
            switch (K.tag) {
              case 1:
                if (C = K.payload, typeof C == "function") {
                  O = C.call(St, O, g);
                  break t;
                }
                O = C;
                break t;
              case 3:
                C.flags = C.flags & -65537 | 128;
              case 0:
                if (C = K.payload, g = typeof C == "function" ? C.call(St, O, g) : C, g == null) break t;
                O = j({}, O, g);
                break t;
              case 2:
                ie = !0;
            }
          }
          g = c.callback, g !== null && (t.flags |= 64, S && (t.flags |= 8192), S = u.callbacks, S === null ? u.callbacks = [g] : S.push(g));
        } else
          S = {
            lane: g,
            tag: c.tag,
            payload: c.payload,
            callback: c.callback,
            next: null
          }, _ === null ? (v = _ = S, o = O) : _ = _.next = S, i |= g;
        if (c = c.next, c === null) {
          if (c = u.shared.pending, c === null)
            break;
          S = c, c = S.next, S.next = null, u.lastBaseUpdate = S, u.shared.pending = null;
        }
      } while (!0);
      _ === null && (o = O), u.baseState = o, u.firstBaseUpdate = v, u.lastBaseUpdate = _, n === null && (u.shared.lanes = 0), ye |= i, t.lanes = i, t.memoizedState = O;
    }
  }
  function eo(t, l) {
    if (typeof t != "function")
      throw Error(s(191, t));
    t.call(l);
  }
  function ao(t, l) {
    var e = t.callbacks;
    if (e !== null)
      for (t.callbacks = null, t = 0; t < e.length; t++)
        eo(e[t], l);
  }
  var da = y(null), an = y(0);
  function uo(t, l) {
    t = Wl, N(an, t), N(da, l), Wl = t | l.baseLanes;
  }
  function Pi() {
    N(an, Wl), N(da, da.current);
  }
  function tc() {
    Wl = an.current, M(da), M(an);
  }
  var ol = y(null), Al = null;
  function se(t) {
    var l = t.alternate;
    N(Ut, Ut.current & 1), N(ol, t), Al === null && (l === null || da.current !== null || l.memoizedState !== null) && (Al = t);
  }
  function lc(t) {
    N(Ut, Ut.current), N(ol, t), Al === null && (Al = t);
  }
  function no(t) {
    t.tag === 22 ? (N(Ut, Ut.current), N(ol, t), Al === null && (Al = t)) : oe();
  }
  function oe() {
    N(Ut, Ut.current), N(ol, ol.current);
  }
  function rl(t) {
    M(ol), Al === t && (Al = null), M(Ut);
  }
  var Ut = y(0);
  function un(t) {
    for (var l = t; l !== null; ) {
      if (l.tag === 13) {
        var e = l.memoizedState;
        if (e !== null && (e = e.dehydrated, e === null || ff(e) || sf(e)))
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
  var Gl = 0, W = null, vt = null, Ht = null, nn = !1, ya = !1, Xe = !1, cn = 0, tu = 0, ma = null, E0 = 0;
  function Ot() {
    throw Error(s(321));
  }
  function ec(t, l) {
    if (l === null) return !1;
    for (var e = 0; e < l.length && e < t.length; e++)
      if (!fl(t[e], l[e])) return !1;
    return !0;
  }
  function ac(t, l, e, a, u, n) {
    return Gl = n, W = l, l.memoizedState = null, l.updateQueue = null, l.lanes = 0, p.H = t === null || t.memoizedState === null ? Lo : Sc, Xe = !1, n = e(a, u), Xe = !1, ya && (n = co(
      l,
      e,
      a,
      u
    )), io(t), n;
  }
  function io(t) {
    p.H = au;
    var l = vt !== null && vt.next !== null;
    if (Gl = 0, Ht = vt = W = null, nn = !1, tu = 0, ma = null, l) throw Error(s(300));
    t === null || Ct || (t = t.dependencies, t !== null && ku(t) && (Ct = !0));
  }
  function co(t, l, e, a) {
    W = t;
    var u = 0;
    do {
      if (ya && (ma = null), tu = 0, ya = !1, 25 <= u) throw Error(s(301));
      if (u += 1, Ht = vt = null, t.updateQueue != null) {
        var n = t.updateQueue;
        n.lastEffect = null, n.events = null, n.stores = null, n.memoCache != null && (n.memoCache.index = 0);
      }
      p.H = Vo, n = l(e, a);
    } while (ya);
    return n;
  }
  function M0() {
    var t = p.H, l = t.useState()[0];
    return l = typeof l.then == "function" ? lu(l) : l, t = t.useState()[0], (vt !== null ? vt.memoizedState : null) !== t && (W.flags |= 1024), l;
  }
  function uc() {
    var t = cn !== 0;
    return cn = 0, t;
  }
  function nc(t, l, e) {
    l.updateQueue = t.updateQueue, l.flags &= -2053, t.lanes &= ~e;
  }
  function ic(t) {
    if (nn) {
      for (t = t.memoizedState; t !== null; ) {
        var l = t.queue;
        l !== null && (l.pending = null), t = t.next;
      }
      nn = !1;
    }
    Gl = 0, Ht = vt = W = null, ya = !1, tu = cn = 0, ma = null;
  }
  function kt() {
    var t = {
      memoizedState: null,
      baseState: null,
      baseQueue: null,
      queue: null,
      next: null
    };
    return Ht === null ? W.memoizedState = Ht = t : Ht = Ht.next = t, Ht;
  }
  function Rt() {
    if (vt === null) {
      var t = W.alternate;
      t = t !== null ? t.memoizedState : null;
    } else t = vt.next;
    var l = Ht === null ? W.memoizedState : Ht.next;
    if (l !== null)
      Ht = l, vt = t;
    else {
      if (t === null)
        throw W.alternate === null ? Error(s(467)) : Error(s(310));
      vt = t, t = {
        memoizedState: vt.memoizedState,
        baseState: vt.baseState,
        baseQueue: vt.baseQueue,
        queue: vt.queue,
        next: null
      }, Ht === null ? W.memoizedState = Ht = t : Ht = Ht.next = t;
    }
    return Ht;
  }
  function fn() {
    return { lastEffect: null, events: null, stores: null, memoCache: null };
  }
  function lu(t) {
    var l = tu;
    return tu += 1, ma === null && (ma = []), t = Fs(ma, t, l), l = W, (Ht === null ? l.memoizedState : Ht.next) === null && (l = l.alternate, p.H = l === null || l.memoizedState === null ? Lo : Sc), t;
  }
  function sn(t) {
    if (t !== null && typeof t == "object") {
      if (typeof t.then == "function") return lu(t);
      if (t.$$typeof === ut) return Vt(t);
    }
    throw Error(s(438, String(t)));
  }
  function cc(t) {
    var l = null, e = W.updateQueue;
    if (e !== null && (l = e.memoCache), l == null) {
      var a = W.alternate;
      a !== null && (a = a.updateQueue, a !== null && (a = a.memoCache, a != null && (l = {
        data: a.data.map(function(u) {
          return u.slice();
        }),
        index: 0
      })));
    }
    if (l == null && (l = { data: [], index: 0 }), e === null && (e = fn(), W.updateQueue = e), e.memoCache = l, e = l.data[l.index], e === void 0)
      for (e = l.data[l.index] = Array(t), a = 0; a < t; a++)
        e[a] = Ml;
    return l.index++, e;
  }
  function Zl(t, l) {
    return typeof l == "function" ? l(t) : l;
  }
  function on(t) {
    var l = Rt();
    return fc(l, vt, t);
  }
  function fc(t, l, e) {
    var a = t.queue;
    if (a === null) throw Error(s(311));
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
      var c = i = null, o = null, v = l, _ = !1;
      do {
        var O = v.lane & -536870913;
        if (O !== v.lane ? (lt & O) === O : (Gl & O) === O) {
          var g = v.revertLane;
          if (g === 0)
            o !== null && (o = o.next = {
              lane: 0,
              revertLane: 0,
              gesture: null,
              action: v.action,
              hasEagerState: v.hasEagerState,
              eagerState: v.eagerState,
              next: null
            }), O === fa && (_ = !0);
          else if ((Gl & g) === g) {
            v = v.next, g === fa && (_ = !0);
            continue;
          } else
            O = {
              lane: 0,
              revertLane: v.revertLane,
              gesture: null,
              action: v.action,
              hasEagerState: v.hasEagerState,
              eagerState: v.eagerState,
              next: null
            }, o === null ? (c = o = O, i = n) : o = o.next = O, W.lanes |= g, ye |= g;
          O = v.action, Xe && e(n, O), n = v.hasEagerState ? v.eagerState : e(n, O);
        } else
          g = {
            lane: O,
            revertLane: v.revertLane,
            gesture: v.gesture,
            action: v.action,
            hasEagerState: v.hasEagerState,
            eagerState: v.eagerState,
            next: null
          }, o === null ? (c = o = g, i = n) : o = o.next = g, W.lanes |= O, ye |= O;
        v = v.next;
      } while (v !== null && v !== l);
      if (o === null ? i = n : o.next = c, !fl(n, t.memoizedState) && (Ct = !0, _ && (e = sa, e !== null)))
        throw e;
      t.memoizedState = n, t.baseState = i, t.baseQueue = o, a.lastRenderedState = n;
    }
    return u === null && (a.lanes = 0), [t.memoizedState, a.dispatch];
  }
  function sc(t) {
    var l = Rt(), e = l.queue;
    if (e === null) throw Error(s(311));
    e.lastRenderedReducer = t;
    var a = e.dispatch, u = e.pending, n = l.memoizedState;
    if (u !== null) {
      e.pending = null;
      var i = u = u.next;
      do
        n = t(n, i.action), i = i.next;
      while (i !== u);
      fl(n, l.memoizedState) || (Ct = !0), l.memoizedState = n, l.baseQueue === null && (l.baseState = n), e.lastRenderedState = n;
    }
    return [n, a];
  }
  function fo(t, l, e) {
    var a = W, u = Rt(), n = at;
    if (n) {
      if (e === void 0) throw Error(s(407));
      e = e();
    } else e = l();
    var i = !fl(
      (vt || u).memoizedState,
      e
    );
    if (i && (u.memoizedState = e, Ct = !0), u = u.queue, dc(ro.bind(null, a, u, t), [
      t
    ]), u.getSnapshot !== l || i || Ht !== null && Ht.memoizedState.tag & 1) {
      if (a.flags |= 2048, ha(
        9,
        { destroy: void 0 },
        oo.bind(
          null,
          a,
          u,
          e,
          l
        ),
        null
      ), bt === null) throw Error(s(349));
      n || (Gl & 127) !== 0 || so(a, l, e);
    }
    return e;
  }
  function so(t, l, e) {
    t.flags |= 16384, t = { getSnapshot: l, value: e }, l = W.updateQueue, l === null ? (l = fn(), W.updateQueue = l, l.stores = [t]) : (e = l.stores, e === null ? l.stores = [t] : e.push(t));
  }
  function oo(t, l, e, a) {
    l.value = e, l.getSnapshot = a, yo(l) && mo(t);
  }
  function ro(t, l, e) {
    return e(function() {
      yo(l) && mo(t);
    });
  }
  function yo(t) {
    var l = t.getSnapshot;
    t = t.value;
    try {
      var e = l();
      return !fl(t, e);
    } catch {
      return !0;
    }
  }
  function mo(t) {
    var l = Re(t, 2);
    l !== null && ul(l, t, 2);
  }
  function oc(t) {
    var l = kt();
    if (typeof t == "function") {
      var e = t;
      if (t = e(), Xe) {
        Pl(!0);
        try {
          e();
        } finally {
          Pl(!1);
        }
      }
    }
    return l.memoizedState = l.baseState = t, l.queue = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: Zl,
      lastRenderedState: t
    }, l;
  }
  function ho(t, l, e, a) {
    return t.baseState = e, fc(
      t,
      vt,
      typeof a == "function" ? a : Zl
    );
  }
  function O0(t, l, e, a, u) {
    if (yn(t)) throw Error(s(485));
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
      p.T !== null ? e(!0) : n.isTransition = !1, a(n), e = l.pending, e === null ? (n.next = l.pending = n, vo(l, n)) : (n.next = e.next, l.pending = e.next = n);
    }
  }
  function vo(t, l) {
    var e = l.action, a = l.payload, u = t.state;
    if (l.isTransition) {
      var n = p.T, i = {};
      p.T = i;
      try {
        var c = e(u, a), o = p.S;
        o !== null && o(i, c), go(t, l, c);
      } catch (v) {
        rc(t, l, v);
      } finally {
        n !== null && i.types !== null && (n.types = i.types), p.T = n;
      }
    } else
      try {
        n = e(u, a), go(t, l, n);
      } catch (v) {
        rc(t, l, v);
      }
  }
  function go(t, l, e) {
    e !== null && typeof e == "object" && typeof e.then == "function" ? e.then(
      function(a) {
        So(t, l, a);
      },
      function(a) {
        return rc(t, l, a);
      }
    ) : So(t, l, e);
  }
  function So(t, l, e) {
    l.status = "fulfilled", l.value = e, bo(l), t.state = e, l = t.pending, l !== null && (e = l.next, e === l ? t.pending = null : (e = e.next, l.next = e, vo(t, e)));
  }
  function rc(t, l, e) {
    var a = t.pending;
    if (t.pending = null, a !== null) {
      a = a.next;
      do
        l.status = "rejected", l.reason = e, bo(l), l = l.next;
      while (l !== a);
    }
    t.action = null;
  }
  function bo(t) {
    t = t.listeners;
    for (var l = 0; l < t.length; l++) (0, t[l])();
  }
  function po(t, l) {
    return l;
  }
  function To(t, l) {
    if (at) {
      var e = bt.formState;
      if (e !== null) {
        t: {
          var a = W;
          if (at) {
            if (pt) {
              l: {
                for (var u = pt, n = zl; u.nodeType !== 8; ) {
                  if (!n) {
                    u = null;
                    break l;
                  }
                  if (u = _l(
                    u.nextSibling
                  ), u === null) {
                    u = null;
                    break l;
                  }
                }
                n = u.data, u = n === "F!" || n === "F" ? u : null;
              }
              if (u) {
                pt = _l(
                  u.nextSibling
                ), a = u.data === "F!";
                break t;
              }
            }
            ue(a);
          }
          a = !1;
        }
        a && (l = e[0]);
      }
    }
    return e = kt(), e.memoizedState = e.baseState = l, a = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: po,
      lastRenderedState: l
    }, e.queue = a, e = Xo.bind(
      null,
      W,
      a
    ), a.dispatch = e, a = oc(!1), n = gc.bind(
      null,
      W,
      !1,
      a.queue
    ), a = kt(), u = {
      state: l,
      dispatch: null,
      action: t,
      pending: null
    }, a.queue = u, e = O0.bind(
      null,
      W,
      u,
      n,
      e
    ), u.dispatch = e, a.memoizedState = t, [l, e, !1];
  }
  function zo(t) {
    var l = Rt();
    return Ao(l, vt, t);
  }
  function Ao(t, l, e) {
    if (l = fc(
      t,
      l,
      po
    )[0], t = on(Zl)[0], typeof l == "object" && l !== null && typeof l.then == "function")
      try {
        var a = lu(l);
      } catch (i) {
        throw i === oa ? Pu : i;
      }
    else a = l;
    l = Rt();
    var u = l.queue, n = u.dispatch;
    return e !== l.memoizedState && (W.flags |= 2048, ha(
      9,
      { destroy: void 0 },
      D0.bind(null, u, e),
      null
    )), [a, n, t];
  }
  function D0(t, l) {
    t.action = l;
  }
  function _o(t) {
    var l = Rt(), e = vt;
    if (e !== null)
      return Ao(l, e, t);
    Rt(), l = l.memoizedState, e = Rt();
    var a = e.queue.dispatch;
    return e.memoizedState = t, [l, a, !1];
  }
  function ha(t, l, e, a) {
    return t = { tag: t, create: e, deps: a, inst: l, next: null }, l = W.updateQueue, l === null && (l = fn(), W.updateQueue = l), e = l.lastEffect, e === null ? l.lastEffect = t.next = t : (a = e.next, e.next = t, t.next = a, l.lastEffect = t), t;
  }
  function Eo() {
    return Rt().memoizedState;
  }
  function rn(t, l, e, a) {
    var u = kt();
    W.flags |= t, u.memoizedState = ha(
      1 | l,
      { destroy: void 0 },
      e,
      a === void 0 ? null : a
    );
  }
  function dn(t, l, e, a) {
    var u = Rt();
    a = a === void 0 ? null : a;
    var n = u.memoizedState.inst;
    vt !== null && a !== null && ec(a, vt.memoizedState.deps) ? u.memoizedState = ha(l, n, e, a) : (W.flags |= t, u.memoizedState = ha(
      1 | l,
      n,
      e,
      a
    ));
  }
  function Mo(t, l) {
    rn(8390656, 8, t, l);
  }
  function dc(t, l) {
    dn(2048, 8, t, l);
  }
  function x0(t) {
    W.flags |= 4;
    var l = W.updateQueue;
    if (l === null)
      l = fn(), W.updateQueue = l, l.events = [t];
    else {
      var e = l.events;
      e === null ? l.events = [t] : e.push(t);
    }
  }
  function Oo(t) {
    var l = Rt().memoizedState;
    return x0({ ref: l, nextImpl: t }), function() {
      if ((ot & 2) !== 0) throw Error(s(440));
      return l.impl.apply(void 0, arguments);
    };
  }
  function Do(t, l) {
    return dn(4, 2, t, l);
  }
  function xo(t, l) {
    return dn(4, 4, t, l);
  }
  function Uo(t, l) {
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
  function Ro(t, l, e) {
    e = e != null ? e.concat([t]) : null, dn(4, 4, Uo.bind(null, l, t), e);
  }
  function yc() {
  }
  function jo(t, l) {
    var e = Rt();
    l = l === void 0 ? null : l;
    var a = e.memoizedState;
    return l !== null && ec(l, a[1]) ? a[0] : (e.memoizedState = [t, l], t);
  }
  function No(t, l) {
    var e = Rt();
    l = l === void 0 ? null : l;
    var a = e.memoizedState;
    if (l !== null && ec(l, a[1]))
      return a[0];
    if (a = t(), Xe) {
      Pl(!0);
      try {
        t();
      } finally {
        Pl(!1);
      }
    }
    return e.memoizedState = [a, l], a;
  }
  function mc(t, l, e) {
    return e === void 0 || (Gl & 1073741824) !== 0 && (lt & 261930) === 0 ? t.memoizedState = l : (t.memoizedState = e, t = Hr(), W.lanes |= t, ye |= t, e);
  }
  function Ho(t, l, e, a) {
    return fl(e, l) ? e : da.current !== null ? (t = mc(t, e, a), fl(t, l) || (Ct = !0), t) : (Gl & 42) === 0 || (Gl & 1073741824) !== 0 && (lt & 261930) === 0 ? (Ct = !0, t.memoizedState = e) : (t = Hr(), W.lanes |= t, ye |= t, l);
  }
  function Co(t, l, e, a, u) {
    var n = R.p;
    R.p = n !== 0 && 8 > n ? n : 8;
    var i = p.T, c = {};
    p.T = c, gc(t, !1, l, e);
    try {
      var o = u(), v = p.S;
      if (v !== null && v(c, o), o !== null && typeof o == "object" && typeof o.then == "function") {
        var _ = _0(
          o,
          a
        );
        eu(
          t,
          l,
          _,
          ml(t)
        );
      } else
        eu(
          t,
          l,
          a,
          ml(t)
        );
    } catch (O) {
      eu(
        t,
        l,
        { then: function() {
        }, status: "rejected", reason: O },
        ml()
      );
    } finally {
      R.p = n, i !== null && c.types !== null && (i.types = c.types), p.T = i;
    }
  }
  function U0() {
  }
  function hc(t, l, e, a) {
    if (t.tag !== 5) throw Error(s(476));
    var u = Bo(t).queue;
    Co(
      t,
      u,
      l,
      V,
      e === null ? U0 : function() {
        return qo(t), e(a);
      }
    );
  }
  function Bo(t) {
    var l = t.memoizedState;
    if (l !== null) return l;
    l = {
      memoizedState: V,
      baseState: V,
      baseQueue: null,
      queue: {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: Zl,
        lastRenderedState: V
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
        lastRenderedReducer: Zl,
        lastRenderedState: e
      },
      next: null
    }, t.memoizedState = l, t = t.alternate, t !== null && (t.memoizedState = l), l;
  }
  function qo(t) {
    var l = Bo(t);
    l.next === null && (l = t.alternate.memoizedState), eu(
      t,
      l.next.queue,
      {},
      ml()
    );
  }
  function vc() {
    return Vt(bu);
  }
  function Yo() {
    return Rt().memoizedState;
  }
  function Qo() {
    return Rt().memoizedState;
  }
  function R0(t) {
    for (var l = t.return; l !== null; ) {
      switch (l.tag) {
        case 24:
        case 3:
          var e = ml();
          t = ce(e);
          var a = fe(l, t, e);
          a !== null && (ul(a, l, e), Fa(a, l, e)), l = { cache: Ki() }, t.payload = l;
          return;
      }
      l = l.return;
    }
  }
  function j0(t, l, e) {
    var a = ml();
    e = {
      lane: a,
      revertLane: 0,
      gesture: null,
      action: e,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, yn(t) ? Go(l, e) : (e = Hi(t, l, e, a), e !== null && (ul(e, t, a), Zo(e, l, a)));
  }
  function Xo(t, l, e) {
    var a = ml();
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
    if (yn(t)) Go(l, u);
    else {
      var n = t.alternate;
      if (t.lanes === 0 && (n === null || n.lanes === 0) && (n = l.lastRenderedReducer, n !== null))
        try {
          var i = l.lastRenderedState, c = n(i, e);
          if (u.hasEagerState = !0, u.eagerState = c, fl(c, i))
            return Ju(t, l, u, 0), bt === null && Ku(), !1;
        } catch {
        }
      if (e = Hi(t, l, u, a), e !== null)
        return ul(e, t, a), Zo(e, l, a), !0;
    }
    return !1;
  }
  function gc(t, l, e, a) {
    if (a = {
      lane: 2,
      revertLane: Wc(),
      gesture: null,
      action: a,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, yn(t)) {
      if (l) throw Error(s(479));
    } else
      l = Hi(
        t,
        e,
        a,
        2
      ), l !== null && ul(l, t, 2);
  }
  function yn(t) {
    var l = t.alternate;
    return t === W || l !== null && l === W;
  }
  function Go(t, l) {
    ya = nn = !0;
    var e = t.pending;
    e === null ? l.next = l : (l.next = e.next, e.next = l), t.pending = l;
  }
  function Zo(t, l, e) {
    if ((e & 4194048) !== 0) {
      var a = l.lanes;
      a &= t.pendingLanes, e |= a, l.lanes = e, Jf(t, e);
    }
  }
  var au = {
    readContext: Vt,
    use: sn,
    useCallback: Ot,
    useContext: Ot,
    useEffect: Ot,
    useImperativeHandle: Ot,
    useLayoutEffect: Ot,
    useInsertionEffect: Ot,
    useMemo: Ot,
    useReducer: Ot,
    useRef: Ot,
    useState: Ot,
    useDebugValue: Ot,
    useDeferredValue: Ot,
    useTransition: Ot,
    useSyncExternalStore: Ot,
    useId: Ot,
    useHostTransitionStatus: Ot,
    useFormState: Ot,
    useActionState: Ot,
    useOptimistic: Ot,
    useMemoCache: Ot,
    useCacheRefresh: Ot
  };
  au.useEffectEvent = Ot;
  var Lo = {
    readContext: Vt,
    use: sn,
    useCallback: function(t, l) {
      return kt().memoizedState = [
        t,
        l === void 0 ? null : l
      ], t;
    },
    useContext: Vt,
    useEffect: Mo,
    useImperativeHandle: function(t, l, e) {
      e = e != null ? e.concat([t]) : null, rn(
        4194308,
        4,
        Uo.bind(null, l, t),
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
      var e = kt();
      l = l === void 0 ? null : l;
      var a = t();
      if (Xe) {
        Pl(!0);
        try {
          t();
        } finally {
          Pl(!1);
        }
      }
      return e.memoizedState = [a, l], a;
    },
    useReducer: function(t, l, e) {
      var a = kt();
      if (e !== void 0) {
        var u = e(l);
        if (Xe) {
          Pl(!0);
          try {
            e(l);
          } finally {
            Pl(!1);
          }
        }
      } else u = l;
      return a.memoizedState = a.baseState = u, t = {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: t,
        lastRenderedState: u
      }, a.queue = t, t = t.dispatch = j0.bind(
        null,
        W,
        t
      ), [a.memoizedState, t];
    },
    useRef: function(t) {
      var l = kt();
      return t = { current: t }, l.memoizedState = t;
    },
    useState: function(t) {
      t = oc(t);
      var l = t.queue, e = Xo.bind(null, W, l);
      return l.dispatch = e, [t.memoizedState, e];
    },
    useDebugValue: yc,
    useDeferredValue: function(t, l) {
      var e = kt();
      return mc(e, t, l);
    },
    useTransition: function() {
      var t = oc(!1);
      return t = Co.bind(
        null,
        W,
        t.queue,
        !0,
        !1
      ), kt().memoizedState = t, [!1, t];
    },
    useSyncExternalStore: function(t, l, e) {
      var a = W, u = kt();
      if (at) {
        if (e === void 0)
          throw Error(s(407));
        e = e();
      } else {
        if (e = l(), bt === null)
          throw Error(s(349));
        (lt & 127) !== 0 || so(a, l, e);
      }
      u.memoizedState = e;
      var n = { value: e, getSnapshot: l };
      return u.queue = n, Mo(ro.bind(null, a, n, t), [
        t
      ]), a.flags |= 2048, ha(
        9,
        { destroy: void 0 },
        oo.bind(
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
      var t = kt(), l = bt.identifierPrefix;
      if (at) {
        var e = Rl, a = Ul;
        e = (a & ~(1 << 32 - cl(a) - 1)).toString(32) + e, l = "_" + l + "R_" + e, e = cn++, 0 < e && (l += "H" + e.toString(32)), l += "_";
      } else
        e = E0++, l = "_" + l + "r_" + e.toString(32) + "_";
      return t.memoizedState = l;
    },
    useHostTransitionStatus: vc,
    useFormState: To,
    useActionState: To,
    useOptimistic: function(t) {
      var l = kt();
      l.memoizedState = l.baseState = t;
      var e = {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: null,
        lastRenderedState: null
      };
      return l.queue = e, l = gc.bind(
        null,
        W,
        !0,
        e
      ), e.dispatch = l, [t, l];
    },
    useMemoCache: cc,
    useCacheRefresh: function() {
      return kt().memoizedState = R0.bind(
        null,
        W
      );
    },
    useEffectEvent: function(t) {
      var l = kt(), e = { impl: t };
      return l.memoizedState = e, function() {
        if ((ot & 2) !== 0)
          throw Error(s(440));
        return e.impl.apply(void 0, arguments);
      };
    }
  }, Sc = {
    readContext: Vt,
    use: sn,
    useCallback: jo,
    useContext: Vt,
    useEffect: dc,
    useImperativeHandle: Ro,
    useInsertionEffect: Do,
    useLayoutEffect: xo,
    useMemo: No,
    useReducer: on,
    useRef: Eo,
    useState: function() {
      return on(Zl);
    },
    useDebugValue: yc,
    useDeferredValue: function(t, l) {
      var e = Rt();
      return Ho(
        e,
        vt.memoizedState,
        t,
        l
      );
    },
    useTransition: function() {
      var t = on(Zl)[0], l = Rt().memoizedState;
      return [
        typeof t == "boolean" ? t : lu(t),
        l
      ];
    },
    useSyncExternalStore: fo,
    useId: Yo,
    useHostTransitionStatus: vc,
    useFormState: zo,
    useActionState: zo,
    useOptimistic: function(t, l) {
      var e = Rt();
      return ho(e, vt, t, l);
    },
    useMemoCache: cc,
    useCacheRefresh: Qo
  };
  Sc.useEffectEvent = Oo;
  var Vo = {
    readContext: Vt,
    use: sn,
    useCallback: jo,
    useContext: Vt,
    useEffect: dc,
    useImperativeHandle: Ro,
    useInsertionEffect: Do,
    useLayoutEffect: xo,
    useMemo: No,
    useReducer: sc,
    useRef: Eo,
    useState: function() {
      return sc(Zl);
    },
    useDebugValue: yc,
    useDeferredValue: function(t, l) {
      var e = Rt();
      return vt === null ? mc(e, t, l) : Ho(
        e,
        vt.memoizedState,
        t,
        l
      );
    },
    useTransition: function() {
      var t = sc(Zl)[0], l = Rt().memoizedState;
      return [
        typeof t == "boolean" ? t : lu(t),
        l
      ];
    },
    useSyncExternalStore: fo,
    useId: Yo,
    useHostTransitionStatus: vc,
    useFormState: _o,
    useActionState: _o,
    useOptimistic: function(t, l) {
      var e = Rt();
      return vt !== null ? ho(e, vt, t, l) : (e.baseState = t, [t, e.queue.dispatch]);
    },
    useMemoCache: cc,
    useCacheRefresh: Qo
  };
  Vo.useEffectEvent = Oo;
  function bc(t, l, e, a) {
    l = t.memoizedState, e = e(a, l), e = e == null ? l : j({}, l, e), t.memoizedState = e, t.lanes === 0 && (t.updateQueue.baseState = e);
  }
  var pc = {
    enqueueSetState: function(t, l, e) {
      t = t._reactInternals;
      var a = ml(), u = ce(a);
      u.payload = l, e != null && (u.callback = e), l = fe(t, u, a), l !== null && (ul(l, t, a), Fa(l, t, a));
    },
    enqueueReplaceState: function(t, l, e) {
      t = t._reactInternals;
      var a = ml(), u = ce(a);
      u.tag = 1, u.payload = l, e != null && (u.callback = e), l = fe(t, u, a), l !== null && (ul(l, t, a), Fa(l, t, a));
    },
    enqueueForceUpdate: function(t, l) {
      t = t._reactInternals;
      var e = ml(), a = ce(e);
      a.tag = 2, l != null && (a.callback = l), l = fe(t, a, e), l !== null && (ul(l, t, e), Fa(l, t, e));
    }
  };
  function Ko(t, l, e, a, u, n, i) {
    return t = t.stateNode, typeof t.shouldComponentUpdate == "function" ? t.shouldComponentUpdate(a, n, i) : l.prototype && l.prototype.isPureReactComponent ? !La(e, a) || !La(u, n) : !0;
  }
  function Jo(t, l, e, a) {
    t = l.state, typeof l.componentWillReceiveProps == "function" && l.componentWillReceiveProps(e, a), typeof l.UNSAFE_componentWillReceiveProps == "function" && l.UNSAFE_componentWillReceiveProps(e, a), l.state !== t && pc.enqueueReplaceState(l, l.state, null);
  }
  function Ge(t, l) {
    var e = l;
    if ("ref" in l) {
      e = {};
      for (var a in l)
        a !== "ref" && (e[a] = l[a]);
    }
    if (t = t.defaultProps) {
      e === l && (e = j({}, e));
      for (var u in t)
        e[u] === void 0 && (e[u] = t[u]);
    }
    return e;
  }
  function wo(t) {
    Vu(t);
  }
  function $o(t) {
    console.error(t);
  }
  function Wo(t) {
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
  function ko(t, l, e) {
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
  function Tc(t, l, e) {
    return e = ce(e), e.tag = 3, e.payload = { element: null }, e.callback = function() {
      mn(t, l);
    }, e;
  }
  function Fo(t) {
    return t = ce(t), t.tag = 3, t;
  }
  function Io(t, l, e, a) {
    var u = e.type.getDerivedStateFromError;
    if (typeof u == "function") {
      var n = a.value;
      t.payload = function() {
        return u(n);
      }, t.callback = function() {
        ko(l, e, a);
      };
    }
    var i = e.stateNode;
    i !== null && typeof i.componentDidCatch == "function" && (t.callback = function() {
      ko(l, e, a), typeof u != "function" && (me === null ? me = /* @__PURE__ */ new Set([this]) : me.add(this));
      var c = a.stack;
      this.componentDidCatch(a.value, {
        componentStack: c !== null ? c : ""
      });
    });
  }
  function N0(t, l, e, a, u) {
    if (e.flags |= 32768, a !== null && typeof a == "object" && typeof a.then == "function") {
      if (l = e.alternate, l !== null && ca(
        l,
        e,
        u,
        !0
      ), e = ol.current, e !== null) {
        switch (e.tag) {
          case 31:
          case 13:
            return Al === null ? Mn() : e.alternate === null && Dt === 0 && (Dt = 3), e.flags &= -257, e.flags |= 65536, e.lanes = u, a === tn ? e.flags |= 16384 : (l = e.updateQueue, l === null ? e.updateQueue = /* @__PURE__ */ new Set([a]) : l.add(a), Jc(t, a, u)), !1;
          case 22:
            return e.flags |= 65536, a === tn ? e.flags |= 16384 : (l = e.updateQueue, l === null ? (l = {
              transitions: null,
              markerInstances: null,
              retryQueue: /* @__PURE__ */ new Set([a])
            }, e.updateQueue = l) : (e = l.retryQueue, e === null ? l.retryQueue = /* @__PURE__ */ new Set([a]) : e.add(a)), Jc(t, a, u)), !1;
        }
        throw Error(s(435, e.tag));
      }
      return Jc(t, a, u), Mn(), !1;
    }
    if (at)
      return l = ol.current, l !== null ? ((l.flags & 65536) === 0 && (l.flags |= 256), l.flags |= 65536, l.lanes = u, a !== Xi && (t = Error(s(422), { cause: a }), Ja(bl(t, e)))) : (a !== Xi && (l = Error(s(423), {
        cause: a
      }), Ja(
        bl(l, e)
      )), t = t.current.alternate, t.flags |= 65536, u &= -u, t.lanes |= u, a = bl(a, e), u = Tc(
        t.stateNode,
        a,
        u
      ), Fi(t, u), Dt !== 4 && (Dt = 2)), !1;
    var n = Error(s(520), { cause: a });
    if (n = bl(n, e), ru === null ? ru = [n] : ru.push(n), Dt !== 4 && (Dt = 2), l === null) return !0;
    a = bl(a, e), e = l;
    do {
      switch (e.tag) {
        case 3:
          return e.flags |= 65536, t = u & -u, e.lanes |= t, t = Tc(e.stateNode, a, t), Fi(e, t), !1;
        case 1:
          if (l = e.type, n = e.stateNode, (e.flags & 128) === 0 && (typeof l.getDerivedStateFromError == "function" || n !== null && typeof n.componentDidCatch == "function" && (me === null || !me.has(n))))
            return e.flags |= 65536, u &= -u, e.lanes |= u, u = Fo(u), Io(
              u,
              t,
              e,
              a
            ), Fi(e, u), !1;
      }
      e = e.return;
    } while (e !== null);
    return !1;
  }
  var zc = Error(s(461)), Ct = !1;
  function Kt(t, l, e, a) {
    l.child = t === null ? lo(l, null, e, a) : Qe(
      l,
      t.child,
      e,
      a
    );
  }
  function Po(t, l, e, a, u) {
    e = e.render;
    var n = l.ref;
    if ("ref" in a) {
      var i = {};
      for (var c in a)
        c !== "ref" && (i[c] = a[c]);
    } else i = a;
    return Ce(l), a = ac(
      t,
      l,
      e,
      i,
      n,
      u
    ), c = uc(), t !== null && !Ct ? (nc(t, l, u), Ll(t, l, u)) : (at && c && Yi(l), l.flags |= 1, Kt(t, l, a, u), l.child);
  }
  function tr(t, l, e, a, u) {
    if (t === null) {
      var n = e.type;
      return typeof n == "function" && !Ci(n) && n.defaultProps === void 0 && e.compare === null ? (l.tag = 15, l.type = n, lr(
        t,
        l,
        n,
        a,
        u
      )) : (t = $u(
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
      if (e = e.compare, e = e !== null ? e : La, e(i, a) && t.ref === l.ref)
        return Ll(t, l, u);
    }
    return l.flags |= 1, t = ql(n, a), t.ref = l.ref, t.return = l, l.child = t;
  }
  function lr(t, l, e, a, u) {
    if (t !== null) {
      var n = t.memoizedProps;
      if (La(n, a) && t.ref === l.ref)
        if (Ct = !1, l.pendingProps = a = n, Uc(t, u))
          (t.flags & 131072) !== 0 && (Ct = !0);
        else
          return l.lanes = t.lanes, Ll(t, l, u);
    }
    return Ac(
      t,
      l,
      e,
      a,
      u
    );
  }
  function er(t, l, e, a) {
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
        return ar(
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
        ), n !== null ? uo(l, n) : Pi(), no(l);
      else
        return a = l.lanes = 536870912, ar(
          t,
          l,
          n !== null ? n.baseLanes | e : e,
          e,
          a
        );
    } else
      n !== null ? (Iu(l, n.cachePool), uo(l, n), oe(), l.memoizedState = null) : (t !== null && Iu(l, null), Pi(), oe());
    return Kt(t, l, u, e), l.child;
  }
  function uu(t, l) {
    return t !== null && t.tag === 22 || l.stateNode !== null || (l.stateNode = {
      _visibility: 1,
      _pendingMarkers: null,
      _retryCache: null,
      _transitions: null
    }), l.sibling;
  }
  function ar(t, l, e, a, u) {
    var n = wi();
    return n = n === null ? null : { parent: Nt._currentValue, pool: n }, l.memoizedState = {
      baseLanes: e,
      cachePool: n
    }, t !== null && Iu(l, null), Pi(), no(l), t !== null && ca(t, l, a, !0), l.childLanes = u, null;
  }
  function hn(t, l) {
    return l = gn(
      { mode: l.mode, children: l.children },
      t.mode
    ), l.ref = t.ref, t.child = l, l.return = t, l;
  }
  function ur(t, l, e) {
    return Qe(l, t.child, null, e), t = hn(l, l.pendingProps), t.flags |= 2, rl(l), l.memoizedState = null, t;
  }
  function H0(t, l, e) {
    var a = l.pendingProps, u = (l.flags & 128) !== 0;
    if (l.flags &= -129, t === null) {
      if (at) {
        if (a.mode === "hidden")
          return t = hn(l, a), l.lanes = 536870912, uu(null, t);
        if (lc(l), (t = pt) ? (t = vd(
          t,
          zl
        ), t = t !== null && t.data === "&" ? t : null, t !== null && (l.memoizedState = {
          dehydrated: t,
          treeContext: ee !== null ? { id: Ul, overflow: Rl } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = Xs(t), e.return = l, l.child = e, Lt = l, pt = null)) : t = null, t === null) throw ue(l);
        return l.lanes = 536870912, null;
      }
      return hn(l, a);
    }
    var n = t.memoizedState;
    if (n !== null) {
      var i = n.dehydrated;
      if (lc(l), u)
        if (l.flags & 256)
          l.flags &= -257, l = ur(
            t,
            l,
            e
          );
        else if (l.memoizedState !== null)
          l.child = t.child, l.flags |= 128, l = null;
        else throw Error(s(558));
      else if (Ct || ca(t, l, e, !1), u = (e & t.childLanes) !== 0, Ct || u) {
        if (a = bt, a !== null && (i = wf(a, e), i !== 0 && i !== n.retryLane))
          throw n.retryLane = i, Re(t, i), ul(a, t, i), zc;
        Mn(), l = ur(
          t,
          l,
          e
        );
      } else
        t = n.treeContext, pt = _l(i.nextSibling), Lt = l, at = !0, ae = null, zl = !1, t !== null && Ls(l, t), l = hn(l, a), l.flags |= 4096;
      return l;
    }
    return t = ql(t.child, {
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
        throw Error(s(284));
      (t === null || t.ref !== e) && (l.flags |= 4194816);
    }
  }
  function Ac(t, l, e, a, u) {
    return Ce(l), e = ac(
      t,
      l,
      e,
      a,
      void 0,
      u
    ), a = uc(), t !== null && !Ct ? (nc(t, l, u), Ll(t, l, u)) : (at && a && Yi(l), l.flags |= 1, Kt(t, l, e, u), l.child);
  }
  function nr(t, l, e, a, u, n) {
    return Ce(l), l.updateQueue = null, e = co(
      l,
      a,
      e,
      u
    ), io(t), a = uc(), t !== null && !Ct ? (nc(t, l, n), Ll(t, l, n)) : (at && a && Yi(l), l.flags |= 1, Kt(t, l, e, n), l.child);
  }
  function ir(t, l, e, a, u) {
    if (Ce(l), l.stateNode === null) {
      var n = aa, i = e.contextType;
      typeof i == "object" && i !== null && (n = Vt(i)), n = new e(a, n), l.memoizedState = n.state !== null && n.state !== void 0 ? n.state : null, n.updater = pc, l.stateNode = n, n._reactInternals = l, n = l.stateNode, n.props = a, n.state = l.memoizedState, n.refs = {}, Wi(l), i = e.contextType, n.context = typeof i == "object" && i !== null ? Vt(i) : aa, n.state = l.memoizedState, i = e.getDerivedStateFromProps, typeof i == "function" && (bc(
        l,
        e,
        i,
        a
      ), n.state = l.memoizedState), typeof e.getDerivedStateFromProps == "function" || typeof n.getSnapshotBeforeUpdate == "function" || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (i = n.state, typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount(), i !== n.state && pc.enqueueReplaceState(n, n.state, null), Pa(l, a, n, u), Ia(), n.state = l.memoizedState), typeof n.componentDidMount == "function" && (l.flags |= 4194308), a = !0;
    } else if (t === null) {
      n = l.stateNode;
      var c = l.memoizedProps, o = Ge(e, c);
      n.props = o;
      var v = n.context, _ = e.contextType;
      i = aa, typeof _ == "object" && _ !== null && (i = Vt(_));
      var O = e.getDerivedStateFromProps;
      _ = typeof O == "function" || typeof n.getSnapshotBeforeUpdate == "function", c = l.pendingProps !== c, _ || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (c || v !== i) && Jo(
        l,
        n,
        a,
        i
      ), ie = !1;
      var g = l.memoizedState;
      n.state = g, Pa(l, a, n, u), Ia(), v = l.memoizedState, c || g !== v || ie ? (typeof O == "function" && (bc(
        l,
        e,
        O,
        a
      ), v = l.memoizedState), (o = ie || Ko(
        l,
        e,
        o,
        a,
        g,
        v,
        i
      )) ? (_ || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount()), typeof n.componentDidMount == "function" && (l.flags |= 4194308)) : (typeof n.componentDidMount == "function" && (l.flags |= 4194308), l.memoizedProps = a, l.memoizedState = v), n.props = a, n.state = v, n.context = i, a = o) : (typeof n.componentDidMount == "function" && (l.flags |= 4194308), a = !1);
    } else {
      n = l.stateNode, ki(t, l), i = l.memoizedProps, _ = Ge(e, i), n.props = _, O = l.pendingProps, g = n.context, v = e.contextType, o = aa, typeof v == "object" && v !== null && (o = Vt(v)), c = e.getDerivedStateFromProps, (v = typeof c == "function" || typeof n.getSnapshotBeforeUpdate == "function") || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (i !== O || g !== o) && Jo(
        l,
        n,
        a,
        o
      ), ie = !1, g = l.memoizedState, n.state = g, Pa(l, a, n, u), Ia();
      var S = l.memoizedState;
      i !== O || g !== S || ie || t !== null && t.dependencies !== null && ku(t.dependencies) ? (typeof c == "function" && (bc(
        l,
        e,
        c,
        a
      ), S = l.memoizedState), (_ = ie || Ko(
        l,
        e,
        _,
        a,
        g,
        S,
        o
      ) || t !== null && t.dependencies !== null && ku(t.dependencies)) ? (v || typeof n.UNSAFE_componentWillUpdate != "function" && typeof n.componentWillUpdate != "function" || (typeof n.componentWillUpdate == "function" && n.componentWillUpdate(a, S, o), typeof n.UNSAFE_componentWillUpdate == "function" && n.UNSAFE_componentWillUpdate(
        a,
        S,
        o
      )), typeof n.componentDidUpdate == "function" && (l.flags |= 4), typeof n.getSnapshotBeforeUpdate == "function" && (l.flags |= 1024)) : (typeof n.componentDidUpdate != "function" || i === t.memoizedProps && g === t.memoizedState || (l.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && g === t.memoizedState || (l.flags |= 1024), l.memoizedProps = a, l.memoizedState = S), n.props = a, n.state = S, n.context = o, a = _) : (typeof n.componentDidUpdate != "function" || i === t.memoizedProps && g === t.memoizedState || (l.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && g === t.memoizedState || (l.flags |= 1024), a = !1);
    }
    return n = a, vn(t, l), a = (l.flags & 128) !== 0, n || a ? (n = l.stateNode, e = a && typeof e.getDerivedStateFromError != "function" ? null : n.render(), l.flags |= 1, t !== null && a ? (l.child = Qe(
      l,
      t.child,
      null,
      u
    ), l.child = Qe(
      l,
      null,
      e,
      u
    )) : Kt(t, l, e, u), l.memoizedState = n.state, t = l.child) : t = Ll(
      t,
      l,
      u
    ), t;
  }
  function cr(t, l, e, a) {
    return Ne(), l.flags |= 256, Kt(t, l, e, a), l.child;
  }
  var _c = {
    dehydrated: null,
    treeContext: null,
    retryLane: 0,
    hydrationErrors: null
  };
  function Ec(t) {
    return { baseLanes: t, cachePool: Ws() };
  }
  function Mc(t, l, e) {
    return t = t !== null ? t.childLanes & ~e : 0, l && (t |= yl), t;
  }
  function fr(t, l, e) {
    var a = l.pendingProps, u = !1, n = (l.flags & 128) !== 0, i;
    if ((i = n) || (i = t !== null && t.memoizedState === null ? !1 : (Ut.current & 2) !== 0), i && (u = !0, l.flags &= -129), i = (l.flags & 32) !== 0, l.flags &= -33, t === null) {
      if (at) {
        if (u ? se(l) : oe(), (t = pt) ? (t = vd(
          t,
          zl
        ), t = t !== null && t.data !== "&" ? t : null, t !== null && (l.memoizedState = {
          dehydrated: t,
          treeContext: ee !== null ? { id: Ul, overflow: Rl } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = Xs(t), e.return = l, l.child = e, Lt = l, pt = null)) : t = null, t === null) throw ue(l);
        return sf(t) ? l.lanes = 32 : l.lanes = 536870912, null;
      }
      var c = a.children;
      return a = a.fallback, u ? (oe(), u = l.mode, c = gn(
        { mode: "hidden", children: c },
        u
      ), a = je(
        a,
        u,
        e,
        null
      ), c.return = l, a.return = l, c.sibling = a, l.child = c, a = l.child, a.memoizedState = Ec(e), a.childLanes = Mc(
        t,
        i,
        e
      ), l.memoizedState = _c, uu(null, a)) : (se(l), Oc(l, c));
    }
    var o = t.memoizedState;
    if (o !== null && (c = o.dehydrated, c !== null)) {
      if (n)
        l.flags & 256 ? (se(l), l.flags &= -257, l = Dc(
          t,
          l,
          e
        )) : l.memoizedState !== null ? (oe(), l.child = t.child, l.flags |= 128, l = null) : (oe(), c = a.fallback, u = l.mode, a = gn(
          { mode: "visible", children: a.children },
          u
        ), c = je(
          c,
          u,
          e,
          null
        ), c.flags |= 2, a.return = l, c.return = l, a.sibling = c, l.child = a, Qe(
          l,
          t.child,
          null,
          e
        ), a = l.child, a.memoizedState = Ec(e), a.childLanes = Mc(
          t,
          i,
          e
        ), l.memoizedState = _c, l = uu(null, a));
      else if (se(l), sf(c)) {
        if (i = c.nextSibling && c.nextSibling.dataset, i) var v = i.dgst;
        i = v, a = Error(s(419)), a.stack = "", a.digest = i, Ja({ value: a, source: null, stack: null }), l = Dc(
          t,
          l,
          e
        );
      } else if (Ct || ca(t, l, e, !1), i = (e & t.childLanes) !== 0, Ct || i) {
        if (i = bt, i !== null && (a = wf(i, e), a !== 0 && a !== o.retryLane))
          throw o.retryLane = a, Re(t, a), ul(i, t, a), zc;
        ff(c) || Mn(), l = Dc(
          t,
          l,
          e
        );
      } else
        ff(c) ? (l.flags |= 192, l.child = t.child, l = null) : (t = o.treeContext, pt = _l(
          c.nextSibling
        ), Lt = l, at = !0, ae = null, zl = !1, t !== null && Ls(l, t), l = Oc(
          l,
          a.children
        ), l.flags |= 4096);
      return l;
    }
    return u ? (oe(), c = a.fallback, u = l.mode, o = t.child, v = o.sibling, a = ql(o, {
      mode: "hidden",
      children: a.children
    }), a.subtreeFlags = o.subtreeFlags & 65011712, v !== null ? c = ql(
      v,
      c
    ) : (c = je(
      c,
      u,
      e,
      null
    ), c.flags |= 2), c.return = l, a.return = l, a.sibling = c, l.child = a, uu(null, a), a = l.child, c = t.child.memoizedState, c === null ? c = Ec(e) : (u = c.cachePool, u !== null ? (o = Nt._currentValue, u = u.parent !== o ? { parent: o, pool: o } : u) : u = Ws(), c = {
      baseLanes: c.baseLanes | e,
      cachePool: u
    }), a.memoizedState = c, a.childLanes = Mc(
      t,
      i,
      e
    ), l.memoizedState = _c, uu(t.child, a)) : (se(l), e = t.child, t = e.sibling, e = ql(e, {
      mode: "visible",
      children: a.children
    }), e.return = l, e.sibling = null, t !== null && (i = l.deletions, i === null ? (l.deletions = [t], l.flags |= 16) : i.push(t)), l.child = e, l.memoizedState = null, e);
  }
  function Oc(t, l) {
    return l = gn(
      { mode: "visible", children: l },
      t.mode
    ), l.return = t, t.child = l;
  }
  function gn(t, l) {
    return t = sl(22, t, null, l), t.lanes = 0, t;
  }
  function Dc(t, l, e) {
    return Qe(l, t.child, null, e), t = Oc(
      l,
      l.pendingProps.children
    ), t.flags |= 2, l.memoizedState = null, t;
  }
  function sr(t, l, e) {
    t.lanes |= l;
    var a = t.alternate;
    a !== null && (a.lanes |= l), Li(t.return, l, e);
  }
  function xc(t, l, e, a, u, n) {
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
  function or(t, l, e) {
    var a = l.pendingProps, u = a.revealOrder, n = a.tail;
    a = a.children;
    var i = Ut.current, c = (i & 2) !== 0;
    if (c ? (i = i & 1 | 2, l.flags |= 128) : i &= 1, N(Ut, i), Kt(t, l, a, e), a = at ? Ka : 0, !c && t !== null && (t.flags & 128) !== 0)
      t: for (t = l.child; t !== null; ) {
        if (t.tag === 13)
          t.memoizedState !== null && sr(t, e, l);
        else if (t.tag === 19)
          sr(t, e, l);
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
        e = u, e === null ? (u = l.child, l.child = null) : (u = e.sibling, e.sibling = null), xc(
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
        xc(
          l,
          !0,
          e,
          null,
          n,
          a
        );
        break;
      case "together":
        xc(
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
  function Ll(t, l, e) {
    if (t !== null && (l.dependencies = t.dependencies), ye |= l.lanes, (e & l.childLanes) === 0)
      if (t !== null) {
        if (ca(
          t,
          l,
          e,
          !1
        ), (e & l.childLanes) === 0)
          return null;
      } else return null;
    if (t !== null && l.child !== t.child)
      throw Error(s(153));
    if (l.child !== null) {
      for (t = l.child, e = ql(t, t.pendingProps), l.child = e, e.return = l; t.sibling !== null; )
        t = t.sibling, e = e.sibling = ql(t, t.pendingProps), e.return = l;
      e.sibling = null;
    }
    return l.child;
  }
  function Uc(t, l) {
    return (t.lanes & l) !== 0 ? !0 : (t = t.dependencies, !!(t !== null && ku(t)));
  }
  function C0(t, l, e) {
    switch (l.tag) {
      case 3:
        Wt(l, l.stateNode.containerInfo), ne(l, Nt, t.memoizedState.cache), Ne();
        break;
      case 27:
      case 5:
        Ua(l);
        break;
      case 4:
        Wt(l, l.stateNode.containerInfo);
        break;
      case 10:
        ne(
          l,
          l.type,
          l.memoizedProps.value
        );
        break;
      case 31:
        if (l.memoizedState !== null)
          return l.flags |= 128, lc(l), null;
        break;
      case 13:
        var a = l.memoizedState;
        if (a !== null)
          return a.dehydrated !== null ? (se(l), l.flags |= 128, null) : (e & l.child.childLanes) !== 0 ? fr(t, l, e) : (se(l), t = Ll(
            t,
            l,
            e
          ), t !== null ? t.sibling : null);
        se(l);
        break;
      case 19:
        var u = (t.flags & 128) !== 0;
        if (a = (e & l.childLanes) !== 0, a || (ca(
          t,
          l,
          e,
          !1
        ), a = (e & l.childLanes) !== 0), u) {
          if (a)
            return or(
              t,
              l,
              e
            );
          l.flags |= 128;
        }
        if (u = l.memoizedState, u !== null && (u.rendering = null, u.tail = null, u.lastEffect = null), N(Ut, Ut.current), a) break;
        return null;
      case 22:
        return l.lanes = 0, er(
          t,
          l,
          e,
          l.pendingProps
        );
      case 24:
        ne(l, Nt, t.memoizedState.cache);
    }
    return Ll(t, l, e);
  }
  function rr(t, l, e) {
    if (t !== null)
      if (t.memoizedProps !== l.pendingProps)
        Ct = !0;
      else {
        if (!Uc(t, e) && (l.flags & 128) === 0)
          return Ct = !1, C0(
            t,
            l,
            e
          );
        Ct = (t.flags & 131072) !== 0;
      }
    else
      Ct = !1, at && (l.flags & 1048576) !== 0 && Zs(l, Ka, l.index);
    switch (l.lanes = 0, l.tag) {
      case 16:
        t: {
          var a = l.pendingProps;
          if (t = qe(l.elementType), l.type = t, typeof t == "function")
            Ci(t) ? (a = Ge(t, a), l.tag = 1, l = ir(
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
              if (u === F) {
                l.tag = 11, l = Po(
                  null,
                  l,
                  t,
                  a,
                  e
                );
                break t;
              } else if (u === H) {
                l.tag = 14, l = tr(
                  null,
                  l,
                  t,
                  a,
                  e
                );
                break t;
              }
            }
            throw l = Z(t) || t, Error(s(306, l, ""));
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
        return a = l.type, u = Ge(
          a,
          l.pendingProps
        ), ir(
          t,
          l,
          a,
          u,
          e
        );
      case 3:
        t: {
          if (Wt(
            l,
            l.stateNode.containerInfo
          ), t === null) throw Error(s(387));
          a = l.pendingProps;
          var n = l.memoizedState;
          u = n.element, ki(t, l), Pa(l, a, null, e);
          var i = l.memoizedState;
          if (a = i.cache, ne(l, Nt, a), a !== n.cache && Vi(
            l,
            [Nt],
            e,
            !0
          ), Ia(), a = i.element, n.isDehydrated)
            if (n = {
              element: a,
              isDehydrated: !1,
              cache: i.cache
            }, l.updateQueue.baseState = n, l.memoizedState = n, l.flags & 256) {
              l = cr(
                t,
                l,
                a,
                e
              );
              break t;
            } else if (a !== u) {
              u = bl(
                Error(s(424)),
                l
              ), Ja(u), l = cr(
                t,
                l,
                a,
                e
              );
              break t;
            } else
              for (t = l.stateNode.containerInfo, t.nodeType === 9 ? t = t.body : t = t.nodeName === "HTML" ? t.ownerDocument.body : t, pt = _l(t.firstChild), Lt = l, at = !0, ae = null, zl = !0, e = lo(
                l,
                null,
                a,
                e
              ), l.child = e; e; )
                e.flags = e.flags & -3 | 4096, e = e.sibling;
          else {
            if (Ne(), a === u) {
              l = Ll(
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
        return vn(t, l), t === null ? (e = zd(
          l.type,
          null,
          l.pendingProps,
          null
        )) ? l.memoizedState = e : at || (e = l.type, t = l.pendingProps, a = Nn(
          I.current
        ).createElement(e), a[Zt] = l, a[It] = t, Jt(a, e, t), Xt(a), l.stateNode = a) : l.memoizedState = zd(
          l.type,
          t.memoizedProps,
          l.pendingProps,
          t.memoizedState
        ), null;
      case 27:
        return Ua(l), t === null && at && (a = l.stateNode = bd(
          l.type,
          l.pendingProps,
          I.current
        ), Lt = l, zl = !0, u = pt, Se(l.type) ? (of = u, pt = _l(a.firstChild)) : pt = u), Kt(
          t,
          l,
          l.pendingProps.children,
          e
        ), vn(t, l), t === null && (l.flags |= 4194304), l.child;
      case 5:
        return t === null && at && ((u = a = pt) && (a = rm(
          a,
          l.type,
          l.pendingProps,
          zl
        ), a !== null ? (l.stateNode = a, Lt = l, pt = _l(a.firstChild), zl = !1, u = !0) : u = !1), u || ue(l)), Ua(l), u = l.type, n = l.pendingProps, i = t !== null ? t.memoizedProps : null, a = n.children, uf(u, n) ? a = null : i !== null && uf(u, i) && (l.flags |= 32), l.memoizedState !== null && (u = ac(
          t,
          l,
          M0,
          null,
          null,
          e
        ), bu._currentValue = u), vn(t, l), Kt(t, l, a, e), l.child;
      case 6:
        return t === null && at && ((t = e = pt) && (e = dm(
          e,
          l.pendingProps,
          zl
        ), e !== null ? (l.stateNode = e, Lt = l, pt = null, t = !0) : t = !1), t || ue(l)), null;
      case 13:
        return fr(t, l, e);
      case 4:
        return Wt(
          l,
          l.stateNode.containerInfo
        ), a = l.pendingProps, t === null ? l.child = Qe(
          l,
          null,
          a,
          e
        ) : Kt(t, l, a, e), l.child;
      case 11:
        return Po(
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
        return a = l.pendingProps, ne(l, l.type, a.value), Kt(t, l, a.children, e), l.child;
      case 9:
        return u = l.type._context, a = l.pendingProps.children, Ce(l), u = Vt(u), a = a(u), l.flags |= 1, Kt(t, l, a, e), l.child;
      case 14:
        return tr(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 15:
        return lr(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 19:
        return or(t, l, e);
      case 31:
        return H0(t, l, e);
      case 22:
        return er(
          t,
          l,
          e,
          l.pendingProps
        );
      case 24:
        return Ce(l), a = Vt(Nt), t === null ? (u = wi(), u === null && (u = bt, n = Ki(), u.pooledCache = n, n.refCount++, n !== null && (u.pooledCacheLanes |= e), u = n), l.memoizedState = { parent: a, cache: u }, Wi(l), ne(l, Nt, u)) : ((t.lanes & e) !== 0 && (ki(t, l), Pa(l, null, null, e), Ia()), u = t.memoizedState, n = l.memoizedState, u.parent !== a ? (u = { parent: a, cache: a }, l.memoizedState = u, l.lanes === 0 && (l.memoizedState = l.updateQueue.baseState = u), ne(l, Nt, a)) : (a = n.cache, ne(l, Nt, a), a !== u.cache && Vi(
          l,
          [Nt],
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
    throw Error(s(156, l.tag));
  }
  function Vl(t) {
    t.flags |= 4;
  }
  function Rc(t, l, e, a, u) {
    if ((l = (t.mode & 32) !== 0) && (l = !1), l) {
      if (t.flags |= 16777216, (u & 335544128) === u)
        if (t.stateNode.complete) t.flags |= 8192;
        else if (Yr()) t.flags |= 8192;
        else
          throw Ye = tn, $i;
    } else t.flags &= -16777217;
  }
  function dr(t, l) {
    if (l.type !== "stylesheet" || (l.state.loading & 4) !== 0)
      t.flags &= -16777217;
    else if (t.flags |= 16777216, !Od(l))
      if (Yr()) t.flags |= 8192;
      else
        throw Ye = tn, $i;
  }
  function Sn(t, l) {
    l !== null && (t.flags |= 4), t.flags & 16384 && (l = t.tag !== 22 ? Vf() : 536870912, t.lanes |= l, ba |= l);
  }
  function nu(t, l) {
    if (!at)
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
  function Tt(t) {
    var l = t.alternate !== null && t.alternate.child === t.child, e = 0, a = 0;
    if (l)
      for (var u = t.child; u !== null; )
        e |= u.lanes | u.childLanes, a |= u.subtreeFlags & 65011712, a |= u.flags & 65011712, u.return = t, u = u.sibling;
    else
      for (u = t.child; u !== null; )
        e |= u.lanes | u.childLanes, a |= u.subtreeFlags, a |= u.flags, u.return = t, u = u.sibling;
    return t.subtreeFlags |= a, t.childLanes = e, l;
  }
  function B0(t, l, e) {
    var a = l.pendingProps;
    switch (Qi(l), l.tag) {
      case 16:
      case 15:
      case 0:
      case 11:
      case 7:
      case 8:
      case 12:
      case 9:
      case 14:
        return Tt(l), null;
      case 1:
        return Tt(l), null;
      case 3:
        return e = l.stateNode, a = null, t !== null && (a = t.memoizedState.cache), l.memoizedState.cache !== a && (l.flags |= 2048), Xl(Nt), xt(), e.pendingContext && (e.context = e.pendingContext, e.pendingContext = null), (t === null || t.child === null) && (ia(l) ? Vl(l) : t === null || t.memoizedState.isDehydrated && (l.flags & 256) === 0 || (l.flags |= 1024, Gi())), Tt(l), null;
      case 26:
        var u = l.type, n = l.memoizedState;
        return t === null ? (Vl(l), n !== null ? (Tt(l), dr(l, n)) : (Tt(l), Rc(
          l,
          u,
          null,
          a,
          e
        ))) : n ? n !== t.memoizedState ? (Vl(l), Tt(l), dr(l, n)) : (Tt(l), l.flags &= -16777217) : (t = t.memoizedProps, t !== a && Vl(l), Tt(l), Rc(
          l,
          u,
          t,
          a,
          e
        )), null;
      case 27:
        if (Du(l), e = I.current, u = l.type, t !== null && l.stateNode != null)
          t.memoizedProps !== a && Vl(l);
        else {
          if (!a) {
            if (l.stateNode === null)
              throw Error(s(166));
            return Tt(l), null;
          }
          t = Q.current, ia(l) ? Vs(l) : (t = bd(u, a, e), l.stateNode = t, Vl(l));
        }
        return Tt(l), null;
      case 5:
        if (Du(l), u = l.type, t !== null && l.stateNode != null)
          t.memoizedProps !== a && Vl(l);
        else {
          if (!a) {
            if (l.stateNode === null)
              throw Error(s(166));
            return Tt(l), null;
          }
          if (n = Q.current, ia(l))
            Vs(l);
          else {
            var i = Nn(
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
            n[Zt] = l, n[It] = a;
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
            a && Vl(l);
          }
        }
        return Tt(l), Rc(
          l,
          l.type,
          t === null ? null : t.memoizedProps,
          l.pendingProps,
          e
        ), null;
      case 6:
        if (t && l.stateNode != null)
          t.memoizedProps !== a && Vl(l);
        else {
          if (typeof a != "string" && l.stateNode === null)
            throw Error(s(166));
          if (t = I.current, ia(l)) {
            if (t = l.stateNode, e = l.memoizedProps, a = null, u = Lt, u !== null)
              switch (u.tag) {
                case 27:
                case 5:
                  a = u.memoizedProps;
              }
            t[Zt] = l, t = !!(t.nodeValue === e || a !== null && a.suppressHydrationWarning === !0 || fd(t.nodeValue, e)), t || ue(l, !0);
          } else
            t = Nn(t).createTextNode(
              a
            ), t[Zt] = l, l.stateNode = t;
        }
        return Tt(l), null;
      case 31:
        if (e = l.memoizedState, t === null || t.memoizedState !== null) {
          if (a = ia(l), e !== null) {
            if (t === null) {
              if (!a) throw Error(s(318));
              if (t = l.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(s(557));
              t[Zt] = l;
            } else
              Ne(), (l.flags & 128) === 0 && (l.memoizedState = null), l.flags |= 4;
            Tt(l), t = !1;
          } else
            e = Gi(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = e), t = !0;
          if (!t)
            return l.flags & 256 ? (rl(l), l) : (rl(l), null);
          if ((l.flags & 128) !== 0)
            throw Error(s(558));
        }
        return Tt(l), null;
      case 13:
        if (a = l.memoizedState, t === null || t.memoizedState !== null && t.memoizedState.dehydrated !== null) {
          if (u = ia(l), a !== null && a.dehydrated !== null) {
            if (t === null) {
              if (!u) throw Error(s(318));
              if (u = l.memoizedState, u = u !== null ? u.dehydrated : null, !u) throw Error(s(317));
              u[Zt] = l;
            } else
              Ne(), (l.flags & 128) === 0 && (l.memoizedState = null), l.flags |= 4;
            Tt(l), u = !1;
          } else
            u = Gi(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = u), u = !0;
          if (!u)
            return l.flags & 256 ? (rl(l), l) : (rl(l), null);
        }
        return rl(l), (l.flags & 128) !== 0 ? (l.lanes = e, l) : (e = a !== null, t = t !== null && t.memoizedState !== null, e && (a = l.child, u = null, a.alternate !== null && a.alternate.memoizedState !== null && a.alternate.memoizedState.cachePool !== null && (u = a.alternate.memoizedState.cachePool.pool), n = null, a.memoizedState !== null && a.memoizedState.cachePool !== null && (n = a.memoizedState.cachePool.pool), n !== u && (a.flags |= 2048)), e !== t && e && (l.child.flags |= 8192), Sn(l, l.updateQueue), Tt(l), null);
      case 4:
        return xt(), t === null && Pc(l.stateNode.containerInfo), Tt(l), null;
      case 10:
        return Xl(l.type), Tt(l), null;
      case 19:
        if (M(Ut), a = l.memoizedState, a === null) return Tt(l), null;
        if (u = (l.flags & 128) !== 0, n = a.rendering, n === null)
          if (u) nu(a, !1);
          else {
            if (Dt !== 0 || t !== null && (t.flags & 128) !== 0)
              for (t = l.child; t !== null; ) {
                if (n = un(t), n !== null) {
                  for (l.flags |= 128, nu(a, !1), t = n.updateQueue, l.updateQueue = t, Sn(l, t), l.subtreeFlags = 0, t = e, e = l.child; e !== null; )
                    Qs(e, t), e = e.sibling;
                  return N(
                    Ut,
                    Ut.current & 1 | 2
                  ), at && Yl(l, a.treeForkCount), l.child;
                }
                t = t.sibling;
              }
            a.tail !== null && nl() > An && (l.flags |= 128, u = !0, nu(a, !1), l.lanes = 4194304);
          }
        else {
          if (!u)
            if (t = un(n), t !== null) {
              if (l.flags |= 128, u = !0, t = t.updateQueue, l.updateQueue = t, Sn(l, t), nu(a, !0), a.tail === null && a.tailMode === "hidden" && !n.alternate && !at)
                return Tt(l), null;
            } else
              2 * nl() - a.renderingStartTime > An && e !== 536870912 && (l.flags |= 128, u = !0, nu(a, !1), l.lanes = 4194304);
          a.isBackwards ? (n.sibling = l.child, l.child = n) : (t = a.last, t !== null ? t.sibling = n : l.child = n, a.last = n);
        }
        return a.tail !== null ? (t = a.tail, a.rendering = t, a.tail = t.sibling, a.renderingStartTime = nl(), t.sibling = null, e = Ut.current, N(
          Ut,
          u ? e & 1 | 2 : e & 1
        ), at && Yl(l, a.treeForkCount), t) : (Tt(l), null);
      case 22:
      case 23:
        return rl(l), tc(), a = l.memoizedState !== null, t !== null ? t.memoizedState !== null !== a && (l.flags |= 8192) : a && (l.flags |= 8192), a ? (e & 536870912) !== 0 && (l.flags & 128) === 0 && (Tt(l), l.subtreeFlags & 6 && (l.flags |= 8192)) : Tt(l), e = l.updateQueue, e !== null && Sn(l, e.retryQueue), e = null, t !== null && t.memoizedState !== null && t.memoizedState.cachePool !== null && (e = t.memoizedState.cachePool.pool), a = null, l.memoizedState !== null && l.memoizedState.cachePool !== null && (a = l.memoizedState.cachePool.pool), a !== e && (l.flags |= 2048), t !== null && M(Be), null;
      case 24:
        return e = null, t !== null && (e = t.memoizedState.cache), l.memoizedState.cache !== e && (l.flags |= 2048), Xl(Nt), Tt(l), null;
      case 25:
        return null;
      case 30:
        return null;
    }
    throw Error(s(156, l.tag));
  }
  function q0(t, l) {
    switch (Qi(l), l.tag) {
      case 1:
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 3:
        return Xl(Nt), xt(), t = l.flags, (t & 65536) !== 0 && (t & 128) === 0 ? (l.flags = t & -65537 | 128, l) : null;
      case 26:
      case 27:
      case 5:
        return Du(l), null;
      case 31:
        if (l.memoizedState !== null) {
          if (rl(l), l.alternate === null)
            throw Error(s(340));
          Ne();
        }
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 13:
        if (rl(l), t = l.memoizedState, t !== null && t.dehydrated !== null) {
          if (l.alternate === null)
            throw Error(s(340));
          Ne();
        }
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 19:
        return M(Ut), null;
      case 4:
        return xt(), null;
      case 10:
        return Xl(l.type), null;
      case 22:
      case 23:
        return rl(l), tc(), t !== null && M(Be), t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 24:
        return Xl(Nt), null;
      case 25:
        return null;
      default:
        return null;
    }
  }
  function yr(t, l) {
    switch (Qi(l), l.tag) {
      case 3:
        Xl(Nt), xt();
        break;
      case 26:
      case 27:
      case 5:
        Du(l);
        break;
      case 4:
        xt();
        break;
      case 31:
        l.memoizedState !== null && rl(l);
        break;
      case 13:
        rl(l);
        break;
      case 19:
        M(Ut);
        break;
      case 10:
        Xl(l.type);
        break;
      case 22:
      case 23:
        rl(l), tc(), t !== null && M(Be);
        break;
      case 24:
        Xl(Nt);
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
    } catch (c) {
      mt(l, l.return, c);
    }
  }
  function re(t, l, e) {
    try {
      var a = l.updateQueue, u = a !== null ? a.lastEffect : null;
      if (u !== null) {
        var n = u.next;
        a = n;
        do {
          if ((a.tag & t) === t) {
            var i = a.inst, c = i.destroy;
            if (c !== void 0) {
              i.destroy = void 0, u = l;
              var o = e, v = c;
              try {
                v();
              } catch (_) {
                mt(
                  u,
                  o,
                  _
                );
              }
            }
          }
          a = a.next;
        } while (a !== n);
      }
    } catch (_) {
      mt(l, l.return, _);
    }
  }
  function mr(t) {
    var l = t.updateQueue;
    if (l !== null) {
      var e = t.stateNode;
      try {
        ao(l, e);
      } catch (a) {
        mt(t, t.return, a);
      }
    }
  }
  function hr(t, l, e) {
    e.props = Ge(
      t.type,
      t.memoizedProps
    ), e.state = t.memoizedState;
    try {
      e.componentWillUnmount();
    } catch (a) {
      mt(t, l, a);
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
      mt(t, l, u);
    }
  }
  function jl(t, l) {
    var e = t.ref, a = t.refCleanup;
    if (e !== null)
      if (typeof a == "function")
        try {
          a();
        } catch (u) {
          mt(t, l, u);
        } finally {
          t.refCleanup = null, t = t.alternate, t != null && (t.refCleanup = null);
        }
      else if (typeof e == "function")
        try {
          e(null);
        } catch (u) {
          mt(t, l, u);
        }
      else e.current = null;
  }
  function vr(t) {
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
      mt(t, t.return, u);
    }
  }
  function jc(t, l, e) {
    try {
      var a = t.stateNode;
      nm(a, t.type, e, l), a[It] = l;
    } catch (u) {
      mt(t, t.return, u);
    }
  }
  function gr(t) {
    return t.tag === 5 || t.tag === 3 || t.tag === 26 || t.tag === 27 && Se(t.type) || t.tag === 4;
  }
  function Nc(t) {
    t: for (; ; ) {
      for (; t.sibling === null; ) {
        if (t.return === null || gr(t.return)) return null;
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
      t = t.stateNode, l ? (e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e).insertBefore(t, l) : (l = e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e, l.appendChild(t), e = e._reactRootContainer, e != null || l.onclick !== null || (l.onclick = Cl));
    else if (a !== 4 && (a === 27 && Se(t.type) && (e = t.stateNode, l = null), t = t.child, t !== null))
      for (Hc(t, l, e), t = t.sibling; t !== null; )
        Hc(t, l, e), t = t.sibling;
  }
  function bn(t, l, e) {
    var a = t.tag;
    if (a === 5 || a === 6)
      t = t.stateNode, l ? e.insertBefore(t, l) : e.appendChild(t);
    else if (a !== 4 && (a === 27 && Se(t.type) && (e = t.stateNode), t = t.child, t !== null))
      for (bn(t, l, e), t = t.sibling; t !== null; )
        bn(t, l, e), t = t.sibling;
  }
  function Sr(t) {
    var l = t.stateNode, e = t.memoizedProps;
    try {
      for (var a = t.type, u = l.attributes; u.length; )
        l.removeAttributeNode(u[0]);
      Jt(l, a, e), l[Zt] = t, l[It] = e;
    } catch (n) {
      mt(t, t.return, n);
    }
  }
  var Kl = !1, Bt = !1, Cc = !1, br = typeof WeakSet == "function" ? WeakSet : Set, Gt = null;
  function Y0(t, l) {
    if (t = t.containerInfo, ef = Xn, t = Us(t), Di(t)) {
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
            var i = 0, c = -1, o = -1, v = 0, _ = 0, O = t, g = null;
            l: for (; ; ) {
              for (var S; O !== e || u !== 0 && O.nodeType !== 3 || (c = i + u), O !== n || a !== 0 && O.nodeType !== 3 || (o = i + a), O.nodeType === 3 && (i += O.nodeValue.length), (S = O.firstChild) !== null; )
                g = O, O = S;
              for (; ; ) {
                if (O === t) break l;
                if (g === e && ++v === u && (c = i), g === n && ++_ === a && (o = i), (S = O.nextSibling) !== null) break;
                O = g, g = O.parentNode;
              }
              O = S;
            }
            e = c === -1 || o === -1 ? null : { start: c, end: o };
          } else e = null;
        }
      e = e || { start: 0, end: 0 };
    } else e = null;
    for (af = { focusedElem: t, selectionRange: e }, Xn = !1, Gt = l; Gt !== null; )
      if (l = Gt, t = l.child, (l.subtreeFlags & 1028) !== 0 && t !== null)
        t.return = l, Gt = t;
      else
        for (; Gt !== null; ) {
          switch (l = Gt, n = l.alternate, t = l.flags, l.tag) {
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
                  var C = Ge(
                    e.type,
                    u
                  );
                  t = a.getSnapshotBeforeUpdate(
                    C,
                    n
                  ), a.__reactInternalSnapshotBeforeUpdate = t;
                } catch (K) {
                  mt(
                    e,
                    e.return,
                    K
                  );
                }
              }
              break;
            case 3:
              if ((t & 1024) !== 0) {
                if (t = l.stateNode.containerInfo, e = t.nodeType, e === 9)
                  cf(t);
                else if (e === 1)
                  switch (t.nodeName) {
                    case "HEAD":
                    case "HTML":
                    case "BODY":
                      cf(t);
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
              if ((t & 1024) !== 0) throw Error(s(163));
          }
          if (t = l.sibling, t !== null) {
            t.return = l.return, Gt = t;
            break;
          }
          Gt = l.return;
        }
  }
  function pr(t, l, e) {
    var a = e.flags;
    switch (e.tag) {
      case 0:
      case 11:
      case 15:
        wl(t, e), a & 4 && iu(5, e);
        break;
      case 1:
        if (wl(t, e), a & 4)
          if (t = e.stateNode, l === null)
            try {
              t.componentDidMount();
            } catch (i) {
              mt(e, e.return, i);
            }
          else {
            var u = Ge(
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
              mt(
                e,
                e.return,
                i
              );
            }
          }
        a & 64 && mr(e), a & 512 && cu(e, e.return);
        break;
      case 3:
        if (wl(t, e), a & 64 && (t = e.updateQueue, t !== null)) {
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
            ao(t, l);
          } catch (i) {
            mt(e, e.return, i);
          }
        }
        break;
      case 27:
        l === null && a & 4 && Sr(e);
      case 26:
      case 5:
        wl(t, e), l === null && a & 4 && vr(e), a & 512 && cu(e, e.return);
        break;
      case 12:
        wl(t, e);
        break;
      case 31:
        wl(t, e), a & 4 && Ar(t, e);
        break;
      case 13:
        wl(t, e), a & 4 && _r(t, e), a & 64 && (t = e.memoizedState, t !== null && (t = t.dehydrated, t !== null && (e = w0.bind(
          null,
          e
        ), ym(t, e))));
        break;
      case 22:
        if (a = e.memoizedState !== null || Kl, !a) {
          l = l !== null && l.memoizedState !== null || Bt, u = Kl;
          var n = Bt;
          Kl = a, (Bt = l) && !n ? $l(
            t,
            e,
            (e.subtreeFlags & 8772) !== 0
          ) : wl(t, e), Kl = u, Bt = n;
        }
        break;
      case 30:
        break;
      default:
        wl(t, e);
    }
  }
  function Tr(t) {
    var l = t.alternate;
    l !== null && (t.alternate = null, Tr(l)), t.child = null, t.deletions = null, t.sibling = null, t.tag === 5 && (l = t.stateNode, l !== null && ri(l)), t.stateNode = null, t.return = null, t.dependencies = null, t.memoizedProps = null, t.memoizedState = null, t.pendingProps = null, t.stateNode = null, t.updateQueue = null;
  }
  var _t = null, tl = !1;
  function Jl(t, l, e) {
    for (e = e.child; e !== null; )
      zr(t, l, e), e = e.sibling;
  }
  function zr(t, l, e) {
    if (il && typeof il.onCommitFiberUnmount == "function")
      try {
        il.onCommitFiberUnmount(Ra, e);
      } catch {
      }
    switch (e.tag) {
      case 26:
        Bt || jl(e, l), Jl(
          t,
          l,
          e
        ), e.memoizedState ? e.memoizedState.count-- : e.stateNode && (e = e.stateNode, e.parentNode.removeChild(e));
        break;
      case 27:
        Bt || jl(e, l);
        var a = _t, u = tl;
        Se(e.type) && (_t = e.stateNode, tl = !1), Jl(
          t,
          l,
          e
        ), vu(e.stateNode), _t = a, tl = u;
        break;
      case 5:
        Bt || jl(e, l);
      case 6:
        if (a = _t, u = tl, _t = null, Jl(
          t,
          l,
          e
        ), _t = a, tl = u, _t !== null)
          if (tl)
            try {
              (_t.nodeType === 9 ? _t.body : _t.nodeName === "HTML" ? _t.ownerDocument.body : _t).removeChild(e.stateNode);
            } catch (n) {
              mt(
                e,
                l,
                n
              );
            }
          else
            try {
              _t.removeChild(e.stateNode);
            } catch (n) {
              mt(
                e,
                l,
                n
              );
            }
        break;
      case 18:
        _t !== null && (tl ? (t = _t, md(
          t.nodeType === 9 ? t.body : t.nodeName === "HTML" ? t.ownerDocument.body : t,
          e.stateNode
        ), Oa(t)) : md(_t, e.stateNode));
        break;
      case 4:
        a = _t, u = tl, _t = e.stateNode.containerInfo, tl = !0, Jl(
          t,
          l,
          e
        ), _t = a, tl = u;
        break;
      case 0:
      case 11:
      case 14:
      case 15:
        re(2, e, l), Bt || re(4, e, l), Jl(
          t,
          l,
          e
        );
        break;
      case 1:
        Bt || (jl(e, l), a = e.stateNode, typeof a.componentWillUnmount == "function" && hr(
          e,
          l,
          a
        )), Jl(
          t,
          l,
          e
        );
        break;
      case 21:
        Jl(
          t,
          l,
          e
        );
        break;
      case 22:
        Bt = (a = Bt) || e.memoizedState !== null, Jl(
          t,
          l,
          e
        ), Bt = a;
        break;
      default:
        Jl(
          t,
          l,
          e
        );
    }
  }
  function Ar(t, l) {
    if (l.memoizedState === null && (t = l.alternate, t !== null && (t = t.memoizedState, t !== null))) {
      t = t.dehydrated;
      try {
        Oa(t);
      } catch (e) {
        mt(l, l.return, e);
      }
    }
  }
  function _r(t, l) {
    if (l.memoizedState === null && (t = l.alternate, t !== null && (t = t.memoizedState, t !== null && (t = t.dehydrated, t !== null))))
      try {
        Oa(t);
      } catch (e) {
        mt(l, l.return, e);
      }
  }
  function Q0(t) {
    switch (t.tag) {
      case 31:
      case 13:
      case 19:
        var l = t.stateNode;
        return l === null && (l = t.stateNode = new br()), l;
      case 22:
        return t = t.stateNode, l = t._retryCache, l === null && (l = t._retryCache = new br()), l;
      default:
        throw Error(s(435, t.tag));
    }
  }
  function pn(t, l) {
    var e = Q0(t);
    l.forEach(function(a) {
      if (!e.has(a)) {
        e.add(a);
        var u = $0.bind(null, t, a);
        a.then(u, u);
      }
    });
  }
  function ll(t, l) {
    var e = l.deletions;
    if (e !== null)
      for (var a = 0; a < e.length; a++) {
        var u = e[a], n = t, i = l, c = i;
        t: for (; c !== null; ) {
          switch (c.tag) {
            case 27:
              if (Se(c.type)) {
                _t = c.stateNode, tl = !1;
                break t;
              }
              break;
            case 5:
              _t = c.stateNode, tl = !1;
              break t;
            case 3:
            case 4:
              _t = c.stateNode.containerInfo, tl = !0;
              break t;
          }
          c = c.return;
        }
        if (_t === null) throw Error(s(160));
        zr(n, i, u), _t = null, tl = !1, n = u.alternate, n !== null && (n.return = null), u.return = null;
      }
    if (l.subtreeFlags & 13886)
      for (l = l.child; l !== null; )
        Er(l, t), l = l.sibling;
  }
  var Dl = null;
  function Er(t, l) {
    var e = t.alternate, a = t.flags;
    switch (t.tag) {
      case 0:
      case 11:
      case 14:
      case 15:
        ll(l, t), el(t), a & 4 && (re(3, t, t.return), iu(3, t), re(5, t, t.return));
        break;
      case 1:
        ll(l, t), el(t), a & 512 && (Bt || e === null || jl(e, e.return)), a & 64 && Kl && (t = t.updateQueue, t !== null && (a = t.callbacks, a !== null && (e = t.shared.hiddenCallbacks, t.shared.hiddenCallbacks = e === null ? a : e.concat(a))));
        break;
      case 26:
        var u = Dl;
        if (ll(l, t), el(t), a & 512 && (Bt || e === null || jl(e, e.return)), a & 4) {
          var n = e !== null ? e.memoizedState : null;
          if (a = t.memoizedState, e === null)
            if (a === null)
              if (t.stateNode === null) {
                t: {
                  a = t.type, e = t.memoizedProps, u = u.ownerDocument || u;
                  l: switch (a) {
                    case "title":
                      n = u.getElementsByTagName("title")[0], (!n || n[Ha] || n[Zt] || n.namespaceURI === "http://www.w3.org/2000/svg" || n.hasAttribute("itemprop")) && (n = u.createElement(a), u.head.insertBefore(
                        n,
                        u.querySelector("head > title")
                      )), Jt(n, a, e), n[Zt] = t, Xt(n), a = n;
                      break t;
                    case "link":
                      var i = Ed(
                        "link",
                        "href",
                        u
                      ).get(a + (e.href || ""));
                      if (i) {
                        for (var c = 0; c < i.length; c++)
                          if (n = i[c], n.getAttribute("href") === (e.href == null || e.href === "" ? null : e.href) && n.getAttribute("rel") === (e.rel == null ? null : e.rel) && n.getAttribute("title") === (e.title == null ? null : e.title) && n.getAttribute("crossorigin") === (e.crossOrigin == null ? null : e.crossOrigin)) {
                            i.splice(c, 1);
                            break l;
                          }
                      }
                      n = u.createElement(a), Jt(n, a, e), u.head.appendChild(n);
                      break;
                    case "meta":
                      if (i = Ed(
                        "meta",
                        "content",
                        u
                      ).get(a + (e.content || ""))) {
                        for (c = 0; c < i.length; c++)
                          if (n = i[c], n.getAttribute("content") === (e.content == null ? null : "" + e.content) && n.getAttribute("name") === (e.name == null ? null : e.name) && n.getAttribute("property") === (e.property == null ? null : e.property) && n.getAttribute("http-equiv") === (e.httpEquiv == null ? null : e.httpEquiv) && n.getAttribute("charset") === (e.charSet == null ? null : e.charSet)) {
                            i.splice(c, 1);
                            break l;
                          }
                      }
                      n = u.createElement(a), Jt(n, a, e), u.head.appendChild(n);
                      break;
                    default:
                      throw Error(s(468, a));
                  }
                  n[Zt] = t, Xt(n), a = n;
                }
                t.stateNode = a;
              } else
                Md(
                  u,
                  t.type,
                  t.stateNode
                );
            else
              t.stateNode = _d(
                u,
                a,
                t.memoizedProps
              );
          else
            n !== a ? (n === null ? e.stateNode !== null && (e = e.stateNode, e.parentNode.removeChild(e)) : n.count--, a === null ? Md(
              u,
              t.type,
              t.stateNode
            ) : _d(
              u,
              a,
              t.memoizedProps
            )) : a === null && t.stateNode !== null && jc(
              t,
              t.memoizedProps,
              e.memoizedProps
            );
        }
        break;
      case 27:
        ll(l, t), el(t), a & 512 && (Bt || e === null || jl(e, e.return)), e !== null && a & 4 && jc(
          t,
          t.memoizedProps,
          e.memoizedProps
        );
        break;
      case 5:
        if (ll(l, t), el(t), a & 512 && (Bt || e === null || jl(e, e.return)), t.flags & 32) {
          u = t.stateNode;
          try {
            ke(u, "");
          } catch (C) {
            mt(t, t.return, C);
          }
        }
        a & 4 && t.stateNode != null && (u = t.memoizedProps, jc(
          t,
          u,
          e !== null ? e.memoizedProps : u
        )), a & 1024 && (Cc = !0);
        break;
      case 6:
        if (ll(l, t), el(t), a & 4) {
          if (t.stateNode === null)
            throw Error(s(162));
          a = t.memoizedProps, e = t.stateNode;
          try {
            e.nodeValue = a;
          } catch (C) {
            mt(t, t.return, C);
          }
        }
        break;
      case 3:
        if (Bn = null, u = Dl, Dl = Hn(l.containerInfo), ll(l, t), Dl = u, el(t), a & 4 && e !== null && e.memoizedState.isDehydrated)
          try {
            Oa(l.containerInfo);
          } catch (C) {
            mt(t, t.return, C);
          }
        Cc && (Cc = !1, Mr(t));
        break;
      case 4:
        a = Dl, Dl = Hn(
          t.stateNode.containerInfo
        ), ll(l, t), el(t), Dl = a;
        break;
      case 12:
        ll(l, t), el(t);
        break;
      case 31:
        ll(l, t), el(t), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, pn(t, a)));
        break;
      case 13:
        ll(l, t), el(t), t.child.flags & 8192 && t.memoizedState !== null != (e !== null && e.memoizedState !== null) && (zn = nl()), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, pn(t, a)));
        break;
      case 22:
        u = t.memoizedState !== null;
        var o = e !== null && e.memoizedState !== null, v = Kl, _ = Bt;
        if (Kl = v || u, Bt = _ || o, ll(l, t), Bt = _, Kl = v, el(t), a & 8192)
          t: for (l = t.stateNode, l._visibility = u ? l._visibility & -2 : l._visibility | 1, u && (e === null || o || Kl || Bt || Ze(t)), e = null, l = t; ; ) {
            if (l.tag === 5 || l.tag === 26) {
              if (e === null) {
                o = e = l;
                try {
                  if (n = o.stateNode, u)
                    i = n.style, typeof i.setProperty == "function" ? i.setProperty("display", "none", "important") : i.display = "none";
                  else {
                    c = o.stateNode;
                    var O = o.memoizedProps.style, g = O != null && O.hasOwnProperty("display") ? O.display : null;
                    c.style.display = g == null || typeof g == "boolean" ? "" : ("" + g).trim();
                  }
                } catch (C) {
                  mt(o, o.return, C);
                }
              }
            } else if (l.tag === 6) {
              if (e === null) {
                o = l;
                try {
                  o.stateNode.nodeValue = u ? "" : o.memoizedProps;
                } catch (C) {
                  mt(o, o.return, C);
                }
              }
            } else if (l.tag === 18) {
              if (e === null) {
                o = l;
                try {
                  var S = o.stateNode;
                  u ? hd(S, !0) : hd(o.stateNode, !1);
                } catch (C) {
                  mt(o, o.return, C);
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
        ll(l, t), el(t), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, pn(t, a)));
        break;
      case 30:
        break;
      case 21:
        break;
      default:
        ll(l, t), el(t);
    }
  }
  function el(t) {
    var l = t.flags;
    if (l & 2) {
      try {
        for (var e, a = t.return; a !== null; ) {
          if (gr(a)) {
            e = a;
            break;
          }
          a = a.return;
        }
        if (e == null) throw Error(s(160));
        switch (e.tag) {
          case 27:
            var u = e.stateNode, n = Nc(t);
            bn(t, n, u);
            break;
          case 5:
            var i = e.stateNode;
            e.flags & 32 && (ke(i, ""), e.flags &= -33);
            var c = Nc(t);
            bn(t, c, i);
            break;
          case 3:
          case 4:
            var o = e.stateNode.containerInfo, v = Nc(t);
            Hc(
              t,
              v,
              o
            );
            break;
          default:
            throw Error(s(161));
        }
      } catch (_) {
        mt(t, t.return, _);
      }
      t.flags &= -3;
    }
    l & 4096 && (t.flags &= -4097);
  }
  function Mr(t) {
    if (t.subtreeFlags & 1024)
      for (t = t.child; t !== null; ) {
        var l = t;
        Mr(l), l.tag === 5 && l.flags & 1024 && l.stateNode.reset(), t = t.sibling;
      }
  }
  function wl(t, l) {
    if (l.subtreeFlags & 8772)
      for (l = l.child; l !== null; )
        pr(t, l.alternate, l), l = l.sibling;
  }
  function Ze(t) {
    for (t = t.child; t !== null; ) {
      var l = t;
      switch (l.tag) {
        case 0:
        case 11:
        case 14:
        case 15:
          re(4, l, l.return), Ze(l);
          break;
        case 1:
          jl(l, l.return);
          var e = l.stateNode;
          typeof e.componentWillUnmount == "function" && hr(
            l,
            l.return,
            e
          ), Ze(l);
          break;
        case 27:
          vu(l.stateNode);
        case 26:
        case 5:
          jl(l, l.return), Ze(l);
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
            } catch (v) {
              mt(a, a.return, v);
            }
          if (a = n, u = a.updateQueue, u !== null) {
            var c = a.stateNode;
            try {
              var o = u.shared.hiddenCallbacks;
              if (o !== null)
                for (u.shared.hiddenCallbacks = null, u = 0; u < o.length; u++)
                  eo(o[u], c);
            } catch (v) {
              mt(a, a.return, v);
            }
          }
          e && i & 64 && mr(n), cu(n, n.return);
          break;
        case 27:
          Sr(n);
        case 26:
        case 5:
          $l(
            u,
            n,
            e
          ), e && a === null && i & 4 && vr(n), cu(n, n.return);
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
          ), e && i & 4 && Ar(u, n);
          break;
        case 13:
          $l(
            u,
            n,
            e
          ), e && i & 4 && _r(u, n);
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
  function Bc(t, l) {
    var e = null;
    t !== null && t.memoizedState !== null && t.memoizedState.cachePool !== null && (e = t.memoizedState.cachePool.pool), t = null, l.memoizedState !== null && l.memoizedState.cachePool !== null && (t = l.memoizedState.cachePool.pool), t !== e && (t != null && t.refCount++, e != null && wa(e));
  }
  function qc(t, l) {
    t = null, l.alternate !== null && (t = l.alternate.memoizedState.cache), l = l.memoizedState.cache, l !== t && (l.refCount++, t != null && wa(t));
  }
  function xl(t, l, e, a) {
    if (l.subtreeFlags & 10256)
      for (l = l.child; l !== null; )
        Or(
          t,
          l,
          e,
          a
        ), l = l.sibling;
  }
  function Or(t, l, e, a) {
    var u = l.flags;
    switch (l.tag) {
      case 0:
      case 11:
      case 15:
        xl(
          t,
          l,
          e,
          a
        ), u & 2048 && iu(9, l);
        break;
      case 1:
        xl(
          t,
          l,
          e,
          a
        );
        break;
      case 3:
        xl(
          t,
          l,
          e,
          a
        ), u & 2048 && (t = null, l.alternate !== null && (t = l.alternate.memoizedState.cache), l = l.memoizedState.cache, l !== t && (l.refCount++, t != null && wa(t)));
        break;
      case 12:
        if (u & 2048) {
          xl(
            t,
            l,
            e,
            a
          ), t = l.stateNode;
          try {
            var n = l.memoizedProps, i = n.id, c = n.onPostCommit;
            typeof c == "function" && c(
              i,
              l.alternate === null ? "mount" : "update",
              t.passiveEffectDuration,
              -0
            );
          } catch (o) {
            mt(l, l.return, o);
          }
        } else
          xl(
            t,
            l,
            e,
            a
          );
        break;
      case 31:
        xl(
          t,
          l,
          e,
          a
        );
        break;
      case 13:
        xl(
          t,
          l,
          e,
          a
        );
        break;
      case 23:
        break;
      case 22:
        n = l.stateNode, i = l.alternate, l.memoizedState !== null ? n._visibility & 2 ? xl(
          t,
          l,
          e,
          a
        ) : fu(t, l) : n._visibility & 2 ? xl(
          t,
          l,
          e,
          a
        ) : (n._visibility |= 2, va(
          t,
          l,
          e,
          a,
          (l.subtreeFlags & 10256) !== 0 || !1
        )), u & 2048 && Bc(i, l);
        break;
      case 24:
        xl(
          t,
          l,
          e,
          a
        ), u & 2048 && qc(l.alternate, l);
        break;
      default:
        xl(
          t,
          l,
          e,
          a
        );
    }
  }
  function va(t, l, e, a, u) {
    for (u = u && ((l.subtreeFlags & 10256) !== 0 || !1), l = l.child; l !== null; ) {
      var n = t, i = l, c = e, o = a, v = i.flags;
      switch (i.tag) {
        case 0:
        case 11:
        case 15:
          va(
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
          var _ = i.stateNode;
          i.memoizedState !== null ? _._visibility & 2 ? va(
            n,
            i,
            c,
            o,
            u
          ) : fu(
            n,
            i
          ) : (_._visibility |= 2, va(
            n,
            i,
            c,
            o,
            u
          )), u && v & 2048 && Bc(
            i.alternate,
            i
          );
          break;
        case 24:
          va(
            n,
            i,
            c,
            o,
            u
          ), u && v & 2048 && qc(i.alternate, i);
          break;
        default:
          va(
            n,
            i,
            c,
            o,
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
        l = l.sibling;
      }
  }
  var su = 8192;
  function ga(t, l, e) {
    if (t.subtreeFlags & su)
      for (t = t.child; t !== null; )
        Dr(
          t,
          l,
          e
        ), t = t.sibling;
  }
  function Dr(t, l, e) {
    switch (t.tag) {
      case 26:
        ga(
          t,
          l,
          e
        ), t.flags & su && t.memoizedState !== null && Em(
          e,
          Dl,
          t.memoizedState,
          t.memoizedProps
        );
        break;
      case 5:
        ga(
          t,
          l,
          e
        );
        break;
      case 3:
      case 4:
        var a = Dl;
        Dl = Hn(t.stateNode.containerInfo), ga(
          t,
          l,
          e
        ), Dl = a;
        break;
      case 22:
        t.memoizedState === null && (a = t.alternate, a !== null && a.memoizedState !== null ? (a = su, su = 16777216, ga(
          t,
          l,
          e
        ), su = a) : ga(
          t,
          l,
          e
        ));
        break;
      default:
        ga(
          t,
          l,
          e
        );
    }
  }
  function xr(t) {
    var l = t.alternate;
    if (l !== null && (t = l.child, t !== null)) {
      l.child = null;
      do
        l = t.sibling, t.sibling = null, t = l;
      while (t !== null);
    }
  }
  function ou(t) {
    var l = t.deletions;
    if ((t.flags & 16) !== 0) {
      if (l !== null)
        for (var e = 0; e < l.length; e++) {
          var a = l[e];
          Gt = a, Rr(
            a,
            t
          );
        }
      xr(t);
    }
    if (t.subtreeFlags & 10256)
      for (t = t.child; t !== null; )
        Ur(t), t = t.sibling;
  }
  function Ur(t) {
    switch (t.tag) {
      case 0:
      case 11:
      case 15:
        ou(t), t.flags & 2048 && re(9, t, t.return);
        break;
      case 3:
        ou(t);
        break;
      case 12:
        ou(t);
        break;
      case 22:
        var l = t.stateNode;
        t.memoizedState !== null && l._visibility & 2 && (t.return === null || t.return.tag !== 13) ? (l._visibility &= -3, Tn(t)) : ou(t);
        break;
      default:
        ou(t);
    }
  }
  function Tn(t) {
    var l = t.deletions;
    if ((t.flags & 16) !== 0) {
      if (l !== null)
        for (var e = 0; e < l.length; e++) {
          var a = l[e];
          Gt = a, Rr(
            a,
            t
          );
        }
      xr(t);
    }
    for (t = t.child; t !== null; ) {
      switch (l = t, l.tag) {
        case 0:
        case 11:
        case 15:
          re(8, l, l.return), Tn(l);
          break;
        case 22:
          e = l.stateNode, e._visibility & 2 && (e._visibility &= -3, Tn(l));
          break;
        default:
          Tn(l);
      }
      t = t.sibling;
    }
  }
  function Rr(t, l) {
    for (; Gt !== null; ) {
      var e = Gt;
      switch (e.tag) {
        case 0:
        case 11:
        case 15:
          re(8, e, l);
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
      if (a = e.child, a !== null) a.return = e, Gt = a;
      else
        t: for (e = t; Gt !== null; ) {
          a = Gt;
          var u = a.sibling, n = a.return;
          if (Tr(a), a === e) {
            Gt = null;
            break t;
          }
          if (u !== null) {
            u.return = n, Gt = u;
            break t;
          }
          Gt = n;
        }
    }
  }
  var X0 = {
    getCacheForType: function(t) {
      var l = Vt(Nt), e = l.data.get(t);
      return e === void 0 && (e = t(), l.data.set(t, e)), e;
    },
    cacheSignal: function() {
      return Vt(Nt).controller.signal;
    }
  }, G0 = typeof WeakMap == "function" ? WeakMap : Map, ot = 0, bt = null, P = null, lt = 0, yt = 0, dl = null, de = !1, Sa = !1, Yc = !1, Wl = 0, Dt = 0, ye = 0, Le = 0, Qc = 0, yl = 0, ba = 0, ru = null, al = null, Xc = !1, zn = 0, jr = 0, An = 1 / 0, _n = null, me = null, Yt = 0, he = null, pa = null, kl = 0, Gc = 0, Zc = null, Nr = null, du = 0, Lc = null;
  function ml() {
    return (ot & 2) !== 0 && lt !== 0 ? lt & -lt : p.T !== null ? Wc() : $f();
  }
  function Hr() {
    if (yl === 0)
      if ((lt & 536870912) === 0 || at) {
        var t = Ru;
        Ru <<= 1, (Ru & 3932160) === 0 && (Ru = 262144), yl = t;
      } else yl = 536870912;
    return t = ol.current, t !== null && (t.flags |= 32), yl;
  }
  function ul(t, l, e) {
    (t === bt && (yt === 2 || yt === 9) || t.cancelPendingCommit !== null) && (Ta(t, 0), ve(
      t,
      lt,
      yl,
      !1
    )), Na(t, e), ((ot & 2) === 0 || t !== bt) && (t === bt && ((ot & 2) === 0 && (Le |= e), Dt === 4 && ve(
      t,
      lt,
      yl,
      !1
    )), Nl(t));
  }
  function Cr(t, l, e) {
    if ((ot & 6) !== 0) throw Error(s(327));
    var a = !e && (l & 127) === 0 && (l & t.expiredLanes) === 0 || ja(t, l), u = a ? V0(t, l) : Kc(t, l, !0), n = a;
    do {
      if (u === 0) {
        Sa && !a && ve(t, l, 0, !1);
        break;
      } else {
        if (e = t.current.alternate, n && !Z0(e)) {
          u = Kc(t, l, !1), n = !1;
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
              var c = t;
              u = ru;
              var o = c.current.memoizedState.isDehydrated;
              if (o && (Ta(c, i).flags |= 256), i = Kc(
                c,
                i,
                !1
              ), i !== 2) {
                if (Yc && !o) {
                  c.errorRecoveryDisabledLanes |= n, Le |= n, u = 4;
                  break t;
                }
                n = al, al = u, n !== null && (al === null ? al = n : al.push.apply(
                  al,
                  n
                ));
              }
              u = i;
            }
            if (n = !1, u !== 2) continue;
          }
        }
        if (u === 1) {
          Ta(t, 0), ve(t, l, 0, !0);
          break;
        }
        t: {
          switch (a = t, n = u, n) {
            case 0:
            case 1:
              throw Error(s(345));
            case 4:
              if ((l & 4194048) !== l) break;
            case 6:
              ve(
                a,
                l,
                yl,
                !de
              );
              break t;
            case 2:
              al = null;
              break;
            case 3:
            case 5:
              break;
            default:
              throw Error(s(329));
          }
          if ((l & 62914560) === l && (u = zn + 300 - nl(), 10 < u)) {
            if (ve(
              a,
              l,
              yl,
              !de
            ), Nu(a, 0, !0) !== 0) break t;
            kl = l, a.timeoutHandle = dd(
              Br.bind(
                null,
                a,
                e,
                al,
                _n,
                Xc,
                l,
                yl,
                Le,
                ba,
                de,
                n,
                "Throttled",
                -0,
                0
              ),
              u
            );
            break t;
          }
          Br(
            a,
            e,
            al,
            _n,
            Xc,
            l,
            yl,
            Le,
            ba,
            de,
            n,
            null,
            -0,
            0
          );
        }
      }
      break;
    } while (!0);
    Nl(t);
  }
  function Br(t, l, e, a, u, n, i, c, o, v, _, O, g, S) {
    if (t.timeoutHandle = -1, O = l.subtreeFlags, O & 8192 || (O & 16785408) === 16785408) {
      O = {
        stylesheets: null,
        count: 0,
        imgCount: 0,
        imgBytes: 0,
        suspenseyImages: [],
        waitingForImages: !0,
        waitingForViewTransition: !1,
        unsuspend: Cl
      }, Dr(
        l,
        n,
        O
      );
      var C = (n & 62914560) === n ? zn - nl() : (n & 4194048) === n ? jr - nl() : 0;
      if (C = Mm(
        O,
        C
      ), C !== null) {
        kl = n, t.cancelPendingCommit = C(
          Vr.bind(
            null,
            t,
            l,
            n,
            e,
            a,
            u,
            i,
            c,
            o,
            _,
            O,
            null,
            g,
            S
          )
        ), ve(t, n, i, !v);
        return;
      }
    }
    Vr(
      t,
      l,
      n,
      e,
      a,
      u,
      i,
      c,
      o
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
            if (!fl(n(), u)) return !1;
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
  function ve(t, l, e, a) {
    l &= ~Qc, l &= ~Le, t.suspendedLanes |= l, t.pingedLanes &= ~l, a && (t.warmLanes |= l), a = t.expirationTimes;
    for (var u = l; 0 < u; ) {
      var n = 31 - cl(u), i = 1 << n;
      a[n] = -1, u &= ~i;
    }
    e !== 0 && Kf(t, e, l);
  }
  function En() {
    return (ot & 6) === 0 ? (yu(0), !1) : !0;
  }
  function Vc() {
    if (P !== null) {
      if (yt === 0)
        var t = P.return;
      else
        t = P, Ql = He = null, ic(t), ra = null, Wa = 0, t = P;
      for (; t !== null; )
        yr(t.alternate, t), t = t.return;
      P = null;
    }
  }
  function Ta(t, l) {
    var e = t.timeoutHandle;
    e !== -1 && (t.timeoutHandle = -1, fm(e)), e = t.cancelPendingCommit, e !== null && (t.cancelPendingCommit = null, e()), kl = 0, Vc(), bt = t, P = e = ql(t.current, null), lt = l, yt = 0, dl = null, de = !1, Sa = ja(t, l), Yc = !1, ba = yl = Qc = Le = ye = Dt = 0, al = ru = null, Xc = !1, (l & 8) !== 0 && (l |= l & 32);
    var a = t.entangledLanes;
    if (a !== 0)
      for (t = t.entanglements, a &= l; 0 < a; ) {
        var u = 31 - cl(a), n = 1 << u;
        l |= t[u], a &= ~n;
      }
    return Wl = l, Ku(), e;
  }
  function qr(t, l) {
    W = null, p.H = au, l === oa || l === Pu ? (l = Is(), yt = 3) : l === $i ? (l = Is(), yt = 4) : yt = l === zc ? 8 : l !== null && typeof l == "object" && typeof l.then == "function" ? 6 : 1, dl = l, P === null && (Dt = 1, mn(
      t,
      bl(l, t.current)
    ));
  }
  function Yr() {
    var t = ol.current;
    return t === null ? !0 : (lt & 4194048) === lt ? Al === null : (lt & 62914560) === lt || (lt & 536870912) !== 0 ? t === Al : !1;
  }
  function Qr() {
    var t = p.H;
    return p.H = au, t === null ? au : t;
  }
  function Xr() {
    var t = p.A;
    return p.A = X0, t;
  }
  function Mn() {
    Dt = 4, de || (lt & 4194048) !== lt && ol.current !== null || (Sa = !0), (ye & 134217727) === 0 && (Le & 134217727) === 0 || bt === null || ve(
      bt,
      lt,
      yl,
      !1
    );
  }
  function Kc(t, l, e) {
    var a = ot;
    ot |= 2;
    var u = Qr(), n = Xr();
    (bt !== t || lt !== l) && (_n = null, Ta(t, l)), l = !1;
    var i = Dt;
    t: do
      try {
        if (yt !== 0 && P !== null) {
          var c = P, o = dl;
          switch (yt) {
            case 8:
              Vc(), i = 6;
              break t;
            case 3:
            case 2:
            case 9:
            case 6:
              ol.current === null && (l = !0);
              var v = yt;
              if (yt = 0, dl = null, za(t, c, o, v), e && Sa) {
                i = 0;
                break t;
              }
              break;
            default:
              v = yt, yt = 0, dl = null, za(t, c, o, v);
          }
        }
        L0(), i = Dt;
        break;
      } catch (_) {
        qr(t, _);
      }
    while (!0);
    return l && t.shellSuspendCounter++, Ql = He = null, ot = a, p.H = u, p.A = n, P === null && (bt = null, lt = 0, Ku()), i;
  }
  function L0() {
    for (; P !== null; ) Gr(P);
  }
  function V0(t, l) {
    var e = ot;
    ot |= 2;
    var a = Qr(), u = Xr();
    bt !== t || lt !== l ? (_n = null, An = nl() + 500, Ta(t, l)) : Sa = ja(
      t,
      l
    );
    t: do
      try {
        if (yt !== 0 && P !== null) {
          l = P;
          var n = dl;
          l: switch (yt) {
            case 1:
              yt = 0, dl = null, za(t, l, n, 1);
              break;
            case 2:
            case 9:
              if (ks(n)) {
                yt = 0, dl = null, Zr(l);
                break;
              }
              l = function() {
                yt !== 2 && yt !== 9 || bt !== t || (yt = 7), Nl(t);
              }, n.then(l, l);
              break t;
            case 3:
              yt = 7;
              break t;
            case 4:
              yt = 5;
              break t;
            case 7:
              ks(n) ? (yt = 0, dl = null, Zr(l)) : (yt = 0, dl = null, za(t, l, n, 7));
              break;
            case 5:
              var i = null;
              switch (P.tag) {
                case 26:
                  i = P.memoizedState;
                case 5:
                case 27:
                  var c = P;
                  if (i ? Od(i) : c.stateNode.complete) {
                    yt = 0, dl = null;
                    var o = c.sibling;
                    if (o !== null) P = o;
                    else {
                      var v = c.return;
                      v !== null ? (P = v, On(v)) : P = null;
                    }
                    break l;
                  }
              }
              yt = 0, dl = null, za(t, l, n, 5);
              break;
            case 6:
              yt = 0, dl = null, za(t, l, n, 6);
              break;
            case 8:
              Vc(), Dt = 6;
              break t;
            default:
              throw Error(s(462));
          }
        }
        K0();
        break;
      } catch (_) {
        qr(t, _);
      }
    while (!0);
    return Ql = He = null, p.H = a, p.A = u, ot = e, P !== null ? 0 : (bt = null, lt = 0, Ku(), Dt);
  }
  function K0() {
    for (; P !== null && !my(); )
      Gr(P);
  }
  function Gr(t) {
    var l = rr(t.alternate, t, Wl);
    t.memoizedProps = t.pendingProps, l === null ? On(t) : P = l;
  }
  function Zr(t) {
    var l = t, e = l.alternate;
    switch (l.tag) {
      case 15:
      case 0:
        l = nr(
          e,
          l,
          l.pendingProps,
          l.type,
          void 0,
          lt
        );
        break;
      case 11:
        l = nr(
          e,
          l,
          l.pendingProps,
          l.type.render,
          l.ref,
          lt
        );
        break;
      case 5:
        ic(l);
      default:
        yr(e, l), l = P = Qs(l, Wl), l = rr(e, l, Wl);
    }
    t.memoizedProps = t.pendingProps, l === null ? On(t) : P = l;
  }
  function za(t, l, e, a) {
    Ql = He = null, ic(l), ra = null, Wa = 0;
    var u = l.return;
    try {
      if (N0(
        t,
        u,
        l,
        e,
        lt
      )) {
        Dt = 1, mn(
          t,
          bl(e, t.current)
        ), P = null;
        return;
      }
    } catch (n) {
      if (u !== null) throw P = u, n;
      Dt = 1, mn(
        t,
        bl(e, t.current)
      ), P = null;
      return;
    }
    l.flags & 32768 ? (at || a === 1 ? t = !0 : Sa || (lt & 536870912) !== 0 ? t = !1 : (de = t = !0, (a === 2 || a === 9 || a === 3 || a === 6) && (a = ol.current, a !== null && a.tag === 13 && (a.flags |= 16384))), Lr(l, t)) : On(l);
  }
  function On(t) {
    var l = t;
    do {
      if ((l.flags & 32768) !== 0) {
        Lr(
          l,
          de
        );
        return;
      }
      t = l.return;
      var e = B0(
        l.alternate,
        l,
        Wl
      );
      if (e !== null) {
        P = e;
        return;
      }
      if (l = l.sibling, l !== null) {
        P = l;
        return;
      }
      P = l = t;
    } while (l !== null);
    Dt === 0 && (Dt = 5);
  }
  function Lr(t, l) {
    do {
      var e = q0(t.alternate, t);
      if (e !== null) {
        e.flags &= 32767, P = e;
        return;
      }
      if (e = t.return, e !== null && (e.flags |= 32768, e.subtreeFlags = 0, e.deletions = null), !l && (t = t.sibling, t !== null)) {
        P = t;
        return;
      }
      P = t = e;
    } while (t !== null);
    Dt = 6, P = null;
  }
  function Vr(t, l, e, a, u, n, i, c, o) {
    t.cancelPendingCommit = null;
    do
      Dn();
    while (Yt !== 0);
    if ((ot & 6) !== 0) throw Error(s(327));
    if (l !== null) {
      if (l === t.current) throw Error(s(177));
      if (n = l.lanes | l.childLanes, n |= Ni, _y(
        t,
        e,
        n,
        i,
        c,
        o
      ), t === bt && (P = bt = null, lt = 0), pa = l, he = t, kl = e, Gc = n, Zc = u, Nr = a, (l.subtreeFlags & 10256) !== 0 || (l.flags & 10256) !== 0 ? (t.callbackNode = null, t.callbackPriority = 0, W0(xu, function() {
        return Wr(), null;
      })) : (t.callbackNode = null, t.callbackPriority = 0), a = (l.flags & 13878) !== 0, (l.subtreeFlags & 13878) !== 0 || a) {
        a = p.T, p.T = null, u = R.p, R.p = 2, i = ot, ot |= 4;
        try {
          Y0(t, l, e);
        } finally {
          ot = i, R.p = u, p.T = a;
        }
      }
      Yt = 1, Kr(), Jr(), wr();
    }
  }
  function Kr() {
    if (Yt === 1) {
      Yt = 0;
      var t = he, l = pa, e = (l.flags & 13878) !== 0;
      if ((l.subtreeFlags & 13878) !== 0 || e) {
        e = p.T, p.T = null;
        var a = R.p;
        R.p = 2;
        var u = ot;
        ot |= 4;
        try {
          Er(l, t);
          var n = af, i = Us(t.containerInfo), c = n.focusedElem, o = n.selectionRange;
          if (i !== c && c && c.ownerDocument && xs(
            c.ownerDocument.documentElement,
            c
          )) {
            if (o !== null && Di(c)) {
              var v = o.start, _ = o.end;
              if (_ === void 0 && (_ = v), "selectionStart" in c)
                c.selectionStart = v, c.selectionEnd = Math.min(
                  _,
                  c.value.length
                );
              else {
                var O = c.ownerDocument || document, g = O && O.defaultView || window;
                if (g.getSelection) {
                  var S = g.getSelection(), C = c.textContent.length, K = Math.min(o.start, C), St = o.end === void 0 ? K : Math.min(o.end, C);
                  !S.extend && K > St && (i = St, St = K, K = i);
                  var m = Ds(
                    c,
                    K
                  ), d = Ds(
                    c,
                    St
                  );
                  if (m && d && (S.rangeCount !== 1 || S.anchorNode !== m.node || S.anchorOffset !== m.offset || S.focusNode !== d.node || S.focusOffset !== d.offset)) {
                    var h = O.createRange();
                    h.setStart(m.node, m.offset), S.removeAllRanges(), K > St ? (S.addRange(h), S.extend(d.node, d.offset)) : (h.setEnd(d.node, d.offset), S.addRange(h));
                  }
                }
              }
            }
            for (O = [], S = c; S = S.parentNode; )
              S.nodeType === 1 && O.push({
                element: S,
                left: S.scrollLeft,
                top: S.scrollTop
              });
            for (typeof c.focus == "function" && c.focus(), c = 0; c < O.length; c++) {
              var E = O[c];
              E.element.scrollLeft = E.left, E.element.scrollTop = E.top;
            }
          }
          Xn = !!ef, af = ef = null;
        } finally {
          ot = u, R.p = a, p.T = e;
        }
      }
      t.current = l, Yt = 2;
    }
  }
  function Jr() {
    if (Yt === 2) {
      Yt = 0;
      var t = he, l = pa, e = (l.flags & 8772) !== 0;
      if ((l.subtreeFlags & 8772) !== 0 || e) {
        e = p.T, p.T = null;
        var a = R.p;
        R.p = 2;
        var u = ot;
        ot |= 4;
        try {
          pr(t, l.alternate, l);
        } finally {
          ot = u, R.p = a, p.T = e;
        }
      }
      Yt = 3;
    }
  }
  function wr() {
    if (Yt === 4 || Yt === 3) {
      Yt = 0, hy();
      var t = he, l = pa, e = kl, a = Nr;
      (l.subtreeFlags & 10256) !== 0 || (l.flags & 10256) !== 0 ? Yt = 5 : (Yt = 0, pa = he = null, $r(t, t.pendingLanes));
      var u = t.pendingLanes;
      if (u === 0 && (me = null), si(e), l = l.stateNode, il && typeof il.onCommitFiberRoot == "function")
        try {
          il.onCommitFiberRoot(
            Ra,
            l,
            void 0,
            (l.current.flags & 128) === 128
          );
        } catch {
        }
      if (a !== null) {
        l = p.T, u = R.p, R.p = 2, p.T = null;
        try {
          for (var n = t.onRecoverableError, i = 0; i < a.length; i++) {
            var c = a[i];
            n(c.value, {
              componentStack: c.stack
            });
          }
        } finally {
          p.T = l, R.p = u;
        }
      }
      (kl & 3) !== 0 && Dn(), Nl(t), u = t.pendingLanes, (e & 261930) !== 0 && (u & 42) !== 0 ? t === Lc ? du++ : (du = 0, Lc = t) : du = 0, yu(0);
    }
  }
  function $r(t, l) {
    (t.pooledCacheLanes &= l) === 0 && (l = t.pooledCache, l != null && (t.pooledCache = null, wa(l)));
  }
  function Dn() {
    return Kr(), Jr(), wr(), Wr();
  }
  function Wr() {
    if (Yt !== 5) return !1;
    var t = he, l = Gc;
    Gc = 0;
    var e = si(kl), a = p.T, u = R.p;
    try {
      R.p = 32 > e ? 32 : e, p.T = null, e = Zc, Zc = null;
      var n = he, i = kl;
      if (Yt = 0, pa = he = null, kl = 0, (ot & 6) !== 0) throw Error(s(331));
      var c = ot;
      if (ot |= 4, Ur(n.current), Or(
        n,
        n.current,
        i,
        e
      ), ot = c, yu(0, !1), il && typeof il.onPostCommitFiberRoot == "function")
        try {
          il.onPostCommitFiberRoot(Ra, n);
        } catch {
        }
      return !0;
    } finally {
      R.p = u, p.T = a, $r(t, l);
    }
  }
  function kr(t, l, e) {
    l = bl(e, l), l = Tc(t.stateNode, l, 2), t = fe(t, l, 2), t !== null && (Na(t, 2), Nl(t));
  }
  function mt(t, l, e) {
    if (t.tag === 3)
      kr(t, t, e);
    else
      for (; l !== null; ) {
        if (l.tag === 3) {
          kr(
            l,
            t,
            e
          );
          break;
        } else if (l.tag === 1) {
          var a = l.stateNode;
          if (typeof l.type.getDerivedStateFromError == "function" || typeof a.componentDidCatch == "function" && (me === null || !me.has(a))) {
            t = bl(e, t), e = Fo(2), a = fe(l, e, 2), a !== null && (Io(
              e,
              a,
              l,
              t
            ), Na(a, 2), Nl(a));
            break;
          }
        }
        l = l.return;
      }
  }
  function Jc(t, l, e) {
    var a = t.pingCache;
    if (a === null) {
      a = t.pingCache = new G0();
      var u = /* @__PURE__ */ new Set();
      a.set(l, u);
    } else
      u = a.get(l), u === void 0 && (u = /* @__PURE__ */ new Set(), a.set(l, u));
    u.has(e) || (Yc = !0, u.add(e), t = J0.bind(null, t, l, e), l.then(t, t));
  }
  function J0(t, l, e) {
    var a = t.pingCache;
    a !== null && a.delete(l), t.pingedLanes |= t.suspendedLanes & e, t.warmLanes &= ~e, bt === t && (lt & e) === e && (Dt === 4 || Dt === 3 && (lt & 62914560) === lt && 300 > nl() - zn ? (ot & 2) === 0 && Ta(t, 0) : Qc |= e, ba === lt && (ba = 0)), Nl(t);
  }
  function Fr(t, l) {
    l === 0 && (l = Vf()), t = Re(t, l), t !== null && (Na(t, l), Nl(t));
  }
  function w0(t) {
    var l = t.memoizedState, e = 0;
    l !== null && (e = l.retryLane), Fr(t, e);
  }
  function $0(t, l) {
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
        throw Error(s(314));
    }
    a !== null && a.delete(l), Fr(t, e);
  }
  function W0(t, l) {
    return ni(t, l);
  }
  var xn = null, Aa = null, wc = !1, Un = !1, $c = !1, ge = 0;
  function Nl(t) {
    t !== Aa && t.next === null && (Aa === null ? xn = Aa = t : Aa = Aa.next = t), Un = !0, wc || (wc = !0, F0());
  }
  function yu(t, l) {
    if (!$c && Un) {
      $c = !0;
      do
        for (var e = !1, a = xn; a !== null; ) {
          if (t !== 0) {
            var u = a.pendingLanes;
            if (u === 0) var n = 0;
            else {
              var i = a.suspendedLanes, c = a.pingedLanes;
              n = (1 << 31 - cl(42 | t) + 1) - 1, n &= u & ~(i & ~c), n = n & 201326741 ? n & 201326741 | 1 : n ? n | 2 : 0;
            }
            n !== 0 && (e = !0, ld(a, n));
          } else
            n = lt, n = Nu(
              a,
              a === bt ? n : 0,
              a.cancelPendingCommit !== null || a.timeoutHandle !== -1
            ), (n & 3) === 0 || ja(a, n) || (e = !0, ld(a, n));
          a = a.next;
        }
      while (e);
      $c = !1;
    }
  }
  function k0() {
    Ir();
  }
  function Ir() {
    Un = wc = !1;
    var t = 0;
    ge !== 0 && cm() && (t = ge);
    for (var l = nl(), e = null, a = xn; a !== null; ) {
      var u = a.next, n = Pr(a, l);
      n === 0 ? (a.next = null, e === null ? xn = u : e.next = u, u === null && (Aa = e)) : (e = a, (t !== 0 || (n & 3) !== 0) && (Un = !0)), a = u;
    }
    Yt !== 0 && Yt !== 5 || yu(t), ge !== 0 && (ge = 0);
  }
  function Pr(t, l) {
    for (var e = t.suspendedLanes, a = t.pingedLanes, u = t.expirationTimes, n = t.pendingLanes & -62914561; 0 < n; ) {
      var i = 31 - cl(n), c = 1 << i, o = u[i];
      o === -1 ? ((c & e) === 0 || (c & a) !== 0) && (u[i] = Ay(c, l)) : o <= l && (t.expiredLanes |= c), n &= ~c;
    }
    if (l = bt, e = lt, e = Nu(
      t,
      t === l ? e : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), a = t.callbackNode, e === 0 || t === l && (yt === 2 || yt === 9) || t.cancelPendingCommit !== null)
      return a !== null && a !== null && ii(a), t.callbackNode = null, t.callbackPriority = 0;
    if ((e & 3) === 0 || ja(t, e)) {
      if (l = e & -e, l === t.callbackPriority) return l;
      switch (a !== null && ii(a), si(e)) {
        case 2:
        case 8:
          e = Zf;
          break;
        case 32:
          e = xu;
          break;
        case 268435456:
          e = Lf;
          break;
        default:
          e = xu;
      }
      return a = td.bind(null, t), e = ni(e, a), t.callbackPriority = l, t.callbackNode = e, l;
    }
    return a !== null && a !== null && ii(a), t.callbackPriority = 2, t.callbackNode = null, 2;
  }
  function td(t, l) {
    if (Yt !== 0 && Yt !== 5)
      return t.callbackNode = null, t.callbackPriority = 0, null;
    var e = t.callbackNode;
    if (Dn() && t.callbackNode !== e)
      return null;
    var a = lt;
    return a = Nu(
      t,
      t === bt ? a : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), a === 0 ? null : (Cr(t, a, l), Pr(t, nl()), t.callbackNode != null && t.callbackNode === e ? td.bind(null, t) : null);
  }
  function ld(t, l) {
    if (Dn()) return null;
    Cr(t, l, !0);
  }
  function F0() {
    sm(function() {
      (ot & 6) !== 0 ? ni(
        Gf,
        k0
      ) : Ir();
    });
  }
  function Wc() {
    if (ge === 0) {
      var t = fa;
      t === 0 && (t = Uu, Uu <<= 1, (Uu & 261888) === 0 && (Uu = 256)), ge = t;
    }
    return ge;
  }
  function ed(t) {
    return t == null || typeof t == "symbol" || typeof t == "boolean" ? null : typeof t == "function" ? t : qu("" + t);
  }
  function ad(t, l) {
    var e = l.ownerDocument.createElement("input");
    return e.name = l.name, e.value = l.value, t.id && e.setAttribute("form", t.id), l.parentNode.insertBefore(e, l), t = new FormData(t), e.parentNode.removeChild(e), t;
  }
  function I0(t, l, e, a, u) {
    if (l === "submit" && e && e.stateNode === u) {
      var n = ed(
        (u[It] || null).action
      ), i = a.submitter;
      i && (l = (l = i[It] || null) ? ed(l.formAction) : i.getAttribute("formAction"), l !== null && (n = l, i = null));
      var c = new Gu(
        "action",
        "action",
        null,
        a,
        u
      );
      t.push({
        event: c,
        listeners: [
          {
            instance: null,
            listener: function() {
              if (a.defaultPrevented) {
                if (ge !== 0) {
                  var o = i ? ad(u, i) : new FormData(u);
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
                typeof n == "function" && (c.preventDefault(), o = i ? ad(u, i) : new FormData(u), hc(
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
  for (var kc = 0; kc < ji.length; kc++) {
    var Fc = ji[kc], P0 = Fc.toLowerCase(), tm = Fc[0].toUpperCase() + Fc.slice(1);
    Ol(
      P0,
      "on" + tm
    );
  }
  Ol(Ns, "onAnimationEnd"), Ol(Hs, "onAnimationIteration"), Ol(Cs, "onAnimationStart"), Ol("dblclick", "onDoubleClick"), Ol("focusin", "onFocus"), Ol("focusout", "onBlur"), Ol(v0, "onTransitionRun"), Ol(g0, "onTransitionStart"), Ol(S0, "onTransitionCancel"), Ol(Bs, "onTransitionEnd"), $e("onMouseEnter", ["mouseout", "mouseover"]), $e("onMouseLeave", ["mouseout", "mouseover"]), $e("onPointerEnter", ["pointerout", "pointerover"]), $e("onPointerLeave", ["pointerout", "pointerover"]), Oe(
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
  ), lm = new Set(
    "beforetoggle cancel close invalid load scroll scrollend toggle".split(" ").concat(mu)
  );
  function ud(t, l) {
    l = (l & 4) !== 0;
    for (var e = 0; e < t.length; e++) {
      var a = t[e], u = a.event;
      a = a.listeners;
      t: {
        var n = void 0;
        if (l)
          for (var i = a.length - 1; 0 <= i; i--) {
            var c = a[i], o = c.instance, v = c.currentTarget;
            if (c = c.listener, o !== n && u.isPropagationStopped())
              break t;
            n = c, u.currentTarget = v;
            try {
              n(u);
            } catch (_) {
              Vu(_);
            }
            u.currentTarget = null, n = o;
          }
        else
          for (i = 0; i < a.length; i++) {
            if (c = a[i], o = c.instance, v = c.currentTarget, c = c.listener, o !== n && u.isPropagationStopped())
              break t;
            n = c, u.currentTarget = v;
            try {
              n(u);
            } catch (_) {
              Vu(_);
            }
            u.currentTarget = null, n = o;
          }
      }
    }
  }
  function tt(t, l) {
    var e = l[oi];
    e === void 0 && (e = l[oi] = /* @__PURE__ */ new Set());
    var a = t + "__bubble";
    e.has(a) || (nd(l, t, 2, !1), e.add(a));
  }
  function Ic(t, l, e) {
    var a = 0;
    l && (a |= 4), nd(
      e,
      t,
      a,
      l
    );
  }
  var Rn = "_reactListening" + Math.random().toString(36).slice(2);
  function Pc(t) {
    if (!t[Rn]) {
      t[Rn] = !0, Ff.forEach(function(e) {
        e !== "selectionchange" && (lm.has(e) || Ic(e, !1, t), Ic(e, !0, t));
      });
      var l = t.nodeType === 9 ? t : t.ownerDocument;
      l === null || l[Rn] || (l[Rn] = !0, Ic("selectionchange", !1, l));
    }
  }
  function nd(t, l, e, a) {
    switch (Hd(l)) {
      case 2:
        var u = xm;
        break;
      case 8:
        u = Um;
        break;
      default:
        u = hf;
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
  function tf(t, l, e, a, u) {
    var n = a;
    if ((l & 1) === 0 && (l & 2) === 0 && a !== null)
      t: for (; ; ) {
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
            if (i = Ke(c), i === null) return;
            if (o = i.tag, o === 5 || o === 6 || o === 26 || o === 27) {
              a = n = i;
              continue t;
            }
            c = c.parentNode;
          }
        }
        a = a.return;
      }
    ss(function() {
      var v = n, _ = gi(e), O = [];
      t: {
        var g = qs.get(t);
        if (g !== void 0) {
          var S = Gu, C = t;
          switch (t) {
            case "keypress":
              if (Qu(e) === 0) break t;
            case "keydown":
            case "keyup":
              S = $y;
              break;
            case "focusin":
              C = "focus", S = Ai;
              break;
            case "focusout":
              C = "blur", S = Ai;
              break;
            case "beforeblur":
            case "afterblur":
              S = Ai;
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
              S = ds;
              break;
            case "drag":
            case "dragend":
            case "dragenter":
            case "dragexit":
            case "dragleave":
            case "dragover":
            case "dragstart":
            case "drop":
              S = By;
              break;
            case "touchcancel":
            case "touchend":
            case "touchmove":
            case "touchstart":
              S = Fy;
              break;
            case Ns:
            case Hs:
            case Cs:
              S = Qy;
              break;
            case Bs:
              S = Py;
              break;
            case "scroll":
            case "scrollend":
              S = Hy;
              break;
            case "wheel":
              S = l0;
              break;
            case "copy":
            case "cut":
            case "paste":
              S = Gy;
              break;
            case "gotpointercapture":
            case "lostpointercapture":
            case "pointercancel":
            case "pointerdown":
            case "pointermove":
            case "pointerout":
            case "pointerover":
            case "pointerup":
              S = ms;
              break;
            case "toggle":
            case "beforetoggle":
              S = a0;
          }
          var K = (l & 4) !== 0, St = !K && (t === "scroll" || t === "scrollend"), m = K ? g !== null ? g + "Capture" : null : g;
          K = [];
          for (var d = v, h; d !== null; ) {
            var E = d;
            if (h = E.stateNode, E = E.tag, E !== 5 && E !== 26 && E !== 27 || h === null || m === null || (E = Ba(d, m), E != null && K.push(
              hu(d, E, h)
            )), St) break;
            d = d.return;
          }
          0 < K.length && (g = new S(
            g,
            C,
            null,
            e,
            _
          ), O.push({ event: g, listeners: K }));
        }
      }
      if ((l & 7) === 0) {
        t: {
          if (g = t === "mouseover" || t === "pointerover", S = t === "mouseout" || t === "pointerout", g && e !== vi && (C = e.relatedTarget || e.fromElement) && (Ke(C) || C[Ve]))
            break t;
          if ((S || g) && (g = _.window === _ ? _ : (g = _.ownerDocument) ? g.defaultView || g.parentWindow : window, S ? (C = e.relatedTarget || e.toElement, S = v, C = C ? Ke(C) : null, C !== null && (St = D(C), K = C.tag, C !== St || K !== 5 && K !== 27 && K !== 6) && (C = null)) : (S = null, C = v), S !== C)) {
            if (K = ds, E = "onMouseLeave", m = "onMouseEnter", d = "mouse", (t === "pointerout" || t === "pointerover") && (K = ms, E = "onPointerLeave", m = "onPointerEnter", d = "pointer"), St = S == null ? g : Ca(S), h = C == null ? g : Ca(C), g = new K(
              E,
              d + "leave",
              S,
              e,
              _
            ), g.target = St, g.relatedTarget = h, E = null, Ke(_) === v && (K = new K(
              m,
              d + "enter",
              C,
              e,
              _
            ), K.target = h, K.relatedTarget = St, E = K), St = E, S && C)
              l: {
                for (K = em, m = S, d = C, h = 0, E = m; E; E = K(E))
                  h++;
                E = 0;
                for (var L = d; L; L = K(L))
                  E++;
                for (; 0 < h - E; )
                  m = K(m), h--;
                for (; 0 < E - h; )
                  d = K(d), E--;
                for (; h--; ) {
                  if (m === d || d !== null && m === d.alternate) {
                    K = m;
                    break l;
                  }
                  m = K(m), d = K(d);
                }
                K = null;
              }
            else K = null;
            S !== null && id(
              O,
              g,
              S,
              K,
              !1
            ), C !== null && St !== null && id(
              O,
              St,
              C,
              K,
              !0
            );
          }
        }
        t: {
          if (g = v ? Ca(v) : window, S = g.nodeName && g.nodeName.toLowerCase(), S === "select" || S === "input" && g.type === "file")
            var nt = zs;
          else if (ps(g))
            if (As)
              nt = y0;
            else {
              nt = r0;
              var X = o0;
            }
          else
            S = g.nodeName, !S || S.toLowerCase() !== "input" || g.type !== "checkbox" && g.type !== "radio" ? v && hi(v.elementType) && (nt = zs) : nt = d0;
          if (nt && (nt = nt(t, v))) {
            Ts(
              O,
              nt,
              e,
              _
            );
            break t;
          }
          X && X(t, g, v), t === "focusout" && v && g.type === "number" && v.memoizedProps.value != null && mi(g, "number", g.value);
        }
        switch (X = v ? Ca(v) : window, t) {
          case "focusin":
            (ps(X) || X.contentEditable === "true") && (ta = X, xi = v, Va = null);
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
            Ui = !1, Rs(O, e, _);
            break;
          case "selectionchange":
            if (h0) break;
          case "keydown":
          case "keyup":
            Rs(O, e, _);
        }
        var k;
        if (Ei)
          t: {
            switch (t) {
              case "compositionstart":
                var et = "onCompositionStart";
                break t;
              case "compositionend":
                et = "onCompositionEnd";
                break t;
              case "compositionupdate":
                et = "onCompositionUpdate";
                break t;
            }
            et = void 0;
          }
        else
          Pe ? Ss(t, e) && (et = "onCompositionEnd") : t === "keydown" && e.keyCode === 229 && (et = "onCompositionStart");
        et && (hs && e.locale !== "ko" && (Pe || et !== "onCompositionStart" ? et === "onCompositionEnd" && Pe && (k = os()) : (le = _, pi = "value" in le ? le.value : le.textContent, Pe = !0)), X = jn(v, et), 0 < X.length && (et = new ys(
          et,
          t,
          null,
          e,
          _
        ), O.push({ event: et, listeners: X }), k ? et.data = k : (k = bs(e), k !== null && (et.data = k)))), (k = n0 ? i0(t, e) : c0(t, e)) && (et = jn(v, "onBeforeInput"), 0 < et.length && (X = new ys(
          "onBeforeInput",
          "beforeinput",
          null,
          e,
          _
        ), O.push({
          event: X,
          listeners: et
        }), X.data = k)), I0(
          O,
          t,
          v,
          e,
          _
        );
      }
      ud(O, l);
    });
  }
  function hu(t, l, e) {
    return {
      instance: t,
      listener: l,
      currentTarget: e
    };
  }
  function jn(t, l) {
    for (var e = l + "Capture", a = []; t !== null; ) {
      var u = t, n = u.stateNode;
      if (u = u.tag, u !== 5 && u !== 26 && u !== 27 || n === null || (u = Ba(t, e), u != null && a.unshift(
        hu(t, u, n)
      ), u = Ba(t, l), u != null && a.push(
        hu(t, u, n)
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
  function id(t, l, e, a, u) {
    for (var n = l._reactName, i = []; e !== null && e !== a; ) {
      var c = e, o = c.alternate, v = c.stateNode;
      if (c = c.tag, o !== null && o === a) break;
      c !== 5 && c !== 26 && c !== 27 || v === null || (o = v, u ? (v = Ba(e, n), v != null && i.unshift(
        hu(e, v, o)
      )) : u || (v = Ba(e, n), v != null && i.push(
        hu(e, v, o)
      ))), e = e.return;
    }
    i.length !== 0 && t.push({ event: l, listeners: i });
  }
  var am = /\r\n?/g, um = /\u0000|\uFFFD/g;
  function cd(t) {
    return (typeof t == "string" ? t : "" + t).replace(am, `
`).replace(um, "");
  }
  function fd(t, l) {
    return l = cd(l), cd(t) === l;
  }
  function gt(t, l, e, a, u, n) {
    switch (e) {
      case "children":
        typeof a == "string" ? l === "body" || l === "textarea" && a === "" || ke(t, a) : (typeof a == "number" || typeof a == "bigint") && l !== "body" && ke(t, "" + a);
        break;
      case "className":
        Cu(t, "class", a);
        break;
      case "tabIndex":
        Cu(t, "tabindex", a);
        break;
      case "dir":
      case "role":
      case "viewBox":
      case "width":
      case "height":
        Cu(t, e, a);
        break;
      case "style":
        cs(t, a, n);
        break;
      case "data":
        if (l !== "object") {
          Cu(t, "data", a);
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
          typeof n == "function" && (e === "formAction" ? (l !== "input" && gt(t, l, "name", u.name, u, null), gt(
            t,
            l,
            "formEncType",
            u.formEncType,
            u,
            null
          ), gt(
            t,
            l,
            "formMethod",
            u.formMethod,
            u,
            null
          ), gt(
            t,
            l,
            "formTarget",
            u.formTarget,
            u,
            null
          )) : (gt(t, l, "encType", u.encType, u, null), gt(t, l, "method", u.method, u, null), gt(t, l, "target", u.target, u, null)));
        if (a == null || typeof a == "symbol" || typeof a == "boolean") {
          t.removeAttribute(e);
          break;
        }
        a = qu("" + a), t.setAttribute(e, a);
        break;
      case "onClick":
        a != null && (t.onclick = Cl);
        break;
      case "onScroll":
        a != null && tt("scroll", t);
        break;
      case "onScrollEnd":
        a != null && tt("scrollend", t);
        break;
      case "dangerouslySetInnerHTML":
        if (a != null) {
          if (typeof a != "object" || !("__html" in a))
            throw Error(s(61));
          if (e = a.__html, e != null) {
            if (u.children != null) throw Error(s(60));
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
        tt("beforetoggle", t), tt("toggle", t), Hu(t, "popover", a);
        break;
      case "xlinkActuate":
        Hl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:actuate",
          a
        );
        break;
      case "xlinkArcrole":
        Hl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:arcrole",
          a
        );
        break;
      case "xlinkRole":
        Hl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:role",
          a
        );
        break;
      case "xlinkShow":
        Hl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:show",
          a
        );
        break;
      case "xlinkTitle":
        Hl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:title",
          a
        );
        break;
      case "xlinkType":
        Hl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:type",
          a
        );
        break;
      case "xmlBase":
        Hl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:base",
          a
        );
        break;
      case "xmlLang":
        Hl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:lang",
          a
        );
        break;
      case "xmlSpace":
        Hl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:space",
          a
        );
        break;
      case "is":
        Hu(t, "is", a);
        break;
      case "innerText":
      case "textContent":
        break;
      default:
        (!(2 < e.length) || e[0] !== "o" && e[0] !== "O" || e[1] !== "n" && e[1] !== "N") && (e = jy.get(e) || e, Hu(t, e, a));
    }
  }
  function lf(t, l, e, a, u, n) {
    switch (e) {
      case "style":
        cs(t, a, n);
        break;
      case "dangerouslySetInnerHTML":
        if (a != null) {
          if (typeof a != "object" || !("__html" in a))
            throw Error(s(61));
          if (e = a.__html, e != null) {
            if (u.children != null) throw Error(s(60));
            t.innerHTML = e;
          }
        }
        break;
      case "children":
        typeof a == "string" ? ke(t, a) : (typeof a == "number" || typeof a == "bigint") && ke(t, "" + a);
        break;
      case "onScroll":
        a != null && tt("scroll", t);
        break;
      case "onScrollEnd":
        a != null && tt("scrollend", t);
        break;
      case "onClick":
        a != null && (t.onclick = Cl);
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
        if (!If.hasOwnProperty(e))
          t: {
            if (e[0] === "o" && e[1] === "n" && (u = e.endsWith("Capture"), l = e.slice(2, u ? e.length - 7 : void 0), n = t[It] || null, n = n != null ? n[e] : null, typeof n == "function" && t.removeEventListener(l, n, u), typeof a == "function")) {
              typeof n != "function" && n !== null && (e in t ? t[e] = null : t.hasAttribute(e) && t.removeAttribute(e)), t.addEventListener(l, a, u);
              break t;
            }
            e in t ? t[e] = a : a === !0 ? t.setAttribute(e, "") : Hu(t, e, a);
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
        tt("error", t), tt("load", t);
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
                  throw Error(s(137, l));
                default:
                  gt(t, l, n, i, e, null);
              }
          }
        u && gt(t, l, "srcSet", e.srcSet, e, null), a && gt(t, l, "src", e.src, e, null);
        return;
      case "input":
        tt("invalid", t);
        var c = n = i = u = null, o = null, v = null;
        for (a in e)
          if (e.hasOwnProperty(a)) {
            var _ = e[a];
            if (_ != null)
              switch (a) {
                case "name":
                  u = _;
                  break;
                case "type":
                  i = _;
                  break;
                case "checked":
                  o = _;
                  break;
                case "defaultChecked":
                  v = _;
                  break;
                case "value":
                  n = _;
                  break;
                case "defaultValue":
                  c = _;
                  break;
                case "children":
                case "dangerouslySetInnerHTML":
                  if (_ != null)
                    throw Error(s(137, l));
                  break;
                default:
                  gt(t, l, a, _, e, null);
              }
          }
        as(
          t,
          n,
          c,
          o,
          v,
          i,
          u,
          !1
        );
        return;
      case "select":
        tt("invalid", t), a = i = n = null;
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
                gt(t, l, u, c, e, null);
            }
        l = n, e = i, t.multiple = !!a, l != null ? We(t, !!a, l, !1) : e != null && We(t, !!a, e, !0);
        return;
      case "textarea":
        tt("invalid", t), n = u = a = null;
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
                gt(t, l, i, c, e, null);
            }
        ns(t, a, u, n);
        return;
      case "option":
        for (o in e)
          e.hasOwnProperty(o) && (a = e[o], a != null) && (o === "selected" ? t.selected = a && typeof a != "function" && typeof a != "symbol" : gt(t, l, o, a, e, null));
        return;
      case "dialog":
        tt("beforetoggle", t), tt("toggle", t), tt("cancel", t), tt("close", t);
        break;
      case "iframe":
      case "object":
        tt("load", t);
        break;
      case "video":
      case "audio":
        for (a = 0; a < mu.length; a++)
          tt(mu[a], t);
        break;
      case "image":
        tt("error", t), tt("load", t);
        break;
      case "details":
        tt("toggle", t);
        break;
      case "embed":
      case "source":
      case "link":
        tt("error", t), tt("load", t);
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
        for (v in e)
          if (e.hasOwnProperty(v) && (a = e[v], a != null))
            switch (v) {
              case "children":
              case "dangerouslySetInnerHTML":
                throw Error(s(137, l));
              default:
                gt(t, l, v, a, e, null);
            }
        return;
      default:
        if (hi(l)) {
          for (_ in e)
            e.hasOwnProperty(_) && (a = e[_], a !== void 0 && lf(
              t,
              l,
              _,
              a,
              e,
              void 0
            ));
          return;
        }
    }
    for (c in e)
      e.hasOwnProperty(c) && (a = e[c], a != null && gt(t, l, c, a, e, null));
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
        var u = null, n = null, i = null, c = null, o = null, v = null, _ = null;
        for (S in e) {
          var O = e[S];
          if (e.hasOwnProperty(S) && O != null)
            switch (S) {
              case "checked":
                break;
              case "value":
                break;
              case "defaultValue":
                o = O;
              default:
                a.hasOwnProperty(S) || gt(t, l, S, null, a, O);
            }
        }
        for (var g in a) {
          var S = a[g];
          if (O = e[g], a.hasOwnProperty(g) && (S != null || O != null))
            switch (g) {
              case "type":
                n = S;
                break;
              case "name":
                u = S;
                break;
              case "checked":
                v = S;
                break;
              case "defaultChecked":
                _ = S;
                break;
              case "value":
                i = S;
                break;
              case "defaultValue":
                c = S;
                break;
              case "children":
              case "dangerouslySetInnerHTML":
                if (S != null)
                  throw Error(s(137, l));
                break;
              default:
                S !== O && gt(
                  t,
                  l,
                  g,
                  S,
                  a,
                  O
                );
            }
        }
        yi(
          t,
          i,
          c,
          o,
          v,
          _,
          n,
          u
        );
        return;
      case "select":
        S = i = c = g = null;
        for (n in e)
          if (o = e[n], e.hasOwnProperty(n) && o != null)
            switch (n) {
              case "value":
                break;
              case "multiple":
                S = o;
              default:
                a.hasOwnProperty(n) || gt(
                  t,
                  l,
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
                g = n;
                break;
              case "defaultValue":
                c = n;
                break;
              case "multiple":
                i = n;
              default:
                n !== o && gt(
                  t,
                  l,
                  u,
                  n,
                  a,
                  o
                );
            }
        l = c, e = i, a = S, g != null ? We(t, !!e, g, !1) : !!a != !!e && (l != null ? We(t, !!e, l, !0) : We(t, !!e, e ? [] : "", !1));
        return;
      case "textarea":
        S = g = null;
        for (c in e)
          if (u = e[c], e.hasOwnProperty(c) && u != null && !a.hasOwnProperty(c))
            switch (c) {
              case "value":
                break;
              case "children":
                break;
              default:
                gt(t, l, c, null, a, u);
            }
        for (i in a)
          if (u = a[i], n = e[i], a.hasOwnProperty(i) && (u != null || n != null))
            switch (i) {
              case "value":
                g = u;
                break;
              case "defaultValue":
                S = u;
                break;
              case "children":
                break;
              case "dangerouslySetInnerHTML":
                if (u != null) throw Error(s(91));
                break;
              default:
                u !== n && gt(t, l, i, u, a, n);
            }
        us(t, g, S);
        return;
      case "option":
        for (var C in e)
          g = e[C], e.hasOwnProperty(C) && g != null && !a.hasOwnProperty(C) && (C === "selected" ? t.selected = !1 : gt(
            t,
            l,
            C,
            null,
            a,
            g
          ));
        for (o in a)
          g = a[o], S = e[o], a.hasOwnProperty(o) && g !== S && (g != null || S != null) && (o === "selected" ? t.selected = g && typeof g != "function" && typeof g != "symbol" : gt(
            t,
            l,
            o,
            g,
            a,
            S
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
        for (var K in e)
          g = e[K], e.hasOwnProperty(K) && g != null && !a.hasOwnProperty(K) && gt(t, l, K, null, a, g);
        for (v in a)
          if (g = a[v], S = e[v], a.hasOwnProperty(v) && g !== S && (g != null || S != null))
            switch (v) {
              case "children":
              case "dangerouslySetInnerHTML":
                if (g != null)
                  throw Error(s(137, l));
                break;
              default:
                gt(
                  t,
                  l,
                  v,
                  g,
                  a,
                  S
                );
            }
        return;
      default:
        if (hi(l)) {
          for (var St in e)
            g = e[St], e.hasOwnProperty(St) && g !== void 0 && !a.hasOwnProperty(St) && lf(
              t,
              l,
              St,
              void 0,
              a,
              g
            );
          for (_ in a)
            g = a[_], S = e[_], !a.hasOwnProperty(_) || g === S || g === void 0 && S === void 0 || lf(
              t,
              l,
              _,
              g,
              a,
              S
            );
          return;
        }
    }
    for (var m in e)
      g = e[m], e.hasOwnProperty(m) && g != null && !a.hasOwnProperty(m) && gt(t, l, m, null, a, g);
    for (O in a)
      g = a[O], S = e[O], !a.hasOwnProperty(O) || g === S || g == null && S == null || gt(t, l, O, g, a, S);
  }
  function sd(t) {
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
        var u = e[a], n = u.transferSize, i = u.initiatorType, c = u.duration;
        if (n && c && sd(i)) {
          for (i = 0, c = u.responseEnd, a += 1; a < e.length; a++) {
            var o = e[a], v = o.startTime;
            if (v > c) break;
            var _ = o.transferSize, O = o.initiatorType;
            _ && sd(O) && (o = o.responseEnd, i += _ * (o < c ? 1 : (c - v) / (o - v)));
          }
          if (--a, l += 8 * (n + i) / (u.duration / 1e3), t++, 10 < t) break;
        }
      }
      if (0 < t) return l / t / 1e6;
    }
    return navigator.connection && (t = navigator.connection.downlink, typeof t == "number") ? t : 5;
  }
  var ef = null, af = null;
  function Nn(t) {
    return t.nodeType === 9 ? t : t.ownerDocument;
  }
  function od(t) {
    switch (t) {
      case "http://www.w3.org/2000/svg":
        return 1;
      case "http://www.w3.org/1998/Math/MathML":
        return 2;
      default:
        return 0;
    }
  }
  function rd(t, l) {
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
  function uf(t, l) {
    return t === "textarea" || t === "noscript" || typeof l.children == "string" || typeof l.children == "number" || typeof l.children == "bigint" || typeof l.dangerouslySetInnerHTML == "object" && l.dangerouslySetInnerHTML !== null && l.dangerouslySetInnerHTML.__html != null;
  }
  var nf = null;
  function cm() {
    var t = window.event;
    return t && t.type === "popstate" ? t === nf ? !1 : (nf = t, !0) : (nf = null, !1);
  }
  var dd = typeof setTimeout == "function" ? setTimeout : void 0, fm = typeof clearTimeout == "function" ? clearTimeout : void 0, yd = typeof Promise == "function" ? Promise : void 0, sm = typeof queueMicrotask == "function" ? queueMicrotask : typeof yd < "u" ? function(t) {
    return yd.resolve(null).then(t).catch(om);
  } : dd;
  function om(t) {
    setTimeout(function() {
      throw t;
    });
  }
  function Se(t) {
    return t === "head";
  }
  function md(t, l) {
    var e = l, a = 0;
    do {
      var u = e.nextSibling;
      if (t.removeChild(e), u && u.nodeType === 8)
        if (e = u.data, e === "/$" || e === "/&") {
          if (a === 0) {
            t.removeChild(u), Oa(l);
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
            var i = n.nextSibling, c = n.nodeName;
            n[Ha] || c === "SCRIPT" || c === "STYLE" || c === "LINK" && n.rel.toLowerCase() === "stylesheet" || e.removeChild(n), n = i;
          }
        } else
          e === "body" && vu(t.ownerDocument.body);
      e = u;
    } while (e);
    Oa(l);
  }
  function hd(t, l) {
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
  function cf(t) {
    var l = t.firstChild;
    for (l && l.nodeType === 10 && (l = l.nextSibling); l; ) {
      var e = l;
      switch (l = l.nextSibling, e.nodeName) {
        case "HTML":
        case "HEAD":
        case "BODY":
          cf(e), ri(e);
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
        if (!t[Ha])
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
      if (t = _l(t.nextSibling), t === null) break;
    }
    return null;
  }
  function dm(t, l, e) {
    if (l === "") return null;
    for (; t.nodeType !== 3; )
      if ((t.nodeType !== 1 || t.nodeName !== "INPUT" || t.type !== "hidden") && !e || (t = _l(t.nextSibling), t === null)) return null;
    return t;
  }
  function vd(t, l) {
    for (; t.nodeType !== 8; )
      if ((t.nodeType !== 1 || t.nodeName !== "INPUT" || t.type !== "hidden") && !l || (t = _l(t.nextSibling), t === null)) return null;
    return t;
  }
  function ff(t) {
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
  function _l(t) {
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
  function gd(t) {
    t = t.nextSibling;
    for (var l = 0; t; ) {
      if (t.nodeType === 8) {
        var e = t.data;
        if (e === "/$" || e === "/&") {
          if (l === 0)
            return _l(t.nextSibling);
          l--;
        } else
          e !== "$" && e !== "$!" && e !== "$?" && e !== "$~" && e !== "&" || l++;
      }
      t = t.nextSibling;
    }
    return null;
  }
  function Sd(t) {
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
  function bd(t, l, e) {
    switch (l = Nn(e), t) {
      case "html":
        if (t = l.documentElement, !t) throw Error(s(452));
        return t;
      case "head":
        if (t = l.head, !t) throw Error(s(453));
        return t;
      case "body":
        if (t = l.body, !t) throw Error(s(454));
        return t;
      default:
        throw Error(s(451));
    }
  }
  function vu(t) {
    for (var l = t.attributes; l.length; )
      t.removeAttributeNode(l[0]);
    ri(t);
  }
  var El = /* @__PURE__ */ new Map(), pd = /* @__PURE__ */ new Set();
  function Hn(t) {
    return typeof t.getRootNode == "function" ? t.getRootNode() : t.nodeType === 9 ? t : t.ownerDocument;
  }
  var Fl = R.d;
  R.d = {
    f: mm,
    r: hm,
    D: vm,
    C: gm,
    L: Sm,
    m: bm,
    X: Tm,
    S: pm,
    M: zm
  };
  function mm() {
    var t = Fl.f(), l = En();
    return t || l;
  }
  function hm(t) {
    var l = Je(t);
    l !== null && l.tag === 5 && l.type === "form" ? qo(l) : Fl.r(t);
  }
  var _a = typeof document > "u" ? null : document;
  function Td(t, l, e) {
    var a = _a;
    if (a && typeof l == "string" && l) {
      var u = gl(l);
      u = 'link[rel="' + t + '"][href="' + u + '"]', typeof e == "string" && (u += '[crossorigin="' + e + '"]'), pd.has(u) || (pd.add(u), t = { rel: t, crossOrigin: e, href: l }, a.querySelector(u) === null && (l = a.createElement("link"), Jt(l, "link", t), Xt(l), a.head.appendChild(l)));
    }
  }
  function vm(t) {
    Fl.D(t), Td("dns-prefetch", t, null);
  }
  function gm(t, l) {
    Fl.C(t, l), Td("preconnect", t, l);
  }
  function Sm(t, l, e) {
    Fl.L(t, l, e);
    var a = _a;
    if (a && t && l) {
      var u = 'link[rel="preload"][as="' + gl(l) + '"]';
      l === "image" && e && e.imageSrcSet ? (u += '[imagesrcset="' + gl(
        e.imageSrcSet
      ) + '"]', typeof e.imageSizes == "string" && (u += '[imagesizes="' + gl(
        e.imageSizes
      ) + '"]')) : u += '[href="' + gl(t) + '"]';
      var n = u;
      switch (l) {
        case "style":
          n = Ea(t);
          break;
        case "script":
          n = Ma(t);
      }
      El.has(n) || (t = j(
        {
          rel: "preload",
          href: l === "image" && e && e.imageSrcSet ? void 0 : t,
          as: l
        },
        e
      ), El.set(n, t), a.querySelector(u) !== null || l === "style" && a.querySelector(gu(n)) || l === "script" && a.querySelector(Su(n)) || (l = a.createElement("link"), Jt(l, "link", t), Xt(l), a.head.appendChild(l)));
    }
  }
  function bm(t, l) {
    Fl.m(t, l);
    var e = _a;
    if (e && t) {
      var a = l && typeof l.as == "string" ? l.as : "script", u = 'link[rel="modulepreload"][as="' + gl(a) + '"][href="' + gl(t) + '"]', n = u;
      switch (a) {
        case "audioworklet":
        case "paintworklet":
        case "serviceworker":
        case "sharedworker":
        case "worker":
        case "script":
          n = Ma(t);
      }
      if (!El.has(n) && (t = j({ rel: "modulepreload", href: t }, l), El.set(n, t), e.querySelector(u) === null)) {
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
    Fl.S(t, l, e);
    var a = _a;
    if (a && t) {
      var u = we(a).hoistableStyles, n = Ea(t);
      l = l || "default";
      var i = u.get(n);
      if (!i) {
        var c = { loading: 0, preload: null };
        if (i = a.querySelector(
          gu(n)
        ))
          c.loading = 5;
        else {
          t = j(
            { rel: "stylesheet", href: t, "data-precedence": l },
            e
          ), (e = El.get(n)) && rf(t, e);
          var o = i = a.createElement("link");
          Xt(o), Jt(o, "link", t), o._p = new Promise(function(v, _) {
            o.onload = v, o.onerror = _;
          }), o.addEventListener("load", function() {
            c.loading |= 1;
          }), o.addEventListener("error", function() {
            c.loading |= 2;
          }), c.loading |= 4, Cn(i, l, a);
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
  function Tm(t, l) {
    Fl.X(t, l);
    var e = _a;
    if (e && t) {
      var a = we(e).hoistableScripts, u = Ma(t), n = a.get(u);
      n || (n = e.querySelector(Su(u)), n || (t = j({ src: t, async: !0 }, l), (l = El.get(u)) && df(t, l), n = e.createElement("script"), Xt(n), Jt(n, "link", t), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function zm(t, l) {
    Fl.M(t, l);
    var e = _a;
    if (e && t) {
      var a = we(e).hoistableScripts, u = Ma(t), n = a.get(u);
      n || (n = e.querySelector(Su(u)), n || (t = j({ src: t, async: !0, type: "module" }, l), (l = El.get(u)) && df(t, l), n = e.createElement("script"), Xt(n), Jt(n, "link", t), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function zd(t, l, e, a) {
    var u = (u = I.current) ? Hn(u) : null;
    if (!u) throw Error(s(446));
    switch (t) {
      case "meta":
      case "title":
        return null;
      case "style":
        return typeof e.precedence == "string" && typeof e.href == "string" ? (l = Ea(e.href), e = we(
          u
        ).hoistableStyles, a = e.get(l), a || (a = {
          type: "style",
          instance: null,
          count: 0,
          state: null
        }, e.set(l, a)), a) : { type: "void", instance: null, count: 0, state: null };
      case "link":
        if (e.rel === "stylesheet" && typeof e.href == "string" && typeof e.precedence == "string") {
          t = Ea(e.href);
          var n = we(
            u
          ).hoistableStyles, i = n.get(t);
          if (i || (u = u.ownerDocument || u, i = {
            type: "stylesheet",
            instance: null,
            count: 0,
            state: { loading: 0, preload: null }
          }, n.set(t, i), (n = u.querySelector(
            gu(t)
          )) && !n._p && (i.instance = n, i.state.loading = 5), El.has(t) || (e = {
            rel: "preload",
            as: "style",
            href: e.href,
            crossOrigin: e.crossOrigin,
            integrity: e.integrity,
            media: e.media,
            hrefLang: e.hrefLang,
            referrerPolicy: e.referrerPolicy
          }, El.set(t, e), n || Am(
            u,
            t,
            e,
            i.state
          ))), l && a === null)
            throw Error(s(528, ""));
          return i;
        }
        if (l && a !== null)
          throw Error(s(529, ""));
        return null;
      case "script":
        return l = e.async, e = e.src, typeof e == "string" && l && typeof l != "function" && typeof l != "symbol" ? (l = Ma(e), e = we(
          u
        ).hoistableScripts, a = e.get(l), a || (a = {
          type: "script",
          instance: null,
          count: 0,
          state: null
        }, e.set(l, a)), a) : { type: "void", instance: null, count: 0, state: null };
      default:
        throw Error(s(444, t));
    }
  }
  function Ea(t) {
    return 'href="' + gl(t) + '"';
  }
  function gu(t) {
    return 'link[rel="stylesheet"][' + t + "]";
  }
  function Ad(t) {
    return j({}, t, {
      "data-precedence": t.precedence,
      precedence: null
    });
  }
  function Am(t, l, e, a) {
    t.querySelector('link[rel="preload"][as="style"][' + l + "]") ? a.loading = 1 : (l = t.createElement("link"), a.preload = l, l.addEventListener("load", function() {
      return a.loading |= 1;
    }), l.addEventListener("error", function() {
      return a.loading |= 2;
    }), Jt(l, "link", e), Xt(l), t.head.appendChild(l));
  }
  function Ma(t) {
    return '[src="' + gl(t) + '"]';
  }
  function Su(t) {
    return "script[async]" + t;
  }
  function _d(t, l, e) {
    if (l.count++, l.instance === null)
      switch (l.type) {
        case "style":
          var a = t.querySelector(
            'style[data-href~="' + gl(e.href) + '"]'
          );
          if (a)
            return l.instance = a, Xt(a), a;
          var u = j({}, e, {
            "data-href": e.href,
            "data-precedence": e.precedence,
            href: null,
            precedence: null
          });
          return a = (t.ownerDocument || t).createElement(
            "style"
          ), Xt(a), Jt(a, "style", u), Cn(a, e.precedence, t), l.instance = a;
        case "stylesheet":
          u = Ea(e.href);
          var n = t.querySelector(
            gu(u)
          );
          if (n)
            return l.state.loading |= 4, l.instance = n, Xt(n), n;
          a = Ad(e), (u = El.get(u)) && rf(a, u), n = (t.ownerDocument || t).createElement("link"), Xt(n);
          var i = n;
          return i._p = new Promise(function(c, o) {
            i.onload = c, i.onerror = o;
          }), Jt(n, "link", a), l.state.loading |= 4, Cn(n, e.precedence, t), l.instance = n;
        case "script":
          return n = Ma(e.src), (u = t.querySelector(
            Su(n)
          )) ? (l.instance = u, Xt(u), u) : (a = e, (u = El.get(n)) && (a = j({}, e), df(a, u)), t = t.ownerDocument || t, u = t.createElement("script"), Xt(u), Jt(u, "link", a), t.head.appendChild(u), l.instance = u);
        case "void":
          return null;
        default:
          throw Error(s(443, l.type));
      }
    else
      l.type === "stylesheet" && (l.state.loading & 4) === 0 && (a = l.instance, l.state.loading |= 4, Cn(a, e.precedence, t));
    return l.instance;
  }
  function Cn(t, l, e) {
    for (var a = e.querySelectorAll(
      'link[rel="stylesheet"][data-precedence],style[data-precedence]'
    ), u = a.length ? a[a.length - 1] : null, n = u, i = 0; i < a.length; i++) {
      var c = a[i];
      if (c.dataset.precedence === l) n = c;
      else if (n !== u) break;
    }
    n ? n.parentNode.insertBefore(t, n.nextSibling) : (l = e.nodeType === 9 ? e.head : e, l.insertBefore(t, l.firstChild));
  }
  function rf(t, l) {
    t.crossOrigin == null && (t.crossOrigin = l.crossOrigin), t.referrerPolicy == null && (t.referrerPolicy = l.referrerPolicy), t.title == null && (t.title = l.title);
  }
  function df(t, l) {
    t.crossOrigin == null && (t.crossOrigin = l.crossOrigin), t.referrerPolicy == null && (t.referrerPolicy = l.referrerPolicy), t.integrity == null && (t.integrity = l.integrity);
  }
  var Bn = null;
  function Ed(t, l, e) {
    if (Bn === null) {
      var a = /* @__PURE__ */ new Map(), u = Bn = /* @__PURE__ */ new Map();
      u.set(e, a);
    } else
      u = Bn, a = u.get(e), a || (a = /* @__PURE__ */ new Map(), u.set(e, a));
    if (a.has(t)) return a;
    for (a.set(t, null), e = e.getElementsByTagName(t), u = 0; u < e.length; u++) {
      var n = e[u];
      if (!(n[Ha] || n[Zt] || t === "link" && n.getAttribute("rel") === "stylesheet") && n.namespaceURI !== "http://www.w3.org/2000/svg") {
        var i = n.getAttribute(l) || "";
        i = t + i;
        var c = a.get(i);
        c ? c.push(n) : a.set(i, [n]);
      }
    }
    return a;
  }
  function Md(t, l, e) {
    t = t.ownerDocument || t, t.head.insertBefore(
      e,
      l === "title" ? t.querySelector("head > title") : null
    );
  }
  function _m(t, l, e) {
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
  function Od(t) {
    return !(t.type === "stylesheet" && (t.state.loading & 3) === 0);
  }
  function Em(t, l, e, a) {
    if (e.type === "stylesheet" && (typeof a.media != "string" || matchMedia(a.media).matches !== !1) && (e.state.loading & 4) === 0) {
      if (e.instance === null) {
        var u = Ea(a.href), n = l.querySelector(
          gu(u)
        );
        if (n) {
          l = n._p, l !== null && typeof l == "object" && typeof l.then == "function" && (t.count++, t = qn.bind(t), l.then(t, t)), e.state.loading |= 4, e.instance = n, Xt(n);
          return;
        }
        n = l.ownerDocument || l, a = Ad(a), (u = El.get(u)) && rf(a, u), n = n.createElement("link"), Xt(n);
        var i = n;
        i._p = new Promise(function(c, o) {
          i.onload = c, i.onerror = o;
        }), Jt(n, "link", a), e.instance = n;
      }
      t.stylesheets === null && (t.stylesheets = /* @__PURE__ */ new Map()), t.stylesheets.set(e, l), (l = e.state.preload) && (e.state.loading & 3) === 0 && (t.count++, e = qn.bind(t), l.addEventListener("load", e), l.addEventListener("error", e));
    }
  }
  var yf = 0;
  function Mm(t, l) {
    return t.stylesheets && t.count === 0 && Qn(t, t.stylesheets), 0 < t.count || 0 < t.imgCount ? function(e) {
      var a = setTimeout(function() {
        if (t.stylesheets && Qn(t, t.stylesheets), t.unsuspend) {
          var n = t.unsuspend;
          t.unsuspend = null, n();
        }
      }, 6e4 + l);
      0 < t.imgBytes && yf === 0 && (yf = 62500 * im());
      var u = setTimeout(
        function() {
          if (t.waitingForImages = !1, t.count === 0 && (t.stylesheets && Qn(t, t.stylesheets), t.unsuspend)) {
            var n = t.unsuspend;
            t.unsuspend = null, n();
          }
        },
        (t.imgBytes > yf ? 50 : 800) + l
      );
      return t.unsuspend = e, function() {
        t.unsuspend = null, clearTimeout(a), clearTimeout(u);
      };
    } : null;
  }
  function qn() {
    if (this.count--, this.count === 0 && (this.imgCount === 0 || !this.waitingForImages)) {
      if (this.stylesheets) Qn(this, this.stylesheets);
      else if (this.unsuspend) {
        var t = this.unsuspend;
        this.unsuspend = null, t();
      }
    }
  }
  var Yn = null;
  function Qn(t, l) {
    t.stylesheets = null, t.unsuspend !== null && (t.count++, Yn = /* @__PURE__ */ new Map(), l.forEach(Om, t), Yn = null, qn.call(t));
  }
  function Om(t, l) {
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
  var bu = {
    $$typeof: ut,
    Provider: null,
    Consumer: null,
    _currentValue: V,
    _currentValue2: V,
    _threadCount: 0
  };
  function Dm(t, l, e, a, u, n, i, c, o) {
    this.tag = 1, this.containerInfo = t, this.pingCache = this.current = this.pendingChildren = null, this.timeoutHandle = -1, this.callbackNode = this.next = this.pendingContext = this.context = this.cancelPendingCommit = null, this.callbackPriority = 0, this.expirationTimes = ci(-1), this.entangledLanes = this.shellSuspendCounter = this.errorRecoveryDisabledLanes = this.expiredLanes = this.warmLanes = this.pingedLanes = this.suspendedLanes = this.pendingLanes = 0, this.entanglements = ci(0), this.hiddenUpdates = ci(null), this.identifierPrefix = a, this.onUncaughtError = u, this.onCaughtError = n, this.onRecoverableError = i, this.pooledCache = null, this.pooledCacheLanes = 0, this.formState = o, this.incompleteTransitions = /* @__PURE__ */ new Map();
  }
  function Dd(t, l, e, a, u, n, i, c, o, v, _, O) {
    return t = new Dm(
      t,
      l,
      e,
      i,
      o,
      v,
      _,
      O,
      c
    ), l = 1, n === !0 && (l |= 24), n = sl(3, null, null, l), t.current = n, n.stateNode = t, l = Ki(), l.refCount++, t.pooledCache = l, l.refCount++, n.memoizedState = {
      element: a,
      isDehydrated: e,
      cache: l
    }, Wi(n), t;
  }
  function xd(t) {
    return t ? (t = aa, t) : aa;
  }
  function Ud(t, l, e, a, u, n) {
    u = xd(u), a.context === null ? a.context = u : a.pendingContext = u, a = ce(l), a.payload = { element: e }, n = n === void 0 ? null : n, n !== null && (a.callback = n), e = fe(t, a, l), e !== null && (ul(e, t, l), Fa(e, t, l));
  }
  function Rd(t, l) {
    if (t = t.memoizedState, t !== null && t.dehydrated !== null) {
      var e = t.retryLane;
      t.retryLane = e !== 0 && e < l ? e : l;
    }
  }
  function mf(t, l) {
    Rd(t, l), (t = t.alternate) && Rd(t, l);
  }
  function jd(t) {
    if (t.tag === 13 || t.tag === 31) {
      var l = Re(t, 67108864);
      l !== null && ul(l, t, 67108864), mf(t, 67108864);
    }
  }
  function Nd(t) {
    if (t.tag === 13 || t.tag === 31) {
      var l = ml();
      l = fi(l);
      var e = Re(t, l);
      e !== null && ul(e, t, l), mf(t, l);
    }
  }
  var Xn = !0;
  function xm(t, l, e, a) {
    var u = p.T;
    p.T = null;
    var n = R.p;
    try {
      R.p = 2, hf(t, l, e, a);
    } finally {
      R.p = n, p.T = u;
    }
  }
  function Um(t, l, e, a) {
    var u = p.T;
    p.T = null;
    var n = R.p;
    try {
      R.p = 8, hf(t, l, e, a);
    } finally {
      R.p = n, p.T = u;
    }
  }
  function hf(t, l, e, a) {
    if (Xn) {
      var u = vf(a);
      if (u === null)
        tf(
          t,
          l,
          a,
          Gn,
          e
        ), Cd(t, a);
      else if (jm(
        u,
        t,
        l,
        e,
        a
      ))
        a.stopPropagation();
      else if (Cd(t, a), l & 4 && -1 < Rm.indexOf(t)) {
        for (; u !== null; ) {
          var n = Je(u);
          if (n !== null)
            switch (n.tag) {
              case 3:
                if (n = n.stateNode, n.current.memoizedState.isDehydrated) {
                  var i = Me(n.pendingLanes);
                  if (i !== 0) {
                    var c = n;
                    for (c.pendingLanes |= 2, c.entangledLanes |= 2; i; ) {
                      var o = 1 << 31 - cl(i);
                      c.entanglements[1] |= o, i &= ~o;
                    }
                    Nl(n), (ot & 6) === 0 && (An = nl() + 500, yu(0));
                  }
                }
                break;
              case 31:
              case 13:
                c = Re(n, 2), c !== null && ul(c, n, 2), En(), mf(n, 2);
            }
          if (n = vf(a), n === null && tf(
            t,
            l,
            a,
            Gn,
            e
          ), n === u) break;
          u = n;
        }
        u !== null && a.stopPropagation();
      } else
        tf(
          t,
          l,
          a,
          null,
          e
        );
    }
  }
  function vf(t) {
    return t = gi(t), gf(t);
  }
  var Gn = null;
  function gf(t) {
    if (Gn = null, t = Ke(t), t !== null) {
      var l = D(t);
      if (l === null) t = null;
      else {
        var e = l.tag;
        if (e === 13) {
          if (t = G(l), t !== null) return t;
          t = null;
        } else if (e === 31) {
          if (t = Y(l), t !== null) return t;
          t = null;
        } else if (e === 3) {
          if (l.stateNode.current.memoizedState.isDehydrated)
            return l.tag === 3 ? l.stateNode.containerInfo : null;
          t = null;
        } else l !== t && (t = null);
      }
    }
    return Gn = t, null;
  }
  function Hd(t) {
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
          case Gf:
            return 2;
          case Zf:
            return 8;
          case xu:
          case gy:
            return 32;
          case Lf:
            return 268435456;
          default:
            return 32;
        }
      default:
        return 32;
    }
  }
  var Sf = !1, be = null, pe = null, Te = null, pu = /* @__PURE__ */ new Map(), Tu = /* @__PURE__ */ new Map(), ze = [], Rm = "mousedown mouseup touchcancel touchend touchstart auxclick dblclick pointercancel pointerdown pointerup dragend dragstart drop compositionend compositionstart keydown keypress keyup input textInput copy cut paste click change contextmenu reset".split(
    " "
  );
  function Cd(t, l) {
    switch (t) {
      case "focusin":
      case "focusout":
        be = null;
        break;
      case "dragenter":
      case "dragleave":
        pe = null;
        break;
      case "mouseover":
      case "mouseout":
        Te = null;
        break;
      case "pointerover":
      case "pointerout":
        pu.delete(l.pointerId);
        break;
      case "gotpointercapture":
      case "lostpointercapture":
        Tu.delete(l.pointerId);
    }
  }
  function zu(t, l, e, a, u, n) {
    return t === null || t.nativeEvent !== n ? (t = {
      blockedOn: l,
      domEventName: e,
      eventSystemFlags: a,
      nativeEvent: n,
      targetContainers: [u]
    }, l !== null && (l = Je(l), l !== null && jd(l)), t) : (t.eventSystemFlags |= a, l = t.targetContainers, u !== null && l.indexOf(u) === -1 && l.push(u), t);
  }
  function jm(t, l, e, a, u) {
    switch (l) {
      case "focusin":
        return be = zu(
          be,
          t,
          l,
          e,
          a,
          u
        ), !0;
      case "dragenter":
        return pe = zu(
          pe,
          t,
          l,
          e,
          a,
          u
        ), !0;
      case "mouseover":
        return Te = zu(
          Te,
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
        return n = u.pointerId, Tu.set(
          n,
          zu(
            Tu.get(n) || null,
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
  function Bd(t) {
    var l = Ke(t.target);
    if (l !== null) {
      var e = D(l);
      if (e !== null) {
        if (l = e.tag, l === 13) {
          if (l = G(e), l !== null) {
            t.blockedOn = l, Wf(t.priority, function() {
              Nd(e);
            });
            return;
          }
        } else if (l === 31) {
          if (l = Y(e), l !== null) {
            t.blockedOn = l, Wf(t.priority, function() {
              Nd(e);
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
  function Zn(t) {
    if (t.blockedOn !== null) return !1;
    for (var l = t.targetContainers; 0 < l.length; ) {
      var e = vf(t.nativeEvent);
      if (e === null) {
        e = t.nativeEvent;
        var a = new e.constructor(
          e.type,
          e
        );
        vi = a, e.target.dispatchEvent(a), vi = null;
      } else
        return l = Je(e), l !== null && jd(l), t.blockedOn = e, !1;
      l.shift();
    }
    return !0;
  }
  function qd(t, l, e) {
    Zn(t) && e.delete(l);
  }
  function Nm() {
    Sf = !1, be !== null && Zn(be) && (be = null), pe !== null && Zn(pe) && (pe = null), Te !== null && Zn(Te) && (Te = null), pu.forEach(qd), Tu.forEach(qd);
  }
  function Ln(t, l) {
    t.blockedOn === l && (t.blockedOn = null, Sf || (Sf = !0, f.unstable_scheduleCallback(
      f.unstable_NormalPriority,
      Nm
    )));
  }
  var Vn = null;
  function Yd(t) {
    Vn !== t && (Vn = t, f.unstable_scheduleCallback(
      f.unstable_NormalPriority,
      function() {
        Vn === t && (Vn = null);
        for (var l = 0; l < t.length; l += 3) {
          var e = t[l], a = t[l + 1], u = t[l + 2];
          if (typeof a != "function") {
            if (gf(a || e) === null)
              continue;
            break;
          }
          var n = Je(e);
          n !== null && (t.splice(l, 3), l -= 3, hc(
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
  function Oa(t) {
    function l(o) {
      return Ln(o, t);
    }
    be !== null && Ln(be, t), pe !== null && Ln(pe, t), Te !== null && Ln(Te, t), pu.forEach(l), Tu.forEach(l);
    for (var e = 0; e < ze.length; e++) {
      var a = ze[e];
      a.blockedOn === t && (a.blockedOn = null);
    }
    for (; 0 < ze.length && (e = ze[0], e.blockedOn === null); )
      Bd(e), e.blockedOn === null && ze.shift();
    if (e = (t.ownerDocument || t).$$reactFormReplay, e != null)
      for (a = 0; a < e.length; a += 3) {
        var u = e[a], n = e[a + 1], i = u[It] || null;
        if (typeof n == "function")
          i || Yd(e);
        else if (i) {
          var c = null;
          if (n && n.hasAttribute("formAction")) {
            if (u = n, i = n[It] || null)
              c = i.formAction;
            else if (gf(u) !== null) continue;
          } else c = i.action;
          typeof c == "function" ? e[a + 1] = c : (e.splice(a, 3), a -= 3), Yd(e);
        }
      }
  }
  function Qd() {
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
    if (l === null) throw Error(s(409));
    var e = l.current, a = ml();
    Ud(e, a, t, l, null, null);
  }, Kn.prototype.unmount = bf.prototype.unmount = function() {
    var t = this._internalRoot;
    if (t !== null) {
      this._internalRoot = null;
      var l = t.containerInfo;
      Ud(t.current, 2, null, t, null, null), En(), l[Ve] = null;
    }
  };
  function Kn(t) {
    this._internalRoot = t;
  }
  Kn.prototype.unstable_scheduleHydration = function(t) {
    if (t) {
      var l = $f();
      t = { blockedOn: null, target: t, priority: l };
      for (var e = 0; e < ze.length && l !== 0 && l < ze[e].priority; e++) ;
      ze.splice(e, 0, t), e === 0 && Bd(t);
    }
  };
  var Xd = r.version;
  if (Xd !== "19.2.9")
    throw Error(
      s(
        527,
        Xd,
        "19.2.9"
      )
    );
  R.findDOMNode = function(t) {
    var l = t._reactInternals;
    if (l === void 0)
      throw typeof t.render == "function" ? Error(s(188)) : (t = Object.keys(t).join(","), Error(s(268, t)));
    return t = b(l), t = t !== null ? B(t) : null, t = t === null ? null : t.stateNode, t;
  };
  var Hm = {
    bundleType: 0,
    version: "19.2.9",
    rendererPackageName: "react-dom",
    currentDispatcherRef: p,
    reconcilerVersion: "19.2.9"
  };
  if (typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ < "u") {
    var Jn = __REACT_DEVTOOLS_GLOBAL_HOOK__;
    if (!Jn.isDisabled && Jn.supportsFiber)
      try {
        Ra = Jn.inject(
          Hm
        ), il = Jn;
      } catch {
      }
  }
  return _u.createRoot = function(t, l) {
    if (!A(t)) throw Error(s(299));
    var e = !1, a = "", u = wo, n = $o, i = Wo;
    return l != null && (l.unstable_strictMode === !0 && (e = !0), l.identifierPrefix !== void 0 && (a = l.identifierPrefix), l.onUncaughtError !== void 0 && (u = l.onUncaughtError), l.onCaughtError !== void 0 && (n = l.onCaughtError), l.onRecoverableError !== void 0 && (i = l.onRecoverableError)), l = Dd(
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
      Qd
    ), t[Ve] = l.current, Pc(t), new bf(l);
  }, _u.hydrateRoot = function(t, l, e) {
    if (!A(t)) throw Error(s(299));
    var a = !1, u = "", n = wo, i = $o, c = Wo, o = null;
    return e != null && (e.unstable_strictMode === !0 && (a = !0), e.identifierPrefix !== void 0 && (u = e.identifierPrefix), e.onUncaughtError !== void 0 && (n = e.onUncaughtError), e.onCaughtError !== void 0 && (i = e.onCaughtError), e.onRecoverableError !== void 0 && (c = e.onRecoverableError), e.formState !== void 0 && (o = e.formState)), l = Dd(
      t,
      1,
      !0,
      l,
      e ?? null,
      a,
      u,
      o,
      n,
      i,
      c,
      Qd
    ), l.context = xd(null), e = l.current, a = ml(), a = fi(a), u = ce(a), u.callback = null, fe(e, u, a), e = a, l.current.lanes = e, Na(l, e), Nl(l), t[Ve] = l.current, Pc(t), new Kn(l);
  }, _u.version = "19.2.9", _u;
}
var kd;
function Km() {
  if (kd) return zf.exports;
  kd = 1;
  function f() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(f);
      } catch (r) {
        console.error(r);
      }
  }
  return f(), zf.exports = Vm(), zf.exports;
}
var Jm = Km();
function Bf(f) {
  return String(f ?? "").trim().replace(/\s+/g, "\\ ");
}
function cy(f) {
  return `(${Array.from(f || []).map(Bf).filter(Boolean).join(",")})`;
}
function wm(f = {}) {
  const T = [`in:${String(f.entity || "devices").trim() || "devices"}`], s = String(f.search || "").trim(), A = String(f.searchField || "").trim();
  s && A && T.push(`${A}:%${Bf(s)}%`), Fd(T, f.include, ""), Fd(T, f.exclude, "!");
  for (const G of Array.from(f.where || [])) {
    const Y = String(G || "").trim();
    Y && T.push(Y);
  }
  const D = Number(f.limit);
  return Number.isInteger(D) && D > 0 && T.push(`limit:${D}`), T.join(" ");
}
function $m(f) {
  const r = f?.srql || {}, T = typeof r.query == "function" ? r.query.bind(r) : () => "", s = typeof r.update == "function" ? r.update.bind(r) : null, A = typeof f?.setSrqlQuery == "function" ? f.setSrqlQuery.bind(f) : null, D = (z, b = {}) => {
    s && s(z, b), A && r.update !== f?.setSrqlQuery && A(z, b);
  }, G = typeof r.page == "function" ? r.page.bind(r) : null;
  return {
    query: T,
    update: D,
    updateQuery: D,
    setQuery: D,
    page: (z, b) => {
      const B = String(z || "").trim(), j = String(b || "").trim();
      if (!B || !j)
        throw new Error("dashboard frame page requires frame id and cursor");
      G && G(B, j);
    },
    escapeValue: Bf,
    list: cy,
    build: wm
  };
}
function Fd(f, r, T) {
  const s = Object.keys(r || {}).filter((A) => String(A || "").trim()).sort();
  for (const A of s) {
    const D = Array.from(r[A] || []).filter(Boolean);
    D.length > 0 && f.push(`${T}${String(A).trim()}:${cy(D)}`);
  }
}
function Mf(f) {
  return Array.isArray(f?.results) ? f.results : Array.isArray(f?.rows) ? f.rows : [];
}
function Wm(f) {
  if (!f) return "";
  const r = [
    String(f.id ?? ""),
    String(f.encoding ?? ""),
    String(f.row_count ?? f.rowCount ?? ""),
    String(f.refreshed_at ?? f.refreshedAt ?? ""),
    String(f.generated_at ?? f.generatedAt ?? ""),
    String(f.status ?? ""),
    String(f.query ?? "")
  ], T = f.payload;
  return T != null ? typeof T == "string" ? r.push(`s:${T.length}`) : typeof T.byteLength == "number" && r.push(`b:${T.byteLength}`) : typeof f.payload_base64 == "string" && r.push(`p64:${f.payload_base64.length}`), r.join("|");
}
function In(f) {
  return String(f?.encoding || "") === "arrow_ipc";
}
function km(f) {
  if (!f) return new Uint8Array();
  const r = f.payload;
  return r instanceof Uint8Array ? r : r instanceof ArrayBuffer ? new Uint8Array(r) : ArrayBuffer.isView(r) ? new Uint8Array(r.buffer, r.byteOffset, r.byteLength) : typeof r == "string" && f.payload_encoding === "base64" ? Id(r) : typeof f.payload_base64 == "string" ? Id(f.payload_base64) : new Uint8Array();
}
function Id(f) {
  const r = String(f || "");
  if (typeof atob == "function") {
    const T = atob(r), s = new Uint8Array(T.length);
    for (let A = 0; A < T.length; A += 1)
      s[A] = T.charCodeAt(A);
    return s;
  }
  if (typeof Buffer < "u")
    return new Uint8Array(Buffer.from(r, "base64"));
  throw new Error("base64 decoding is unavailable in this runtime");
}
let Of = null;
async function Fm() {
  return Of || (Of = Pm()), Of;
}
async function Im(f) {
  if (!In(f))
    throw new Error(`dashboard frame ${f?.id || "unknown"} is ${f?.encoding || "unencoded"}, not arrow_ipc`);
  const r = km(f);
  return !r || r.byteLength === 0 ? { table: null, rows: [] } : (await Fm())(r, f);
}
async function Pm() {
  const f = "apache-arrow";
  let r;
  try {
    r = await th(f);
  } catch (T) {
    const s = new Error(
      "ServiceRadar dashboard SDK could not load apache-arrow. Install apache-arrow as a dependency of your dashboard package, or call setArrowDecoder() to provide a custom decoder."
    );
    throw s.cause = T, s;
  }
  return (T) => {
    const s = r.tableFromIPC(T);
    return { table: s, rows: lh(s) };
  };
}
const th = (f) => import(
  /* @vite-ignore */
  /* webpackIgnore: true */
  f
);
function lh(f) {
  if (!f || typeof f.numRows != "number") return [];
  const r = f.numRows, T = new Array(r), A = (f.schema?.fields || []).map((D) => D?.name).filter(Boolean);
  for (let D = 0; D < r; D += 1) {
    const G = f.get ? f.get(D) : null;
    if (!G) {
      T[D] = {};
      continue;
    }
    if (typeof G.toJSON == "function") {
      T[D] = G.toJSON();
      continue;
    }
    const Y = {};
    for (const z of A) Y[z] = G[z];
    T[D] = Y;
  }
  return T;
}
const fy = qt.createContext(null);
function eh({ host: f, api: r, lifecycle: T, children: s }) {
  const A = qt.useMemo(() => ({ host: f, api: r, lifecycle: T }), [f, r, T]);
  return Rf.createElement(fy.Provider, { value: A }, s);
}
function ah() {
  const { api: f } = Pn(), r = qt.useRef({ frames: [], digests: [] }), T = qt.useCallback((D) => {
    const G = Array.isArray(D) ? D : [], Y = G.map(Wm), z = r.current;
    if (z.frames.length === G.length) {
      let B = !0;
      for (let j = 0; j < G.length; j += 1)
        if (z.digests[j] !== Y[j]) {
          B = !1;
          break;
        }
      if (B) return z.frames;
    }
    const b = G.map((B, j) => {
      const q = z.digests.indexOf(Y[j]);
      return q >= 0 ? z.frames[q] : B;
    });
    return r.current = { frames: b, digests: Y }, b;
  }, []), [s, A] = qt.useState(() => T(Df(f)));
  return qt.useEffect(() => (A(T(Df(f))), f?.onFrameUpdate?.(({ frames: D }) => {
    const G = Array.isArray(D) ? D : Df(f), Y = T(G);
    A((z) => z === Y ? z : Y);
  })), [f, T]), s;
}
function wn(f) {
  const r = ah(), T = String(f);
  return qt.useMemo(() => r.find((s) => String(s?.id) === T), [r, T]);
}
function $n(f, r) {
  return fh(f, r);
}
function uh() {
  const { api: f } = Pn(), [r, T] = qt.useState(() => xf(f));
  return qt.useEffect(() => (T(xf(f)), f?.onThemeChange?.((s) => T(s || xf(f)))), [f]), r;
}
function nh() {
  const { api: f } = Pn();
  return qt.useMemo(() => $m(f), [f]);
}
function ih() {
  const { host: f } = Pn();
  return f?.settings || f?.instance?.settings || {};
}
function ch(f, r = {}) {
  return async function(s, A, D) {
    const G = Jm.createRoot(s);
    let Y = null, z = !1, b;
    const B = new Promise((q) => {
      b = q;
    }), j = {
      ready(q) {
        if (z) {
          q && q !== Y && Pd(q);
          return;
        }
        z = !0, Y = q || null, b();
      }
    };
    return G.render(
      Rf.createElement(
        eh,
        { host: A, api: D, lifecycle: j },
        Rf.createElement(f, { host: A, api: D })
      )
    ), r.waitForReady && await B, {
      destroy() {
        Pd(Y), Y = null, G.unmount();
      }
    };
  };
}
function Pn() {
  const f = qt.useContext(fy);
  if (!f) throw new Error("ServiceRadar dashboard hooks must be used inside DashboardProvider");
  return f;
}
function Df(f) {
  return Array.isArray(f?.frames?.()) ? [...f.frames()] : [];
}
function xf(f) {
  return f?.theme?.() || (f?.isDarkMode?.() ? "dark" : "light");
}
function Pd(f) {
  f && (typeof f == "function" ? f() : typeof f.destroy == "function" && f.destroy());
}
const ty = /* @__PURE__ */ new WeakMap(), Wn = /* @__PURE__ */ new WeakMap(), sy = Object.freeze([]);
function fh(f, r) {
  const T = r?.decode || "auto", s = r?.shape || null, A = Array.isArray(r?.fallback) ? r.fallback : sy, D = qt.useMemo(() => f ? T === "arrow" ? Wn.get(f) || A : T === "json" || !In(f) ? Eu(f, Mf(f), s) : Wn.get(f) || A : A, [f, T, s, A]), [G, Y] = qt.useState(D);
  return qt.useEffect(() => {
    if (!f) {
      Y(A);
      return;
    }
    if (T === "json" || T === "auto" && !In(f)) {
      Y(Eu(f, Mf(f), s));
      return;
    }
    if (!In(f)) {
      Y(Eu(f, Mf(f), s));
      return;
    }
    const z = Wn.get(f);
    if (Array.isArray(z)) {
      Y(Eu(f, z, s));
      return;
    }
    let b = !1;
    return Im(f).then(({ rows: B }) => {
      b || (Wn.set(f, B), Y(Eu(f, B, s)));
    }).catch(() => {
      b || Y(A);
    }), () => {
      b = !0;
    };
  }, [f, T, s, A]), G;
}
function Eu(f, r, T) {
  const s = Array.isArray(r) ? r : sy;
  if (!T) return s;
  let A = ty.get(f);
  A || (A = /* @__PURE__ */ new Map(), ty.set(f, A));
  const D = A.get(T);
  if (D) return D;
  const G = s.map((Y) => sh(Y, T));
  return A.set(T, G), G;
}
function sh(f, r) {
  if (!f || typeof f != "object") return {};
  const T = {};
  for (const s of Object.keys(r)) {
    const A = r[s];
    typeof A == "function" ? T[s] = A(f) : typeof A == "string" ? T[s] = f[A] : T[s] = f[s];
  }
  return T;
}
const qf = Object.freeze(["sip_wss", "sip_tcp", "ari", "prometheus"]), oh = Object.freeze([
  { id: "last_15m", label: "15m" },
  { id: "last_1h", label: "1h" },
  { id: "last_6h", label: "6h" },
  { id: "last_24h", label: "24h" }
]);
function kn(f, r, T, s) {
  const A = [
    "in:timeseries_metrics",
    `metric_name:"${f}"`,
    `time:${r || "last_1h"}`
  ];
  return T && T !== "all" && A.push(`target_device_ip:"${ly(T)}"`), s && s !== "all" && A.push(`tags.check:"${ly(s)}"`), A.push("sort:timestamp:desc", "limit:200"), A.join(" ");
}
function rh(f) {
  const r = typeof f == "string" ? f : "", T = r.match(/(?:^|\s)time:([^\s]+)/), s = r.match(/(?:^|\s)target_device_ip:(?:"([^"]*)"|([^\s]+))/), A = r.match(/(?:^|\s)tags\.check:(?:"([^"]*)"|([^\s]+))/), D = T?.[1] || "last_1h", G = s?.[1] ?? s?.[2] ?? "", Y = A?.[1] ?? A?.[2] ?? "";
  return {
    timeRange: D,
    hostFilter: G || "all",
    checkFilter: qf.includes(Y) ? Y : "all"
  };
}
function ly(f) {
  return String(f).replace(/["\\]/g, "");
}
function _e(f) {
  if (!f || typeof f != "object") return {};
  const r = f.tags;
  if (!r) return {};
  if (typeof r == "string")
    try {
      const T = JSON.parse(r);
      return T && typeof T == "object" ? T : {};
    } catch {
      return {};
    }
  return typeof r == "object" ? r : {};
}
function ti(f) {
  return !f || typeof f != "object" ? "" : typeof f.target_device_ip == "string" ? f.target_device_ip.trim() : "";
}
function Da(f) {
  return ti(f) || (typeof f?.uid == "string" ? f.uid.trim() : "") || "unknown";
}
function dh(f) {
  const r = _e(f), T = ti(f), s = typeof f?.uid == "string" ? f.uid.trim() : "", A = r.host || s || T || "unknown";
  return T && A !== T ? `${A} (${T})` : A;
}
function Il(f, r = null) {
  if (typeof f == "number" && Number.isFinite(f)) return f;
  if (typeof f == "string" && f.trim() !== "") {
    const T = Number(f);
    if (Number.isFinite(T)) return T;
  }
  return r;
}
function xa(f) {
  if (typeof f == "number" && Number.isFinite(f)) return f;
  if (typeof f == "string") {
    const r = Date.parse(f);
    if (Number.isFinite(r)) return r;
  }
  return 0;
}
function Ou(f) {
  const r = xa(f);
  return r ? new Date(r).toISOString().replace("T", " ").slice(0, 19) + "Z" : "--";
}
function Mu(f) {
  const r = Il(f, null);
  return r === null ? "--" : r >= 100 ? `${r.toFixed(0)} ms` : `${r.toFixed(1)} ms`;
}
const yh = Object.freeze([
  "probe_health",
  "sip_rtt",
  "ari_endpoints",
  "ari_endpoints_total"
]);
function jf(f) {
  const r = _e(f).check || "";
  return qf.includes(r);
}
function Nf(f, r, T) {
  const s = ti(f);
  return !(r && r !== "all" && s !== r || T && T !== "all" && (_e(f).check || "") !== T);
}
function ey(f, r, T) {
  return jf(f) ? Nf(f, r, T) : !1;
}
function mh(f = {}) {
  const r = [], T = [], s = [];
  for (const A of yh) {
    const D = f?.[A];
    if (!D || typeof D != "object") continue;
    const Y = (Array.isArray(D.results) ? D.results : Array.isArray(D.rows) ? D.rows : []).length > 0 || typeof D.row_count == "number" && D.row_count > 0, z = D.status === "loading", b = D.status === "error", B = D.stale === !0;
    if (z && r.push({ id: A, hasRows: Y }), !b && !B) continue;
    const j = typeof D.error == "string" && D.error.trim() || typeof D.stale_reason == "string" && D.stale_reason.trim() || (B ? "frame_refresh_failed" : "query_failed"), q = {
      id: A,
      reason: j,
      refreshedAt: typeof D.refreshed_at == "string" ? D.refreshed_at : null,
      checkedAt: typeof D.checked_at == "string" ? D.checked_at : null,
      hasRows: Y
    };
    B || b && Y ? T.push(q) : s.push(q);
  }
  return {
    loadingFrames: r,
    staleFrames: T,
    errorFrames: s,
    hasLoading: r.length > 0,
    hasStale: T.length > 0,
    hasErrors: s.length > 0,
    hasIssue: T.length > 0 || s.length > 0
  };
}
function Uf(f, r) {
  const T = /* @__PURE__ */ new Map();
  for (const s of f) {
    const A = r(s), D = xa(s.timestamp), G = T.get(A);
    (!G || D >= xa(G.timestamp)) && T.set(A, s);
  }
  return Array.from(T.values());
}
function hh({
  probeRows: f = [],
  rttRows: r = [],
  onlineRows: T = [],
  totalRows: s = [],
  hostFilter: A = "all",
  checkFilter: D = "all",
  warnMs: G = 150,
  critMs: Y = 500
}) {
  const z = f.filter(jf), b = r.filter(jf), B = [...z, ...b, ...T, ...s], j = new Set(B.map(ti).filter(Boolean));
  A && A !== "all" && j.add(A);
  const q = Array.from(j).sort(), ct = qf, ht = z.filter((Z) => ey(Z, A, D)), dt = b.filter((Z) => ey(Z, A, D)), Qt = T.filter((Z) => Nf(Z, A, "all")), zt = s.filter((Z) => Nf(Z, A, "all")), Et = Uf(ht, (Z) => {
    const x = _e(Z);
    return `${Da(Z)}|${x.check || "unknown"}`;
  }), ut = Et.filter((Z) => (Il(Z.value, 0) || 0) >= 1).length, F = Et.length, At = /* @__PURE__ */ new Map();
  for (const Z of dt) {
    const x = xa(Z.timestamp);
    if (x > 0) {
      const p = `${Da(Z)}|${_e(Z).check || "unknown"}|${x}`;
      At.set(p, Z);
    }
  }
  const J = dt.map((Z) => ({
    ts: xa(Z.timestamp),
    timestamp: Z.timestamp,
    value: Il(Z.value, null),
    host: Da(Z),
    check: _e(Z).check || "sip"
  })).filter((Z) => Z.value !== null).sort((Z, x) => Z.ts - x.ts), H = J.length > 0 ? J[J.length - 1].value : null, jt = J.length > 0 ? J.reduce((Z, x) => Z + x.value, 0) / J.length : null, $t = Uf(Qt, (Z) => Da(Z)), Ml = Uf(zt, (Z) => Da(Z)), Ft = $t.length > 0 ? $t.reduce((Z, x) => Z + (Il(x.value, 0) || 0), 0) : null, Mt = Ml.length > 0 ? Ml.reduce((Z, x) => Z + (Il(x.value, 0) || 0), 0) : null, hl = Et.map((Z) => {
    const x = _e(Z), p = x.check || "unknown", R = Da(Z), V = `${R}|${p}`, ft = xa(Z.timestamp), st = ft > 0 && At.get(`${V}|${ft}`) || null, y = _e(st), M = st ? Il(st.value, null) : null;
    let N = "normal";
    return M !== null && (M >= Y ? N = "critical" : M >= G && (N = "warning")), {
      key: V,
      host: R,
      deviceLabel: dh(Z),
      check: p,
      transport: y.transport || x.transport || "--",
      statusCode: y.status_code ?? x.status_code ?? "--",
      rttMs: M,
      rttState: N,
      up: (Il(Z.value, 0) || 0) >= 1,
      timestamp: Z.timestamp
    };
  }).sort((Z, x) => Z.host.localeCompare(x.host) || Z.check.localeCompare(x.check));
  return {
    hostOptions: q,
    checkOptions: ct,
    probesUp: ut,
    probesTotal: F,
    latestRtt: H,
    avgRtt: jt,
    endpointsOnline: Ft,
    endpointsTotal: Mt,
    rttPoints: J,
    tableRows: hl
  };
}
function vh(f, r, T, s, A) {
  const b = Math.max(10, r - 44 - 14), B = Math.max(10, T - 14 - 24);
  if (!f || f.length === 0)
    return { empty: !0, padLeft: 44, padRight: 14, padTop: 14, padBottom: 24, innerW: b, innerH: B };
  const j = Math.max(...f.map((J) => J.value), 10), q = Math.max(j * 1.15, s * 1.1, A * 1.1, 20), ct = 0, ht = (J) => 14 + B - (Math.min(Math.max(J, ct), q) - ct) / (q - ct) * B, dt = f[0].ts, zt = f[f.length - 1].ts - dt, Et = (J, H) => f.length === 1 ? 44 + b / 2 : zt > 0 ? 44 + (J.ts - dt) / zt * b : 44 + H / (f.length - 1) * b, ut = f.map((J, H) => ({
    x: Et(J, H),
    y: ht(J.value),
    value: J.value,
    label: `${J.host} ${J.check}: ${Mu(J.value)} at ${Ou(J.timestamp)}`
  })), F = ut.map((J, H) => `${H === 0 ? "M" : "L"}${J.x.toFixed(1)},${J.y.toFixed(1)}`).join(" "), At = `${F} L${ut[ut.length - 1].x.toFixed(1)},${(14 + B).toFixed(1)} L${ut[0].x.toFixed(1)},${(14 + B).toFixed(1)} Z`;
  return {
    empty: !1,
    padLeft: 44,
    padRight: 14,
    padTop: 14,
    padBottom: 24,
    innerW: b,
    innerH: B,
    maxY: q,
    linePath: F,
    areaPath: At,
    coords: ut,
    warnY: ht(s),
    critY: ht(A)
  };
}
function gh(f) {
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
    warnBg: "rgba(245, 158, 11, 0.12)",
    critBg: "rgba(239, 68, 68, 0.12)",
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
    warnBg: "rgba(217, 119, 6, 0.10)",
    critBg: "rgba(220, 38, 38, 0.08)",
    tableHover: "rgba(15, 23, 42, 0.03)"
  };
}
function Sh(f, r) {
  return r === "up" || r === "normal" ? f.ok : r === "degraded" || r === "warning" ? f.warn : r === "down" || r === "critical" ? f.crit : f.muted;
}
function bh({ points: f, warnMs: r, critMs: T, colors: s, frameError: A, isLoading: D }) {
  const z = qt.useMemo(
    () => vh(f, 760, 210, r, T),
    [f, r, T]
  );
  return z.empty ? /* @__PURE__ */ U.jsx(
    "div",
    {
      role: A ? "alert" : D ? "status" : void 0,
      style: {
        height: 180,
        display: "flex",
        alignItems: "center",
        justifyContent: "center",
        textAlign: "center",
        padding: "0 16px",
        color: A ? s.crit : s.muted,
        background: A ? s.critBg : "transparent",
        fontSize: 13,
        border: `1px dashed ${A ? s.crit : s.border}`,
        borderRadius: 8
      },
      children: A ? `SIP RTT telemetry unavailable (frame ${A.id}: ${A.reason}).` : D ? "Loading SIP RTT telemetry..." : "No SIP RTT samples match the active filter and time range."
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
            x1: z.padLeft,
            y1: z.padTop,
            x2: z.padLeft,
            y2: z.padTop + z.innerH,
            stroke: s.border,
            strokeWidth: "1"
          }
        ),
        /* @__PURE__ */ U.jsx(
          "line",
          {
            x1: z.padLeft,
            y1: z.padTop + z.innerH,
            x2: z.padLeft + z.innerW,
            y2: z.padTop + z.innerH,
            stroke: s.border,
            strokeWidth: "1"
          }
        ),
        /* @__PURE__ */ U.jsx("text", { x: z.padLeft - 6, y: z.padTop + 8, textAnchor: "end", fontSize: "10", fill: s.muted, children: Math.round(z.maxY) }),
        /* @__PURE__ */ U.jsx("text", { x: z.padLeft - 6, y: z.padTop + z.innerH, textAnchor: "end", fontSize: "10", fill: s.muted, children: "0" }),
        /* @__PURE__ */ U.jsxs("g", { children: [
          /* @__PURE__ */ U.jsx(
            "line",
            {
              x1: z.padLeft,
              y1: z.warnY,
              x2: z.padLeft + z.innerW,
              y2: z.warnY,
              stroke: s.warn,
              strokeDasharray: "4 4",
              strokeWidth: "1.2"
            }
          ),
          /* @__PURE__ */ U.jsxs(
            "text",
            {
              x: z.padLeft + z.innerW,
              y: Math.max(12, z.warnY - 4),
              textAnchor: "end",
              fontSize: "10",
              fill: s.warn,
              children: [
                "warn ",
                r,
                " ms"
              ]
            }
          )
        ] }),
        /* @__PURE__ */ U.jsxs("g", { children: [
          /* @__PURE__ */ U.jsx(
            "line",
            {
              x1: z.padLeft,
              y1: z.critY,
              x2: z.padLeft + z.innerW,
              y2: z.critY,
              stroke: s.crit,
              strokeDasharray: "4 4",
              strokeWidth: "1.2"
            }
          ),
          /* @__PURE__ */ U.jsxs(
            "text",
            {
              x: z.padLeft + z.innerW,
              y: Math.max(12, z.critY - 4),
              textAnchor: "end",
              fontSize: "10",
              fill: s.crit,
              children: [
                "crit ",
                T,
                " ms"
              ]
            }
          )
        ] }),
        /* @__PURE__ */ U.jsx("path", { d: z.areaPath, fill: s.accentSoft }),
        /* @__PURE__ */ U.jsx("path", { d: z.linePath, fill: "none", stroke: s.accent, strokeWidth: "2", strokeLinejoin: "round" }),
        z.coords.map((b, B) => /* @__PURE__ */ U.jsx("circle", { cx: b.x, cy: b.y, r: "3", fill: b.value >= T ? s.crit : b.value >= r ? s.warn : s.accent, children: /* @__PURE__ */ U.jsx("title", { children: b.label }) }, B)),
        /* @__PURE__ */ U.jsx("text", { x: z.padLeft, y: 204, fontSize: "10", fill: s.muted, children: Ou(f[0].timestamp) }),
        /* @__PURE__ */ U.jsx("text", { x: z.padLeft + z.innerW, y: 204, textAnchor: "end", fontSize: "10", fill: s.muted, children: Ou(f[f.length - 1].timestamp) })
      ]
    }
  );
}
function oy() {
  const f = uh() === "dark", r = qt.useMemo(() => gh(f), [f]), T = ih() || {}, s = nh(), A = wn("probe_health"), D = wn("sip_rtt"), G = wn("ari_endpoints"), Y = wn("ari_endpoints_total"), z = $n(A, { decode: "auto" }) || [], b = $n(D, { decode: "auto" }) || [], B = $n(G, { decode: "auto" }) || [], j = $n(Y, { decode: "auto" }) || [], q = qt.useMemo(
    () => mh({
      probe_health: A,
      sip_rtt: D,
      ari_endpoints: G,
      ari_endpoints_total: Y
    }),
    [A, D, G, Y]
  ), ct = q.errorFrames.find((x) => x.id === "probe_health") || null, ht = q.errorFrames.find((x) => x.id === "sip_rtt") || null, dt = q.loadingFrames.some((x) => x.id === "probe_health"), Qt = q.loadingFrames.some((x) => x.id === "sip_rtt"), zt = q.loadingFrames.some((x) => x.id === "ari_endpoints" || x.id === "ari_endpoints_total") || !G && !Y && q.hasLoading, { timeRange: Et, hostFilter: ut, checkFilter: F } = qt.useMemo(
    () => rh(A?.query || D?.query || ""),
    [A?.query, D?.query]
  ), At = Il(T.sip_rtt_warn_ms, 150) ?? 150, J = Il(T.sip_rtt_crit_ms, 500) ?? 500, H = qt.useMemo(
    () => hh({
      probeRows: z,
      rttRows: b,
      onlineRows: B,
      totalRows: j,
      hostFilter: ut,
      checkFilter: F,
      warnMs: At,
      critMs: J
    }),
    [z, b, B, j, ut, F, At, J]
  );
  function jt(x, p, R) {
    if (!s || typeof s.update != "function") return;
    const V = kn("asterisk.probe.up", x, p, R);
    s.update(V, {
      probe_health: V,
      sip_rtt: kn("asterisk.sip.rtt_ms", x, p, R),
      ari_endpoints: kn("asterisk.ari.endpoints_online", x, p, "all"),
      ari_endpoints_total: kn("asterisk.ari.endpoints_total", x, p, "all")
    });
  }
  function $t(x) {
    jt(x, ut, F);
  }
  function Ml(x) {
    jt(Et, x, F);
  }
  function Ft(x) {
    jt(Et, ut, x);
  }
  const Mt = {
    background: r.card,
    border: `1px solid ${r.border}`,
    borderRadius: 10,
    padding: "14px 16px"
  }, hl = {
    background: r.card,
    color: r.text,
    border: `1px solid ${r.border}`,
    borderRadius: 6,
    padding: "5px 10px",
    fontSize: 12
  }, Z = H.probesTotal === 0 ? r.muted : H.probesUp === H.probesTotal ? r.ok : H.probesUp === 0 ? r.crit : r.warn;
  return /* @__PURE__ */ U.jsxs(
    "div",
    {
      style: {
        minHeight: "100%",
        background: r.bg,
        color: r.text,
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
                /* @__PURE__ */ U.jsx("p", { style: { margin: "3px 0 0", fontSize: 12, color: r.muted }, children: "SIP signaling probes, RTT latency thresholds, and ARI endpoint availability (source: plugin:asterisk)" })
              ] }),
              /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", flexWrap: "wrap", alignItems: "center", gap: 8 }, children: [
                /* @__PURE__ */ U.jsxs(
                  "select",
                  {
                    "aria-label": "Filter by PBX host",
                    style: hl,
                    value: ut,
                    onChange: (x) => Ml(x.target.value),
                    children: [
                      /* @__PURE__ */ U.jsx("option", { value: "all", children: "All PBX hosts" }),
                      H.hostOptions.map((x) => /* @__PURE__ */ U.jsx("option", { value: x, children: x }, x))
                    ]
                  }
                ),
                /* @__PURE__ */ U.jsxs(
                  "select",
                  {
                    "aria-label": "Filter by check mode",
                    style: hl,
                    value: F,
                    onChange: (x) => Ft(x.target.value),
                    children: [
                      /* @__PURE__ */ U.jsx("option", { value: "all", children: "All check modes" }),
                      H.checkOptions.map((x) => /* @__PURE__ */ U.jsx("option", { value: x, children: x }, x))
                    ]
                  }
                ),
                /* @__PURE__ */ U.jsx(
                  "div",
                  {
                    role: "group",
                    "aria-label": "Time range selector",
                    style: { display: "inline-flex", border: `1px solid ${r.border}`, borderRadius: 6, overflow: "hidden" },
                    children: oh.map((x) => {
                      const p = x.id === Et;
                      return /* @__PURE__ */ U.jsx(
                        "button",
                        {
                          type: "button",
                          "aria-pressed": p,
                          onClick: () => $t(x.id),
                          style: {
                            border: 0,
                            padding: "5px 10px",
                            fontSize: 12,
                            cursor: "pointer",
                            background: p ? r.accent : r.card,
                            color: p ? "#ffffff" : r.text,
                            fontWeight: p ? 600 : 400
                          },
                          children: x.label
                        },
                        x.id
                      );
                    })
                  }
                )
              ] })
            ]
          }
        ),
        q.hasStale && /* @__PURE__ */ U.jsxs(
          "div",
          {
            role: "alert",
            style: {
              background: r.warnBg,
              border: `1px solid ${r.warn}`,
              borderRadius: 8,
              padding: "10px 14px",
              fontSize: 12,
              color: r.text
            },
            children: [
              /* @__PURE__ */ U.jsx("strong", { style: { color: r.warn }, children: "Stale telemetry:" }),
              " ",
              "Refresh failed for",
              " ",
              q.staleFrames.map((x) => {
                const p = x.refreshedAt ? ` (last refreshed ${Ou(x.refreshedAt)})` : "";
                return `${x.id}: ${x.reason}${p}`;
              }).join("; "),
              ". Displaying retained rows from the previous successful query."
            ]
          }
        ),
        q.hasErrors && /* @__PURE__ */ U.jsxs(
          "div",
          {
            role: "alert",
            style: {
              background: r.critBg,
              border: `1px solid ${r.crit}`,
              borderRadius: 8,
              padding: "10px 14px",
              fontSize: 12,
              color: r.text
            },
            children: [
              /* @__PURE__ */ U.jsx("strong", { style: { color: r.crit }, children: "Telemetry query failed:" }),
              " ",
              q.errorFrames.map((x) => `${x.id}: ${x.reason}`).join("; "),
              "."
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
              /* @__PURE__ */ U.jsxs("div", { style: Mt, children: [
                /* @__PURE__ */ U.jsx("div", { style: { fontSize: 11, color: r.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "PBX Probes Up" }),
                /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ U.jsx("span", { style: { fontSize: 26, fontWeight: 700, color: Z, fontVariantNumeric: "tabular-nums" }, children: H.probesTotal > 0 ? `${H.probesUp}/${H.probesTotal}` : "--" }),
                  /* @__PURE__ */ U.jsx("span", { style: { fontSize: 12, color: r.muted }, children: H.probesTotal > 0 ? "up" : ct ? "unavailable" : dt ? "loading..." : "no probes" })
                ] })
              ] }),
              /* @__PURE__ */ U.jsxs("div", { style: Mt, children: [
                /* @__PURE__ */ U.jsx("div", { style: { fontSize: 11, color: r.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "SIP RTT (Latest / Avg)" }),
                /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ U.jsx(
                    "span",
                    {
                      style: {
                        fontSize: 26,
                        fontWeight: 700,
                        fontVariantNumeric: "tabular-nums",
                        color: H.latestRtt !== null && H.latestRtt >= J ? r.crit : H.latestRtt !== null && H.latestRtt >= At ? r.warn : r.text
                      },
                      children: Mu(H.latestRtt)
                    }
                  ),
                  /* @__PURE__ */ U.jsx("span", { style: { fontSize: 12, color: r.muted }, children: H.latestRtt !== null ? `avg ${Mu(H.avgRtt)}` : ht ? "unavailable" : Qt ? "loading..." : `avg ${Mu(H.avgRtt)}` })
                ] })
              ] }),
              /* @__PURE__ */ U.jsxs("div", { style: Mt, children: [
                /* @__PURE__ */ U.jsx("div", { style: { fontSize: 11, color: r.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "ARI Endpoints Online / Total" }),
                /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ U.jsxs("span", { style: { fontSize: 26, fontWeight: 700, fontVariantNumeric: "tabular-nums" }, children: [
                    H.endpointsOnline !== null ? H.endpointsOnline : "--",
                    " / ",
                    H.endpointsTotal !== null ? H.endpointsTotal : "--"
                  ] }),
                  /* @__PURE__ */ U.jsx("span", { style: { fontSize: 12, color: r.muted }, children: H.endpointsOnline !== null || H.endpointsTotal !== null ? "registered" : zt ? "loading..." : "registered" })
                ] })
              ] })
            ]
          }
        ),
        /* @__PURE__ */ U.jsxs("section", { style: Mt, children: [
          /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 10 }, children: [
            /* @__PURE__ */ U.jsx("h2", { style: { margin: 0, fontSize: 14, fontWeight: 600 }, children: "SIP RTT Latency Trend" }),
            /* @__PURE__ */ U.jsxs("span", { style: { fontSize: 11, color: r.muted }, children: [
              "warn ",
              At,
              " ms | crit ",
              J,
              " ms | window ",
              Et
            ] })
          ] }),
          /* @__PURE__ */ U.jsx(
            bh,
            {
              points: H.rttPoints,
              warnMs: At,
              critMs: J,
              colors: r,
              frameError: ht,
              isLoading: Qt
            }
          )
        ] }),
        /* @__PURE__ */ U.jsxs("section", { style: Mt, children: [
          /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 10 }, children: [
            /* @__PURE__ */ U.jsx("h2", { style: { margin: 0, fontSize: 14, fontWeight: 600 }, children: "Probe Status" }),
            /* @__PURE__ */ U.jsx("span", { style: { fontSize: 11, color: r.muted }, children: H.tableRows.length === 0 && dt ? "Loading..." : `${H.tableRows.length} rows` })
          ] }),
          H.tableRows.length === 0 ? /* @__PURE__ */ U.jsx(
            "div",
            {
              role: ct ? "alert" : dt ? "status" : void 0,
              style: {
                padding: "28px 12px",
                textAlign: "center",
                color: ct ? r.crit : r.muted,
                background: ct ? r.critBg : "transparent",
                fontSize: 13,
                border: `1px dashed ${ct ? r.crit : r.border}`,
                borderRadius: 8
              },
              children: ct ? `Asterisk PBX probe telemetry unavailable (frame ${ct.id}: ${ct.reason}).` : dt ? "Loading Asterisk PBX probe telemetry..." : "No Asterisk PBX probe telemetry received yet. Ensure the asterisk Wasm plugin (0.1.0+) is assigned and publishing metrics."
            }
          ) : /* @__PURE__ */ U.jsx("div", { style: { overflowX: "auto" }, children: /* @__PURE__ */ U.jsxs("table", { style: { width: "100%", borderCollapse: "collapse", fontSize: 12 }, children: [
            /* @__PURE__ */ U.jsx("thead", { children: /* @__PURE__ */ U.jsxs("tr", { style: { textAlign: "left", borderBottom: `1px solid ${r.border}`, color: r.muted }, children: [
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Host / Device" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Check" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Transport" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Status Code" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "RTT (ms)" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Status" }),
              /* @__PURE__ */ U.jsx("th", { style: { padding: "8px 10px" }, children: "Last Observed" })
            ] }) }),
            /* @__PURE__ */ U.jsx("tbody", { children: H.tableRows.map((x) => /* @__PURE__ */ U.jsxs("tr", { style: { borderBottom: `1px solid ${r.border}` }, children: [
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px", fontWeight: 500 }, children: x.deviceLabel }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px" }, children: /* @__PURE__ */ U.jsx("code", { style: { fontSize: 11 }, children: x.check }) }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px" }, children: x.transport }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px", fontVariantNumeric: "tabular-nums" }, children: x.statusCode }),
              /* @__PURE__ */ U.jsx(
                "td",
                {
                  style: {
                    padding: "8px 10px",
                    fontVariantNumeric: "tabular-nums",
                    color: Sh(r, x.rttState),
                    fontWeight: x.rttState === "normal" ? 400 : 600
                  },
                  children: Mu(x.rttMs)
                }
              ),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px" }, children: /* @__PURE__ */ U.jsxs(
                "span",
                {
                  style: {
                    display: "inline-flex",
                    alignItems: "center",
                    gap: 5,
                    color: x.up ? r.ok : r.crit,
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
                          background: x.up ? r.ok : r.crit
                        }
                      }
                    ),
                    x.up ? "UP" : "DOWN"
                  ]
                }
              ) }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px", color: r.muted, fontVariantNumeric: "tabular-nums" }, children: Ou(x.timestamp) })
            ] }, x.key)) })
          ] }) })
        ] })
      ]
    }
  );
}
const ry = ch(oy), Yf = /* @__PURE__ */ new Map(), ay = /* @__PURE__ */ new WeakMap(), Fn = /* @__PURE__ */ new WeakMap(), uy = /* @__PURE__ */ new WeakMap(), ny = /* @__PURE__ */ new Set();
Yf.set("__bundle__", "");
function ph() {
  for (const f of Yf.values())
    if (f) return !0;
  return !1;
}
function Th() {
  const f = [];
  for (const r of Yf.values())
    r && f.push(r);
  return f.join(`
`);
}
function Hf(f) {
  if (f) {
    if (typeof f.remove == "function") {
      f.remove();
      return;
    }
    f.parentNode?.removeChild?.(f);
  }
}
function zh(f) {
  if (f?.children)
    for (const r of Array.from(f.children))
      (r?.hasAttribute?.("data-sr-dashboard-styles") || r?.hasAttribute?.("data-sr-dashboard-mount")) && Hf(r);
}
function iy(f) {
  typeof f == "function" ? f() : f?.destroy?.();
}
function dy(f) {
  if (typeof f != "function") return f;
  const r = ay.get(f);
  if (r) return r;
  const T = function(A, D, G) {
    if (!A || typeof A.ownerDocument?.createElement != "function")
      return f(A, D, G);
    const Y = Fn.get(A);
    Y && Y.destroy(), zh(A);
    const z = /* @__PURE__ */ Symbol("sr-dashboard-mount");
    uy.set(A, z);
    const b = A.ownerDocument, B = ph();
    let j = null, q = null, ct = A;
    B && (j = b.createElement("style"), j.setAttribute("data-sr-dashboard-styles", "true"), j.textContent = Th(), A.appendChild(j), q = b.createElement("div"), q.setAttribute("data-sr-dashboard-mount", "true"), q.style && (q.style.cssText = "width:100%;height:100%;min-height:inherit"), A.appendChild(q), ct = q);
    const ht = { root: A, styleEl: j };
    ny.add(ht);
    let dt = !1, Qt = !1;
    const zt = () => {
      ny.delete(ht), Hf(q), Hf(ht.styleEl), ht.styleEl = null, j = null, q = null;
    }, Et = (F) => {
      if (uy.get(A) !== z) {
        try {
          iy(F);
        } finally {
          zt();
        }
        return { destroy() {
        } };
      }
      dt = !0;
      const At = () => {
        if (!Qt) {
          Qt = !0, Fn.get(A) === J && Fn.delete(A);
          try {
            iy(F);
          } finally {
            zt();
          }
        }
      }, J = F && typeof F == "object" ? { ...F, destroy: At } : { destroy: At };
      return Fn.set(A, J), J;
    }, ut = (F) => {
      throw dt || zt(), F;
    };
    try {
      const F = f(ct, D, G);
      return F && typeof F.then == "function" ? F.then(Et, ut) : Et(F);
    } catch (F) {
      ut(F);
    }
  };
  return ay.set(f, T), T;
}
const Ah = oy, _h = dy(ry), Eh = dy(ry);
export {
  Ah as Dashboard,
  Eh as default,
  _h as mountDashboard
};

function qm(f) {
  return f && f.__esModule && Object.prototype.hasOwnProperty.call(f, "default") ? f.default : f;
}
var pf = { exports: {} }, Au = {};
var Qr;
function Ym() {
  if (Qr) return Au;
  Qr = 1;
  var f = /* @__PURE__ */ Symbol.for("react.transitional.element"), y = /* @__PURE__ */ Symbol.for("react.fragment");
  function p(s, M, H) {
    var D = null;
    if (H !== void 0 && (D = "" + H), M.key !== void 0 && (D = "" + M.key), "key" in M) {
      H = {};
      for (var q in M)
        q !== "key" && (H[q] = M[q]);
    } else H = M;
    return M = H.ref, {
      $$typeof: f,
      type: s,
      key: D,
      ref: M !== void 0 ? M : null,
      props: H
    };
  }
  return Au.Fragment = y, Au.jsx = p, Au.jsxs = p, Au;
}
var Gr;
function Qm() {
  return Gr || (Gr = 1, pf.exports = Ym()), pf.exports;
}
var R = Qm(), Tf = { exports: {} }, J = {};
var Xr;
function Gm() {
  if (Xr) return J;
  Xr = 1;
  var f = /* @__PURE__ */ Symbol.for("react.transitional.element"), y = /* @__PURE__ */ Symbol.for("react.portal"), p = /* @__PURE__ */ Symbol.for("react.fragment"), s = /* @__PURE__ */ Symbol.for("react.strict_mode"), M = /* @__PURE__ */ Symbol.for("react.profiler"), H = /* @__PURE__ */ Symbol.for("react.consumer"), D = /* @__PURE__ */ Symbol.for("react.context"), q = /* @__PURE__ */ Symbol.for("react.forward_ref"), U = /* @__PURE__ */ Symbol.for("react.suspense"), T = /* @__PURE__ */ Symbol.for("react.memo"), Q = /* @__PURE__ */ Symbol.for("react.lazy"), N = /* @__PURE__ */ Symbol.for("react.activity"), X = Symbol.iterator;
  function st(d) {
    return d === null || typeof d != "object" ? null : (d = X && d[X] || d["@@iterator"], typeof d == "function" ? d : null);
  }
  var ct = {
    isMounted: function() {
      return !1;
    },
    enqueueForceUpdate: function() {
    },
    enqueueReplaceState: function() {
    },
    enqueueSetState: function() {
    }
  }, V = Object.assign, Et = {};
  function zt(d, E, j) {
    this.props = d, this.context = E, this.refs = Et, this.updater = j || ct;
  }
  zt.prototype.isReactComponent = {}, zt.prototype.setState = function(d, E) {
    if (typeof d != "object" && typeof d != "function" && d != null)
      throw Error(
        "takes an object of state variables to update or a function which returns an object of state variables."
      );
    this.updater.enqueueSetState(this, d, E, "setState");
  }, zt.prototype.forceUpdate = function(d) {
    this.updater.enqueueForceUpdate(this, d, "forceUpdate");
  };
  function Yt() {
  }
  Yt.prototype = zt.prototype;
  function ot(d, E, j) {
    this.props = d, this.context = E, this.refs = Et, this.updater = j || ct;
  }
  var $ = ot.prototype = new Yt();
  $.constructor = ot, V($, zt.prototype), $.isPureReactComponent = !0;
  var bt = Array.isArray;
  function F() {
  }
  var x = { H: null, A: null, T: null, S: null }, rt = Object.prototype.hasOwnProperty;
  function Vt(d, E, j) {
    var C = j.ref;
    return {
      $$typeof: f,
      type: d,
      key: E,
      ref: C !== void 0 ? C : null,
      props: j
    };
  }
  function Ml(d, E) {
    return Vt(d.type, E, d.props);
  }
  function yl(d) {
    return typeof d == "object" && d !== null && d.$$typeof === f;
  }
  function Kt(d) {
    var E = { "=": "=0", ":": "=2" };
    return "$" + d.replace(/[=:]/g, function(j) {
      return E[j];
    });
  }
  var Bl = /\/+/g;
  function ml(d, E) {
    return typeof d == "object" && d !== null && d.key != null ? Kt("" + d.key) : E.toString(36);
  }
  function el(d) {
    switch (d.status) {
      case "fulfilled":
        return d.value;
      case "rejected":
        throw d.reason;
      default:
        switch (typeof d.status == "string" ? d.then(F, F) : (d.status = "pending", d.then(
          function(E) {
            d.status === "pending" && (d.status = "fulfilled", d.value = E);
          },
          function(E) {
            d.status === "pending" && (d.status = "rejected", d.reason = E);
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
  function m(d, E, j, C, K) {
    var W = typeof d;
    (W === "undefined" || W === "boolean") && (d = null);
    var dt = !1;
    if (d === null) dt = !0;
    else
      switch (W) {
        case "bigint":
        case "string":
        case "number":
          dt = !0;
          break;
        case "object":
          switch (d.$$typeof) {
            case f:
            case y:
              dt = !0;
              break;
            case Q:
              return dt = d._init, m(
                dt(d._payload),
                E,
                j,
                C,
                K
              );
          }
      }
    if (dt)
      return K = K(d), dt = C === "" ? "." + ml(d, 0) : C, bt(K) ? (j = "", dt != null && (j = dt.replace(Bl, "$&/") + "/"), m(K, E, j, "", function(Ua) {
        return Ua;
      })) : K != null && (yl(K) && (K = Ml(
        K,
        j + (K.key == null || d && d.key === K.key ? "" : ("" + K.key).replace(
          Bl,
          "$&/"
        ) + "/") + dt
      )), E.push(K)), 1;
    dt = 0;
    var wt = C === "" ? "." : C + ":";
    if (bt(d))
      for (var Ot = 0; Ot < d.length; Ot++)
        C = d[Ot], W = wt + ml(C, Ot), dt += m(
          C,
          E,
          j,
          W,
          K
        );
    else if (Ot = st(d), typeof Ot == "function")
      for (d = Ot.call(d), Ot = 0; !(C = d.next()).done; )
        C = C.value, W = wt + ml(C, Ot++), dt += m(
          C,
          E,
          j,
          W,
          K
        );
    else if (W === "object") {
      if (typeof d.then == "function")
        return m(
          el(d),
          E,
          j,
          C,
          K
        );
      throw E = String(d), Error(
        "Objects are not valid as a React child (found: " + (E === "[object Object]" ? "object with keys {" + Object.keys(d).join(", ") + "}" : E) + "). If you meant to render a collection of children, use an array instead."
      );
    }
    return dt;
  }
  function O(d, E, j) {
    if (d == null) return d;
    var C = [], K = 0;
    return m(d, C, "", "", function(W) {
      return E.call(j, W, K++);
    }), C;
  }
  function G(d) {
    if (d._status === -1) {
      var E = d._result;
      E = E(), E.then(
        function(j) {
          (d._status === 0 || d._status === -1) && (d._status = 1, d._result = j);
        },
        function(j) {
          (d._status === 0 || d._status === -1) && (d._status = 2, d._result = j);
        }
      ), d._status === -1 && (d._status = 0, d._result = E);
    }
    if (d._status === 1) return d._result.default;
    throw d._result;
  }
  var I = typeof reportError == "function" ? reportError : function(d) {
    if (typeof window == "object" && typeof window.ErrorEvent == "function") {
      var E = new window.ErrorEvent("error", {
        bubbles: !0,
        cancelable: !0,
        message: typeof d == "object" && d !== null && typeof d.message == "string" ? String(d.message) : String(d),
        error: d
      });
      if (!window.dispatchEvent(E)) return;
    } else if (typeof process == "object" && typeof process.emit == "function") {
      process.emit("uncaughtException", d);
      return;
    }
    console.error(d);
  }, ut = {
    map: O,
    forEach: function(d, E, j) {
      O(
        d,
        function() {
          E.apply(this, arguments);
        },
        j
      );
    },
    count: function(d) {
      var E = 0;
      return O(d, function() {
        E++;
      }), E;
    },
    toArray: function(d) {
      return O(d, function(E) {
        return E;
      }) || [];
    },
    only: function(d) {
      if (!yl(d))
        throw Error(
          "React.Children.only expected to receive a single React element child."
        );
      return d;
    }
  };
  return J.Activity = N, J.Children = ut, J.Component = zt, J.Fragment = p, J.Profiler = M, J.PureComponent = ot, J.StrictMode = s, J.Suspense = U, J.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = x, J.__COMPILER_RUNTIME = {
    __proto__: null,
    c: function(d) {
      return x.H.useMemoCache(d);
    }
  }, J.cache = function(d) {
    return function() {
      return d.apply(null, arguments);
    };
  }, J.cacheSignal = function() {
    return null;
  }, J.cloneElement = function(d, E, j) {
    if (d == null)
      throw Error(
        "The argument must be a React element, but you passed " + d + "."
      );
    var C = V({}, d.props), K = d.key;
    if (E != null)
      for (W in E.key !== void 0 && (K = "" + E.key), E)
        !rt.call(E, W) || W === "key" || W === "__self" || W === "__source" || W === "ref" && E.ref === void 0 || (C[W] = E[W]);
    var W = arguments.length - 2;
    if (W === 1) C.children = j;
    else if (1 < W) {
      for (var dt = Array(W), wt = 0; wt < W; wt++)
        dt[wt] = arguments[wt + 2];
      C.children = dt;
    }
    return Vt(d.type, K, C);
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
  }, J.createElement = function(d, E, j) {
    var C, K = {}, W = null;
    if (E != null)
      for (C in E.key !== void 0 && (W = "" + E.key), E)
        rt.call(E, C) && C !== "key" && C !== "__self" && C !== "__source" && (K[C] = E[C]);
    var dt = arguments.length - 2;
    if (dt === 1) K.children = j;
    else if (1 < dt) {
      for (var wt = Array(dt), Ot = 0; Ot < dt; Ot++)
        wt[Ot] = arguments[Ot + 2];
      K.children = wt;
    }
    if (d && d.defaultProps)
      for (C in dt = d.defaultProps, dt)
        K[C] === void 0 && (K[C] = dt[C]);
    return Vt(d, W, K);
  }, J.createRef = function() {
    return { current: null };
  }, J.forwardRef = function(d) {
    return { $$typeof: q, render: d };
  }, J.isValidElement = yl, J.lazy = function(d) {
    return {
      $$typeof: Q,
      _payload: { _status: -1, _result: d },
      _init: G
    };
  }, J.memo = function(d, E) {
    return {
      $$typeof: T,
      type: d,
      compare: E === void 0 ? null : E
    };
  }, J.startTransition = function(d) {
    var E = x.T, j = {};
    x.T = j;
    try {
      var C = d(), K = x.S;
      K !== null && K(j, C), typeof C == "object" && C !== null && typeof C.then == "function" && C.then(F, I);
    } catch (W) {
      I(W);
    } finally {
      E !== null && j.types !== null && (E.types = j.types), x.T = E;
    }
  }, J.unstable_useCacheRefresh = function() {
    return x.H.useCacheRefresh();
  }, J.use = function(d) {
    return x.H.use(d);
  }, J.useActionState = function(d, E, j) {
    return x.H.useActionState(d, E, j);
  }, J.useCallback = function(d, E) {
    return x.H.useCallback(d, E);
  }, J.useContext = function(d) {
    return x.H.useContext(d);
  }, J.useDebugValue = function() {
  }, J.useDeferredValue = function(d, E) {
    return x.H.useDeferredValue(d, E);
  }, J.useEffect = function(d, E) {
    return x.H.useEffect(d, E);
  }, J.useEffectEvent = function(d) {
    return x.H.useEffectEvent(d);
  }, J.useId = function() {
    return x.H.useId();
  }, J.useImperativeHandle = function(d, E, j) {
    return x.H.useImperativeHandle(d, E, j);
  }, J.useInsertionEffect = function(d, E) {
    return x.H.useInsertionEffect(d, E);
  }, J.useLayoutEffect = function(d, E) {
    return x.H.useLayoutEffect(d, E);
  }, J.useMemo = function(d, E) {
    return x.H.useMemo(d, E);
  }, J.useOptimistic = function(d, E) {
    return x.H.useOptimistic(d, E);
  }, J.useReducer = function(d, E, j) {
    return x.H.useReducer(d, E, j);
  }, J.useRef = function(d) {
    return x.H.useRef(d);
  }, J.useState = function(d) {
    return x.H.useState(d);
  }, J.useSyncExternalStore = function(d, E, j) {
    return x.H.useSyncExternalStore(
      d,
      E,
      j
    );
  }, J.useTransition = function() {
    return x.H.useTransition();
  }, J.version = "19.2.9", J;
}
var Zr;
function Hf() {
  return Zr || (Zr = 1, Tf.exports = Gm()), Tf.exports;
}
var Ct = Hf();
const Uf = /* @__PURE__ */ qm(Ct);
var zf = { exports: {} }, Eu = {}, Af = { exports: {} }, Ef = {};
var Lr;
function Xm() {
  return Lr || (Lr = 1, (function(f) {
    function y(m, O) {
      var G = m.length;
      m.push(O);
      t: for (; 0 < G; ) {
        var I = G - 1 >>> 1, ut = m[I];
        if (0 < M(ut, O))
          m[I] = O, m[G] = ut, G = I;
        else break t;
      }
    }
    function p(m) {
      return m.length === 0 ? null : m[0];
    }
    function s(m) {
      if (m.length === 0) return null;
      var O = m[0], G = m.pop();
      if (G !== O) {
        m[0] = G;
        t: for (var I = 0, ut = m.length, d = ut >>> 1; I < d; ) {
          var E = 2 * (I + 1) - 1, j = m[E], C = E + 1, K = m[C];
          if (0 > M(j, G))
            C < ut && 0 > M(K, j) ? (m[I] = K, m[C] = G, I = C) : (m[I] = j, m[E] = G, I = E);
          else if (C < ut && 0 > M(K, G))
            m[I] = K, m[C] = G, I = C;
          else break t;
        }
      }
      return O;
    }
    function M(m, O) {
      var G = m.sortIndex - O.sortIndex;
      return G !== 0 ? G : m.id - O.id;
    }
    if (f.unstable_now = void 0, typeof performance == "object" && typeof performance.now == "function") {
      var H = performance;
      f.unstable_now = function() {
        return H.now();
      };
    } else {
      var D = Date, q = D.now();
      f.unstable_now = function() {
        return D.now() - q;
      };
    }
    var U = [], T = [], Q = 1, N = null, X = 3, st = !1, ct = !1, V = !1, Et = !1, zt = typeof setTimeout == "function" ? setTimeout : null, Yt = typeof clearTimeout == "function" ? clearTimeout : null, ot = typeof setImmediate < "u" ? setImmediate : null;
    function $(m) {
      for (var O = p(T); O !== null; ) {
        if (O.callback === null) s(T);
        else if (O.startTime <= m)
          s(T), O.sortIndex = O.expirationTime, y(U, O);
        else break;
        O = p(T);
      }
    }
    function bt(m) {
      if (V = !1, $(m), !ct)
        if (p(U) !== null)
          ct = !0, F || (F = !0, Kt());
        else {
          var O = p(T);
          O !== null && el(bt, O.startTime - m);
        }
    }
    var F = !1, x = -1, rt = 5, Vt = -1;
    function Ml() {
      return Et ? !0 : !(f.unstable_now() - Vt < rt);
    }
    function yl() {
      if (Et = !1, F) {
        var m = f.unstable_now();
        Vt = m;
        var O = !0;
        try {
          t: {
            ct = !1, V && (V = !1, Yt(x), x = -1), st = !0;
            var G = X;
            try {
              l: {
                for ($(m), N = p(U); N !== null && !(N.expirationTime > m && Ml()); ) {
                  var I = N.callback;
                  if (typeof I == "function") {
                    N.callback = null, X = N.priorityLevel;
                    var ut = I(
                      N.expirationTime <= m
                    );
                    if (m = f.unstable_now(), typeof ut == "function") {
                      N.callback = ut, $(m), O = !0;
                      break l;
                    }
                    N === p(U) && s(U), $(m);
                  } else s(U);
                  N = p(U);
                }
                if (N !== null) O = !0;
                else {
                  var d = p(T);
                  d !== null && el(
                    bt,
                    d.startTime - m
                  ), O = !1;
                }
              }
              break t;
            } finally {
              N = null, X = G, st = !1;
            }
            O = void 0;
          }
        } finally {
          O ? Kt() : F = !1;
        }
      }
    }
    var Kt;
    if (typeof ot == "function")
      Kt = function() {
        ot(yl);
      };
    else if (typeof MessageChannel < "u") {
      var Bl = new MessageChannel(), ml = Bl.port2;
      Bl.port1.onmessage = yl, Kt = function() {
        ml.postMessage(null);
      };
    } else
      Kt = function() {
        zt(yl, 0);
      };
    function el(m, O) {
      x = zt(function() {
        m(f.unstable_now());
      }, O);
    }
    f.unstable_IdlePriority = 5, f.unstable_ImmediatePriority = 1, f.unstable_LowPriority = 4, f.unstable_NormalPriority = 3, f.unstable_Profiling = null, f.unstable_UserBlockingPriority = 2, f.unstable_cancelCallback = function(m) {
      m.callback = null;
    }, f.unstable_forceFrameRate = function(m) {
      0 > m || 125 < m ? console.error(
        "forceFrameRate takes a positive int between 0 and 125, forcing frame rates higher than 125 fps is not supported"
      ) : rt = 0 < m ? Math.floor(1e3 / m) : 5;
    }, f.unstable_getCurrentPriorityLevel = function() {
      return X;
    }, f.unstable_next = function(m) {
      switch (X) {
        case 1:
        case 2:
        case 3:
          var O = 3;
          break;
        default:
          O = X;
      }
      var G = X;
      X = O;
      try {
        return m();
      } finally {
        X = G;
      }
    }, f.unstable_requestPaint = function() {
      Et = !0;
    }, f.unstable_runWithPriority = function(m, O) {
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
        return O();
      } finally {
        X = G;
      }
    }, f.unstable_scheduleCallback = function(m, O, G) {
      var I = f.unstable_now();
      switch (typeof G == "object" && G !== null ? (G = G.delay, G = typeof G == "number" && 0 < G ? I + G : I) : G = I, m) {
        case 1:
          var ut = -1;
          break;
        case 2:
          ut = 250;
          break;
        case 5:
          ut = 1073741823;
          break;
        case 4:
          ut = 1e4;
          break;
        default:
          ut = 5e3;
      }
      return ut = G + ut, m = {
        id: Q++,
        callback: O,
        priorityLevel: m,
        startTime: G,
        expirationTime: ut,
        sortIndex: -1
      }, G > I ? (m.sortIndex = G, y(T, m), p(U) === null && m === p(T) && (V ? (Yt(x), x = -1) : V = !0, el(bt, G - I))) : (m.sortIndex = ut, y(U, m), ct || st || (ct = !0, F || (F = !0, Kt()))), m;
    }, f.unstable_shouldYield = Ml, f.unstable_wrapCallback = function(m) {
      var O = X;
      return function() {
        var G = X;
        X = O;
        try {
          return m.apply(this, arguments);
        } finally {
          X = G;
        }
      };
    };
  })(Ef)), Ef;
}
var Vr;
function Zm() {
  return Vr || (Vr = 1, Af.exports = Xm()), Af.exports;
}
var _f = { exports: {} }, Jt = {};
var Kr;
function Lm() {
  if (Kr) return Jt;
  Kr = 1;
  var f = Hf();
  function y(U) {
    var T = "https://react.dev/errors/" + U;
    if (1 < arguments.length) {
      T += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var Q = 2; Q < arguments.length; Q++)
        T += "&args[]=" + encodeURIComponent(arguments[Q]);
    }
    return "Minified React error #" + U + "; visit " + T + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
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
  }, M = /* @__PURE__ */ Symbol.for("react.portal");
  function H(U, T, Q) {
    var N = 3 < arguments.length && arguments[3] !== void 0 ? arguments[3] : null;
    return {
      $$typeof: M,
      key: N == null ? null : "" + N,
      children: U,
      containerInfo: T,
      implementation: Q
    };
  }
  var D = f.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE;
  function q(U, T) {
    if (U === "font") return "";
    if (typeof T == "string")
      return T === "use-credentials" ? T : "";
  }
  return Jt.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = s, Jt.createPortal = function(U, T) {
    var Q = 2 < arguments.length && arguments[2] !== void 0 ? arguments[2] : null;
    if (!T || T.nodeType !== 1 && T.nodeType !== 9 && T.nodeType !== 11)
      throw Error(y(299));
    return H(U, T, null, Q);
  }, Jt.flushSync = function(U) {
    var T = D.T, Q = s.p;
    try {
      if (D.T = null, s.p = 2, U) return U();
    } finally {
      D.T = T, s.p = Q, s.d.f();
    }
  }, Jt.preconnect = function(U, T) {
    typeof U == "string" && (T ? (T = T.crossOrigin, T = typeof T == "string" ? T === "use-credentials" ? T : "" : void 0) : T = null, s.d.C(U, T));
  }, Jt.prefetchDNS = function(U) {
    typeof U == "string" && s.d.D(U);
  }, Jt.preinit = function(U, T) {
    if (typeof U == "string" && T && typeof T.as == "string") {
      var Q = T.as, N = q(Q, T.crossOrigin), X = typeof T.integrity == "string" ? T.integrity : void 0, st = typeof T.fetchPriority == "string" ? T.fetchPriority : void 0;
      Q === "style" ? s.d.S(
        U,
        typeof T.precedence == "string" ? T.precedence : void 0,
        {
          crossOrigin: N,
          integrity: X,
          fetchPriority: st
        }
      ) : Q === "script" && s.d.X(U, {
        crossOrigin: N,
        integrity: X,
        fetchPriority: st,
        nonce: typeof T.nonce == "string" ? T.nonce : void 0
      });
    }
  }, Jt.preinitModule = function(U, T) {
    if (typeof U == "string")
      if (typeof T == "object" && T !== null) {
        if (T.as == null || T.as === "script") {
          var Q = q(
            T.as,
            T.crossOrigin
          );
          s.d.M(U, {
            crossOrigin: Q,
            integrity: typeof T.integrity == "string" ? T.integrity : void 0,
            nonce: typeof T.nonce == "string" ? T.nonce : void 0
          });
        }
      } else T == null && s.d.M(U);
  }, Jt.preload = function(U, T) {
    if (typeof U == "string" && typeof T == "object" && T !== null && typeof T.as == "string") {
      var Q = T.as, N = q(Q, T.crossOrigin);
      s.d.L(U, Q, {
        crossOrigin: N,
        integrity: typeof T.integrity == "string" ? T.integrity : void 0,
        nonce: typeof T.nonce == "string" ? T.nonce : void 0,
        type: typeof T.type == "string" ? T.type : void 0,
        fetchPriority: typeof T.fetchPriority == "string" ? T.fetchPriority : void 0,
        referrerPolicy: typeof T.referrerPolicy == "string" ? T.referrerPolicy : void 0,
        imageSrcSet: typeof T.imageSrcSet == "string" ? T.imageSrcSet : void 0,
        imageSizes: typeof T.imageSizes == "string" ? T.imageSizes : void 0,
        media: typeof T.media == "string" ? T.media : void 0
      });
    }
  }, Jt.preloadModule = function(U, T) {
    if (typeof U == "string")
      if (T) {
        var Q = q(T.as, T.crossOrigin);
        s.d.m(U, {
          as: typeof T.as == "string" && T.as !== "script" ? T.as : void 0,
          crossOrigin: Q,
          integrity: typeof T.integrity == "string" ? T.integrity : void 0
        });
      } else s.d.m(U);
  }, Jt.requestFormReset = function(U) {
    s.d.r(U);
  }, Jt.unstable_batchedUpdates = function(U, T) {
    return U(T);
  }, Jt.useFormState = function(U, T, Q) {
    return D.H.useFormState(U, T, Q);
  }, Jt.useFormStatus = function() {
    return D.H.useHostTransitionStatus();
  }, Jt.version = "19.2.9", Jt;
}
var Jr;
function Vm() {
  if (Jr) return _f.exports;
  Jr = 1;
  function f() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(f);
      } catch (y) {
        console.error(y);
      }
  }
  return f(), _f.exports = Lm(), _f.exports;
}
var wr;
function Km() {
  if (wr) return Eu;
  wr = 1;
  var f = Zm(), y = Hf(), p = Vm();
  function s(t) {
    var l = "https://react.dev/errors/" + t;
    if (1 < arguments.length) {
      l += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var e = 2; e < arguments.length; e++)
        l += "&args[]=" + encodeURIComponent(arguments[e]);
    }
    return "Minified React error #" + t + "; visit " + l + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function M(t) {
    return !(!t || t.nodeType !== 1 && t.nodeType !== 9 && t.nodeType !== 11);
  }
  function H(t) {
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
  function q(t) {
    if (t.tag === 31) {
      var l = t.memoizedState;
      if (l === null && (t = t.alternate, t !== null && (l = t.memoizedState)), l !== null) return l.dehydrated;
    }
    return null;
  }
  function U(t) {
    if (H(t) !== t)
      throw Error(s(188));
  }
  function T(t) {
    var l = t.alternate;
    if (!l) {
      if (l = H(t), l === null) throw Error(s(188));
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
          if (n === e) return U(u), t;
          if (n === a) return U(u), l;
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
  function Q(t) {
    var l = t.tag;
    if (l === 5 || l === 26 || l === 27 || l === 6) return t;
    for (t = t.child; t !== null; ) {
      if (l = Q(t), l !== null) return l;
      t = t.sibling;
    }
    return null;
  }
  var N = Object.assign, X = /* @__PURE__ */ Symbol.for("react.element"), st = /* @__PURE__ */ Symbol.for("react.transitional.element"), ct = /* @__PURE__ */ Symbol.for("react.portal"), V = /* @__PURE__ */ Symbol.for("react.fragment"), Et = /* @__PURE__ */ Symbol.for("react.strict_mode"), zt = /* @__PURE__ */ Symbol.for("react.profiler"), Yt = /* @__PURE__ */ Symbol.for("react.consumer"), ot = /* @__PURE__ */ Symbol.for("react.context"), $ = /* @__PURE__ */ Symbol.for("react.forward_ref"), bt = /* @__PURE__ */ Symbol.for("react.suspense"), F = /* @__PURE__ */ Symbol.for("react.suspense_list"), x = /* @__PURE__ */ Symbol.for("react.memo"), rt = /* @__PURE__ */ Symbol.for("react.lazy"), Vt = /* @__PURE__ */ Symbol.for("react.activity"), Ml = /* @__PURE__ */ Symbol.for("react.memo_cache_sentinel"), yl = Symbol.iterator;
  function Kt(t) {
    return t === null || typeof t != "object" ? null : (t = yl && t[yl] || t["@@iterator"], typeof t == "function" ? t : null);
  }
  var Bl = /* @__PURE__ */ Symbol.for("react.client.reference");
  function ml(t) {
    if (t == null) return null;
    if (typeof t == "function")
      return t.$$typeof === Bl ? null : t.displayName || t.name || null;
    if (typeof t == "string") return t;
    switch (t) {
      case V:
        return "Fragment";
      case zt:
        return "Profiler";
      case Et:
        return "StrictMode";
      case bt:
        return "Suspense";
      case F:
        return "SuspenseList";
      case Vt:
        return "Activity";
    }
    if (typeof t == "object")
      switch (t.$$typeof) {
        case ct:
          return "Portal";
        case ot:
          return t.displayName || "Context";
        case Yt:
          return (t._context.displayName || "Context") + ".Consumer";
        case $:
          var l = t.render;
          return t = t.displayName, t || (t = l.displayName || l.name || "", t = t !== "" ? "ForwardRef(" + t + ")" : "ForwardRef"), t;
        case x:
          return l = t.displayName || null, l !== null ? l : ml(t.type) || "Memo";
        case rt:
          l = t._payload, t = t._init;
          try {
            return ml(t(l));
          } catch {
          }
      }
    return null;
  }
  var el = Array.isArray, m = y.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, O = p.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, G = {
    pending: !1,
    data: null,
    method: null,
    action: null
  }, I = [], ut = -1;
  function d(t) {
    return { current: t };
  }
  function E(t) {
    0 > ut || (t.current = I[ut], I[ut] = null, ut--);
  }
  function j(t, l) {
    ut++, I[ut] = t.current, t.current = l;
  }
  var C = d(null), K = d(null), W = d(null), dt = d(null);
  function wt(t, l) {
    switch (j(W, l), j(K, t), j(C, null), l.nodeType) {
      case 9:
      case 11:
        t = (t = l.documentElement) && (t = t.namespaceURI) ? fr(t) : 0;
        break;
      default:
        if (t = l.tagName, l = l.namespaceURI)
          l = fr(l), t = sr(l, t);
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
    E(C), j(C, t);
  }
  function Ot() {
    E(C), E(K), E(W);
  }
  function Ua(t) {
    t.memoizedState !== null && j(dt, t);
    var l = C.current, e = sr(l, t.type);
    l !== e && (j(K, t), j(C, e));
  }
  function Mu(t) {
    K.current === t && (E(C), E(K)), dt.current === t && (E(dt), bu._currentValue = G);
  }
  var li, qf;
  function Me(t) {
    if (li === void 0)
      try {
        throw Error();
      } catch (e) {
        var l = e.stack.trim().match(/\n( *(at )?)/);
        li = l && l[1] || "", qf = -1 < e.stack.indexOf(`
    at`) ? " (<anonymous>)" : -1 < e.stack.indexOf("@") ? "@unknown:0:0" : "";
      }
    return `
` + li + t + qf;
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
              var _ = function() {
                throw Error();
              };
              if (Object.defineProperty(_.prototype, "props", {
                set: function() {
                  throw Error();
                }
              }), typeof Reflect == "object" && Reflect.construct) {
                try {
                  Reflect.construct(_, []);
                } catch (b) {
                  var S = b;
                }
                Reflect.construct(t, [], _);
              } else {
                try {
                  _.call();
                } catch (b) {
                  S = b;
                }
                t.call(_.prototype);
              }
            } else {
              try {
                throw Error();
              } catch (b) {
                S = b;
              }
              (_ = t()) && typeof _.catch == "function" && _.catch(function() {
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
                  var z = `
` + o[a].replace(" at new ", " at ");
                  return t.displayName && z.includes("<anonymous>") && (z = z.replace("<anonymous>", t.displayName)), z;
                }
              while (1 <= a && 0 <= u);
            break;
          }
      }
    } finally {
      ei = !1, Error.prepareStackTrace = e;
    }
    return (e = t ? t.displayName || t.name : "") ? Me(e) : "";
  }
  function my(t, l) {
    switch (t.tag) {
      case 26:
      case 27:
      case 5:
        return Me(t.type);
      case 16:
        return Me("Lazy");
      case 13:
        return t.child !== l && l !== null ? Me("Suspense Fallback") : Me("Suspense");
      case 19:
        return Me("SuspenseList");
      case 0:
      case 15:
        return ai(t.type, !1);
      case 11:
        return ai(t.type.render, !1);
      case 1:
        return ai(t.type, !0);
      case 31:
        return Me("Activity");
      default:
        return "";
    }
  }
  function Yf(t) {
    try {
      var l = "", e = null;
      do
        l += my(t, e), e = t, t = t.return;
      while (t);
      return l;
    } catch (a) {
      return `
Error generating stack: ` + a.message + `
` + a.stack;
    }
  }
  var ui = Object.prototype.hasOwnProperty, ni = f.unstable_scheduleCallback, ii = f.unstable_cancelCallback, hy = f.unstable_shouldYield, vy = f.unstable_requestPaint, al = f.unstable_now, gy = f.unstable_getCurrentPriorityLevel, Qf = f.unstable_ImmediatePriority, Gf = f.unstable_UserBlockingPriority, Ou = f.unstable_NormalPriority, Sy = f.unstable_LowPriority, Xf = f.unstable_IdlePriority, by = f.log, py = f.unstable_setDisableYieldValue, Ra = null, ul = null;
  function le(t) {
    if (typeof by == "function" && py(t), ul && typeof ul.setStrictMode == "function")
      try {
        ul.setStrictMode(Ra, t);
      } catch {
      }
  }
  var nl = Math.clz32 ? Math.clz32 : Ay, Ty = Math.log, zy = Math.LN2;
  function Ay(t) {
    return t >>>= 0, t === 0 ? 32 : 31 - (Ty(t) / zy | 0) | 0;
  }
  var Du = 256, xu = 262144, Uu = 4194304;
  function Oe(t) {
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
  function Ru(t, l, e) {
    var a = t.pendingLanes;
    if (a === 0) return 0;
    var u = 0, n = t.suspendedLanes, i = t.pingedLanes;
    t = t.warmLanes;
    var c = a & 134217727;
    return c !== 0 ? (a = c & ~n, a !== 0 ? u = Oe(a) : (i &= c, i !== 0 ? u = Oe(i) : e || (e = c & ~t, e !== 0 && (u = Oe(e))))) : (c = a & ~n, c !== 0 ? u = Oe(c) : i !== 0 ? u = Oe(i) : e || (e = a & ~t, e !== 0 && (u = Oe(e)))), u === 0 ? 0 : l !== 0 && l !== u && (l & n) === 0 && (n = u & -u, e = l & -l, n >= e || n === 32 && (e & 4194048) !== 0) ? l : u;
  }
  function Na(t, l) {
    return (t.pendingLanes & ~(t.suspendedLanes & ~t.pingedLanes) & l) === 0;
  }
  function Ey(t, l) {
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
  function Zf() {
    var t = Uu;
    return Uu <<= 1, (Uu & 62914560) === 0 && (Uu = 4194304), t;
  }
  function ci(t) {
    for (var l = [], e = 0; 31 > e; e++) l.push(t);
    return l;
  }
  function ja(t, l) {
    t.pendingLanes |= l, l !== 268435456 && (t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0);
  }
  function _y(t, l, e, a, u, n) {
    var i = t.pendingLanes;
    t.pendingLanes = e, t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0, t.expiredLanes &= e, t.entangledLanes &= e, t.errorRecoveryDisabledLanes &= e, t.shellSuspendCounter = 0;
    var c = t.entanglements, o = t.expirationTimes, g = t.hiddenUpdates;
    for (e = i & ~e; 0 < e; ) {
      var z = 31 - nl(e), _ = 1 << z;
      c[z] = 0, o[z] = -1;
      var S = g[z];
      if (S !== null)
        for (g[z] = null, z = 0; z < S.length; z++) {
          var b = S[z];
          b !== null && (b.lane &= -536870913);
        }
      e &= ~_;
    }
    a !== 0 && Lf(t, a, 0), n !== 0 && u === 0 && t.tag !== 0 && (t.suspendedLanes |= n & ~(i & ~l));
  }
  function Lf(t, l, e) {
    t.pendingLanes |= l, t.suspendedLanes &= ~l;
    var a = 31 - nl(l);
    t.entangledLanes |= l, t.entanglements[a] = t.entanglements[a] | 1073741824 | e & 261930;
  }
  function Vf(t, l) {
    var e = t.entangledLanes |= l;
    for (t = t.entanglements; e; ) {
      var a = 31 - nl(e), u = 1 << a;
      u & l | t[a] & l && (t[a] |= l), e &= ~u;
    }
  }
  function Kf(t, l) {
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
  function Jf() {
    var t = O.p;
    return t !== 0 ? t : (t = window.event, t === void 0 ? 32 : Nr(t.type));
  }
  function wf(t, l) {
    var e = O.p;
    try {
      return O.p = t, l();
    } finally {
      O.p = e;
    }
  }
  var ee = Math.random().toString(36).slice(2), Qt = "__reactFiber$" + ee, Wt = "__reactProps$" + ee, Ke = "__reactContainer$" + ee, oi = "__reactEvents$" + ee, My = "__reactListeners$" + ee, Oy = "__reactHandles$" + ee, $f = "__reactResources$" + ee, Ha = "__reactMarker$" + ee;
  function di(t) {
    delete t[Qt], delete t[Wt], delete t[oi], delete t[My], delete t[Oy];
  }
  function Je(t) {
    var l = t[Qt];
    if (l) return l;
    for (var e = t.parentNode; e; ) {
      if (l = e[Ke] || e[Qt]) {
        if (e = l.alternate, l.child !== null || e !== null && e.child !== null)
          for (t = vr(t); t !== null; ) {
            if (e = t[Qt]) return e;
            t = vr(t);
          }
        return l;
      }
      t = e, e = t.parentNode;
    }
    return null;
  }
  function we(t) {
    if (t = t[Qt] || t[Ke]) {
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
  function $e(t) {
    var l = t[$f];
    return l || (l = t[$f] = { hoistableStyles: /* @__PURE__ */ new Map(), hoistableScripts: /* @__PURE__ */ new Map() }), l;
  }
  function Bt(t) {
    t[Ha] = !0;
  }
  var Wf = /* @__PURE__ */ new Set(), kf = {};
  function De(t, l) {
    We(t, l), We(t + "Capture", l);
  }
  function We(t, l) {
    for (kf[t] = l, t = 0; t < l.length; t++)
      Wf.add(l[t]);
  }
  var Dy = RegExp(
    "^[:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD][:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD\\-.0-9\\u00B7\\u0300-\\u036F\\u203F-\\u2040]*$"
  ), Ff = {}, If = {};
  function xy(t) {
    return ui.call(If, t) ? !0 : ui.call(Ff, t) ? !1 : Dy.test(t) ? If[t] = !0 : (Ff[t] = !0, !1);
  }
  function Nu(t, l, e) {
    if (xy(l))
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
  function ql(t, l, e, a) {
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
  function hl(t) {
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
  function Pf(t) {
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
  function ri(t) {
    if (!t._valueTracker) {
      var l = Pf(t) ? "checked" : "value";
      t._valueTracker = Uy(
        t,
        l,
        "" + t[l]
      );
    }
  }
  function ts(t) {
    if (!t) return !1;
    var l = t._valueTracker;
    if (!l) return !0;
    var e = l.getValue(), a = "";
    return t && (a = Pf(t) ? t.checked ? "true" : "false" : t.value), t = a, t !== e ? (l.setValue(t), !0) : !1;
  }
  function Hu(t) {
    if (t = t || (typeof document < "u" ? document : void 0), typeof t > "u") return null;
    try {
      return t.activeElement || t.body;
    } catch {
      return t.body;
    }
  }
  var Ry = /[\n"\\]/g;
  function vl(t) {
    return t.replace(
      Ry,
      function(l) {
        return "\\" + l.charCodeAt(0).toString(16) + " ";
      }
    );
  }
  function yi(t, l, e, a, u, n, i, c) {
    t.name = "", i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" ? t.type = i : t.removeAttribute("type"), l != null ? i === "number" ? (l === 0 && t.value === "" || t.value != l) && (t.value = "" + hl(l)) : t.value !== "" + hl(l) && (t.value = "" + hl(l)) : i !== "submit" && i !== "reset" || t.removeAttribute("value"), l != null ? mi(t, i, hl(l)) : e != null ? mi(t, i, hl(e)) : a != null && t.removeAttribute("value"), u == null && n != null && (t.defaultChecked = !!n), u != null && (t.checked = u && typeof u != "function" && typeof u != "symbol"), c != null && typeof c != "function" && typeof c != "symbol" && typeof c != "boolean" ? t.name = "" + hl(c) : t.removeAttribute("name");
  }
  function ls(t, l, e, a, u, n, i, c) {
    if (n != null && typeof n != "function" && typeof n != "symbol" && typeof n != "boolean" && (t.type = n), l != null || e != null) {
      if (!(n !== "submit" && n !== "reset" || l != null)) {
        ri(t);
        return;
      }
      e = e != null ? "" + hl(e) : "", l = l != null ? "" + hl(l) : e, c || l === t.value || (t.value = l), t.defaultValue = l;
    }
    a = a ?? u, a = typeof a != "function" && typeof a != "symbol" && !!a, t.checked = c ? t.checked : !!a, t.defaultChecked = !!a, i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" && (t.name = i), ri(t);
  }
  function mi(t, l, e) {
    l === "number" && Hu(t.ownerDocument) === t || t.defaultValue === "" + e || (t.defaultValue = "" + e);
  }
  function ke(t, l, e, a) {
    if (t = t.options, l) {
      l = {};
      for (var u = 0; u < e.length; u++)
        l["$" + e[u]] = !0;
      for (e = 0; e < t.length; e++)
        u = l.hasOwnProperty("$" + t[e].value), t[e].selected !== u && (t[e].selected = u), u && a && (t[e].defaultSelected = !0);
    } else {
      for (e = "" + hl(e), l = null, u = 0; u < t.length; u++) {
        if (t[u].value === e) {
          t[u].selected = !0, a && (t[u].defaultSelected = !0);
          return;
        }
        l !== null || t[u].disabled || (l = t[u]);
      }
      l !== null && (l.selected = !0);
    }
  }
  function es(t, l, e) {
    if (l != null && (l = "" + hl(l), l !== t.value && (t.value = l), e == null)) {
      t.defaultValue !== l && (t.defaultValue = l);
      return;
    }
    t.defaultValue = e != null ? "" + hl(e) : "";
  }
  function as(t, l, e, a) {
    if (l == null) {
      if (a != null) {
        if (e != null) throw Error(s(92));
        if (el(a)) {
          if (1 < a.length) throw Error(s(93));
          a = a[0];
        }
        e = a;
      }
      e == null && (e = ""), l = e;
    }
    e = hl(l), t.defaultValue = e, a = t.textContent, a === e && a !== "" && a !== null && (t.value = a), ri(t);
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
  var Ny = new Set(
    "animationIterationCount aspectRatio borderImageOutset borderImageSlice borderImageWidth boxFlex boxFlexGroup boxOrdinalGroup columnCount columns flex flexGrow flexPositive flexShrink flexNegative flexOrder gridArea gridRow gridRowEnd gridRowSpan gridRowStart gridColumn gridColumnEnd gridColumnSpan gridColumnStart fontWeight lineClamp lineHeight opacity order orphans scale tabSize widows zIndex zoom fillOpacity floodOpacity stopOpacity strokeDasharray strokeDashoffset strokeMiterlimit strokeOpacity strokeWidth MozAnimationIterationCount MozBoxFlex MozBoxFlexGroup MozLineClamp msAnimationIterationCount msFlex msZoom msFlexGrow msFlexNegative msFlexOrder msFlexPositive msFlexShrink msGridColumn msGridColumnSpan msGridRow msGridRowSpan WebkitAnimationIterationCount WebkitBoxFlex WebKitBoxFlexGroup WebkitBoxOrdinalGroup WebkitColumnCount WebkitColumns WebkitFlex WebkitFlexGrow WebkitFlexPositive WebkitFlexShrink WebkitLineClamp".split(
      " "
    )
  );
  function us(t, l, e) {
    var a = l.indexOf("--") === 0;
    e == null || typeof e == "boolean" || e === "" ? a ? t.setProperty(l, "") : l === "float" ? t.cssFloat = "" : t[l] = "" : a ? t.setProperty(l, e) : typeof e != "number" || e === 0 || Ny.has(l) ? l === "float" ? t.cssFloat = e : t[l] = ("" + e).trim() : t[l] = e + "px";
  }
  function ns(t, l, e) {
    if (l != null && typeof l != "object")
      throw Error(s(62));
    if (t = t.style, e != null) {
      for (var a in e)
        !e.hasOwnProperty(a) || l != null && l.hasOwnProperty(a) || (a.indexOf("--") === 0 ? t.setProperty(a, "") : a === "float" ? t.cssFloat = "" : t[a] = "");
      for (var u in l)
        a = l[u], l.hasOwnProperty(u) && e[u] !== a && us(t, u, a);
    } else
      for (var n in l)
        l.hasOwnProperty(n) && us(t, n, l[n]);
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
  ]), Hy = /^[\u0000-\u001F ]*j[\r\n\t]*a[\r\n\t]*v[\r\n\t]*a[\r\n\t]*s[\r\n\t]*c[\r\n\t]*r[\r\n\t]*i[\r\n\t]*p[\r\n\t]*t[\r\n\t]*:/i;
  function Cu(t) {
    return Hy.test("" + t) ? "javascript:throw new Error('React has blocked a javascript: URL as a security precaution.')" : t;
  }
  function Yl() {
  }
  var vi = null;
  function gi(t) {
    return t = t.target || t.srcElement || window, t.correspondingUseElement && (t = t.correspondingUseElement), t.nodeType === 3 ? t.parentNode : t;
  }
  var Ie = null, Pe = null;
  function is(t) {
    var l = we(t);
    if (l && (t = l.stateNode)) {
      var e = t[Wt] || null;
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
              'input[name="' + vl(
                "" + l
              ) + '"][type="radio"]'
            ), l = 0; l < e.length; l++) {
              var a = e[l];
              if (a !== t && a.form === t.form) {
                var u = a[Wt] || null;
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
              a = e[l], a.form === t.form && ts(a);
          }
          break t;
        case "textarea":
          es(t, e.value, e.defaultValue);
          break t;
        case "select":
          l = e.value, l != null && ke(t, !!e.multiple, l, !1);
      }
    }
  }
  var Si = !1;
  function cs(t, l, e) {
    if (Si) return t(l, e);
    Si = !0;
    try {
      var a = t(l);
      return a;
    } finally {
      if (Si = !1, (Ie !== null || Pe !== null) && (An(), Ie && (l = Ie, t = Pe, Pe = Ie = null, is(l), t)))
        for (l = 0; l < t.length; l++) is(t[l]);
    }
  }
  function Ba(t, l) {
    var e = t.stateNode;
    if (e === null) return null;
    var a = e[Wt] || null;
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
  var Ql = !(typeof window > "u" || typeof window.document > "u" || typeof window.document.createElement > "u"), bi = !1;
  if (Ql)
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
  function fs() {
    if (Bu) return Bu;
    var t, l = pi, e = l.length, a, u = "value" in ae ? ae.value : ae.textContent, n = u.length;
    for (t = 0; t < e && l[t] === u[t]; t++) ;
    var i = e - t;
    for (a = 1; a <= i && l[e - a] === u[n - a]; a++) ;
    return Bu = u.slice(t, 1 < a ? 1 - a : void 0);
  }
  function qu(t) {
    var l = t.keyCode;
    return "charCode" in t ? (t = t.charCode, t === 0 && l === 13 && (t = 13)) : t = l, t === 10 && (t = 13), 32 <= t || t === 13 ? t : 0;
  }
  function Yu() {
    return !0;
  }
  function ss() {
    return !1;
  }
  function kt(t) {
    function l(e, a, u, n, i) {
      this._reactName = e, this._targetInst = u, this.type = a, this.nativeEvent = n, this.target = i, this.currentTarget = null;
      for (var c in t)
        t.hasOwnProperty(c) && (e = t[c], this[c] = e ? e(n) : n[c]);
      return this.isDefaultPrevented = (n.defaultPrevented != null ? n.defaultPrevented : n.returnValue === !1) ? Yu : ss, this.isPropagationStopped = ss, this;
    }
    return N(l.prototype, {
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
    }), l;
  }
  var xe = {
    eventPhase: 0,
    bubbles: 0,
    cancelable: 0,
    timeStamp: function(t) {
      return t.timeStamp || Date.now();
    },
    defaultPrevented: 0,
    isTrusted: 0
  }, Qu = kt(xe), Ya = N({}, xe, { view: 0, detail: 0 }), Cy = kt(Ya), Ti, zi, Qa, Gu = N({}, Ya, {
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
      return "movementX" in t ? t.movementX : (t !== Qa && (Qa && t.type === "mousemove" ? (Ti = t.screenX - Qa.screenX, zi = t.screenY - Qa.screenY) : zi = Ti = 0, Qa = t), Ti);
    },
    movementY: function(t) {
      return "movementY" in t ? t.movementY : zi;
    }
  }), os = kt(Gu), By = N({}, Gu, { dataTransfer: 0 }), qy = kt(By), Yy = N({}, Ya, { relatedTarget: 0 }), Ai = kt(Yy), Qy = N({}, xe, {
    animationName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), Gy = kt(Qy), Xy = N({}, xe, {
    clipboardData: function(t) {
      return "clipboardData" in t ? t.clipboardData : window.clipboardData;
    }
  }), Zy = kt(Xy), Ly = N({}, xe, { data: 0 }), ds = kt(Ly), Vy = {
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
  }, Ky = {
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
  }, Jy = {
    Alt: "altKey",
    Control: "ctrlKey",
    Meta: "metaKey",
    Shift: "shiftKey"
  };
  function wy(t) {
    var l = this.nativeEvent;
    return l.getModifierState ? l.getModifierState(t) : (t = Jy[t]) ? !!l[t] : !1;
  }
  function Ei() {
    return wy;
  }
  var $y = N({}, Ya, {
    key: function(t) {
      if (t.key) {
        var l = Vy[t.key] || t.key;
        if (l !== "Unidentified") return l;
      }
      return t.type === "keypress" ? (t = qu(t), t === 13 ? "Enter" : String.fromCharCode(t)) : t.type === "keydown" || t.type === "keyup" ? Ky[t.keyCode] || "Unidentified" : "";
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
      return t.type === "keypress" ? qu(t) : 0;
    },
    keyCode: function(t) {
      return t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    },
    which: function(t) {
      return t.type === "keypress" ? qu(t) : t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    }
  }), Wy = kt($y), ky = N({}, Gu, {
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
  }), rs = kt(ky), Fy = N({}, Ya, {
    touches: 0,
    targetTouches: 0,
    changedTouches: 0,
    altKey: 0,
    metaKey: 0,
    ctrlKey: 0,
    shiftKey: 0,
    getModifierState: Ei
  }), Iy = kt(Fy), Py = N({}, xe, {
    propertyName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), t0 = kt(Py), l0 = N({}, Gu, {
    deltaX: function(t) {
      return "deltaX" in t ? t.deltaX : "wheelDeltaX" in t ? -t.wheelDeltaX : 0;
    },
    deltaY: function(t) {
      return "deltaY" in t ? t.deltaY : "wheelDeltaY" in t ? -t.wheelDeltaY : "wheelDelta" in t ? -t.wheelDelta : 0;
    },
    deltaZ: 0,
    deltaMode: 0
  }), e0 = kt(l0), a0 = N({}, xe, {
    newState: 0,
    oldState: 0
  }), u0 = kt(a0), n0 = [9, 13, 27, 32], _i = Ql && "CompositionEvent" in window, Ga = null;
  Ql && "documentMode" in document && (Ga = document.documentMode);
  var i0 = Ql && "TextEvent" in window && !Ga, ys = Ql && (!_i || Ga && 8 < Ga && 11 >= Ga), ms = " ", hs = !1;
  function vs(t, l) {
    switch (t) {
      case "keyup":
        return n0.indexOf(l.keyCode) !== -1;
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
  function gs(t) {
    return t = t.detail, typeof t == "object" && "data" in t ? t.data : null;
  }
  var ta = !1;
  function c0(t, l) {
    switch (t) {
      case "compositionend":
        return gs(l);
      case "keypress":
        return l.which !== 32 ? null : (hs = !0, ms);
      case "textInput":
        return t = l.data, t === ms && hs ? null : t;
      default:
        return null;
    }
  }
  function f0(t, l) {
    if (ta)
      return t === "compositionend" || !_i && vs(t, l) ? (t = fs(), Bu = pi = ae = null, ta = !1, t) : null;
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
        return ys && l.locale !== "ko" ? null : l.data;
      default:
        return null;
    }
  }
  var s0 = {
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
  function Ss(t) {
    var l = t && t.nodeName && t.nodeName.toLowerCase();
    return l === "input" ? !!s0[t.type] : l === "textarea";
  }
  function bs(t, l, e, a) {
    Ie ? Pe ? Pe.push(a) : Pe = [a] : Ie = a, l = Un(l, "onChange"), 0 < l.length && (e = new Qu(
      "onChange",
      "change",
      null,
      e,
      a
    ), t.push({ event: e, listeners: l }));
  }
  var Xa = null, Za = null;
  function o0(t) {
    er(t, 0);
  }
  function Xu(t) {
    var l = Ca(t);
    if (ts(l)) return t;
  }
  function ps(t, l) {
    if (t === "change") return l;
  }
  var Ts = !1;
  if (Ql) {
    var Mi;
    if (Ql) {
      var Oi = "oninput" in document;
      if (!Oi) {
        var zs = document.createElement("div");
        zs.setAttribute("oninput", "return;"), Oi = typeof zs.oninput == "function";
      }
      Mi = Oi;
    } else Mi = !1;
    Ts = Mi && (!document.documentMode || 9 < document.documentMode);
  }
  function As() {
    Xa && (Xa.detachEvent("onpropertychange", Es), Za = Xa = null);
  }
  function Es(t) {
    if (t.propertyName === "value" && Xu(Za)) {
      var l = [];
      bs(
        l,
        Za,
        t,
        gi(t)
      ), cs(o0, l);
    }
  }
  function d0(t, l, e) {
    t === "focusin" ? (As(), Xa = l, Za = e, Xa.attachEvent("onpropertychange", Es)) : t === "focusout" && As();
  }
  function r0(t) {
    if (t === "selectionchange" || t === "keyup" || t === "keydown")
      return Xu(Za);
  }
  function y0(t, l) {
    if (t === "click") return Xu(l);
  }
  function m0(t, l) {
    if (t === "input" || t === "change")
      return Xu(l);
  }
  function h0(t, l) {
    return t === l && (t !== 0 || 1 / t === 1 / l) || t !== t && l !== l;
  }
  var il = typeof Object.is == "function" ? Object.is : h0;
  function La(t, l) {
    if (il(t, l)) return !0;
    if (typeof t != "object" || t === null || typeof l != "object" || l === null)
      return !1;
    var e = Object.keys(t), a = Object.keys(l);
    if (e.length !== a.length) return !1;
    for (a = 0; a < e.length; a++) {
      var u = e[a];
      if (!ui.call(l, u) || !il(t[u], l[u]))
        return !1;
    }
    return !0;
  }
  function _s(t) {
    for (; t && t.firstChild; ) t = t.firstChild;
    return t;
  }
  function Ms(t, l) {
    var e = _s(t);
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
      e = _s(e);
    }
  }
  function Os(t, l) {
    return t && l ? t === l ? !0 : t && t.nodeType === 3 ? !1 : l && l.nodeType === 3 ? Os(t, l.parentNode) : "contains" in t ? t.contains(l) : t.compareDocumentPosition ? !!(t.compareDocumentPosition(l) & 16) : !1 : !1;
  }
  function Ds(t) {
    t = t != null && t.ownerDocument != null && t.ownerDocument.defaultView != null ? t.ownerDocument.defaultView : window;
    for (var l = Hu(t.document); l instanceof t.HTMLIFrameElement; ) {
      try {
        var e = typeof l.contentWindow.location.href == "string";
      } catch {
        e = !1;
      }
      if (e) t = l.contentWindow;
      else break;
      l = Hu(t.document);
    }
    return l;
  }
  function Di(t) {
    var l = t && t.nodeName && t.nodeName.toLowerCase();
    return l && (l === "input" && (t.type === "text" || t.type === "search" || t.type === "tel" || t.type === "url" || t.type === "password") || l === "textarea" || t.contentEditable === "true");
  }
  var v0 = Ql && "documentMode" in document && 11 >= document.documentMode, la = null, xi = null, Va = null, Ui = !1;
  function xs(t, l, e) {
    var a = e.window === e ? e.document : e.nodeType === 9 ? e : e.ownerDocument;
    Ui || la == null || la !== Hu(a) || (a = la, "selectionStart" in a && Di(a) ? a = { start: a.selectionStart, end: a.selectionEnd } : (a = (a.ownerDocument && a.ownerDocument.defaultView || window).getSelection(), a = {
      anchorNode: a.anchorNode,
      anchorOffset: a.anchorOffset,
      focusNode: a.focusNode,
      focusOffset: a.focusOffset
    }), Va && La(Va, a) || (Va = a, a = Un(xi, "onSelect"), 0 < a.length && (l = new Qu(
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
  }, Ri = {}, Us = {};
  Ql && (Us = document.createElement("div").style, "AnimationEvent" in window || (delete ea.animationend.animation, delete ea.animationiteration.animation, delete ea.animationstart.animation), "TransitionEvent" in window || delete ea.transitionend.transition);
  function Re(t) {
    if (Ri[t]) return Ri[t];
    if (!ea[t]) return t;
    var l = ea[t], e;
    for (e in l)
      if (l.hasOwnProperty(e) && e in Us)
        return Ri[t] = l[e];
    return t;
  }
  var Rs = Re("animationend"), Ns = Re("animationiteration"), js = Re("animationstart"), g0 = Re("transitionrun"), S0 = Re("transitionstart"), b0 = Re("transitioncancel"), Hs = Re("transitionend"), Cs = /* @__PURE__ */ new Map(), Ni = "abort auxClick beforeToggle cancel canPlay canPlayThrough click close contextMenu copy cut drag dragEnd dragEnter dragExit dragLeave dragOver dragStart drop durationChange emptied encrypted ended error gotPointerCapture input invalid keyDown keyPress keyUp load loadedData loadedMetadata loadStart lostPointerCapture mouseDown mouseMove mouseOut mouseOver mouseUp paste pause play playing pointerCancel pointerDown pointerMove pointerOut pointerOver pointerUp progress rateChange reset resize seeked seeking stalled submit suspend timeUpdate touchCancel touchEnd touchStart volumeChange scroll toggle touchMove waiting wheel".split(
    " "
  );
  Ni.push("scrollEnd");
  function Ol(t, l) {
    Cs.set(t, l), De(l, [t]);
  }
  var Zu = typeof reportError == "function" ? reportError : function(t) {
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
  }, gl = [], aa = 0, ji = 0;
  function Lu() {
    for (var t = aa, l = ji = aa = 0; l < t; ) {
      var e = gl[l];
      gl[l++] = null;
      var a = gl[l];
      gl[l++] = null;
      var u = gl[l];
      gl[l++] = null;
      var n = gl[l];
      if (gl[l++] = null, a !== null && u !== null) {
        var i = a.pending;
        i === null ? u.next = u : (u.next = i.next, i.next = u), a.pending = u;
      }
      n !== 0 && Bs(e, u, n);
    }
  }
  function Vu(t, l, e, a) {
    gl[aa++] = t, gl[aa++] = l, gl[aa++] = e, gl[aa++] = a, ji |= a, t.lanes |= a, t = t.alternate, t !== null && (t.lanes |= a);
  }
  function Hi(t, l, e, a) {
    return Vu(t, l, e, a), Ku(t);
  }
  function Ne(t, l) {
    return Vu(t, null, null, l), Ku(t);
  }
  function Bs(t, l, e) {
    t.lanes |= e;
    var a = t.alternate;
    a !== null && (a.lanes |= e);
    for (var u = !1, n = t.return; n !== null; )
      n.childLanes |= e, a = n.alternate, a !== null && (a.childLanes |= e), n.tag === 22 && (t = n.stateNode, t === null || t._visibility & 1 || (u = !0)), t = n, n = n.return;
    return t.tag === 3 ? (n = t.stateNode, u && l !== null && (u = 31 - nl(e), t = n.hiddenUpdates, a = t[u], a === null ? t[u] = [l] : a.push(l), l.lane = e | 536870912), n) : null;
  }
  function Ku(t) {
    if (50 < ru)
      throw ru = 0, Lc = null, Error(s(185));
    for (var l = t.return; l !== null; )
      t = l, l = t.return;
    return t.tag === 3 ? t.stateNode : null;
  }
  var ua = {};
  function p0(t, l, e, a) {
    this.tag = t, this.key = e, this.sibling = this.child = this.return = this.stateNode = this.type = this.elementType = null, this.index = 0, this.refCleanup = this.ref = null, this.pendingProps = l, this.dependencies = this.memoizedState = this.updateQueue = this.memoizedProps = null, this.mode = a, this.subtreeFlags = this.flags = 0, this.deletions = null, this.childLanes = this.lanes = 0, this.alternate = null;
  }
  function cl(t, l, e, a) {
    return new p0(t, l, e, a);
  }
  function Ci(t) {
    return t = t.prototype, !(!t || !t.isReactComponent);
  }
  function Gl(t, l) {
    var e = t.alternate;
    return e === null ? (e = cl(
      t.tag,
      l,
      t.key,
      t.mode
    ), e.elementType = t.elementType, e.type = t.type, e.stateNode = t.stateNode, e.alternate = t, t.alternate = e) : (e.pendingProps = l, e.type = t.type, e.flags = 0, e.subtreeFlags = 0, e.deletions = null), e.flags = t.flags & 65011712, e.childLanes = t.childLanes, e.lanes = t.lanes, e.child = t.child, e.memoizedProps = t.memoizedProps, e.memoizedState = t.memoizedState, e.updateQueue = t.updateQueue, l = t.dependencies, e.dependencies = l === null ? null : { lanes: l.lanes, firstContext: l.firstContext }, e.sibling = t.sibling, e.index = t.index, e.ref = t.ref, e.refCleanup = t.refCleanup, e;
  }
  function qs(t, l) {
    t.flags &= 65011714;
    var e = t.alternate;
    return e === null ? (t.childLanes = 0, t.lanes = l, t.child = null, t.subtreeFlags = 0, t.memoizedProps = null, t.memoizedState = null, t.updateQueue = null, t.dependencies = null, t.stateNode = null) : (t.childLanes = e.childLanes, t.lanes = e.lanes, t.child = e.child, t.subtreeFlags = 0, t.deletions = null, t.memoizedProps = e.memoizedProps, t.memoizedState = e.memoizedState, t.updateQueue = e.updateQueue, t.type = e.type, l = e.dependencies, t.dependencies = l === null ? null : {
      lanes: l.lanes,
      firstContext: l.firstContext
    }), t;
  }
  function Ju(t, l, e, a, u, n) {
    var i = 0;
    if (a = t, typeof t == "function") Ci(t) && (i = 1);
    else if (typeof t == "string")
      i = _m(
        t,
        e,
        C.current
      ) ? 26 : t === "html" || t === "head" || t === "body" ? 27 : 5;
    else
      t: switch (t) {
        case Vt:
          return t = cl(31, e, l, u), t.elementType = Vt, t.lanes = n, t;
        case V:
          return je(e.children, u, n, l);
        case Et:
          i = 8, u |= 24;
          break;
        case zt:
          return t = cl(12, e, l, u | 2), t.elementType = zt, t.lanes = n, t;
        case bt:
          return t = cl(13, e, l, u), t.elementType = bt, t.lanes = n, t;
        case F:
          return t = cl(19, e, l, u), t.elementType = F, t.lanes = n, t;
        default:
          if (typeof t == "object" && t !== null)
            switch (t.$$typeof) {
              case ot:
                i = 10;
                break t;
              case Yt:
                i = 9;
                break t;
              case $:
                i = 11;
                break t;
              case x:
                i = 14;
                break t;
              case rt:
                i = 16, a = null;
                break t;
            }
          i = 29, e = Error(
            s(130, t === null ? "null" : typeof t, "")
          ), a = null;
      }
    return l = cl(i, e, l, u), l.elementType = t, l.type = a, l.lanes = n, l;
  }
  function je(t, l, e, a) {
    return t = cl(7, t, a, l), t.lanes = e, t;
  }
  function Bi(t, l, e) {
    return t = cl(6, t, null, l), t.lanes = e, t;
  }
  function Ys(t) {
    var l = cl(18, null, null, 0);
    return l.stateNode = t, l;
  }
  function qi(t, l, e) {
    return l = cl(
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
  var Qs = /* @__PURE__ */ new WeakMap();
  function Sl(t, l) {
    if (typeof t == "object" && t !== null) {
      var e = Qs.get(t);
      return e !== void 0 ? e : (l = {
        value: t,
        source: l,
        stack: Yf(l)
      }, Qs.set(t, l), l);
    }
    return {
      value: t,
      source: l,
      stack: Yf(l)
    };
  }
  var na = [], ia = 0, wu = null, Ka = 0, bl = [], pl = 0, ue = null, Ul = 1, Rl = "";
  function Xl(t, l) {
    na[ia++] = Ka, na[ia++] = wu, wu = t, Ka = l;
  }
  function Gs(t, l, e) {
    bl[pl++] = Ul, bl[pl++] = Rl, bl[pl++] = ue, ue = t;
    var a = Ul;
    t = Rl;
    var u = 32 - nl(a) - 1;
    a &= ~(1 << u), e += 1;
    var n = 32 - nl(l) + u;
    if (30 < n) {
      var i = u - u % 5;
      n = (a & (1 << i) - 1).toString(32), a >>= i, u -= i, Ul = 1 << 32 - nl(l) + u | e << u | a, Rl = n + t;
    } else
      Ul = 1 << n | e << u | a, Rl = t;
  }
  function Yi(t) {
    t.return !== null && (Xl(t, 1), Gs(t, 1, 0));
  }
  function Qi(t) {
    for (; t === wu; )
      wu = na[--ia], na[ia] = null, Ka = na[--ia], na[ia] = null;
    for (; t === ue; )
      ue = bl[--pl], bl[pl] = null, Rl = bl[--pl], bl[pl] = null, Ul = bl[--pl], bl[pl] = null;
  }
  function Xs(t, l) {
    bl[pl++] = Ul, bl[pl++] = Rl, bl[pl++] = ue, Ul = l.id, Rl = l.overflow, ue = t;
  }
  var Gt = null, pt = null, at = !1, ne = null, Tl = !1, Gi = Error(s(519));
  function ie(t) {
    var l = Error(
      s(
        418,
        1 < arguments.length && arguments[1] !== void 0 && arguments[1] ? "text" : "HTML",
        ""
      )
    );
    throw Ja(Sl(l, t)), Gi;
  }
  function Zs(t) {
    var l = t.stateNode, e = t.type, a = t.memoizedProps;
    switch (l[Qt] = t, l[Wt] = a, e) {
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
        tt("invalid", l), ls(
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
        tt("invalid", l), as(l, a.value, a.defaultValue, a.children);
    }
    e = a.children, typeof e != "string" && typeof e != "number" && typeof e != "bigint" || l.textContent === "" + e || a.suppressHydrationWarning === !0 || ir(l.textContent, e) ? (a.popover != null && (tt("beforetoggle", l), tt("toggle", l)), a.onScroll != null && tt("scroll", l), a.onScrollEnd != null && tt("scrollend", l), a.onClick != null && (l.onclick = Yl), l = !0) : l = !1, l || ie(t, !0);
  }
  function Ls(t) {
    for (Gt = t.return; Gt; )
      switch (Gt.tag) {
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
          Gt = Gt.return;
      }
  }
  function ca(t) {
    if (t !== Gt) return !1;
    if (!at) return Ls(t), at = !0, !1;
    var l = t.tag, e;
    if ((e = l !== 3 && l !== 27) && ((e = l === 5) && (e = t.type, e = !(e !== "form" && e !== "button") || uf(t.type, t.memoizedProps)), e = !e), e && pt && ie(t), Ls(t), l === 13) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(s(317));
      pt = hr(t);
    } else if (l === 31) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(s(317));
      pt = hr(t);
    } else
      l === 27 ? (l = pt, pe(t.type) ? (t = of, of = null, pt = t) : pt = l) : pt = Gt ? Al(t.stateNode.nextSibling) : null;
    return !0;
  }
  function He() {
    pt = Gt = null, at = !1;
  }
  function Xi() {
    var t = ne;
    return t !== null && (tl === null ? tl = t : tl.push.apply(
      tl,
      t
    ), ne = null), t;
  }
  function Ja(t) {
    ne === null ? ne = [t] : ne.push(t);
  }
  var Zi = d(null), Ce = null, Zl = null;
  function ce(t, l, e) {
    j(Zi, l._currentValue), l._currentValue = e;
  }
  function Ll(t) {
    t._currentValue = Zi.current, E(Zi);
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
  function fa(t, l, e, a) {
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
          il(u.pendingProps.value, i.value) || (t !== null ? t.push(c) : t = [c]);
        }
      } else if (u === dt.current) {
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
  function $u(t) {
    for (t = t.firstContext; t !== null; ) {
      if (!il(
        t.context._currentValue,
        t.memoizedValue
      ))
        return !0;
      t = t.next;
    }
    return !1;
  }
  function Be(t) {
    Ce = t, Zl = null, t = t.dependencies, t !== null && (t.firstContext = null);
  }
  function Xt(t) {
    return Vs(Ce, t);
  }
  function Wu(t, l) {
    return Ce === null && Be(t), Vs(t, l);
  }
  function Vs(t, l) {
    var e = l._currentValue;
    if (l = { context: l, memoizedValue: e, next: null }, Zl === null) {
      if (t === null) throw Error(s(308));
      Zl = l, t.dependencies = { lanes: 0, firstContext: l }, t.flags |= 524288;
    } else Zl = Zl.next = l;
    return e;
  }
  var T0 = typeof AbortController < "u" ? AbortController : function() {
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
  }, z0 = f.unstable_scheduleCallback, A0 = f.unstable_NormalPriority, Ut = {
    $$typeof: ot,
    Consumer: null,
    Provider: null,
    _currentValue: null,
    _currentValue2: null,
    _threadCount: 0
  };
  function Ki() {
    return {
      controller: new T0(),
      data: /* @__PURE__ */ new Map(),
      refCount: 0
    };
  }
  function wa(t) {
    t.refCount--, t.refCount === 0 && z0(A0, function() {
      t.controller.abort();
    });
  }
  var $a = null, Ji = 0, sa = 0, oa = null;
  function E0(t, l) {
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
    return Ji++, l.then(Ks, Ks), l;
  }
  function Ks() {
    if (--Ji === 0 && $a !== null) {
      oa !== null && (oa.status = "fulfilled");
      var t = $a;
      $a = null, sa = 0, oa = null;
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
  var Js = m.S;
  m.S = function(t, l) {
    Ud = al(), typeof l == "object" && l !== null && typeof l.then == "function" && E0(t, l), Js !== null && Js(t, l);
  };
  var qe = d(null);
  function wi() {
    var t = qe.current;
    return t !== null ? t : St.pooledCache;
  }
  function ku(t, l) {
    l === null ? j(qe, qe.current) : j(qe, l.pool);
  }
  function ws() {
    var t = wi();
    return t === null ? null : { parent: Ut._currentValue, pool: t };
  }
  var da = Error(s(460)), $i = Error(s(474)), Fu = Error(s(542)), Iu = { then: function() {
  } };
  function $s(t) {
    return t = t.status, t === "fulfilled" || t === "rejected";
  }
  function Ws(t, l, e) {
    switch (e = t[e], e === void 0 ? t.push(l) : e !== l && (l.then(Yl, Yl), l = e), l.status) {
      case "fulfilled":
        return l.value;
      case "rejected":
        throw t = l.reason, Fs(t), t;
      default:
        if (typeof l.status == "string") l.then(Yl, Yl);
        else {
          if (t = St, t !== null && 100 < t.shellSuspendCounter)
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
            throw t = l.reason, Fs(t), t;
        }
        throw Qe = l, da;
    }
  }
  function Ye(t) {
    try {
      var l = t._init;
      return l(t._payload);
    } catch (e) {
      throw e !== null && typeof e == "object" && typeof e.then == "function" ? (Qe = e, da) : e;
    }
  }
  var Qe = null;
  function ks() {
    if (Qe === null) throw Error(s(459));
    var t = Qe;
    return Qe = null, t;
  }
  function Fs(t) {
    if (t === da || t === Fu)
      throw Error(s(483));
  }
  var ra = null, Wa = 0;
  function Pu(t) {
    var l = Wa;
    return Wa += 1, ra === null && (ra = []), Ws(ra, t, l);
  }
  function ka(t, l) {
    l = l.props.ref, t.ref = l !== void 0 ? l : null;
  }
  function tn(t, l) {
    throw l.$$typeof === X ? Error(s(525)) : (t = Object.prototype.toString.call(l), Error(
      s(
        31,
        t === "[object Object]" ? "object with keys {" + Object.keys(l).join(", ") + "}" : t
      )
    ));
  }
  function Is(t) {
    function l(h, r) {
      if (t) {
        var v = h.deletions;
        v === null ? (h.deletions = [r], h.flags |= 16) : v.push(r);
      }
    }
    function e(h, r) {
      if (!t) return null;
      for (; r !== null; )
        l(h, r), r = r.sibling;
      return null;
    }
    function a(h) {
      for (var r = /* @__PURE__ */ new Map(); h !== null; )
        h.key !== null ? r.set(h.key, h) : r.set(h.index, h), h = h.sibling;
      return r;
    }
    function u(h, r) {
      return h = Gl(h, r), h.index = 0, h.sibling = null, h;
    }
    function n(h, r, v) {
      return h.index = v, t ? (v = h.alternate, v !== null ? (v = v.index, v < r ? (h.flags |= 67108866, r) : v) : (h.flags |= 67108866, r)) : (h.flags |= 1048576, r);
    }
    function i(h) {
      return t && h.alternate === null && (h.flags |= 67108866), h;
    }
    function c(h, r, v, A) {
      return r === null || r.tag !== 6 ? (r = Bi(v, h.mode, A), r.return = h, r) : (r = u(r, v), r.return = h, r);
    }
    function o(h, r, v, A) {
      var Z = v.type;
      return Z === V ? z(
        h,
        r,
        v.props.children,
        A,
        v.key
      ) : r !== null && (r.elementType === Z || typeof Z == "object" && Z !== null && Z.$$typeof === rt && Ye(Z) === r.type) ? (r = u(r, v.props), ka(r, v), r.return = h, r) : (r = Ju(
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
    function z(h, r, v, A, Z) {
      return r === null || r.tag !== 7 ? (r = je(
        v,
        h.mode,
        A,
        Z
      ), r.return = h, r) : (r = u(r, v), r.return = h, r);
    }
    function _(h, r, v) {
      if (typeof r == "string" && r !== "" || typeof r == "number" || typeof r == "bigint")
        return r = Bi(
          "" + r,
          h.mode,
          v
        ), r.return = h, r;
      if (typeof r == "object" && r !== null) {
        switch (r.$$typeof) {
          case st:
            return v = Ju(
              r.type,
              r.key,
              r.props,
              null,
              h.mode,
              v
            ), ka(v, r), v.return = h, v;
          case ct:
            return r = qi(
              r,
              h.mode,
              v
            ), r.return = h, r;
          case rt:
            return r = Ye(r), _(h, r, v);
        }
        if (el(r) || Kt(r))
          return r = je(
            r,
            h.mode,
            v,
            null
          ), r.return = h, r;
        if (typeof r.then == "function")
          return _(h, Pu(r), v);
        if (r.$$typeof === ot)
          return _(
            h,
            Wu(h, r),
            v
          );
        tn(h, r);
      }
      return null;
    }
    function S(h, r, v, A) {
      var Z = r !== null ? r.key : null;
      if (typeof v == "string" && v !== "" || typeof v == "number" || typeof v == "bigint")
        return Z !== null ? null : c(h, r, "" + v, A);
      if (typeof v == "object" && v !== null) {
        switch (v.$$typeof) {
          case st:
            return v.key === Z ? o(h, r, v, A) : null;
          case ct:
            return v.key === Z ? g(h, r, v, A) : null;
          case rt:
            return v = Ye(v), S(h, r, v, A);
        }
        if (el(v) || Kt(v))
          return Z !== null ? null : z(h, r, v, A, null);
        if (typeof v.then == "function")
          return S(
            h,
            r,
            Pu(v),
            A
          );
        if (v.$$typeof === ot)
          return S(
            h,
            r,
            Wu(h, v),
            A
          );
        tn(h, v);
      }
      return null;
    }
    function b(h, r, v, A, Z) {
      if (typeof A == "string" && A !== "" || typeof A == "number" || typeof A == "bigint")
        return h = h.get(v) || null, c(r, h, "" + A, Z);
      if (typeof A == "object" && A !== null) {
        switch (A.$$typeof) {
          case st:
            return h = h.get(
              A.key === null ? v : A.key
            ) || null, o(r, h, A, Z);
          case ct:
            return h = h.get(
              A.key === null ? v : A.key
            ) || null, g(r, h, A, Z);
          case rt:
            return A = Ye(A), b(
              h,
              r,
              v,
              A,
              Z
            );
        }
        if (el(A) || Kt(A))
          return h = h.get(v) || null, z(r, h, A, Z, null);
        if (typeof A.then == "function")
          return b(
            h,
            r,
            v,
            Pu(A),
            Z
          );
        if (A.$$typeof === ot)
          return b(
            h,
            r,
            v,
            Wu(r, A),
            Z
          );
        tn(r, A);
      }
      return null;
    }
    function B(h, r, v, A) {
      for (var Z = null, nt = null, Y = r, k = r = 0, et = null; Y !== null && k < v.length; k++) {
        Y.index > k ? (et = Y, Y = null) : et = Y.sibling;
        var it = S(
          h,
          Y,
          v[k],
          A
        );
        if (it === null) {
          Y === null && (Y = et);
          break;
        }
        t && Y && it.alternate === null && l(h, Y), r = n(it, r, k), nt === null ? Z = it : nt.sibling = it, nt = it, Y = et;
      }
      if (k === v.length)
        return e(h, Y), at && Xl(h, k), Z;
      if (Y === null) {
        for (; k < v.length; k++)
          Y = _(h, v[k], A), Y !== null && (r = n(
            Y,
            r,
            k
          ), nt === null ? Z = Y : nt.sibling = Y, nt = Y);
        return at && Xl(h, k), Z;
      }
      for (Y = a(Y); k < v.length; k++)
        et = b(
          Y,
          h,
          k,
          v[k],
          A
        ), et !== null && (t && et.alternate !== null && Y.delete(
          et.key === null ? k : et.key
        ), r = n(
          et,
          r,
          k
        ), nt === null ? Z = et : nt.sibling = et, nt = et);
      return t && Y.forEach(function(_e) {
        return l(h, _e);
      }), at && Xl(h, k), Z;
    }
    function L(h, r, v, A) {
      if (v == null) throw Error(s(151));
      for (var Z = null, nt = null, Y = r, k = r = 0, et = null, it = v.next(); Y !== null && !it.done; k++, it = v.next()) {
        Y.index > k ? (et = Y, Y = null) : et = Y.sibling;
        var _e = S(h, Y, it.value, A);
        if (_e === null) {
          Y === null && (Y = et);
          break;
        }
        t && Y && _e.alternate === null && l(h, Y), r = n(_e, r, k), nt === null ? Z = _e : nt.sibling = _e, nt = _e, Y = et;
      }
      if (it.done)
        return e(h, Y), at && Xl(h, k), Z;
      if (Y === null) {
        for (; !it.done; k++, it = v.next())
          it = _(h, it.value, A), it !== null && (r = n(it, r, k), nt === null ? Z = it : nt.sibling = it, nt = it);
        return at && Xl(h, k), Z;
      }
      for (Y = a(Y); !it.done; k++, it = v.next())
        it = b(Y, h, k, it.value, A), it !== null && (t && it.alternate !== null && Y.delete(it.key === null ? k : it.key), r = n(it, r, k), nt === null ? Z = it : nt.sibling = it, nt = it);
      return t && Y.forEach(function(Bm) {
        return l(h, Bm);
      }), at && Xl(h, k), Z;
    }
    function gt(h, r, v, A) {
      if (typeof v == "object" && v !== null && v.type === V && v.key === null && (v = v.props.children), typeof v == "object" && v !== null) {
        switch (v.$$typeof) {
          case st:
            t: {
              for (var Z = v.key; r !== null; ) {
                if (r.key === Z) {
                  if (Z = v.type, Z === V) {
                    if (r.tag === 7) {
                      e(
                        h,
                        r.sibling
                      ), A = u(
                        r,
                        v.props.children
                      ), A.return = h, h = A;
                      break t;
                    }
                  } else if (r.elementType === Z || typeof Z == "object" && Z !== null && Z.$$typeof === rt && Ye(Z) === r.type) {
                    e(
                      h,
                      r.sibling
                    ), A = u(r, v.props), ka(A, v), A.return = h, h = A;
                    break t;
                  }
                  e(h, r);
                  break;
                } else l(h, r);
                r = r.sibling;
              }
              v.type === V ? (A = je(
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
          case ct:
            t: {
              for (Z = v.key; r !== null; ) {
                if (r.key === Z)
                  if (r.tag === 4 && r.stateNode.containerInfo === v.containerInfo && r.stateNode.implementation === v.implementation) {
                    e(
                      h,
                      r.sibling
                    ), A = u(r, v.children || []), A.return = h, h = A;
                    break t;
                  } else {
                    e(h, r);
                    break;
                  }
                else l(h, r);
                r = r.sibling;
              }
              A = qi(v, h.mode, A), A.return = h, h = A;
            }
            return i(h);
          case rt:
            return v = Ye(v), gt(
              h,
              r,
              v,
              A
            );
        }
        if (el(v))
          return B(
            h,
            r,
            v,
            A
          );
        if (Kt(v)) {
          if (Z = Kt(v), typeof Z != "function") throw Error(s(150));
          return v = Z.call(v), L(
            h,
            r,
            v,
            A
          );
        }
        if (typeof v.then == "function")
          return gt(
            h,
            r,
            Pu(v),
            A
          );
        if (v.$$typeof === ot)
          return gt(
            h,
            r,
            Wu(h, v),
            A
          );
        tn(h, v);
      }
      return typeof v == "string" && v !== "" || typeof v == "number" || typeof v == "bigint" ? (v = "" + v, r !== null && r.tag === 6 ? (e(h, r.sibling), A = u(r, v), A.return = h, h = A) : (e(h, r), A = Bi(v, h.mode, A), A.return = h, h = A), i(h)) : e(h, r);
    }
    return function(h, r, v, A) {
      try {
        Wa = 0;
        var Z = gt(
          h,
          r,
          v,
          A
        );
        return ra = null, Z;
      } catch (Y) {
        if (Y === da || Y === Fu) throw Y;
        var nt = cl(29, Y, null, h.mode);
        return nt.lanes = A, nt.return = h, nt;
      }
    };
  }
  var Ge = Is(!0), Ps = Is(!1), fe = !1;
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
  function se(t) {
    return { lane: t, tag: 0, payload: null, callback: null, next: null };
  }
  function oe(t, l, e) {
    var a = t.updateQueue;
    if (a === null) return null;
    if (a = a.shared, (ft & 2) !== 0) {
      var u = a.pending;
      return u === null ? l.next = l : (l.next = u.next, u.next = l), a.pending = l, l = Ku(t), Bs(t, null, e), l;
    }
    return Vu(t, a, l, e), Ku(t);
  }
  function Fa(t, l, e) {
    if (l = l.updateQueue, l !== null && (l = l.shared, (e & 4194048) !== 0)) {
      var a = l.lanes;
      a &= t.pendingLanes, e |= a, l.lanes = e, Vf(t, e);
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
      var t = oa;
      if (t !== null) throw t;
    }
  }
  function Pa(t, l, e, a) {
    Ii = !1;
    var u = t.updateQueue;
    fe = !1;
    var n = u.firstBaseUpdate, i = u.lastBaseUpdate, c = u.shared.pending;
    if (c !== null) {
      u.shared.pending = null;
      var o = c, g = o.next;
      o.next = null, i === null ? n = g : i.next = g, i = o;
      var z = t.alternate;
      z !== null && (z = z.updateQueue, c = z.lastBaseUpdate, c !== i && (c === null ? z.firstBaseUpdate = g : c.next = g, z.lastBaseUpdate = o));
    }
    if (n !== null) {
      var _ = u.baseState;
      i = 0, z = g = o = null, c = n;
      do {
        var S = c.lane & -536870913, b = S !== c.lane;
        if (b ? (lt & S) === S : (a & S) === S) {
          S !== 0 && S === sa && (Ii = !0), z !== null && (z = z.next = {
            lane: 0,
            tag: c.tag,
            payload: c.payload,
            callback: null,
            next: null
          });
          t: {
            var B = t, L = c;
            S = l;
            var gt = e;
            switch (L.tag) {
              case 1:
                if (B = L.payload, typeof B == "function") {
                  _ = B.call(gt, _, S);
                  break t;
                }
                _ = B;
                break t;
              case 3:
                B.flags = B.flags & -65537 | 128;
              case 0:
                if (B = L.payload, S = typeof B == "function" ? B.call(gt, _, S) : B, S == null) break t;
                _ = N({}, _, S);
                break t;
              case 2:
                fe = !0;
            }
          }
          S = c.callback, S !== null && (t.flags |= 64, b && (t.flags |= 8192), b = u.callbacks, b === null ? u.callbacks = [S] : b.push(S));
        } else
          b = {
            lane: S,
            tag: c.tag,
            payload: c.payload,
            callback: c.callback,
            next: null
          }, z === null ? (g = z = b, o = _) : z = z.next = b, i |= S;
        if (c = c.next, c === null) {
          if (c = u.shared.pending, c === null)
            break;
          b = c, c = b.next, b.next = null, u.lastBaseUpdate = b, u.shared.pending = null;
        }
      } while (!0);
      z === null && (o = _), u.baseState = o, u.firstBaseUpdate = g, u.lastBaseUpdate = z, n === null && (u.shared.lanes = 0), he |= i, t.lanes = i, t.memoizedState = _;
    }
  }
  function to(t, l) {
    if (typeof t != "function")
      throw Error(s(191, t));
    t.call(l);
  }
  function lo(t, l) {
    var e = t.callbacks;
    if (e !== null)
      for (t.callbacks = null, t = 0; t < e.length; t++)
        to(e[t], l);
  }
  var ya = d(null), ln = d(0);
  function eo(t, l) {
    t = Il, j(ln, t), j(ya, l), Il = t | l.baseLanes;
  }
  function Pi() {
    j(ln, Il), j(ya, ya.current);
  }
  function tc() {
    Il = ln.current, E(ya), E(ln);
  }
  var fl = d(null), zl = null;
  function de(t) {
    var l = t.alternate;
    j(Dt, Dt.current & 1), j(fl, t), zl === null && (l === null || ya.current !== null || l.memoizedState !== null) && (zl = t);
  }
  function lc(t) {
    j(Dt, Dt.current), j(fl, t), zl === null && (zl = t);
  }
  function ao(t) {
    t.tag === 22 ? (j(Dt, Dt.current), j(fl, t), zl === null && (zl = t)) : re();
  }
  function re() {
    j(Dt, Dt.current), j(fl, fl.current);
  }
  function sl(t) {
    E(fl), zl === t && (zl = null), E(Dt);
  }
  var Dt = d(0);
  function en(t) {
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
  var Vl = 0, w = null, ht = null, Rt = null, an = !1, ma = !1, Xe = !1, un = 0, tu = 0, ha = null, M0 = 0;
  function _t() {
    throw Error(s(321));
  }
  function ec(t, l) {
    if (l === null) return !1;
    for (var e = 0; e < l.length && e < t.length; e++)
      if (!il(t[e], l[e])) return !1;
    return !0;
  }
  function ac(t, l, e, a, u, n) {
    return Vl = n, w = l, l.memoizedState = null, l.updateQueue = null, l.lanes = 0, m.H = t === null || t.memoizedState === null ? Xo : Sc, Xe = !1, n = e(a, u), Xe = !1, ma && (n = no(
      l,
      e,
      a,
      u
    )), uo(t), n;
  }
  function uo(t) {
    m.H = au;
    var l = ht !== null && ht.next !== null;
    if (Vl = 0, Rt = ht = w = null, an = !1, tu = 0, ha = null, l) throw Error(s(300));
    t === null || Nt || (t = t.dependencies, t !== null && $u(t) && (Nt = !0));
  }
  function no(t, l, e, a) {
    w = t;
    var u = 0;
    do {
      if (ma && (ha = null), tu = 0, ma = !1, 25 <= u) throw Error(s(301));
      if (u += 1, Rt = ht = null, t.updateQueue != null) {
        var n = t.updateQueue;
        n.lastEffect = null, n.events = null, n.stores = null, n.memoCache != null && (n.memoCache.index = 0);
      }
      m.H = Zo, n = l(e, a);
    } while (ma);
    return n;
  }
  function O0() {
    var t = m.H, l = t.useState()[0];
    return l = typeof l.then == "function" ? lu(l) : l, t = t.useState()[0], (ht !== null ? ht.memoizedState : null) !== t && (w.flags |= 1024), l;
  }
  function uc() {
    var t = un !== 0;
    return un = 0, t;
  }
  function nc(t, l, e) {
    l.updateQueue = t.updateQueue, l.flags &= -2053, t.lanes &= ~e;
  }
  function ic(t) {
    if (an) {
      for (t = t.memoizedState; t !== null; ) {
        var l = t.queue;
        l !== null && (l.pending = null), t = t.next;
      }
      an = !1;
    }
    Vl = 0, Rt = ht = w = null, ma = !1, tu = un = 0, ha = null;
  }
  function $t() {
    var t = {
      memoizedState: null,
      baseState: null,
      baseQueue: null,
      queue: null,
      next: null
    };
    return Rt === null ? w.memoizedState = Rt = t : Rt = Rt.next = t, Rt;
  }
  function xt() {
    if (ht === null) {
      var t = w.alternate;
      t = t !== null ? t.memoizedState : null;
    } else t = ht.next;
    var l = Rt === null ? w.memoizedState : Rt.next;
    if (l !== null)
      Rt = l, ht = t;
    else {
      if (t === null)
        throw w.alternate === null ? Error(s(467)) : Error(s(310));
      ht = t, t = {
        memoizedState: ht.memoizedState,
        baseState: ht.baseState,
        baseQueue: ht.baseQueue,
        queue: ht.queue,
        next: null
      }, Rt === null ? w.memoizedState = Rt = t : Rt = Rt.next = t;
    }
    return Rt;
  }
  function nn() {
    return { lastEffect: null, events: null, stores: null, memoCache: null };
  }
  function lu(t) {
    var l = tu;
    return tu += 1, ha === null && (ha = []), t = Ws(ha, t, l), l = w, (Rt === null ? l.memoizedState : Rt.next) === null && (l = l.alternate, m.H = l === null || l.memoizedState === null ? Xo : Sc), t;
  }
  function cn(t) {
    if (t !== null && typeof t == "object") {
      if (typeof t.then == "function") return lu(t);
      if (t.$$typeof === ot) return Xt(t);
    }
    throw Error(s(438, String(t)));
  }
  function cc(t) {
    var l = null, e = w.updateQueue;
    if (e !== null && (l = e.memoCache), l == null) {
      var a = w.alternate;
      a !== null && (a = a.updateQueue, a !== null && (a = a.memoCache, a != null && (l = {
        data: a.data.map(function(u) {
          return u.slice();
        }),
        index: 0
      })));
    }
    if (l == null && (l = { data: [], index: 0 }), e === null && (e = nn(), w.updateQueue = e), e.memoCache = l, e = l.data[l.index], e === void 0)
      for (e = l.data[l.index] = Array(t), a = 0; a < t; a++)
        e[a] = Ml;
    return l.index++, e;
  }
  function Kl(t, l) {
    return typeof l == "function" ? l(t) : l;
  }
  function fn(t) {
    var l = xt();
    return fc(l, ht, t);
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
      var c = i = null, o = null, g = l, z = !1;
      do {
        var _ = g.lane & -536870913;
        if (_ !== g.lane ? (lt & _) === _ : (Vl & _) === _) {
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
            }), _ === sa && (z = !0);
          else if ((Vl & S) === S) {
            g = g.next, S === sa && (z = !0);
            continue;
          } else
            _ = {
              lane: 0,
              revertLane: g.revertLane,
              gesture: null,
              action: g.action,
              hasEagerState: g.hasEagerState,
              eagerState: g.eagerState,
              next: null
            }, o === null ? (c = o = _, i = n) : o = o.next = _, w.lanes |= S, he |= S;
          _ = g.action, Xe && e(n, _), n = g.hasEagerState ? g.eagerState : e(n, _);
        } else
          S = {
            lane: _,
            revertLane: g.revertLane,
            gesture: g.gesture,
            action: g.action,
            hasEagerState: g.hasEagerState,
            eagerState: g.eagerState,
            next: null
          }, o === null ? (c = o = S, i = n) : o = o.next = S, w.lanes |= _, he |= _;
        g = g.next;
      } while (g !== null && g !== l);
      if (o === null ? i = n : o.next = c, !il(n, t.memoizedState) && (Nt = !0, z && (e = oa, e !== null)))
        throw e;
      t.memoizedState = n, t.baseState = i, t.baseQueue = o, a.lastRenderedState = n;
    }
    return u === null && (a.lanes = 0), [t.memoizedState, a.dispatch];
  }
  function sc(t) {
    var l = xt(), e = l.queue;
    if (e === null) throw Error(s(311));
    e.lastRenderedReducer = t;
    var a = e.dispatch, u = e.pending, n = l.memoizedState;
    if (u !== null) {
      e.pending = null;
      var i = u = u.next;
      do
        n = t(n, i.action), i = i.next;
      while (i !== u);
      il(n, l.memoizedState) || (Nt = !0), l.memoizedState = n, l.baseQueue === null && (l.baseState = n), e.lastRenderedState = n;
    }
    return [n, a];
  }
  function io(t, l, e) {
    var a = w, u = xt(), n = at;
    if (n) {
      if (e === void 0) throw Error(s(407));
      e = e();
    } else e = l();
    var i = !il(
      (ht || u).memoizedState,
      e
    );
    if (i && (u.memoizedState = e, Nt = !0), u = u.queue, rc(so.bind(null, a, u, t), [
      t
    ]), u.getSnapshot !== l || i || Rt !== null && Rt.memoizedState.tag & 1) {
      if (a.flags |= 2048, va(
        9,
        { destroy: void 0 },
        fo.bind(
          null,
          a,
          u,
          e,
          l
        ),
        null
      ), St === null) throw Error(s(349));
      n || (Vl & 127) !== 0 || co(a, l, e);
    }
    return e;
  }
  function co(t, l, e) {
    t.flags |= 16384, t = { getSnapshot: l, value: e }, l = w.updateQueue, l === null ? (l = nn(), w.updateQueue = l, l.stores = [t]) : (e = l.stores, e === null ? l.stores = [t] : e.push(t));
  }
  function fo(t, l, e, a) {
    l.value = e, l.getSnapshot = a, oo(l) && ro(t);
  }
  function so(t, l, e) {
    return e(function() {
      oo(l) && ro(t);
    });
  }
  function oo(t) {
    var l = t.getSnapshot;
    t = t.value;
    try {
      var e = l();
      return !il(t, e);
    } catch {
      return !0;
    }
  }
  function ro(t) {
    var l = Ne(t, 2);
    l !== null && ll(l, t, 2);
  }
  function oc(t) {
    var l = $t();
    if (typeof t == "function") {
      var e = t;
      if (t = e(), Xe) {
        le(!0);
        try {
          e();
        } finally {
          le(!1);
        }
      }
    }
    return l.memoizedState = l.baseState = t, l.queue = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: Kl,
      lastRenderedState: t
    }, l;
  }
  function yo(t, l, e, a) {
    return t.baseState = e, fc(
      t,
      ht,
      typeof a == "function" ? a : Kl
    );
  }
  function D0(t, l, e, a, u) {
    if (dn(t)) throw Error(s(485));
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
      m.T !== null ? e(!0) : n.isTransition = !1, a(n), e = l.pending, e === null ? (n.next = l.pending = n, mo(l, n)) : (n.next = e.next, l.pending = e.next = n);
    }
  }
  function mo(t, l) {
    var e = l.action, a = l.payload, u = t.state;
    if (l.isTransition) {
      var n = m.T, i = {};
      m.T = i;
      try {
        var c = e(u, a), o = m.S;
        o !== null && o(i, c), ho(t, l, c);
      } catch (g) {
        dc(t, l, g);
      } finally {
        n !== null && i.types !== null && (n.types = i.types), m.T = n;
      }
    } else
      try {
        n = e(u, a), ho(t, l, n);
      } catch (g) {
        dc(t, l, g);
      }
  }
  function ho(t, l, e) {
    e !== null && typeof e == "object" && typeof e.then == "function" ? e.then(
      function(a) {
        vo(t, l, a);
      },
      function(a) {
        return dc(t, l, a);
      }
    ) : vo(t, l, e);
  }
  function vo(t, l, e) {
    l.status = "fulfilled", l.value = e, go(l), t.state = e, l = t.pending, l !== null && (e = l.next, e === l ? t.pending = null : (e = e.next, l.next = e, mo(t, e)));
  }
  function dc(t, l, e) {
    var a = t.pending;
    if (t.pending = null, a !== null) {
      a = a.next;
      do
        l.status = "rejected", l.reason = e, go(l), l = l.next;
      while (l !== a);
    }
    t.action = null;
  }
  function go(t) {
    t = t.listeners;
    for (var l = 0; l < t.length; l++) (0, t[l])();
  }
  function So(t, l) {
    return l;
  }
  function bo(t, l) {
    if (at) {
      var e = St.formState;
      if (e !== null) {
        t: {
          var a = w;
          if (at) {
            if (pt) {
              l: {
                for (var u = pt, n = Tl; u.nodeType !== 8; ) {
                  if (!n) {
                    u = null;
                    break l;
                  }
                  if (u = Al(
                    u.nextSibling
                  ), u === null) {
                    u = null;
                    break l;
                  }
                }
                n = u.data, u = n === "F!" || n === "F" ? u : null;
              }
              if (u) {
                pt = Al(
                  u.nextSibling
                ), a = u.data === "F!";
                break t;
              }
            }
            ie(a);
          }
          a = !1;
        }
        a && (l = e[0]);
      }
    }
    return e = $t(), e.memoizedState = e.baseState = l, a = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: So,
      lastRenderedState: l
    }, e.queue = a, e = Yo.bind(
      null,
      w,
      a
    ), a.dispatch = e, a = oc(!1), n = gc.bind(
      null,
      w,
      !1,
      a.queue
    ), a = $t(), u = {
      state: l,
      dispatch: null,
      action: t,
      pending: null
    }, a.queue = u, e = D0.bind(
      null,
      w,
      u,
      n,
      e
    ), u.dispatch = e, a.memoizedState = t, [l, e, !1];
  }
  function po(t) {
    var l = xt();
    return To(l, ht, t);
  }
  function To(t, l, e) {
    if (l = fc(
      t,
      l,
      So
    )[0], t = fn(Kl)[0], typeof l == "object" && l !== null && typeof l.then == "function")
      try {
        var a = lu(l);
      } catch (i) {
        throw i === da ? Fu : i;
      }
    else a = l;
    l = xt();
    var u = l.queue, n = u.dispatch;
    return e !== l.memoizedState && (w.flags |= 2048, va(
      9,
      { destroy: void 0 },
      x0.bind(null, u, e),
      null
    )), [a, n, t];
  }
  function x0(t, l) {
    t.action = l;
  }
  function zo(t) {
    var l = xt(), e = ht;
    if (e !== null)
      return To(l, e, t);
    xt(), l = l.memoizedState, e = xt();
    var a = e.queue.dispatch;
    return e.memoizedState = t, [l, a, !1];
  }
  function va(t, l, e, a) {
    return t = { tag: t, create: e, deps: a, inst: l, next: null }, l = w.updateQueue, l === null && (l = nn(), w.updateQueue = l), e = l.lastEffect, e === null ? l.lastEffect = t.next = t : (a = e.next, e.next = t, t.next = a, l.lastEffect = t), t;
  }
  function Ao() {
    return xt().memoizedState;
  }
  function sn(t, l, e, a) {
    var u = $t();
    w.flags |= t, u.memoizedState = va(
      1 | l,
      { destroy: void 0 },
      e,
      a === void 0 ? null : a
    );
  }
  function on(t, l, e, a) {
    var u = xt();
    a = a === void 0 ? null : a;
    var n = u.memoizedState.inst;
    ht !== null && a !== null && ec(a, ht.memoizedState.deps) ? u.memoizedState = va(l, n, e, a) : (w.flags |= t, u.memoizedState = va(
      1 | l,
      n,
      e,
      a
    ));
  }
  function Eo(t, l) {
    sn(8390656, 8, t, l);
  }
  function rc(t, l) {
    on(2048, 8, t, l);
  }
  function U0(t) {
    w.flags |= 4;
    var l = w.updateQueue;
    if (l === null)
      l = nn(), w.updateQueue = l, l.events = [t];
    else {
      var e = l.events;
      e === null ? l.events = [t] : e.push(t);
    }
  }
  function _o(t) {
    var l = xt().memoizedState;
    return U0({ ref: l, nextImpl: t }), function() {
      if ((ft & 2) !== 0) throw Error(s(440));
      return l.impl.apply(void 0, arguments);
    };
  }
  function Mo(t, l) {
    return on(4, 2, t, l);
  }
  function Oo(t, l) {
    return on(4, 4, t, l);
  }
  function Do(t, l) {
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
  function xo(t, l, e) {
    e = e != null ? e.concat([t]) : null, on(4, 4, Do.bind(null, l, t), e);
  }
  function yc() {
  }
  function Uo(t, l) {
    var e = xt();
    l = l === void 0 ? null : l;
    var a = e.memoizedState;
    return l !== null && ec(l, a[1]) ? a[0] : (e.memoizedState = [t, l], t);
  }
  function Ro(t, l) {
    var e = xt();
    l = l === void 0 ? null : l;
    var a = e.memoizedState;
    if (l !== null && ec(l, a[1]))
      return a[0];
    if (a = t(), Xe) {
      le(!0);
      try {
        t();
      } finally {
        le(!1);
      }
    }
    return e.memoizedState = [a, l], a;
  }
  function mc(t, l, e) {
    return e === void 0 || (Vl & 1073741824) !== 0 && (lt & 261930) === 0 ? t.memoizedState = l : (t.memoizedState = e, t = Nd(), w.lanes |= t, he |= t, e);
  }
  function No(t, l, e, a) {
    return il(e, l) ? e : ya.current !== null ? (t = mc(t, e, a), il(t, l) || (Nt = !0), t) : (Vl & 42) === 0 || (Vl & 1073741824) !== 0 && (lt & 261930) === 0 ? (Nt = !0, t.memoizedState = e) : (t = Nd(), w.lanes |= t, he |= t, l);
  }
  function jo(t, l, e, a, u) {
    var n = O.p;
    O.p = n !== 0 && 8 > n ? n : 8;
    var i = m.T, c = {};
    m.T = c, gc(t, !1, l, e);
    try {
      var o = u(), g = m.S;
      if (g !== null && g(c, o), o !== null && typeof o == "object" && typeof o.then == "function") {
        var z = _0(
          o,
          a
        );
        eu(
          t,
          l,
          z,
          rl(t)
        );
      } else
        eu(
          t,
          l,
          a,
          rl(t)
        );
    } catch (_) {
      eu(
        t,
        l,
        { then: function() {
        }, status: "rejected", reason: _ },
        rl()
      );
    } finally {
      O.p = n, i !== null && c.types !== null && (i.types = c.types), m.T = i;
    }
  }
  function R0() {
  }
  function hc(t, l, e, a) {
    if (t.tag !== 5) throw Error(s(476));
    var u = Ho(t).queue;
    jo(
      t,
      u,
      l,
      G,
      e === null ? R0 : function() {
        return Co(t), e(a);
      }
    );
  }
  function Ho(t) {
    var l = t.memoizedState;
    if (l !== null) return l;
    l = {
      memoizedState: G,
      baseState: G,
      baseQueue: null,
      queue: {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: Kl,
        lastRenderedState: G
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
        lastRenderedReducer: Kl,
        lastRenderedState: e
      },
      next: null
    }, t.memoizedState = l, t = t.alternate, t !== null && (t.memoizedState = l), l;
  }
  function Co(t) {
    var l = Ho(t);
    l.next === null && (l = t.alternate.memoizedState), eu(
      t,
      l.next.queue,
      {},
      rl()
    );
  }
  function vc() {
    return Xt(bu);
  }
  function Bo() {
    return xt().memoizedState;
  }
  function qo() {
    return xt().memoizedState;
  }
  function N0(t) {
    for (var l = t.return; l !== null; ) {
      switch (l.tag) {
        case 24:
        case 3:
          var e = rl();
          t = se(e);
          var a = oe(l, t, e);
          a !== null && (ll(a, l, e), Fa(a, l, e)), l = { cache: Ki() }, t.payload = l;
          return;
      }
      l = l.return;
    }
  }
  function j0(t, l, e) {
    var a = rl();
    e = {
      lane: a,
      revertLane: 0,
      gesture: null,
      action: e,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, dn(t) ? Qo(l, e) : (e = Hi(t, l, e, a), e !== null && (ll(e, t, a), Go(e, l, a)));
  }
  function Yo(t, l, e) {
    var a = rl();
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
    if (dn(t)) Qo(l, u);
    else {
      var n = t.alternate;
      if (t.lanes === 0 && (n === null || n.lanes === 0) && (n = l.lastRenderedReducer, n !== null))
        try {
          var i = l.lastRenderedState, c = n(i, e);
          if (u.hasEagerState = !0, u.eagerState = c, il(c, i))
            return Vu(t, l, u, 0), St === null && Lu(), !1;
        } catch {
        }
      if (e = Hi(t, l, u, a), e !== null)
        return ll(e, t, a), Go(e, l, a), !0;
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
    }, dn(t)) {
      if (l) throw Error(s(479));
    } else
      l = Hi(
        t,
        e,
        a,
        2
      ), l !== null && ll(l, t, 2);
  }
  function dn(t) {
    var l = t.alternate;
    return t === w || l !== null && l === w;
  }
  function Qo(t, l) {
    ma = an = !0;
    var e = t.pending;
    e === null ? l.next = l : (l.next = e.next, e.next = l), t.pending = l;
  }
  function Go(t, l, e) {
    if ((e & 4194048) !== 0) {
      var a = l.lanes;
      a &= t.pendingLanes, e |= a, l.lanes = e, Vf(t, e);
    }
  }
  var au = {
    readContext: Xt,
    use: cn,
    useCallback: _t,
    useContext: _t,
    useEffect: _t,
    useImperativeHandle: _t,
    useLayoutEffect: _t,
    useInsertionEffect: _t,
    useMemo: _t,
    useReducer: _t,
    useRef: _t,
    useState: _t,
    useDebugValue: _t,
    useDeferredValue: _t,
    useTransition: _t,
    useSyncExternalStore: _t,
    useId: _t,
    useHostTransitionStatus: _t,
    useFormState: _t,
    useActionState: _t,
    useOptimistic: _t,
    useMemoCache: _t,
    useCacheRefresh: _t
  };
  au.useEffectEvent = _t;
  var Xo = {
    readContext: Xt,
    use: cn,
    useCallback: function(t, l) {
      return $t().memoizedState = [
        t,
        l === void 0 ? null : l
      ], t;
    },
    useContext: Xt,
    useEffect: Eo,
    useImperativeHandle: function(t, l, e) {
      e = e != null ? e.concat([t]) : null, sn(
        4194308,
        4,
        Do.bind(null, l, t),
        e
      );
    },
    useLayoutEffect: function(t, l) {
      return sn(4194308, 4, t, l);
    },
    useInsertionEffect: function(t, l) {
      sn(4, 2, t, l);
    },
    useMemo: function(t, l) {
      var e = $t();
      l = l === void 0 ? null : l;
      var a = t();
      if (Xe) {
        le(!0);
        try {
          t();
        } finally {
          le(!1);
        }
      }
      return e.memoizedState = [a, l], a;
    },
    useReducer: function(t, l, e) {
      var a = $t();
      if (e !== void 0) {
        var u = e(l);
        if (Xe) {
          le(!0);
          try {
            e(l);
          } finally {
            le(!1);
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
        w,
        t
      ), [a.memoizedState, t];
    },
    useRef: function(t) {
      var l = $t();
      return t = { current: t }, l.memoizedState = t;
    },
    useState: function(t) {
      t = oc(t);
      var l = t.queue, e = Yo.bind(null, w, l);
      return l.dispatch = e, [t.memoizedState, e];
    },
    useDebugValue: yc,
    useDeferredValue: function(t, l) {
      var e = $t();
      return mc(e, t, l);
    },
    useTransition: function() {
      var t = oc(!1);
      return t = jo.bind(
        null,
        w,
        t.queue,
        !0,
        !1
      ), $t().memoizedState = t, [!1, t];
    },
    useSyncExternalStore: function(t, l, e) {
      var a = w, u = $t();
      if (at) {
        if (e === void 0)
          throw Error(s(407));
        e = e();
      } else {
        if (e = l(), St === null)
          throw Error(s(349));
        (lt & 127) !== 0 || co(a, l, e);
      }
      u.memoizedState = e;
      var n = { value: e, getSnapshot: l };
      return u.queue = n, Eo(so.bind(null, a, n, t), [
        t
      ]), a.flags |= 2048, va(
        9,
        { destroy: void 0 },
        fo.bind(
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
      var t = $t(), l = St.identifierPrefix;
      if (at) {
        var e = Rl, a = Ul;
        e = (a & ~(1 << 32 - nl(a) - 1)).toString(32) + e, l = "_" + l + "R_" + e, e = un++, 0 < e && (l += "H" + e.toString(32)), l += "_";
      } else
        e = M0++, l = "_" + l + "r_" + e.toString(32) + "_";
      return t.memoizedState = l;
    },
    useHostTransitionStatus: vc,
    useFormState: bo,
    useActionState: bo,
    useOptimistic: function(t) {
      var l = $t();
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
        w,
        !0,
        e
      ), e.dispatch = l, [t, l];
    },
    useMemoCache: cc,
    useCacheRefresh: function() {
      return $t().memoizedState = N0.bind(
        null,
        w
      );
    },
    useEffectEvent: function(t) {
      var l = $t(), e = { impl: t };
      return l.memoizedState = e, function() {
        if ((ft & 2) !== 0)
          throw Error(s(440));
        return e.impl.apply(void 0, arguments);
      };
    }
  }, Sc = {
    readContext: Xt,
    use: cn,
    useCallback: Uo,
    useContext: Xt,
    useEffect: rc,
    useImperativeHandle: xo,
    useInsertionEffect: Mo,
    useLayoutEffect: Oo,
    useMemo: Ro,
    useReducer: fn,
    useRef: Ao,
    useState: function() {
      return fn(Kl);
    },
    useDebugValue: yc,
    useDeferredValue: function(t, l) {
      var e = xt();
      return No(
        e,
        ht.memoizedState,
        t,
        l
      );
    },
    useTransition: function() {
      var t = fn(Kl)[0], l = xt().memoizedState;
      return [
        typeof t == "boolean" ? t : lu(t),
        l
      ];
    },
    useSyncExternalStore: io,
    useId: Bo,
    useHostTransitionStatus: vc,
    useFormState: po,
    useActionState: po,
    useOptimistic: function(t, l) {
      var e = xt();
      return yo(e, ht, t, l);
    },
    useMemoCache: cc,
    useCacheRefresh: qo
  };
  Sc.useEffectEvent = _o;
  var Zo = {
    readContext: Xt,
    use: cn,
    useCallback: Uo,
    useContext: Xt,
    useEffect: rc,
    useImperativeHandle: xo,
    useInsertionEffect: Mo,
    useLayoutEffect: Oo,
    useMemo: Ro,
    useReducer: sc,
    useRef: Ao,
    useState: function() {
      return sc(Kl);
    },
    useDebugValue: yc,
    useDeferredValue: function(t, l) {
      var e = xt();
      return ht === null ? mc(e, t, l) : No(
        e,
        ht.memoizedState,
        t,
        l
      );
    },
    useTransition: function() {
      var t = sc(Kl)[0], l = xt().memoizedState;
      return [
        typeof t == "boolean" ? t : lu(t),
        l
      ];
    },
    useSyncExternalStore: io,
    useId: Bo,
    useHostTransitionStatus: vc,
    useFormState: zo,
    useActionState: zo,
    useOptimistic: function(t, l) {
      var e = xt();
      return ht !== null ? yo(e, ht, t, l) : (e.baseState = t, [t, e.queue.dispatch]);
    },
    useMemoCache: cc,
    useCacheRefresh: qo
  };
  Zo.useEffectEvent = _o;
  function bc(t, l, e, a) {
    l = t.memoizedState, e = e(a, l), e = e == null ? l : N({}, l, e), t.memoizedState = e, t.lanes === 0 && (t.updateQueue.baseState = e);
  }
  var pc = {
    enqueueSetState: function(t, l, e) {
      t = t._reactInternals;
      var a = rl(), u = se(a);
      u.payload = l, e != null && (u.callback = e), l = oe(t, u, a), l !== null && (ll(l, t, a), Fa(l, t, a));
    },
    enqueueReplaceState: function(t, l, e) {
      t = t._reactInternals;
      var a = rl(), u = se(a);
      u.tag = 1, u.payload = l, e != null && (u.callback = e), l = oe(t, u, a), l !== null && (ll(l, t, a), Fa(l, t, a));
    },
    enqueueForceUpdate: function(t, l) {
      t = t._reactInternals;
      var e = rl(), a = se(e);
      a.tag = 2, l != null && (a.callback = l), l = oe(t, a, e), l !== null && (ll(l, t, e), Fa(l, t, e));
    }
  };
  function Lo(t, l, e, a, u, n, i) {
    return t = t.stateNode, typeof t.shouldComponentUpdate == "function" ? t.shouldComponentUpdate(a, n, i) : l.prototype && l.prototype.isPureReactComponent ? !La(e, a) || !La(u, n) : !0;
  }
  function Vo(t, l, e, a) {
    t = l.state, typeof l.componentWillReceiveProps == "function" && l.componentWillReceiveProps(e, a), typeof l.UNSAFE_componentWillReceiveProps == "function" && l.UNSAFE_componentWillReceiveProps(e, a), l.state !== t && pc.enqueueReplaceState(l, l.state, null);
  }
  function Ze(t, l) {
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
  function Ko(t) {
    Zu(t);
  }
  function Jo(t) {
    console.error(t);
  }
  function wo(t) {
    Zu(t);
  }
  function rn(t, l) {
    try {
      var e = t.onUncaughtError;
      e(l.value, { componentStack: l.stack });
    } catch (a) {
      setTimeout(function() {
        throw a;
      });
    }
  }
  function $o(t, l, e) {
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
    return e = se(e), e.tag = 3, e.payload = { element: null }, e.callback = function() {
      rn(t, l);
    }, e;
  }
  function Wo(t) {
    return t = se(t), t.tag = 3, t;
  }
  function ko(t, l, e, a) {
    var u = e.type.getDerivedStateFromError;
    if (typeof u == "function") {
      var n = a.value;
      t.payload = function() {
        return u(n);
      }, t.callback = function() {
        $o(l, e, a);
      };
    }
    var i = e.stateNode;
    i !== null && typeof i.componentDidCatch == "function" && (t.callback = function() {
      $o(l, e, a), typeof u != "function" && (ve === null ? ve = /* @__PURE__ */ new Set([this]) : ve.add(this));
      var c = a.stack;
      this.componentDidCatch(a.value, {
        componentStack: c !== null ? c : ""
      });
    });
  }
  function H0(t, l, e, a, u) {
    if (e.flags |= 32768, a !== null && typeof a == "object" && typeof a.then == "function") {
      if (l = e.alternate, l !== null && fa(
        l,
        e,
        u,
        !0
      ), e = fl.current, e !== null) {
        switch (e.tag) {
          case 31:
          case 13:
            return zl === null ? En() : e.alternate === null && Mt === 0 && (Mt = 3), e.flags &= -257, e.flags |= 65536, e.lanes = u, a === Iu ? e.flags |= 16384 : (l = e.updateQueue, l === null ? e.updateQueue = /* @__PURE__ */ new Set([a]) : l.add(a), Jc(t, a, u)), !1;
          case 22:
            return e.flags |= 65536, a === Iu ? e.flags |= 16384 : (l = e.updateQueue, l === null ? (l = {
              transitions: null,
              markerInstances: null,
              retryQueue: /* @__PURE__ */ new Set([a])
            }, e.updateQueue = l) : (e = l.retryQueue, e === null ? l.retryQueue = /* @__PURE__ */ new Set([a]) : e.add(a)), Jc(t, a, u)), !1;
        }
        throw Error(s(435, e.tag));
      }
      return Jc(t, a, u), En(), !1;
    }
    if (at)
      return l = fl.current, l !== null ? ((l.flags & 65536) === 0 && (l.flags |= 256), l.flags |= 65536, l.lanes = u, a !== Gi && (t = Error(s(422), { cause: a }), Ja(Sl(t, e)))) : (a !== Gi && (l = Error(s(423), {
        cause: a
      }), Ja(
        Sl(l, e)
      )), t = t.current.alternate, t.flags |= 65536, u &= -u, t.lanes |= u, a = Sl(a, e), u = Tc(
        t.stateNode,
        a,
        u
      ), Fi(t, u), Mt !== 4 && (Mt = 2)), !1;
    var n = Error(s(520), { cause: a });
    if (n = Sl(n, e), du === null ? du = [n] : du.push(n), Mt !== 4 && (Mt = 2), l === null) return !0;
    a = Sl(a, e), e = l;
    do {
      switch (e.tag) {
        case 3:
          return e.flags |= 65536, t = u & -u, e.lanes |= t, t = Tc(e.stateNode, a, t), Fi(e, t), !1;
        case 1:
          if (l = e.type, n = e.stateNode, (e.flags & 128) === 0 && (typeof l.getDerivedStateFromError == "function" || n !== null && typeof n.componentDidCatch == "function" && (ve === null || !ve.has(n))))
            return e.flags |= 65536, u &= -u, e.lanes |= u, u = Wo(u), ko(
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
  var zc = Error(s(461)), Nt = !1;
  function Zt(t, l, e, a) {
    l.child = t === null ? Ps(l, null, e, a) : Ge(
      l,
      t.child,
      e,
      a
    );
  }
  function Fo(t, l, e, a, u) {
    e = e.render;
    var n = l.ref;
    if ("ref" in a) {
      var i = {};
      for (var c in a)
        c !== "ref" && (i[c] = a[c]);
    } else i = a;
    return Be(l), a = ac(
      t,
      l,
      e,
      i,
      n,
      u
    ), c = uc(), t !== null && !Nt ? (nc(t, l, u), Jl(t, l, u)) : (at && c && Yi(l), l.flags |= 1, Zt(t, l, a, u), l.child);
  }
  function Io(t, l, e, a, u) {
    if (t === null) {
      var n = e.type;
      return typeof n == "function" && !Ci(n) && n.defaultProps === void 0 && e.compare === null ? (l.tag = 15, l.type = n, Po(
        t,
        l,
        n,
        a,
        u
      )) : (t = Ju(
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
        return Jl(t, l, u);
    }
    return l.flags |= 1, t = Gl(n, a), t.ref = l.ref, t.return = l, l.child = t;
  }
  function Po(t, l, e, a, u) {
    if (t !== null) {
      var n = t.memoizedProps;
      if (La(n, a) && t.ref === l.ref)
        if (Nt = !1, l.pendingProps = a = n, Uc(t, u))
          (t.flags & 131072) !== 0 && (Nt = !0);
        else
          return l.lanes = t.lanes, Jl(t, l, u);
    }
    return Ac(
      t,
      l,
      e,
      a,
      u
    );
  }
  function td(t, l, e, a) {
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
        return ld(
          t,
          l,
          n,
          e,
          a
        );
      }
      if ((e & 536870912) !== 0)
        l.memoizedState = { baseLanes: 0, cachePool: null }, t !== null && ku(
          l,
          n !== null ? n.cachePool : null
        ), n !== null ? eo(l, n) : Pi(), ao(l);
      else
        return a = l.lanes = 536870912, ld(
          t,
          l,
          n !== null ? n.baseLanes | e : e,
          e,
          a
        );
    } else
      n !== null ? (ku(l, n.cachePool), eo(l, n), re(), l.memoizedState = null) : (t !== null && ku(l, null), Pi(), re());
    return Zt(t, l, u, e), l.child;
  }
  function uu(t, l) {
    return t !== null && t.tag === 22 || l.stateNode !== null || (l.stateNode = {
      _visibility: 1,
      _pendingMarkers: null,
      _retryCache: null,
      _transitions: null
    }), l.sibling;
  }
  function ld(t, l, e, a, u) {
    var n = wi();
    return n = n === null ? null : { parent: Ut._currentValue, pool: n }, l.memoizedState = {
      baseLanes: e,
      cachePool: n
    }, t !== null && ku(l, null), Pi(), ao(l), t !== null && fa(t, l, a, !0), l.childLanes = u, null;
  }
  function yn(t, l) {
    return l = hn(
      { mode: l.mode, children: l.children },
      t.mode
    ), l.ref = t.ref, t.child = l, l.return = t, l;
  }
  function ed(t, l, e) {
    return Ge(l, t.child, null, e), t = yn(l, l.pendingProps), t.flags |= 2, sl(l), l.memoizedState = null, t;
  }
  function C0(t, l, e) {
    var a = l.pendingProps, u = (l.flags & 128) !== 0;
    if (l.flags &= -129, t === null) {
      if (at) {
        if (a.mode === "hidden")
          return t = yn(l, a), l.lanes = 536870912, uu(null, t);
        if (lc(l), (t = pt) ? (t = mr(
          t,
          Tl
        ), t = t !== null && t.data === "&" ? t : null, t !== null && (l.memoizedState = {
          dehydrated: t,
          treeContext: ue !== null ? { id: Ul, overflow: Rl } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = Ys(t), e.return = l, l.child = e, Gt = l, pt = null)) : t = null, t === null) throw ie(l);
        return l.lanes = 536870912, null;
      }
      return yn(l, a);
    }
    var n = t.memoizedState;
    if (n !== null) {
      var i = n.dehydrated;
      if (lc(l), u)
        if (l.flags & 256)
          l.flags &= -257, l = ed(
            t,
            l,
            e
          );
        else if (l.memoizedState !== null)
          l.child = t.child, l.flags |= 128, l = null;
        else throw Error(s(558));
      else if (Nt || fa(t, l, e, !1), u = (e & t.childLanes) !== 0, Nt || u) {
        if (a = St, a !== null && (i = Kf(a, e), i !== 0 && i !== n.retryLane))
          throw n.retryLane = i, Ne(t, i), ll(a, t, i), zc;
        En(), l = ed(
          t,
          l,
          e
        );
      } else
        t = n.treeContext, pt = Al(i.nextSibling), Gt = l, at = !0, ne = null, Tl = !1, t !== null && Xs(l, t), l = yn(l, a), l.flags |= 4096;
      return l;
    }
    return t = Gl(t.child, {
      mode: a.mode,
      children: a.children
    }), t.ref = l.ref, l.child = t, t.return = l, t;
  }
  function mn(t, l) {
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
    return Be(l), e = ac(
      t,
      l,
      e,
      a,
      void 0,
      u
    ), a = uc(), t !== null && !Nt ? (nc(t, l, u), Jl(t, l, u)) : (at && a && Yi(l), l.flags |= 1, Zt(t, l, e, u), l.child);
  }
  function ad(t, l, e, a, u, n) {
    return Be(l), l.updateQueue = null, e = no(
      l,
      a,
      e,
      u
    ), uo(t), a = uc(), t !== null && !Nt ? (nc(t, l, n), Jl(t, l, n)) : (at && a && Yi(l), l.flags |= 1, Zt(t, l, e, n), l.child);
  }
  function ud(t, l, e, a, u) {
    if (Be(l), l.stateNode === null) {
      var n = ua, i = e.contextType;
      typeof i == "object" && i !== null && (n = Xt(i)), n = new e(a, n), l.memoizedState = n.state !== null && n.state !== void 0 ? n.state : null, n.updater = pc, l.stateNode = n, n._reactInternals = l, n = l.stateNode, n.props = a, n.state = l.memoizedState, n.refs = {}, Wi(l), i = e.contextType, n.context = typeof i == "object" && i !== null ? Xt(i) : ua, n.state = l.memoizedState, i = e.getDerivedStateFromProps, typeof i == "function" && (bc(
        l,
        e,
        i,
        a
      ), n.state = l.memoizedState), typeof e.getDerivedStateFromProps == "function" || typeof n.getSnapshotBeforeUpdate == "function" || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (i = n.state, typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount(), i !== n.state && pc.enqueueReplaceState(n, n.state, null), Pa(l, a, n, u), Ia(), n.state = l.memoizedState), typeof n.componentDidMount == "function" && (l.flags |= 4194308), a = !0;
    } else if (t === null) {
      n = l.stateNode;
      var c = l.memoizedProps, o = Ze(e, c);
      n.props = o;
      var g = n.context, z = e.contextType;
      i = ua, typeof z == "object" && z !== null && (i = Xt(z));
      var _ = e.getDerivedStateFromProps;
      z = typeof _ == "function" || typeof n.getSnapshotBeforeUpdate == "function", c = l.pendingProps !== c, z || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (c || g !== i) && Vo(
        l,
        n,
        a,
        i
      ), fe = !1;
      var S = l.memoizedState;
      n.state = S, Pa(l, a, n, u), Ia(), g = l.memoizedState, c || S !== g || fe ? (typeof _ == "function" && (bc(
        l,
        e,
        _,
        a
      ), g = l.memoizedState), (o = fe || Lo(
        l,
        e,
        o,
        a,
        S,
        g,
        i
      )) ? (z || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount()), typeof n.componentDidMount == "function" && (l.flags |= 4194308)) : (typeof n.componentDidMount == "function" && (l.flags |= 4194308), l.memoizedProps = a, l.memoizedState = g), n.props = a, n.state = g, n.context = i, a = o) : (typeof n.componentDidMount == "function" && (l.flags |= 4194308), a = !1);
    } else {
      n = l.stateNode, ki(t, l), i = l.memoizedProps, z = Ze(e, i), n.props = z, _ = l.pendingProps, S = n.context, g = e.contextType, o = ua, typeof g == "object" && g !== null && (o = Xt(g)), c = e.getDerivedStateFromProps, (g = typeof c == "function" || typeof n.getSnapshotBeforeUpdate == "function") || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (i !== _ || S !== o) && Vo(
        l,
        n,
        a,
        o
      ), fe = !1, S = l.memoizedState, n.state = S, Pa(l, a, n, u), Ia();
      var b = l.memoizedState;
      i !== _ || S !== b || fe || t !== null && t.dependencies !== null && $u(t.dependencies) ? (typeof c == "function" && (bc(
        l,
        e,
        c,
        a
      ), b = l.memoizedState), (z = fe || Lo(
        l,
        e,
        z,
        a,
        S,
        b,
        o
      ) || t !== null && t.dependencies !== null && $u(t.dependencies)) ? (g || typeof n.UNSAFE_componentWillUpdate != "function" && typeof n.componentWillUpdate != "function" || (typeof n.componentWillUpdate == "function" && n.componentWillUpdate(a, b, o), typeof n.UNSAFE_componentWillUpdate == "function" && n.UNSAFE_componentWillUpdate(
        a,
        b,
        o
      )), typeof n.componentDidUpdate == "function" && (l.flags |= 4), typeof n.getSnapshotBeforeUpdate == "function" && (l.flags |= 1024)) : (typeof n.componentDidUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 1024), l.memoizedProps = a, l.memoizedState = b), n.props = a, n.state = b, n.context = o, a = z) : (typeof n.componentDidUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && S === t.memoizedState || (l.flags |= 1024), a = !1);
    }
    return n = a, mn(t, l), a = (l.flags & 128) !== 0, n || a ? (n = l.stateNode, e = a && typeof e.getDerivedStateFromError != "function" ? null : n.render(), l.flags |= 1, t !== null && a ? (l.child = Ge(
      l,
      t.child,
      null,
      u
    ), l.child = Ge(
      l,
      null,
      e,
      u
    )) : Zt(t, l, e, u), l.memoizedState = n.state, t = l.child) : t = Jl(
      t,
      l,
      u
    ), t;
  }
  function nd(t, l, e, a) {
    return He(), l.flags |= 256, Zt(t, l, e, a), l.child;
  }
  var Ec = {
    dehydrated: null,
    treeContext: null,
    retryLane: 0,
    hydrationErrors: null
  };
  function _c(t) {
    return { baseLanes: t, cachePool: ws() };
  }
  function Mc(t, l, e) {
    return t = t !== null ? t.childLanes & ~e : 0, l && (t |= dl), t;
  }
  function id(t, l, e) {
    var a = l.pendingProps, u = !1, n = (l.flags & 128) !== 0, i;
    if ((i = n) || (i = t !== null && t.memoizedState === null ? !1 : (Dt.current & 2) !== 0), i && (u = !0, l.flags &= -129), i = (l.flags & 32) !== 0, l.flags &= -33, t === null) {
      if (at) {
        if (u ? de(l) : re(), (t = pt) ? (t = mr(
          t,
          Tl
        ), t = t !== null && t.data !== "&" ? t : null, t !== null && (l.memoizedState = {
          dehydrated: t,
          treeContext: ue !== null ? { id: Ul, overflow: Rl } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = Ys(t), e.return = l, l.child = e, Gt = l, pt = null)) : t = null, t === null) throw ie(l);
        return sf(t) ? l.lanes = 32 : l.lanes = 536870912, null;
      }
      var c = a.children;
      return a = a.fallback, u ? (re(), u = l.mode, c = hn(
        { mode: "hidden", children: c },
        u
      ), a = je(
        a,
        u,
        e,
        null
      ), c.return = l, a.return = l, c.sibling = a, l.child = c, a = l.child, a.memoizedState = _c(e), a.childLanes = Mc(
        t,
        i,
        e
      ), l.memoizedState = Ec, uu(null, a)) : (de(l), Oc(l, c));
    }
    var o = t.memoizedState;
    if (o !== null && (c = o.dehydrated, c !== null)) {
      if (n)
        l.flags & 256 ? (de(l), l.flags &= -257, l = Dc(
          t,
          l,
          e
        )) : l.memoizedState !== null ? (re(), l.child = t.child, l.flags |= 128, l = null) : (re(), c = a.fallback, u = l.mode, a = hn(
          { mode: "visible", children: a.children },
          u
        ), c = je(
          c,
          u,
          e,
          null
        ), c.flags |= 2, a.return = l, c.return = l, a.sibling = c, l.child = a, Ge(
          l,
          t.child,
          null,
          e
        ), a = l.child, a.memoizedState = _c(e), a.childLanes = Mc(
          t,
          i,
          e
        ), l.memoizedState = Ec, l = uu(null, a));
      else if (de(l), sf(c)) {
        if (i = c.nextSibling && c.nextSibling.dataset, i) var g = i.dgst;
        i = g, a = Error(s(419)), a.stack = "", a.digest = i, Ja({ value: a, source: null, stack: null }), l = Dc(
          t,
          l,
          e
        );
      } else if (Nt || fa(t, l, e, !1), i = (e & t.childLanes) !== 0, Nt || i) {
        if (i = St, i !== null && (a = Kf(i, e), a !== 0 && a !== o.retryLane))
          throw o.retryLane = a, Ne(t, a), ll(i, t, a), zc;
        ff(c) || En(), l = Dc(
          t,
          l,
          e
        );
      } else
        ff(c) ? (l.flags |= 192, l.child = t.child, l = null) : (t = o.treeContext, pt = Al(
          c.nextSibling
        ), Gt = l, at = !0, ne = null, Tl = !1, t !== null && Xs(l, t), l = Oc(
          l,
          a.children
        ), l.flags |= 4096);
      return l;
    }
    return u ? (re(), c = a.fallback, u = l.mode, o = t.child, g = o.sibling, a = Gl(o, {
      mode: "hidden",
      children: a.children
    }), a.subtreeFlags = o.subtreeFlags & 65011712, g !== null ? c = Gl(
      g,
      c
    ) : (c = je(
      c,
      u,
      e,
      null
    ), c.flags |= 2), c.return = l, a.return = l, a.sibling = c, l.child = a, uu(null, a), a = l.child, c = t.child.memoizedState, c === null ? c = _c(e) : (u = c.cachePool, u !== null ? (o = Ut._currentValue, u = u.parent !== o ? { parent: o, pool: o } : u) : u = ws(), c = {
      baseLanes: c.baseLanes | e,
      cachePool: u
    }), a.memoizedState = c, a.childLanes = Mc(
      t,
      i,
      e
    ), l.memoizedState = Ec, uu(t.child, a)) : (de(l), e = t.child, t = e.sibling, e = Gl(e, {
      mode: "visible",
      children: a.children
    }), e.return = l, e.sibling = null, t !== null && (i = l.deletions, i === null ? (l.deletions = [t], l.flags |= 16) : i.push(t)), l.child = e, l.memoizedState = null, e);
  }
  function Oc(t, l) {
    return l = hn(
      { mode: "visible", children: l },
      t.mode
    ), l.return = t, t.child = l;
  }
  function hn(t, l) {
    return t = cl(22, t, null, l), t.lanes = 0, t;
  }
  function Dc(t, l, e) {
    return Ge(l, t.child, null, e), t = Oc(
      l,
      l.pendingProps.children
    ), t.flags |= 2, l.memoizedState = null, t;
  }
  function cd(t, l, e) {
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
  function fd(t, l, e) {
    var a = l.pendingProps, u = a.revealOrder, n = a.tail;
    a = a.children;
    var i = Dt.current, c = (i & 2) !== 0;
    if (c ? (i = i & 1 | 2, l.flags |= 128) : i &= 1, j(Dt, i), Zt(t, l, a, e), a = at ? Ka : 0, !c && t !== null && (t.flags & 128) !== 0)
      t: for (t = l.child; t !== null; ) {
        if (t.tag === 13)
          t.memoizedState !== null && cd(t, e, l);
        else if (t.tag === 19)
          cd(t, e, l);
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
          t = e.alternate, t !== null && en(t) === null && (u = e), e = e.sibling;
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
          if (t = u.alternate, t !== null && en(t) === null) {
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
  function Jl(t, l, e) {
    if (t !== null && (l.dependencies = t.dependencies), he |= l.lanes, (e & l.childLanes) === 0)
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
      throw Error(s(153));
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
  function B0(t, l, e) {
    switch (l.tag) {
      case 3:
        wt(l, l.stateNode.containerInfo), ce(l, Ut, t.memoizedState.cache), He();
        break;
      case 27:
      case 5:
        Ua(l);
        break;
      case 4:
        wt(l, l.stateNode.containerInfo);
        break;
      case 10:
        ce(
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
          return a.dehydrated !== null ? (de(l), l.flags |= 128, null) : (e & l.child.childLanes) !== 0 ? id(t, l, e) : (de(l), t = Jl(
            t,
            l,
            e
          ), t !== null ? t.sibling : null);
        de(l);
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
            return fd(
              t,
              l,
              e
            );
          l.flags |= 128;
        }
        if (u = l.memoizedState, u !== null && (u.rendering = null, u.tail = null, u.lastEffect = null), j(Dt, Dt.current), a) break;
        return null;
      case 22:
        return l.lanes = 0, td(
          t,
          l,
          e,
          l.pendingProps
        );
      case 24:
        ce(l, Ut, t.memoizedState.cache);
    }
    return Jl(t, l, e);
  }
  function sd(t, l, e) {
    if (t !== null)
      if (t.memoizedProps !== l.pendingProps)
        Nt = !0;
      else {
        if (!Uc(t, e) && (l.flags & 128) === 0)
          return Nt = !1, B0(
            t,
            l,
            e
          );
        Nt = (t.flags & 131072) !== 0;
      }
    else
      Nt = !1, at && (l.flags & 1048576) !== 0 && Gs(l, Ka, l.index);
    switch (l.lanes = 0, l.tag) {
      case 16:
        t: {
          var a = l.pendingProps;
          if (t = Ye(l.elementType), l.type = t, typeof t == "function")
            Ci(t) ? (a = Ze(t, a), l.tag = 1, l = ud(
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
              if (u === $) {
                l.tag = 11, l = Fo(
                  null,
                  l,
                  t,
                  a,
                  e
                );
                break t;
              } else if (u === x) {
                l.tag = 14, l = Io(
                  null,
                  l,
                  t,
                  a,
                  e
                );
                break t;
              }
            }
            throw l = ml(t) || t, Error(s(306, l, ""));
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
        return a = l.type, u = Ze(
          a,
          l.pendingProps
        ), ud(
          t,
          l,
          a,
          u,
          e
        );
      case 3:
        t: {
          if (wt(
            l,
            l.stateNode.containerInfo
          ), t === null) throw Error(s(387));
          a = l.pendingProps;
          var n = l.memoizedState;
          u = n.element, ki(t, l), Pa(l, a, null, e);
          var i = l.memoizedState;
          if (a = i.cache, ce(l, Ut, a), a !== n.cache && Vi(
            l,
            [Ut],
            e,
            !0
          ), Ia(), a = i.element, n.isDehydrated)
            if (n = {
              element: a,
              isDehydrated: !1,
              cache: i.cache
            }, l.updateQueue.baseState = n, l.memoizedState = n, l.flags & 256) {
              l = nd(
                t,
                l,
                a,
                e
              );
              break t;
            } else if (a !== u) {
              u = Sl(
                Error(s(424)),
                l
              ), Ja(u), l = nd(
                t,
                l,
                a,
                e
              );
              break t;
            } else
              for (t = l.stateNode.containerInfo, t.nodeType === 9 ? t = t.body : t = t.nodeName === "HTML" ? t.ownerDocument.body : t, pt = Al(t.firstChild), Gt = l, at = !0, ne = null, Tl = !0, e = Ps(
                l,
                null,
                a,
                e
              ), l.child = e; e; )
                e.flags = e.flags & -3 | 4096, e = e.sibling;
          else {
            if (He(), a === u) {
              l = Jl(
                t,
                l,
                e
              );
              break t;
            }
            Zt(t, l, a, e);
          }
          l = l.child;
        }
        return l;
      case 26:
        return mn(t, l), t === null ? (e = pr(
          l.type,
          null,
          l.pendingProps,
          null
        )) ? l.memoizedState = e : at || (e = l.type, t = l.pendingProps, a = Rn(
          W.current
        ).createElement(e), a[Qt] = l, a[Wt] = t, Lt(a, e, t), Bt(a), l.stateNode = a) : l.memoizedState = pr(
          l.type,
          t.memoizedProps,
          l.pendingProps,
          t.memoizedState
        ), null;
      case 27:
        return Ua(l), t === null && at && (a = l.stateNode = gr(
          l.type,
          l.pendingProps,
          W.current
        ), Gt = l, Tl = !0, u = pt, pe(l.type) ? (of = u, pt = Al(a.firstChild)) : pt = u), Zt(
          t,
          l,
          l.pendingProps.children,
          e
        ), mn(t, l), t === null && (l.flags |= 4194304), l.child;
      case 5:
        return t === null && at && ((u = a = pt) && (a = rm(
          a,
          l.type,
          l.pendingProps,
          Tl
        ), a !== null ? (l.stateNode = a, Gt = l, pt = Al(a.firstChild), Tl = !1, u = !0) : u = !1), u || ie(l)), Ua(l), u = l.type, n = l.pendingProps, i = t !== null ? t.memoizedProps : null, a = n.children, uf(u, n) ? a = null : i !== null && uf(u, i) && (l.flags |= 32), l.memoizedState !== null && (u = ac(
          t,
          l,
          O0,
          null,
          null,
          e
        ), bu._currentValue = u), mn(t, l), Zt(t, l, a, e), l.child;
      case 6:
        return t === null && at && ((t = e = pt) && (e = ym(
          e,
          l.pendingProps,
          Tl
        ), e !== null ? (l.stateNode = e, Gt = l, pt = null, t = !0) : t = !1), t || ie(l)), null;
      case 13:
        return id(t, l, e);
      case 4:
        return wt(
          l,
          l.stateNode.containerInfo
        ), a = l.pendingProps, t === null ? l.child = Ge(
          l,
          null,
          a,
          e
        ) : Zt(t, l, a, e), l.child;
      case 11:
        return Fo(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 7:
        return Zt(
          t,
          l,
          l.pendingProps,
          e
        ), l.child;
      case 8:
        return Zt(
          t,
          l,
          l.pendingProps.children,
          e
        ), l.child;
      case 12:
        return Zt(
          t,
          l,
          l.pendingProps.children,
          e
        ), l.child;
      case 10:
        return a = l.pendingProps, ce(l, l.type, a.value), Zt(t, l, a.children, e), l.child;
      case 9:
        return u = l.type._context, a = l.pendingProps.children, Be(l), u = Xt(u), a = a(u), l.flags |= 1, Zt(t, l, a, e), l.child;
      case 14:
        return Io(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 15:
        return Po(
          t,
          l,
          l.type,
          l.pendingProps,
          e
        );
      case 19:
        return fd(t, l, e);
      case 31:
        return C0(t, l, e);
      case 22:
        return td(
          t,
          l,
          e,
          l.pendingProps
        );
      case 24:
        return Be(l), a = Xt(Ut), t === null ? (u = wi(), u === null && (u = St, n = Ki(), u.pooledCache = n, n.refCount++, n !== null && (u.pooledCacheLanes |= e), u = n), l.memoizedState = { parent: a, cache: u }, Wi(l), ce(l, Ut, u)) : ((t.lanes & e) !== 0 && (ki(t, l), Pa(l, null, null, e), Ia()), u = t.memoizedState, n = l.memoizedState, u.parent !== a ? (u = { parent: a, cache: a }, l.memoizedState = u, l.lanes === 0 && (l.memoizedState = l.updateQueue.baseState = u), ce(l, Ut, a)) : (a = n.cache, ce(l, Ut, a), a !== u.cache && Vi(
          l,
          [Ut],
          e,
          !0
        ))), Zt(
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
  function wl(t) {
    t.flags |= 4;
  }
  function Rc(t, l, e, a, u) {
    if ((l = (t.mode & 32) !== 0) && (l = !1), l) {
      if (t.flags |= 16777216, (u & 335544128) === u)
        if (t.stateNode.complete) t.flags |= 8192;
        else if (Bd()) t.flags |= 8192;
        else
          throw Qe = Iu, $i;
    } else t.flags &= -16777217;
  }
  function od(t, l) {
    if (l.type !== "stylesheet" || (l.state.loading & 4) !== 0)
      t.flags &= -16777217;
    else if (t.flags |= 16777216, !_r(l))
      if (Bd()) t.flags |= 8192;
      else
        throw Qe = Iu, $i;
  }
  function vn(t, l) {
    l !== null && (t.flags |= 4), t.flags & 16384 && (l = t.tag !== 22 ? Zf() : 536870912, t.lanes |= l, pa |= l);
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
  function q0(t, l, e) {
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
        return e = l.stateNode, a = null, t !== null && (a = t.memoizedState.cache), l.memoizedState.cache !== a && (l.flags |= 2048), Ll(Ut), Ot(), e.pendingContext && (e.context = e.pendingContext, e.pendingContext = null), (t === null || t.child === null) && (ca(l) ? wl(l) : t === null || t.memoizedState.isDehydrated && (l.flags & 256) === 0 || (l.flags |= 1024, Xi())), Tt(l), null;
      case 26:
        var u = l.type, n = l.memoizedState;
        return t === null ? (wl(l), n !== null ? (Tt(l), od(l, n)) : (Tt(l), Rc(
          l,
          u,
          null,
          a,
          e
        ))) : n ? n !== t.memoizedState ? (wl(l), Tt(l), od(l, n)) : (Tt(l), l.flags &= -16777217) : (t = t.memoizedProps, t !== a && wl(l), Tt(l), Rc(
          l,
          u,
          t,
          a,
          e
        )), null;
      case 27:
        if (Mu(l), e = W.current, u = l.type, t !== null && l.stateNode != null)
          t.memoizedProps !== a && wl(l);
        else {
          if (!a) {
            if (l.stateNode === null)
              throw Error(s(166));
            return Tt(l), null;
          }
          t = C.current, ca(l) ? Zs(l) : (t = gr(u, a, e), l.stateNode = t, wl(l));
        }
        return Tt(l), null;
      case 5:
        if (Mu(l), u = l.type, t !== null && l.stateNode != null)
          t.memoizedProps !== a && wl(l);
        else {
          if (!a) {
            if (l.stateNode === null)
              throw Error(s(166));
            return Tt(l), null;
          }
          if (n = C.current, ca(l))
            Zs(l);
          else {
            var i = Rn(
              W.current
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
            n[Qt] = l, n[Wt] = a;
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
            t: switch (Lt(n, u, a), u) {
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
            a && wl(l);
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
          t.memoizedProps !== a && wl(l);
        else {
          if (typeof a != "string" && l.stateNode === null)
            throw Error(s(166));
          if (t = W.current, ca(l)) {
            if (t = l.stateNode, e = l.memoizedProps, a = null, u = Gt, u !== null)
              switch (u.tag) {
                case 27:
                case 5:
                  a = u.memoizedProps;
              }
            t[Qt] = l, t = !!(t.nodeValue === e || a !== null && a.suppressHydrationWarning === !0 || ir(t.nodeValue, e)), t || ie(l, !0);
          } else
            t = Rn(t).createTextNode(
              a
            ), t[Qt] = l, l.stateNode = t;
        }
        return Tt(l), null;
      case 31:
        if (e = l.memoizedState, t === null || t.memoizedState !== null) {
          if (a = ca(l), e !== null) {
            if (t === null) {
              if (!a) throw Error(s(318));
              if (t = l.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(s(557));
              t[Qt] = l;
            } else
              He(), (l.flags & 128) === 0 && (l.memoizedState = null), l.flags |= 4;
            Tt(l), t = !1;
          } else
            e = Xi(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = e), t = !0;
          if (!t)
            return l.flags & 256 ? (sl(l), l) : (sl(l), null);
          if ((l.flags & 128) !== 0)
            throw Error(s(558));
        }
        return Tt(l), null;
      case 13:
        if (a = l.memoizedState, t === null || t.memoizedState !== null && t.memoizedState.dehydrated !== null) {
          if (u = ca(l), a !== null && a.dehydrated !== null) {
            if (t === null) {
              if (!u) throw Error(s(318));
              if (u = l.memoizedState, u = u !== null ? u.dehydrated : null, !u) throw Error(s(317));
              u[Qt] = l;
            } else
              He(), (l.flags & 128) === 0 && (l.memoizedState = null), l.flags |= 4;
            Tt(l), u = !1;
          } else
            u = Xi(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = u), u = !0;
          if (!u)
            return l.flags & 256 ? (sl(l), l) : (sl(l), null);
        }
        return sl(l), (l.flags & 128) !== 0 ? (l.lanes = e, l) : (e = a !== null, t = t !== null && t.memoizedState !== null, e && (a = l.child, u = null, a.alternate !== null && a.alternate.memoizedState !== null && a.alternate.memoizedState.cachePool !== null && (u = a.alternate.memoizedState.cachePool.pool), n = null, a.memoizedState !== null && a.memoizedState.cachePool !== null && (n = a.memoizedState.cachePool.pool), n !== u && (a.flags |= 2048)), e !== t && e && (l.child.flags |= 8192), vn(l, l.updateQueue), Tt(l), null);
      case 4:
        return Ot(), t === null && Pc(l.stateNode.containerInfo), Tt(l), null;
      case 10:
        return Ll(l.type), Tt(l), null;
      case 19:
        if (E(Dt), a = l.memoizedState, a === null) return Tt(l), null;
        if (u = (l.flags & 128) !== 0, n = a.rendering, n === null)
          if (u) nu(a, !1);
          else {
            if (Mt !== 0 || t !== null && (t.flags & 128) !== 0)
              for (t = l.child; t !== null; ) {
                if (n = en(t), n !== null) {
                  for (l.flags |= 128, nu(a, !1), t = n.updateQueue, l.updateQueue = t, vn(l, t), l.subtreeFlags = 0, t = e, e = l.child; e !== null; )
                    qs(e, t), e = e.sibling;
                  return j(
                    Dt,
                    Dt.current & 1 | 2
                  ), at && Xl(l, a.treeForkCount), l.child;
                }
                t = t.sibling;
              }
            a.tail !== null && al() > Tn && (l.flags |= 128, u = !0, nu(a, !1), l.lanes = 4194304);
          }
        else {
          if (!u)
            if (t = en(n), t !== null) {
              if (l.flags |= 128, u = !0, t = t.updateQueue, l.updateQueue = t, vn(l, t), nu(a, !0), a.tail === null && a.tailMode === "hidden" && !n.alternate && !at)
                return Tt(l), null;
            } else
              2 * al() - a.renderingStartTime > Tn && e !== 536870912 && (l.flags |= 128, u = !0, nu(a, !1), l.lanes = 4194304);
          a.isBackwards ? (n.sibling = l.child, l.child = n) : (t = a.last, t !== null ? t.sibling = n : l.child = n, a.last = n);
        }
        return a.tail !== null ? (t = a.tail, a.rendering = t, a.tail = t.sibling, a.renderingStartTime = al(), t.sibling = null, e = Dt.current, j(
          Dt,
          u ? e & 1 | 2 : e & 1
        ), at && Xl(l, a.treeForkCount), t) : (Tt(l), null);
      case 22:
      case 23:
        return sl(l), tc(), a = l.memoizedState !== null, t !== null ? t.memoizedState !== null !== a && (l.flags |= 8192) : a && (l.flags |= 8192), a ? (e & 536870912) !== 0 && (l.flags & 128) === 0 && (Tt(l), l.subtreeFlags & 6 && (l.flags |= 8192)) : Tt(l), e = l.updateQueue, e !== null && vn(l, e.retryQueue), e = null, t !== null && t.memoizedState !== null && t.memoizedState.cachePool !== null && (e = t.memoizedState.cachePool.pool), a = null, l.memoizedState !== null && l.memoizedState.cachePool !== null && (a = l.memoizedState.cachePool.pool), a !== e && (l.flags |= 2048), t !== null && E(qe), null;
      case 24:
        return e = null, t !== null && (e = t.memoizedState.cache), l.memoizedState.cache !== e && (l.flags |= 2048), Ll(Ut), Tt(l), null;
      case 25:
        return null;
      case 30:
        return null;
    }
    throw Error(s(156, l.tag));
  }
  function Y0(t, l) {
    switch (Qi(l), l.tag) {
      case 1:
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 3:
        return Ll(Ut), Ot(), t = l.flags, (t & 65536) !== 0 && (t & 128) === 0 ? (l.flags = t & -65537 | 128, l) : null;
      case 26:
      case 27:
      case 5:
        return Mu(l), null;
      case 31:
        if (l.memoizedState !== null) {
          if (sl(l), l.alternate === null)
            throw Error(s(340));
          He();
        }
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 13:
        if (sl(l), t = l.memoizedState, t !== null && t.dehydrated !== null) {
          if (l.alternate === null)
            throw Error(s(340));
          He();
        }
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 19:
        return E(Dt), null;
      case 4:
        return Ot(), null;
      case 10:
        return Ll(l.type), null;
      case 22:
      case 23:
        return sl(l), tc(), t !== null && E(qe), t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 24:
        return Ll(Ut), null;
      case 25:
        return null;
      default:
        return null;
    }
  }
  function dd(t, l) {
    switch (Qi(l), l.tag) {
      case 3:
        Ll(Ut), Ot();
        break;
      case 26:
      case 27:
      case 5:
        Mu(l);
        break;
      case 4:
        Ot();
        break;
      case 31:
        l.memoizedState !== null && sl(l);
        break;
      case 13:
        sl(l);
        break;
      case 19:
        E(Dt);
        break;
      case 10:
        Ll(l.type);
        break;
      case 22:
      case 23:
        sl(l), tc(), t !== null && E(qe);
        break;
      case 24:
        Ll(Ut);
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
  function ye(t, l, e) {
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
              var o = e, g = c;
              try {
                g();
              } catch (z) {
                mt(
                  u,
                  o,
                  z
                );
              }
            }
          }
          a = a.next;
        } while (a !== n);
      }
    } catch (z) {
      mt(l, l.return, z);
    }
  }
  function rd(t) {
    var l = t.updateQueue;
    if (l !== null) {
      var e = t.stateNode;
      try {
        lo(l, e);
      } catch (a) {
        mt(t, t.return, a);
      }
    }
  }
  function yd(t, l, e) {
    e.props = Ze(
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
  function Nl(t, l) {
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
  function md(t) {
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
  function Nc(t, l, e) {
    try {
      var a = t.stateNode;
      im(a, t.type, e, l), a[Wt] = l;
    } catch (u) {
      mt(t, t.return, u);
    }
  }
  function hd(t) {
    return t.tag === 5 || t.tag === 3 || t.tag === 26 || t.tag === 27 && pe(t.type) || t.tag === 4;
  }
  function jc(t) {
    t: for (; ; ) {
      for (; t.sibling === null; ) {
        if (t.return === null || hd(t.return)) return null;
        t = t.return;
      }
      for (t.sibling.return = t.return, t = t.sibling; t.tag !== 5 && t.tag !== 6 && t.tag !== 18; ) {
        if (t.tag === 27 && pe(t.type) || t.flags & 2 || t.child === null || t.tag === 4) continue t;
        t.child.return = t, t = t.child;
      }
      if (!(t.flags & 2)) return t.stateNode;
    }
  }
  function Hc(t, l, e) {
    var a = t.tag;
    if (a === 5 || a === 6)
      t = t.stateNode, l ? (e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e).insertBefore(t, l) : (l = e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e, l.appendChild(t), e = e._reactRootContainer, e != null || l.onclick !== null || (l.onclick = Yl));
    else if (a !== 4 && (a === 27 && pe(t.type) && (e = t.stateNode, l = null), t = t.child, t !== null))
      for (Hc(t, l, e), t = t.sibling; t !== null; )
        Hc(t, l, e), t = t.sibling;
  }
  function gn(t, l, e) {
    var a = t.tag;
    if (a === 5 || a === 6)
      t = t.stateNode, l ? e.insertBefore(t, l) : e.appendChild(t);
    else if (a !== 4 && (a === 27 && pe(t.type) && (e = t.stateNode), t = t.child, t !== null))
      for (gn(t, l, e), t = t.sibling; t !== null; )
        gn(t, l, e), t = t.sibling;
  }
  function vd(t) {
    var l = t.stateNode, e = t.memoizedProps;
    try {
      for (var a = t.type, u = l.attributes; u.length; )
        l.removeAttributeNode(u[0]);
      Lt(l, a, e), l[Qt] = t, l[Wt] = e;
    } catch (n) {
      mt(t, t.return, n);
    }
  }
  var $l = !1, jt = !1, Cc = !1, gd = typeof WeakSet == "function" ? WeakSet : Set, qt = null;
  function Q0(t, l) {
    if (t = t.containerInfo, ef = Yn, t = Ds(t), Di(t)) {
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
            var i = 0, c = -1, o = -1, g = 0, z = 0, _ = t, S = null;
            l: for (; ; ) {
              for (var b; _ !== e || u !== 0 && _.nodeType !== 3 || (c = i + u), _ !== n || a !== 0 && _.nodeType !== 3 || (o = i + a), _.nodeType === 3 && (i += _.nodeValue.length), (b = _.firstChild) !== null; )
                S = _, _ = b;
              for (; ; ) {
                if (_ === t) break l;
                if (S === e && ++g === u && (c = i), S === n && ++z === a && (o = i), (b = _.nextSibling) !== null) break;
                _ = S, S = _.parentNode;
              }
              _ = b;
            }
            e = c === -1 || o === -1 ? null : { start: c, end: o };
          } else e = null;
        }
      e = e || { start: 0, end: 0 };
    } else e = null;
    for (af = { focusedElem: t, selectionRange: e }, Yn = !1, qt = l; qt !== null; )
      if (l = qt, t = l.child, (l.subtreeFlags & 1028) !== 0 && t !== null)
        t.return = l, qt = t;
      else
        for (; qt !== null; ) {
          switch (l = qt, n = l.alternate, t = l.flags, l.tag) {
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
                  var B = Ze(
                    e.type,
                    u
                  );
                  t = a.getSnapshotBeforeUpdate(
                    B,
                    n
                  ), a.__reactInternalSnapshotBeforeUpdate = t;
                } catch (L) {
                  mt(
                    e,
                    e.return,
                    L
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
            t.return = l.return, qt = t;
            break;
          }
          qt = l.return;
        }
  }
  function Sd(t, l, e) {
    var a = e.flags;
    switch (e.tag) {
      case 0:
      case 11:
      case 15:
        kl(t, e), a & 4 && iu(5, e);
        break;
      case 1:
        if (kl(t, e), a & 4)
          if (t = e.stateNode, l === null)
            try {
              t.componentDidMount();
            } catch (i) {
              mt(e, e.return, i);
            }
          else {
            var u = Ze(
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
        a & 64 && rd(e), a & 512 && cu(e, e.return);
        break;
      case 3:
        if (kl(t, e), a & 64 && (t = e.updateQueue, t !== null)) {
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
            lo(t, l);
          } catch (i) {
            mt(e, e.return, i);
          }
        }
        break;
      case 27:
        l === null && a & 4 && vd(e);
      case 26:
      case 5:
        kl(t, e), l === null && a & 4 && md(e), a & 512 && cu(e, e.return);
        break;
      case 12:
        kl(t, e);
        break;
      case 31:
        kl(t, e), a & 4 && Td(t, e);
        break;
      case 13:
        kl(t, e), a & 4 && zd(t, e), a & 64 && (t = e.memoizedState, t !== null && (t = t.dehydrated, t !== null && (e = $0.bind(
          null,
          e
        ), mm(t, e))));
        break;
      case 22:
        if (a = e.memoizedState !== null || $l, !a) {
          l = l !== null && l.memoizedState !== null || jt, u = $l;
          var n = jt;
          $l = a, (jt = l) && !n ? Fl(
            t,
            e,
            (e.subtreeFlags & 8772) !== 0
          ) : kl(t, e), $l = u, jt = n;
        }
        break;
      case 30:
        break;
      default:
        kl(t, e);
    }
  }
  function bd(t) {
    var l = t.alternate;
    l !== null && (t.alternate = null, bd(l)), t.child = null, t.deletions = null, t.sibling = null, t.tag === 5 && (l = t.stateNode, l !== null && di(l)), t.stateNode = null, t.return = null, t.dependencies = null, t.memoizedProps = null, t.memoizedState = null, t.pendingProps = null, t.stateNode = null, t.updateQueue = null;
  }
  var At = null, Ft = !1;
  function Wl(t, l, e) {
    for (e = e.child; e !== null; )
      pd(t, l, e), e = e.sibling;
  }
  function pd(t, l, e) {
    if (ul && typeof ul.onCommitFiberUnmount == "function")
      try {
        ul.onCommitFiberUnmount(Ra, e);
      } catch {
      }
    switch (e.tag) {
      case 26:
        jt || Nl(e, l), Wl(
          t,
          l,
          e
        ), e.memoizedState ? e.memoizedState.count-- : e.stateNode && (e = e.stateNode, e.parentNode.removeChild(e));
        break;
      case 27:
        jt || Nl(e, l);
        var a = At, u = Ft;
        pe(e.type) && (At = e.stateNode, Ft = !1), Wl(
          t,
          l,
          e
        ), vu(e.stateNode), At = a, Ft = u;
        break;
      case 5:
        jt || Nl(e, l);
      case 6:
        if (a = At, u = Ft, At = null, Wl(
          t,
          l,
          e
        ), At = a, Ft = u, At !== null)
          if (Ft)
            try {
              (At.nodeType === 9 ? At.body : At.nodeName === "HTML" ? At.ownerDocument.body : At).removeChild(e.stateNode);
            } catch (n) {
              mt(
                e,
                l,
                n
              );
            }
          else
            try {
              At.removeChild(e.stateNode);
            } catch (n) {
              mt(
                e,
                l,
                n
              );
            }
        break;
      case 18:
        At !== null && (Ft ? (t = At, rr(
          t.nodeType === 9 ? t.body : t.nodeName === "HTML" ? t.ownerDocument.body : t,
          e.stateNode
        ), Da(t)) : rr(At, e.stateNode));
        break;
      case 4:
        a = At, u = Ft, At = e.stateNode.containerInfo, Ft = !0, Wl(
          t,
          l,
          e
        ), At = a, Ft = u;
        break;
      case 0:
      case 11:
      case 14:
      case 15:
        ye(2, e, l), jt || ye(4, e, l), Wl(
          t,
          l,
          e
        );
        break;
      case 1:
        jt || (Nl(e, l), a = e.stateNode, typeof a.componentWillUnmount == "function" && yd(
          e,
          l,
          a
        )), Wl(
          t,
          l,
          e
        );
        break;
      case 21:
        Wl(
          t,
          l,
          e
        );
        break;
      case 22:
        jt = (a = jt) || e.memoizedState !== null, Wl(
          t,
          l,
          e
        ), jt = a;
        break;
      default:
        Wl(
          t,
          l,
          e
        );
    }
  }
  function Td(t, l) {
    if (l.memoizedState === null && (t = l.alternate, t !== null && (t = t.memoizedState, t !== null))) {
      t = t.dehydrated;
      try {
        Da(t);
      } catch (e) {
        mt(l, l.return, e);
      }
    }
  }
  function zd(t, l) {
    if (l.memoizedState === null && (t = l.alternate, t !== null && (t = t.memoizedState, t !== null && (t = t.dehydrated, t !== null))))
      try {
        Da(t);
      } catch (e) {
        mt(l, l.return, e);
      }
  }
  function G0(t) {
    switch (t.tag) {
      case 31:
      case 13:
      case 19:
        var l = t.stateNode;
        return l === null && (l = t.stateNode = new gd()), l;
      case 22:
        return t = t.stateNode, l = t._retryCache, l === null && (l = t._retryCache = new gd()), l;
      default:
        throw Error(s(435, t.tag));
    }
  }
  function Sn(t, l) {
    var e = G0(t);
    l.forEach(function(a) {
      if (!e.has(a)) {
        e.add(a);
        var u = W0.bind(null, t, a);
        a.then(u, u);
      }
    });
  }
  function It(t, l) {
    var e = l.deletions;
    if (e !== null)
      for (var a = 0; a < e.length; a++) {
        var u = e[a], n = t, i = l, c = i;
        t: for (; c !== null; ) {
          switch (c.tag) {
            case 27:
              if (pe(c.type)) {
                At = c.stateNode, Ft = !1;
                break t;
              }
              break;
            case 5:
              At = c.stateNode, Ft = !1;
              break t;
            case 3:
            case 4:
              At = c.stateNode.containerInfo, Ft = !0;
              break t;
          }
          c = c.return;
        }
        if (At === null) throw Error(s(160));
        pd(n, i, u), At = null, Ft = !1, n = u.alternate, n !== null && (n.return = null), u.return = null;
      }
    if (l.subtreeFlags & 13886)
      for (l = l.child; l !== null; )
        Ad(l, t), l = l.sibling;
  }
  var Dl = null;
  function Ad(t, l) {
    var e = t.alternate, a = t.flags;
    switch (t.tag) {
      case 0:
      case 11:
      case 14:
      case 15:
        It(l, t), Pt(t), a & 4 && (ye(3, t, t.return), iu(3, t), ye(5, t, t.return));
        break;
      case 1:
        It(l, t), Pt(t), a & 512 && (jt || e === null || Nl(e, e.return)), a & 64 && $l && (t = t.updateQueue, t !== null && (a = t.callbacks, a !== null && (e = t.shared.hiddenCallbacks, t.shared.hiddenCallbacks = e === null ? a : e.concat(a))));
        break;
      case 26:
        var u = Dl;
        if (It(l, t), Pt(t), a & 512 && (jt || e === null || Nl(e, e.return)), a & 4) {
          var n = e !== null ? e.memoizedState : null;
          if (a = t.memoizedState, e === null)
            if (a === null)
              if (t.stateNode === null) {
                t: {
                  a = t.type, e = t.memoizedProps, u = u.ownerDocument || u;
                  l: switch (a) {
                    case "title":
                      n = u.getElementsByTagName("title")[0], (!n || n[Ha] || n[Qt] || n.namespaceURI === "http://www.w3.org/2000/svg" || n.hasAttribute("itemprop")) && (n = u.createElement(a), u.head.insertBefore(
                        n,
                        u.querySelector("head > title")
                      )), Lt(n, a, e), n[Qt] = t, Bt(n), a = n;
                      break t;
                    case "link":
                      var i = Ar(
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
                      n = u.createElement(a), Lt(n, a, e), u.head.appendChild(n);
                      break;
                    case "meta":
                      if (i = Ar(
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
                      n = u.createElement(a), Lt(n, a, e), u.head.appendChild(n);
                      break;
                    default:
                      throw Error(s(468, a));
                  }
                  n[Qt] = t, Bt(n), a = n;
                }
                t.stateNode = a;
              } else
                Er(
                  u,
                  t.type,
                  t.stateNode
                );
            else
              t.stateNode = zr(
                u,
                a,
                t.memoizedProps
              );
          else
            n !== a ? (n === null ? e.stateNode !== null && (e = e.stateNode, e.parentNode.removeChild(e)) : n.count--, a === null ? Er(
              u,
              t.type,
              t.stateNode
            ) : zr(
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
        It(l, t), Pt(t), a & 512 && (jt || e === null || Nl(e, e.return)), e !== null && a & 4 && Nc(
          t,
          t.memoizedProps,
          e.memoizedProps
        );
        break;
      case 5:
        if (It(l, t), Pt(t), a & 512 && (jt || e === null || Nl(e, e.return)), t.flags & 32) {
          u = t.stateNode;
          try {
            Fe(u, "");
          } catch (B) {
            mt(t, t.return, B);
          }
        }
        a & 4 && t.stateNode != null && (u = t.memoizedProps, Nc(
          t,
          u,
          e !== null ? e.memoizedProps : u
        )), a & 1024 && (Cc = !0);
        break;
      case 6:
        if (It(l, t), Pt(t), a & 4) {
          if (t.stateNode === null)
            throw Error(s(162));
          a = t.memoizedProps, e = t.stateNode;
          try {
            e.nodeValue = a;
          } catch (B) {
            mt(t, t.return, B);
          }
        }
        break;
      case 3:
        if (Hn = null, u = Dl, Dl = Nn(l.containerInfo), It(l, t), Dl = u, Pt(t), a & 4 && e !== null && e.memoizedState.isDehydrated)
          try {
            Da(l.containerInfo);
          } catch (B) {
            mt(t, t.return, B);
          }
        Cc && (Cc = !1, Ed(t));
        break;
      case 4:
        a = Dl, Dl = Nn(
          t.stateNode.containerInfo
        ), It(l, t), Pt(t), Dl = a;
        break;
      case 12:
        It(l, t), Pt(t);
        break;
      case 31:
        It(l, t), Pt(t), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, Sn(t, a)));
        break;
      case 13:
        It(l, t), Pt(t), t.child.flags & 8192 && t.memoizedState !== null != (e !== null && e.memoizedState !== null) && (pn = al()), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, Sn(t, a)));
        break;
      case 22:
        u = t.memoizedState !== null;
        var o = e !== null && e.memoizedState !== null, g = $l, z = jt;
        if ($l = g || u, jt = z || o, It(l, t), jt = z, $l = g, Pt(t), a & 8192)
          t: for (l = t.stateNode, l._visibility = u ? l._visibility & -2 : l._visibility | 1, u && (e === null || o || $l || jt || Le(t)), e = null, l = t; ; ) {
            if (l.tag === 5 || l.tag === 26) {
              if (e === null) {
                o = e = l;
                try {
                  if (n = o.stateNode, u)
                    i = n.style, typeof i.setProperty == "function" ? i.setProperty("display", "none", "important") : i.display = "none";
                  else {
                    c = o.stateNode;
                    var _ = o.memoizedProps.style, S = _ != null && _.hasOwnProperty("display") ? _.display : null;
                    c.style.display = S == null || typeof S == "boolean" ? "" : ("" + S).trim();
                  }
                } catch (B) {
                  mt(o, o.return, B);
                }
              }
            } else if (l.tag === 6) {
              if (e === null) {
                o = l;
                try {
                  o.stateNode.nodeValue = u ? "" : o.memoizedProps;
                } catch (B) {
                  mt(o, o.return, B);
                }
              }
            } else if (l.tag === 18) {
              if (e === null) {
                o = l;
                try {
                  var b = o.stateNode;
                  u ? yr(b, !0) : yr(o.stateNode, !1);
                } catch (B) {
                  mt(o, o.return, B);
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
        a & 4 && (a = t.updateQueue, a !== null && (e = a.retryQueue, e !== null && (a.retryQueue = null, Sn(t, e))));
        break;
      case 19:
        It(l, t), Pt(t), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, Sn(t, a)));
        break;
      case 30:
        break;
      case 21:
        break;
      default:
        It(l, t), Pt(t);
    }
  }
  function Pt(t) {
    var l = t.flags;
    if (l & 2) {
      try {
        for (var e, a = t.return; a !== null; ) {
          if (hd(a)) {
            e = a;
            break;
          }
          a = a.return;
        }
        if (e == null) throw Error(s(160));
        switch (e.tag) {
          case 27:
            var u = e.stateNode, n = jc(t);
            gn(t, n, u);
            break;
          case 5:
            var i = e.stateNode;
            e.flags & 32 && (Fe(i, ""), e.flags &= -33);
            var c = jc(t);
            gn(t, c, i);
            break;
          case 3:
          case 4:
            var o = e.stateNode.containerInfo, g = jc(t);
            Hc(
              t,
              g,
              o
            );
            break;
          default:
            throw Error(s(161));
        }
      } catch (z) {
        mt(t, t.return, z);
      }
      t.flags &= -3;
    }
    l & 4096 && (t.flags &= -4097);
  }
  function Ed(t) {
    if (t.subtreeFlags & 1024)
      for (t = t.child; t !== null; ) {
        var l = t;
        Ed(l), l.tag === 5 && l.flags & 1024 && l.stateNode.reset(), t = t.sibling;
      }
  }
  function kl(t, l) {
    if (l.subtreeFlags & 8772)
      for (l = l.child; l !== null; )
        Sd(t, l.alternate, l), l = l.sibling;
  }
  function Le(t) {
    for (t = t.child; t !== null; ) {
      var l = t;
      switch (l.tag) {
        case 0:
        case 11:
        case 14:
        case 15:
          ye(4, l, l.return), Le(l);
          break;
        case 1:
          Nl(l, l.return);
          var e = l.stateNode;
          typeof e.componentWillUnmount == "function" && yd(
            l,
            l.return,
            e
          ), Le(l);
          break;
        case 27:
          vu(l.stateNode);
        case 26:
        case 5:
          Nl(l, l.return), Le(l);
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
  function Fl(t, l, e) {
    for (e = e && (l.subtreeFlags & 8772) !== 0, l = l.child; l !== null; ) {
      var a = l.alternate, u = t, n = l, i = n.flags;
      switch (n.tag) {
        case 0:
        case 11:
        case 15:
          Fl(
            u,
            n,
            e
          ), iu(4, n);
          break;
        case 1:
          if (Fl(
            u,
            n,
            e
          ), a = n, u = a.stateNode, typeof u.componentDidMount == "function")
            try {
              u.componentDidMount();
            } catch (g) {
              mt(a, a.return, g);
            }
          if (a = n, u = a.updateQueue, u !== null) {
            var c = a.stateNode;
            try {
              var o = u.shared.hiddenCallbacks;
              if (o !== null)
                for (u.shared.hiddenCallbacks = null, u = 0; u < o.length; u++)
                  to(o[u], c);
            } catch (g) {
              mt(a, a.return, g);
            }
          }
          e && i & 64 && rd(n), cu(n, n.return);
          break;
        case 27:
          vd(n);
        case 26:
        case 5:
          Fl(
            u,
            n,
            e
          ), e && a === null && i & 4 && md(n), cu(n, n.return);
          break;
        case 12:
          Fl(
            u,
            n,
            e
          );
          break;
        case 31:
          Fl(
            u,
            n,
            e
          ), e && i & 4 && Td(u, n);
          break;
        case 13:
          Fl(
            u,
            n,
            e
          ), e && i & 4 && zd(u, n);
          break;
        case 22:
          n.memoizedState === null && Fl(
            u,
            n,
            e
          ), cu(n, n.return);
          break;
        case 30:
          break;
        default:
          Fl(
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
        _d(
          t,
          l,
          e,
          a
        ), l = l.sibling;
  }
  function _d(t, l, e, a) {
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
        ) : (n._visibility |= 2, ga(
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
  function ga(t, l, e, a, u) {
    for (u = u && ((l.subtreeFlags & 10256) !== 0 || !1), l = l.child; l !== null; ) {
      var n = t, i = l, c = e, o = a, g = i.flags;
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
          var z = i.stateNode;
          i.memoizedState !== null ? z._visibility & 2 ? ga(
            n,
            i,
            c,
            o,
            u
          ) : fu(
            n,
            i
          ) : (z._visibility |= 2, ga(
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
  function Sa(t, l, e) {
    if (t.subtreeFlags & su)
      for (t = t.child; t !== null; )
        Md(
          t,
          l,
          e
        ), t = t.sibling;
  }
  function Md(t, l, e) {
    switch (t.tag) {
      case 26:
        Sa(
          t,
          l,
          e
        ), t.flags & su && t.memoizedState !== null && Mm(
          e,
          Dl,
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
        var a = Dl;
        Dl = Nn(t.stateNode.containerInfo), Sa(
          t,
          l,
          e
        ), Dl = a;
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
  function Od(t) {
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
          qt = a, xd(
            a,
            t
          );
        }
      Od(t);
    }
    if (t.subtreeFlags & 10256)
      for (t = t.child; t !== null; )
        Dd(t), t = t.sibling;
  }
  function Dd(t) {
    switch (t.tag) {
      case 0:
      case 11:
      case 15:
        ou(t), t.flags & 2048 && ye(9, t, t.return);
        break;
      case 3:
        ou(t);
        break;
      case 12:
        ou(t);
        break;
      case 22:
        var l = t.stateNode;
        t.memoizedState !== null && l._visibility & 2 && (t.return === null || t.return.tag !== 13) ? (l._visibility &= -3, bn(t)) : ou(t);
        break;
      default:
        ou(t);
    }
  }
  function bn(t) {
    var l = t.deletions;
    if ((t.flags & 16) !== 0) {
      if (l !== null)
        for (var e = 0; e < l.length; e++) {
          var a = l[e];
          qt = a, xd(
            a,
            t
          );
        }
      Od(t);
    }
    for (t = t.child; t !== null; ) {
      switch (l = t, l.tag) {
        case 0:
        case 11:
        case 15:
          ye(8, l, l.return), bn(l);
          break;
        case 22:
          e = l.stateNode, e._visibility & 2 && (e._visibility &= -3, bn(l));
          break;
        default:
          bn(l);
      }
      t = t.sibling;
    }
  }
  function xd(t, l) {
    for (; qt !== null; ) {
      var e = qt;
      switch (e.tag) {
        case 0:
        case 11:
        case 15:
          ye(8, e, l);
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
      if (a = e.child, a !== null) a.return = e, qt = a;
      else
        t: for (e = t; qt !== null; ) {
          a = qt;
          var u = a.sibling, n = a.return;
          if (bd(a), a === e) {
            qt = null;
            break t;
          }
          if (u !== null) {
            u.return = n, qt = u;
            break t;
          }
          qt = n;
        }
    }
  }
  var X0 = {
    getCacheForType: function(t) {
      var l = Xt(Ut), e = l.data.get(t);
      return e === void 0 && (e = t(), l.data.set(t, e)), e;
    },
    cacheSignal: function() {
      return Xt(Ut).controller.signal;
    }
  }, Z0 = typeof WeakMap == "function" ? WeakMap : Map, ft = 0, St = null, P = null, lt = 0, yt = 0, ol = null, me = !1, ba = !1, Yc = !1, Il = 0, Mt = 0, he = 0, Ve = 0, Qc = 0, dl = 0, pa = 0, du = null, tl = null, Gc = !1, pn = 0, Ud = 0, Tn = 1 / 0, zn = null, ve = null, Ht = 0, ge = null, Ta = null, Pl = 0, Xc = 0, Zc = null, Rd = null, ru = 0, Lc = null;
  function rl() {
    return (ft & 2) !== 0 && lt !== 0 ? lt & -lt : m.T !== null ? Wc() : Jf();
  }
  function Nd() {
    if (dl === 0)
      if ((lt & 536870912) === 0 || at) {
        var t = xu;
        xu <<= 1, (xu & 3932160) === 0 && (xu = 262144), dl = t;
      } else dl = 536870912;
    return t = fl.current, t !== null && (t.flags |= 32), dl;
  }
  function ll(t, l, e) {
    (t === St && (yt === 2 || yt === 9) || t.cancelPendingCommit !== null) && (za(t, 0), Se(
      t,
      lt,
      dl,
      !1
    )), ja(t, e), ((ft & 2) === 0 || t !== St) && (t === St && ((ft & 2) === 0 && (Ve |= e), Mt === 4 && Se(
      t,
      lt,
      dl,
      !1
    )), jl(t));
  }
  function jd(t, l, e) {
    if ((ft & 6) !== 0) throw Error(s(327));
    var a = !e && (l & 127) === 0 && (l & t.expiredLanes) === 0 || Na(t, l), u = a ? K0(t, l) : Kc(t, l, !0), n = a;
    do {
      if (u === 0) {
        ba && !a && Se(t, l, 0, !1);
        break;
      } else {
        if (e = t.current.alternate, n && !L0(e)) {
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
              u = du;
              var o = c.current.memoizedState.isDehydrated;
              if (o && (za(c, i).flags |= 256), i = Kc(
                c,
                i,
                !1
              ), i !== 2) {
                if (Yc && !o) {
                  c.errorRecoveryDisabledLanes |= n, Ve |= n, u = 4;
                  break t;
                }
                n = tl, tl = u, n !== null && (tl === null ? tl = n : tl.push.apply(
                  tl,
                  n
                ));
              }
              u = i;
            }
            if (n = !1, u !== 2) continue;
          }
        }
        if (u === 1) {
          za(t, 0), Se(t, l, 0, !0);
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
              Se(
                a,
                l,
                dl,
                !me
              );
              break t;
            case 2:
              tl = null;
              break;
            case 3:
            case 5:
              break;
            default:
              throw Error(s(329));
          }
          if ((l & 62914560) === l && (u = pn + 300 - al(), 10 < u)) {
            if (Se(
              a,
              l,
              dl,
              !me
            ), Ru(a, 0, !0) !== 0) break t;
            Pl = l, a.timeoutHandle = or(
              Hd.bind(
                null,
                a,
                e,
                tl,
                zn,
                Gc,
                l,
                dl,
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
            break t;
          }
          Hd(
            a,
            e,
            tl,
            zn,
            Gc,
            l,
            dl,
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
    jl(t);
  }
  function Hd(t, l, e, a, u, n, i, c, o, g, z, _, S, b) {
    if (t.timeoutHandle = -1, _ = l.subtreeFlags, _ & 8192 || (_ & 16785408) === 16785408) {
      _ = {
        stylesheets: null,
        count: 0,
        imgCount: 0,
        imgBytes: 0,
        suspenseyImages: [],
        waitingForImages: !0,
        waitingForViewTransition: !1,
        unsuspend: Yl
      }, Md(
        l,
        n,
        _
      );
      var B = (n & 62914560) === n ? pn - al() : (n & 4194048) === n ? Ud - al() : 0;
      if (B = Om(
        _,
        B
      ), B !== null) {
        Pl = n, t.cancelPendingCommit = B(
          Zd.bind(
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
            z,
            _,
            null,
            S,
            b
          )
        ), Se(t, n, i, !g);
        return;
      }
    }
    Zd(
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
  function L0(t) {
    for (var l = t; ; ) {
      var e = l.tag;
      if ((e === 0 || e === 11 || e === 15) && l.flags & 16384 && (e = l.updateQueue, e !== null && (e = e.stores, e !== null)))
        for (var a = 0; a < e.length; a++) {
          var u = e[a], n = u.getSnapshot;
          u = u.value;
          try {
            if (!il(n(), u)) return !1;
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
  function Se(t, l, e, a) {
    l &= ~Qc, l &= ~Ve, t.suspendedLanes |= l, t.pingedLanes &= ~l, a && (t.warmLanes |= l), a = t.expirationTimes;
    for (var u = l; 0 < u; ) {
      var n = 31 - nl(u), i = 1 << n;
      a[n] = -1, u &= ~i;
    }
    e !== 0 && Lf(t, e, l);
  }
  function An() {
    return (ft & 6) === 0 ? (yu(0), !1) : !0;
  }
  function Vc() {
    if (P !== null) {
      if (yt === 0)
        var t = P.return;
      else
        t = P, Zl = Ce = null, ic(t), ra = null, Wa = 0, t = P;
      for (; t !== null; )
        dd(t.alternate, t), t = t.return;
      P = null;
    }
  }
  function za(t, l) {
    var e = t.timeoutHandle;
    e !== -1 && (t.timeoutHandle = -1, sm(e)), e = t.cancelPendingCommit, e !== null && (t.cancelPendingCommit = null, e()), Pl = 0, Vc(), St = t, P = e = Gl(t.current, null), lt = l, yt = 0, ol = null, me = !1, ba = Na(t, l), Yc = !1, pa = dl = Qc = Ve = he = Mt = 0, tl = du = null, Gc = !1, (l & 8) !== 0 && (l |= l & 32);
    var a = t.entangledLanes;
    if (a !== 0)
      for (t = t.entanglements, a &= l; 0 < a; ) {
        var u = 31 - nl(a), n = 1 << u;
        l |= t[u], a &= ~n;
      }
    return Il = l, Lu(), e;
  }
  function Cd(t, l) {
    w = null, m.H = au, l === da || l === Fu ? (l = ks(), yt = 3) : l === $i ? (l = ks(), yt = 4) : yt = l === zc ? 8 : l !== null && typeof l == "object" && typeof l.then == "function" ? 6 : 1, ol = l, P === null && (Mt = 1, rn(
      t,
      Sl(l, t.current)
    ));
  }
  function Bd() {
    var t = fl.current;
    return t === null ? !0 : (lt & 4194048) === lt ? zl === null : (lt & 62914560) === lt || (lt & 536870912) !== 0 ? t === zl : !1;
  }
  function qd() {
    var t = m.H;
    return m.H = au, t === null ? au : t;
  }
  function Yd() {
    var t = m.A;
    return m.A = X0, t;
  }
  function En() {
    Mt = 4, me || (lt & 4194048) !== lt && fl.current !== null || (ba = !0), (he & 134217727) === 0 && (Ve & 134217727) === 0 || St === null || Se(
      St,
      lt,
      dl,
      !1
    );
  }
  function Kc(t, l, e) {
    var a = ft;
    ft |= 2;
    var u = qd(), n = Yd();
    (St !== t || lt !== l) && (zn = null, za(t, l)), l = !1;
    var i = Mt;
    t: do
      try {
        if (yt !== 0 && P !== null) {
          var c = P, o = ol;
          switch (yt) {
            case 8:
              Vc(), i = 6;
              break t;
            case 3:
            case 2:
            case 9:
            case 6:
              fl.current === null && (l = !0);
              var g = yt;
              if (yt = 0, ol = null, Aa(t, c, o, g), e && ba) {
                i = 0;
                break t;
              }
              break;
            default:
              g = yt, yt = 0, ol = null, Aa(t, c, o, g);
          }
        }
        V0(), i = Mt;
        break;
      } catch (z) {
        Cd(t, z);
      }
    while (!0);
    return l && t.shellSuspendCounter++, Zl = Ce = null, ft = a, m.H = u, m.A = n, P === null && (St = null, lt = 0, Lu()), i;
  }
  function V0() {
    for (; P !== null; ) Qd(P);
  }
  function K0(t, l) {
    var e = ft;
    ft |= 2;
    var a = qd(), u = Yd();
    St !== t || lt !== l ? (zn = null, Tn = al() + 500, za(t, l)) : ba = Na(
      t,
      l
    );
    t: do
      try {
        if (yt !== 0 && P !== null) {
          l = P;
          var n = ol;
          l: switch (yt) {
            case 1:
              yt = 0, ol = null, Aa(t, l, n, 1);
              break;
            case 2:
            case 9:
              if ($s(n)) {
                yt = 0, ol = null, Gd(l);
                break;
              }
              l = function() {
                yt !== 2 && yt !== 9 || St !== t || (yt = 7), jl(t);
              }, n.then(l, l);
              break t;
            case 3:
              yt = 7;
              break t;
            case 4:
              yt = 5;
              break t;
            case 7:
              $s(n) ? (yt = 0, ol = null, Gd(l)) : (yt = 0, ol = null, Aa(t, l, n, 7));
              break;
            case 5:
              var i = null;
              switch (P.tag) {
                case 26:
                  i = P.memoizedState;
                case 5:
                case 27:
                  var c = P;
                  if (i ? _r(i) : c.stateNode.complete) {
                    yt = 0, ol = null;
                    var o = c.sibling;
                    if (o !== null) P = o;
                    else {
                      var g = c.return;
                      g !== null ? (P = g, _n(g)) : P = null;
                    }
                    break l;
                  }
              }
              yt = 0, ol = null, Aa(t, l, n, 5);
              break;
            case 6:
              yt = 0, ol = null, Aa(t, l, n, 6);
              break;
            case 8:
              Vc(), Mt = 6;
              break t;
            default:
              throw Error(s(462));
          }
        }
        J0();
        break;
      } catch (z) {
        Cd(t, z);
      }
    while (!0);
    return Zl = Ce = null, m.H = a, m.A = u, ft = e, P !== null ? 0 : (St = null, lt = 0, Lu(), Mt);
  }
  function J0() {
    for (; P !== null && !hy(); )
      Qd(P);
  }
  function Qd(t) {
    var l = sd(t.alternate, t, Il);
    t.memoizedProps = t.pendingProps, l === null ? _n(t) : P = l;
  }
  function Gd(t) {
    var l = t, e = l.alternate;
    switch (l.tag) {
      case 15:
      case 0:
        l = ad(
          e,
          l,
          l.pendingProps,
          l.type,
          void 0,
          lt
        );
        break;
      case 11:
        l = ad(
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
        dd(e, l), l = P = qs(l, Il), l = sd(e, l, Il);
    }
    t.memoizedProps = t.pendingProps, l === null ? _n(t) : P = l;
  }
  function Aa(t, l, e, a) {
    Zl = Ce = null, ic(l), ra = null, Wa = 0;
    var u = l.return;
    try {
      if (H0(
        t,
        u,
        l,
        e,
        lt
      )) {
        Mt = 1, rn(
          t,
          Sl(e, t.current)
        ), P = null;
        return;
      }
    } catch (n) {
      if (u !== null) throw P = u, n;
      Mt = 1, rn(
        t,
        Sl(e, t.current)
      ), P = null;
      return;
    }
    l.flags & 32768 ? (at || a === 1 ? t = !0 : ba || (lt & 536870912) !== 0 ? t = !1 : (me = t = !0, (a === 2 || a === 9 || a === 3 || a === 6) && (a = fl.current, a !== null && a.tag === 13 && (a.flags |= 16384))), Xd(l, t)) : _n(l);
  }
  function _n(t) {
    var l = t;
    do {
      if ((l.flags & 32768) !== 0) {
        Xd(
          l,
          me
        );
        return;
      }
      t = l.return;
      var e = q0(
        l.alternate,
        l,
        Il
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
    Mt === 0 && (Mt = 5);
  }
  function Xd(t, l) {
    do {
      var e = Y0(t.alternate, t);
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
    Mt = 6, P = null;
  }
  function Zd(t, l, e, a, u, n, i, c, o) {
    t.cancelPendingCommit = null;
    do
      Mn();
    while (Ht !== 0);
    if ((ft & 6) !== 0) throw Error(s(327));
    if (l !== null) {
      if (l === t.current) throw Error(s(177));
      if (n = l.lanes | l.childLanes, n |= ji, _y(
        t,
        e,
        n,
        i,
        c,
        o
      ), t === St && (P = St = null, lt = 0), Ta = l, ge = t, Pl = e, Xc = n, Zc = u, Rd = a, (l.subtreeFlags & 10256) !== 0 || (l.flags & 10256) !== 0 ? (t.callbackNode = null, t.callbackPriority = 0, k0(Ou, function() {
        return wd(), null;
      })) : (t.callbackNode = null, t.callbackPriority = 0), a = (l.flags & 13878) !== 0, (l.subtreeFlags & 13878) !== 0 || a) {
        a = m.T, m.T = null, u = O.p, O.p = 2, i = ft, ft |= 4;
        try {
          Q0(t, l, e);
        } finally {
          ft = i, O.p = u, m.T = a;
        }
      }
      Ht = 1, Ld(), Vd(), Kd();
    }
  }
  function Ld() {
    if (Ht === 1) {
      Ht = 0;
      var t = ge, l = Ta, e = (l.flags & 13878) !== 0;
      if ((l.subtreeFlags & 13878) !== 0 || e) {
        e = m.T, m.T = null;
        var a = O.p;
        O.p = 2;
        var u = ft;
        ft |= 4;
        try {
          Ad(l, t);
          var n = af, i = Ds(t.containerInfo), c = n.focusedElem, o = n.selectionRange;
          if (i !== c && c && c.ownerDocument && Os(
            c.ownerDocument.documentElement,
            c
          )) {
            if (o !== null && Di(c)) {
              var g = o.start, z = o.end;
              if (z === void 0 && (z = g), "selectionStart" in c)
                c.selectionStart = g, c.selectionEnd = Math.min(
                  z,
                  c.value.length
                );
              else {
                var _ = c.ownerDocument || document, S = _ && _.defaultView || window;
                if (S.getSelection) {
                  var b = S.getSelection(), B = c.textContent.length, L = Math.min(o.start, B), gt = o.end === void 0 ? L : Math.min(o.end, B);
                  !b.extend && L > gt && (i = gt, gt = L, L = i);
                  var h = Ms(
                    c,
                    L
                  ), r = Ms(
                    c,
                    gt
                  );
                  if (h && r && (b.rangeCount !== 1 || b.anchorNode !== h.node || b.anchorOffset !== h.offset || b.focusNode !== r.node || b.focusOffset !== r.offset)) {
                    var v = _.createRange();
                    v.setStart(h.node, h.offset), b.removeAllRanges(), L > gt ? (b.addRange(v), b.extend(r.node, r.offset)) : (v.setEnd(r.node, r.offset), b.addRange(v));
                  }
                }
              }
            }
            for (_ = [], b = c; b = b.parentNode; )
              b.nodeType === 1 && _.push({
                element: b,
                left: b.scrollLeft,
                top: b.scrollTop
              });
            for (typeof c.focus == "function" && c.focus(), c = 0; c < _.length; c++) {
              var A = _[c];
              A.element.scrollLeft = A.left, A.element.scrollTop = A.top;
            }
          }
          Yn = !!ef, af = ef = null;
        } finally {
          ft = u, O.p = a, m.T = e;
        }
      }
      t.current = l, Ht = 2;
    }
  }
  function Vd() {
    if (Ht === 2) {
      Ht = 0;
      var t = ge, l = Ta, e = (l.flags & 8772) !== 0;
      if ((l.subtreeFlags & 8772) !== 0 || e) {
        e = m.T, m.T = null;
        var a = O.p;
        O.p = 2;
        var u = ft;
        ft |= 4;
        try {
          Sd(t, l.alternate, l);
        } finally {
          ft = u, O.p = a, m.T = e;
        }
      }
      Ht = 3;
    }
  }
  function Kd() {
    if (Ht === 4 || Ht === 3) {
      Ht = 0, vy();
      var t = ge, l = Ta, e = Pl, a = Rd;
      (l.subtreeFlags & 10256) !== 0 || (l.flags & 10256) !== 0 ? Ht = 5 : (Ht = 0, Ta = ge = null, Jd(t, t.pendingLanes));
      var u = t.pendingLanes;
      if (u === 0 && (ve = null), si(e), l = l.stateNode, ul && typeof ul.onCommitFiberRoot == "function")
        try {
          ul.onCommitFiberRoot(
            Ra,
            l,
            void 0,
            (l.current.flags & 128) === 128
          );
        } catch {
        }
      if (a !== null) {
        l = m.T, u = O.p, O.p = 2, m.T = null;
        try {
          for (var n = t.onRecoverableError, i = 0; i < a.length; i++) {
            var c = a[i];
            n(c.value, {
              componentStack: c.stack
            });
          }
        } finally {
          m.T = l, O.p = u;
        }
      }
      (Pl & 3) !== 0 && Mn(), jl(t), u = t.pendingLanes, (e & 261930) !== 0 && (u & 42) !== 0 ? t === Lc ? ru++ : (ru = 0, Lc = t) : ru = 0, yu(0);
    }
  }
  function Jd(t, l) {
    (t.pooledCacheLanes &= l) === 0 && (l = t.pooledCache, l != null && (t.pooledCache = null, wa(l)));
  }
  function Mn() {
    return Ld(), Vd(), Kd(), wd();
  }
  function wd() {
    if (Ht !== 5) return !1;
    var t = ge, l = Xc;
    Xc = 0;
    var e = si(Pl), a = m.T, u = O.p;
    try {
      O.p = 32 > e ? 32 : e, m.T = null, e = Zc, Zc = null;
      var n = ge, i = Pl;
      if (Ht = 0, Ta = ge = null, Pl = 0, (ft & 6) !== 0) throw Error(s(331));
      var c = ft;
      if (ft |= 4, Dd(n.current), _d(
        n,
        n.current,
        i,
        e
      ), ft = c, yu(0, !1), ul && typeof ul.onPostCommitFiberRoot == "function")
        try {
          ul.onPostCommitFiberRoot(Ra, n);
        } catch {
        }
      return !0;
    } finally {
      O.p = u, m.T = a, Jd(t, l);
    }
  }
  function $d(t, l, e) {
    l = Sl(e, l), l = Tc(t.stateNode, l, 2), t = oe(t, l, 2), t !== null && (ja(t, 2), jl(t));
  }
  function mt(t, l, e) {
    if (t.tag === 3)
      $d(t, t, e);
    else
      for (; l !== null; ) {
        if (l.tag === 3) {
          $d(
            l,
            t,
            e
          );
          break;
        } else if (l.tag === 1) {
          var a = l.stateNode;
          if (typeof l.type.getDerivedStateFromError == "function" || typeof a.componentDidCatch == "function" && (ve === null || !ve.has(a))) {
            t = Sl(e, t), e = Wo(2), a = oe(l, e, 2), a !== null && (ko(
              e,
              a,
              l,
              t
            ), ja(a, 2), jl(a));
            break;
          }
        }
        l = l.return;
      }
  }
  function Jc(t, l, e) {
    var a = t.pingCache;
    if (a === null) {
      a = t.pingCache = new Z0();
      var u = /* @__PURE__ */ new Set();
      a.set(l, u);
    } else
      u = a.get(l), u === void 0 && (u = /* @__PURE__ */ new Set(), a.set(l, u));
    u.has(e) || (Yc = !0, u.add(e), t = w0.bind(null, t, l, e), l.then(t, t));
  }
  function w0(t, l, e) {
    var a = t.pingCache;
    a !== null && a.delete(l), t.pingedLanes |= t.suspendedLanes & e, t.warmLanes &= ~e, St === t && (lt & e) === e && (Mt === 4 || Mt === 3 && (lt & 62914560) === lt && 300 > al() - pn ? (ft & 2) === 0 && za(t, 0) : Qc |= e, pa === lt && (pa = 0)), jl(t);
  }
  function Wd(t, l) {
    l === 0 && (l = Zf()), t = Ne(t, l), t !== null && (ja(t, l), jl(t));
  }
  function $0(t) {
    var l = t.memoizedState, e = 0;
    l !== null && (e = l.retryLane), Wd(t, e);
  }
  function W0(t, l) {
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
    a !== null && a.delete(l), Wd(t, e);
  }
  function k0(t, l) {
    return ni(t, l);
  }
  var On = null, Ea = null, wc = !1, Dn = !1, $c = !1, be = 0;
  function jl(t) {
    t !== Ea && t.next === null && (Ea === null ? On = Ea = t : Ea = Ea.next = t), Dn = !0, wc || (wc = !0, I0());
  }
  function yu(t, l) {
    if (!$c && Dn) {
      $c = !0;
      do
        for (var e = !1, a = On; a !== null; ) {
          if (t !== 0) {
            var u = a.pendingLanes;
            if (u === 0) var n = 0;
            else {
              var i = a.suspendedLanes, c = a.pingedLanes;
              n = (1 << 31 - nl(42 | t) + 1) - 1, n &= u & ~(i & ~c), n = n & 201326741 ? n & 201326741 | 1 : n ? n | 2 : 0;
            }
            n !== 0 && (e = !0, Pd(a, n));
          } else
            n = lt, n = Ru(
              a,
              a === St ? n : 0,
              a.cancelPendingCommit !== null || a.timeoutHandle !== -1
            ), (n & 3) === 0 || Na(a, n) || (e = !0, Pd(a, n));
          a = a.next;
        }
      while (e);
      $c = !1;
    }
  }
  function F0() {
    kd();
  }
  function kd() {
    Dn = wc = !1;
    var t = 0;
    be !== 0 && fm() && (t = be);
    for (var l = al(), e = null, a = On; a !== null; ) {
      var u = a.next, n = Fd(a, l);
      n === 0 ? (a.next = null, e === null ? On = u : e.next = u, u === null && (Ea = e)) : (e = a, (t !== 0 || (n & 3) !== 0) && (Dn = !0)), a = u;
    }
    Ht !== 0 && Ht !== 5 || yu(t), be !== 0 && (be = 0);
  }
  function Fd(t, l) {
    for (var e = t.suspendedLanes, a = t.pingedLanes, u = t.expirationTimes, n = t.pendingLanes & -62914561; 0 < n; ) {
      var i = 31 - nl(n), c = 1 << i, o = u[i];
      o === -1 ? ((c & e) === 0 || (c & a) !== 0) && (u[i] = Ey(c, l)) : o <= l && (t.expiredLanes |= c), n &= ~c;
    }
    if (l = St, e = lt, e = Ru(
      t,
      t === l ? e : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), a = t.callbackNode, e === 0 || t === l && (yt === 2 || yt === 9) || t.cancelPendingCommit !== null)
      return a !== null && a !== null && ii(a), t.callbackNode = null, t.callbackPriority = 0;
    if ((e & 3) === 0 || Na(t, e)) {
      if (l = e & -e, l === t.callbackPriority) return l;
      switch (a !== null && ii(a), si(e)) {
        case 2:
        case 8:
          e = Gf;
          break;
        case 32:
          e = Ou;
          break;
        case 268435456:
          e = Xf;
          break;
        default:
          e = Ou;
      }
      return a = Id.bind(null, t), e = ni(e, a), t.callbackPriority = l, t.callbackNode = e, l;
    }
    return a !== null && a !== null && ii(a), t.callbackPriority = 2, t.callbackNode = null, 2;
  }
  function Id(t, l) {
    if (Ht !== 0 && Ht !== 5)
      return t.callbackNode = null, t.callbackPriority = 0, null;
    var e = t.callbackNode;
    if (Mn() && t.callbackNode !== e)
      return null;
    var a = lt;
    return a = Ru(
      t,
      t === St ? a : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), a === 0 ? null : (jd(t, a, l), Fd(t, al()), t.callbackNode != null && t.callbackNode === e ? Id.bind(null, t) : null);
  }
  function Pd(t, l) {
    if (Mn()) return null;
    jd(t, l, !0);
  }
  function I0() {
    om(function() {
      (ft & 6) !== 0 ? ni(
        Qf,
        F0
      ) : kd();
    });
  }
  function Wc() {
    if (be === 0) {
      var t = sa;
      t === 0 && (t = Du, Du <<= 1, (Du & 261888) === 0 && (Du = 256)), be = t;
    }
    return be;
  }
  function tr(t) {
    return t == null || typeof t == "symbol" || typeof t == "boolean" ? null : typeof t == "function" ? t : Cu("" + t);
  }
  function lr(t, l) {
    var e = l.ownerDocument.createElement("input");
    return e.name = l.name, e.value = l.value, t.id && e.setAttribute("form", t.id), l.parentNode.insertBefore(e, l), t = new FormData(t), e.parentNode.removeChild(e), t;
  }
  function P0(t, l, e, a, u) {
    if (l === "submit" && e && e.stateNode === u) {
      var n = tr(
        (u[Wt] || null).action
      ), i = a.submitter;
      i && (l = (l = i[Wt] || null) ? tr(l.formAction) : i.getAttribute("formAction"), l !== null && (n = l, i = null));
      var c = new Qu(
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
    var Fc = Ni[kc], tm = Fc.toLowerCase(), lm = Fc[0].toUpperCase() + Fc.slice(1);
    Ol(
      tm,
      "on" + lm
    );
  }
  Ol(Rs, "onAnimationEnd"), Ol(Ns, "onAnimationIteration"), Ol(js, "onAnimationStart"), Ol("dblclick", "onDoubleClick"), Ol("focusin", "onFocus"), Ol("focusout", "onBlur"), Ol(g0, "onTransitionRun"), Ol(S0, "onTransitionStart"), Ol(b0, "onTransitionCancel"), Ol(Hs, "onTransitionEnd"), We("onMouseEnter", ["mouseout", "mouseover"]), We("onMouseLeave", ["mouseout", "mouseover"]), We("onPointerEnter", ["pointerout", "pointerover"]), We("onPointerLeave", ["pointerout", "pointerover"]), De(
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
  ), em = new Set(
    "beforetoggle cancel close invalid load scroll scrollend toggle".split(" ").concat(mu)
  );
  function er(t, l) {
    l = (l & 4) !== 0;
    for (var e = 0; e < t.length; e++) {
      var a = t[e], u = a.event;
      a = a.listeners;
      t: {
        var n = void 0;
        if (l)
          for (var i = a.length - 1; 0 <= i; i--) {
            var c = a[i], o = c.instance, g = c.currentTarget;
            if (c = c.listener, o !== n && u.isPropagationStopped())
              break t;
            n = c, u.currentTarget = g;
            try {
              n(u);
            } catch (z) {
              Zu(z);
            }
            u.currentTarget = null, n = o;
          }
        else
          for (i = 0; i < a.length; i++) {
            if (c = a[i], o = c.instance, g = c.currentTarget, c = c.listener, o !== n && u.isPropagationStopped())
              break t;
            n = c, u.currentTarget = g;
            try {
              n(u);
            } catch (z) {
              Zu(z);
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
    e.has(a) || (ar(l, t, 2, !1), e.add(a));
  }
  function Ic(t, l, e) {
    var a = 0;
    l && (a |= 4), ar(
      e,
      t,
      a,
      l
    );
  }
  var xn = "_reactListening" + Math.random().toString(36).slice(2);
  function Pc(t) {
    if (!t[xn]) {
      t[xn] = !0, Wf.forEach(function(e) {
        e !== "selectionchange" && (em.has(e) || Ic(e, !1, t), Ic(e, !0, t));
      });
      var l = t.nodeType === 9 ? t : t.ownerDocument;
      l === null || l[xn] || (l[xn] = !0, Ic("selectionchange", !1, l));
    }
  }
  function ar(t, l, e, a) {
    switch (Nr(l)) {
      case 2:
        var u = Um;
        break;
      case 8:
        u = Rm;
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
            if (i = Je(c), i === null) return;
            if (o = i.tag, o === 5 || o === 6 || o === 26 || o === 27) {
              a = n = i;
              continue t;
            }
            c = c.parentNode;
          }
        }
        a = a.return;
      }
    cs(function() {
      var g = n, z = gi(e), _ = [];
      t: {
        var S = Cs.get(t);
        if (S !== void 0) {
          var b = Qu, B = t;
          switch (t) {
            case "keypress":
              if (qu(e) === 0) break t;
            case "keydown":
            case "keyup":
              b = Wy;
              break;
            case "focusin":
              B = "focus", b = Ai;
              break;
            case "focusout":
              B = "blur", b = Ai;
              break;
            case "beforeblur":
            case "afterblur":
              b = Ai;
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
              b = os;
              break;
            case "drag":
            case "dragend":
            case "dragenter":
            case "dragexit":
            case "dragleave":
            case "dragover":
            case "dragstart":
            case "drop":
              b = qy;
              break;
            case "touchcancel":
            case "touchend":
            case "touchmove":
            case "touchstart":
              b = Iy;
              break;
            case Rs:
            case Ns:
            case js:
              b = Gy;
              break;
            case Hs:
              b = t0;
              break;
            case "scroll":
            case "scrollend":
              b = Cy;
              break;
            case "wheel":
              b = e0;
              break;
            case "copy":
            case "cut":
            case "paste":
              b = Zy;
              break;
            case "gotpointercapture":
            case "lostpointercapture":
            case "pointercancel":
            case "pointerdown":
            case "pointermove":
            case "pointerout":
            case "pointerover":
            case "pointerup":
              b = rs;
              break;
            case "toggle":
            case "beforetoggle":
              b = u0;
          }
          var L = (l & 4) !== 0, gt = !L && (t === "scroll" || t === "scrollend"), h = L ? S !== null ? S + "Capture" : null : S;
          L = [];
          for (var r = g, v; r !== null; ) {
            var A = r;
            if (v = A.stateNode, A = A.tag, A !== 5 && A !== 26 && A !== 27 || v === null || h === null || (A = Ba(r, h), A != null && L.push(
              hu(r, A, v)
            )), gt) break;
            r = r.return;
          }
          0 < L.length && (S = new b(
            S,
            B,
            null,
            e,
            z
          ), _.push({ event: S, listeners: L }));
        }
      }
      if ((l & 7) === 0) {
        t: {
          if (S = t === "mouseover" || t === "pointerover", b = t === "mouseout" || t === "pointerout", S && e !== vi && (B = e.relatedTarget || e.fromElement) && (Je(B) || B[Ke]))
            break t;
          if ((b || S) && (S = z.window === z ? z : (S = z.ownerDocument) ? S.defaultView || S.parentWindow : window, b ? (B = e.relatedTarget || e.toElement, b = g, B = B ? Je(B) : null, B !== null && (gt = H(B), L = B.tag, B !== gt || L !== 5 && L !== 27 && L !== 6) && (B = null)) : (b = null, B = g), b !== B)) {
            if (L = os, A = "onMouseLeave", h = "onMouseEnter", r = "mouse", (t === "pointerout" || t === "pointerover") && (L = rs, A = "onPointerLeave", h = "onPointerEnter", r = "pointer"), gt = b == null ? S : Ca(b), v = B == null ? S : Ca(B), S = new L(
              A,
              r + "leave",
              b,
              e,
              z
            ), S.target = gt, S.relatedTarget = v, A = null, Je(z) === g && (L = new L(
              h,
              r + "enter",
              B,
              e,
              z
            ), L.target = v, L.relatedTarget = gt, A = L), gt = A, b && B)
              l: {
                for (L = am, h = b, r = B, v = 0, A = h; A; A = L(A))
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
                    break l;
                  }
                  h = L(h), r = L(r);
                }
                L = null;
              }
            else L = null;
            b !== null && ur(
              _,
              S,
              b,
              L,
              !1
            ), B !== null && gt !== null && ur(
              _,
              gt,
              B,
              L,
              !0
            );
          }
        }
        t: {
          if (S = g ? Ca(g) : window, b = S.nodeName && S.nodeName.toLowerCase(), b === "select" || b === "input" && S.type === "file")
            var nt = ps;
          else if (Ss(S))
            if (Ts)
              nt = m0;
            else {
              nt = r0;
              var Y = d0;
            }
          else
            b = S.nodeName, !b || b.toLowerCase() !== "input" || S.type !== "checkbox" && S.type !== "radio" ? g && hi(g.elementType) && (nt = ps) : nt = y0;
          if (nt && (nt = nt(t, g))) {
            bs(
              _,
              nt,
              e,
              z
            );
            break t;
          }
          Y && Y(t, S, g), t === "focusout" && g && S.type === "number" && g.memoizedProps.value != null && mi(S, "number", S.value);
        }
        switch (Y = g ? Ca(g) : window, t) {
          case "focusin":
            (Ss(Y) || Y.contentEditable === "true") && (la = Y, xi = g, Va = null);
            break;
          case "focusout":
            Va = xi = la = null;
            break;
          case "mousedown":
            Ui = !0;
            break;
          case "contextmenu":
          case "mouseup":
          case "dragend":
            Ui = !1, xs(_, e, z);
            break;
          case "selectionchange":
            if (v0) break;
          case "keydown":
          case "keyup":
            xs(_, e, z);
        }
        var k;
        if (_i)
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
          ta ? vs(t, e) && (et = "onCompositionEnd") : t === "keydown" && e.keyCode === 229 && (et = "onCompositionStart");
        et && (ys && e.locale !== "ko" && (ta || et !== "onCompositionStart" ? et === "onCompositionEnd" && ta && (k = fs()) : (ae = z, pi = "value" in ae ? ae.value : ae.textContent, ta = !0)), Y = Un(g, et), 0 < Y.length && (et = new ds(
          et,
          t,
          null,
          e,
          z
        ), _.push({ event: et, listeners: Y }), k ? et.data = k : (k = gs(e), k !== null && (et.data = k)))), (k = i0 ? c0(t, e) : f0(t, e)) && (et = Un(g, "onBeforeInput"), 0 < et.length && (Y = new ds(
          "onBeforeInput",
          "beforeinput",
          null,
          e,
          z
        ), _.push({
          event: Y,
          listeners: et
        }), Y.data = k)), P0(
          _,
          t,
          g,
          e,
          z
        );
      }
      er(_, l);
    });
  }
  function hu(t, l, e) {
    return {
      instance: t,
      listener: l,
      currentTarget: e
    };
  }
  function Un(t, l) {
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
  function am(t) {
    if (t === null) return null;
    do
      t = t.return;
    while (t && t.tag !== 5 && t.tag !== 27);
    return t || null;
  }
  function ur(t, l, e, a, u) {
    for (var n = l._reactName, i = []; e !== null && e !== a; ) {
      var c = e, o = c.alternate, g = c.stateNode;
      if (c = c.tag, o !== null && o === a) break;
      c !== 5 && c !== 26 && c !== 27 || g === null || (o = g, u ? (g = Ba(e, n), g != null && i.unshift(
        hu(e, g, o)
      )) : u || (g = Ba(e, n), g != null && i.push(
        hu(e, g, o)
      ))), e = e.return;
    }
    i.length !== 0 && t.push({ event: l, listeners: i });
  }
  var um = /\r\n?/g, nm = /\u0000|\uFFFD/g;
  function nr(t) {
    return (typeof t == "string" ? t : "" + t).replace(um, `
`).replace(nm, "");
  }
  function ir(t, l) {
    return l = nr(l), nr(t) === l;
  }
  function vt(t, l, e, a, u, n) {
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
        ns(t, a, n);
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
        a = Cu("" + a), t.setAttribute(e, a);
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
          typeof n == "function" && (e === "formAction" ? (l !== "input" && vt(t, l, "name", u.name, u, null), vt(
            t,
            l,
            "formEncType",
            u.formEncType,
            u,
            null
          ), vt(
            t,
            l,
            "formMethod",
            u.formMethod,
            u,
            null
          ), vt(
            t,
            l,
            "formTarget",
            u.formTarget,
            u,
            null
          )) : (vt(t, l, "encType", u.encType, u, null), vt(t, l, "method", u.method, u, null), vt(t, l, "target", u.target, u, null)));
        if (a == null || typeof a == "symbol" || typeof a == "boolean") {
          t.removeAttribute(e);
          break;
        }
        a = Cu("" + a), t.setAttribute(e, a);
        break;
      case "onClick":
        a != null && (t.onclick = Yl);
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
        e = Cu("" + a), t.setAttributeNS(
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
        tt("beforetoggle", t), tt("toggle", t), Nu(t, "popover", a);
        break;
      case "xlinkActuate":
        ql(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:actuate",
          a
        );
        break;
      case "xlinkArcrole":
        ql(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:arcrole",
          a
        );
        break;
      case "xlinkRole":
        ql(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:role",
          a
        );
        break;
      case "xlinkShow":
        ql(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:show",
          a
        );
        break;
      case "xlinkTitle":
        ql(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:title",
          a
        );
        break;
      case "xlinkType":
        ql(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:type",
          a
        );
        break;
      case "xmlBase":
        ql(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:base",
          a
        );
        break;
      case "xmlLang":
        ql(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:lang",
          a
        );
        break;
      case "xmlSpace":
        ql(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:space",
          a
        );
        break;
      case "is":
        Nu(t, "is", a);
        break;
      case "innerText":
      case "textContent":
        break;
      default:
        (!(2 < e.length) || e[0] !== "o" && e[0] !== "O" || e[1] !== "n" && e[1] !== "N") && (e = jy.get(e) || e, Nu(t, e, a));
    }
  }
  function lf(t, l, e, a, u, n) {
    switch (e) {
      case "style":
        ns(t, a, n);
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
        typeof a == "string" ? Fe(t, a) : (typeof a == "number" || typeof a == "bigint") && Fe(t, "" + a);
        break;
      case "onScroll":
        a != null && tt("scroll", t);
        break;
      case "onScrollEnd":
        a != null && tt("scrollend", t);
        break;
      case "onClick":
        a != null && (t.onclick = Yl);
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
            if (e[0] === "o" && e[1] === "n" && (u = e.endsWith("Capture"), l = e.slice(2, u ? e.length - 7 : void 0), n = t[Wt] || null, n = n != null ? n[e] : null, typeof n == "function" && t.removeEventListener(l, n, u), typeof a == "function")) {
              typeof n != "function" && n !== null && (e in t ? t[e] = null : t.hasAttribute(e) && t.removeAttribute(e)), t.addEventListener(l, a, u);
              break t;
            }
            e in t ? t[e] = a : a === !0 ? t.setAttribute(e, "") : Nu(t, e, a);
          }
    }
  }
  function Lt(t, l, e) {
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
                  vt(t, l, n, i, e, null);
              }
          }
        u && vt(t, l, "srcSet", e.srcSet, e, null), a && vt(t, l, "src", e.src, e, null);
        return;
      case "input":
        tt("invalid", t);
        var c = n = i = u = null, o = null, g = null;
        for (a in e)
          if (e.hasOwnProperty(a)) {
            var z = e[a];
            if (z != null)
              switch (a) {
                case "name":
                  u = z;
                  break;
                case "type":
                  i = z;
                  break;
                case "checked":
                  o = z;
                  break;
                case "defaultChecked":
                  g = z;
                  break;
                case "value":
                  n = z;
                  break;
                case "defaultValue":
                  c = z;
                  break;
                case "children":
                case "dangerouslySetInnerHTML":
                  if (z != null)
                    throw Error(s(137, l));
                  break;
                default:
                  vt(t, l, a, z, e, null);
              }
          }
        ls(
          t,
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
                vt(t, l, u, c, e, null);
            }
        l = n, e = i, t.multiple = !!a, l != null ? ke(t, !!a, l, !1) : e != null && ke(t, !!a, e, !0);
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
                vt(t, l, i, c, e, null);
            }
        as(t, a, u, n);
        return;
      case "option":
        for (o in e)
          e.hasOwnProperty(o) && (a = e[o], a != null) && (o === "selected" ? t.selected = a && typeof a != "function" && typeof a != "symbol" : vt(t, l, o, a, e, null));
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
        for (g in e)
          if (e.hasOwnProperty(g) && (a = e[g], a != null))
            switch (g) {
              case "children":
              case "dangerouslySetInnerHTML":
                throw Error(s(137, l));
              default:
                vt(t, l, g, a, e, null);
            }
        return;
      default:
        if (hi(l)) {
          for (z in e)
            e.hasOwnProperty(z) && (a = e[z], a !== void 0 && lf(
              t,
              l,
              z,
              a,
              e,
              void 0
            ));
          return;
        }
    }
    for (c in e)
      e.hasOwnProperty(c) && (a = e[c], a != null && vt(t, l, c, a, e, null));
  }
  function im(t, l, e, a) {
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
        var u = null, n = null, i = null, c = null, o = null, g = null, z = null;
        for (b in e) {
          var _ = e[b];
          if (e.hasOwnProperty(b) && _ != null)
            switch (b) {
              case "checked":
                break;
              case "value":
                break;
              case "defaultValue":
                o = _;
              default:
                a.hasOwnProperty(b) || vt(t, l, b, null, a, _);
            }
        }
        for (var S in a) {
          var b = a[S];
          if (_ = e[S], a.hasOwnProperty(S) && (b != null || _ != null))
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
                z = b;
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
                  throw Error(s(137, l));
                break;
              default:
                b !== _ && vt(
                  t,
                  l,
                  S,
                  b,
                  a,
                  _
                );
            }
        }
        yi(
          t,
          i,
          c,
          o,
          g,
          z,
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
                a.hasOwnProperty(n) || vt(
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
                S = n;
                break;
              case "defaultValue":
                c = n;
                break;
              case "multiple":
                i = n;
              default:
                n !== o && vt(
                  t,
                  l,
                  u,
                  n,
                  a,
                  o
                );
            }
        l = c, e = i, a = b, S != null ? ke(t, !!e, S, !1) : !!a != !!e && (l != null ? ke(t, !!e, l, !0) : ke(t, !!e, e ? [] : "", !1));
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
                vt(t, l, c, null, a, u);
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
                u !== n && vt(t, l, i, u, a, n);
            }
        es(t, S, b);
        return;
      case "option":
        for (var B in e)
          S = e[B], e.hasOwnProperty(B) && S != null && !a.hasOwnProperty(B) && (B === "selected" ? t.selected = !1 : vt(
            t,
            l,
            B,
            null,
            a,
            S
          ));
        for (o in a)
          S = a[o], b = e[o], a.hasOwnProperty(o) && S !== b && (S != null || b != null) && (o === "selected" ? t.selected = S && typeof S != "function" && typeof S != "symbol" : vt(
            t,
            l,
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
          S = e[L], e.hasOwnProperty(L) && S != null && !a.hasOwnProperty(L) && vt(t, l, L, null, a, S);
        for (g in a)
          if (S = a[g], b = e[g], a.hasOwnProperty(g) && S !== b && (S != null || b != null))
            switch (g) {
              case "children":
              case "dangerouslySetInnerHTML":
                if (S != null)
                  throw Error(s(137, l));
                break;
              default:
                vt(
                  t,
                  l,
                  g,
                  S,
                  a,
                  b
                );
            }
        return;
      default:
        if (hi(l)) {
          for (var gt in e)
            S = e[gt], e.hasOwnProperty(gt) && S !== void 0 && !a.hasOwnProperty(gt) && lf(
              t,
              l,
              gt,
              void 0,
              a,
              S
            );
          for (z in a)
            S = a[z], b = e[z], !a.hasOwnProperty(z) || S === b || S === void 0 && b === void 0 || lf(
              t,
              l,
              z,
              S,
              a,
              b
            );
          return;
        }
    }
    for (var h in e)
      S = e[h], e.hasOwnProperty(h) && S != null && !a.hasOwnProperty(h) && vt(t, l, h, null, a, S);
    for (_ in a)
      S = a[_], b = e[_], !a.hasOwnProperty(_) || S === b || S == null && b == null || vt(t, l, _, S, a, b);
  }
  function cr(t) {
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
  function cm() {
    if (typeof performance.getEntriesByType == "function") {
      for (var t = 0, l = 0, e = performance.getEntriesByType("resource"), a = 0; a < e.length; a++) {
        var u = e[a], n = u.transferSize, i = u.initiatorType, c = u.duration;
        if (n && c && cr(i)) {
          for (i = 0, c = u.responseEnd, a += 1; a < e.length; a++) {
            var o = e[a], g = o.startTime;
            if (g > c) break;
            var z = o.transferSize, _ = o.initiatorType;
            z && cr(_) && (o = o.responseEnd, i += z * (o < c ? 1 : (c - g) / (o - g)));
          }
          if (--a, l += 8 * (n + i) / (u.duration / 1e3), t++, 10 < t) break;
        }
      }
      if (0 < t) return l / t / 1e6;
    }
    return navigator.connection && (t = navigator.connection.downlink, typeof t == "number") ? t : 5;
  }
  var ef = null, af = null;
  function Rn(t) {
    return t.nodeType === 9 ? t : t.ownerDocument;
  }
  function fr(t) {
    switch (t) {
      case "http://www.w3.org/2000/svg":
        return 1;
      case "http://www.w3.org/1998/Math/MathML":
        return 2;
      default:
        return 0;
    }
  }
  function sr(t, l) {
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
  function fm() {
    var t = window.event;
    return t && t.type === "popstate" ? t === nf ? !1 : (nf = t, !0) : (nf = null, !1);
  }
  var or = typeof setTimeout == "function" ? setTimeout : void 0, sm = typeof clearTimeout == "function" ? clearTimeout : void 0, dr = typeof Promise == "function" ? Promise : void 0, om = typeof queueMicrotask == "function" ? queueMicrotask : typeof dr < "u" ? function(t) {
    return dr.resolve(null).then(t).catch(dm);
  } : or;
  function dm(t) {
    setTimeout(function() {
      throw t;
    });
  }
  function pe(t) {
    return t === "head";
  }
  function rr(t, l) {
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
            var i = n.nextSibling, c = n.nodeName;
            n[Ha] || c === "SCRIPT" || c === "STYLE" || c === "LINK" && n.rel.toLowerCase() === "stylesheet" || e.removeChild(n), n = i;
          }
        } else
          e === "body" && vu(t.ownerDocument.body);
      e = u;
    } while (e);
    Da(l);
  }
  function yr(t, l) {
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
          cf(e), di(e);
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
      if (t = Al(t.nextSibling), t === null) break;
    }
    return null;
  }
  function ym(t, l, e) {
    if (l === "") return null;
    for (; t.nodeType !== 3; )
      if ((t.nodeType !== 1 || t.nodeName !== "INPUT" || t.type !== "hidden") && !e || (t = Al(t.nextSibling), t === null)) return null;
    return t;
  }
  function mr(t, l) {
    for (; t.nodeType !== 8; )
      if ((t.nodeType !== 1 || t.nodeName !== "INPUT" || t.type !== "hidden") && !l || (t = Al(t.nextSibling), t === null)) return null;
    return t;
  }
  function ff(t) {
    return t.data === "$?" || t.data === "$~";
  }
  function sf(t) {
    return t.data === "$!" || t.data === "$?" && t.ownerDocument.readyState !== "loading";
  }
  function mm(t, l) {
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
  function Al(t) {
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
  function hr(t) {
    t = t.nextSibling;
    for (var l = 0; t; ) {
      if (t.nodeType === 8) {
        var e = t.data;
        if (e === "/$" || e === "/&") {
          if (l === 0)
            return Al(t.nextSibling);
          l--;
        } else
          e !== "$" && e !== "$!" && e !== "$?" && e !== "$~" && e !== "&" || l++;
      }
      t = t.nextSibling;
    }
    return null;
  }
  function vr(t) {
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
  function gr(t, l, e) {
    switch (l = Rn(e), t) {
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
    di(t);
  }
  var El = /* @__PURE__ */ new Map(), Sr = /* @__PURE__ */ new Set();
  function Nn(t) {
    return typeof t.getRootNode == "function" ? t.getRootNode() : t.nodeType === 9 ? t : t.ownerDocument;
  }
  var te = O.d;
  O.d = {
    f: hm,
    r: vm,
    D: gm,
    C: Sm,
    L: bm,
    m: pm,
    X: zm,
    S: Tm,
    M: Am
  };
  function hm() {
    var t = te.f(), l = An();
    return t || l;
  }
  function vm(t) {
    var l = we(t);
    l !== null && l.tag === 5 && l.type === "form" ? Co(l) : te.r(t);
  }
  var _a = typeof document > "u" ? null : document;
  function br(t, l, e) {
    var a = _a;
    if (a && typeof l == "string" && l) {
      var u = vl(l);
      u = 'link[rel="' + t + '"][href="' + u + '"]', typeof e == "string" && (u += '[crossorigin="' + e + '"]'), Sr.has(u) || (Sr.add(u), t = { rel: t, crossOrigin: e, href: l }, a.querySelector(u) === null && (l = a.createElement("link"), Lt(l, "link", t), Bt(l), a.head.appendChild(l)));
    }
  }
  function gm(t) {
    te.D(t), br("dns-prefetch", t, null);
  }
  function Sm(t, l) {
    te.C(t, l), br("preconnect", t, l);
  }
  function bm(t, l, e) {
    te.L(t, l, e);
    var a = _a;
    if (a && t && l) {
      var u = 'link[rel="preload"][as="' + vl(l) + '"]';
      l === "image" && e && e.imageSrcSet ? (u += '[imagesrcset="' + vl(
        e.imageSrcSet
      ) + '"]', typeof e.imageSizes == "string" && (u += '[imagesizes="' + vl(
        e.imageSizes
      ) + '"]')) : u += '[href="' + vl(t) + '"]';
      var n = u;
      switch (l) {
        case "style":
          n = Ma(t);
          break;
        case "script":
          n = Oa(t);
      }
      El.has(n) || (t = N(
        {
          rel: "preload",
          href: l === "image" && e && e.imageSrcSet ? void 0 : t,
          as: l
        },
        e
      ), El.set(n, t), a.querySelector(u) !== null || l === "style" && a.querySelector(gu(n)) || l === "script" && a.querySelector(Su(n)) || (l = a.createElement("link"), Lt(l, "link", t), Bt(l), a.head.appendChild(l)));
    }
  }
  function pm(t, l) {
    te.m(t, l);
    var e = _a;
    if (e && t) {
      var a = l && typeof l.as == "string" ? l.as : "script", u = 'link[rel="modulepreload"][as="' + vl(a) + '"][href="' + vl(t) + '"]', n = u;
      switch (a) {
        case "audioworklet":
        case "paintworklet":
        case "serviceworker":
        case "sharedworker":
        case "worker":
        case "script":
          n = Oa(t);
      }
      if (!El.has(n) && (t = N({ rel: "modulepreload", href: t }, l), El.set(n, t), e.querySelector(u) === null)) {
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
        a = e.createElement("link"), Lt(a, "link", t), Bt(a), e.head.appendChild(a);
      }
    }
  }
  function Tm(t, l, e) {
    te.S(t, l, e);
    var a = _a;
    if (a && t) {
      var u = $e(a).hoistableStyles, n = Ma(t);
      l = l || "default";
      var i = u.get(n);
      if (!i) {
        var c = { loading: 0, preload: null };
        if (i = a.querySelector(
          gu(n)
        ))
          c.loading = 5;
        else {
          t = N(
            { rel: "stylesheet", href: t, "data-precedence": l },
            e
          ), (e = El.get(n)) && df(t, e);
          var o = i = a.createElement("link");
          Bt(o), Lt(o, "link", t), o._p = new Promise(function(g, z) {
            o.onload = g, o.onerror = z;
          }), o.addEventListener("load", function() {
            c.loading |= 1;
          }), o.addEventListener("error", function() {
            c.loading |= 2;
          }), c.loading |= 4, jn(i, l, a);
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
  function zm(t, l) {
    te.X(t, l);
    var e = _a;
    if (e && t) {
      var a = $e(e).hoistableScripts, u = Oa(t), n = a.get(u);
      n || (n = e.querySelector(Su(u)), n || (t = N({ src: t, async: !0 }, l), (l = El.get(u)) && rf(t, l), n = e.createElement("script"), Bt(n), Lt(n, "link", t), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function Am(t, l) {
    te.M(t, l);
    var e = _a;
    if (e && t) {
      var a = $e(e).hoistableScripts, u = Oa(t), n = a.get(u);
      n || (n = e.querySelector(Su(u)), n || (t = N({ src: t, async: !0, type: "module" }, l), (l = El.get(u)) && rf(t, l), n = e.createElement("script"), Bt(n), Lt(n, "link", t), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function pr(t, l, e, a) {
    var u = (u = W.current) ? Nn(u) : null;
    if (!u) throw Error(s(446));
    switch (t) {
      case "meta":
      case "title":
        return null;
      case "style":
        return typeof e.precedence == "string" && typeof e.href == "string" ? (l = Ma(e.href), e = $e(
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
          var n = $e(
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
          }, El.set(t, e), n || Em(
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
        return l = e.async, e = e.src, typeof e == "string" && l && typeof l != "function" && typeof l != "symbol" ? (l = Oa(e), e = $e(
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
  function Ma(t) {
    return 'href="' + vl(t) + '"';
  }
  function gu(t) {
    return 'link[rel="stylesheet"][' + t + "]";
  }
  function Tr(t) {
    return N({}, t, {
      "data-precedence": t.precedence,
      precedence: null
    });
  }
  function Em(t, l, e, a) {
    t.querySelector('link[rel="preload"][as="style"][' + l + "]") ? a.loading = 1 : (l = t.createElement("link"), a.preload = l, l.addEventListener("load", function() {
      return a.loading |= 1;
    }), l.addEventListener("error", function() {
      return a.loading |= 2;
    }), Lt(l, "link", e), Bt(l), t.head.appendChild(l));
  }
  function Oa(t) {
    return '[src="' + vl(t) + '"]';
  }
  function Su(t) {
    return "script[async]" + t;
  }
  function zr(t, l, e) {
    if (l.count++, l.instance === null)
      switch (l.type) {
        case "style":
          var a = t.querySelector(
            'style[data-href~="' + vl(e.href) + '"]'
          );
          if (a)
            return l.instance = a, Bt(a), a;
          var u = N({}, e, {
            "data-href": e.href,
            "data-precedence": e.precedence,
            href: null,
            precedence: null
          });
          return a = (t.ownerDocument || t).createElement(
            "style"
          ), Bt(a), Lt(a, "style", u), jn(a, e.precedence, t), l.instance = a;
        case "stylesheet":
          u = Ma(e.href);
          var n = t.querySelector(
            gu(u)
          );
          if (n)
            return l.state.loading |= 4, l.instance = n, Bt(n), n;
          a = Tr(e), (u = El.get(u)) && df(a, u), n = (t.ownerDocument || t).createElement("link"), Bt(n);
          var i = n;
          return i._p = new Promise(function(c, o) {
            i.onload = c, i.onerror = o;
          }), Lt(n, "link", a), l.state.loading |= 4, jn(n, e.precedence, t), l.instance = n;
        case "script":
          return n = Oa(e.src), (u = t.querySelector(
            Su(n)
          )) ? (l.instance = u, Bt(u), u) : (a = e, (u = El.get(n)) && (a = N({}, e), rf(a, u)), t = t.ownerDocument || t, u = t.createElement("script"), Bt(u), Lt(u, "link", a), t.head.appendChild(u), l.instance = u);
        case "void":
          return null;
        default:
          throw Error(s(443, l.type));
      }
    else
      l.type === "stylesheet" && (l.state.loading & 4) === 0 && (a = l.instance, l.state.loading |= 4, jn(a, e.precedence, t));
    return l.instance;
  }
  function jn(t, l, e) {
    for (var a = e.querySelectorAll(
      'link[rel="stylesheet"][data-precedence],style[data-precedence]'
    ), u = a.length ? a[a.length - 1] : null, n = u, i = 0; i < a.length; i++) {
      var c = a[i];
      if (c.dataset.precedence === l) n = c;
      else if (n !== u) break;
    }
    n ? n.parentNode.insertBefore(t, n.nextSibling) : (l = e.nodeType === 9 ? e.head : e, l.insertBefore(t, l.firstChild));
  }
  function df(t, l) {
    t.crossOrigin == null && (t.crossOrigin = l.crossOrigin), t.referrerPolicy == null && (t.referrerPolicy = l.referrerPolicy), t.title == null && (t.title = l.title);
  }
  function rf(t, l) {
    t.crossOrigin == null && (t.crossOrigin = l.crossOrigin), t.referrerPolicy == null && (t.referrerPolicy = l.referrerPolicy), t.integrity == null && (t.integrity = l.integrity);
  }
  var Hn = null;
  function Ar(t, l, e) {
    if (Hn === null) {
      var a = /* @__PURE__ */ new Map(), u = Hn = /* @__PURE__ */ new Map();
      u.set(e, a);
    } else
      u = Hn, a = u.get(e), a || (a = /* @__PURE__ */ new Map(), u.set(e, a));
    if (a.has(t)) return a;
    for (a.set(t, null), e = e.getElementsByTagName(t), u = 0; u < e.length; u++) {
      var n = e[u];
      if (!(n[Ha] || n[Qt] || t === "link" && n.getAttribute("rel") === "stylesheet") && n.namespaceURI !== "http://www.w3.org/2000/svg") {
        var i = n.getAttribute(l) || "";
        i = t + i;
        var c = a.get(i);
        c ? c.push(n) : a.set(i, [n]);
      }
    }
    return a;
  }
  function Er(t, l, e) {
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
  function _r(t) {
    return !(t.type === "stylesheet" && (t.state.loading & 3) === 0);
  }
  function Mm(t, l, e, a) {
    if (e.type === "stylesheet" && (typeof a.media != "string" || matchMedia(a.media).matches !== !1) && (e.state.loading & 4) === 0) {
      if (e.instance === null) {
        var u = Ma(a.href), n = l.querySelector(
          gu(u)
        );
        if (n) {
          l = n._p, l !== null && typeof l == "object" && typeof l.then == "function" && (t.count++, t = Cn.bind(t), l.then(t, t)), e.state.loading |= 4, e.instance = n, Bt(n);
          return;
        }
        n = l.ownerDocument || l, a = Tr(a), (u = El.get(u)) && df(a, u), n = n.createElement("link"), Bt(n);
        var i = n;
        i._p = new Promise(function(c, o) {
          i.onload = c, i.onerror = o;
        }), Lt(n, "link", a), e.instance = n;
      }
      t.stylesheets === null && (t.stylesheets = /* @__PURE__ */ new Map()), t.stylesheets.set(e, l), (l = e.state.preload) && (e.state.loading & 3) === 0 && (t.count++, e = Cn.bind(t), l.addEventListener("load", e), l.addEventListener("error", e));
    }
  }
  var yf = 0;
  function Om(t, l) {
    return t.stylesheets && t.count === 0 && qn(t, t.stylesheets), 0 < t.count || 0 < t.imgCount ? function(e) {
      var a = setTimeout(function() {
        if (t.stylesheets && qn(t, t.stylesheets), t.unsuspend) {
          var n = t.unsuspend;
          t.unsuspend = null, n();
        }
      }, 6e4 + l);
      0 < t.imgBytes && yf === 0 && (yf = 62500 * cm());
      var u = setTimeout(
        function() {
          if (t.waitingForImages = !1, t.count === 0 && (t.stylesheets && qn(t, t.stylesheets), t.unsuspend)) {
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
  function Cn() {
    if (this.count--, this.count === 0 && (this.imgCount === 0 || !this.waitingForImages)) {
      if (this.stylesheets) qn(this, this.stylesheets);
      else if (this.unsuspend) {
        var t = this.unsuspend;
        this.unsuspend = null, t();
      }
    }
  }
  var Bn = null;
  function qn(t, l) {
    t.stylesheets = null, t.unsuspend !== null && (t.count++, Bn = /* @__PURE__ */ new Map(), l.forEach(Dm, t), Bn = null, Cn.call(t));
  }
  function Dm(t, l) {
    if (!(l.state.loading & 4)) {
      var e = Bn.get(t);
      if (e) var a = e.get(null);
      else {
        e = /* @__PURE__ */ new Map(), Bn.set(t, e);
        for (var u = t.querySelectorAll(
          "link[data-precedence],style[data-precedence]"
        ), n = 0; n < u.length; n++) {
          var i = u[n];
          (i.nodeName === "LINK" || i.getAttribute("media") !== "not all") && (e.set(i.dataset.precedence, i), a = i);
        }
        a && e.set(null, a);
      }
      u = l.instance, i = u.getAttribute("data-precedence"), n = e.get(i) || a, n === a && e.set(null, u), e.set(i, u), this.count++, a = Cn.bind(this), u.addEventListener("load", a), u.addEventListener("error", a), n ? n.parentNode.insertBefore(u, n.nextSibling) : (t = t.nodeType === 9 ? t.head : t, t.insertBefore(u, t.firstChild)), l.state.loading |= 4;
    }
  }
  var bu = {
    $$typeof: ot,
    Provider: null,
    Consumer: null,
    _currentValue: G,
    _currentValue2: G,
    _threadCount: 0
  };
  function xm(t, l, e, a, u, n, i, c, o) {
    this.tag = 1, this.containerInfo = t, this.pingCache = this.current = this.pendingChildren = null, this.timeoutHandle = -1, this.callbackNode = this.next = this.pendingContext = this.context = this.cancelPendingCommit = null, this.callbackPriority = 0, this.expirationTimes = ci(-1), this.entangledLanes = this.shellSuspendCounter = this.errorRecoveryDisabledLanes = this.expiredLanes = this.warmLanes = this.pingedLanes = this.suspendedLanes = this.pendingLanes = 0, this.entanglements = ci(0), this.hiddenUpdates = ci(null), this.identifierPrefix = a, this.onUncaughtError = u, this.onCaughtError = n, this.onRecoverableError = i, this.pooledCache = null, this.pooledCacheLanes = 0, this.formState = o, this.incompleteTransitions = /* @__PURE__ */ new Map();
  }
  function Mr(t, l, e, a, u, n, i, c, o, g, z, _) {
    return t = new xm(
      t,
      l,
      e,
      i,
      o,
      g,
      z,
      _,
      c
    ), l = 1, n === !0 && (l |= 24), n = cl(3, null, null, l), t.current = n, n.stateNode = t, l = Ki(), l.refCount++, t.pooledCache = l, l.refCount++, n.memoizedState = {
      element: a,
      isDehydrated: e,
      cache: l
    }, Wi(n), t;
  }
  function Or(t) {
    return t ? (t = ua, t) : ua;
  }
  function Dr(t, l, e, a, u, n) {
    u = Or(u), a.context === null ? a.context = u : a.pendingContext = u, a = se(l), a.payload = { element: e }, n = n === void 0 ? null : n, n !== null && (a.callback = n), e = oe(t, a, l), e !== null && (ll(e, t, l), Fa(e, t, l));
  }
  function xr(t, l) {
    if (t = t.memoizedState, t !== null && t.dehydrated !== null) {
      var e = t.retryLane;
      t.retryLane = e !== 0 && e < l ? e : l;
    }
  }
  function mf(t, l) {
    xr(t, l), (t = t.alternate) && xr(t, l);
  }
  function Ur(t) {
    if (t.tag === 13 || t.tag === 31) {
      var l = Ne(t, 67108864);
      l !== null && ll(l, t, 67108864), mf(t, 67108864);
    }
  }
  function Rr(t) {
    if (t.tag === 13 || t.tag === 31) {
      var l = rl();
      l = fi(l);
      var e = Ne(t, l);
      e !== null && ll(e, t, l), mf(t, l);
    }
  }
  var Yn = !0;
  function Um(t, l, e, a) {
    var u = m.T;
    m.T = null;
    var n = O.p;
    try {
      O.p = 2, hf(t, l, e, a);
    } finally {
      O.p = n, m.T = u;
    }
  }
  function Rm(t, l, e, a) {
    var u = m.T;
    m.T = null;
    var n = O.p;
    try {
      O.p = 8, hf(t, l, e, a);
    } finally {
      O.p = n, m.T = u;
    }
  }
  function hf(t, l, e, a) {
    if (Yn) {
      var u = vf(a);
      if (u === null)
        tf(
          t,
          l,
          a,
          Qn,
          e
        ), jr(t, a);
      else if (jm(
        u,
        t,
        l,
        e,
        a
      ))
        a.stopPropagation();
      else if (jr(t, a), l & 4 && -1 < Nm.indexOf(t)) {
        for (; u !== null; ) {
          var n = we(u);
          if (n !== null)
            switch (n.tag) {
              case 3:
                if (n = n.stateNode, n.current.memoizedState.isDehydrated) {
                  var i = Oe(n.pendingLanes);
                  if (i !== 0) {
                    var c = n;
                    for (c.pendingLanes |= 2, c.entangledLanes |= 2; i; ) {
                      var o = 1 << 31 - nl(i);
                      c.entanglements[1] |= o, i &= ~o;
                    }
                    jl(n), (ft & 6) === 0 && (Tn = al() + 500, yu(0));
                  }
                }
                break;
              case 31:
              case 13:
                c = Ne(n, 2), c !== null && ll(c, n, 2), An(), mf(n, 2);
            }
          if (n = vf(a), n === null && tf(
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
  var Qn = null;
  function gf(t) {
    if (Qn = null, t = Je(t), t !== null) {
      var l = H(t);
      if (l === null) t = null;
      else {
        var e = l.tag;
        if (e === 13) {
          if (t = D(l), t !== null) return t;
          t = null;
        } else if (e === 31) {
          if (t = q(l), t !== null) return t;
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
  function Nr(t) {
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
        switch (gy()) {
          case Qf:
            return 2;
          case Gf:
            return 8;
          case Ou:
          case Sy:
            return 32;
          case Xf:
            return 268435456;
          default:
            return 32;
        }
      default:
        return 32;
    }
  }
  var Sf = !1, Te = null, ze = null, Ae = null, pu = /* @__PURE__ */ new Map(), Tu = /* @__PURE__ */ new Map(), Ee = [], Nm = "mousedown mouseup touchcancel touchend touchstart auxclick dblclick pointercancel pointerdown pointerup dragend dragstart drop compositionend compositionstart keydown keypress keyup input textInput copy cut paste click change contextmenu reset".split(
    " "
  );
  function jr(t, l) {
    switch (t) {
      case "focusin":
      case "focusout":
        Te = null;
        break;
      case "dragenter":
      case "dragleave":
        ze = null;
        break;
      case "mouseover":
      case "mouseout":
        Ae = null;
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
    }, l !== null && (l = we(l), l !== null && Ur(l)), t) : (t.eventSystemFlags |= a, l = t.targetContainers, u !== null && l.indexOf(u) === -1 && l.push(u), t);
  }
  function jm(t, l, e, a, u) {
    switch (l) {
      case "focusin":
        return Te = zu(
          Te,
          t,
          l,
          e,
          a,
          u
        ), !0;
      case "dragenter":
        return ze = zu(
          ze,
          t,
          l,
          e,
          a,
          u
        ), !0;
      case "mouseover":
        return Ae = zu(
          Ae,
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
  function Hr(t) {
    var l = Je(t.target);
    if (l !== null) {
      var e = H(l);
      if (e !== null) {
        if (l = e.tag, l === 13) {
          if (l = D(e), l !== null) {
            t.blockedOn = l, wf(t.priority, function() {
              Rr(e);
            });
            return;
          }
        } else if (l === 31) {
          if (l = q(e), l !== null) {
            t.blockedOn = l, wf(t.priority, function() {
              Rr(e);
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
  function Gn(t) {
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
        return l = we(e), l !== null && Ur(l), t.blockedOn = e, !1;
      l.shift();
    }
    return !0;
  }
  function Cr(t, l, e) {
    Gn(t) && e.delete(l);
  }
  function Hm() {
    Sf = !1, Te !== null && Gn(Te) && (Te = null), ze !== null && Gn(ze) && (ze = null), Ae !== null && Gn(Ae) && (Ae = null), pu.forEach(Cr), Tu.forEach(Cr);
  }
  function Xn(t, l) {
    t.blockedOn === l && (t.blockedOn = null, Sf || (Sf = !0, f.unstable_scheduleCallback(
      f.unstable_NormalPriority,
      Hm
    )));
  }
  var Zn = null;
  function Br(t) {
    Zn !== t && (Zn = t, f.unstable_scheduleCallback(
      f.unstable_NormalPriority,
      function() {
        Zn === t && (Zn = null);
        for (var l = 0; l < t.length; l += 3) {
          var e = t[l], a = t[l + 1], u = t[l + 2];
          if (typeof a != "function") {
            if (gf(a || e) === null)
              continue;
            break;
          }
          var n = we(e);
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
  function Da(t) {
    function l(o) {
      return Xn(o, t);
    }
    Te !== null && Xn(Te, t), ze !== null && Xn(ze, t), Ae !== null && Xn(Ae, t), pu.forEach(l), Tu.forEach(l);
    for (var e = 0; e < Ee.length; e++) {
      var a = Ee[e];
      a.blockedOn === t && (a.blockedOn = null);
    }
    for (; 0 < Ee.length && (e = Ee[0], e.blockedOn === null); )
      Hr(e), e.blockedOn === null && Ee.shift();
    if (e = (t.ownerDocument || t).$$reactFormReplay, e != null)
      for (a = 0; a < e.length; a += 3) {
        var u = e[a], n = e[a + 1], i = u[Wt] || null;
        if (typeof n == "function")
          i || Br(e);
        else if (i) {
          var c = null;
          if (n && n.hasAttribute("formAction")) {
            if (u = n, i = n[Wt] || null)
              c = i.formAction;
            else if (gf(u) !== null) continue;
          } else c = i.action;
          typeof c == "function" ? e[a + 1] = c : (e.splice(a, 3), a -= 3), Br(e);
        }
      }
  }
  function qr() {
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
  Ln.prototype.render = bf.prototype.render = function(t) {
    var l = this._internalRoot;
    if (l === null) throw Error(s(409));
    var e = l.current, a = rl();
    Dr(e, a, t, l, null, null);
  }, Ln.prototype.unmount = bf.prototype.unmount = function() {
    var t = this._internalRoot;
    if (t !== null) {
      this._internalRoot = null;
      var l = t.containerInfo;
      Dr(t.current, 2, null, t, null, null), An(), l[Ke] = null;
    }
  };
  function Ln(t) {
    this._internalRoot = t;
  }
  Ln.prototype.unstable_scheduleHydration = function(t) {
    if (t) {
      var l = Jf();
      t = { blockedOn: null, target: t, priority: l };
      for (var e = 0; e < Ee.length && l !== 0 && l < Ee[e].priority; e++) ;
      Ee.splice(e, 0, t), e === 0 && Hr(t);
    }
  };
  var Yr = y.version;
  if (Yr !== "19.2.9")
    throw Error(
      s(
        527,
        Yr,
        "19.2.9"
      )
    );
  O.findDOMNode = function(t) {
    var l = t._reactInternals;
    if (l === void 0)
      throw typeof t.render == "function" ? Error(s(188)) : (t = Object.keys(t).join(","), Error(s(268, t)));
    return t = T(l), t = t !== null ? Q(t) : null, t = t === null ? null : t.stateNode, t;
  };
  var Cm = {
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
          Cm
        ), ul = Vn;
      } catch {
      }
  }
  return Eu.createRoot = function(t, l) {
    if (!M(t)) throw Error(s(299));
    var e = !1, a = "", u = Ko, n = Jo, i = wo;
    return l != null && (l.unstable_strictMode === !0 && (e = !0), l.identifierPrefix !== void 0 && (a = l.identifierPrefix), l.onUncaughtError !== void 0 && (u = l.onUncaughtError), l.onCaughtError !== void 0 && (n = l.onCaughtError), l.onRecoverableError !== void 0 && (i = l.onRecoverableError)), l = Mr(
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
      qr
    ), t[Ke] = l.current, Pc(t), new bf(l);
  }, Eu.hydrateRoot = function(t, l, e) {
    if (!M(t)) throw Error(s(299));
    var a = !1, u = "", n = Ko, i = Jo, c = wo, o = null;
    return e != null && (e.unstable_strictMode === !0 && (a = !0), e.identifierPrefix !== void 0 && (u = e.identifierPrefix), e.onUncaughtError !== void 0 && (n = e.onUncaughtError), e.onCaughtError !== void 0 && (i = e.onCaughtError), e.onRecoverableError !== void 0 && (c = e.onRecoverableError), e.formState !== void 0 && (o = e.formState)), l = Mr(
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
      qr
    ), l.context = Or(null), e = l.current, a = rl(), a = fi(a), u = se(a), u.callback = null, oe(e, u, a), e = a, l.current.lanes = e, ja(l, e), jl(l), t[Ke] = l.current, Pc(t), new Ln(l);
  }, Eu.version = "19.2.9", Eu;
}
var $r;
function Jm() {
  if ($r) return zf.exports;
  $r = 1;
  function f() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(f);
      } catch (y) {
        console.error(y);
      }
  }
  return f(), zf.exports = Km(), zf.exports;
}
var wm = Jm();
function Cf(f) {
  return String(f ?? "").trim().replace(/\s+/g, "\\ ");
}
function cy(f) {
  return `(${Array.from(f || []).map(Cf).filter(Boolean).join(",")})`;
}
function $m(f = {}) {
  const p = [`in:${String(f.entity || "devices").trim() || "devices"}`], s = String(f.search || "").trim(), M = String(f.searchField || "").trim();
  s && M && p.push(`${M}:%${Cf(s)}%`), Wr(p, f.include, ""), Wr(p, f.exclude, "!");
  for (const D of Array.from(f.where || [])) {
    const q = String(D || "").trim();
    q && p.push(q);
  }
  const H = Number(f.limit);
  return Number.isInteger(H) && H > 0 && p.push(`limit:${H}`), p.join(" ");
}
function Wm(f) {
  const y = f?.srql || {}, p = typeof y.query == "function" ? y.query.bind(y) : () => "", s = typeof y.update == "function" ? y.update.bind(y) : null, M = typeof f?.setSrqlQuery == "function" ? f.setSrqlQuery.bind(f) : null, H = (U, T = {}) => {
    s && s(U, T), M && y.update !== f?.setSrqlQuery && M(U, T);
  }, D = typeof y.page == "function" ? y.page.bind(y) : null;
  return {
    query: p,
    update: H,
    updateQuery: H,
    setQuery: H,
    page: (U, T) => {
      const Q = String(U || "").trim(), N = String(T || "").trim();
      if (!Q || !N)
        throw new Error("dashboard frame page requires frame id and cursor");
      D && D(Q, N);
    },
    escapeValue: Cf,
    list: cy,
    build: $m
  };
}
function Wr(f, y, p) {
  const s = Object.keys(y || {}).filter((M) => String(M || "").trim()).sort();
  for (const M of s) {
    const H = Array.from(y[M] || []).filter(Boolean);
    H.length > 0 && f.push(`${p}${String(M).trim()}:${cy(H)}`);
  }
}
function Mf(f) {
  return Array.isArray(f?.results) ? f.results : Array.isArray(f?.rows) ? f.rows : [];
}
function km(f) {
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
function kn(f) {
  return String(f?.encoding || "") === "arrow_ipc";
}
function Fm(f) {
  if (!f) return new Uint8Array();
  const y = f.payload;
  return y instanceof Uint8Array ? y : y instanceof ArrayBuffer ? new Uint8Array(y) : ArrayBuffer.isView(y) ? new Uint8Array(y.buffer, y.byteOffset, y.byteLength) : typeof y == "string" && f.payload_encoding === "base64" ? kr(y) : typeof f.payload_base64 == "string" ? kr(f.payload_base64) : new Uint8Array();
}
function kr(f) {
  const y = String(f || "");
  if (typeof atob == "function") {
    const p = atob(y), s = new Uint8Array(p.length);
    for (let M = 0; M < p.length; M += 1)
      s[M] = p.charCodeAt(M);
    return s;
  }
  if (typeof Buffer < "u")
    return new Uint8Array(Buffer.from(y, "base64"));
  throw new Error("base64 decoding is unavailable in this runtime");
}
let Of = null;
async function Im() {
  return Of || (Of = th()), Of;
}
async function Pm(f) {
  if (!kn(f))
    throw new Error(`dashboard frame ${f?.id || "unknown"} is ${f?.encoding || "unencoded"}, not arrow_ipc`);
  const y = Fm(f);
  return !y || y.byteLength === 0 ? { table: null, rows: [] } : (await Im())(y, f);
}
async function th() {
  const f = "apache-arrow";
  let y;
  try {
    y = await lh(f);
  } catch (p) {
    const s = new Error(
      "ServiceRadar dashboard SDK could not load apache-arrow. Install apache-arrow as a dependency of your dashboard package, or call setArrowDecoder() to provide a custom decoder."
    );
    throw s.cause = p, s;
  }
  return (p) => {
    const s = y.tableFromIPC(p);
    return { table: s, rows: eh(s) };
  };
}
const lh = (f) => import(
  /* @vite-ignore */
  /* webpackIgnore: true */
  f
);
function eh(f) {
  if (!f || typeof f.numRows != "number") return [];
  const y = f.numRows, p = new Array(y), M = (f.schema?.fields || []).map((H) => H?.name).filter(Boolean);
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
    const q = {};
    for (const U of M) q[U] = D[U];
    p[H] = q;
  }
  return p;
}
const fy = Ct.createContext(null);
function ah({ host: f, api: y, lifecycle: p, children: s }) {
  const M = Ct.useMemo(() => ({ host: f, api: y, lifecycle: p }), [f, y, p]);
  return Uf.createElement(fy.Provider, { value: M }, s);
}
function uh() {
  const { api: f } = Pn(), y = Ct.useRef({ frames: [], digests: [] }), p = Ct.useCallback((H) => {
    const D = Array.isArray(H) ? H : [], q = D.map(km), U = y.current;
    if (U.frames.length === D.length) {
      let Q = !0;
      for (let N = 0; N < D.length; N += 1)
        if (U.digests[N] !== q[N]) {
          Q = !1;
          break;
        }
      if (Q) return U.frames;
    }
    const T = D.map((Q, N) => {
      const X = U.digests.indexOf(q[N]);
      return X >= 0 ? U.frames[X] : Q;
    });
    return y.current = { frames: T, digests: q }, T;
  }, []), [s, M] = Ct.useState(() => p(Df(f)));
  return Ct.useEffect(() => (M(p(Df(f))), f?.onFrameUpdate?.(({ frames: H }) => {
    const D = Array.isArray(H) ? H : Df(f), q = p(D);
    M((U) => U === q ? U : q);
  })), [f, p]), s;
}
function Rf(f) {
  const y = uh(), p = String(f);
  return Ct.useMemo(() => y.find((s) => String(s?.id) === p), [y, p]);
}
function Fr(f, y) {
  const p = Rf(f);
  return oy(p, y);
}
function Ir(f, y) {
  return oy(f, y);
}
function nh() {
  const { api: f } = Pn(), [y, p] = Ct.useState(() => xf(f));
  return Ct.useEffect(() => (p(xf(f)), f?.onThemeChange?.((s) => p(s || xf(f)))), [f]), y;
}
function ih() {
  const { api: f } = Pn();
  return Ct.useMemo(() => Wm(f), [f]);
}
function ch() {
  const { host: f } = Pn();
  return f?.settings || f?.instance?.settings || {};
}
function fh(f, y = {}) {
  return async function(s, M, H) {
    const D = wm.createRoot(s);
    let q = null, U = !1, T;
    const Q = new Promise((X) => {
      T = X;
    }), N = {
      ready(X) {
        if (U) {
          X && X !== q && Pr(X);
          return;
        }
        U = !0, q = X || null, T();
      }
    };
    return D.render(
      Uf.createElement(
        ah,
        { host: M, api: H, lifecycle: N },
        Uf.createElement(f, { host: M, api: H })
      )
    ), y.waitForReady && await Q, {
      destroy() {
        Pr(q), q = null, D.unmount();
      }
    };
  };
}
function Pn() {
  const f = Ct.useContext(fy);
  if (!f) throw new Error("ServiceRadar dashboard hooks must be used inside DashboardProvider");
  return f;
}
function Df(f) {
  return Array.isArray(f?.frames?.()) ? [...f.frames()] : [];
}
function xf(f) {
  return f?.theme?.() || (f?.isDarkMode?.() ? "dark" : "light");
}
function Pr(f) {
  f && (typeof f == "function" ? f() : typeof f.destroy == "function" && f.destroy());
}
const ty = /* @__PURE__ */ new WeakMap(), Kn = /* @__PURE__ */ new WeakMap(), sy = Object.freeze([]);
function oy(f, y) {
  const p = y?.decode || "auto", s = y?.shape || null, M = Array.isArray(y?.fallback) ? y.fallback : sy, H = Ct.useMemo(() => f ? p === "arrow" ? Kn.get(f) || M : p === "json" || !kn(f) ? _u(f, Mf(f), s) : Kn.get(f) || M : M, [f, p, s, M]), [D, q] = Ct.useState(H);
  return Ct.useEffect(() => {
    if (!f) {
      q(M);
      return;
    }
    if (p === "json" || p === "auto" && !kn(f)) {
      q(_u(f, Mf(f), s));
      return;
    }
    if (!kn(f)) {
      q(_u(f, Mf(f), s));
      return;
    }
    const U = Kn.get(f);
    if (Array.isArray(U)) {
      q(_u(f, U, s));
      return;
    }
    let T = !1;
    return Pm(f).then(({ rows: Q }) => {
      T || (Kn.set(f, Q), q(_u(f, Q, s)));
    }).catch(() => {
      T || q(M);
    }), () => {
      T = !0;
    };
  }, [f, p, s, M]), D;
}
function _u(f, y, p) {
  const s = Array.isArray(y) ? y : sy;
  if (!p) return s;
  let M = ty.get(f);
  M || (M = /* @__PURE__ */ new Map(), ty.set(f, M));
  const H = M.get(p);
  if (H) return H;
  const D = s.map((q) => sh(q, p));
  return M.set(p, D), D;
}
function sh(f, y) {
  if (!f || typeof f != "object") return {};
  const p = {};
  for (const s of Object.keys(y)) {
    const M = y[s];
    typeof M == "function" ? p[s] = M(f) : typeof M == "string" ? p[s] = f[M] : p[s] = f[s];
  }
  return p;
}
const Nf = Object.freeze(["sip_wss", "sip_tcp", "ari", "prometheus"]), oh = Object.freeze([
  { id: "last_15m", label: "15m" },
  { id: "last_1h", label: "1h" },
  { id: "last_6h", label: "6h" },
  { id: "last_24h", label: "24h" }
]);
function Jn(f, y, p, s) {
  const M = [
    "in:timeseries_metrics",
    `metric_name:"${f}"`,
    `time:${y || "last_1h"}`
  ];
  return p && p !== "all" && M.push(`target_device_ip:"${ly(p)}"`), s && s !== "all" && M.push(`tags.check:"${ly(s)}"`), M.push("sort:timestamp:desc", "limit:200"), M.join(" ");
}
function dh(f) {
  const y = typeof f == "string" ? f : "", p = y.match(/(?:^|\s)time:([^\s]+)/), s = y.match(/(?:^|\s)target_device_ip:(?:"([^"]*)"|([^\s]+))/), M = y.match(/(?:^|\s)tags\.check:(?:"([^"]*)"|([^\s]+))/), H = p?.[1] || "last_1h", D = s?.[1] ?? s?.[2] ?? "", q = M?.[1] ?? M?.[2] ?? "";
  return {
    timeRange: H,
    hostFilter: D || "all",
    checkFilter: Nf.includes(q) ? q : "all"
  };
}
function ly(f) {
  return String(f).replace(/["\\]/g, "");
}
function _l(f) {
  if (!f || typeof f != "object") return {};
  const y = f.tags;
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
function ti(f) {
  return !f || typeof f != "object" ? "" : typeof f.target_device_ip == "string" ? f.target_device_ip.trim() : "";
}
function Hl(f) {
  return ti(f) || (typeof f?.uid == "string" ? f.uid.trim() : "") || "unknown";
}
function rh(f) {
  const y = _l(f), p = ti(f), s = typeof f?.uid == "string" ? f.uid.trim() : "", M = y.host || s || p || "unknown";
  return p && M !== p ? `${M} (${p})` : M;
}
function Cl(f, y = null) {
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
function In(f) {
  const y = xa(f);
  return y ? new Date(y).toISOString().replace("T", " ").slice(0, 19) + "Z" : "--";
}
function Fn(f) {
  const y = Cl(f, null);
  return y === null ? "--" : y >= 100 ? `${y.toFixed(0)} ms` : `${y.toFixed(1)} ms`;
}
function wn(f, y, p) {
  const s = ti(f), H = _l(f).check || "";
  return !(y && y !== "all" && s !== y || p && p !== "all" && H !== p);
}
function $n(f, y) {
  const p = /* @__PURE__ */ new Map();
  for (const s of f) {
    const M = y(s), H = xa(s.timestamp), D = p.get(M);
    (!D || H >= xa(D.timestamp)) && p.set(M, s);
  }
  return Array.from(p.values());
}
function yh({
  probeRows: f = [],
  rttRows: y = [],
  onlineRows: p = [],
  totalRows: s = [],
  hostFilter: M = "all",
  checkFilter: H = "all",
  warnMs: D = 150,
  critMs: q = 500
}) {
  const U = [...f, ...y, ...p, ...s], T = new Set(U.map(ti).filter(Boolean));
  M && M !== "all" && T.add(M);
  const Q = Array.from(T).sort(), N = Nf, X = f.filter((m) => wn(m, M, H)), st = y.filter((m) => wn(m, M, H)), ct = p.filter((m) => wn(m, M, "all")), V = s.filter((m) => wn(m, M, "all")), Et = $n(X, (m) => {
    const O = _l(m);
    return `${Hl(m)}|${O.check || "unknown"}`;
  }), zt = Et.filter((m) => (Cl(m.value, 0) || 0) >= 1).length, Yt = Et.length, ot = /* @__PURE__ */ new Map();
  for (const m of st) {
    const O = xa(m.timestamp);
    if (O > 0) {
      const G = `${Hl(m)}|${_l(m).check || "unknown"}|${O}`;
      ot.set(G, m);
    }
  }
  const $ = /* @__PURE__ */ new Map();
  for (const m of $n(st, (O) => `${Hl(O)}|${_l(O).check || "unknown"}`))
    $.set(`${Hl(m)}|${_l(m).check || "unknown"}`, m);
  const bt = st.map((m) => ({
    ts: xa(m.timestamp),
    timestamp: m.timestamp,
    value: Cl(m.value, null),
    host: Hl(m),
    check: _l(m).check || "sip"
  })).filter((m) => m.value !== null).sort((m, O) => m.ts - O.ts), F = bt.length > 0 ? bt[bt.length - 1].value : null, x = bt.length > 0 ? bt.reduce((m, O) => m + O.value, 0) / bt.length : null, rt = $n(ct, (m) => Hl(m)), Vt = $n(V, (m) => Hl(m)), Ml = rt.length > 0 ? rt.reduce((m, O) => m + (Cl(O.value, 0) || 0), 0) : null, yl = Vt.length > 0 ? Vt.reduce((m, O) => m + (Cl(O.value, 0) || 0), 0) : null, Kt = Nf.map((m) => {
    const O = Et.filter((d) => _l(d).check === m), G = O.filter((d) => (Cl(d.value, 0) || 0) >= 1).length, I = O.length;
    let ut = "idle";
    return I > 0 && (ut = G === I ? "up" : G === 0 ? "down" : "degraded"), { mode: m, up: G, total: I, state: ut };
  }), Bl = /* @__PURE__ */ new Set([
    ...Et.map((m) => `${Hl(m)}|${_l(m).check || "unknown"}`),
    ...Array.from($.keys())
  ]), ml = /* @__PURE__ */ new Map();
  for (const m of Et)
    ml.set(`${Hl(m)}|${_l(m).check || "unknown"}`, m);
  const el = Array.from(Bl).map((m) => {
    const O = ml.get(m), G = O ? xa(O.timestamp) : 0, I = O ? G > 0 && ot.get(`${m}|${G}`) || null : $.get(m) || null, ut = O || I, d = _l(O), E = _l(I), j = O ? Cl(O.value, null) : null, C = I ? Cl(I.value, null) : null, K = O ? O.timestamp : I?.timestamp;
    let W = "normal";
    return C !== null && (C >= q ? W = "critical" : C >= D && (W = "warning")), {
      key: m,
      host: Hl(ut),
      deviceLabel: rh(ut),
      check: d.check || E.check || "unknown",
      transport: E.transport || d.transport || "--",
      statusCode: E.status_code ?? d.status_code ?? "--",
      rttMs: C,
      rttState: W,
      up: j === null ? null : j >= 1,
      timestamp: K
    };
  }).sort((m, O) => m.host.localeCompare(O.host) || m.check.localeCompare(O.check));
  return {
    hostOptions: Q,
    checkOptions: N,
    probesUp: zt,
    probesTotal: Yt,
    latestRtt: F,
    avgRtt: x,
    endpointsOnline: Ml,
    endpointsTotal: yl,
    modeStatus: Kt,
    rttPoints: bt,
    tableRows: el
  };
}
function mh(f, y, p, s, M) {
  const T = Math.max(10, y - 44 - 14), Q = Math.max(10, p - 14 - 24);
  if (!f || f.length === 0)
    return { empty: !0, padLeft: 44, padRight: 14, padTop: 14, padBottom: 24, innerW: T, innerH: Q };
  const N = Math.max(...f.map((F) => F.value), 10), X = Math.max(N * 1.15, s * 1.1, M * 1.1, 20), st = 0, ct = (F) => 14 + Q - (Math.min(Math.max(F, st), X) - st) / (X - st) * Q, V = f[0].ts, zt = f[f.length - 1].ts - V, Yt = (F, x) => f.length === 1 ? 44 + T / 2 : zt > 0 ? 44 + (F.ts - V) / zt * T : 44 + x / (f.length - 1) * T, ot = f.map((F, x) => ({
    x: Yt(F, x),
    y: ct(F.value),
    value: F.value,
    label: `${F.host} ${F.check}: ${Fn(F.value)} at ${In(F.timestamp)}`
  })), $ = ot.map((F, x) => `${x === 0 ? "M" : "L"}${F.x.toFixed(1)},${F.y.toFixed(1)}`).join(" "), bt = `${$} L${ot[ot.length - 1].x.toFixed(1)},${(14 + Q).toFixed(1)} L${ot[0].x.toFixed(1)},${(14 + Q).toFixed(1)} Z`;
  return {
    empty: !1,
    padLeft: 44,
    padRight: 14,
    padTop: 14,
    padBottom: 24,
    innerW: T,
    innerH: Q,
    maxY: X,
    linePath: $,
    areaPath: bt,
    coords: ot,
    warnY: ct(s),
    critY: ct(M)
  };
}
function hh(f) {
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
function ey(f, y) {
  return y === "up" || y === "normal" ? f.ok : y === "degraded" || y === "warning" ? f.warn : y === "down" || y === "critical" ? f.crit : f.muted;
}
function vh({ points: f, warnMs: y, critMs: p, colors: s }) {
  const D = Ct.useMemo(
    () => mh(f, 760, 210, y, p),
    [f, y, p]
  );
  return D.empty ? /* @__PURE__ */ R.jsx(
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
  ) : /* @__PURE__ */ R.jsxs(
    "svg",
    {
      viewBox: "0 0 760 210",
      style: { width: "100%", height: "auto", display: "block" },
      role: "img",
      "aria-label": "Asterisk SIP RTT latency trend chart",
      children: [
        /* @__PURE__ */ R.jsx(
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
        /* @__PURE__ */ R.jsx(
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
        /* @__PURE__ */ R.jsx("text", { x: D.padLeft - 6, y: D.padTop + 8, textAnchor: "end", fontSize: "10", fill: s.muted, children: Math.round(D.maxY) }),
        /* @__PURE__ */ R.jsx("text", { x: D.padLeft - 6, y: D.padTop + D.innerH, textAnchor: "end", fontSize: "10", fill: s.muted, children: "0" }),
        /* @__PURE__ */ R.jsxs("g", { children: [
          /* @__PURE__ */ R.jsx(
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
          /* @__PURE__ */ R.jsxs(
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
        /* @__PURE__ */ R.jsxs("g", { children: [
          /* @__PURE__ */ R.jsx(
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
          /* @__PURE__ */ R.jsxs(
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
        /* @__PURE__ */ R.jsx("path", { d: D.areaPath, fill: s.accentSoft }),
        /* @__PURE__ */ R.jsx("path", { d: D.linePath, fill: "none", stroke: s.accent, strokeWidth: "2", strokeLinejoin: "round" }),
        D.coords.map((q, U) => /* @__PURE__ */ R.jsx("circle", { cx: q.x, cy: q.y, r: "3", fill: q.value >= p ? s.crit : q.value >= y ? s.warn : s.accent, children: /* @__PURE__ */ R.jsx("title", { children: q.label }) }, U)),
        /* @__PURE__ */ R.jsx("text", { x: D.padLeft, y: 204, fontSize: "10", fill: s.muted, children: In(f[0].timestamp) }),
        /* @__PURE__ */ R.jsx("text", { x: D.padLeft + D.innerW, y: 204, textAnchor: "end", fontSize: "10", fill: s.muted, children: In(f[f.length - 1].timestamp) })
      ]
    }
  );
}
function dy() {
  const f = nh() === "dark", y = Ct.useMemo(() => hh(f), [f]), p = ch() || {}, s = ih(), M = Rf("probe_health"), H = Rf("sip_rtt"), D = Ir(M, { decode: "auto" }) || [], q = Ir(H, { decode: "auto" }) || [], U = Fr("ari_endpoints", { decode: "auto" }) || [], T = Fr("ari_endpoints_total", { decode: "auto" }) || [], { timeRange: Q, hostFilter: N, checkFilter: X } = Ct.useMemo(
    () => dh(M?.query || H?.query || ""),
    [M?.query, H?.query]
  ), st = Cl(p.sip_rtt_warn_ms, 150) ?? 150, ct = Cl(p.sip_rtt_crit_ms, 500) ?? 500, V = Ct.useMemo(
    () => yh({
      probeRows: D,
      rttRows: q,
      onlineRows: U,
      totalRows: T,
      hostFilter: N,
      checkFilter: X,
      warnMs: st,
      critMs: ct
    }),
    [D, q, U, T, N, X, st, ct]
  );
  function Et(x, rt, Vt) {
    if (!s || typeof s.update != "function") return;
    const Ml = Jn("asterisk.probe.up", x, rt, Vt);
    s.update(Ml, {
      probe_health: Ml,
      sip_rtt: Jn("asterisk.sip.rtt_ms", x, rt, Vt),
      ari_endpoints: Jn("asterisk.ari.endpoints_online", x, rt, "all"),
      ari_endpoints_total: Jn("asterisk.ari.endpoints_total", x, rt, "all")
    });
  }
  function zt(x) {
    Et(x, N, X);
  }
  function Yt(x) {
    Et(Q, x, X);
  }
  function ot(x) {
    Et(Q, N, x);
  }
  const $ = {
    background: y.card,
    border: `1px solid ${y.border}`,
    borderRadius: 10,
    padding: "14px 16px"
  }, bt = {
    background: y.card,
    color: y.text,
    border: `1px solid ${y.border}`,
    borderRadius: 6,
    padding: "5px 10px",
    fontSize: 12
  }, F = V.probesTotal === 0 ? y.muted : V.probesUp === V.probesTotal ? y.ok : V.probesUp === 0 ? y.crit : y.warn;
  return /* @__PURE__ */ R.jsxs(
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
        /* @__PURE__ */ R.jsxs(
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
              /* @__PURE__ */ R.jsxs("div", { children: [
                /* @__PURE__ */ R.jsx("h1", { style: { margin: 0, fontSize: 18, fontWeight: 600 }, children: "Asterisk PBX Monitoring" }),
                /* @__PURE__ */ R.jsx("p", { style: { margin: "3px 0 0", fontSize: 12, color: y.muted }, children: "SIP signaling probes, RTT latency thresholds, and ARI endpoint availability (source: plugin:asterisk)" })
              ] }),
              /* @__PURE__ */ R.jsxs("div", { style: { display: "flex", flexWrap: "wrap", alignItems: "center", gap: 8 }, children: [
                /* @__PURE__ */ R.jsxs(
                  "select",
                  {
                    "aria-label": "Filter by PBX host",
                    style: bt,
                    value: N,
                    onChange: (x) => Yt(x.target.value),
                    children: [
                      /* @__PURE__ */ R.jsx("option", { value: "all", children: "All PBX hosts" }),
                      V.hostOptions.map((x) => /* @__PURE__ */ R.jsx("option", { value: x, children: x }, x))
                    ]
                  }
                ),
                /* @__PURE__ */ R.jsxs(
                  "select",
                  {
                    "aria-label": "Filter by check mode",
                    style: bt,
                    value: X,
                    onChange: (x) => ot(x.target.value),
                    children: [
                      /* @__PURE__ */ R.jsx("option", { value: "all", children: "All check modes" }),
                      V.checkOptions.map((x) => /* @__PURE__ */ R.jsx("option", { value: x, children: x }, x))
                    ]
                  }
                ),
                /* @__PURE__ */ R.jsx(
                  "div",
                  {
                    role: "group",
                    "aria-label": "Time range selector",
                    style: { display: "inline-flex", border: `1px solid ${y.border}`, borderRadius: 6, overflow: "hidden" },
                    children: oh.map((x) => {
                      const rt = x.id === Q;
                      return /* @__PURE__ */ R.jsx(
                        "button",
                        {
                          type: "button",
                          "aria-pressed": rt,
                          onClick: () => zt(x.id),
                          style: {
                            border: 0,
                            padding: "5px 10px",
                            fontSize: 12,
                            cursor: "pointer",
                            background: rt ? y.accent : y.card,
                            color: rt ? "#ffffff" : y.text,
                            fontWeight: rt ? 600 : 400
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
        /* @__PURE__ */ R.jsxs(
          "section",
          {
            style: {
              display: "grid",
              gridTemplateColumns: "repeat(auto-fit, minmax(200px, 1fr))",
              gap: 12
            },
            children: [
              /* @__PURE__ */ R.jsxs("div", { style: $, children: [
                /* @__PURE__ */ R.jsx("div", { style: { fontSize: 11, color: y.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "PBX Probes Up" }),
                /* @__PURE__ */ R.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ R.jsx("span", { style: { fontSize: 26, fontWeight: 700, color: F, fontVariantNumeric: "tabular-nums" }, children: V.probesTotal > 0 ? `${V.probesUp}/${V.probesTotal}` : "--" }),
                  /* @__PURE__ */ R.jsx("span", { style: { fontSize: 12, color: y.muted }, children: V.probesTotal > 0 ? "up" : "no probes" })
                ] })
              ] }),
              /* @__PURE__ */ R.jsxs("div", { style: $, children: [
                /* @__PURE__ */ R.jsx("div", { style: { fontSize: 11, color: y.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "SIP RTT (Latest / Avg)" }),
                /* @__PURE__ */ R.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ R.jsx(
                    "span",
                    {
                      style: {
                        fontSize: 26,
                        fontWeight: 700,
                        fontVariantNumeric: "tabular-nums",
                        color: V.latestRtt !== null && V.latestRtt >= ct ? y.crit : V.latestRtt !== null && V.latestRtt >= st ? y.warn : y.text
                      },
                      children: Fn(V.latestRtt)
                    }
                  ),
                  /* @__PURE__ */ R.jsxs("span", { style: { fontSize: 12, color: y.muted }, children: [
                    "avg ",
                    Fn(V.avgRtt)
                  ] })
                ] })
              ] }),
              /* @__PURE__ */ R.jsxs("div", { style: $, children: [
                /* @__PURE__ */ R.jsx("div", { style: { fontSize: 11, color: y.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "ARI Endpoints Online / Total" }),
                /* @__PURE__ */ R.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ R.jsxs("span", { style: { fontSize: 26, fontWeight: 700, fontVariantNumeric: "tabular-nums" }, children: [
                    V.endpointsOnline !== null ? V.endpointsOnline : "--",
                    " / ",
                    V.endpointsTotal !== null ? V.endpointsTotal : "--"
                  ] }),
                  /* @__PURE__ */ R.jsx("span", { style: { fontSize: 12, color: y.muted }, children: "registered" })
                ] })
              ] }),
              /* @__PURE__ */ R.jsxs("div", { style: $, children: [
                /* @__PURE__ */ R.jsx("div", { style: { fontSize: 11, color: y.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "Active Check Modes" }),
                /* @__PURE__ */ R.jsx("div", { style: { display: "flex", flexWrap: "wrap", gap: 6, marginTop: 10 }, children: V.modeStatus.map((x) => {
                  const rt = ey(y, x.state);
                  return /* @__PURE__ */ R.jsxs(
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
                        /* @__PURE__ */ R.jsx("span", { style: { width: 7, height: 7, borderRadius: "50%", background: rt } }),
                        x.mode,
                        x.total > 0 ? ` (${x.up}/${x.total})` : ""
                      ]
                    },
                    x.mode
                  );
                }) })
              ] })
            ]
          }
        ),
        /* @__PURE__ */ R.jsxs("section", { style: $, children: [
          /* @__PURE__ */ R.jsxs("div", { style: { display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 10 }, children: [
            /* @__PURE__ */ R.jsx("h2", { style: { margin: 0, fontSize: 14, fontWeight: 600 }, children: "SIP RTT Latency Trend" }),
            /* @__PURE__ */ R.jsxs("span", { style: { fontSize: 11, color: y.muted }, children: [
              "warn ",
              st,
              " ms | crit ",
              ct,
              " ms | window ",
              Q
            ] })
          ] }),
          /* @__PURE__ */ R.jsx(vh, { points: V.rttPoints, warnMs: st, critMs: ct, colors: y })
        ] }),
        /* @__PURE__ */ R.jsxs("section", { style: $, children: [
          /* @__PURE__ */ R.jsxs("div", { style: { display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 10 }, children: [
            /* @__PURE__ */ R.jsx("h2", { style: { margin: 0, fontSize: 14, fontWeight: 600 }, children: "Probe Status" }),
            /* @__PURE__ */ R.jsxs("span", { style: { fontSize: 11, color: y.muted }, children: [
              V.tableRows.length,
              " rows"
            ] })
          ] }),
          V.tableRows.length === 0 ? /* @__PURE__ */ R.jsx(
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
          ) : /* @__PURE__ */ R.jsx("div", { style: { overflowX: "auto" }, children: /* @__PURE__ */ R.jsxs("table", { style: { width: "100%", borderCollapse: "collapse", fontSize: 12 }, children: [
            /* @__PURE__ */ R.jsx("thead", { children: /* @__PURE__ */ R.jsxs("tr", { style: { textAlign: "left", borderBottom: `1px solid ${y.border}`, color: y.muted }, children: [
              /* @__PURE__ */ R.jsx("th", { style: { padding: "8px 10px" }, children: "Host / Device" }),
              /* @__PURE__ */ R.jsx("th", { style: { padding: "8px 10px" }, children: "Check" }),
              /* @__PURE__ */ R.jsx("th", { style: { padding: "8px 10px" }, children: "Transport" }),
              /* @__PURE__ */ R.jsx("th", { style: { padding: "8px 10px" }, children: "Status Code" }),
              /* @__PURE__ */ R.jsx("th", { style: { padding: "8px 10px" }, children: "RTT (ms)" }),
              /* @__PURE__ */ R.jsx("th", { style: { padding: "8px 10px" }, children: "Status" }),
              /* @__PURE__ */ R.jsx("th", { style: { padding: "8px 10px" }, children: "Last Observed" })
            ] }) }),
            /* @__PURE__ */ R.jsx("tbody", { children: V.tableRows.map((x) => /* @__PURE__ */ R.jsxs("tr", { style: { borderBottom: `1px solid ${y.border}` }, children: [
              /* @__PURE__ */ R.jsx("td", { style: { padding: "8px 10px", fontWeight: 500 }, children: x.deviceLabel }),
              /* @__PURE__ */ R.jsx("td", { style: { padding: "8px 10px" }, children: /* @__PURE__ */ R.jsx("code", { style: { fontSize: 11 }, children: x.check }) }),
              /* @__PURE__ */ R.jsx("td", { style: { padding: "8px 10px" }, children: x.transport }),
              /* @__PURE__ */ R.jsx("td", { style: { padding: "8px 10px", fontVariantNumeric: "tabular-nums" }, children: x.statusCode }),
              /* @__PURE__ */ R.jsx(
                "td",
                {
                  style: {
                    padding: "8px 10px",
                    fontVariantNumeric: "tabular-nums",
                    color: ey(y, x.rttState),
                    fontWeight: x.rttState === "normal" ? 400 : 600
                  },
                  children: Fn(x.rttMs)
                }
              ),
              /* @__PURE__ */ R.jsx("td", { style: { padding: "8px 10px" }, children: /* @__PURE__ */ R.jsxs(
                "span",
                {
                  style: {
                    display: "inline-flex",
                    alignItems: "center",
                    gap: 5,
                    color: x.up === !0 ? y.ok : x.up === !1 ? y.crit : y.muted,
                    fontWeight: 600
                  },
                  children: [
                    /* @__PURE__ */ R.jsx(
                      "span",
                      {
                        style: {
                          width: 7,
                          height: 7,
                          borderRadius: "50%",
                          background: x.up === !0 ? y.ok : x.up === !1 ? y.crit : y.muted
                        }
                      }
                    ),
                    x.up === !0 ? "UP" : x.up === !1 ? "DOWN" : "UNKNOWN"
                  ]
                }
              ) }),
              /* @__PURE__ */ R.jsx("td", { style: { padding: "8px 10px", color: y.muted, fontVariantNumeric: "tabular-nums" }, children: In(x.timestamp) })
            ] }, x.key)) })
          ] }) })
        ] })
      ]
    }
  );
}
const ry = fh(dy), Bf = /* @__PURE__ */ new Map(), ay = /* @__PURE__ */ new WeakMap(), Wn = /* @__PURE__ */ new WeakMap(), uy = /* @__PURE__ */ new WeakMap(), ny = /* @__PURE__ */ new Set();
Bf.set("__bundle__", "");
function gh() {
  for (const f of Bf.values())
    if (f) return !0;
  return !1;
}
function Sh() {
  const f = [];
  for (const y of Bf.values())
    y && f.push(y);
  return f.join(`
`);
}
function jf(f) {
  if (f) {
    if (typeof f.remove == "function") {
      f.remove();
      return;
    }
    f.parentNode?.removeChild?.(f);
  }
}
function bh(f) {
  if (f?.children)
    for (const y of Array.from(f.children))
      (y?.hasAttribute?.("data-sr-dashboard-styles") || y?.hasAttribute?.("data-sr-dashboard-mount")) && jf(y);
}
function iy(f) {
  typeof f == "function" ? f() : f?.destroy?.();
}
function yy(f) {
  if (typeof f != "function") return f;
  const y = ay.get(f);
  if (y) return y;
  const p = function(M, H, D) {
    if (!M || typeof M.ownerDocument?.createElement != "function")
      return f(M, H, D);
    const q = Wn.get(M);
    q && q.destroy(), bh(M);
    const U = /* @__PURE__ */ Symbol("sr-dashboard-mount");
    uy.set(M, U);
    const T = M.ownerDocument, Q = gh();
    let N = null, X = null, st = M;
    Q && (N = T.createElement("style"), N.setAttribute("data-sr-dashboard-styles", "true"), N.textContent = Sh(), M.appendChild(N), X = T.createElement("div"), X.setAttribute("data-sr-dashboard-mount", "true"), X.style && (X.style.cssText = "width:100%;height:100%;min-height:inherit"), M.appendChild(X), st = X);
    const ct = { root: M, styleEl: N };
    ny.add(ct);
    let V = !1, Et = !1;
    const zt = () => {
      ny.delete(ct), jf(X), jf(ct.styleEl), ct.styleEl = null, N = null, X = null;
    }, Yt = ($) => {
      if (uy.get(M) !== U) {
        try {
          iy($);
        } finally {
          zt();
        }
        return { destroy() {
        } };
      }
      V = !0;
      const bt = () => {
        if (!Et) {
          Et = !0, Wn.get(M) === F && Wn.delete(M);
          try {
            iy($);
          } finally {
            zt();
          }
        }
      }, F = $ && typeof $ == "object" ? { ...$, destroy: bt } : { destroy: bt };
      return Wn.set(M, F), F;
    }, ot = ($) => {
      throw V || zt(), $;
    };
    try {
      const $ = f(st, H, D);
      return $ && typeof $.then == "function" ? $.then(Yt, ot) : Yt($);
    } catch ($) {
      ot($);
    }
  };
  return ay.set(f, p), p;
}
const ph = dy, Th = yy(ry), zh = yy(ry);
export {
  ph as Dashboard,
  zh as default,
  Th as mountDashboard
};

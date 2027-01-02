function Bm(f) {
  return f && f.__esModule && Object.prototype.hasOwnProperty.call(f, "default") ? f.default : f;
}
var Tf = { exports: {} }, Au = {};
var Xd;
function qm() {
  if (Xd) return Au;
  Xd = 1;
  var f = /* @__PURE__ */ Symbol.for("react.transitional.element"), r = /* @__PURE__ */ Symbol.for("react.fragment");
  function p(s, S, H) {
    var Y = null;
    if (H !== void 0 && (Y = "" + H), S.key !== void 0 && (Y = "" + S.key), "key" in S) {
      H = {};
      for (var D in S)
        D !== "key" && (H[D] = S[D]);
    } else H = S;
    return S = H.ref, {
      $$typeof: f,
      type: s,
      key: Y,
      ref: S !== void 0 ? S : null,
      props: H
    };
  }
  return Au.Fragment = r, Au.jsx = p, Au.jsxs = p, Au;
}
var Zd;
function Ym() {
  return Zd || (Zd = 1, Tf.exports = qm()), Tf.exports;
}
var U = Ym(), zf = { exports: {} }, w = {};
var Ld;
function Qm() {
  if (Ld) return w;
  Ld = 1;
  var f = /* @__PURE__ */ Symbol.for("react.transitional.element"), r = /* @__PURE__ */ Symbol.for("react.portal"), p = /* @__PURE__ */ Symbol.for("react.fragment"), s = /* @__PURE__ */ Symbol.for("react.strict_mode"), S = /* @__PURE__ */ Symbol.for("react.profiler"), H = /* @__PURE__ */ Symbol.for("react.consumer"), Y = /* @__PURE__ */ Symbol.for("react.context"), D = /* @__PURE__ */ Symbol.for("react.forward_ref"), x = /* @__PURE__ */ Symbol.for("react.suspense"), T = /* @__PURE__ */ Symbol.for("react.memo"), G = /* @__PURE__ */ Symbol.for("react.lazy"), j = /* @__PURE__ */ Symbol.for("react.activity"), Z = Symbol.iterator;
  function ot(y) {
    return y === null || typeof y != "object" ? null : (y = Z && y[Z] || y["@@iterator"], typeof y == "function" ? y : null);
  }
  var St = {
    isMounted: function() {
      return !1;
    },
    enqueueForceUpdate: function() {
    },
    enqueueReplaceState: function() {
    },
    enqueueSetState: function() {
    }
  }, rt = Object.assign, Ot = {};
  function mt(y, M, N) {
    this.props = y, this.context = M, this.refs = Ot, this.updater = N || St;
  }
  mt.prototype.isReactComponent = {}, mt.prototype.setState = function(y, M) {
    if (typeof y != "object" && typeof y != "function" && y != null)
      throw Error(
        "takes an object of state variables to update or a function which returns an object of state variables."
      );
    this.updater.enqueueSetState(this, y, M, "setState");
  }, mt.prototype.forceUpdate = function(y) {
    this.updater.enqueueForceUpdate(this, y, "forceUpdate");
  };
  function zt() {
  }
  zt.prototype = mt.prototype;
  function ut(y, M, N) {
    this.props = y, this.context = M, this.refs = Ot, this.updater = N || St;
  }
  var X = ut.prototype = new zt();
  X.constructor = ut, rt(X, mt.prototype), X.isPureReactComponent = !0;
  var _t = Array.isArray;
  function W() {
  }
  var V = { H: null, A: null, T: null, S: null }, Yt = Object.prototype.hasOwnProperty;
  function Qt(y, M, N) {
    var B = N.ref;
    return {
      $$typeof: f,
      type: y,
      key: M,
      ref: B !== void 0 ? B : null,
      props: N
    };
  }
  function vl(y, M) {
    return Qt(y.type, M, y.props);
  }
  function Wt(y) {
    return typeof y == "object" && y !== null && y.$$typeof === f;
  }
  function C(y) {
    var M = { "=": "=0", ":": "=2" };
    return "$" + y.replace(/[=:]/g, function(N) {
      return M[N];
    });
  }
  var Dt = /\/+/g;
  function It(y, M) {
    return typeof y == "object" && y !== null && y.key != null ? C("" + y.key) : M.toString(36);
  }
  function Zt(y) {
    switch (y.status) {
      case "fulfilled":
        return y.value;
      case "rejected":
        throw y.reason;
      default:
        switch (typeof y.status == "string" ? y.then(W, W) : (y.status = "pending", y.then(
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
  function _(y, M, N, B, J) {
    var F = typeof y;
    (F === "undefined" || F === "boolean") && (y = null);
    var at = !1;
    if (y === null) at = !0;
    else
      switch (F) {
        case "bigint":
        case "string":
        case "number":
          at = !0;
          break;
        case "object":
          switch (y.$$typeof) {
            case f:
            case r:
              at = !0;
              break;
            case G:
              return at = y._init, _(
                at(y._payload),
                M,
                N,
                B,
                J
              );
          }
      }
    if (at)
      return J = J(y), at = B === "" ? "." + It(y, 0) : B, _t(J) ? (N = "", at != null && (N = at.replace(Dt, "$&/") + "/"), _(J, M, N, "", function(Ua) {
        return Ua;
      })) : J != null && (Wt(J) && (J = vl(
        J,
        N + (J.key == null || y && y.key === J.key ? "" : ("" + J.key).replace(
          Dt,
          "$&/"
        ) + "/") + at
      )), M.push(J)), 1;
    at = 0;
    var kt = B === "" ? "." : B + ":";
    if (_t(y))
      for (var xt = 0; xt < y.length; xt++)
        B = y[xt], F = kt + It(B, xt), at += _(
          B,
          M,
          N,
          F,
          J
        );
    else if (xt = ot(y), typeof xt == "function")
      for (y = xt.call(y), xt = 0; !(B = y.next()).done; )
        B = B.value, F = kt + It(B, xt++), at += _(
          B,
          M,
          N,
          F,
          J
        );
    else if (F === "object") {
      if (typeof y.then == "function")
        return _(
          Zt(y),
          M,
          N,
          B,
          J
        );
      throw M = String(y), Error(
        "Objects are not valid as a React child (found: " + (M === "[object Object]" ? "object with keys {" + Object.keys(y).join(", ") + "}" : M) + "). If you meant to render a collection of children, use an array instead."
      );
    }
    return at;
  }
  function z(y, M, N) {
    if (y == null) return y;
    var B = [], J = 0;
    return _(y, B, "", "", function(F) {
      return M.call(N, F, J++);
    }), B;
  }
  function R(y) {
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
  var nt = typeof reportError == "function" ? reportError : function(y) {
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
  }, it = {
    map: z,
    forEach: function(y, M, N) {
      z(
        y,
        function() {
          M.apply(this, arguments);
        },
        N
      );
    },
    count: function(y) {
      var M = 0;
      return z(y, function() {
        M++;
      }), M;
    },
    toArray: function(y) {
      return z(y, function(M) {
        return M;
      }) || [];
    },
    only: function(y) {
      if (!Wt(y))
        throw Error(
          "React.Children.only expected to receive a single React element child."
        );
      return y;
    }
  };
  return w.Activity = j, w.Children = it, w.Component = mt, w.Fragment = p, w.Profiler = S, w.PureComponent = ut, w.StrictMode = s, w.Suspense = x, w.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = V, w.__COMPILER_RUNTIME = {
    __proto__: null,
    c: function(y) {
      return V.H.useMemoCache(y);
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
    var B = rt({}, y.props), J = y.key;
    if (M != null)
      for (F in M.key !== void 0 && (J = "" + M.key), M)
        !Yt.call(M, F) || F === "key" || F === "__self" || F === "__source" || F === "ref" && M.ref === void 0 || (B[F] = M[F]);
    var F = arguments.length - 2;
    if (F === 1) B.children = N;
    else if (1 < F) {
      for (var at = Array(F), kt = 0; kt < F; kt++)
        at[kt] = arguments[kt + 2];
      B.children = at;
    }
    return Qt(y.type, J, B);
  }, w.createContext = function(y) {
    return y = {
      $$typeof: Y,
      _currentValue: y,
      _currentValue2: y,
      _threadCount: 0,
      Provider: null,
      Consumer: null
    }, y.Provider = y, y.Consumer = {
      $$typeof: H,
      _context: y
    }, y;
  }, w.createElement = function(y, M, N) {
    var B, J = {}, F = null;
    if (M != null)
      for (B in M.key !== void 0 && (F = "" + M.key), M)
        Yt.call(M, B) && B !== "key" && B !== "__self" && B !== "__source" && (J[B] = M[B]);
    var at = arguments.length - 2;
    if (at === 1) J.children = N;
    else if (1 < at) {
      for (var kt = Array(at), xt = 0; xt < at; xt++)
        kt[xt] = arguments[xt + 2];
      J.children = kt;
    }
    if (y && y.defaultProps)
      for (B in at = y.defaultProps, at)
        J[B] === void 0 && (J[B] = at[B]);
    return Qt(y, F, J);
  }, w.createRef = function() {
    return { current: null };
  }, w.forwardRef = function(y) {
    return { $$typeof: D, render: y };
  }, w.isValidElement = Wt, w.lazy = function(y) {
    return {
      $$typeof: G,
      _payload: { _status: -1, _result: y },
      _init: R
    };
  }, w.memo = function(y, M) {
    return {
      $$typeof: T,
      type: y,
      compare: M === void 0 ? null : M
    };
  }, w.startTransition = function(y) {
    var M = V.T, N = {};
    V.T = N;
    try {
      var B = y(), J = V.S;
      J !== null && J(N, B), typeof B == "object" && B !== null && typeof B.then == "function" && B.then(W, nt);
    } catch (F) {
      nt(F);
    } finally {
      M !== null && N.types !== null && (M.types = N.types), V.T = M;
    }
  }, w.unstable_useCacheRefresh = function() {
    return V.H.useCacheRefresh();
  }, w.use = function(y) {
    return V.H.use(y);
  }, w.useActionState = function(y, M, N) {
    return V.H.useActionState(y, M, N);
  }, w.useCallback = function(y, M) {
    return V.H.useCallback(y, M);
  }, w.useContext = function(y) {
    return V.H.useContext(y);
  }, w.useDebugValue = function() {
  }, w.useDeferredValue = function(y, M) {
    return V.H.useDeferredValue(y, M);
  }, w.useEffect = function(y, M) {
    return V.H.useEffect(y, M);
  }, w.useEffectEvent = function(y) {
    return V.H.useEffectEvent(y);
  }, w.useId = function() {
    return V.H.useId();
  }, w.useImperativeHandle = function(y, M, N) {
    return V.H.useImperativeHandle(y, M, N);
  }, w.useInsertionEffect = function(y, M) {
    return V.H.useInsertionEffect(y, M);
  }, w.useLayoutEffect = function(y, M) {
    return V.H.useLayoutEffect(y, M);
  }, w.useMemo = function(y, M) {
    return V.H.useMemo(y, M);
  }, w.useOptimistic = function(y, M) {
    return V.H.useOptimistic(y, M);
  }, w.useReducer = function(y, M, N) {
    return V.H.useReducer(y, M, N);
  }, w.useRef = function(y) {
    return V.H.useRef(y);
  }, w.useState = function(y) {
    return V.H.useState(y);
  }, w.useSyncExternalStore = function(y, M, N) {
    return V.H.useSyncExternalStore(
      y,
      M,
      N
    );
  }, w.useTransition = function() {
    return V.H.useTransition();
  }, w.version = "19.2.9", w;
}
var Vd;
function Cf() {
  return Vd || (Vd = 1, zf.exports = Qm()), zf.exports;
}
var Bt = Cf();
const Rf = /* @__PURE__ */ Bm(Bt);
var Af = { exports: {} }, _u = {}, _f = { exports: {} }, Ef = {};
var Kd;
function Gm() {
  return Kd || (Kd = 1, (function(f) {
    function r(_, z) {
      var R = _.length;
      _.push(z);
      t: for (; 0 < R; ) {
        var nt = R - 1 >>> 1, it = _[nt];
        if (0 < S(it, z))
          _[nt] = z, _[R] = it, R = nt;
        else break t;
      }
    }
    function p(_) {
      return _.length === 0 ? null : _[0];
    }
    function s(_) {
      if (_.length === 0) return null;
      var z = _[0], R = _.pop();
      if (R !== z) {
        _[0] = R;
        t: for (var nt = 0, it = _.length, y = it >>> 1; nt < y; ) {
          var M = 2 * (nt + 1) - 1, N = _[M], B = M + 1, J = _[B];
          if (0 > S(N, R))
            B < it && 0 > S(J, N) ? (_[nt] = J, _[B] = R, nt = B) : (_[nt] = N, _[M] = R, nt = M);
          else if (B < it && 0 > S(J, R))
            _[nt] = J, _[B] = R, nt = B;
          else break t;
        }
      }
      return z;
    }
    function S(_, z) {
      var R = _.sortIndex - z.sortIndex;
      return R !== 0 ? R : _.id - z.id;
    }
    if (f.unstable_now = void 0, typeof performance == "object" && typeof performance.now == "function") {
      var H = performance;
      f.unstable_now = function() {
        return H.now();
      };
    } else {
      var Y = Date, D = Y.now();
      f.unstable_now = function() {
        return Y.now() - D;
      };
    }
    var x = [], T = [], G = 1, j = null, Z = 3, ot = !1, St = !1, rt = !1, Ot = !1, mt = typeof setTimeout == "function" ? setTimeout : null, zt = typeof clearTimeout == "function" ? clearTimeout : null, ut = typeof setImmediate < "u" ? setImmediate : null;
    function X(_) {
      for (var z = p(T); z !== null; ) {
        if (z.callback === null) s(T);
        else if (z.startTime <= _)
          s(T), z.sortIndex = z.expirationTime, r(x, z);
        else break;
        z = p(T);
      }
    }
    function _t(_) {
      if (rt = !1, X(_), !St)
        if (p(x) !== null)
          St = !0, W || (W = !0, C());
        else {
          var z = p(T);
          z !== null && Zt(_t, z.startTime - _);
        }
    }
    var W = !1, V = -1, Yt = 5, Qt = -1;
    function vl() {
      return Ot ? !0 : !(f.unstable_now() - Qt < Yt);
    }
    function Wt() {
      if (Ot = !1, W) {
        var _ = f.unstable_now();
        Qt = _;
        var z = !0;
        try {
          t: {
            St = !1, rt && (rt = !1, zt(V), V = -1), ot = !0;
            var R = Z;
            try {
              l: {
                for (X(_), j = p(x); j !== null && !(j.expirationTime > _ && vl()); ) {
                  var nt = j.callback;
                  if (typeof nt == "function") {
                    j.callback = null, Z = j.priorityLevel;
                    var it = nt(
                      j.expirationTime <= _
                    );
                    if (_ = f.unstable_now(), typeof it == "function") {
                      j.callback = it, X(_), z = !0;
                      break l;
                    }
                    j === p(x) && s(x), X(_);
                  } else s(x);
                  j = p(x);
                }
                if (j !== null) z = !0;
                else {
                  var y = p(T);
                  y !== null && Zt(
                    _t,
                    y.startTime - _
                  ), z = !1;
                }
              }
              break t;
            } finally {
              j = null, Z = R, ot = !1;
            }
            z = void 0;
          }
        } finally {
          z ? C() : W = !1;
        }
      }
    }
    var C;
    if (typeof ut == "function")
      C = function() {
        ut(Wt);
      };
    else if (typeof MessageChannel < "u") {
      var Dt = new MessageChannel(), It = Dt.port2;
      Dt.port1.onmessage = Wt, C = function() {
        It.postMessage(null);
      };
    } else
      C = function() {
        mt(Wt, 0);
      };
    function Zt(_, z) {
      V = mt(function() {
        _(f.unstable_now());
      }, z);
    }
    f.unstable_IdlePriority = 5, f.unstable_ImmediatePriority = 1, f.unstable_LowPriority = 4, f.unstable_NormalPriority = 3, f.unstable_Profiling = null, f.unstable_UserBlockingPriority = 2, f.unstable_cancelCallback = function(_) {
      _.callback = null;
    }, f.unstable_forceFrameRate = function(_) {
      0 > _ || 125 < _ ? console.error(
        "forceFrameRate takes a positive int between 0 and 125, forcing frame rates higher than 125 fps is not supported"
      ) : Yt = 0 < _ ? Math.floor(1e3 / _) : 5;
    }, f.unstable_getCurrentPriorityLevel = function() {
      return Z;
    }, f.unstable_next = function(_) {
      switch (Z) {
        case 1:
        case 2:
        case 3:
          var z = 3;
          break;
        default:
          z = Z;
      }
      var R = Z;
      Z = z;
      try {
        return _();
      } finally {
        Z = R;
      }
    }, f.unstable_requestPaint = function() {
      Ot = !0;
    }, f.unstable_runWithPriority = function(_, z) {
      switch (_) {
        case 1:
        case 2:
        case 3:
        case 4:
        case 5:
          break;
        default:
          _ = 3;
      }
      var R = Z;
      Z = _;
      try {
        return z();
      } finally {
        Z = R;
      }
    }, f.unstable_scheduleCallback = function(_, z, R) {
      var nt = f.unstable_now();
      switch (typeof R == "object" && R !== null ? (R = R.delay, R = typeof R == "number" && 0 < R ? nt + R : nt) : R = nt, _) {
        case 1:
          var it = -1;
          break;
        case 2:
          it = 250;
          break;
        case 5:
          it = 1073741823;
          break;
        case 4:
          it = 1e4;
          break;
        default:
          it = 5e3;
      }
      return it = R + it, _ = {
        id: G++,
        callback: z,
        priorityLevel: _,
        startTime: R,
        expirationTime: it,
        sortIndex: -1
      }, R > nt ? (_.sortIndex = R, r(T, _), p(x) === null && _ === p(T) && (rt ? (zt(V), V = -1) : rt = !0, Zt(_t, R - nt))) : (_.sortIndex = it, r(x, _), St || ot || (St = !0, W || (W = !0, C()))), _;
    }, f.unstable_shouldYield = vl, f.unstable_wrapCallback = function(_) {
      var z = Z;
      return function() {
        var R = Z;
        Z = z;
        try {
          return _.apply(this, arguments);
        } finally {
          Z = R;
        }
      };
    };
  })(Ef)), Ef;
}
var Jd;
function Xm() {
  return Jd || (Jd = 1, _f.exports = Gm()), _f.exports;
}
var Mf = { exports: {} }, $t = {};
var wd;
function Zm() {
  if (wd) return $t;
  wd = 1;
  var f = Cf();
  function r(x) {
    var T = "https://react.dev/errors/" + x;
    if (1 < arguments.length) {
      T += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var G = 2; G < arguments.length; G++)
        T += "&args[]=" + encodeURIComponent(arguments[G]);
    }
    return "Minified React error #" + x + "; visit " + T + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function p() {
  }
  var s = {
    d: {
      f: p,
      r: function() {
        throw Error(r(522));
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
  }, S = /* @__PURE__ */ Symbol.for("react.portal");
  function H(x, T, G) {
    var j = 3 < arguments.length && arguments[3] !== void 0 ? arguments[3] : null;
    return {
      $$typeof: S,
      key: j == null ? null : "" + j,
      children: x,
      containerInfo: T,
      implementation: G
    };
  }
  var Y = f.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE;
  function D(x, T) {
    if (x === "font") return "";
    if (typeof T == "string")
      return T === "use-credentials" ? T : "";
  }
  return $t.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = s, $t.createPortal = function(x, T) {
    var G = 2 < arguments.length && arguments[2] !== void 0 ? arguments[2] : null;
    if (!T || T.nodeType !== 1 && T.nodeType !== 9 && T.nodeType !== 11)
      throw Error(r(299));
    return H(x, T, null, G);
  }, $t.flushSync = function(x) {
    var T = Y.T, G = s.p;
    try {
      if (Y.T = null, s.p = 2, x) return x();
    } finally {
      Y.T = T, s.p = G, s.d.f();
    }
  }, $t.preconnect = function(x, T) {
    typeof x == "string" && (T ? (T = T.crossOrigin, T = typeof T == "string" ? T === "use-credentials" ? T : "" : void 0) : T = null, s.d.C(x, T));
  }, $t.prefetchDNS = function(x) {
    typeof x == "string" && s.d.D(x);
  }, $t.preinit = function(x, T) {
    if (typeof x == "string" && T && typeof T.as == "string") {
      var G = T.as, j = D(G, T.crossOrigin), Z = typeof T.integrity == "string" ? T.integrity : void 0, ot = typeof T.fetchPriority == "string" ? T.fetchPriority : void 0;
      G === "style" ? s.d.S(
        x,
        typeof T.precedence == "string" ? T.precedence : void 0,
        {
          crossOrigin: j,
          integrity: Z,
          fetchPriority: ot
        }
      ) : G === "script" && s.d.X(x, {
        crossOrigin: j,
        integrity: Z,
        fetchPriority: ot,
        nonce: typeof T.nonce == "string" ? T.nonce : void 0
      });
    }
  }, $t.preinitModule = function(x, T) {
    if (typeof x == "string")
      if (typeof T == "object" && T !== null) {
        if (T.as == null || T.as === "script") {
          var G = D(
            T.as,
            T.crossOrigin
          );
          s.d.M(x, {
            crossOrigin: G,
            integrity: typeof T.integrity == "string" ? T.integrity : void 0,
            nonce: typeof T.nonce == "string" ? T.nonce : void 0
          });
        }
      } else T == null && s.d.M(x);
  }, $t.preload = function(x, T) {
    if (typeof x == "string" && typeof T == "object" && T !== null && typeof T.as == "string") {
      var G = T.as, j = D(G, T.crossOrigin);
      s.d.L(x, G, {
        crossOrigin: j,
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
  }, $t.preloadModule = function(x, T) {
    if (typeof x == "string")
      if (T) {
        var G = D(T.as, T.crossOrigin);
        s.d.m(x, {
          as: typeof T.as == "string" && T.as !== "script" ? T.as : void 0,
          crossOrigin: G,
          integrity: typeof T.integrity == "string" ? T.integrity : void 0
        });
      } else s.d.m(x);
  }, $t.requestFormReset = function(x) {
    s.d.r(x);
  }, $t.unstable_batchedUpdates = function(x, T) {
    return x(T);
  }, $t.useFormState = function(x, T, G) {
    return Y.H.useFormState(x, T, G);
  }, $t.useFormStatus = function() {
    return Y.H.useHostTransitionStatus();
  }, $t.version = "19.2.9", $t;
}
var $d;
function Lm() {
  if ($d) return Mf.exports;
  $d = 1;
  function f() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(f);
      } catch (r) {
        console.error(r);
      }
  }
  return f(), Mf.exports = Zm(), Mf.exports;
}
var Wd;
function Vm() {
  if (Wd) return _u;
  Wd = 1;
  var f = Xm(), r = Cf(), p = Lm();
  function s(t) {
    var l = "https://react.dev/errors/" + t;
    if (1 < arguments.length) {
      l += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var e = 2; e < arguments.length; e++)
        l += "&args[]=" + encodeURIComponent(arguments[e]);
    }
    return "Minified React error #" + t + "; visit " + l + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function S(t) {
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
  function Y(t) {
    if (t.tag === 13) {
      var l = t.memoizedState;
      if (l === null && (t = t.alternate, t !== null && (l = t.memoizedState)), l !== null) return l.dehydrated;
    }
    return null;
  }
  function D(t) {
    if (t.tag === 31) {
      var l = t.memoizedState;
      if (l === null && (t = t.alternate, t !== null && (l = t.memoizedState)), l !== null) return l.dehydrated;
    }
    return null;
  }
  function x(t) {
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
          if (n === e) return x(u), t;
          if (n === a) return x(u), l;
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
  function G(t) {
    var l = t.tag;
    if (l === 5 || l === 26 || l === 27 || l === 6) return t;
    for (t = t.child; t !== null; ) {
      if (l = G(t), l !== null) return l;
      t = t.sibling;
    }
    return null;
  }
  var j = Object.assign, Z = /* @__PURE__ */ Symbol.for("react.element"), ot = /* @__PURE__ */ Symbol.for("react.transitional.element"), St = /* @__PURE__ */ Symbol.for("react.portal"), rt = /* @__PURE__ */ Symbol.for("react.fragment"), Ot = /* @__PURE__ */ Symbol.for("react.strict_mode"), mt = /* @__PURE__ */ Symbol.for("react.profiler"), zt = /* @__PURE__ */ Symbol.for("react.consumer"), ut = /* @__PURE__ */ Symbol.for("react.context"), X = /* @__PURE__ */ Symbol.for("react.forward_ref"), _t = /* @__PURE__ */ Symbol.for("react.suspense"), W = /* @__PURE__ */ Symbol.for("react.suspense_list"), V = /* @__PURE__ */ Symbol.for("react.memo"), Yt = /* @__PURE__ */ Symbol.for("react.lazy"), Qt = /* @__PURE__ */ Symbol.for("react.activity"), vl = /* @__PURE__ */ Symbol.for("react.memo_cache_sentinel"), Wt = Symbol.iterator;
  function C(t) {
    return t === null || typeof t != "object" ? null : (t = Wt && t[Wt] || t["@@iterator"], typeof t == "function" ? t : null);
  }
  var Dt = /* @__PURE__ */ Symbol.for("react.client.reference");
  function It(t) {
    if (t == null) return null;
    if (typeof t == "function")
      return t.$$typeof === Dt ? null : t.displayName || t.name || null;
    if (typeof t == "string") return t;
    switch (t) {
      case rt:
        return "Fragment";
      case mt:
        return "Profiler";
      case Ot:
        return "StrictMode";
      case _t:
        return "Suspense";
      case W:
        return "SuspenseList";
      case Qt:
        return "Activity";
    }
    if (typeof t == "object")
      switch (t.$$typeof) {
        case St:
          return "Portal";
        case ut:
          return t.displayName || "Context";
        case zt:
          return (t._context.displayName || "Context") + ".Consumer";
        case X:
          var l = t.render;
          return t = t.displayName, t || (t = l.displayName || l.name || "", t = t !== "" ? "ForwardRef(" + t + ")" : "ForwardRef"), t;
        case V:
          return l = t.displayName || null, l !== null ? l : It(t.type) || "Memo";
        case Yt:
          l = t._payload, t = t._init;
          try {
            return It(t(l));
          } catch {
          }
      }
    return null;
  }
  var Zt = Array.isArray, _ = r.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, z = p.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, R = {
    pending: !1,
    data: null,
    method: null,
    action: null
  }, nt = [], it = -1;
  function y(t) {
    return { current: t };
  }
  function M(t) {
    0 > it || (t.current = nt[it], nt[it] = null, it--);
  }
  function N(t, l) {
    it++, nt[it] = t.current, t.current = l;
  }
  var B = y(null), J = y(null), F = y(null), at = y(null);
  function kt(t, l) {
    switch (N(F, l), N(J, t), N(B, null), l.nodeType) {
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
    M(B), N(B, t);
  }
  function xt() {
    M(B), M(J), M(F);
  }
  function Ua(t) {
    t.memoizedState !== null && N(at, t);
    var l = B.current, e = rd(l, t.type);
    l !== e && (N(J, t), N(B, e));
  }
  function Ou(t) {
    J.current === t && (M(B), M(J)), at.current === t && (M(at), bu._currentValue = R);
  }
  var ei, Qf;
  function Me(t) {
    if (ei === void 0)
      try {
        throw Error();
      } catch (e) {
        var l = e.stack.trim().match(/\n( *(at )?)/);
        ei = l && l[1] || "", Qf = -1 < e.stack.indexOf(`
    at`) ? " (<anonymous>)" : -1 < e.stack.indexOf("@") ? "@unknown:0:0" : "";
      }
    return `
` + ei + t + Qf;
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
                } catch (b) {
                  var g = b;
                }
                Reflect.construct(t, [], O);
              } else {
                try {
                  O.call();
                } catch (b) {
                  g = b;
                }
                t.call(O.prototype);
              }
            } else {
              try {
                throw Error();
              } catch (b) {
                g = b;
              }
              (O = t()) && typeof O.catch == "function" && O.catch(function() {
              });
            }
          } catch (b) {
            if (b && g && typeof b.stack == "string")
              return [b.stack, g.stack];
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
                  var A = `
` + o[a].replace(" at new ", " at ");
                  return t.displayName && A.includes("<anonymous>") && (A = A.replace("<anonymous>", t.displayName)), A;
                }
              while (1 <= a && 0 <= u);
            break;
          }
      }
    } finally {
      ai = !1, Error.prepareStackTrace = e;
    }
    return (e = t ? t.displayName || t.name : "") ? Me(e) : "";
  }
  function yy(t, l) {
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
        return ui(t.type, !1);
      case 11:
        return ui(t.type.render, !1);
      case 1:
        return ui(t.type, !0);
      case 31:
        return Me("Activity");
      default:
        return "";
    }
  }
  function Gf(t) {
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
  var ni = Object.prototype.hasOwnProperty, ii = f.unstable_scheduleCallback, ci = f.unstable_cancelCallback, my = f.unstable_shouldYield, hy = f.unstable_requestPaint, il = f.unstable_now, vy = f.unstable_getCurrentPriorityLevel, Xf = f.unstable_ImmediatePriority, Zf = f.unstable_UserBlockingPriority, Du = f.unstable_NormalPriority, gy = f.unstable_LowPriority, Lf = f.unstable_IdlePriority, Sy = f.log, by = f.unstable_setDisableYieldValue, Ra = null, cl = null;
  function le(t) {
    if (typeof Sy == "function" && by(t), cl && typeof cl.setStrictMode == "function")
      try {
        cl.setStrictMode(Ra, t);
      } catch {
      }
  }
  var fl = Math.clz32 ? Math.clz32 : zy, py = Math.log, Ty = Math.LN2;
  function zy(t) {
    return t >>>= 0, t === 0 ? 32 : 31 - (py(t) / Ty | 0) | 0;
  }
  var xu = 256, Uu = 262144, Ru = 4194304;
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
  function Nu(t, l, e) {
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
    var t = Ru;
    return Ru <<= 1, (Ru & 62914560) === 0 && (Ru = 4194304), t;
  }
  function fi(t) {
    for (var l = [], e = 0; 31 > e; e++) l.push(t);
    return l;
  }
  function ja(t, l) {
    t.pendingLanes |= l, l !== 268435456 && (t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0);
  }
  function _y(t, l, e, a, u, n) {
    var i = t.pendingLanes;
    t.pendingLanes = e, t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0, t.expiredLanes &= e, t.entangledLanes &= e, t.errorRecoveryDisabledLanes &= e, t.shellSuspendCounter = 0;
    var c = t.entanglements, o = t.expirationTimes, v = t.hiddenUpdates;
    for (e = i & ~e; 0 < e; ) {
      var A = 31 - fl(e), O = 1 << A;
      c[A] = 0, o[A] = -1;
      var g = v[A];
      if (g !== null)
        for (v[A] = null, A = 0; A < g.length; A++) {
          var b = g[A];
          b !== null && (b.lane &= -536870913);
        }
      e &= ~O;
    }
    a !== 0 && Kf(t, a, 0), n !== 0 && u === 0 && t.tag !== 0 && (t.suspendedLanes |= n & ~(i & ~l));
  }
  function Kf(t, l, e) {
    t.pendingLanes |= l, t.suspendedLanes &= ~l;
    var a = 31 - fl(l);
    t.entangledLanes |= l, t.entanglements[a] = t.entanglements[a] | 1073741824 | e & 261930;
  }
  function Jf(t, l) {
    var e = t.entangledLanes |= l;
    for (t = t.entanglements; e; ) {
      var a = 31 - fl(e), u = 1 << a;
      u & l | t[a] & l && (t[a] |= l), e &= ~u;
    }
  }
  function wf(t, l) {
    var e = l & -l;
    return e = (e & 42) !== 0 ? 1 : si(e), (e & (t.suspendedLanes | l)) !== 0 ? 0 : e;
  }
  function si(t) {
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
  function oi(t) {
    return t &= -t, 2 < t ? 8 < t ? (t & 134217727) !== 0 ? 32 : 268435456 : 8 : 2;
  }
  function $f() {
    var t = z.p;
    return t !== 0 ? t : (t = window.event, t === void 0 ? 32 : Hd(t.type));
  }
  function Wf(t, l) {
    var e = z.p;
    try {
      return z.p = t, l();
    } finally {
      z.p = e;
    }
  }
  var ee = Math.random().toString(36).slice(2), Lt = "__reactFiber$" + ee, Pt = "__reactProps$" + ee, Ke = "__reactContainer$" + ee, ri = "__reactEvents$" + ee, Ey = "__reactListeners$" + ee, My = "__reactHandles$" + ee, kf = "__reactResources$" + ee, Ha = "__reactMarker$" + ee;
  function di(t) {
    delete t[Lt], delete t[Pt], delete t[ri], delete t[Ey], delete t[My];
  }
  function Je(t) {
    var l = t[Lt];
    if (l) return l;
    for (var e = t.parentNode; e; ) {
      if (l = e[Ke] || e[Lt]) {
        if (e = l.alternate, l.child !== null || e !== null && e.child !== null)
          for (t = Sd(t); t !== null; ) {
            if (e = t[Lt]) return e;
            t = Sd(t);
          }
        return l;
      }
      t = e, e = t.parentNode;
    }
    return null;
  }
  function we(t) {
    if (t = t[Lt] || t[Ke]) {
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
    var l = t[kf];
    return l || (l = t[kf] = { hoistableStyles: /* @__PURE__ */ new Map(), hoistableScripts: /* @__PURE__ */ new Map() }), l;
  }
  function Gt(t) {
    t[Ha] = !0;
  }
  var Ff = /* @__PURE__ */ new Set(), If = {};
  function De(t, l) {
    We(t, l), We(t + "Capture", l);
  }
  function We(t, l) {
    for (If[t] = l, t = 0; t < l.length; t++)
      Ff.add(l[t]);
  }
  var Oy = RegExp(
    "^[:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD][:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD\\-.0-9\\u00B7\\u0300-\\u036F\\u203F-\\u2040]*$"
  ), Pf = {}, ts = {};
  function Dy(t) {
    return ni.call(ts, t) ? !0 : ni.call(Pf, t) ? !1 : Oy.test(t) ? ts[t] = !0 : (Pf[t] = !0, !1);
  }
  function ju(t, l, e) {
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
  function Hu(t, l, e) {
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
  function Bl(t, l, e, a) {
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
  function yi(t) {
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
  function Cu(t) {
    if (t = t || (typeof document < "u" ? document : void 0), typeof t > "u") return null;
    try {
      return t.activeElement || t.body;
    } catch {
      return t.body;
    }
  }
  var Uy = /[\n"\\]/g;
  function Sl(t) {
    return t.replace(
      Uy,
      function(l) {
        return "\\" + l.charCodeAt(0).toString(16) + " ";
      }
    );
  }
  function mi(t, l, e, a, u, n, i, c) {
    t.name = "", i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" ? t.type = i : t.removeAttribute("type"), l != null ? i === "number" ? (l === 0 && t.value === "" || t.value != l) && (t.value = "" + gl(l)) : t.value !== "" + gl(l) && (t.value = "" + gl(l)) : i !== "submit" && i !== "reset" || t.removeAttribute("value"), l != null ? hi(t, i, gl(l)) : e != null ? hi(t, i, gl(e)) : a != null && t.removeAttribute("value"), u == null && n != null && (t.defaultChecked = !!n), u != null && (t.checked = u && typeof u != "function" && typeof u != "symbol"), c != null && typeof c != "function" && typeof c != "symbol" && typeof c != "boolean" ? t.name = "" + gl(c) : t.removeAttribute("name");
  }
  function as(t, l, e, a, u, n, i, c) {
    if (n != null && typeof n != "function" && typeof n != "symbol" && typeof n != "boolean" && (t.type = n), l != null || e != null) {
      if (!(n !== "submit" && n !== "reset" || l != null)) {
        yi(t);
        return;
      }
      e = e != null ? "" + gl(e) : "", l = l != null ? "" + gl(l) : e, c || l === t.value || (t.value = l), t.defaultValue = l;
    }
    a = a ?? u, a = typeof a != "function" && typeof a != "symbol" && !!a, t.checked = c ? t.checked : !!a, t.defaultChecked = !!a, i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" && (t.name = i), yi(t);
  }
  function hi(t, l, e) {
    l === "number" && Cu(t.ownerDocument) === t || t.defaultValue === "" + e || (t.defaultValue = "" + e);
  }
  function ke(t, l, e, a) {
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
  function us(t, l, e) {
    if (l != null && (l = "" + gl(l), l !== t.value && (t.value = l), e == null)) {
      t.defaultValue !== l && (t.defaultValue = l);
      return;
    }
    t.defaultValue = e != null ? "" + gl(e) : "";
  }
  function ns(t, l, e, a) {
    if (l == null) {
      if (a != null) {
        if (e != null) throw Error(s(92));
        if (Zt(a)) {
          if (1 < a.length) throw Error(s(93));
          a = a[0];
        }
        e = a;
      }
      e == null && (e = ""), l = e;
    }
    e = gl(l), t.defaultValue = e, a = t.textContent, a === e && a !== "" && a !== null && (t.value = a), yi(t);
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
  var Ny = /* @__PURE__ */ new Map([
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
  ]), jy = /^[\u0000-\u001F ]*j[\r\n\t]*a[\r\n\t]*v[\r\n\t]*a[\r\n\t]*s[\r\n\t]*c[\r\n\t]*r[\r\n\t]*i[\r\n\t]*p[\r\n\t]*t[\r\n\t]*:/i;
  function Bu(t) {
    return jy.test("" + t) ? "javascript:throw new Error('React has blocked a javascript: URL as a security precaution.')" : t;
  }
  function ql() {
  }
  var gi = null;
  function Si(t) {
    return t = t.target || t.srcElement || window, t.correspondingUseElement && (t = t.correspondingUseElement), t.nodeType === 3 ? t.parentNode : t;
  }
  var Ie = null, Pe = null;
  function fs(t) {
    var l = we(t);
    if (l && (t = l.stateNode)) {
      var e = t[Pt] || null;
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
              'input[name="' + Sl(
                "" + l
              ) + '"][type="radio"]'
            ), l = 0; l < e.length; l++) {
              var a = e[l];
              if (a !== t && a.form === t.form) {
                var u = a[Pt] || null;
                if (!u) throw Error(s(90));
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
              a = e[l], a.form === t.form && es(a);
          }
          break t;
        case "textarea":
          us(t, e.value, e.defaultValue);
          break t;
        case "select":
          l = e.value, l != null && ke(t, !!e.multiple, l, !1);
      }
    }
  }
  var bi = !1;
  function ss(t, l, e) {
    if (bi) return t(l, e);
    bi = !0;
    try {
      var a = t(l);
      return a;
    } finally {
      if (bi = !1, (Ie !== null || Pe !== null) && (_n(), Ie && (l = Ie, t = Pe, Pe = Ie = null, fs(l), t)))
        for (l = 0; l < t.length; l++) fs(t[l]);
    }
  }
  function Ba(t, l) {
    var e = t.stateNode;
    if (e === null) return null;
    var a = e[Pt] || null;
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
  var Yl = !(typeof window > "u" || typeof window.document > "u" || typeof window.document.createElement > "u"), pi = !1;
  if (Yl)
    try {
      var qa = {};
      Object.defineProperty(qa, "passive", {
        get: function() {
          pi = !0;
        }
      }), window.addEventListener("test", qa, qa), window.removeEventListener("test", qa, qa);
    } catch {
      pi = !1;
    }
  var ae = null, Ti = null, qu = null;
  function os() {
    if (qu) return qu;
    var t, l = Ti, e = l.length, a, u = "value" in ae ? ae.value : ae.textContent, n = u.length;
    for (t = 0; t < e && l[t] === u[t]; t++) ;
    var i = e - t;
    for (a = 1; a <= i && l[e - a] === u[n - a]; a++) ;
    return qu = u.slice(t, 1 < a ? 1 - a : void 0);
  }
  function Yu(t) {
    var l = t.keyCode;
    return "charCode" in t ? (t = t.charCode, t === 0 && l === 13 && (t = 13)) : t = l, t === 10 && (t = 13), 32 <= t || t === 13 ? t : 0;
  }
  function Qu() {
    return !0;
  }
  function rs() {
    return !1;
  }
  function tl(t) {
    function l(e, a, u, n, i) {
      this._reactName = e, this._targetInst = u, this.type = a, this.nativeEvent = n, this.target = i, this.currentTarget = null;
      for (var c in t)
        t.hasOwnProperty(c) && (e = t[c], this[c] = e ? e(n) : n[c]);
      return this.isDefaultPrevented = (n.defaultPrevented != null ? n.defaultPrevented : n.returnValue === !1) ? Qu : rs, this.isPropagationStopped = rs, this;
    }
    return j(l.prototype, {
      preventDefault: function() {
        this.defaultPrevented = !0;
        var e = this.nativeEvent;
        e && (e.preventDefault ? e.preventDefault() : typeof e.returnValue != "unknown" && (e.returnValue = !1), this.isDefaultPrevented = Qu);
      },
      stopPropagation: function() {
        var e = this.nativeEvent;
        e && (e.stopPropagation ? e.stopPropagation() : typeof e.cancelBubble != "unknown" && (e.cancelBubble = !0), this.isPropagationStopped = Qu);
      },
      persist: function() {
      },
      isPersistent: Qu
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
  }, Gu = tl(xe), Ya = j({}, xe, { view: 0, detail: 0 }), Hy = tl(Ya), zi, Ai, Qa, Xu = j({}, Ya, {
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
      return "movementX" in t ? t.movementX : (t !== Qa && (Qa && t.type === "mousemove" ? (zi = t.screenX - Qa.screenX, Ai = t.screenY - Qa.screenY) : Ai = zi = 0, Qa = t), zi);
    },
    movementY: function(t) {
      return "movementY" in t ? t.movementY : Ai;
    }
  }), ds = tl(Xu), Cy = j({}, Xu, { dataTransfer: 0 }), By = tl(Cy), qy = j({}, Ya, { relatedTarget: 0 }), _i = tl(qy), Yy = j({}, xe, {
    animationName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), Qy = tl(Yy), Gy = j({}, xe, {
    clipboardData: function(t) {
      return "clipboardData" in t ? t.clipboardData : window.clipboardData;
    }
  }), Xy = tl(Gy), Zy = j({}, xe, { data: 0 }), ys = tl(Zy), Ly = {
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
  var wy = j({}, Ya, {
    key: function(t) {
      if (t.key) {
        var l = Ly[t.key] || t.key;
        if (l !== "Unidentified") return l;
      }
      return t.type === "keypress" ? (t = Yu(t), t === 13 ? "Enter" : String.fromCharCode(t)) : t.type === "keydown" || t.type === "keyup" ? Vy[t.keyCode] || "Unidentified" : "";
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
      return t.type === "keypress" ? Yu(t) : 0;
    },
    keyCode: function(t) {
      return t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    },
    which: function(t) {
      return t.type === "keypress" ? Yu(t) : t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    }
  }), $y = tl(wy), Wy = j({}, Xu, {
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
  }), ms = tl(Wy), ky = j({}, Ya, {
    touches: 0,
    targetTouches: 0,
    changedTouches: 0,
    altKey: 0,
    metaKey: 0,
    ctrlKey: 0,
    shiftKey: 0,
    getModifierState: Ei
  }), Fy = tl(ky), Iy = j({}, xe, {
    propertyName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), Py = tl(Iy), t0 = j({}, Xu, {
    deltaX: function(t) {
      return "deltaX" in t ? t.deltaX : "wheelDeltaX" in t ? -t.wheelDeltaX : 0;
    },
    deltaY: function(t) {
      return "deltaY" in t ? t.deltaY : "wheelDeltaY" in t ? -t.wheelDeltaY : "wheelDelta" in t ? -t.wheelDelta : 0;
    },
    deltaZ: 0,
    deltaMode: 0
  }), l0 = tl(t0), e0 = j({}, xe, {
    newState: 0,
    oldState: 0
  }), a0 = tl(e0), u0 = [9, 13, 27, 32], Mi = Yl && "CompositionEvent" in window, Ga = null;
  Yl && "documentMode" in document && (Ga = document.documentMode);
  var n0 = Yl && "TextEvent" in window && !Ga, hs = Yl && (!Mi || Ga && 8 < Ga && 11 >= Ga), vs = " ", gs = !1;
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
  var ta = !1;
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
    if (ta)
      return t === "compositionend" || !Mi && Ss(t, l) ? (t = os(), qu = Ti = ae = null, ta = !1, t) : null;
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
    Ie ? Pe ? Pe.push(a) : Pe = [a] : Ie = a, l = Rn(l, "onChange"), 0 < l.length && (e = new Gu(
      "onChange",
      "change",
      null,
      e,
      a
    ), t.push({ event: e, listeners: l }));
  }
  var Xa = null, Za = null;
  function s0(t) {
    ud(t, 0);
  }
  function Zu(t) {
    var l = Ca(t);
    if (es(l)) return t;
  }
  function zs(t, l) {
    if (t === "change") return l;
  }
  var As = !1;
  if (Yl) {
    var Oi;
    if (Yl) {
      var Di = "oninput" in document;
      if (!Di) {
        var _s = document.createElement("div");
        _s.setAttribute("oninput", "return;"), Di = typeof _s.oninput == "function";
      }
      Oi = Di;
    } else Oi = !1;
    As = Oi && (!document.documentMode || 9 < document.documentMode);
  }
  function Es() {
    Xa && (Xa.detachEvent("onpropertychange", Ms), Za = Xa = null);
  }
  function Ms(t) {
    if (t.propertyName === "value" && Zu(Za)) {
      var l = [];
      Ts(
        l,
        Za,
        t,
        Si(t)
      ), ss(s0, l);
    }
  }
  function o0(t, l, e) {
    t === "focusin" ? (Es(), Xa = l, Za = e, Xa.attachEvent("onpropertychange", Ms)) : t === "focusout" && Es();
  }
  function r0(t) {
    if (t === "selectionchange" || t === "keyup" || t === "keydown")
      return Zu(Za);
  }
  function d0(t, l) {
    if (t === "click") return Zu(l);
  }
  function y0(t, l) {
    if (t === "input" || t === "change")
      return Zu(l);
  }
  function m0(t, l) {
    return t === l && (t !== 0 || 1 / t === 1 / l) || t !== t && l !== l;
  }
  var sl = typeof Object.is == "function" ? Object.is : m0;
  function La(t, l) {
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
    for (var l = Cu(t.document); l instanceof t.HTMLIFrameElement; ) {
      try {
        var e = typeof l.contentWindow.location.href == "string";
      } catch {
        e = !1;
      }
      if (e) t = l.contentWindow;
      else break;
      l = Cu(t.document);
    }
    return l;
  }
  function xi(t) {
    var l = t && t.nodeName && t.nodeName.toLowerCase();
    return l && (l === "input" && (t.type === "text" || t.type === "search" || t.type === "tel" || t.type === "url" || t.type === "password") || l === "textarea" || t.contentEditable === "true");
  }
  var h0 = Yl && "documentMode" in document && 11 >= document.documentMode, la = null, Ui = null, Va = null, Ri = !1;
  function Rs(t, l, e) {
    var a = e.window === e ? e.document : e.nodeType === 9 ? e : e.ownerDocument;
    Ri || la == null || la !== Cu(a) || (a = la, "selectionStart" in a && xi(a) ? a = { start: a.selectionStart, end: a.selectionEnd } : (a = (a.ownerDocument && a.ownerDocument.defaultView || window).getSelection(), a = {
      anchorNode: a.anchorNode,
      anchorOffset: a.anchorOffset,
      focusNode: a.focusNode,
      focusOffset: a.focusOffset
    }), Va && La(Va, a) || (Va = a, a = Rn(Ui, "onSelect"), 0 < a.length && (l = new Gu(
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
  }, Ni = {}, Ns = {};
  Yl && (Ns = document.createElement("div").style, "AnimationEvent" in window || (delete ea.animationend.animation, delete ea.animationiteration.animation, delete ea.animationstart.animation), "TransitionEvent" in window || delete ea.transitionend.transition);
  function Re(t) {
    if (Ni[t]) return Ni[t];
    if (!ea[t]) return t;
    var l = ea[t], e;
    for (e in l)
      if (l.hasOwnProperty(e) && e in Ns)
        return Ni[t] = l[e];
    return t;
  }
  var js = Re("animationend"), Hs = Re("animationiteration"), Cs = Re("animationstart"), v0 = Re("transitionrun"), g0 = Re("transitionstart"), S0 = Re("transitioncancel"), Bs = Re("transitionend"), qs = /* @__PURE__ */ new Map(), ji = "abort auxClick beforeToggle cancel canPlay canPlayThrough click close contextMenu copy cut drag dragEnd dragEnter dragExit dragLeave dragOver dragStart drop durationChange emptied encrypted ended error gotPointerCapture input invalid keyDown keyPress keyUp load loadedData loadedMetadata loadStart lostPointerCapture mouseDown mouseMove mouseOut mouseOver mouseUp paste pause play playing pointerCancel pointerDown pointerMove pointerOut pointerOver pointerUp progress rateChange reset resize seeked seeking stalled submit suspend timeUpdate touchCancel touchEnd touchStart volumeChange scroll toggle touchMove waiting wheel".split(
    " "
  );
  ji.push("scrollEnd");
  function Dl(t, l) {
    qs.set(t, l), De(l, [t]);
  }
  var Lu = typeof reportError == "function" ? reportError : function(t) {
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
  }, bl = [], aa = 0, Hi = 0;
  function Vu() {
    for (var t = aa, l = Hi = aa = 0; l < t; ) {
      var e = bl[l];
      bl[l++] = null;
      var a = bl[l];
      bl[l++] = null;
      var u = bl[l];
      bl[l++] = null;
      var n = bl[l];
      if (bl[l++] = null, a !== null && u !== null) {
        var i = a.pending;
        i === null ? u.next = u : (u.next = i.next, i.next = u), a.pending = u;
      }
      n !== 0 && Ys(e, u, n);
    }
  }
  function Ku(t, l, e, a) {
    bl[aa++] = t, bl[aa++] = l, bl[aa++] = e, bl[aa++] = a, Hi |= a, t.lanes |= a, t = t.alternate, t !== null && (t.lanes |= a);
  }
  function Ci(t, l, e, a) {
    return Ku(t, l, e, a), Ju(t);
  }
  function Ne(t, l) {
    return Ku(t, null, null, l), Ju(t);
  }
  function Ys(t, l, e) {
    t.lanes |= e;
    var a = t.alternate;
    a !== null && (a.lanes |= e);
    for (var u = !1, n = t.return; n !== null; )
      n.childLanes |= e, a = n.alternate, a !== null && (a.childLanes |= e), n.tag === 22 && (t = n.stateNode, t === null || t._visibility & 1 || (u = !0)), t = n, n = n.return;
    return t.tag === 3 ? (n = t.stateNode, u && l !== null && (u = 31 - fl(e), t = n.hiddenUpdates, a = t[u], a === null ? t[u] = [l] : a.push(l), l.lane = e | 536870912), n) : null;
  }
  function Ju(t) {
    if (50 < du)
      throw du = 0, Vc = null, Error(s(185));
    for (var l = t.return; l !== null; )
      t = l, l = t.return;
    return t.tag === 3 ? t.stateNode : null;
  }
  var ua = {};
  function b0(t, l, e, a) {
    this.tag = t, this.key = e, this.sibling = this.child = this.return = this.stateNode = this.type = this.elementType = null, this.index = 0, this.refCleanup = this.ref = null, this.pendingProps = l, this.dependencies = this.memoizedState = this.updateQueue = this.memoizedProps = null, this.mode = a, this.subtreeFlags = this.flags = 0, this.deletions = null, this.childLanes = this.lanes = 0, this.alternate = null;
  }
  function ol(t, l, e, a) {
    return new b0(t, l, e, a);
  }
  function Bi(t) {
    return t = t.prototype, !(!t || !t.isReactComponent);
  }
  function Ql(t, l) {
    var e = t.alternate;
    return e === null ? (e = ol(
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
  function wu(t, l, e, a, u, n) {
    var i = 0;
    if (a = t, typeof t == "function") Bi(t) && (i = 1);
    else if (typeof t == "string")
      i = _m(
        t,
        e,
        B.current
      ) ? 26 : t === "html" || t === "head" || t === "body" ? 27 : 5;
    else
      t: switch (t) {
        case Qt:
          return t = ol(31, e, l, u), t.elementType = Qt, t.lanes = n, t;
        case rt:
          return je(e.children, u, n, l);
        case Ot:
          i = 8, u |= 24;
          break;
        case mt:
          return t = ol(12, e, l, u | 2), t.elementType = mt, t.lanes = n, t;
        case _t:
          return t = ol(13, e, l, u), t.elementType = _t, t.lanes = n, t;
        case W:
          return t = ol(19, e, l, u), t.elementType = W, t.lanes = n, t;
        default:
          if (typeof t == "object" && t !== null)
            switch (t.$$typeof) {
              case ut:
                i = 10;
                break t;
              case zt:
                i = 9;
                break t;
              case X:
                i = 11;
                break t;
              case V:
                i = 14;
                break t;
              case Yt:
                i = 16, a = null;
                break t;
            }
          i = 29, e = Error(
            s(130, t === null ? "null" : typeof t, "")
          ), a = null;
      }
    return l = ol(i, e, l, u), l.elementType = t, l.type = a, l.lanes = n, l;
  }
  function je(t, l, e, a) {
    return t = ol(7, t, a, l), t.lanes = e, t;
  }
  function qi(t, l, e) {
    return t = ol(6, t, null, l), t.lanes = e, t;
  }
  function Gs(t) {
    var l = ol(18, null, null, 0);
    return l.stateNode = t, l;
  }
  function Yi(t, l, e) {
    return l = ol(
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
  var Xs = /* @__PURE__ */ new WeakMap();
  function pl(t, l) {
    if (typeof t == "object" && t !== null) {
      var e = Xs.get(t);
      return e !== void 0 ? e : (l = {
        value: t,
        source: l,
        stack: Gf(l)
      }, Xs.set(t, l), l);
    }
    return {
      value: t,
      source: l,
      stack: Gf(l)
    };
  }
  var na = [], ia = 0, $u = null, Ka = 0, Tl = [], zl = 0, ue = null, Rl = 1, Nl = "";
  function Gl(t, l) {
    na[ia++] = Ka, na[ia++] = $u, $u = t, Ka = l;
  }
  function Zs(t, l, e) {
    Tl[zl++] = Rl, Tl[zl++] = Nl, Tl[zl++] = ue, ue = t;
    var a = Rl;
    t = Nl;
    var u = 32 - fl(a) - 1;
    a &= ~(1 << u), e += 1;
    var n = 32 - fl(l) + u;
    if (30 < n) {
      var i = u - u % 5;
      n = (a & (1 << i) - 1).toString(32), a >>= i, u -= i, Rl = 1 << 32 - fl(l) + u | e << u | a, Nl = n + t;
    } else
      Rl = 1 << n | e << u | a, Nl = t;
  }
  function Qi(t) {
    t.return !== null && (Gl(t, 1), Zs(t, 1, 0));
  }
  function Gi(t) {
    for (; t === $u; )
      $u = na[--ia], na[ia] = null, Ka = na[--ia], na[ia] = null;
    for (; t === ue; )
      ue = Tl[--zl], Tl[zl] = null, Nl = Tl[--zl], Tl[zl] = null, Rl = Tl[--zl], Tl[zl] = null;
  }
  function Ls(t, l) {
    Tl[zl++] = Rl, Tl[zl++] = Nl, Tl[zl++] = ue, Rl = l.id, Nl = l.overflow, ue = t;
  }
  var Vt = null, pt = null, et = !1, ne = null, Al = !1, Xi = Error(s(519));
  function ie(t) {
    var l = Error(
      s(
        418,
        1 < arguments.length && arguments[1] !== void 0 && arguments[1] ? "text" : "HTML",
        ""
      )
    );
    throw Ja(pl(l, t)), Xi;
  }
  function Vs(t) {
    var l = t.stateNode, e = t.type, a = t.memoizedProps;
    switch (l[Lt] = t, l[Pt] = a, e) {
      case "dialog":
        P("cancel", l), P("close", l);
        break;
      case "iframe":
      case "object":
      case "embed":
        P("load", l);
        break;
      case "video":
      case "audio":
        for (e = 0; e < mu.length; e++)
          P(mu[e], l);
        break;
      case "source":
        P("error", l);
        break;
      case "img":
      case "image":
      case "link":
        P("error", l), P("load", l);
        break;
      case "details":
        P("toggle", l);
        break;
      case "input":
        P("invalid", l), as(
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
        P("invalid", l);
        break;
      case "textarea":
        P("invalid", l), ns(l, a.value, a.defaultValue, a.children);
    }
    e = a.children, typeof e != "string" && typeof e != "number" && typeof e != "bigint" || l.textContent === "" + e || a.suppressHydrationWarning === !0 || fd(l.textContent, e) ? (a.popover != null && (P("beforetoggle", l), P("toggle", l)), a.onScroll != null && P("scroll", l), a.onScrollEnd != null && P("scrollend", l), a.onClick != null && (l.onclick = ql), l = !0) : l = !1, l || ie(t, !0);
  }
  function Ks(t) {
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
    if (!et) return Ks(t), et = !0, !1;
    var l = t.tag, e;
    if ((e = l !== 3 && l !== 27) && ((e = l === 5) && (e = t.type, e = !(e !== "form" && e !== "button") || nf(t.type, t.memoizedProps)), e = !e), e && pt && ie(t), Ks(t), l === 13) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(s(317));
      pt = gd(t);
    } else if (l === 31) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(s(317));
      pt = gd(t);
    } else
      l === 27 ? (l = pt, pe(t.type) ? (t = rf, rf = null, pt = t) : pt = l) : pt = Vt ? El(t.stateNode.nextSibling) : null;
    return !0;
  }
  function He() {
    pt = Vt = null, et = !1;
  }
  function Zi() {
    var t = ne;
    return t !== null && (ul === null ? ul = t : ul.push.apply(
      ul,
      t
    ), ne = null), t;
  }
  function Ja(t) {
    ne === null ? ne = [t] : ne.push(t);
  }
  var Li = y(null), Ce = null, Xl = null;
  function ce(t, l, e) {
    N(Li, l._currentValue), l._currentValue = e;
  }
  function Zl(t) {
    t._currentValue = Li.current, M(Li);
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
          var c = n;
          n = u;
          for (var o = 0; o < l.length; o++)
            if (c.context === l[o]) {
              n.lanes |= e, c = n.alternate, c !== null && (c.lanes |= e), Vi(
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
          sl(u.pendingProps.value, i.value) || (t !== null ? t.push(c) : t = [c]);
        }
      } else if (u === at.current) {
        if (i = u.alternate, i === null) throw Error(s(387));
        i.memoizedState.memoizedState !== u.memoizedState.memoizedState && (t !== null ? t.push(bu) : t = [bu]);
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
  function Wu(t) {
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
    Ce = t, Xl = null, t = t.dependencies, t !== null && (t.firstContext = null);
  }
  function Kt(t) {
    return Js(Ce, t);
  }
  function ku(t, l) {
    return Ce === null && Be(t), Js(t, l);
  }
  function Js(t, l) {
    var e = l._currentValue;
    if (l = { context: l, memoizedValue: e, next: null }, Xl === null) {
      if (t === null) throw Error(s(308));
      Xl = l, t.dependencies = { lanes: 0, firstContext: l }, t.flags |= 524288;
    } else Xl = Xl.next = l;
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
  function Ji() {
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
  var $a = null, wi = 0, sa = 0, oa = null;
  function A0(t, l) {
    if ($a === null) {
      var e = $a = [];
      wi = 0, sa = kc(), oa = {
        status: "pending",
        value: void 0,
        then: function(a) {
          e.push(a);
        }
      };
    }
    return wi++, l.then(ws, ws), l;
  }
  function ws() {
    if (--wi === 0 && $a !== null) {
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
  var $s = _.S;
  _.S = function(t, l) {
    Nr = il(), typeof l == "object" && l !== null && typeof l.then == "function" && A0(t, l), $s !== null && $s(t, l);
  };
  var qe = y(null);
  function $i() {
    var t = qe.current;
    return t !== null ? t : bt.pooledCache;
  }
  function Fu(t, l) {
    l === null ? N(qe, qe.current) : N(qe, l.pool);
  }
  function Ws() {
    var t = $i();
    return t === null ? null : { parent: Nt._currentValue, pool: t };
  }
  var ra = Error(s(460)), Wi = Error(s(474)), Iu = Error(s(542)), Pu = { then: function() {
  } };
  function ks(t) {
    return t = t.status, t === "fulfilled" || t === "rejected";
  }
  function Fs(t, l, e) {
    switch (e = t[e], e === void 0 ? t.push(l) : e !== l && (l.then(ql, ql), l = e), l.status) {
      case "fulfilled":
        return l.value;
      case "rejected":
        throw t = l.reason, Ps(t), t;
      default:
        if (typeof l.status == "string") l.then(ql, ql);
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
        throw Qe = l, ra;
    }
  }
  function Ye(t) {
    try {
      var l = t._init;
      return l(t._payload);
    } catch (e) {
      throw e !== null && typeof e == "object" && typeof e.then == "function" ? (Qe = e, ra) : e;
    }
  }
  var Qe = null;
  function Is() {
    if (Qe === null) throw Error(s(459));
    var t = Qe;
    return Qe = null, t;
  }
  function Ps(t) {
    if (t === ra || t === Iu)
      throw Error(s(483));
  }
  var da = null, Wa = 0;
  function tn(t) {
    var l = Wa;
    return Wa += 1, da === null && (da = []), Fs(da, t, l);
  }
  function ka(t, l) {
    l = l.props.ref, t.ref = l !== void 0 ? l : null;
  }
  function ln(t, l) {
    throw l.$$typeof === Z ? Error(s(525)) : (t = Object.prototype.toString.call(l), Error(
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
      return m = Ql(m, d), m.index = 0, m.sibling = null, m;
    }
    function n(m, d, h) {
      return m.index = h, t ? (h = m.alternate, h !== null ? (h = h.index, h < d ? (m.flags |= 67108866, d) : h) : (m.flags |= 67108866, d)) : (m.flags |= 1048576, d);
    }
    function i(m) {
      return t && m.alternate === null && (m.flags |= 67108866), m;
    }
    function c(m, d, h, E) {
      return d === null || d.tag !== 6 ? (d = qi(h, m.mode, E), d.return = m, d) : (d = u(d, h), d.return = m, d);
    }
    function o(m, d, h, E) {
      var L = h.type;
      return L === rt ? A(
        m,
        d,
        h.props.children,
        E,
        h.key
      ) : d !== null && (d.elementType === L || typeof L == "object" && L !== null && L.$$typeof === Yt && Ye(L) === d.type) ? (d = u(d, h.props), ka(d, h), d.return = m, d) : (d = wu(
        h.type,
        h.key,
        h.props,
        null,
        m.mode,
        E
      ), ka(d, h), d.return = m, d);
    }
    function v(m, d, h, E) {
      return d === null || d.tag !== 4 || d.stateNode.containerInfo !== h.containerInfo || d.stateNode.implementation !== h.implementation ? (d = Yi(h, m.mode, E), d.return = m, d) : (d = u(d, h.children || []), d.return = m, d);
    }
    function A(m, d, h, E, L) {
      return d === null || d.tag !== 7 ? (d = je(
        h,
        m.mode,
        E,
        L
      ), d.return = m, d) : (d = u(d, h), d.return = m, d);
    }
    function O(m, d, h) {
      if (typeof d == "string" && d !== "" || typeof d == "number" || typeof d == "bigint")
        return d = qi(
          "" + d,
          m.mode,
          h
        ), d.return = m, d;
      if (typeof d == "object" && d !== null) {
        switch (d.$$typeof) {
          case ot:
            return h = wu(
              d.type,
              d.key,
              d.props,
              null,
              m.mode,
              h
            ), ka(h, d), h.return = m, h;
          case St:
            return d = Yi(
              d,
              m.mode,
              h
            ), d.return = m, d;
          case Yt:
            return d = Ye(d), O(m, d, h);
        }
        if (Zt(d) || C(d))
          return d = je(
            d,
            m.mode,
            h,
            null
          ), d.return = m, d;
        if (typeof d.then == "function")
          return O(m, tn(d), h);
        if (d.$$typeof === ut)
          return O(
            m,
            ku(m, d),
            h
          );
        ln(m, d);
      }
      return null;
    }
    function g(m, d, h, E) {
      var L = d !== null ? d.key : null;
      if (typeof h == "string" && h !== "" || typeof h == "number" || typeof h == "bigint")
        return L !== null ? null : c(m, d, "" + h, E);
      if (typeof h == "object" && h !== null) {
        switch (h.$$typeof) {
          case ot:
            return h.key === L ? o(m, d, h, E) : null;
          case St:
            return h.key === L ? v(m, d, h, E) : null;
          case Yt:
            return h = Ye(h), g(m, d, h, E);
        }
        if (Zt(h) || C(h))
          return L !== null ? null : A(m, d, h, E, null);
        if (typeof h.then == "function")
          return g(
            m,
            d,
            tn(h),
            E
          );
        if (h.$$typeof === ut)
          return g(
            m,
            d,
            ku(m, h),
            E
          );
        ln(m, h);
      }
      return null;
    }
    function b(m, d, h, E, L) {
      if (typeof E == "string" && E !== "" || typeof E == "number" || typeof E == "bigint")
        return m = m.get(h) || null, c(d, m, "" + E, L);
      if (typeof E == "object" && E !== null) {
        switch (E.$$typeof) {
          case ot:
            return m = m.get(
              E.key === null ? h : E.key
            ) || null, o(d, m, E, L);
          case St:
            return m = m.get(
              E.key === null ? h : E.key
            ) || null, v(d, m, E, L);
          case Yt:
            return E = Ye(E), b(
              m,
              d,
              h,
              E,
              L
            );
        }
        if (Zt(E) || C(E))
          return m = m.get(h) || null, A(d, m, E, L, null);
        if (typeof E.then == "function")
          return b(
            m,
            d,
            h,
            tn(E),
            L
          );
        if (E.$$typeof === ut)
          return b(
            m,
            d,
            h,
            ku(d, E),
            L
          );
        ln(d, E);
      }
      return null;
    }
    function q(m, d, h, E) {
      for (var L = null, ct = null, Q = d, k = d = 0, lt = null; Q !== null && k < h.length; k++) {
        Q.index > k ? (lt = Q, Q = null) : lt = Q.sibling;
        var ft = g(
          m,
          Q,
          h[k],
          E
        );
        if (ft === null) {
          Q === null && (Q = lt);
          break;
        }
        t && Q && ft.alternate === null && l(m, Q), d = n(ft, d, k), ct === null ? L = ft : ct.sibling = ft, ct = ft, Q = lt;
      }
      if (k === h.length)
        return e(m, Q), et && Gl(m, k), L;
      if (Q === null) {
        for (; k < h.length; k++)
          Q = O(m, h[k], E), Q !== null && (d = n(
            Q,
            d,
            k
          ), ct === null ? L = Q : ct.sibling = Q, ct = Q);
        return et && Gl(m, k), L;
      }
      for (Q = a(Q); k < h.length; k++)
        lt = b(
          Q,
          m,
          k,
          h[k],
          E
        ), lt !== null && (t && lt.alternate !== null && Q.delete(
          lt.key === null ? k : lt.key
        ), d = n(
          lt,
          d,
          k
        ), ct === null ? L = lt : ct.sibling = lt, ct = lt);
      return t && Q.forEach(function(Ee) {
        return l(m, Ee);
      }), et && Gl(m, k), L;
    }
    function K(m, d, h, E) {
      if (h == null) throw Error(s(151));
      for (var L = null, ct = null, Q = d, k = d = 0, lt = null, ft = h.next(); Q !== null && !ft.done; k++, ft = h.next()) {
        Q.index > k ? (lt = Q, Q = null) : lt = Q.sibling;
        var Ee = g(m, Q, ft.value, E);
        if (Ee === null) {
          Q === null && (Q = lt);
          break;
        }
        t && Q && Ee.alternate === null && l(m, Q), d = n(Ee, d, k), ct === null ? L = Ee : ct.sibling = Ee, ct = Ee, Q = lt;
      }
      if (ft.done)
        return e(m, Q), et && Gl(m, k), L;
      if (Q === null) {
        for (; !ft.done; k++, ft = h.next())
          ft = O(m, ft.value, E), ft !== null && (d = n(ft, d, k), ct === null ? L = ft : ct.sibling = ft, ct = ft);
        return et && Gl(m, k), L;
      }
      for (Q = a(Q); !ft.done; k++, ft = h.next())
        ft = b(Q, m, k, ft.value, E), ft !== null && (t && ft.alternate !== null && Q.delete(ft.key === null ? k : ft.key), d = n(ft, d, k), ct === null ? L = ft : ct.sibling = ft, ct = ft);
      return t && Q.forEach(function(Cm) {
        return l(m, Cm);
      }), et && Gl(m, k), L;
    }
    function gt(m, d, h, E) {
      if (typeof h == "object" && h !== null && h.type === rt && h.key === null && (h = h.props.children), typeof h == "object" && h !== null) {
        switch (h.$$typeof) {
          case ot:
            t: {
              for (var L = h.key; d !== null; ) {
                if (d.key === L) {
                  if (L = h.type, L === rt) {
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
                  } else if (d.elementType === L || typeof L == "object" && L !== null && L.$$typeof === Yt && Ye(L) === d.type) {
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
              h.type === rt ? (E = je(
                h.props.children,
                m.mode,
                E,
                h.key
              ), E.return = m, m = E) : (E = wu(
                h.type,
                h.key,
                h.props,
                null,
                m.mode,
                E
              ), ka(E, h), E.return = m, m = E);
            }
            return i(m);
          case St:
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
              E = Yi(h, m.mode, E), E.return = m, m = E;
            }
            return i(m);
          case Yt:
            return h = Ye(h), gt(
              m,
              d,
              h,
              E
            );
        }
        if (Zt(h))
          return q(
            m,
            d,
            h,
            E
          );
        if (C(h)) {
          if (L = C(h), typeof L != "function") throw Error(s(150));
          return h = L.call(h), K(
            m,
            d,
            h,
            E
          );
        }
        if (typeof h.then == "function")
          return gt(
            m,
            d,
            tn(h),
            E
          );
        if (h.$$typeof === ut)
          return gt(
            m,
            d,
            ku(m, h),
            E
          );
        ln(m, h);
      }
      return typeof h == "string" && h !== "" || typeof h == "number" || typeof h == "bigint" ? (h = "" + h, d !== null && d.tag === 6 ? (e(m, d.sibling), E = u(d, h), E.return = m, m = E) : (e(m, d), E = qi(h, m.mode, E), E.return = m, m = E), i(m)) : e(m, d);
    }
    return function(m, d, h, E) {
      try {
        Wa = 0;
        var L = gt(
          m,
          d,
          h,
          E
        );
        return da = null, L;
      } catch (Q) {
        if (Q === ra || Q === Iu) throw Q;
        var ct = ol(29, Q, null, m.mode);
        return ct.lanes = E, ct.return = m, ct;
      }
    };
  }
  var Ge = to(!0), lo = to(!1), fe = !1;
  function ki(t) {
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
  function se(t) {
    return { lane: t, tag: 0, payload: null, callback: null, next: null };
  }
  function oe(t, l, e) {
    var a = t.updateQueue;
    if (a === null) return null;
    if (a = a.shared, (st & 2) !== 0) {
      var u = a.pending;
      return u === null ? l.next = l : (l.next = u.next, u.next = l), a.pending = l, l = Ju(t), Ys(t, null, e), l;
    }
    return Ku(t, a, l, e), Ju(t);
  }
  function Fa(t, l, e) {
    if (l = l.updateQueue, l !== null && (l = l.shared, (e & 4194048) !== 0)) {
      var a = l.lanes;
      a &= t.pendingLanes, e |= a, l.lanes = e, Jf(t, e);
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
  function Ia() {
    if (Pi) {
      var t = oa;
      if (t !== null) throw t;
    }
  }
  function Pa(t, l, e, a) {
    Pi = !1;
    var u = t.updateQueue;
    fe = !1;
    var n = u.firstBaseUpdate, i = u.lastBaseUpdate, c = u.shared.pending;
    if (c !== null) {
      u.shared.pending = null;
      var o = c, v = o.next;
      o.next = null, i === null ? n = v : i.next = v, i = o;
      var A = t.alternate;
      A !== null && (A = A.updateQueue, c = A.lastBaseUpdate, c !== i && (c === null ? A.firstBaseUpdate = v : c.next = v, A.lastBaseUpdate = o));
    }
    if (n !== null) {
      var O = u.baseState;
      i = 0, A = v = o = null, c = n;
      do {
        var g = c.lane & -536870913, b = g !== c.lane;
        if (b ? (tt & g) === g : (a & g) === g) {
          g !== 0 && g === sa && (Pi = !0), A !== null && (A = A.next = {
            lane: 0,
            tag: c.tag,
            payload: c.payload,
            callback: null,
            next: null
          });
          t: {
            var q = t, K = c;
            g = l;
            var gt = e;
            switch (K.tag) {
              case 1:
                if (q = K.payload, typeof q == "function") {
                  O = q.call(gt, O, g);
                  break t;
                }
                O = q;
                break t;
              case 3:
                q.flags = q.flags & -65537 | 128;
              case 0:
                if (q = K.payload, g = typeof q == "function" ? q.call(gt, O, g) : q, g == null) break t;
                O = j({}, O, g);
                break t;
              case 2:
                fe = !0;
            }
          }
          g = c.callback, g !== null && (t.flags |= 64, b && (t.flags |= 8192), b = u.callbacks, b === null ? u.callbacks = [g] : b.push(g));
        } else
          b = {
            lane: g,
            tag: c.tag,
            payload: c.payload,
            callback: c.callback,
            next: null
          }, A === null ? (v = A = b, o = O) : A = A.next = b, i |= g;
        if (c = c.next, c === null) {
          if (c = u.shared.pending, c === null)
            break;
          b = c, c = b.next, b.next = null, u.lastBaseUpdate = b, u.shared.pending = null;
        }
      } while (!0);
      A === null && (o = O), u.baseState = o, u.firstBaseUpdate = v, u.lastBaseUpdate = A, n === null && (u.shared.lanes = 0), he |= i, t.lanes = i, t.memoizedState = O;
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
  var ya = y(null), en = y(0);
  function uo(t, l) {
    t = Fl, N(en, t), N(ya, l), Fl = t | l.baseLanes;
  }
  function tc() {
    N(en, Fl), N(ya, ya.current);
  }
  function lc() {
    Fl = en.current, M(ya), M(en);
  }
  var rl = y(null), _l = null;
  function re(t) {
    var l = t.alternate;
    N(Ut, Ut.current & 1), N(rl, t), _l === null && (l === null || ya.current !== null || l.memoizedState !== null) && (_l = t);
  }
  function ec(t) {
    N(Ut, Ut.current), N(rl, t), _l === null && (_l = t);
  }
  function no(t) {
    t.tag === 22 ? (N(Ut, Ut.current), N(rl, t), _l === null && (_l = t)) : de();
  }
  function de() {
    N(Ut, Ut.current), N(rl, rl.current);
  }
  function dl(t) {
    M(rl), _l === t && (_l = null), M(Ut);
  }
  var Ut = y(0);
  function an(t) {
    for (var l = t; l !== null; ) {
      if (l.tag === 13) {
        var e = l.memoizedState;
        if (e !== null && (e = e.dehydrated, e === null || sf(e) || of(e)))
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
  var Ll = 0, $ = null, ht = null, jt = null, un = !1, ma = !1, Xe = !1, nn = 0, tu = 0, ha = null, E0 = 0;
  function Et() {
    throw Error(s(321));
  }
  function ac(t, l) {
    if (l === null) return !1;
    for (var e = 0; e < l.length && e < t.length; e++)
      if (!sl(t[e], l[e])) return !1;
    return !0;
  }
  function uc(t, l, e, a, u, n) {
    return Ll = n, $ = l, l.memoizedState = null, l.updateQueue = null, l.lanes = 0, _.H = t === null || t.memoizedState === null ? Lo : bc, Xe = !1, n = e(a, u), Xe = !1, ma && (n = co(
      l,
      e,
      a,
      u
    )), io(t), n;
  }
  function io(t) {
    _.H = au;
    var l = ht !== null && ht.next !== null;
    if (Ll = 0, jt = ht = $ = null, un = !1, tu = 0, ha = null, l) throw Error(s(300));
    t === null || Ht || (t = t.dependencies, t !== null && Wu(t) && (Ht = !0));
  }
  function co(t, l, e, a) {
    $ = t;
    var u = 0;
    do {
      if (ma && (ha = null), tu = 0, ma = !1, 25 <= u) throw Error(s(301));
      if (u += 1, jt = ht = null, t.updateQueue != null) {
        var n = t.updateQueue;
        n.lastEffect = null, n.events = null, n.stores = null, n.memoCache != null && (n.memoCache.index = 0);
      }
      _.H = Vo, n = l(e, a);
    } while (ma);
    return n;
  }
  function M0() {
    var t = _.H, l = t.useState()[0];
    return l = typeof l.then == "function" ? lu(l) : l, t = t.useState()[0], (ht !== null ? ht.memoizedState : null) !== t && ($.flags |= 1024), l;
  }
  function nc() {
    var t = nn !== 0;
    return nn = 0, t;
  }
  function ic(t, l, e) {
    l.updateQueue = t.updateQueue, l.flags &= -2053, t.lanes &= ~e;
  }
  function cc(t) {
    if (un) {
      for (t = t.memoizedState; t !== null; ) {
        var l = t.queue;
        l !== null && (l.pending = null), t = t.next;
      }
      un = !1;
    }
    Ll = 0, jt = ht = $ = null, ma = !1, tu = nn = 0, ha = null;
  }
  function Ft() {
    var t = {
      memoizedState: null,
      baseState: null,
      baseQueue: null,
      queue: null,
      next: null
    };
    return jt === null ? $.memoizedState = jt = t : jt = jt.next = t, jt;
  }
  function Rt() {
    if (ht === null) {
      var t = $.alternate;
      t = t !== null ? t.memoizedState : null;
    } else t = ht.next;
    var l = jt === null ? $.memoizedState : jt.next;
    if (l !== null)
      jt = l, ht = t;
    else {
      if (t === null)
        throw $.alternate === null ? Error(s(467)) : Error(s(310));
      ht = t, t = {
        memoizedState: ht.memoizedState,
        baseState: ht.baseState,
        baseQueue: ht.baseQueue,
        queue: ht.queue,
        next: null
      }, jt === null ? $.memoizedState = jt = t : jt = jt.next = t;
    }
    return jt;
  }
  function cn() {
    return { lastEffect: null, events: null, stores: null, memoCache: null };
  }
  function lu(t) {
    var l = tu;
    return tu += 1, ha === null && (ha = []), t = Fs(ha, t, l), l = $, (jt === null ? l.memoizedState : jt.next) === null && (l = l.alternate, _.H = l === null || l.memoizedState === null ? Lo : bc), t;
  }
  function fn(t) {
    if (t !== null && typeof t == "object") {
      if (typeof t.then == "function") return lu(t);
      if (t.$$typeof === ut) return Kt(t);
    }
    throw Error(s(438, String(t)));
  }
  function fc(t) {
    var l = null, e = $.updateQueue;
    if (e !== null && (l = e.memoCache), l == null) {
      var a = $.alternate;
      a !== null && (a = a.updateQueue, a !== null && (a = a.memoCache, a != null && (l = {
        data: a.data.map(function(u) {
          return u.slice();
        }),
        index: 0
      })));
    }
    if (l == null && (l = { data: [], index: 0 }), e === null && (e = cn(), $.updateQueue = e), e.memoCache = l, e = l.data[l.index], e === void 0)
      for (e = l.data[l.index] = Array(t), a = 0; a < t; a++)
        e[a] = vl;
    return l.index++, e;
  }
  function Vl(t, l) {
    return typeof l == "function" ? l(t) : l;
  }
  function sn(t) {
    var l = Rt();
    return sc(l, ht, t);
  }
  function sc(t, l, e) {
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
      var c = i = null, o = null, v = l, A = !1;
      do {
        var O = v.lane & -536870913;
        if (O !== v.lane ? (tt & O) === O : (Ll & O) === O) {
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
            }), O === sa && (A = !0);
          else if ((Ll & g) === g) {
            v = v.next, g === sa && (A = !0);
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
            }, o === null ? (c = o = O, i = n) : o = o.next = O, $.lanes |= g, he |= g;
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
          }, o === null ? (c = o = g, i = n) : o = o.next = g, $.lanes |= O, he |= O;
        v = v.next;
      } while (v !== null && v !== l);
      if (o === null ? i = n : o.next = c, !sl(n, t.memoizedState) && (Ht = !0, A && (e = oa, e !== null)))
        throw e;
      t.memoizedState = n, t.baseState = i, t.baseQueue = o, a.lastRenderedState = n;
    }
    return u === null && (a.lanes = 0), [t.memoizedState, a.dispatch];
  }
  function oc(t) {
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
      sl(n, l.memoizedState) || (Ht = !0), l.memoizedState = n, l.baseQueue === null && (l.baseState = n), e.lastRenderedState = n;
    }
    return [n, a];
  }
  function fo(t, l, e) {
    var a = $, u = Rt(), n = et;
    if (n) {
      if (e === void 0) throw Error(s(407));
      e = e();
    } else e = l();
    var i = !sl(
      (ht || u).memoizedState,
      e
    );
    if (i && (u.memoizedState = e, Ht = !0), u = u.queue, yc(ro.bind(null, a, u, t), [
      t
    ]), u.getSnapshot !== l || i || jt !== null && jt.memoizedState.tag & 1) {
      if (a.flags |= 2048, va(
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
      n || (Ll & 127) !== 0 || so(a, l, e);
    }
    return e;
  }
  function so(t, l, e) {
    t.flags |= 16384, t = { getSnapshot: l, value: e }, l = $.updateQueue, l === null ? (l = cn(), $.updateQueue = l, l.stores = [t]) : (e = l.stores, e === null ? l.stores = [t] : e.push(t));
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
      return !sl(t, e);
    } catch {
      return !0;
    }
  }
  function mo(t) {
    var l = Ne(t, 2);
    l !== null && nl(l, t, 2);
  }
  function rc(t) {
    var l = Ft();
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
      lastRenderedReducer: Vl,
      lastRenderedState: t
    }, l;
  }
  function ho(t, l, e, a) {
    return t.baseState = e, sc(
      t,
      ht,
      typeof a == "function" ? a : Vl
    );
  }
  function O0(t, l, e, a, u) {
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
      _.T !== null ? e(!0) : n.isTransition = !1, a(n), e = l.pending, e === null ? (n.next = l.pending = n, vo(l, n)) : (n.next = e.next, l.pending = e.next = n);
    }
  }
  function vo(t, l) {
    var e = l.action, a = l.payload, u = t.state;
    if (l.isTransition) {
      var n = _.T, i = {};
      _.T = i;
      try {
        var c = e(u, a), o = _.S;
        o !== null && o(i, c), go(t, l, c);
      } catch (v) {
        dc(t, l, v);
      } finally {
        n !== null && i.types !== null && (n.types = i.types), _.T = n;
      }
    } else
      try {
        n = e(u, a), go(t, l, n);
      } catch (v) {
        dc(t, l, v);
      }
  }
  function go(t, l, e) {
    e !== null && typeof e == "object" && typeof e.then == "function" ? e.then(
      function(a) {
        So(t, l, a);
      },
      function(a) {
        return dc(t, l, a);
      }
    ) : So(t, l, e);
  }
  function So(t, l, e) {
    l.status = "fulfilled", l.value = e, bo(l), t.state = e, l = t.pending, l !== null && (e = l.next, e === l ? t.pending = null : (e = e.next, l.next = e, vo(t, e)));
  }
  function dc(t, l, e) {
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
    if (et) {
      var e = bt.formState;
      if (e !== null) {
        t: {
          var a = $;
          if (et) {
            if (pt) {
              l: {
                for (var u = pt, n = Al; u.nodeType !== 8; ) {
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
                pt = El(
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
    return e = Ft(), e.memoizedState = e.baseState = l, a = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: po,
      lastRenderedState: l
    }, e.queue = a, e = Go.bind(
      null,
      $,
      a
    ), a.dispatch = e, a = rc(!1), n = Sc.bind(
      null,
      $,
      !1,
      a.queue
    ), a = Ft(), u = {
      state: l,
      dispatch: null,
      action: t,
      pending: null
    }, a.queue = u, e = O0.bind(
      null,
      $,
      u,
      n,
      e
    ), u.dispatch = e, a.memoizedState = t, [l, e, !1];
  }
  function zo(t) {
    var l = Rt();
    return Ao(l, ht, t);
  }
  function Ao(t, l, e) {
    if (l = sc(
      t,
      l,
      po
    )[0], t = sn(Vl)[0], typeof l == "object" && l !== null && typeof l.then == "function")
      try {
        var a = lu(l);
      } catch (i) {
        throw i === ra ? Iu : i;
      }
    else a = l;
    l = Rt();
    var u = l.queue, n = u.dispatch;
    return e !== l.memoizedState && ($.flags |= 2048, va(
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
    var l = Rt(), e = ht;
    if (e !== null)
      return Ao(l, e, t);
    Rt(), l = l.memoizedState, e = Rt();
    var a = e.queue.dispatch;
    return e.memoizedState = t, [l, a, !1];
  }
  function va(t, l, e, a) {
    return t = { tag: t, create: e, deps: a, inst: l, next: null }, l = $.updateQueue, l === null && (l = cn(), $.updateQueue = l), e = l.lastEffect, e === null ? l.lastEffect = t.next = t : (a = e.next, e.next = t, t.next = a, l.lastEffect = t), t;
  }
  function Eo() {
    return Rt().memoizedState;
  }
  function on(t, l, e, a) {
    var u = Ft();
    $.flags |= t, u.memoizedState = va(
      1 | l,
      { destroy: void 0 },
      e,
      a === void 0 ? null : a
    );
  }
  function rn(t, l, e, a) {
    var u = Rt();
    a = a === void 0 ? null : a;
    var n = u.memoizedState.inst;
    ht !== null && a !== null && ac(a, ht.memoizedState.deps) ? u.memoizedState = va(l, n, e, a) : ($.flags |= t, u.memoizedState = va(
      1 | l,
      n,
      e,
      a
    ));
  }
  function Mo(t, l) {
    on(8390656, 8, t, l);
  }
  function yc(t, l) {
    rn(2048, 8, t, l);
  }
  function x0(t) {
    $.flags |= 4;
    var l = $.updateQueue;
    if (l === null)
      l = cn(), $.updateQueue = l, l.events = [t];
    else {
      var e = l.events;
      e === null ? l.events = [t] : e.push(t);
    }
  }
  function Oo(t) {
    var l = Rt().memoizedState;
    return x0({ ref: l, nextImpl: t }), function() {
      if ((st & 2) !== 0) throw Error(s(440));
      return l.impl.apply(void 0, arguments);
    };
  }
  function Do(t, l) {
    return rn(4, 2, t, l);
  }
  function xo(t, l) {
    return rn(4, 4, t, l);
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
    e = e != null ? e.concat([t]) : null, rn(4, 4, Uo.bind(null, l, t), e);
  }
  function mc() {
  }
  function No(t, l) {
    var e = Rt();
    l = l === void 0 ? null : l;
    var a = e.memoizedState;
    return l !== null && ac(l, a[1]) ? a[0] : (e.memoizedState = [t, l], t);
  }
  function jo(t, l) {
    var e = Rt();
    l = l === void 0 ? null : l;
    var a = e.memoizedState;
    if (l !== null && ac(l, a[1]))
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
  function hc(t, l, e) {
    return e === void 0 || (Ll & 1073741824) !== 0 && (tt & 261930) === 0 ? t.memoizedState = l : (t.memoizedState = e, t = Hr(), $.lanes |= t, he |= t, e);
  }
  function Ho(t, l, e, a) {
    return sl(e, l) ? e : ya.current !== null ? (t = hc(t, e, a), sl(t, l) || (Ht = !0), t) : (Ll & 42) === 0 || (Ll & 1073741824) !== 0 && (tt & 261930) === 0 ? (Ht = !0, t.memoizedState = e) : (t = Hr(), $.lanes |= t, he |= t, l);
  }
  function Co(t, l, e, a, u) {
    var n = z.p;
    z.p = n !== 0 && 8 > n ? n : 8;
    var i = _.T, c = {};
    _.T = c, Sc(t, !1, l, e);
    try {
      var o = u(), v = _.S;
      if (v !== null && v(c, o), o !== null && typeof o == "object" && typeof o.then == "function") {
        var A = _0(
          o,
          a
        );
        eu(
          t,
          l,
          A,
          hl(t)
        );
      } else
        eu(
          t,
          l,
          a,
          hl(t)
        );
    } catch (O) {
      eu(
        t,
        l,
        { then: function() {
        }, status: "rejected", reason: O },
        hl()
      );
    } finally {
      z.p = n, i !== null && c.types !== null && (i.types = c.types), _.T = i;
    }
  }
  function U0() {
  }
  function vc(t, l, e, a) {
    if (t.tag !== 5) throw Error(s(476));
    var u = Bo(t).queue;
    Co(
      t,
      u,
      l,
      R,
      e === null ? U0 : function() {
        return qo(t), e(a);
      }
    );
  }
  function Bo(t) {
    var l = t.memoizedState;
    if (l !== null) return l;
    l = {
      memoizedState: R,
      baseState: R,
      baseQueue: null,
      queue: {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: Vl,
        lastRenderedState: R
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
  function qo(t) {
    var l = Bo(t);
    l.next === null && (l = t.alternate.memoizedState), eu(
      t,
      l.next.queue,
      {},
      hl()
    );
  }
  function gc() {
    return Kt(bu);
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
          var e = hl();
          t = se(e);
          var a = oe(l, t, e);
          a !== null && (nl(a, l, e), Fa(a, l, e)), l = { cache: Ji() }, t.payload = l;
          return;
      }
      l = l.return;
    }
  }
  function N0(t, l, e) {
    var a = hl();
    e = {
      lane: a,
      revertLane: 0,
      gesture: null,
      action: e,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, dn(t) ? Xo(l, e) : (e = Ci(t, l, e, a), e !== null && (nl(e, t, a), Zo(e, l, a)));
  }
  function Go(t, l, e) {
    var a = hl();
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
    if (dn(t)) Xo(l, u);
    else {
      var n = t.alternate;
      if (t.lanes === 0 && (n === null || n.lanes === 0) && (n = l.lastRenderedReducer, n !== null))
        try {
          var i = l.lastRenderedState, c = n(i, e);
          if (u.hasEagerState = !0, u.eagerState = c, sl(c, i))
            return Ku(t, l, u, 0), bt === null && Vu(), !1;
        } catch {
        }
      if (e = Ci(t, l, u, a), e !== null)
        return nl(e, t, a), Zo(e, l, a), !0;
    }
    return !1;
  }
  function Sc(t, l, e, a) {
    if (a = {
      lane: 2,
      revertLane: kc(),
      gesture: null,
      action: a,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, dn(t)) {
      if (l) throw Error(s(479));
    } else
      l = Ci(
        t,
        e,
        a,
        2
      ), l !== null && nl(l, t, 2);
  }
  function dn(t) {
    var l = t.alternate;
    return t === $ || l !== null && l === $;
  }
  function Xo(t, l) {
    ma = un = !0;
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
    readContext: Kt,
    use: fn,
    useCallback: Et,
    useContext: Et,
    useEffect: Et,
    useImperativeHandle: Et,
    useLayoutEffect: Et,
    useInsertionEffect: Et,
    useMemo: Et,
    useReducer: Et,
    useRef: Et,
    useState: Et,
    useDebugValue: Et,
    useDeferredValue: Et,
    useTransition: Et,
    useSyncExternalStore: Et,
    useId: Et,
    useHostTransitionStatus: Et,
    useFormState: Et,
    useActionState: Et,
    useOptimistic: Et,
    useMemoCache: Et,
    useCacheRefresh: Et
  };
  au.useEffectEvent = Et;
  var Lo = {
    readContext: Kt,
    use: fn,
    useCallback: function(t, l) {
      return Ft().memoizedState = [
        t,
        l === void 0 ? null : l
      ], t;
    },
    useContext: Kt,
    useEffect: Mo,
    useImperativeHandle: function(t, l, e) {
      e = e != null ? e.concat([t]) : null, on(
        4194308,
        4,
        Uo.bind(null, l, t),
        e
      );
    },
    useLayoutEffect: function(t, l) {
      return on(4194308, 4, t, l);
    },
    useInsertionEffect: function(t, l) {
      on(4, 2, t, l);
    },
    useMemo: function(t, l) {
      var e = Ft();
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
      var a = Ft();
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
      }, a.queue = t, t = t.dispatch = N0.bind(
        null,
        $,
        t
      ), [a.memoizedState, t];
    },
    useRef: function(t) {
      var l = Ft();
      return t = { current: t }, l.memoizedState = t;
    },
    useState: function(t) {
      t = rc(t);
      var l = t.queue, e = Go.bind(null, $, l);
      return l.dispatch = e, [t.memoizedState, e];
    },
    useDebugValue: mc,
    useDeferredValue: function(t, l) {
      var e = Ft();
      return hc(e, t, l);
    },
    useTransition: function() {
      var t = rc(!1);
      return t = Co.bind(
        null,
        $,
        t.queue,
        !0,
        !1
      ), Ft().memoizedState = t, [!1, t];
    },
    useSyncExternalStore: function(t, l, e) {
      var a = $, u = Ft();
      if (et) {
        if (e === void 0)
          throw Error(s(407));
        e = e();
      } else {
        if (e = l(), bt === null)
          throw Error(s(349));
        (tt & 127) !== 0 || so(a, l, e);
      }
      u.memoizedState = e;
      var n = { value: e, getSnapshot: l };
      return u.queue = n, Mo(ro.bind(null, a, n, t), [
        t
      ]), a.flags |= 2048, va(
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
      var t = Ft(), l = bt.identifierPrefix;
      if (et) {
        var e = Nl, a = Rl;
        e = (a & ~(1 << 32 - fl(a) - 1)).toString(32) + e, l = "_" + l + "R_" + e, e = nn++, 0 < e && (l += "H" + e.toString(32)), l += "_";
      } else
        e = E0++, l = "_" + l + "r_" + e.toString(32) + "_";
      return t.memoizedState = l;
    },
    useHostTransitionStatus: gc,
    useFormState: To,
    useActionState: To,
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
      return l.queue = e, l = Sc.bind(
        null,
        $,
        !0,
        e
      ), e.dispatch = l, [t, l];
    },
    useMemoCache: fc,
    useCacheRefresh: function() {
      return Ft().memoizedState = R0.bind(
        null,
        $
      );
    },
    useEffectEvent: function(t) {
      var l = Ft(), e = { impl: t };
      return l.memoizedState = e, function() {
        if ((st & 2) !== 0)
          throw Error(s(440));
        return e.impl.apply(void 0, arguments);
      };
    }
  }, bc = {
    readContext: Kt,
    use: fn,
    useCallback: No,
    useContext: Kt,
    useEffect: yc,
    useImperativeHandle: Ro,
    useInsertionEffect: Do,
    useLayoutEffect: xo,
    useMemo: jo,
    useReducer: sn,
    useRef: Eo,
    useState: function() {
      return sn(Vl);
    },
    useDebugValue: mc,
    useDeferredValue: function(t, l) {
      var e = Rt();
      return Ho(
        e,
        ht.memoizedState,
        t,
        l
      );
    },
    useTransition: function() {
      var t = sn(Vl)[0], l = Rt().memoizedState;
      return [
        typeof t == "boolean" ? t : lu(t),
        l
      ];
    },
    useSyncExternalStore: fo,
    useId: Yo,
    useHostTransitionStatus: gc,
    useFormState: zo,
    useActionState: zo,
    useOptimistic: function(t, l) {
      var e = Rt();
      return ho(e, ht, t, l);
    },
    useMemoCache: fc,
    useCacheRefresh: Qo
  };
  bc.useEffectEvent = Oo;
  var Vo = {
    readContext: Kt,
    use: fn,
    useCallback: No,
    useContext: Kt,
    useEffect: yc,
    useImperativeHandle: Ro,
    useInsertionEffect: Do,
    useLayoutEffect: xo,
    useMemo: jo,
    useReducer: oc,
    useRef: Eo,
    useState: function() {
      return oc(Vl);
    },
    useDebugValue: mc,
    useDeferredValue: function(t, l) {
      var e = Rt();
      return ht === null ? hc(e, t, l) : Ho(
        e,
        ht.memoizedState,
        t,
        l
      );
    },
    useTransition: function() {
      var t = oc(Vl)[0], l = Rt().memoizedState;
      return [
        typeof t == "boolean" ? t : lu(t),
        l
      ];
    },
    useSyncExternalStore: fo,
    useId: Yo,
    useHostTransitionStatus: gc,
    useFormState: _o,
    useActionState: _o,
    useOptimistic: function(t, l) {
      var e = Rt();
      return ht !== null ? ho(e, ht, t, l) : (e.baseState = t, [t, e.queue.dispatch]);
    },
    useMemoCache: fc,
    useCacheRefresh: Qo
  };
  Vo.useEffectEvent = Oo;
  function pc(t, l, e, a) {
    l = t.memoizedState, e = e(a, l), e = e == null ? l : j({}, l, e), t.memoizedState = e, t.lanes === 0 && (t.updateQueue.baseState = e);
  }
  var Tc = {
    enqueueSetState: function(t, l, e) {
      t = t._reactInternals;
      var a = hl(), u = se(a);
      u.payload = l, e != null && (u.callback = e), l = oe(t, u, a), l !== null && (nl(l, t, a), Fa(l, t, a));
    },
    enqueueReplaceState: function(t, l, e) {
      t = t._reactInternals;
      var a = hl(), u = se(a);
      u.tag = 1, u.payload = l, e != null && (u.callback = e), l = oe(t, u, a), l !== null && (nl(l, t, a), Fa(l, t, a));
    },
    enqueueForceUpdate: function(t, l) {
      t = t._reactInternals;
      var e = hl(), a = se(e);
      a.tag = 2, l != null && (a.callback = l), l = oe(t, a, e), l !== null && (nl(l, t, e), Fa(l, t, e));
    }
  };
  function Ko(t, l, e, a, u, n, i) {
    return t = t.stateNode, typeof t.shouldComponentUpdate == "function" ? t.shouldComponentUpdate(a, n, i) : l.prototype && l.prototype.isPureReactComponent ? !La(e, a) || !La(u, n) : !0;
  }
  function Jo(t, l, e, a) {
    t = l.state, typeof l.componentWillReceiveProps == "function" && l.componentWillReceiveProps(e, a), typeof l.UNSAFE_componentWillReceiveProps == "function" && l.UNSAFE_componentWillReceiveProps(e, a), l.state !== t && Tc.enqueueReplaceState(l, l.state, null);
  }
  function Ze(t, l) {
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
    Lu(t);
  }
  function $o(t) {
    console.error(t);
  }
  function Wo(t) {
    Lu(t);
  }
  function yn(t, l) {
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
  function zc(t, l, e) {
    return e = se(e), e.tag = 3, e.payload = { element: null }, e.callback = function() {
      yn(t, l);
    }, e;
  }
  function Fo(t) {
    return t = se(t), t.tag = 3, t;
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
      ko(l, e, a), typeof u != "function" && (ve === null ? ve = /* @__PURE__ */ new Set([this]) : ve.add(this));
      var c = a.stack;
      this.componentDidCatch(a.value, {
        componentStack: c !== null ? c : ""
      });
    });
  }
  function j0(t, l, e, a, u) {
    if (e.flags |= 32768, a !== null && typeof a == "object" && typeof a.then == "function") {
      if (l = e.alternate, l !== null && fa(
        l,
        e,
        u,
        !0
      ), e = rl.current, e !== null) {
        switch (e.tag) {
          case 31:
          case 13:
            return _l === null ? En() : e.alternate === null && Mt === 0 && (Mt = 3), e.flags &= -257, e.flags |= 65536, e.lanes = u, a === Pu ? e.flags |= 16384 : (l = e.updateQueue, l === null ? e.updateQueue = /* @__PURE__ */ new Set([a]) : l.add(a), wc(t, a, u)), !1;
          case 22:
            return e.flags |= 65536, a === Pu ? e.flags |= 16384 : (l = e.updateQueue, l === null ? (l = {
              transitions: null,
              markerInstances: null,
              retryQueue: /* @__PURE__ */ new Set([a])
            }, e.updateQueue = l) : (e = l.retryQueue, e === null ? l.retryQueue = /* @__PURE__ */ new Set([a]) : e.add(a)), wc(t, a, u)), !1;
        }
        throw Error(s(435, e.tag));
      }
      return wc(t, a, u), En(), !1;
    }
    if (et)
      return l = rl.current, l !== null ? ((l.flags & 65536) === 0 && (l.flags |= 256), l.flags |= 65536, l.lanes = u, a !== Xi && (t = Error(s(422), { cause: a }), Ja(pl(t, e)))) : (a !== Xi && (l = Error(s(423), {
        cause: a
      }), Ja(
        pl(l, e)
      )), t = t.current.alternate, t.flags |= 65536, u &= -u, t.lanes |= u, a = pl(a, e), u = zc(
        t.stateNode,
        a,
        u
      ), Ii(t, u), Mt !== 4 && (Mt = 2)), !1;
    var n = Error(s(520), { cause: a });
    if (n = pl(n, e), ru === null ? ru = [n] : ru.push(n), Mt !== 4 && (Mt = 2), l === null) return !0;
    a = pl(a, e), e = l;
    do {
      switch (e.tag) {
        case 3:
          return e.flags |= 65536, t = u & -u, e.lanes |= t, t = zc(e.stateNode, a, t), Ii(e, t), !1;
        case 1:
          if (l = e.type, n = e.stateNode, (e.flags & 128) === 0 && (typeof l.getDerivedStateFromError == "function" || n !== null && typeof n.componentDidCatch == "function" && (ve === null || !ve.has(n))))
            return e.flags |= 65536, u &= -u, e.lanes |= u, u = Fo(u), Io(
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
  var Ac = Error(s(461)), Ht = !1;
  function Jt(t, l, e, a) {
    l.child = t === null ? lo(l, null, e, a) : Ge(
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
    return Be(l), a = uc(
      t,
      l,
      e,
      i,
      n,
      u
    ), c = nc(), t !== null && !Ht ? (ic(t, l, u), Kl(t, l, u)) : (et && c && Qi(l), l.flags |= 1, Jt(t, l, a, u), l.child);
  }
  function tr(t, l, e, a, u) {
    if (t === null) {
      var n = e.type;
      return typeof n == "function" && !Bi(n) && n.defaultProps === void 0 && e.compare === null ? (l.tag = 15, l.type = n, lr(
        t,
        l,
        n,
        a,
        u
      )) : (t = wu(
        e.type,
        null,
        a,
        l,
        l.mode,
        u
      ), t.ref = l.ref, t.return = l, l.child = t);
    }
    if (n = t.child, !Rc(t, u)) {
      var i = n.memoizedProps;
      if (e = e.compare, e = e !== null ? e : La, e(i, a) && t.ref === l.ref)
        return Kl(t, l, u);
    }
    return l.flags |= 1, t = Ql(n, a), t.ref = l.ref, t.return = l, l.child = t;
  }
  function lr(t, l, e, a, u) {
    if (t !== null) {
      var n = t.memoizedProps;
      if (La(n, a) && t.ref === l.ref)
        if (Ht = !1, l.pendingProps = a = n, Rc(t, u))
          (t.flags & 131072) !== 0 && (Ht = !0);
        else
          return l.lanes = t.lanes, Kl(t, l, u);
    }
    return _c(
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
        l.memoizedState = { baseLanes: 0, cachePool: null }, t !== null && Fu(
          l,
          n !== null ? n.cachePool : null
        ), n !== null ? uo(l, n) : tc(), no(l);
      else
        return a = l.lanes = 536870912, ar(
          t,
          l,
          n !== null ? n.baseLanes | e : e,
          e,
          a
        );
    } else
      n !== null ? (Fu(l, n.cachePool), uo(l, n), de(), l.memoizedState = null) : (t !== null && Fu(l, null), tc(), de());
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
  function ar(t, l, e, a, u) {
    var n = $i();
    return n = n === null ? null : { parent: Nt._currentValue, pool: n }, l.memoizedState = {
      baseLanes: e,
      cachePool: n
    }, t !== null && Fu(l, null), tc(), no(l), t !== null && fa(t, l, a, !0), l.childLanes = u, null;
  }
  function mn(t, l) {
    return l = vn(
      { mode: l.mode, children: l.children },
      t.mode
    ), l.ref = t.ref, t.child = l, l.return = t, l;
  }
  function ur(t, l, e) {
    return Ge(l, t.child, null, e), t = mn(l, l.pendingProps), t.flags |= 2, dl(l), l.memoizedState = null, t;
  }
  function H0(t, l, e) {
    var a = l.pendingProps, u = (l.flags & 128) !== 0;
    if (l.flags &= -129, t === null) {
      if (et) {
        if (a.mode === "hidden")
          return t = mn(l, a), l.lanes = 536870912, uu(null, t);
        if (ec(l), (t = pt) ? (t = vd(
          t,
          Al
        ), t = t !== null && t.data === "&" ? t : null, t !== null && (l.memoizedState = {
          dehydrated: t,
          treeContext: ue !== null ? { id: Rl, overflow: Nl } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = Gs(t), e.return = l, l.child = e, Vt = l, pt = null)) : t = null, t === null) throw ie(l);
        return l.lanes = 536870912, null;
      }
      return mn(l, a);
    }
    var n = t.memoizedState;
    if (n !== null) {
      var i = n.dehydrated;
      if (ec(l), u)
        if (l.flags & 256)
          l.flags &= -257, l = ur(
            t,
            l,
            e
          );
        else if (l.memoizedState !== null)
          l.child = t.child, l.flags |= 128, l = null;
        else throw Error(s(558));
      else if (Ht || fa(t, l, e, !1), u = (e & t.childLanes) !== 0, Ht || u) {
        if (a = bt, a !== null && (i = wf(a, e), i !== 0 && i !== n.retryLane))
          throw n.retryLane = i, Ne(t, i), nl(a, t, i), Ac;
        En(), l = ur(
          t,
          l,
          e
        );
      } else
        t = n.treeContext, pt = El(i.nextSibling), Vt = l, et = !0, ne = null, Al = !1, t !== null && Ls(l, t), l = mn(l, a), l.flags |= 4096;
      return l;
    }
    return t = Ql(t.child, {
      mode: a.mode,
      children: a.children
    }), t.ref = l.ref, l.child = t, t.return = l, t;
  }
  function hn(t, l) {
    var e = l.ref;
    if (e === null)
      t !== null && t.ref !== null && (l.flags |= 4194816);
    else {
      if (typeof e != "function" && typeof e != "object")
        throw Error(s(284));
      (t === null || t.ref !== e) && (l.flags |= 4194816);
    }
  }
  function _c(t, l, e, a, u) {
    return Be(l), e = uc(
      t,
      l,
      e,
      a,
      void 0,
      u
    ), a = nc(), t !== null && !Ht ? (ic(t, l, u), Kl(t, l, u)) : (et && a && Qi(l), l.flags |= 1, Jt(t, l, e, u), l.child);
  }
  function nr(t, l, e, a, u, n) {
    return Be(l), l.updateQueue = null, e = co(
      l,
      a,
      e,
      u
    ), io(t), a = nc(), t !== null && !Ht ? (ic(t, l, n), Kl(t, l, n)) : (et && a && Qi(l), l.flags |= 1, Jt(t, l, e, n), l.child);
  }
  function ir(t, l, e, a, u) {
    if (Be(l), l.stateNode === null) {
      var n = ua, i = e.contextType;
      typeof i == "object" && i !== null && (n = Kt(i)), n = new e(a, n), l.memoizedState = n.state !== null && n.state !== void 0 ? n.state : null, n.updater = Tc, l.stateNode = n, n._reactInternals = l, n = l.stateNode, n.props = a, n.state = l.memoizedState, n.refs = {}, ki(l), i = e.contextType, n.context = typeof i == "object" && i !== null ? Kt(i) : ua, n.state = l.memoizedState, i = e.getDerivedStateFromProps, typeof i == "function" && (pc(
        l,
        e,
        i,
        a
      ), n.state = l.memoizedState), typeof e.getDerivedStateFromProps == "function" || typeof n.getSnapshotBeforeUpdate == "function" || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (i = n.state, typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount(), i !== n.state && Tc.enqueueReplaceState(n, n.state, null), Pa(l, a, n, u), Ia(), n.state = l.memoizedState), typeof n.componentDidMount == "function" && (l.flags |= 4194308), a = !0;
    } else if (t === null) {
      n = l.stateNode;
      var c = l.memoizedProps, o = Ze(e, c);
      n.props = o;
      var v = n.context, A = e.contextType;
      i = ua, typeof A == "object" && A !== null && (i = Kt(A));
      var O = e.getDerivedStateFromProps;
      A = typeof O == "function" || typeof n.getSnapshotBeforeUpdate == "function", c = l.pendingProps !== c, A || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (c || v !== i) && Jo(
        l,
        n,
        a,
        i
      ), fe = !1;
      var g = l.memoizedState;
      n.state = g, Pa(l, a, n, u), Ia(), v = l.memoizedState, c || g !== v || fe ? (typeof O == "function" && (pc(
        l,
        e,
        O,
        a
      ), v = l.memoizedState), (o = fe || Ko(
        l,
        e,
        o,
        a,
        g,
        v,
        i
      )) ? (A || typeof n.UNSAFE_componentWillMount != "function" && typeof n.componentWillMount != "function" || (typeof n.componentWillMount == "function" && n.componentWillMount(), typeof n.UNSAFE_componentWillMount == "function" && n.UNSAFE_componentWillMount()), typeof n.componentDidMount == "function" && (l.flags |= 4194308)) : (typeof n.componentDidMount == "function" && (l.flags |= 4194308), l.memoizedProps = a, l.memoizedState = v), n.props = a, n.state = v, n.context = i, a = o) : (typeof n.componentDidMount == "function" && (l.flags |= 4194308), a = !1);
    } else {
      n = l.stateNode, Fi(t, l), i = l.memoizedProps, A = Ze(e, i), n.props = A, O = l.pendingProps, g = n.context, v = e.contextType, o = ua, typeof v == "object" && v !== null && (o = Kt(v)), c = e.getDerivedStateFromProps, (v = typeof c == "function" || typeof n.getSnapshotBeforeUpdate == "function") || typeof n.UNSAFE_componentWillReceiveProps != "function" && typeof n.componentWillReceiveProps != "function" || (i !== O || g !== o) && Jo(
        l,
        n,
        a,
        o
      ), fe = !1, g = l.memoizedState, n.state = g, Pa(l, a, n, u), Ia();
      var b = l.memoizedState;
      i !== O || g !== b || fe || t !== null && t.dependencies !== null && Wu(t.dependencies) ? (typeof c == "function" && (pc(
        l,
        e,
        c,
        a
      ), b = l.memoizedState), (A = fe || Ko(
        l,
        e,
        A,
        a,
        g,
        b,
        o
      ) || t !== null && t.dependencies !== null && Wu(t.dependencies)) ? (v || typeof n.UNSAFE_componentWillUpdate != "function" && typeof n.componentWillUpdate != "function" || (typeof n.componentWillUpdate == "function" && n.componentWillUpdate(a, b, o), typeof n.UNSAFE_componentWillUpdate == "function" && n.UNSAFE_componentWillUpdate(
        a,
        b,
        o
      )), typeof n.componentDidUpdate == "function" && (l.flags |= 4), typeof n.getSnapshotBeforeUpdate == "function" && (l.flags |= 1024)) : (typeof n.componentDidUpdate != "function" || i === t.memoizedProps && g === t.memoizedState || (l.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && g === t.memoizedState || (l.flags |= 1024), l.memoizedProps = a, l.memoizedState = b), n.props = a, n.state = b, n.context = o, a = A) : (typeof n.componentDidUpdate != "function" || i === t.memoizedProps && g === t.memoizedState || (l.flags |= 4), typeof n.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && g === t.memoizedState || (l.flags |= 1024), a = !1);
    }
    return n = a, hn(t, l), a = (l.flags & 128) !== 0, n || a ? (n = l.stateNode, e = a && typeof e.getDerivedStateFromError != "function" ? null : n.render(), l.flags |= 1, t !== null && a ? (l.child = Ge(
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
  function cr(t, l, e, a) {
    return He(), l.flags |= 256, Jt(t, l, e, a), l.child;
  }
  var Ec = {
    dehydrated: null,
    treeContext: null,
    retryLane: 0,
    hydrationErrors: null
  };
  function Mc(t) {
    return { baseLanes: t, cachePool: Ws() };
  }
  function Oc(t, l, e) {
    return t = t !== null ? t.childLanes & ~e : 0, l && (t |= ml), t;
  }
  function fr(t, l, e) {
    var a = l.pendingProps, u = !1, n = (l.flags & 128) !== 0, i;
    if ((i = n) || (i = t !== null && t.memoizedState === null ? !1 : (Ut.current & 2) !== 0), i && (u = !0, l.flags &= -129), i = (l.flags & 32) !== 0, l.flags &= -33, t === null) {
      if (et) {
        if (u ? re(l) : de(), (t = pt) ? (t = vd(
          t,
          Al
        ), t = t !== null && t.data !== "&" ? t : null, t !== null && (l.memoizedState = {
          dehydrated: t,
          treeContext: ue !== null ? { id: Rl, overflow: Nl } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, e = Gs(t), e.return = l, l.child = e, Vt = l, pt = null)) : t = null, t === null) throw ie(l);
        return of(t) ? l.lanes = 32 : l.lanes = 536870912, null;
      }
      var c = a.children;
      return a = a.fallback, u ? (de(), u = l.mode, c = vn(
        { mode: "hidden", children: c },
        u
      ), a = je(
        a,
        u,
        e,
        null
      ), c.return = l, a.return = l, c.sibling = a, l.child = c, a = l.child, a.memoizedState = Mc(e), a.childLanes = Oc(
        t,
        i,
        e
      ), l.memoizedState = Ec, uu(null, a)) : (re(l), Dc(l, c));
    }
    var o = t.memoizedState;
    if (o !== null && (c = o.dehydrated, c !== null)) {
      if (n)
        l.flags & 256 ? (re(l), l.flags &= -257, l = xc(
          t,
          l,
          e
        )) : l.memoizedState !== null ? (de(), l.child = t.child, l.flags |= 128, l = null) : (de(), c = a.fallback, u = l.mode, a = vn(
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
        ), a = l.child, a.memoizedState = Mc(e), a.childLanes = Oc(
          t,
          i,
          e
        ), l.memoizedState = Ec, l = uu(null, a));
      else if (re(l), of(c)) {
        if (i = c.nextSibling && c.nextSibling.dataset, i) var v = i.dgst;
        i = v, a = Error(s(419)), a.stack = "", a.digest = i, Ja({ value: a, source: null, stack: null }), l = xc(
          t,
          l,
          e
        );
      } else if (Ht || fa(t, l, e, !1), i = (e & t.childLanes) !== 0, Ht || i) {
        if (i = bt, i !== null && (a = wf(i, e), a !== 0 && a !== o.retryLane))
          throw o.retryLane = a, Ne(t, a), nl(i, t, a), Ac;
        sf(c) || En(), l = xc(
          t,
          l,
          e
        );
      } else
        sf(c) ? (l.flags |= 192, l.child = t.child, l = null) : (t = o.treeContext, pt = El(
          c.nextSibling
        ), Vt = l, et = !0, ne = null, Al = !1, t !== null && Ls(l, t), l = Dc(
          l,
          a.children
        ), l.flags |= 4096);
      return l;
    }
    return u ? (de(), c = a.fallback, u = l.mode, o = t.child, v = o.sibling, a = Ql(o, {
      mode: "hidden",
      children: a.children
    }), a.subtreeFlags = o.subtreeFlags & 65011712, v !== null ? c = Ql(
      v,
      c
    ) : (c = je(
      c,
      u,
      e,
      null
    ), c.flags |= 2), c.return = l, a.return = l, a.sibling = c, l.child = a, uu(null, a), a = l.child, c = t.child.memoizedState, c === null ? c = Mc(e) : (u = c.cachePool, u !== null ? (o = Nt._currentValue, u = u.parent !== o ? { parent: o, pool: o } : u) : u = Ws(), c = {
      baseLanes: c.baseLanes | e,
      cachePool: u
    }), a.memoizedState = c, a.childLanes = Oc(
      t,
      i,
      e
    ), l.memoizedState = Ec, uu(t.child, a)) : (re(l), e = t.child, t = e.sibling, e = Ql(e, {
      mode: "visible",
      children: a.children
    }), e.return = l, e.sibling = null, t !== null && (i = l.deletions, i === null ? (l.deletions = [t], l.flags |= 16) : i.push(t)), l.child = e, l.memoizedState = null, e);
  }
  function Dc(t, l) {
    return l = vn(
      { mode: "visible", children: l },
      t.mode
    ), l.return = t, t.child = l;
  }
  function vn(t, l) {
    return t = ol(22, t, null, l), t.lanes = 0, t;
  }
  function xc(t, l, e) {
    return Ge(l, t.child, null, e), t = Dc(
      l,
      l.pendingProps.children
    ), t.flags |= 2, l.memoizedState = null, t;
  }
  function sr(t, l, e) {
    t.lanes |= l;
    var a = t.alternate;
    a !== null && (a.lanes |= l), Vi(t.return, l, e);
  }
  function Uc(t, l, e, a, u, n) {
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
    if (c ? (i = i & 1 | 2, l.flags |= 128) : i &= 1, N(Ut, i), Jt(t, l, a, e), a = et ? Ka : 0, !c && t !== null && (t.flags & 128) !== 0)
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
          t = e.alternate, t !== null && an(t) === null && (u = e), e = e.sibling;
        e = u, e === null ? (u = l.child, l.child = null) : (u = e.sibling, e.sibling = null), Uc(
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
          if (t = u.alternate, t !== null && an(t) === null) {
            l.child = u;
            break;
          }
          t = u.sibling, u.sibling = e, e = u, u = t;
        }
        Uc(
          l,
          !0,
          e,
          null,
          n,
          a
        );
        break;
      case "together":
        Uc(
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
      for (t = l.child, e = Ql(t, t.pendingProps), l.child = e, e.return = l; t.sibling !== null; )
        t = t.sibling, e = e.sibling = Ql(t, t.pendingProps), e.return = l;
      e.sibling = null;
    }
    return l.child;
  }
  function Rc(t, l) {
    return (t.lanes & l) !== 0 ? !0 : (t = t.dependencies, !!(t !== null && Wu(t)));
  }
  function C0(t, l, e) {
    switch (l.tag) {
      case 3:
        kt(l, l.stateNode.containerInfo), ce(l, Nt, t.memoizedState.cache), He();
        break;
      case 27:
      case 5:
        Ua(l);
        break;
      case 4:
        kt(l, l.stateNode.containerInfo);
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
          return l.flags |= 128, ec(l), null;
        break;
      case 13:
        var a = l.memoizedState;
        if (a !== null)
          return a.dehydrated !== null ? (re(l), l.flags |= 128, null) : (e & l.child.childLanes) !== 0 ? fr(t, l, e) : (re(l), t = Kl(
            t,
            l,
            e
          ), t !== null ? t.sibling : null);
        re(l);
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
        ce(l, Nt, t.memoizedState.cache);
    }
    return Kl(t, l, e);
  }
  function rr(t, l, e) {
    if (t !== null)
      if (t.memoizedProps !== l.pendingProps)
        Ht = !0;
      else {
        if (!Rc(t, e) && (l.flags & 128) === 0)
          return Ht = !1, C0(
            t,
            l,
            e
          );
        Ht = (t.flags & 131072) !== 0;
      }
    else
      Ht = !1, et && (l.flags & 1048576) !== 0 && Zs(l, Ka, l.index);
    switch (l.lanes = 0, l.tag) {
      case 16:
        t: {
          var a = l.pendingProps;
          if (t = Ye(l.elementType), l.type = t, typeof t == "function")
            Bi(t) ? (a = Ze(t, a), l.tag = 1, l = ir(
              null,
              l,
              t,
              a,
              e
            )) : (l.tag = 0, l = _c(
              null,
              l,
              t,
              a,
              e
            ));
          else {
            if (t != null) {
              var u = t.$$typeof;
              if (u === X) {
                l.tag = 11, l = Po(
                  null,
                  l,
                  t,
                  a,
                  e
                );
                break t;
              } else if (u === V) {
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
            throw l = It(t) || t, Error(s(306, l, ""));
          }
        }
        return l;
      case 0:
        return _c(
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
        ), ir(
          t,
          l,
          a,
          u,
          e
        );
      case 3:
        t: {
          if (kt(
            l,
            l.stateNode.containerInfo
          ), t === null) throw Error(s(387));
          a = l.pendingProps;
          var n = l.memoizedState;
          u = n.element, Fi(t, l), Pa(l, a, null, e);
          var i = l.memoizedState;
          if (a = i.cache, ce(l, Nt, a), a !== n.cache && Ki(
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
              u = pl(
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
              for (t = l.stateNode.containerInfo, t.nodeType === 9 ? t = t.body : t = t.nodeName === "HTML" ? t.ownerDocument.body : t, pt = El(t.firstChild), Vt = l, et = !0, ne = null, Al = !0, e = lo(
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
        return hn(t, l), t === null ? (e = zd(
          l.type,
          null,
          l.pendingProps,
          null
        )) ? l.memoizedState = e : et || (e = l.type, t = l.pendingProps, a = Nn(
          F.current
        ).createElement(e), a[Lt] = l, a[Pt] = t, wt(a, e, t), Gt(a), l.stateNode = a) : l.memoizedState = zd(
          l.type,
          t.memoizedProps,
          l.pendingProps,
          t.memoizedState
        ), null;
      case 27:
        return Ua(l), t === null && et && (a = l.stateNode = bd(
          l.type,
          l.pendingProps,
          F.current
        ), Vt = l, Al = !0, u = pt, pe(l.type) ? (rf = u, pt = El(a.firstChild)) : pt = u), Jt(
          t,
          l,
          l.pendingProps.children,
          e
        ), hn(t, l), t === null && (l.flags |= 4194304), l.child;
      case 5:
        return t === null && et && ((u = a = pt) && (a = rm(
          a,
          l.type,
          l.pendingProps,
          Al
        ), a !== null ? (l.stateNode = a, Vt = l, pt = El(a.firstChild), Al = !1, u = !0) : u = !1), u || ie(l)), Ua(l), u = l.type, n = l.pendingProps, i = t !== null ? t.memoizedProps : null, a = n.children, nf(u, n) ? a = null : i !== null && nf(u, i) && (l.flags |= 32), l.memoizedState !== null && (u = uc(
          t,
          l,
          M0,
          null,
          null,
          e
        ), bu._currentValue = u), hn(t, l), Jt(t, l, a, e), l.child;
      case 6:
        return t === null && et && ((t = e = pt) && (e = dm(
          e,
          l.pendingProps,
          Al
        ), e !== null ? (l.stateNode = e, Vt = l, pt = null, t = !0) : t = !1), t || ie(l)), null;
      case 13:
        return fr(t, l, e);
      case 4:
        return kt(
          l,
          l.stateNode.containerInfo
        ), a = l.pendingProps, t === null ? l.child = Ge(
          l,
          null,
          a,
          e
        ) : Jt(t, l, a, e), l.child;
      case 11:
        return Po(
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
        return a = l.pendingProps, ce(l, l.type, a.value), Jt(t, l, a.children, e), l.child;
      case 9:
        return u = l.type._context, a = l.pendingProps.children, Be(l), u = Kt(u), a = a(u), l.flags |= 1, Jt(t, l, a, e), l.child;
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
        return Be(l), a = Kt(Nt), t === null ? (u = $i(), u === null && (u = bt, n = Ji(), u.pooledCache = n, n.refCount++, n !== null && (u.pooledCacheLanes |= e), u = n), l.memoizedState = { parent: a, cache: u }, ki(l), ce(l, Nt, u)) : ((t.lanes & e) !== 0 && (Fi(t, l), Pa(l, null, null, e), Ia()), u = t.memoizedState, n = l.memoizedState, u.parent !== a ? (u = { parent: a, cache: a }, l.memoizedState = u, l.lanes === 0 && (l.memoizedState = l.updateQueue.baseState = u), ce(l, Nt, a)) : (a = n.cache, ce(l, Nt, a), a !== u.cache && Ki(
          l,
          [Nt],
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
    throw Error(s(156, l.tag));
  }
  function Jl(t) {
    t.flags |= 4;
  }
  function Nc(t, l, e, a, u) {
    if ((l = (t.mode & 32) !== 0) && (l = !1), l) {
      if (t.flags |= 16777216, (u & 335544128) === u)
        if (t.stateNode.complete) t.flags |= 8192;
        else if (Yr()) t.flags |= 8192;
        else
          throw Qe = Pu, Wi;
    } else t.flags &= -16777217;
  }
  function dr(t, l) {
    if (l.type !== "stylesheet" || (l.state.loading & 4) !== 0)
      t.flags &= -16777217;
    else if (t.flags |= 16777216, !Od(l))
      if (Yr()) t.flags |= 8192;
      else
        throw Qe = Pu, Wi;
  }
  function gn(t, l) {
    l !== null && (t.flags |= 4), t.flags & 16384 && (l = t.tag !== 22 ? Vf() : 536870912, t.lanes |= l, pa |= l);
  }
  function nu(t, l) {
    if (!et)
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
    switch (Gi(l), l.tag) {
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
        return e = l.stateNode, a = null, t !== null && (a = t.memoizedState.cache), l.memoizedState.cache !== a && (l.flags |= 2048), Zl(Nt), xt(), e.pendingContext && (e.context = e.pendingContext, e.pendingContext = null), (t === null || t.child === null) && (ca(l) ? Jl(l) : t === null || t.memoizedState.isDehydrated && (l.flags & 256) === 0 || (l.flags |= 1024, Zi())), Tt(l), null;
      case 26:
        var u = l.type, n = l.memoizedState;
        return t === null ? (Jl(l), n !== null ? (Tt(l), dr(l, n)) : (Tt(l), Nc(
          l,
          u,
          null,
          a,
          e
        ))) : n ? n !== t.memoizedState ? (Jl(l), Tt(l), dr(l, n)) : (Tt(l), l.flags &= -16777217) : (t = t.memoizedProps, t !== a && Jl(l), Tt(l), Nc(
          l,
          u,
          t,
          a,
          e
        )), null;
      case 27:
        if (Ou(l), e = F.current, u = l.type, t !== null && l.stateNode != null)
          t.memoizedProps !== a && Jl(l);
        else {
          if (!a) {
            if (l.stateNode === null)
              throw Error(s(166));
            return Tt(l), null;
          }
          t = B.current, ca(l) ? Vs(l) : (t = bd(u, a, e), l.stateNode = t, Jl(l));
        }
        return Tt(l), null;
      case 5:
        if (Ou(l), u = l.type, t !== null && l.stateNode != null)
          t.memoizedProps !== a && Jl(l);
        else {
          if (!a) {
            if (l.stateNode === null)
              throw Error(s(166));
            return Tt(l), null;
          }
          if (n = B.current, ca(l))
            Vs(l);
          else {
            var i = Nn(
              F.current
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
            n[Lt] = l, n[Pt] = a;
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
        return Tt(l), Nc(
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
            throw Error(s(166));
          if (t = F.current, ca(l)) {
            if (t = l.stateNode, e = l.memoizedProps, a = null, u = Vt, u !== null)
              switch (u.tag) {
                case 27:
                case 5:
                  a = u.memoizedProps;
              }
            t[Lt] = l, t = !!(t.nodeValue === e || a !== null && a.suppressHydrationWarning === !0 || fd(t.nodeValue, e)), t || ie(l, !0);
          } else
            t = Nn(t).createTextNode(
              a
            ), t[Lt] = l, l.stateNode = t;
        }
        return Tt(l), null;
      case 31:
        if (e = l.memoizedState, t === null || t.memoizedState !== null) {
          if (a = ca(l), e !== null) {
            if (t === null) {
              if (!a) throw Error(s(318));
              if (t = l.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(s(557));
              t[Lt] = l;
            } else
              He(), (l.flags & 128) === 0 && (l.memoizedState = null), l.flags |= 4;
            Tt(l), t = !1;
          } else
            e = Zi(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = e), t = !0;
          if (!t)
            return l.flags & 256 ? (dl(l), l) : (dl(l), null);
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
              u[Lt] = l;
            } else
              He(), (l.flags & 128) === 0 && (l.memoizedState = null), l.flags |= 4;
            Tt(l), u = !1;
          } else
            u = Zi(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = u), u = !0;
          if (!u)
            return l.flags & 256 ? (dl(l), l) : (dl(l), null);
        }
        return dl(l), (l.flags & 128) !== 0 ? (l.lanes = e, l) : (e = a !== null, t = t !== null && t.memoizedState !== null, e && (a = l.child, u = null, a.alternate !== null && a.alternate.memoizedState !== null && a.alternate.memoizedState.cachePool !== null && (u = a.alternate.memoizedState.cachePool.pool), n = null, a.memoizedState !== null && a.memoizedState.cachePool !== null && (n = a.memoizedState.cachePool.pool), n !== u && (a.flags |= 2048)), e !== t && e && (l.child.flags |= 8192), gn(l, l.updateQueue), Tt(l), null);
      case 4:
        return xt(), t === null && tf(l.stateNode.containerInfo), Tt(l), null;
      case 10:
        return Zl(l.type), Tt(l), null;
      case 19:
        if (M(Ut), a = l.memoizedState, a === null) return Tt(l), null;
        if (u = (l.flags & 128) !== 0, n = a.rendering, n === null)
          if (u) nu(a, !1);
          else {
            if (Mt !== 0 || t !== null && (t.flags & 128) !== 0)
              for (t = l.child; t !== null; ) {
                if (n = an(t), n !== null) {
                  for (l.flags |= 128, nu(a, !1), t = n.updateQueue, l.updateQueue = t, gn(l, t), l.subtreeFlags = 0, t = e, e = l.child; e !== null; )
                    Qs(e, t), e = e.sibling;
                  return N(
                    Ut,
                    Ut.current & 1 | 2
                  ), et && Gl(l, a.treeForkCount), l.child;
                }
                t = t.sibling;
              }
            a.tail !== null && il() > zn && (l.flags |= 128, u = !0, nu(a, !1), l.lanes = 4194304);
          }
        else {
          if (!u)
            if (t = an(n), t !== null) {
              if (l.flags |= 128, u = !0, t = t.updateQueue, l.updateQueue = t, gn(l, t), nu(a, !0), a.tail === null && a.tailMode === "hidden" && !n.alternate && !et)
                return Tt(l), null;
            } else
              2 * il() - a.renderingStartTime > zn && e !== 536870912 && (l.flags |= 128, u = !0, nu(a, !1), l.lanes = 4194304);
          a.isBackwards ? (n.sibling = l.child, l.child = n) : (t = a.last, t !== null ? t.sibling = n : l.child = n, a.last = n);
        }
        return a.tail !== null ? (t = a.tail, a.rendering = t, a.tail = t.sibling, a.renderingStartTime = il(), t.sibling = null, e = Ut.current, N(
          Ut,
          u ? e & 1 | 2 : e & 1
        ), et && Gl(l, a.treeForkCount), t) : (Tt(l), null);
      case 22:
      case 23:
        return dl(l), lc(), a = l.memoizedState !== null, t !== null ? t.memoizedState !== null !== a && (l.flags |= 8192) : a && (l.flags |= 8192), a ? (e & 536870912) !== 0 && (l.flags & 128) === 0 && (Tt(l), l.subtreeFlags & 6 && (l.flags |= 8192)) : Tt(l), e = l.updateQueue, e !== null && gn(l, e.retryQueue), e = null, t !== null && t.memoizedState !== null && t.memoizedState.cachePool !== null && (e = t.memoizedState.cachePool.pool), a = null, l.memoizedState !== null && l.memoizedState.cachePool !== null && (a = l.memoizedState.cachePool.pool), a !== e && (l.flags |= 2048), t !== null && M(qe), null;
      case 24:
        return e = null, t !== null && (e = t.memoizedState.cache), l.memoizedState.cache !== e && (l.flags |= 2048), Zl(Nt), Tt(l), null;
      case 25:
        return null;
      case 30:
        return null;
    }
    throw Error(s(156, l.tag));
  }
  function q0(t, l) {
    switch (Gi(l), l.tag) {
      case 1:
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 3:
        return Zl(Nt), xt(), t = l.flags, (t & 65536) !== 0 && (t & 128) === 0 ? (l.flags = t & -65537 | 128, l) : null;
      case 26:
      case 27:
      case 5:
        return Ou(l), null;
      case 31:
        if (l.memoizedState !== null) {
          if (dl(l), l.alternate === null)
            throw Error(s(340));
          He();
        }
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 13:
        if (dl(l), t = l.memoizedState, t !== null && t.dehydrated !== null) {
          if (l.alternate === null)
            throw Error(s(340));
          He();
        }
        return t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 19:
        return M(Ut), null;
      case 4:
        return xt(), null;
      case 10:
        return Zl(l.type), null;
      case 22:
      case 23:
        return dl(l), lc(), t !== null && M(qe), t = l.flags, t & 65536 ? (l.flags = t & -65537 | 128, l) : null;
      case 24:
        return Zl(Nt), null;
      case 25:
        return null;
      default:
        return null;
    }
  }
  function yr(t, l) {
    switch (Gi(l), l.tag) {
      case 3:
        Zl(Nt), xt();
        break;
      case 26:
      case 27:
      case 5:
        Ou(l);
        break;
      case 4:
        xt();
        break;
      case 31:
        l.memoizedState !== null && dl(l);
        break;
      case 13:
        dl(l);
        break;
      case 19:
        M(Ut);
        break;
      case 10:
        Zl(l.type);
        break;
      case 22:
      case 23:
        dl(l), lc(), t !== null && M(qe);
        break;
      case 24:
        Zl(Nt);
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
      yt(l, l.return, c);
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
              var o = e, v = c;
              try {
                v();
              } catch (A) {
                yt(
                  u,
                  o,
                  A
                );
              }
            }
          }
          a = a.next;
        } while (a !== n);
      }
    } catch (A) {
      yt(l, l.return, A);
    }
  }
  function mr(t) {
    var l = t.updateQueue;
    if (l !== null) {
      var e = t.stateNode;
      try {
        ao(l, e);
      } catch (a) {
        yt(t, t.return, a);
      }
    }
  }
  function hr(t, l, e) {
    e.props = Ze(
      t.type,
      t.memoizedProps
    ), e.state = t.memoizedState;
    try {
      e.componentWillUnmount();
    } catch (a) {
      yt(t, l, a);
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
      yt(t, l, u);
    }
  }
  function jl(t, l) {
    var e = t.ref, a = t.refCleanup;
    if (e !== null)
      if (typeof a == "function")
        try {
          a();
        } catch (u) {
          yt(t, l, u);
        } finally {
          t.refCleanup = null, t = t.alternate, t != null && (t.refCleanup = null);
        }
      else if (typeof e == "function")
        try {
          e(null);
        } catch (u) {
          yt(t, l, u);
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
      yt(t, t.return, u);
    }
  }
  function jc(t, l, e) {
    try {
      var a = t.stateNode;
      nm(a, t.type, e, l), a[Pt] = l;
    } catch (u) {
      yt(t, t.return, u);
    }
  }
  function gr(t) {
    return t.tag === 5 || t.tag === 3 || t.tag === 26 || t.tag === 27 && pe(t.type) || t.tag === 4;
  }
  function Hc(t) {
    t: for (; ; ) {
      for (; t.sibling === null; ) {
        if (t.return === null || gr(t.return)) return null;
        t = t.return;
      }
      for (t.sibling.return = t.return, t = t.sibling; t.tag !== 5 && t.tag !== 6 && t.tag !== 18; ) {
        if (t.tag === 27 && pe(t.type) || t.flags & 2 || t.child === null || t.tag === 4) continue t;
        t.child.return = t, t = t.child;
      }
      if (!(t.flags & 2)) return t.stateNode;
    }
  }
  function Cc(t, l, e) {
    var a = t.tag;
    if (a === 5 || a === 6)
      t = t.stateNode, l ? (e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e).insertBefore(t, l) : (l = e.nodeType === 9 ? e.body : e.nodeName === "HTML" ? e.ownerDocument.body : e, l.appendChild(t), e = e._reactRootContainer, e != null || l.onclick !== null || (l.onclick = ql));
    else if (a !== 4 && (a === 27 && pe(t.type) && (e = t.stateNode, l = null), t = t.child, t !== null))
      for (Cc(t, l, e), t = t.sibling; t !== null; )
        Cc(t, l, e), t = t.sibling;
  }
  function Sn(t, l, e) {
    var a = t.tag;
    if (a === 5 || a === 6)
      t = t.stateNode, l ? e.insertBefore(t, l) : e.appendChild(t);
    else if (a !== 4 && (a === 27 && pe(t.type) && (e = t.stateNode), t = t.child, t !== null))
      for (Sn(t, l, e), t = t.sibling; t !== null; )
        Sn(t, l, e), t = t.sibling;
  }
  function Sr(t) {
    var l = t.stateNode, e = t.memoizedProps;
    try {
      for (var a = t.type, u = l.attributes; u.length; )
        l.removeAttributeNode(u[0]);
      wt(l, a, e), l[Lt] = t, l[Pt] = e;
    } catch (n) {
      yt(t, t.return, n);
    }
  }
  var wl = !1, Ct = !1, Bc = !1, br = typeof WeakSet == "function" ? WeakSet : Set, Xt = null;
  function Y0(t, l) {
    if (t = t.containerInfo, af = Qn, t = Us(t), xi(t)) {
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
            var i = 0, c = -1, o = -1, v = 0, A = 0, O = t, g = null;
            l: for (; ; ) {
              for (var b; O !== e || u !== 0 && O.nodeType !== 3 || (c = i + u), O !== n || a !== 0 && O.nodeType !== 3 || (o = i + a), O.nodeType === 3 && (i += O.nodeValue.length), (b = O.firstChild) !== null; )
                g = O, O = b;
              for (; ; ) {
                if (O === t) break l;
                if (g === e && ++v === u && (c = i), g === n && ++A === a && (o = i), (b = O.nextSibling) !== null) break;
                O = g, g = O.parentNode;
              }
              O = b;
            }
            e = c === -1 || o === -1 ? null : { start: c, end: o };
          } else e = null;
        }
      e = e || { start: 0, end: 0 };
    } else e = null;
    for (uf = { focusedElem: t, selectionRange: e }, Qn = !1, Xt = l; Xt !== null; )
      if (l = Xt, t = l.child, (l.subtreeFlags & 1028) !== 0 && t !== null)
        t.return = l, Xt = t;
      else
        for (; Xt !== null; ) {
          switch (l = Xt, n = l.alternate, t = l.flags, l.tag) {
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
                  var q = Ze(
                    e.type,
                    u
                  );
                  t = a.getSnapshotBeforeUpdate(
                    q,
                    n
                  ), a.__reactInternalSnapshotBeforeUpdate = t;
                } catch (K) {
                  yt(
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
              if ((t & 1024) !== 0) throw Error(s(163));
          }
          if (t = l.sibling, t !== null) {
            t.return = l.return, Xt = t;
            break;
          }
          Xt = l.return;
        }
  }
  function pr(t, l, e) {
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
              yt(e, e.return, i);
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
              yt(
                e,
                e.return,
                i
              );
            }
          }
        a & 64 && mr(e), a & 512 && cu(e, e.return);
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
            ao(t, l);
          } catch (i) {
            yt(e, e.return, i);
          }
        }
        break;
      case 27:
        l === null && a & 4 && Sr(e);
      case 26:
      case 5:
        Wl(t, e), l === null && a & 4 && vr(e), a & 512 && cu(e, e.return);
        break;
      case 12:
        Wl(t, e);
        break;
      case 31:
        Wl(t, e), a & 4 && Ar(t, e);
        break;
      case 13:
        Wl(t, e), a & 4 && _r(t, e), a & 64 && (t = e.memoizedState, t !== null && (t = t.dehydrated, t !== null && (e = w0.bind(
          null,
          e
        ), ym(t, e))));
        break;
      case 22:
        if (a = e.memoizedState !== null || wl, !a) {
          l = l !== null && l.memoizedState !== null || Ct, u = wl;
          var n = Ct;
          wl = a, (Ct = l) && !n ? kl(
            t,
            e,
            (e.subtreeFlags & 8772) !== 0
          ) : Wl(t, e), wl = u, Ct = n;
        }
        break;
      case 30:
        break;
      default:
        Wl(t, e);
    }
  }
  function Tr(t) {
    var l = t.alternate;
    l !== null && (t.alternate = null, Tr(l)), t.child = null, t.deletions = null, t.sibling = null, t.tag === 5 && (l = t.stateNode, l !== null && di(l)), t.stateNode = null, t.return = null, t.dependencies = null, t.memoizedProps = null, t.memoizedState = null, t.pendingProps = null, t.stateNode = null, t.updateQueue = null;
  }
  var At = null, ll = !1;
  function $l(t, l, e) {
    for (e = e.child; e !== null; )
      zr(t, l, e), e = e.sibling;
  }
  function zr(t, l, e) {
    if (cl && typeof cl.onCommitFiberUnmount == "function")
      try {
        cl.onCommitFiberUnmount(Ra, e);
      } catch {
      }
    switch (e.tag) {
      case 26:
        Ct || jl(e, l), $l(
          t,
          l,
          e
        ), e.memoizedState ? e.memoizedState.count-- : e.stateNode && (e = e.stateNode, e.parentNode.removeChild(e));
        break;
      case 27:
        Ct || jl(e, l);
        var a = At, u = ll;
        pe(e.type) && (At = e.stateNode, ll = !1), $l(
          t,
          l,
          e
        ), vu(e.stateNode), At = a, ll = u;
        break;
      case 5:
        Ct || jl(e, l);
      case 6:
        if (a = At, u = ll, At = null, $l(
          t,
          l,
          e
        ), At = a, ll = u, At !== null)
          if (ll)
            try {
              (At.nodeType === 9 ? At.body : At.nodeName === "HTML" ? At.ownerDocument.body : At).removeChild(e.stateNode);
            } catch (n) {
              yt(
                e,
                l,
                n
              );
            }
          else
            try {
              At.removeChild(e.stateNode);
            } catch (n) {
              yt(
                e,
                l,
                n
              );
            }
        break;
      case 18:
        At !== null && (ll ? (t = At, md(
          t.nodeType === 9 ? t.body : t.nodeName === "HTML" ? t.ownerDocument.body : t,
          e.stateNode
        ), Da(t)) : md(At, e.stateNode));
        break;
      case 4:
        a = At, u = ll, At = e.stateNode.containerInfo, ll = !0, $l(
          t,
          l,
          e
        ), At = a, ll = u;
        break;
      case 0:
      case 11:
      case 14:
      case 15:
        ye(2, e, l), Ct || ye(4, e, l), $l(
          t,
          l,
          e
        );
        break;
      case 1:
        Ct || (jl(e, l), a = e.stateNode, typeof a.componentWillUnmount == "function" && hr(
          e,
          l,
          a
        )), $l(
          t,
          l,
          e
        );
        break;
      case 21:
        $l(
          t,
          l,
          e
        );
        break;
      case 22:
        Ct = (a = Ct) || e.memoizedState !== null, $l(
          t,
          l,
          e
        ), Ct = a;
        break;
      default:
        $l(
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
        Da(t);
      } catch (e) {
        yt(l, l.return, e);
      }
    }
  }
  function _r(t, l) {
    if (l.memoizedState === null && (t = l.alternate, t !== null && (t = t.memoizedState, t !== null && (t = t.dehydrated, t !== null))))
      try {
        Da(t);
      } catch (e) {
        yt(l, l.return, e);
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
  function bn(t, l) {
    var e = Q0(t);
    l.forEach(function(a) {
      if (!e.has(a)) {
        e.add(a);
        var u = $0.bind(null, t, a);
        a.then(u, u);
      }
    });
  }
  function el(t, l) {
    var e = l.deletions;
    if (e !== null)
      for (var a = 0; a < e.length; a++) {
        var u = e[a], n = t, i = l, c = i;
        t: for (; c !== null; ) {
          switch (c.tag) {
            case 27:
              if (pe(c.type)) {
                At = c.stateNode, ll = !1;
                break t;
              }
              break;
            case 5:
              At = c.stateNode, ll = !1;
              break t;
            case 3:
            case 4:
              At = c.stateNode.containerInfo, ll = !0;
              break t;
          }
          c = c.return;
        }
        if (At === null) throw Error(s(160));
        zr(n, i, u), At = null, ll = !1, n = u.alternate, n !== null && (n.return = null), u.return = null;
      }
    if (l.subtreeFlags & 13886)
      for (l = l.child; l !== null; )
        Er(l, t), l = l.sibling;
  }
  var xl = null;
  function Er(t, l) {
    var e = t.alternate, a = t.flags;
    switch (t.tag) {
      case 0:
      case 11:
      case 14:
      case 15:
        el(l, t), al(t), a & 4 && (ye(3, t, t.return), iu(3, t), ye(5, t, t.return));
        break;
      case 1:
        el(l, t), al(t), a & 512 && (Ct || e === null || jl(e, e.return)), a & 64 && wl && (t = t.updateQueue, t !== null && (a = t.callbacks, a !== null && (e = t.shared.hiddenCallbacks, t.shared.hiddenCallbacks = e === null ? a : e.concat(a))));
        break;
      case 26:
        var u = xl;
        if (el(l, t), al(t), a & 512 && (Ct || e === null || jl(e, e.return)), a & 4) {
          var n = e !== null ? e.memoizedState : null;
          if (a = t.memoizedState, e === null)
            if (a === null)
              if (t.stateNode === null) {
                t: {
                  a = t.type, e = t.memoizedProps, u = u.ownerDocument || u;
                  l: switch (a) {
                    case "title":
                      n = u.getElementsByTagName("title")[0], (!n || n[Ha] || n[Lt] || n.namespaceURI === "http://www.w3.org/2000/svg" || n.hasAttribute("itemprop")) && (n = u.createElement(a), u.head.insertBefore(
                        n,
                        u.querySelector("head > title")
                      )), wt(n, a, e), n[Lt] = t, Gt(n), a = n;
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
                      n = u.createElement(a), wt(n, a, e), u.head.appendChild(n);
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
                      n = u.createElement(a), wt(n, a, e), u.head.appendChild(n);
                      break;
                    default:
                      throw Error(s(468, a));
                  }
                  n[Lt] = t, Gt(n), a = n;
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
        el(l, t), al(t), a & 512 && (Ct || e === null || jl(e, e.return)), e !== null && a & 4 && jc(
          t,
          t.memoizedProps,
          e.memoizedProps
        );
        break;
      case 5:
        if (el(l, t), al(t), a & 512 && (Ct || e === null || jl(e, e.return)), t.flags & 32) {
          u = t.stateNode;
          try {
            Fe(u, "");
          } catch (q) {
            yt(t, t.return, q);
          }
        }
        a & 4 && t.stateNode != null && (u = t.memoizedProps, jc(
          t,
          u,
          e !== null ? e.memoizedProps : u
        )), a & 1024 && (Bc = !0);
        break;
      case 6:
        if (el(l, t), al(t), a & 4) {
          if (t.stateNode === null)
            throw Error(s(162));
          a = t.memoizedProps, e = t.stateNode;
          try {
            e.nodeValue = a;
          } catch (q) {
            yt(t, t.return, q);
          }
        }
        break;
      case 3:
        if (Cn = null, u = xl, xl = jn(l.containerInfo), el(l, t), xl = u, al(t), a & 4 && e !== null && e.memoizedState.isDehydrated)
          try {
            Da(l.containerInfo);
          } catch (q) {
            yt(t, t.return, q);
          }
        Bc && (Bc = !1, Mr(t));
        break;
      case 4:
        a = xl, xl = jn(
          t.stateNode.containerInfo
        ), el(l, t), al(t), xl = a;
        break;
      case 12:
        el(l, t), al(t);
        break;
      case 31:
        el(l, t), al(t), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, bn(t, a)));
        break;
      case 13:
        el(l, t), al(t), t.child.flags & 8192 && t.memoizedState !== null != (e !== null && e.memoizedState !== null) && (Tn = il()), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, bn(t, a)));
        break;
      case 22:
        u = t.memoizedState !== null;
        var o = e !== null && e.memoizedState !== null, v = wl, A = Ct;
        if (wl = v || u, Ct = A || o, el(l, t), Ct = A, wl = v, al(t), a & 8192)
          t: for (l = t.stateNode, l._visibility = u ? l._visibility & -2 : l._visibility | 1, u && (e === null || o || wl || Ct || Le(t)), e = null, l = t; ; ) {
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
                } catch (q) {
                  yt(o, o.return, q);
                }
              }
            } else if (l.tag === 6) {
              if (e === null) {
                o = l;
                try {
                  o.stateNode.nodeValue = u ? "" : o.memoizedProps;
                } catch (q) {
                  yt(o, o.return, q);
                }
              }
            } else if (l.tag === 18) {
              if (e === null) {
                o = l;
                try {
                  var b = o.stateNode;
                  u ? hd(b, !0) : hd(o.stateNode, !1);
                } catch (q) {
                  yt(o, o.return, q);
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
        a & 4 && (a = t.updateQueue, a !== null && (e = a.retryQueue, e !== null && (a.retryQueue = null, bn(t, e))));
        break;
      case 19:
        el(l, t), al(t), a & 4 && (a = t.updateQueue, a !== null && (t.updateQueue = null, bn(t, a)));
        break;
      case 30:
        break;
      case 21:
        break;
      default:
        el(l, t), al(t);
    }
  }
  function al(t) {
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
            var u = e.stateNode, n = Hc(t);
            Sn(t, n, u);
            break;
          case 5:
            var i = e.stateNode;
            e.flags & 32 && (Fe(i, ""), e.flags &= -33);
            var c = Hc(t);
            Sn(t, c, i);
            break;
          case 3:
          case 4:
            var o = e.stateNode.containerInfo, v = Hc(t);
            Cc(
              t,
              v,
              o
            );
            break;
          default:
            throw Error(s(161));
        }
      } catch (A) {
        yt(t, t.return, A);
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
  function Wl(t, l) {
    if (l.subtreeFlags & 8772)
      for (l = l.child; l !== null; )
        pr(t, l.alternate, l), l = l.sibling;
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
          jl(l, l.return);
          var e = l.stateNode;
          typeof e.componentWillUnmount == "function" && hr(
            l,
            l.return,
            e
          ), Le(l);
          break;
        case 27:
          vu(l.stateNode);
        case 26:
        case 5:
          jl(l, l.return), Le(l);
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
  function kl(t, l, e) {
    for (e = e && (l.subtreeFlags & 8772) !== 0, l = l.child; l !== null; ) {
      var a = l.alternate, u = t, n = l, i = n.flags;
      switch (n.tag) {
        case 0:
        case 11:
        case 15:
          kl(
            u,
            n,
            e
          ), iu(4, n);
          break;
        case 1:
          if (kl(
            u,
            n,
            e
          ), a = n, u = a.stateNode, typeof u.componentDidMount == "function")
            try {
              u.componentDidMount();
            } catch (v) {
              yt(a, a.return, v);
            }
          if (a = n, u = a.updateQueue, u !== null) {
            var c = a.stateNode;
            try {
              var o = u.shared.hiddenCallbacks;
              if (o !== null)
                for (u.shared.hiddenCallbacks = null, u = 0; u < o.length; u++)
                  eo(o[u], c);
            } catch (v) {
              yt(a, a.return, v);
            }
          }
          e && i & 64 && mr(n), cu(n, n.return);
          break;
        case 27:
          Sr(n);
        case 26:
        case 5:
          kl(
            u,
            n,
            e
          ), e && a === null && i & 4 && vr(n), cu(n, n.return);
          break;
        case 12:
          kl(
            u,
            n,
            e
          );
          break;
        case 31:
          kl(
            u,
            n,
            e
          ), e && i & 4 && Ar(u, n);
          break;
        case 13:
          kl(
            u,
            n,
            e
          ), e && i & 4 && _r(u, n);
          break;
        case 22:
          n.memoizedState === null && kl(
            u,
            n,
            e
          ), cu(n, n.return);
          break;
        case 30:
          break;
        default:
          kl(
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
    t !== null && t.memoizedState !== null && t.memoizedState.cachePool !== null && (e = t.memoizedState.cachePool.pool), t = null, l.memoizedState !== null && l.memoizedState.cachePool !== null && (t = l.memoizedState.cachePool.pool), t !== e && (t != null && t.refCount++, e != null && wa(e));
  }
  function Yc(t, l) {
    t = null, l.alternate !== null && (t = l.alternate.memoizedState.cache), l = l.memoizedState.cache, l !== t && (l.refCount++, t != null && wa(t));
  }
  function Ul(t, l, e, a) {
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
        Ul(
          t,
          l,
          e,
          a
        ), u & 2048 && iu(9, l);
        break;
      case 1:
        Ul(
          t,
          l,
          e,
          a
        );
        break;
      case 3:
        Ul(
          t,
          l,
          e,
          a
        ), u & 2048 && (t = null, l.alternate !== null && (t = l.alternate.memoizedState.cache), l = l.memoizedState.cache, l !== t && (l.refCount++, t != null && wa(t)));
        break;
      case 12:
        if (u & 2048) {
          Ul(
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
            yt(l, l.return, o);
          }
        } else
          Ul(
            t,
            l,
            e,
            a
          );
        break;
      case 31:
        Ul(
          t,
          l,
          e,
          a
        );
        break;
      case 13:
        Ul(
          t,
          l,
          e,
          a
        );
        break;
      case 23:
        break;
      case 22:
        n = l.stateNode, i = l.alternate, l.memoizedState !== null ? n._visibility & 2 ? Ul(
          t,
          l,
          e,
          a
        ) : fu(t, l) : n._visibility & 2 ? Ul(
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
        )), u & 2048 && qc(i, l);
        break;
      case 24:
        Ul(
          t,
          l,
          e,
          a
        ), u & 2048 && Yc(l.alternate, l);
        break;
      default:
        Ul(
          t,
          l,
          e,
          a
        );
    }
  }
  function ga(t, l, e, a, u) {
    for (u = u && ((l.subtreeFlags & 10256) !== 0 || !1), l = l.child; l !== null; ) {
      var n = t, i = l, c = e, o = a, v = i.flags;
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
          var A = i.stateNode;
          i.memoizedState !== null ? A._visibility & 2 ? ga(
            n,
            i,
            c,
            o,
            u
          ) : fu(
            n,
            i
          ) : (A._visibility |= 2, ga(
            n,
            i,
            c,
            o,
            u
          )), u && v & 2048 && qc(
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
          ), u && v & 2048 && Yc(i.alternate, i);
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
            fu(e, a), u & 2048 && qc(
              a.alternate,
              a
            );
            break;
          case 24:
            fu(e, a), u & 2048 && Yc(a.alternate, a);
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
        Dr(
          t,
          l,
          e
        ), t = t.sibling;
  }
  function Dr(t, l, e) {
    switch (t.tag) {
      case 26:
        Sa(
          t,
          l,
          e
        ), t.flags & su && t.memoizedState !== null && Em(
          e,
          xl,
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
        var a = xl;
        xl = jn(t.stateNode.containerInfo), Sa(
          t,
          l,
          e
        ), xl = a;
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
          Xt = a, Rr(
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
        t.memoizedState !== null && l._visibility & 2 && (t.return === null || t.return.tag !== 13) ? (l._visibility &= -3, pn(t)) : ou(t);
        break;
      default:
        ou(t);
    }
  }
  function pn(t) {
    var l = t.deletions;
    if ((t.flags & 16) !== 0) {
      if (l !== null)
        for (var e = 0; e < l.length; e++) {
          var a = l[e];
          Xt = a, Rr(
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
          ye(8, l, l.return), pn(l);
          break;
        case 22:
          e = l.stateNode, e._visibility & 2 && (e._visibility &= -3, pn(l));
          break;
        default:
          pn(l);
      }
      t = t.sibling;
    }
  }
  function Rr(t, l) {
    for (; Xt !== null; ) {
      var e = Xt;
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
      if (a = e.child, a !== null) a.return = e, Xt = a;
      else
        t: for (e = t; Xt !== null; ) {
          a = Xt;
          var u = a.sibling, n = a.return;
          if (Tr(a), a === e) {
            Xt = null;
            break t;
          }
          if (u !== null) {
            u.return = n, Xt = u;
            break t;
          }
          Xt = n;
        }
    }
  }
  var G0 = {
    getCacheForType: function(t) {
      var l = Kt(Nt), e = l.data.get(t);
      return e === void 0 && (e = t(), l.data.set(t, e)), e;
    },
    cacheSignal: function() {
      return Kt(Nt).controller.signal;
    }
  }, X0 = typeof WeakMap == "function" ? WeakMap : Map, st = 0, bt = null, I = null, tt = 0, dt = 0, yl = null, me = !1, ba = !1, Qc = !1, Fl = 0, Mt = 0, he = 0, Ve = 0, Gc = 0, ml = 0, pa = 0, ru = null, ul = null, Xc = !1, Tn = 0, Nr = 0, zn = 1 / 0, An = null, ve = null, qt = 0, ge = null, Ta = null, Il = 0, Zc = 0, Lc = null, jr = null, du = 0, Vc = null;
  function hl() {
    return (st & 2) !== 0 && tt !== 0 ? tt & -tt : _.T !== null ? kc() : $f();
  }
  function Hr() {
    if (ml === 0)
      if ((tt & 536870912) === 0 || et) {
        var t = Uu;
        Uu <<= 1, (Uu & 3932160) === 0 && (Uu = 262144), ml = t;
      } else ml = 536870912;
    return t = rl.current, t !== null && (t.flags |= 32), ml;
  }
  function nl(t, l, e) {
    (t === bt && (dt === 2 || dt === 9) || t.cancelPendingCommit !== null) && (za(t, 0), Se(
      t,
      tt,
      ml,
      !1
    )), ja(t, e), ((st & 2) === 0 || t !== bt) && (t === bt && ((st & 2) === 0 && (Ve |= e), Mt === 4 && Se(
      t,
      tt,
      ml,
      !1
    )), Hl(t));
  }
  function Cr(t, l, e) {
    if ((st & 6) !== 0) throw Error(s(327));
    var a = !e && (l & 127) === 0 && (l & t.expiredLanes) === 0 || Na(t, l), u = a ? V0(t, l) : Jc(t, l, !0), n = a;
    do {
      if (u === 0) {
        ba && !a && Se(t, l, 0, !1);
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
              var c = t;
              u = ru;
              var o = c.current.memoizedState.isDehydrated;
              if (o && (za(c, i).flags |= 256), i = Jc(
                c,
                i,
                !1
              ), i !== 2) {
                if (Qc && !o) {
                  c.errorRecoveryDisabledLanes |= n, Ve |= n, u = 4;
                  break t;
                }
                n = ul, ul = u, n !== null && (ul === null ? ul = n : ul.push.apply(
                  ul,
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
                ml,
                !me
              );
              break t;
            case 2:
              ul = null;
              break;
            case 3:
            case 5:
              break;
            default:
              throw Error(s(329));
          }
          if ((l & 62914560) === l && (u = Tn + 300 - il(), 10 < u)) {
            if (Se(
              a,
              l,
              ml,
              !me
            ), Nu(a, 0, !0) !== 0) break t;
            Il = l, a.timeoutHandle = dd(
              Br.bind(
                null,
                a,
                e,
                ul,
                An,
                Xc,
                l,
                ml,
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
          Br(
            a,
            e,
            ul,
            An,
            Xc,
            l,
            ml,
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
    Hl(t);
  }
  function Br(t, l, e, a, u, n, i, c, o, v, A, O, g, b) {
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
      }, Dr(
        l,
        n,
        O
      );
      var q = (n & 62914560) === n ? Tn - il() : (n & 4194048) === n ? Nr - il() : 0;
      if (q = Mm(
        O,
        q
      ), q !== null) {
        Il = n, t.cancelPendingCommit = q(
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
            A,
            O,
            null,
            g,
            b
          )
        ), Se(t, n, i, !v);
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
  function Se(t, l, e, a) {
    l &= ~Gc, l &= ~Ve, t.suspendedLanes |= l, t.pingedLanes &= ~l, a && (t.warmLanes |= l), a = t.expirationTimes;
    for (var u = l; 0 < u; ) {
      var n = 31 - fl(u), i = 1 << n;
      a[n] = -1, u &= ~i;
    }
    e !== 0 && Kf(t, e, l);
  }
  function _n() {
    return (st & 6) === 0 ? (yu(0), !1) : !0;
  }
  function Kc() {
    if (I !== null) {
      if (dt === 0)
        var t = I.return;
      else
        t = I, Xl = Ce = null, cc(t), da = null, Wa = 0, t = I;
      for (; t !== null; )
        yr(t.alternate, t), t = t.return;
      I = null;
    }
  }
  function za(t, l) {
    var e = t.timeoutHandle;
    e !== -1 && (t.timeoutHandle = -1, fm(e)), e = t.cancelPendingCommit, e !== null && (t.cancelPendingCommit = null, e()), Il = 0, Kc(), bt = t, I = e = Ql(t.current, null), tt = l, dt = 0, yl = null, me = !1, ba = Na(t, l), Qc = !1, pa = ml = Gc = Ve = he = Mt = 0, ul = ru = null, Xc = !1, (l & 8) !== 0 && (l |= l & 32);
    var a = t.entangledLanes;
    if (a !== 0)
      for (t = t.entanglements, a &= l; 0 < a; ) {
        var u = 31 - fl(a), n = 1 << u;
        l |= t[u], a &= ~n;
      }
    return Fl = l, Vu(), e;
  }
  function qr(t, l) {
    $ = null, _.H = au, l === ra || l === Iu ? (l = Is(), dt = 3) : l === Wi ? (l = Is(), dt = 4) : dt = l === Ac ? 8 : l !== null && typeof l == "object" && typeof l.then == "function" ? 6 : 1, yl = l, I === null && (Mt = 1, yn(
      t,
      pl(l, t.current)
    ));
  }
  function Yr() {
    var t = rl.current;
    return t === null ? !0 : (tt & 4194048) === tt ? _l === null : (tt & 62914560) === tt || (tt & 536870912) !== 0 ? t === _l : !1;
  }
  function Qr() {
    var t = _.H;
    return _.H = au, t === null ? au : t;
  }
  function Gr() {
    var t = _.A;
    return _.A = G0, t;
  }
  function En() {
    Mt = 4, me || (tt & 4194048) !== tt && rl.current !== null || (ba = !0), (he & 134217727) === 0 && (Ve & 134217727) === 0 || bt === null || Se(
      bt,
      tt,
      ml,
      !1
    );
  }
  function Jc(t, l, e) {
    var a = st;
    st |= 2;
    var u = Qr(), n = Gr();
    (bt !== t || tt !== l) && (An = null, za(t, l)), l = !1;
    var i = Mt;
    t: do
      try {
        if (dt !== 0 && I !== null) {
          var c = I, o = yl;
          switch (dt) {
            case 8:
              Kc(), i = 6;
              break t;
            case 3:
            case 2:
            case 9:
            case 6:
              rl.current === null && (l = !0);
              var v = dt;
              if (dt = 0, yl = null, Aa(t, c, o, v), e && ba) {
                i = 0;
                break t;
              }
              break;
            default:
              v = dt, dt = 0, yl = null, Aa(t, c, o, v);
          }
        }
        L0(), i = Mt;
        break;
      } catch (A) {
        qr(t, A);
      }
    while (!0);
    return l && t.shellSuspendCounter++, Xl = Ce = null, st = a, _.H = u, _.A = n, I === null && (bt = null, tt = 0, Vu()), i;
  }
  function L0() {
    for (; I !== null; ) Xr(I);
  }
  function V0(t, l) {
    var e = st;
    st |= 2;
    var a = Qr(), u = Gr();
    bt !== t || tt !== l ? (An = null, zn = il() + 500, za(t, l)) : ba = Na(
      t,
      l
    );
    t: do
      try {
        if (dt !== 0 && I !== null) {
          l = I;
          var n = yl;
          l: switch (dt) {
            case 1:
              dt = 0, yl = null, Aa(t, l, n, 1);
              break;
            case 2:
            case 9:
              if (ks(n)) {
                dt = 0, yl = null, Zr(l);
                break;
              }
              l = function() {
                dt !== 2 && dt !== 9 || bt !== t || (dt = 7), Hl(t);
              }, n.then(l, l);
              break t;
            case 3:
              dt = 7;
              break t;
            case 4:
              dt = 5;
              break t;
            case 7:
              ks(n) ? (dt = 0, yl = null, Zr(l)) : (dt = 0, yl = null, Aa(t, l, n, 7));
              break;
            case 5:
              var i = null;
              switch (I.tag) {
                case 26:
                  i = I.memoizedState;
                case 5:
                case 27:
                  var c = I;
                  if (i ? Od(i) : c.stateNode.complete) {
                    dt = 0, yl = null;
                    var o = c.sibling;
                    if (o !== null) I = o;
                    else {
                      var v = c.return;
                      v !== null ? (I = v, Mn(v)) : I = null;
                    }
                    break l;
                  }
              }
              dt = 0, yl = null, Aa(t, l, n, 5);
              break;
            case 6:
              dt = 0, yl = null, Aa(t, l, n, 6);
              break;
            case 8:
              Kc(), Mt = 6;
              break t;
            default:
              throw Error(s(462));
          }
        }
        K0();
        break;
      } catch (A) {
        qr(t, A);
      }
    while (!0);
    return Xl = Ce = null, _.H = a, _.A = u, st = e, I !== null ? 0 : (bt = null, tt = 0, Vu(), Mt);
  }
  function K0() {
    for (; I !== null && !my(); )
      Xr(I);
  }
  function Xr(t) {
    var l = rr(t.alternate, t, Fl);
    t.memoizedProps = t.pendingProps, l === null ? Mn(t) : I = l;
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
          tt
        );
        break;
      case 11:
        l = nr(
          e,
          l,
          l.pendingProps,
          l.type.render,
          l.ref,
          tt
        );
        break;
      case 5:
        cc(l);
      default:
        yr(e, l), l = I = Qs(l, Fl), l = rr(e, l, Fl);
    }
    t.memoizedProps = t.pendingProps, l === null ? Mn(t) : I = l;
  }
  function Aa(t, l, e, a) {
    Xl = Ce = null, cc(l), da = null, Wa = 0;
    var u = l.return;
    try {
      if (j0(
        t,
        u,
        l,
        e,
        tt
      )) {
        Mt = 1, yn(
          t,
          pl(e, t.current)
        ), I = null;
        return;
      }
    } catch (n) {
      if (u !== null) throw I = u, n;
      Mt = 1, yn(
        t,
        pl(e, t.current)
      ), I = null;
      return;
    }
    l.flags & 32768 ? (et || a === 1 ? t = !0 : ba || (tt & 536870912) !== 0 ? t = !1 : (me = t = !0, (a === 2 || a === 9 || a === 3 || a === 6) && (a = rl.current, a !== null && a.tag === 13 && (a.flags |= 16384))), Lr(l, t)) : Mn(l);
  }
  function Mn(t) {
    var l = t;
    do {
      if ((l.flags & 32768) !== 0) {
        Lr(
          l,
          me
        );
        return;
      }
      t = l.return;
      var e = B0(
        l.alternate,
        l,
        Fl
      );
      if (e !== null) {
        I = e;
        return;
      }
      if (l = l.sibling, l !== null) {
        I = l;
        return;
      }
      I = l = t;
    } while (l !== null);
    Mt === 0 && (Mt = 5);
  }
  function Lr(t, l) {
    do {
      var e = q0(t.alternate, t);
      if (e !== null) {
        e.flags &= 32767, I = e;
        return;
      }
      if (e = t.return, e !== null && (e.flags |= 32768, e.subtreeFlags = 0, e.deletions = null), !l && (t = t.sibling, t !== null)) {
        I = t;
        return;
      }
      I = t = e;
    } while (t !== null);
    Mt = 6, I = null;
  }
  function Vr(t, l, e, a, u, n, i, c, o) {
    t.cancelPendingCommit = null;
    do
      On();
    while (qt !== 0);
    if ((st & 6) !== 0) throw Error(s(327));
    if (l !== null) {
      if (l === t.current) throw Error(s(177));
      if (n = l.lanes | l.childLanes, n |= Hi, _y(
        t,
        e,
        n,
        i,
        c,
        o
      ), t === bt && (I = bt = null, tt = 0), Ta = l, ge = t, Il = e, Zc = n, Lc = u, jr = a, (l.subtreeFlags & 10256) !== 0 || (l.flags & 10256) !== 0 ? (t.callbackNode = null, t.callbackPriority = 0, W0(Du, function() {
        return Wr(), null;
      })) : (t.callbackNode = null, t.callbackPriority = 0), a = (l.flags & 13878) !== 0, (l.subtreeFlags & 13878) !== 0 || a) {
        a = _.T, _.T = null, u = z.p, z.p = 2, i = st, st |= 4;
        try {
          Y0(t, l, e);
        } finally {
          st = i, z.p = u, _.T = a;
        }
      }
      qt = 1, Kr(), Jr(), wr();
    }
  }
  function Kr() {
    if (qt === 1) {
      qt = 0;
      var t = ge, l = Ta, e = (l.flags & 13878) !== 0;
      if ((l.subtreeFlags & 13878) !== 0 || e) {
        e = _.T, _.T = null;
        var a = z.p;
        z.p = 2;
        var u = st;
        st |= 4;
        try {
          Er(l, t);
          var n = uf, i = Us(t.containerInfo), c = n.focusedElem, o = n.selectionRange;
          if (i !== c && c && c.ownerDocument && xs(
            c.ownerDocument.documentElement,
            c
          )) {
            if (o !== null && xi(c)) {
              var v = o.start, A = o.end;
              if (A === void 0 && (A = v), "selectionStart" in c)
                c.selectionStart = v, c.selectionEnd = Math.min(
                  A,
                  c.value.length
                );
              else {
                var O = c.ownerDocument || document, g = O && O.defaultView || window;
                if (g.getSelection) {
                  var b = g.getSelection(), q = c.textContent.length, K = Math.min(o.start, q), gt = o.end === void 0 ? K : Math.min(o.end, q);
                  !b.extend && K > gt && (i = gt, gt = K, K = i);
                  var m = Ds(
                    c,
                    K
                  ), d = Ds(
                    c,
                    gt
                  );
                  if (m && d && (b.rangeCount !== 1 || b.anchorNode !== m.node || b.anchorOffset !== m.offset || b.focusNode !== d.node || b.focusOffset !== d.offset)) {
                    var h = O.createRange();
                    h.setStart(m.node, m.offset), b.removeAllRanges(), K > gt ? (b.addRange(h), b.extend(d.node, d.offset)) : (h.setEnd(d.node, d.offset), b.addRange(h));
                  }
                }
              }
            }
            for (O = [], b = c; b = b.parentNode; )
              b.nodeType === 1 && O.push({
                element: b,
                left: b.scrollLeft,
                top: b.scrollTop
              });
            for (typeof c.focus == "function" && c.focus(), c = 0; c < O.length; c++) {
              var E = O[c];
              E.element.scrollLeft = E.left, E.element.scrollTop = E.top;
            }
          }
          Qn = !!af, uf = af = null;
        } finally {
          st = u, z.p = a, _.T = e;
        }
      }
      t.current = l, qt = 2;
    }
  }
  function Jr() {
    if (qt === 2) {
      qt = 0;
      var t = ge, l = Ta, e = (l.flags & 8772) !== 0;
      if ((l.subtreeFlags & 8772) !== 0 || e) {
        e = _.T, _.T = null;
        var a = z.p;
        z.p = 2;
        var u = st;
        st |= 4;
        try {
          pr(t, l.alternate, l);
        } finally {
          st = u, z.p = a, _.T = e;
        }
      }
      qt = 3;
    }
  }
  function wr() {
    if (qt === 4 || qt === 3) {
      qt = 0, hy();
      var t = ge, l = Ta, e = Il, a = jr;
      (l.subtreeFlags & 10256) !== 0 || (l.flags & 10256) !== 0 ? qt = 5 : (qt = 0, Ta = ge = null, $r(t, t.pendingLanes));
      var u = t.pendingLanes;
      if (u === 0 && (ve = null), oi(e), l = l.stateNode, cl && typeof cl.onCommitFiberRoot == "function")
        try {
          cl.onCommitFiberRoot(
            Ra,
            l,
            void 0,
            (l.current.flags & 128) === 128
          );
        } catch {
        }
      if (a !== null) {
        l = _.T, u = z.p, z.p = 2, _.T = null;
        try {
          for (var n = t.onRecoverableError, i = 0; i < a.length; i++) {
            var c = a[i];
            n(c.value, {
              componentStack: c.stack
            });
          }
        } finally {
          _.T = l, z.p = u;
        }
      }
      (Il & 3) !== 0 && On(), Hl(t), u = t.pendingLanes, (e & 261930) !== 0 && (u & 42) !== 0 ? t === Vc ? du++ : (du = 0, Vc = t) : du = 0, yu(0);
    }
  }
  function $r(t, l) {
    (t.pooledCacheLanes &= l) === 0 && (l = t.pooledCache, l != null && (t.pooledCache = null, wa(l)));
  }
  function On() {
    return Kr(), Jr(), wr(), Wr();
  }
  function Wr() {
    if (qt !== 5) return !1;
    var t = ge, l = Zc;
    Zc = 0;
    var e = oi(Il), a = _.T, u = z.p;
    try {
      z.p = 32 > e ? 32 : e, _.T = null, e = Lc, Lc = null;
      var n = ge, i = Il;
      if (qt = 0, Ta = ge = null, Il = 0, (st & 6) !== 0) throw Error(s(331));
      var c = st;
      if (st |= 4, Ur(n.current), Or(
        n,
        n.current,
        i,
        e
      ), st = c, yu(0, !1), cl && typeof cl.onPostCommitFiberRoot == "function")
        try {
          cl.onPostCommitFiberRoot(Ra, n);
        } catch {
        }
      return !0;
    } finally {
      z.p = u, _.T = a, $r(t, l);
    }
  }
  function kr(t, l, e) {
    l = pl(e, l), l = zc(t.stateNode, l, 2), t = oe(t, l, 2), t !== null && (ja(t, 2), Hl(t));
  }
  function yt(t, l, e) {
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
          if (typeof l.type.getDerivedStateFromError == "function" || typeof a.componentDidCatch == "function" && (ve === null || !ve.has(a))) {
            t = pl(e, t), e = Fo(2), a = oe(l, e, 2), a !== null && (Io(
              e,
              a,
              l,
              t
            ), ja(a, 2), Hl(a));
            break;
          }
        }
        l = l.return;
      }
  }
  function wc(t, l, e) {
    var a = t.pingCache;
    if (a === null) {
      a = t.pingCache = new X0();
      var u = /* @__PURE__ */ new Set();
      a.set(l, u);
    } else
      u = a.get(l), u === void 0 && (u = /* @__PURE__ */ new Set(), a.set(l, u));
    u.has(e) || (Qc = !0, u.add(e), t = J0.bind(null, t, l, e), l.then(t, t));
  }
  function J0(t, l, e) {
    var a = t.pingCache;
    a !== null && a.delete(l), t.pingedLanes |= t.suspendedLanes & e, t.warmLanes &= ~e, bt === t && (tt & e) === e && (Mt === 4 || Mt === 3 && (tt & 62914560) === tt && 300 > il() - Tn ? (st & 2) === 0 && za(t, 0) : Gc |= e, pa === tt && (pa = 0)), Hl(t);
  }
  function Fr(t, l) {
    l === 0 && (l = Vf()), t = Ne(t, l), t !== null && (ja(t, l), Hl(t));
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
    return ii(t, l);
  }
  var Dn = null, _a = null, $c = !1, xn = !1, Wc = !1, be = 0;
  function Hl(t) {
    t !== _a && t.next === null && (_a === null ? Dn = _a = t : _a = _a.next = t), xn = !0, $c || ($c = !0, F0());
  }
  function yu(t, l) {
    if (!Wc && xn) {
      Wc = !0;
      do
        for (var e = !1, a = Dn; a !== null; ) {
          if (t !== 0) {
            var u = a.pendingLanes;
            if (u === 0) var n = 0;
            else {
              var i = a.suspendedLanes, c = a.pingedLanes;
              n = (1 << 31 - fl(42 | t) + 1) - 1, n &= u & ~(i & ~c), n = n & 201326741 ? n & 201326741 | 1 : n ? n | 2 : 0;
            }
            n !== 0 && (e = !0, ld(a, n));
          } else
            n = tt, n = Nu(
              a,
              a === bt ? n : 0,
              a.cancelPendingCommit !== null || a.timeoutHandle !== -1
            ), (n & 3) === 0 || Na(a, n) || (e = !0, ld(a, n));
          a = a.next;
        }
      while (e);
      Wc = !1;
    }
  }
  function k0() {
    Ir();
  }
  function Ir() {
    xn = $c = !1;
    var t = 0;
    be !== 0 && cm() && (t = be);
    for (var l = il(), e = null, a = Dn; a !== null; ) {
      var u = a.next, n = Pr(a, l);
      n === 0 ? (a.next = null, e === null ? Dn = u : e.next = u, u === null && (_a = e)) : (e = a, (t !== 0 || (n & 3) !== 0) && (xn = !0)), a = u;
    }
    qt !== 0 && qt !== 5 || yu(t), be !== 0 && (be = 0);
  }
  function Pr(t, l) {
    for (var e = t.suspendedLanes, a = t.pingedLanes, u = t.expirationTimes, n = t.pendingLanes & -62914561; 0 < n; ) {
      var i = 31 - fl(n), c = 1 << i, o = u[i];
      o === -1 ? ((c & e) === 0 || (c & a) !== 0) && (u[i] = Ay(c, l)) : o <= l && (t.expiredLanes |= c), n &= ~c;
    }
    if (l = bt, e = tt, e = Nu(
      t,
      t === l ? e : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), a = t.callbackNode, e === 0 || t === l && (dt === 2 || dt === 9) || t.cancelPendingCommit !== null)
      return a !== null && a !== null && ci(a), t.callbackNode = null, t.callbackPriority = 0;
    if ((e & 3) === 0 || Na(t, e)) {
      if (l = e & -e, l === t.callbackPriority) return l;
      switch (a !== null && ci(a), oi(e)) {
        case 2:
        case 8:
          e = Zf;
          break;
        case 32:
          e = Du;
          break;
        case 268435456:
          e = Lf;
          break;
        default:
          e = Du;
      }
      return a = td.bind(null, t), e = ii(e, a), t.callbackPriority = l, t.callbackNode = e, l;
    }
    return a !== null && a !== null && ci(a), t.callbackPriority = 2, t.callbackNode = null, 2;
  }
  function td(t, l) {
    if (qt !== 0 && qt !== 5)
      return t.callbackNode = null, t.callbackPriority = 0, null;
    var e = t.callbackNode;
    if (On() && t.callbackNode !== e)
      return null;
    var a = tt;
    return a = Nu(
      t,
      t === bt ? a : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), a === 0 ? null : (Cr(t, a, l), Pr(t, il()), t.callbackNode != null && t.callbackNode === e ? td.bind(null, t) : null);
  }
  function ld(t, l) {
    if (On()) return null;
    Cr(t, l, !0);
  }
  function F0() {
    sm(function() {
      (st & 6) !== 0 ? ii(
        Xf,
        k0
      ) : Ir();
    });
  }
  function kc() {
    if (be === 0) {
      var t = sa;
      t === 0 && (t = xu, xu <<= 1, (xu & 261888) === 0 && (xu = 256)), be = t;
    }
    return be;
  }
  function ed(t) {
    return t == null || typeof t == "symbol" || typeof t == "boolean" ? null : typeof t == "function" ? t : Bu("" + t);
  }
  function ad(t, l) {
    var e = l.ownerDocument.createElement("input");
    return e.name = l.name, e.value = l.value, t.id && e.setAttribute("form", t.id), l.parentNode.insertBefore(e, l), t = new FormData(t), e.parentNode.removeChild(e), t;
  }
  function I0(t, l, e, a, u) {
    if (l === "submit" && e && e.stateNode === u) {
      var n = ed(
        (u[Pt] || null).action
      ), i = a.submitter;
      i && (l = (l = i[Pt] || null) ? ed(l.formAction) : i.getAttribute("formAction"), l !== null && (n = l, i = null));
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
                if (be !== 0) {
                  var o = i ? ad(u, i) : new FormData(u);
                  vc(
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
                typeof n == "function" && (c.preventDefault(), o = i ? ad(u, i) : new FormData(u), vc(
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
  for (var Fc = 0; Fc < ji.length; Fc++) {
    var Ic = ji[Fc], P0 = Ic.toLowerCase(), tm = Ic[0].toUpperCase() + Ic.slice(1);
    Dl(
      P0,
      "on" + tm
    );
  }
  Dl(js, "onAnimationEnd"), Dl(Hs, "onAnimationIteration"), Dl(Cs, "onAnimationStart"), Dl("dblclick", "onDoubleClick"), Dl("focusin", "onFocus"), Dl("focusout", "onBlur"), Dl(v0, "onTransitionRun"), Dl(g0, "onTransitionStart"), Dl(S0, "onTransitionCancel"), Dl(Bs, "onTransitionEnd"), We("onMouseEnter", ["mouseout", "mouseover"]), We("onMouseLeave", ["mouseout", "mouseover"]), We("onPointerEnter", ["pointerout", "pointerover"]), We("onPointerLeave", ["pointerout", "pointerover"]), De(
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
            } catch (A) {
              Lu(A);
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
            } catch (A) {
              Lu(A);
            }
            u.currentTarget = null, n = o;
          }
      }
    }
  }
  function P(t, l) {
    var e = l[ri];
    e === void 0 && (e = l[ri] = /* @__PURE__ */ new Set());
    var a = t + "__bubble";
    e.has(a) || (nd(l, t, 2, !1), e.add(a));
  }
  function Pc(t, l, e) {
    var a = 0;
    l && (a |= 4), nd(
      e,
      t,
      a,
      l
    );
  }
  var Un = "_reactListening" + Math.random().toString(36).slice(2);
  function tf(t) {
    if (!t[Un]) {
      t[Un] = !0, Ff.forEach(function(e) {
        e !== "selectionchange" && (lm.has(e) || Pc(e, !1, t), Pc(e, !0, t));
      });
      var l = t.nodeType === 9 ? t : t.ownerDocument;
      l === null || l[Un] || (l[Un] = !0, Pc("selectionchange", !1, l));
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
    ss(function() {
      var v = n, A = Si(e), O = [];
      t: {
        var g = qs.get(t);
        if (g !== void 0) {
          var b = Gu, q = t;
          switch (t) {
            case "keypress":
              if (Yu(e) === 0) break t;
            case "keydown":
            case "keyup":
              b = $y;
              break;
            case "focusin":
              q = "focus", b = _i;
              break;
            case "focusout":
              q = "blur", b = _i;
              break;
            case "beforeblur":
            case "afterblur":
              b = _i;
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
              b = ds;
              break;
            case "drag":
            case "dragend":
            case "dragenter":
            case "dragexit":
            case "dragleave":
            case "dragover":
            case "dragstart":
            case "drop":
              b = By;
              break;
            case "touchcancel":
            case "touchend":
            case "touchmove":
            case "touchstart":
              b = Fy;
              break;
            case js:
            case Hs:
            case Cs:
              b = Qy;
              break;
            case Bs:
              b = Py;
              break;
            case "scroll":
            case "scrollend":
              b = Hy;
              break;
            case "wheel":
              b = l0;
              break;
            case "copy":
            case "cut":
            case "paste":
              b = Xy;
              break;
            case "gotpointercapture":
            case "lostpointercapture":
            case "pointercancel":
            case "pointerdown":
            case "pointermove":
            case "pointerout":
            case "pointerover":
            case "pointerup":
              b = ms;
              break;
            case "toggle":
            case "beforetoggle":
              b = a0;
          }
          var K = (l & 4) !== 0, gt = !K && (t === "scroll" || t === "scrollend"), m = K ? g !== null ? g + "Capture" : null : g;
          K = [];
          for (var d = v, h; d !== null; ) {
            var E = d;
            if (h = E.stateNode, E = E.tag, E !== 5 && E !== 26 && E !== 27 || h === null || m === null || (E = Ba(d, m), E != null && K.push(
              hu(d, E, h)
            )), gt) break;
            d = d.return;
          }
          0 < K.length && (g = new b(
            g,
            q,
            null,
            e,
            A
          ), O.push({ event: g, listeners: K }));
        }
      }
      if ((l & 7) === 0) {
        t: {
          if (g = t === "mouseover" || t === "pointerover", b = t === "mouseout" || t === "pointerout", g && e !== gi && (q = e.relatedTarget || e.fromElement) && (Je(q) || q[Ke]))
            break t;
          if ((b || g) && (g = A.window === A ? A : (g = A.ownerDocument) ? g.defaultView || g.parentWindow : window, b ? (q = e.relatedTarget || e.toElement, b = v, q = q ? Je(q) : null, q !== null && (gt = H(q), K = q.tag, q !== gt || K !== 5 && K !== 27 && K !== 6) && (q = null)) : (b = null, q = v), b !== q)) {
            if (K = ds, E = "onMouseLeave", m = "onMouseEnter", d = "mouse", (t === "pointerout" || t === "pointerover") && (K = ms, E = "onPointerLeave", m = "onPointerEnter", d = "pointer"), gt = b == null ? g : Ca(b), h = q == null ? g : Ca(q), g = new K(
              E,
              d + "leave",
              b,
              e,
              A
            ), g.target = gt, g.relatedTarget = h, E = null, Je(A) === v && (K = new K(
              m,
              d + "enter",
              q,
              e,
              A
            ), K.target = h, K.relatedTarget = gt, E = K), gt = E, b && q)
              l: {
                for (K = em, m = b, d = q, h = 0, E = m; E; E = K(E))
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
            b !== null && id(
              O,
              g,
              b,
              K,
              !1
            ), q !== null && gt !== null && id(
              O,
              gt,
              q,
              K,
              !0
            );
          }
        }
        t: {
          if (g = v ? Ca(v) : window, b = g.nodeName && g.nodeName.toLowerCase(), b === "select" || b === "input" && g.type === "file")
            var ct = zs;
          else if (ps(g))
            if (As)
              ct = y0;
            else {
              ct = r0;
              var Q = o0;
            }
          else
            b = g.nodeName, !b || b.toLowerCase() !== "input" || g.type !== "checkbox" && g.type !== "radio" ? v && vi(v.elementType) && (ct = zs) : ct = d0;
          if (ct && (ct = ct(t, v))) {
            Ts(
              O,
              ct,
              e,
              A
            );
            break t;
          }
          Q && Q(t, g, v), t === "focusout" && v && g.type === "number" && v.memoizedProps.value != null && hi(g, "number", g.value);
        }
        switch (Q = v ? Ca(v) : window, t) {
          case "focusin":
            (ps(Q) || Q.contentEditable === "true") && (la = Q, Ui = v, Va = null);
            break;
          case "focusout":
            Va = Ui = la = null;
            break;
          case "mousedown":
            Ri = !0;
            break;
          case "contextmenu":
          case "mouseup":
          case "dragend":
            Ri = !1, Rs(O, e, A);
            break;
          case "selectionchange":
            if (h0) break;
          case "keydown":
          case "keyup":
            Rs(O, e, A);
        }
        var k;
        if (Mi)
          t: {
            switch (t) {
              case "compositionstart":
                var lt = "onCompositionStart";
                break t;
              case "compositionend":
                lt = "onCompositionEnd";
                break t;
              case "compositionupdate":
                lt = "onCompositionUpdate";
                break t;
            }
            lt = void 0;
          }
        else
          ta ? Ss(t, e) && (lt = "onCompositionEnd") : t === "keydown" && e.keyCode === 229 && (lt = "onCompositionStart");
        lt && (hs && e.locale !== "ko" && (ta || lt !== "onCompositionStart" ? lt === "onCompositionEnd" && ta && (k = os()) : (ae = A, Ti = "value" in ae ? ae.value : ae.textContent, ta = !0)), Q = Rn(v, lt), 0 < Q.length && (lt = new ys(
          lt,
          t,
          null,
          e,
          A
        ), O.push({ event: lt, listeners: Q }), k ? lt.data = k : (k = bs(e), k !== null && (lt.data = k)))), (k = n0 ? i0(t, e) : c0(t, e)) && (lt = Rn(v, "onBeforeInput"), 0 < lt.length && (Q = new ys(
          "onBeforeInput",
          "beforeinput",
          null,
          e,
          A
        ), O.push({
          event: Q,
          listeners: lt
        }), Q.data = k)), I0(
          O,
          t,
          v,
          e,
          A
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
  function Rn(t, l) {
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
  function vt(t, l, e, a, u, n) {
    switch (e) {
      case "children":
        typeof a == "string" ? l === "body" || l === "textarea" && a === "" || Fe(t, a) : (typeof a == "number" || typeof a == "bigint") && l !== "body" && Fe(t, "" + a);
        break;
      case "className":
        Hu(t, "class", a);
        break;
      case "tabIndex":
        Hu(t, "tabindex", a);
        break;
      case "dir":
      case "role":
      case "viewBox":
      case "width":
      case "height":
        Hu(t, e, a);
        break;
      case "style":
        cs(t, a, n);
        break;
      case "data":
        if (l !== "object") {
          Hu(t, "data", a);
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
        a = Bu("" + a), t.setAttribute(e, a);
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
        a = Bu("" + a), t.setAttribute(e, a);
        break;
      case "onClick":
        a != null && (t.onclick = ql);
        break;
      case "onScroll":
        a != null && P("scroll", t);
        break;
      case "onScrollEnd":
        a != null && P("scrollend", t);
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
        e = Bu("" + a), t.setAttributeNS(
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
        P("beforetoggle", t), P("toggle", t), ju(t, "popover", a);
        break;
      case "xlinkActuate":
        Bl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:actuate",
          a
        );
        break;
      case "xlinkArcrole":
        Bl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:arcrole",
          a
        );
        break;
      case "xlinkRole":
        Bl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:role",
          a
        );
        break;
      case "xlinkShow":
        Bl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:show",
          a
        );
        break;
      case "xlinkTitle":
        Bl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:title",
          a
        );
        break;
      case "xlinkType":
        Bl(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:type",
          a
        );
        break;
      case "xmlBase":
        Bl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:base",
          a
        );
        break;
      case "xmlLang":
        Bl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:lang",
          a
        );
        break;
      case "xmlSpace":
        Bl(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:space",
          a
        );
        break;
      case "is":
        ju(t, "is", a);
        break;
      case "innerText":
      case "textContent":
        break;
      default:
        (!(2 < e.length) || e[0] !== "o" && e[0] !== "O" || e[1] !== "n" && e[1] !== "N") && (e = Ny.get(e) || e, ju(t, e, a));
    }
  }
  function ef(t, l, e, a, u, n) {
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
        typeof a == "string" ? Fe(t, a) : (typeof a == "number" || typeof a == "bigint") && Fe(t, "" + a);
        break;
      case "onScroll":
        a != null && P("scroll", t);
        break;
      case "onScrollEnd":
        a != null && P("scrollend", t);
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
        if (!If.hasOwnProperty(e))
          t: {
            if (e[0] === "o" && e[1] === "n" && (u = e.endsWith("Capture"), l = e.slice(2, u ? e.length - 7 : void 0), n = t[Pt] || null, n = n != null ? n[e] : null, typeof n == "function" && t.removeEventListener(l, n, u), typeof a == "function")) {
              typeof n != "function" && n !== null && (e in t ? t[e] = null : t.hasAttribute(e) && t.removeAttribute(e)), t.addEventListener(l, a, u);
              break t;
            }
            e in t ? t[e] = a : a === !0 ? t.setAttribute(e, "") : ju(t, e, a);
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
        P("error", t), P("load", t);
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
        P("invalid", t);
        var c = n = i = u = null, o = null, v = null;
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
                  o = A;
                  break;
                case "defaultChecked":
                  v = A;
                  break;
                case "value":
                  n = A;
                  break;
                case "defaultValue":
                  c = A;
                  break;
                case "children":
                case "dangerouslySetInnerHTML":
                  if (A != null)
                    throw Error(s(137, l));
                  break;
                default:
                  vt(t, l, a, A, e, null);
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
        P("invalid", t), a = i = n = null;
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
        P("invalid", t), n = u = a = null;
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
        ns(t, a, u, n);
        return;
      case "option":
        for (o in e)
          e.hasOwnProperty(o) && (a = e[o], a != null) && (o === "selected" ? t.selected = a && typeof a != "function" && typeof a != "symbol" : vt(t, l, o, a, e, null));
        return;
      case "dialog":
        P("beforetoggle", t), P("toggle", t), P("cancel", t), P("close", t);
        break;
      case "iframe":
      case "object":
        P("load", t);
        break;
      case "video":
      case "audio":
        for (a = 0; a < mu.length; a++)
          P(mu[a], t);
        break;
      case "image":
        P("error", t), P("load", t);
        break;
      case "details":
        P("toggle", t);
        break;
      case "embed":
      case "source":
      case "link":
        P("error", t), P("load", t);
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
                vt(t, l, v, a, e, null);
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
    for (c in e)
      e.hasOwnProperty(c) && (a = e[c], a != null && vt(t, l, c, a, e, null));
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
        var u = null, n = null, i = null, c = null, o = null, v = null, A = null;
        for (b in e) {
          var O = e[b];
          if (e.hasOwnProperty(b) && O != null)
            switch (b) {
              case "checked":
                break;
              case "value":
                break;
              case "defaultValue":
                o = O;
              default:
                a.hasOwnProperty(b) || vt(t, l, b, null, a, O);
            }
        }
        for (var g in a) {
          var b = a[g];
          if (O = e[g], a.hasOwnProperty(g) && (b != null || O != null))
            switch (g) {
              case "type":
                n = b;
                break;
              case "name":
                u = b;
                break;
              case "checked":
                v = b;
                break;
              case "defaultChecked":
                A = b;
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
                b !== O && vt(
                  t,
                  l,
                  g,
                  b,
                  a,
                  O
                );
            }
        }
        mi(
          t,
          i,
          c,
          o,
          v,
          A,
          n,
          u
        );
        return;
      case "select":
        b = i = c = g = null;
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
                g = n;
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
        l = c, e = i, a = b, g != null ? ke(t, !!e, g, !1) : !!a != !!e && (l != null ? ke(t, !!e, l, !0) : ke(t, !!e, e ? [] : "", !1));
        return;
      case "textarea":
        b = g = null;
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
                g = u;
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
        us(t, g, b);
        return;
      case "option":
        for (var q in e)
          g = e[q], e.hasOwnProperty(q) && g != null && !a.hasOwnProperty(q) && (q === "selected" ? t.selected = !1 : vt(
            t,
            l,
            q,
            null,
            a,
            g
          ));
        for (o in a)
          g = a[o], b = e[o], a.hasOwnProperty(o) && g !== b && (g != null || b != null) && (o === "selected" ? t.selected = g && typeof g != "function" && typeof g != "symbol" : vt(
            t,
            l,
            o,
            g,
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
        for (var K in e)
          g = e[K], e.hasOwnProperty(K) && g != null && !a.hasOwnProperty(K) && vt(t, l, K, null, a, g);
        for (v in a)
          if (g = a[v], b = e[v], a.hasOwnProperty(v) && g !== b && (g != null || b != null))
            switch (v) {
              case "children":
              case "dangerouslySetInnerHTML":
                if (g != null)
                  throw Error(s(137, l));
                break;
              default:
                vt(
                  t,
                  l,
                  v,
                  g,
                  a,
                  b
                );
            }
        return;
      default:
        if (vi(l)) {
          for (var gt in e)
            g = e[gt], e.hasOwnProperty(gt) && g !== void 0 && !a.hasOwnProperty(gt) && ef(
              t,
              l,
              gt,
              void 0,
              a,
              g
            );
          for (A in a)
            g = a[A], b = e[A], !a.hasOwnProperty(A) || g === b || g === void 0 && b === void 0 || ef(
              t,
              l,
              A,
              g,
              a,
              b
            );
          return;
        }
    }
    for (var m in e)
      g = e[m], e.hasOwnProperty(m) && g != null && !a.hasOwnProperty(m) && vt(t, l, m, null, a, g);
    for (O in a)
      g = a[O], b = e[O], !a.hasOwnProperty(O) || g === b || g == null && b == null || vt(t, l, O, g, a, b);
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
            var A = o.transferSize, O = o.initiatorType;
            A && sd(O) && (o = o.responseEnd, i += A * (o < c ? 1 : (c - v) / (o - v)));
          }
          if (--a, l += 8 * (n + i) / (u.duration / 1e3), t++, 10 < t) break;
        }
      }
      if (0 < t) return l / t / 1e6;
    }
    return navigator.connection && (t = navigator.connection.downlink, typeof t == "number") ? t : 5;
  }
  var af = null, uf = null;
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
  function nf(t, l) {
    return t === "textarea" || t === "noscript" || typeof l.children == "string" || typeof l.children == "number" || typeof l.children == "bigint" || typeof l.dangerouslySetInnerHTML == "object" && l.dangerouslySetInnerHTML !== null && l.dangerouslySetInnerHTML.__html != null;
  }
  var cf = null;
  function cm() {
    var t = window.event;
    return t && t.type === "popstate" ? t === cf ? !1 : (cf = t, !0) : (cf = null, !1);
  }
  var dd = typeof setTimeout == "function" ? setTimeout : void 0, fm = typeof clearTimeout == "function" ? clearTimeout : void 0, yd = typeof Promise == "function" ? Promise : void 0, sm = typeof queueMicrotask == "function" ? queueMicrotask : typeof yd < "u" ? function(t) {
    return yd.resolve(null).then(t).catch(om);
  } : dd;
  function om(t) {
    setTimeout(function() {
      throw t;
    });
  }
  function pe(t) {
    return t === "head";
  }
  function md(t, l) {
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
  function vd(t, l) {
    for (; t.nodeType !== 8; )
      if ((t.nodeType !== 1 || t.nodeName !== "INPUT" || t.type !== "hidden") && !l || (t = El(t.nextSibling), t === null)) return null;
    return t;
  }
  function sf(t) {
    return t.data === "$?" || t.data === "$~";
  }
  function of(t) {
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
  function gd(t) {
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
    di(t);
  }
  var Ml = /* @__PURE__ */ new Map(), pd = /* @__PURE__ */ new Set();
  function jn(t) {
    return typeof t.getRootNode == "function" ? t.getRootNode() : t.nodeType === 9 ? t : t.ownerDocument;
  }
  var Pl = z.d;
  z.d = {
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
    var t = Pl.f(), l = _n();
    return t || l;
  }
  function hm(t) {
    var l = we(t);
    l !== null && l.tag === 5 && l.type === "form" ? qo(l) : Pl.r(t);
  }
  var Ea = typeof document > "u" ? null : document;
  function Td(t, l, e) {
    var a = Ea;
    if (a && typeof l == "string" && l) {
      var u = Sl(l);
      u = 'link[rel="' + t + '"][href="' + u + '"]', typeof e == "string" && (u += '[crossorigin="' + e + '"]'), pd.has(u) || (pd.add(u), t = { rel: t, crossOrigin: e, href: l }, a.querySelector(u) === null && (l = a.createElement("link"), wt(l, "link", t), Gt(l), a.head.appendChild(l)));
    }
  }
  function vm(t) {
    Pl.D(t), Td("dns-prefetch", t, null);
  }
  function gm(t, l) {
    Pl.C(t, l), Td("preconnect", t, l);
  }
  function Sm(t, l, e) {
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
      Ml.has(n) || (t = j(
        {
          rel: "preload",
          href: l === "image" && e && e.imageSrcSet ? void 0 : t,
          as: l
        },
        e
      ), Ml.set(n, t), a.querySelector(u) !== null || l === "style" && a.querySelector(gu(n)) || l === "script" && a.querySelector(Su(n)) || (l = a.createElement("link"), wt(l, "link", t), Gt(l), a.head.appendChild(l)));
    }
  }
  function bm(t, l) {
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
      if (!Ml.has(n) && (t = j({ rel: "modulepreload", href: t }, l), Ml.set(n, t), e.querySelector(u) === null)) {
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
        a = e.createElement("link"), wt(a, "link", t), Gt(a), e.head.appendChild(a);
      }
    }
  }
  function pm(t, l, e) {
    Pl.S(t, l, e);
    var a = Ea;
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
          t = j(
            { rel: "stylesheet", href: t, "data-precedence": l },
            e
          ), (e = Ml.get(n)) && df(t, e);
          var o = i = a.createElement("link");
          Gt(o), wt(o, "link", t), o._p = new Promise(function(v, A) {
            o.onload = v, o.onerror = A;
          }), o.addEventListener("load", function() {
            c.loading |= 1;
          }), o.addEventListener("error", function() {
            c.loading |= 2;
          }), c.loading |= 4, Hn(i, l, a);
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
    Pl.X(t, l);
    var e = Ea;
    if (e && t) {
      var a = $e(e).hoistableScripts, u = Oa(t), n = a.get(u);
      n || (n = e.querySelector(Su(u)), n || (t = j({ src: t, async: !0 }, l), (l = Ml.get(u)) && yf(t, l), n = e.createElement("script"), Gt(n), wt(n, "link", t), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function zm(t, l) {
    Pl.M(t, l);
    var e = Ea;
    if (e && t) {
      var a = $e(e).hoistableScripts, u = Oa(t), n = a.get(u);
      n || (n = e.querySelector(Su(u)), n || (t = j({ src: t, async: !0, type: "module" }, l), (l = Ml.get(u)) && yf(t, l), n = e.createElement("script"), Gt(n), wt(n, "link", t), e.head.appendChild(n)), n = {
        type: "script",
        instance: n,
        count: 1,
        state: null
      }, a.set(u, n));
    }
  }
  function zd(t, l, e, a) {
    var u = (u = F.current) ? jn(u) : null;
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
          )) && !n._p && (i.instance = n, i.state.loading = 5), Ml.has(t) || (e = {
            rel: "preload",
            as: "style",
            href: e.href,
            crossOrigin: e.crossOrigin,
            integrity: e.integrity,
            media: e.media,
            hrefLang: e.hrefLang,
            referrerPolicy: e.referrerPolicy
          }, Ml.set(t, e), n || Am(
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
    return 'href="' + Sl(t) + '"';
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
    }), wt(l, "link", e), Gt(l), t.head.appendChild(l));
  }
  function Oa(t) {
    return '[src="' + Sl(t) + '"]';
  }
  function Su(t) {
    return "script[async]" + t;
  }
  function _d(t, l, e) {
    if (l.count++, l.instance === null)
      switch (l.type) {
        case "style":
          var a = t.querySelector(
            'style[data-href~="' + Sl(e.href) + '"]'
          );
          if (a)
            return l.instance = a, Gt(a), a;
          var u = j({}, e, {
            "data-href": e.href,
            "data-precedence": e.precedence,
            href: null,
            precedence: null
          });
          return a = (t.ownerDocument || t).createElement(
            "style"
          ), Gt(a), wt(a, "style", u), Hn(a, e.precedence, t), l.instance = a;
        case "stylesheet":
          u = Ma(e.href);
          var n = t.querySelector(
            gu(u)
          );
          if (n)
            return l.state.loading |= 4, l.instance = n, Gt(n), n;
          a = Ad(e), (u = Ml.get(u)) && df(a, u), n = (t.ownerDocument || t).createElement("link"), Gt(n);
          var i = n;
          return i._p = new Promise(function(c, o) {
            i.onload = c, i.onerror = o;
          }), wt(n, "link", a), l.state.loading |= 4, Hn(n, e.precedence, t), l.instance = n;
        case "script":
          return n = Oa(e.src), (u = t.querySelector(
            Su(n)
          )) ? (l.instance = u, Gt(u), u) : (a = e, (u = Ml.get(n)) && (a = j({}, e), yf(a, u)), t = t.ownerDocument || t, u = t.createElement("script"), Gt(u), wt(u, "link", a), t.head.appendChild(u), l.instance = u);
        case "void":
          return null;
        default:
          throw Error(s(443, l.type));
      }
    else
      l.type === "stylesheet" && (l.state.loading & 4) === 0 && (a = l.instance, l.state.loading |= 4, Hn(a, e.precedence, t));
    return l.instance;
  }
  function Hn(t, l, e) {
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
  function yf(t, l) {
    t.crossOrigin == null && (t.crossOrigin = l.crossOrigin), t.referrerPolicy == null && (t.referrerPolicy = l.referrerPolicy), t.integrity == null && (t.integrity = l.integrity);
  }
  var Cn = null;
  function Ed(t, l, e) {
    if (Cn === null) {
      var a = /* @__PURE__ */ new Map(), u = Cn = /* @__PURE__ */ new Map();
      u.set(e, a);
    } else
      u = Cn, a = u.get(e), a || (a = /* @__PURE__ */ new Map(), u.set(e, a));
    if (a.has(t)) return a;
    for (a.set(t, null), e = e.getElementsByTagName(t), u = 0; u < e.length; u++) {
      var n = e[u];
      if (!(n[Ha] || n[Lt] || t === "link" && n.getAttribute("rel") === "stylesheet") && n.namespaceURI !== "http://www.w3.org/2000/svg") {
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
        var u = Ma(a.href), n = l.querySelector(
          gu(u)
        );
        if (n) {
          l = n._p, l !== null && typeof l == "object" && typeof l.then == "function" && (t.count++, t = Bn.bind(t), l.then(t, t)), e.state.loading |= 4, e.instance = n, Gt(n);
          return;
        }
        n = l.ownerDocument || l, a = Ad(a), (u = Ml.get(u)) && df(a, u), n = n.createElement("link"), Gt(n);
        var i = n;
        i._p = new Promise(function(c, o) {
          i.onload = c, i.onerror = o;
        }), wt(n, "link", a), e.instance = n;
      }
      t.stylesheets === null && (t.stylesheets = /* @__PURE__ */ new Map()), t.stylesheets.set(e, l), (l = e.state.preload) && (e.state.loading & 3) === 0 && (t.count++, e = Bn.bind(t), l.addEventListener("load", e), l.addEventListener("error", e));
    }
  }
  var mf = 0;
  function Mm(t, l) {
    return t.stylesheets && t.count === 0 && Yn(t, t.stylesheets), 0 < t.count || 0 < t.imgCount ? function(e) {
      var a = setTimeout(function() {
        if (t.stylesheets && Yn(t, t.stylesheets), t.unsuspend) {
          var n = t.unsuspend;
          t.unsuspend = null, n();
        }
      }, 6e4 + l);
      0 < t.imgBytes && mf === 0 && (mf = 62500 * im());
      var u = setTimeout(
        function() {
          if (t.waitingForImages = !1, t.count === 0 && (t.stylesheets && Yn(t, t.stylesheets), t.unsuspend)) {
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
  function Bn() {
    if (this.count--, this.count === 0 && (this.imgCount === 0 || !this.waitingForImages)) {
      if (this.stylesheets) Yn(this, this.stylesheets);
      else if (this.unsuspend) {
        var t = this.unsuspend;
        this.unsuspend = null, t();
      }
    }
  }
  var qn = null;
  function Yn(t, l) {
    t.stylesheets = null, t.unsuspend !== null && (t.count++, qn = /* @__PURE__ */ new Map(), l.forEach(Om, t), qn = null, Bn.call(t));
  }
  function Om(t, l) {
    if (!(l.state.loading & 4)) {
      var e = qn.get(t);
      if (e) var a = e.get(null);
      else {
        e = /* @__PURE__ */ new Map(), qn.set(t, e);
        for (var u = t.querySelectorAll(
          "link[data-precedence],style[data-precedence]"
        ), n = 0; n < u.length; n++) {
          var i = u[n];
          (i.nodeName === "LINK" || i.getAttribute("media") !== "not all") && (e.set(i.dataset.precedence, i), a = i);
        }
        a && e.set(null, a);
      }
      u = l.instance, i = u.getAttribute("data-precedence"), n = e.get(i) || a, n === a && e.set(null, u), e.set(i, u), this.count++, a = Bn.bind(this), u.addEventListener("load", a), u.addEventListener("error", a), n ? n.parentNode.insertBefore(u, n.nextSibling) : (t = t.nodeType === 9 ? t.head : t, t.insertBefore(u, t.firstChild)), l.state.loading |= 4;
    }
  }
  var bu = {
    $$typeof: ut,
    Provider: null,
    Consumer: null,
    _currentValue: R,
    _currentValue2: R,
    _threadCount: 0
  };
  function Dm(t, l, e, a, u, n, i, c, o) {
    this.tag = 1, this.containerInfo = t, this.pingCache = this.current = this.pendingChildren = null, this.timeoutHandle = -1, this.callbackNode = this.next = this.pendingContext = this.context = this.cancelPendingCommit = null, this.callbackPriority = 0, this.expirationTimes = fi(-1), this.entangledLanes = this.shellSuspendCounter = this.errorRecoveryDisabledLanes = this.expiredLanes = this.warmLanes = this.pingedLanes = this.suspendedLanes = this.pendingLanes = 0, this.entanglements = fi(0), this.hiddenUpdates = fi(null), this.identifierPrefix = a, this.onUncaughtError = u, this.onCaughtError = n, this.onRecoverableError = i, this.pooledCache = null, this.pooledCacheLanes = 0, this.formState = o, this.incompleteTransitions = /* @__PURE__ */ new Map();
  }
  function Dd(t, l, e, a, u, n, i, c, o, v, A, O) {
    return t = new Dm(
      t,
      l,
      e,
      i,
      o,
      v,
      A,
      O,
      c
    ), l = 1, n === !0 && (l |= 24), n = ol(3, null, null, l), t.current = n, n.stateNode = t, l = Ji(), l.refCount++, t.pooledCache = l, l.refCount++, n.memoizedState = {
      element: a,
      isDehydrated: e,
      cache: l
    }, ki(n), t;
  }
  function xd(t) {
    return t ? (t = ua, t) : ua;
  }
  function Ud(t, l, e, a, u, n) {
    u = xd(u), a.context === null ? a.context = u : a.pendingContext = u, a = se(l), a.payload = { element: e }, n = n === void 0 ? null : n, n !== null && (a.callback = n), e = oe(t, a, l), e !== null && (nl(e, t, l), Fa(e, t, l));
  }
  function Rd(t, l) {
    if (t = t.memoizedState, t !== null && t.dehydrated !== null) {
      var e = t.retryLane;
      t.retryLane = e !== 0 && e < l ? e : l;
    }
  }
  function hf(t, l) {
    Rd(t, l), (t = t.alternate) && Rd(t, l);
  }
  function Nd(t) {
    if (t.tag === 13 || t.tag === 31) {
      var l = Ne(t, 67108864);
      l !== null && nl(l, t, 67108864), hf(t, 67108864);
    }
  }
  function jd(t) {
    if (t.tag === 13 || t.tag === 31) {
      var l = hl();
      l = si(l);
      var e = Ne(t, l);
      e !== null && nl(e, t, l), hf(t, l);
    }
  }
  var Qn = !0;
  function xm(t, l, e, a) {
    var u = _.T;
    _.T = null;
    var n = z.p;
    try {
      z.p = 2, vf(t, l, e, a);
    } finally {
      z.p = n, _.T = u;
    }
  }
  function Um(t, l, e, a) {
    var u = _.T;
    _.T = null;
    var n = z.p;
    try {
      z.p = 8, vf(t, l, e, a);
    } finally {
      z.p = n, _.T = u;
    }
  }
  function vf(t, l, e, a) {
    if (Qn) {
      var u = gf(a);
      if (u === null)
        lf(
          t,
          l,
          a,
          Gn,
          e
        ), Cd(t, a);
      else if (Nm(
        u,
        t,
        l,
        e,
        a
      ))
        a.stopPropagation();
      else if (Cd(t, a), l & 4 && -1 < Rm.indexOf(t)) {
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
                      var o = 1 << 31 - fl(i);
                      c.entanglements[1] |= o, i &= ~o;
                    }
                    Hl(n), (st & 6) === 0 && (zn = il() + 500, yu(0));
                  }
                }
                break;
              case 31:
              case 13:
                c = Ne(n, 2), c !== null && nl(c, n, 2), _n(), hf(n, 2);
            }
          if (n = gf(a), n === null && lf(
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
    return t = Si(t), Sf(t);
  }
  var Gn = null;
  function Sf(t) {
    if (Gn = null, t = Je(t), t !== null) {
      var l = H(t);
      if (l === null) t = null;
      else {
        var e = l.tag;
        if (e === 13) {
          if (t = Y(l), t !== null) return t;
          t = null;
        } else if (e === 31) {
          if (t = D(l), t !== null) return t;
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
          case Xf:
            return 2;
          case Zf:
            return 8;
          case Du:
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
  var bf = !1, Te = null, ze = null, Ae = null, pu = /* @__PURE__ */ new Map(), Tu = /* @__PURE__ */ new Map(), _e = [], Rm = "mousedown mouseup touchcancel touchend touchstart auxclick dblclick pointercancel pointerdown pointerup dragend dragstart drop compositionend compositionstart keydown keypress keyup input textInput copy cut paste click change contextmenu reset".split(
    " "
  );
  function Cd(t, l) {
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
    }, l !== null && (l = we(l), l !== null && Nd(l)), t) : (t.eventSystemFlags |= a, l = t.targetContainers, u !== null && l.indexOf(u) === -1 && l.push(u), t);
  }
  function Nm(t, l, e, a, u) {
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
  function Bd(t) {
    var l = Je(t.target);
    if (l !== null) {
      var e = H(l);
      if (e !== null) {
        if (l = e.tag, l === 13) {
          if (l = Y(e), l !== null) {
            t.blockedOn = l, Wf(t.priority, function() {
              jd(e);
            });
            return;
          }
        } else if (l === 31) {
          if (l = D(e), l !== null) {
            t.blockedOn = l, Wf(t.priority, function() {
              jd(e);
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
  function Xn(t) {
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
        return l = we(e), l !== null && Nd(l), t.blockedOn = e, !1;
      l.shift();
    }
    return !0;
  }
  function qd(t, l, e) {
    Xn(t) && e.delete(l);
  }
  function jm() {
    bf = !1, Te !== null && Xn(Te) && (Te = null), ze !== null && Xn(ze) && (ze = null), Ae !== null && Xn(Ae) && (Ae = null), pu.forEach(qd), Tu.forEach(qd);
  }
  function Zn(t, l) {
    t.blockedOn === l && (t.blockedOn = null, bf || (bf = !0, f.unstable_scheduleCallback(
      f.unstable_NormalPriority,
      jm
    )));
  }
  var Ln = null;
  function Yd(t) {
    Ln !== t && (Ln = t, f.unstable_scheduleCallback(
      f.unstable_NormalPriority,
      function() {
        Ln === t && (Ln = null);
        for (var l = 0; l < t.length; l += 3) {
          var e = t[l], a = t[l + 1], u = t[l + 2];
          if (typeof a != "function") {
            if (Sf(a || e) === null)
              continue;
            break;
          }
          var n = we(e);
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
  function Da(t) {
    function l(o) {
      return Zn(o, t);
    }
    Te !== null && Zn(Te, t), ze !== null && Zn(ze, t), Ae !== null && Zn(Ae, t), pu.forEach(l), Tu.forEach(l);
    for (var e = 0; e < _e.length; e++) {
      var a = _e[e];
      a.blockedOn === t && (a.blockedOn = null);
    }
    for (; 0 < _e.length && (e = _e[0], e.blockedOn === null); )
      Bd(e), e.blockedOn === null && _e.shift();
    if (e = (t.ownerDocument || t).$$reactFormReplay, e != null)
      for (a = 0; a < e.length; a += 3) {
        var u = e[a], n = e[a + 1], i = u[Pt] || null;
        if (typeof n == "function")
          i || Yd(e);
        else if (i) {
          var c = null;
          if (n && n.hasAttribute("formAction")) {
            if (u = n, i = n[Pt] || null)
              c = i.formAction;
            else if (Sf(u) !== null) continue;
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
  function pf(t) {
    this._internalRoot = t;
  }
  Vn.prototype.render = pf.prototype.render = function(t) {
    var l = this._internalRoot;
    if (l === null) throw Error(s(409));
    var e = l.current, a = hl();
    Ud(e, a, t, l, null, null);
  }, Vn.prototype.unmount = pf.prototype.unmount = function() {
    var t = this._internalRoot;
    if (t !== null) {
      this._internalRoot = null;
      var l = t.containerInfo;
      Ud(t.current, 2, null, t, null, null), _n(), l[Ke] = null;
    }
  };
  function Vn(t) {
    this._internalRoot = t;
  }
  Vn.prototype.unstable_scheduleHydration = function(t) {
    if (t) {
      var l = $f();
      t = { blockedOn: null, target: t, priority: l };
      for (var e = 0; e < _e.length && l !== 0 && l < _e[e].priority; e++) ;
      _e.splice(e, 0, t), e === 0 && Bd(t);
    }
  };
  var Gd = r.version;
  if (Gd !== "19.2.9")
    throw Error(
      s(
        527,
        Gd,
        "19.2.9"
      )
    );
  z.findDOMNode = function(t) {
    var l = t._reactInternals;
    if (l === void 0)
      throw typeof t.render == "function" ? Error(s(188)) : (t = Object.keys(t).join(","), Error(s(268, t)));
    return t = T(l), t = t !== null ? G(t) : null, t = t === null ? null : t.stateNode, t;
  };
  var Hm = {
    bundleType: 0,
    version: "19.2.9",
    rendererPackageName: "react-dom",
    currentDispatcherRef: _,
    reconcilerVersion: "19.2.9"
  };
  if (typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ < "u") {
    var Kn = __REACT_DEVTOOLS_GLOBAL_HOOK__;
    if (!Kn.isDisabled && Kn.supportsFiber)
      try {
        Ra = Kn.inject(
          Hm
        ), cl = Kn;
      } catch {
      }
  }
  return _u.createRoot = function(t, l) {
    if (!S(t)) throw Error(s(299));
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
    ), t[Ke] = l.current, tf(t), new pf(l);
  }, _u.hydrateRoot = function(t, l, e) {
    if (!S(t)) throw Error(s(299));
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
    ), l.context = xd(null), e = l.current, a = hl(), a = si(a), u = se(a), u.callback = null, oe(e, u, a), e = a, l.current.lanes = e, ja(l, e), Hl(l), t[Ke] = l.current, tf(t), new Vn(l);
  }, _u.version = "19.2.9", _u;
}
var kd;
function Km() {
  if (kd) return Af.exports;
  kd = 1;
  function f() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(f);
      } catch (r) {
        console.error(r);
      }
  }
  return f(), Af.exports = Vm(), Af.exports;
}
var Jm = Km();
function Bf(f) {
  return String(f ?? "").trim().replace(/\s+/g, "\\ ");
}
function cy(f) {
  return `(${Array.from(f || []).map(Bf).filter(Boolean).join(",")})`;
}
function wm(f = {}) {
  const p = [`in:${String(f.entity || "devices").trim() || "devices"}`], s = String(f.search || "").trim(), S = String(f.searchField || "").trim();
  s && S && p.push(`${S}:%${Bf(s)}%`), Fd(p, f.include, ""), Fd(p, f.exclude, "!");
  for (const Y of Array.from(f.where || [])) {
    const D = String(Y || "").trim();
    D && p.push(D);
  }
  const H = Number(f.limit);
  return Number.isInteger(H) && H > 0 && p.push(`limit:${H}`), p.join(" ");
}
function $m(f) {
  const r = f?.srql || {}, p = typeof r.query == "function" ? r.query.bind(r) : () => "", s = typeof r.update == "function" ? r.update.bind(r) : null, S = typeof f?.setSrqlQuery == "function" ? f.setSrqlQuery.bind(f) : null, H = (x, T = {}) => {
    s && s(x, T), S && r.update !== f?.setSrqlQuery && S(x, T);
  }, Y = typeof r.page == "function" ? r.page.bind(r) : null;
  return {
    query: p,
    update: H,
    updateQuery: H,
    setQuery: H,
    page: (x, T) => {
      const G = String(x || "").trim(), j = String(T || "").trim();
      if (!G || !j)
        throw new Error("dashboard frame page requires frame id and cursor");
      Y && Y(G, j);
    },
    escapeValue: Bf,
    list: cy,
    build: wm
  };
}
function Fd(f, r, p) {
  const s = Object.keys(r || {}).filter((S) => String(S || "").trim()).sort();
  for (const S of s) {
    const H = Array.from(r[S] || []).filter(Boolean);
    H.length > 0 && f.push(`${p}${String(S).trim()}:${cy(H)}`);
  }
}
function Of(f) {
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
  ], p = f.payload;
  return p != null ? typeof p == "string" ? r.push(`s:${p.length}`) : typeof p.byteLength == "number" && r.push(`b:${p.byteLength}`) : typeof f.payload_base64 == "string" && r.push(`p64:${f.payload_base64.length}`), r.join("|");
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
    const p = atob(r), s = new Uint8Array(p.length);
    for (let S = 0; S < p.length; S += 1)
      s[S] = p.charCodeAt(S);
    return s;
  }
  if (typeof Buffer < "u")
    return new Uint8Array(Buffer.from(r, "base64"));
  throw new Error("base64 decoding is unavailable in this runtime");
}
let Df = null;
async function Fm() {
  return Df || (Df = Pm()), Df;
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
  } catch (p) {
    const s = new Error(
      "ServiceRadar dashboard SDK could not load apache-arrow. Install apache-arrow as a dependency of your dashboard package, or call setArrowDecoder() to provide a custom decoder."
    );
    throw s.cause = p, s;
  }
  return (p) => {
    const s = r.tableFromIPC(p);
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
  const r = f.numRows, p = new Array(r), S = (f.schema?.fields || []).map((H) => H?.name).filter(Boolean);
  for (let H = 0; H < r; H += 1) {
    const Y = f.get ? f.get(H) : null;
    if (!Y) {
      p[H] = {};
      continue;
    }
    if (typeof Y.toJSON == "function") {
      p[H] = Y.toJSON();
      continue;
    }
    const D = {};
    for (const x of S) D[x] = Y[x];
    p[H] = D;
  }
  return p;
}
const fy = Bt.createContext(null);
function eh({ host: f, api: r, lifecycle: p, children: s }) {
  const S = Bt.useMemo(() => ({ host: f, api: r, lifecycle: p }), [f, r, p]);
  return Rf.createElement(fy.Provider, { value: S }, s);
}
function ah() {
  const { api: f } = ti(), r = Bt.useRef({ frames: [], digests: [] }), p = Bt.useCallback((H) => {
    const Y = Array.isArray(H) ? H : [], D = Y.map(Wm), x = r.current;
    if (x.frames.length === Y.length) {
      let G = !0;
      for (let j = 0; j < Y.length; j += 1)
        if (x.digests[j] !== D[j]) {
          G = !1;
          break;
        }
      if (G) return x.frames;
    }
    const T = Y.map((G, j) => {
      const Z = x.digests.indexOf(D[j]);
      return Z >= 0 ? x.frames[Z] : G;
    });
    return r.current = { frames: T, digests: D }, T;
  }, []), [s, S] = Bt.useState(() => p(xf(f)));
  return Bt.useEffect(() => (S(p(xf(f))), f?.onFrameUpdate?.(({ frames: H }) => {
    const Y = Array.isArray(H) ? H : xf(f), D = p(Y);
    S((x) => x === D ? x : D);
  })), [f, p]), s;
}
function Jn(f) {
  const r = ah(), p = String(f);
  return Bt.useMemo(() => r.find((s) => String(s?.id) === p), [r, p]);
}
function wn(f, r) {
  return fh(f, r);
}
function uh() {
  const { api: f } = ti(), [r, p] = Bt.useState(() => Uf(f));
  return Bt.useEffect(() => (p(Uf(f)), f?.onThemeChange?.((s) => p(s || Uf(f)))), [f]), r;
}
function nh() {
  const { api: f } = ti();
  return Bt.useMemo(() => $m(f), [f]);
}
function ih() {
  const { host: f } = ti();
  return f?.settings || f?.instance?.settings || {};
}
function ch(f, r = {}) {
  return async function(s, S, H) {
    const Y = Jm.createRoot(s);
    let D = null, x = !1, T;
    const G = new Promise((Z) => {
      T = Z;
    }), j = {
      ready(Z) {
        if (x) {
          Z && Z !== D && Pd(Z);
          return;
        }
        x = !0, D = Z || null, T();
      }
    };
    return Y.render(
      Rf.createElement(
        eh,
        { host: S, api: H, lifecycle: j },
        Rf.createElement(f, { host: S, api: H })
      )
    ), r.waitForReady && await G, {
      destroy() {
        Pd(D), D = null, Y.unmount();
      }
    };
  };
}
function ti() {
  const f = Bt.useContext(fy);
  if (!f) throw new Error("ServiceRadar dashboard hooks must be used inside DashboardProvider");
  return f;
}
function xf(f) {
  return Array.isArray(f?.frames?.()) ? [...f.frames()] : [];
}
function Uf(f) {
  return f?.theme?.() || (f?.isDarkMode?.() ? "dark" : "light");
}
function Pd(f) {
  f && (typeof f == "function" ? f() : typeof f.destroy == "function" && f.destroy());
}
const ty = /* @__PURE__ */ new WeakMap(), $n = /* @__PURE__ */ new WeakMap(), sy = Object.freeze([]);
function fh(f, r) {
  const p = r?.decode || "auto", s = r?.shape || null, S = Array.isArray(r?.fallback) ? r.fallback : sy, H = Bt.useMemo(() => f ? p === "arrow" ? $n.get(f) || S : p === "json" || !In(f) ? Eu(f, Of(f), s) : $n.get(f) || S : S, [f, p, s, S]), [Y, D] = Bt.useState(H);
  return Bt.useEffect(() => {
    if (!f) {
      D(S);
      return;
    }
    if (p === "json" || p === "auto" && !In(f)) {
      D(Eu(f, Of(f), s));
      return;
    }
    if (!In(f)) {
      D(Eu(f, Of(f), s));
      return;
    }
    const x = $n.get(f);
    if (Array.isArray(x)) {
      D(Eu(f, x, s));
      return;
    }
    let T = !1;
    return Im(f).then(({ rows: G }) => {
      T || ($n.set(f, G), D(Eu(f, G, s)));
    }).catch(() => {
      T || D(S);
    }), () => {
      T = !0;
    };
  }, [f, p, s, S]), Y;
}
function Eu(f, r, p) {
  const s = Array.isArray(r) ? r : sy;
  if (!p) return s;
  let S = ty.get(f);
  S || (S = /* @__PURE__ */ new Map(), ty.set(f, S));
  const H = S.get(p);
  if (H) return H;
  const Y = s.map((D) => sh(D, p));
  return S.set(p, Y), Y;
}
function sh(f, r) {
  if (!f || typeof f != "object") return {};
  const p = {};
  for (const s of Object.keys(r)) {
    const S = r[s];
    typeof S == "function" ? p[s] = S(f) : typeof S == "string" ? p[s] = f[S] : p[s] = f[s];
  }
  return p;
}
const qf = Object.freeze(["sip_wss", "sip_tcp", "ari", "prometheus"]), oh = Object.freeze([
  { id: "last_15m", label: "15m" },
  { id: "last_1h", label: "1h" },
  { id: "last_6h", label: "6h" },
  { id: "last_24h", label: "24h" }
]);
function Wn(f, r, p, s) {
  const S = [
    "in:timeseries_metrics",
    `metric_name:"${f}"`,
    `time:${r || "last_1h"}`
  ];
  return p && p !== "all" && S.push(`target_device_ip:"${ly(p)}"`), s && s !== "all" && S.push(`tags.check:"${ly(s)}"`), S.push("sort:timestamp:desc", "limit:200"), S.join(" ");
}
function rh(f) {
  const r = typeof f == "string" ? f : "", p = r.match(/(?:^|\s)time:([^\s]+)/), s = r.match(/(?:^|\s)target_device_ip:(?:"([^"]*)"|([^\s]+))/), S = r.match(/(?:^|\s)tags\.check:(?:"([^"]*)"|([^\s]+))/), H = p?.[1] || "last_1h", Y = s?.[1] ?? s?.[2] ?? "", D = S?.[1] ?? S?.[2] ?? "";
  return {
    timeRange: H,
    hostFilter: Y || "all",
    checkFilter: qf.includes(D) ? D : "all"
  };
}
function ly(f) {
  return String(f).replace(/["\\]/g, "");
}
function Ol(f) {
  if (!f || typeof f != "object") return {};
  const r = f.tags;
  if (!r) return {};
  if (typeof r == "string")
    try {
      const p = JSON.parse(r);
      return p && typeof p == "object" ? p : {};
    } catch {
      return {};
    }
  return typeof r == "object" ? r : {};
}
function li(f) {
  return !f || typeof f != "object" ? "" : typeof f.target_device_ip == "string" ? f.target_device_ip.trim() : "";
}
function Cl(f) {
  return li(f) || (typeof f?.uid == "string" ? f.uid.trim() : "") || "unknown";
}
function dh(f) {
  const r = Ol(f), p = li(f), s = typeof f?.uid == "string" ? f.uid.trim() : "", S = r.host || s || p || "unknown";
  return p && S !== p ? `${S} (${p})` : S;
}
function te(f, r = null) {
  if (typeof f == "number" && Number.isFinite(f)) return f;
  if (typeof f == "string" && f.trim() !== "") {
    const p = Number(f);
    if (Number.isFinite(p)) return p;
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
function Mu(f) {
  const r = xa(f);
  return r ? new Date(r).toISOString().replace("T", " ").slice(0, 19) + "Z" : "--";
}
function Pn(f) {
  const r = te(f, null);
  return r === null ? "--" : r >= 100 ? `${r.toFixed(0)} ms` : `${r.toFixed(1)} ms`;
}
const yh = Object.freeze([
  "probe_health",
  "sip_rtt",
  "ari_endpoints",
  "ari_endpoints_total"
]);
function Nf(f) {
  const r = Ol(f).check || "";
  return qf.includes(r);
}
function jf(f, r, p) {
  const s = li(f), H = Ol(f).check || "";
  return !(r && r !== "all" && s !== r || p && p !== "all" && H !== p);
}
function ey(f, r, p) {
  return Nf(f) ? jf(f, r, p) : !1;
}
function mh(f = {}) {
  const r = [], p = [];
  for (const s of yh) {
    const S = f?.[s];
    if (!S || typeof S != "object") continue;
    const Y = (Array.isArray(S.results) ? S.results : Array.isArray(S.rows) ? S.rows : []).length > 0 || typeof S.row_count == "number" && S.row_count > 0, D = S.status === "error", x = S.stale === !0;
    if (!D && !x) continue;
    const T = typeof S.error == "string" && S.error.trim() || typeof S.stale_reason == "string" && S.stale_reason.trim() || (x ? "frame_refresh_failed" : "query_failed"), G = {
      id: s,
      reason: T,
      refreshedAt: typeof S.refreshed_at == "string" ? S.refreshed_at : null,
      checkedAt: typeof S.checked_at == "string" ? S.checked_at : null,
      hasRows: Y
    };
    x || D && Y ? r.push(G) : p.push(G);
  }
  return {
    staleFrames: r,
    errorFrames: p,
    hasStale: r.length > 0,
    hasErrors: p.length > 0,
    hasIssue: r.length > 0 || p.length > 0
  };
}
function kn(f, r) {
  const p = /* @__PURE__ */ new Map();
  for (const s of f) {
    const S = r(s), H = xa(s.timestamp), Y = p.get(S);
    (!Y || H >= xa(Y.timestamp)) && p.set(S, s);
  }
  return Array.from(p.values());
}
function hh({
  probeRows: f = [],
  rttRows: r = [],
  onlineRows: p = [],
  totalRows: s = [],
  hostFilter: S = "all",
  checkFilter: H = "all",
  warnMs: Y = 150,
  critMs: D = 500
}) {
  const x = f.filter(Nf), T = r.filter(Nf), G = [...x, ...T, ...p, ...s], j = new Set(G.map(li).filter(Boolean));
  S && S !== "all" && j.add(S);
  const Z = Array.from(j).sort(), ot = qf, St = x.filter((z) => ey(z, S, H)), rt = T.filter((z) => ey(z, S, H)), Ot = p.filter((z) => jf(z, S, "all")), mt = s.filter((z) => jf(z, S, "all")), zt = kn(St, (z) => {
    const R = Ol(z);
    return `${Cl(z)}|${R.check || "unknown"}`;
  }), ut = zt.filter((z) => (te(z.value, 0) || 0) >= 1).length, X = zt.length, _t = /* @__PURE__ */ new Map();
  for (const z of rt) {
    const R = xa(z.timestamp);
    if (R > 0) {
      const nt = `${Cl(z)}|${Ol(z).check || "unknown"}|${R}`;
      _t.set(nt, z);
    }
  }
  const W = /* @__PURE__ */ new Map();
  for (const z of kn(rt, (R) => `${Cl(R)}|${Ol(R).check || "unknown"}`))
    W.set(`${Cl(z)}|${Ol(z).check || "unknown"}`, z);
  const V = rt.map((z) => ({
    ts: xa(z.timestamp),
    timestamp: z.timestamp,
    value: te(z.value, null),
    host: Cl(z),
    check: Ol(z).check || "sip"
  })).filter((z) => z.value !== null).sort((z, R) => z.ts - R.ts), Yt = V.length > 0 ? V[V.length - 1].value : null, Qt = V.length > 0 ? V.reduce((z, R) => z + R.value, 0) / V.length : null, vl = kn(Ot, (z) => Cl(z)), Wt = kn(mt, (z) => Cl(z)), C = vl.length > 0 ? vl.reduce((z, R) => z + (te(R.value, 0) || 0), 0) : null, Dt = Wt.length > 0 ? Wt.reduce((z, R) => z + (te(R.value, 0) || 0), 0) : null, It = /* @__PURE__ */ new Set([
    ...zt.map((z) => `${Cl(z)}|${Ol(z).check || "unknown"}`),
    ...Array.from(W.keys())
  ]), Zt = /* @__PURE__ */ new Map();
  for (const z of zt)
    Zt.set(`${Cl(z)}|${Ol(z).check || "unknown"}`, z);
  const _ = Array.from(It).map((z) => {
    const R = Zt.get(z), nt = R ? xa(R.timestamp) : 0, it = R ? nt > 0 && _t.get(`${z}|${nt}`) || null : W.get(z) || null, y = R || it, M = Ol(R), N = Ol(it), B = R ? te(R.value, null) : null, J = it ? te(it.value, null) : null, F = R ? R.timestamp : it?.timestamp;
    let at = "normal";
    return J !== null && (J >= D ? at = "critical" : J >= Y && (at = "warning")), {
      key: z,
      host: Cl(y),
      deviceLabel: dh(y),
      check: M.check || N.check || "unknown",
      transport: N.transport || M.transport || "--",
      statusCode: N.status_code ?? M.status_code ?? "--",
      rttMs: J,
      rttState: at,
      up: B === null ? null : B >= 1,
      timestamp: F
    };
  }).sort((z, R) => z.host.localeCompare(R.host) || z.check.localeCompare(R.check));
  return {
    hostOptions: Z,
    checkOptions: ot,
    probesUp: ut,
    probesTotal: X,
    latestRtt: Yt,
    avgRtt: Qt,
    endpointsOnline: C,
    endpointsTotal: Dt,
    rttPoints: V,
    tableRows: _
  };
}
function vh(f, r, p, s, S) {
  const T = Math.max(10, r - 44 - 14), G = Math.max(10, p - 14 - 24);
  if (!f || f.length === 0)
    return { empty: !0, padLeft: 44, padRight: 14, padTop: 14, padBottom: 24, innerW: T, innerH: G };
  const j = Math.max(...f.map((W) => W.value), 10), Z = Math.max(j * 1.15, s * 1.1, S * 1.1, 20), ot = 0, St = (W) => 14 + G - (Math.min(Math.max(W, ot), Z) - ot) / (Z - ot) * G, rt = f[0].ts, mt = f[f.length - 1].ts - rt, zt = (W, V) => f.length === 1 ? 44 + T / 2 : mt > 0 ? 44 + (W.ts - rt) / mt * T : 44 + V / (f.length - 1) * T, ut = f.map((W, V) => ({
    x: zt(W, V),
    y: St(W.value),
    value: W.value,
    label: `${W.host} ${W.check}: ${Pn(W.value)} at ${Mu(W.timestamp)}`
  })), X = ut.map((W, V) => `${V === 0 ? "M" : "L"}${W.x.toFixed(1)},${W.y.toFixed(1)}`).join(" "), _t = `${X} L${ut[ut.length - 1].x.toFixed(1)},${(14 + G).toFixed(1)} L${ut[0].x.toFixed(1)},${(14 + G).toFixed(1)} Z`;
  return {
    empty: !1,
    padLeft: 44,
    padRight: 14,
    padTop: 14,
    padBottom: 24,
    innerW: T,
    innerH: G,
    maxY: Z,
    linePath: X,
    areaPath: _t,
    coords: ut,
    warnY: St(s),
    critY: St(S)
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
function bh({ points: f, warnMs: r, critMs: p, colors: s, frameError: S }) {
  const D = Bt.useMemo(
    () => vh(f, 760, 210, r, p),
    [f, r, p]
  );
  return D.empty ? /* @__PURE__ */ U.jsx(
    "div",
    {
      role: S ? "alert" : void 0,
      style: {
        height: 180,
        display: "flex",
        alignItems: "center",
        justifyContent: "center",
        textAlign: "center",
        padding: "0 16px",
        color: S ? s.crit : s.muted,
        background: S ? s.critBg : "transparent",
        fontSize: 13,
        border: `1px dashed ${S ? s.crit : s.border}`,
        borderRadius: 8
      },
      children: S ? `SIP RTT telemetry unavailable (frame ${S.id}: ${S.reason}).` : "No SIP RTT samples match the active filter and time range."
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
        /* @__PURE__ */ U.jsxs("g", { children: [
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
        D.coords.map((x, T) => /* @__PURE__ */ U.jsx("circle", { cx: x.x, cy: x.y, r: "3", fill: x.value >= p ? s.crit : x.value >= r ? s.warn : s.accent, children: /* @__PURE__ */ U.jsx("title", { children: x.label }) }, T)),
        /* @__PURE__ */ U.jsx("text", { x: D.padLeft, y: 204, fontSize: "10", fill: s.muted, children: Mu(f[0].timestamp) }),
        /* @__PURE__ */ U.jsx("text", { x: D.padLeft + D.innerW, y: 204, textAnchor: "end", fontSize: "10", fill: s.muted, children: Mu(f[f.length - 1].timestamp) })
      ]
    }
  );
}
function oy() {
  const f = uh() === "dark", r = Bt.useMemo(() => gh(f), [f]), p = ih() || {}, s = nh(), S = Jn("probe_health"), H = Jn("sip_rtt"), Y = Jn("ari_endpoints"), D = Jn("ari_endpoints_total"), x = wn(S, { decode: "auto" }) || [], T = wn(H, { decode: "auto" }) || [], G = wn(Y, { decode: "auto" }) || [], j = wn(D, { decode: "auto" }) || [], Z = Bt.useMemo(
    () => mh({
      probe_health: S,
      sip_rtt: H,
      ari_endpoints: Y,
      ari_endpoints_total: D
    }),
    [S, H, Y, D]
  ), ot = Z.errorFrames.find((C) => C.id === "probe_health") || null, St = Z.errorFrames.find((C) => C.id === "sip_rtt") || null, { timeRange: rt, hostFilter: Ot, checkFilter: mt } = Bt.useMemo(
    () => rh(S?.query || H?.query || ""),
    [S?.query, H?.query]
  ), zt = te(p.sip_rtt_warn_ms, 150) ?? 150, ut = te(p.sip_rtt_crit_ms, 500) ?? 500, X = Bt.useMemo(
    () => hh({
      probeRows: x,
      rttRows: T,
      onlineRows: G,
      totalRows: j,
      hostFilter: Ot,
      checkFilter: mt,
      warnMs: zt,
      critMs: ut
    }),
    [x, T, G, j, Ot, mt, zt, ut]
  );
  function _t(C, Dt, It) {
    if (!s || typeof s.update != "function") return;
    const Zt = Wn("asterisk.probe.up", C, Dt, It);
    s.update(Zt, {
      probe_health: Zt,
      sip_rtt: Wn("asterisk.sip.rtt_ms", C, Dt, It),
      ari_endpoints: Wn("asterisk.ari.endpoints_online", C, Dt, "all"),
      ari_endpoints_total: Wn("asterisk.ari.endpoints_total", C, Dt, "all")
    });
  }
  function W(C) {
    _t(C, Ot, mt);
  }
  function V(C) {
    _t(rt, C, mt);
  }
  function Yt(C) {
    _t(rt, Ot, C);
  }
  const Qt = {
    background: r.card,
    border: `1px solid ${r.border}`,
    borderRadius: 10,
    padding: "14px 16px"
  }, vl = {
    background: r.card,
    color: r.text,
    border: `1px solid ${r.border}`,
    borderRadius: 6,
    padding: "5px 10px",
    fontSize: 12
  }, Wt = X.probesTotal === 0 ? r.muted : X.probesUp === X.probesTotal ? r.ok : X.probesUp === 0 ? r.crit : r.warn;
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
                    style: vl,
                    value: Ot,
                    onChange: (C) => V(C.target.value),
                    children: [
                      /* @__PURE__ */ U.jsx("option", { value: "all", children: "All PBX hosts" }),
                      X.hostOptions.map((C) => /* @__PURE__ */ U.jsx("option", { value: C, children: C }, C))
                    ]
                  }
                ),
                /* @__PURE__ */ U.jsxs(
                  "select",
                  {
                    "aria-label": "Filter by check mode",
                    style: vl,
                    value: mt,
                    onChange: (C) => Yt(C.target.value),
                    children: [
                      /* @__PURE__ */ U.jsx("option", { value: "all", children: "All check modes" }),
                      X.checkOptions.map((C) => /* @__PURE__ */ U.jsx("option", { value: C, children: C }, C))
                    ]
                  }
                ),
                /* @__PURE__ */ U.jsx(
                  "div",
                  {
                    role: "group",
                    "aria-label": "Time range selector",
                    style: { display: "inline-flex", border: `1px solid ${r.border}`, borderRadius: 6, overflow: "hidden" },
                    children: oh.map((C) => {
                      const Dt = C.id === rt;
                      return /* @__PURE__ */ U.jsx(
                        "button",
                        {
                          type: "button",
                          "aria-pressed": Dt,
                          onClick: () => W(C.id),
                          style: {
                            border: 0,
                            padding: "5px 10px",
                            fontSize: 12,
                            cursor: "pointer",
                            background: Dt ? r.accent : r.card,
                            color: Dt ? "#ffffff" : r.text,
                            fontWeight: Dt ? 600 : 400
                          },
                          children: C.label
                        },
                        C.id
                      );
                    })
                  }
                )
              ] })
            ]
          }
        ),
        Z.hasStale && /* @__PURE__ */ U.jsxs(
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
              Z.staleFrames.map((C) => {
                const Dt = C.refreshedAt ? ` (last refreshed ${Mu(C.refreshedAt)})` : "";
                return `${C.id}: ${C.reason}${Dt}`;
              }).join("; "),
              ". Displaying retained rows from the previous successful query."
            ]
          }
        ),
        Z.hasErrors && /* @__PURE__ */ U.jsxs(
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
              Z.errorFrames.map((C) => `${C.id}: ${C.reason}`).join("; "),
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
              /* @__PURE__ */ U.jsxs("div", { style: Qt, children: [
                /* @__PURE__ */ U.jsx("div", { style: { fontSize: 11, color: r.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "PBX Probes Up" }),
                /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ U.jsx("span", { style: { fontSize: 26, fontWeight: 700, color: Wt, fontVariantNumeric: "tabular-nums" }, children: X.probesTotal > 0 ? `${X.probesUp}/${X.probesTotal}` : "--" }),
                  /* @__PURE__ */ U.jsx("span", { style: { fontSize: 12, color: r.muted }, children: X.probesTotal > 0 ? "up" : "no probes" })
                ] })
              ] }),
              /* @__PURE__ */ U.jsxs("div", { style: Qt, children: [
                /* @__PURE__ */ U.jsx("div", { style: { fontSize: 11, color: r.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "SIP RTT (Latest / Avg)" }),
                /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ U.jsx(
                    "span",
                    {
                      style: {
                        fontSize: 26,
                        fontWeight: 700,
                        fontVariantNumeric: "tabular-nums",
                        color: X.latestRtt !== null && X.latestRtt >= ut ? r.crit : X.latestRtt !== null && X.latestRtt >= zt ? r.warn : r.text
                      },
                      children: Pn(X.latestRtt)
                    }
                  ),
                  /* @__PURE__ */ U.jsxs("span", { style: { fontSize: 12, color: r.muted }, children: [
                    "avg ",
                    Pn(X.avgRtt)
                  ] })
                ] })
              ] }),
              /* @__PURE__ */ U.jsxs("div", { style: Qt, children: [
                /* @__PURE__ */ U.jsx("div", { style: { fontSize: 11, color: r.muted, textTransform: "uppercase", letterSpacing: 0.5 }, children: "ARI Endpoints Online / Total" }),
                /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", alignItems: "baseline", gap: 8, marginTop: 8 }, children: [
                  /* @__PURE__ */ U.jsxs("span", { style: { fontSize: 26, fontWeight: 700, fontVariantNumeric: "tabular-nums" }, children: [
                    X.endpointsOnline !== null ? X.endpointsOnline : "--",
                    " / ",
                    X.endpointsTotal !== null ? X.endpointsTotal : "--"
                  ] }),
                  /* @__PURE__ */ U.jsx("span", { style: { fontSize: 12, color: r.muted }, children: "registered" })
                ] })
              ] })
            ]
          }
        ),
        /* @__PURE__ */ U.jsxs("section", { style: Qt, children: [
          /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 10 }, children: [
            /* @__PURE__ */ U.jsx("h2", { style: { margin: 0, fontSize: 14, fontWeight: 600 }, children: "SIP RTT Latency Trend" }),
            /* @__PURE__ */ U.jsxs("span", { style: { fontSize: 11, color: r.muted }, children: [
              "warn ",
              zt,
              " ms | crit ",
              ut,
              " ms | window ",
              rt
            ] })
          ] }),
          /* @__PURE__ */ U.jsx(
            bh,
            {
              points: X.rttPoints,
              warnMs: zt,
              critMs: ut,
              colors: r,
              frameError: St
            }
          )
        ] }),
        /* @__PURE__ */ U.jsxs("section", { style: Qt, children: [
          /* @__PURE__ */ U.jsxs("div", { style: { display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 10 }, children: [
            /* @__PURE__ */ U.jsx("h2", { style: { margin: 0, fontSize: 14, fontWeight: 600 }, children: "Probe Status" }),
            /* @__PURE__ */ U.jsxs("span", { style: { fontSize: 11, color: r.muted }, children: [
              X.tableRows.length,
              " rows"
            ] })
          ] }),
          X.tableRows.length === 0 ? /* @__PURE__ */ U.jsx(
            "div",
            {
              role: ot ? "alert" : void 0,
              style: {
                padding: "28px 12px",
                textAlign: "center",
                color: ot ? r.crit : r.muted,
                background: ot ? r.critBg : "transparent",
                fontSize: 13,
                border: `1px dashed ${ot ? r.crit : r.border}`,
                borderRadius: 8
              },
              children: ot ? `Asterisk PBX probe telemetry unavailable (frame ${ot.id}: ${ot.reason}).` : "No Asterisk PBX probe telemetry received yet. Ensure the asterisk Wasm plugin (0.1.0+) is assigned and publishing metrics."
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
            /* @__PURE__ */ U.jsx("tbody", { children: X.tableRows.map((C) => /* @__PURE__ */ U.jsxs("tr", { style: { borderBottom: `1px solid ${r.border}` }, children: [
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px", fontWeight: 500 }, children: C.deviceLabel }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px" }, children: /* @__PURE__ */ U.jsx("code", { style: { fontSize: 11 }, children: C.check }) }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px" }, children: C.transport }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px", fontVariantNumeric: "tabular-nums" }, children: C.statusCode }),
              /* @__PURE__ */ U.jsx(
                "td",
                {
                  style: {
                    padding: "8px 10px",
                    fontVariantNumeric: "tabular-nums",
                    color: Sh(r, C.rttState),
                    fontWeight: C.rttState === "normal" ? 400 : 600
                  },
                  children: Pn(C.rttMs)
                }
              ),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px" }, children: /* @__PURE__ */ U.jsxs(
                "span",
                {
                  style: {
                    display: "inline-flex",
                    alignItems: "center",
                    gap: 5,
                    color: C.up === !0 ? r.ok : C.up === !1 ? r.crit : r.muted,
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
                          background: C.up === !0 ? r.ok : C.up === !1 ? r.crit : r.muted
                        }
                      }
                    ),
                    C.up === !0 ? "UP" : C.up === !1 ? "DOWN" : "UNKNOWN"
                  ]
                }
              ) }),
              /* @__PURE__ */ U.jsx("td", { style: { padding: "8px 10px", color: r.muted, fontVariantNumeric: "tabular-nums" }, children: Mu(C.timestamp) })
            ] }, C.key)) })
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
  const p = function(S, H, Y) {
    if (!S || typeof S.ownerDocument?.createElement != "function")
      return f(S, H, Y);
    const D = Fn.get(S);
    D && D.destroy(), zh(S);
    const x = /* @__PURE__ */ Symbol("sr-dashboard-mount");
    uy.set(S, x);
    const T = S.ownerDocument, G = ph();
    let j = null, Z = null, ot = S;
    G && (j = T.createElement("style"), j.setAttribute("data-sr-dashboard-styles", "true"), j.textContent = Th(), S.appendChild(j), Z = T.createElement("div"), Z.setAttribute("data-sr-dashboard-mount", "true"), Z.style && (Z.style.cssText = "width:100%;height:100%;min-height:inherit"), S.appendChild(Z), ot = Z);
    const St = { root: S, styleEl: j };
    ny.add(St);
    let rt = !1, Ot = !1;
    const mt = () => {
      ny.delete(St), Hf(Z), Hf(St.styleEl), St.styleEl = null, j = null, Z = null;
    }, zt = (X) => {
      if (uy.get(S) !== x) {
        try {
          iy(X);
        } finally {
          mt();
        }
        return { destroy() {
        } };
      }
      rt = !0;
      const _t = () => {
        if (!Ot) {
          Ot = !0, Fn.get(S) === W && Fn.delete(S);
          try {
            iy(X);
          } finally {
            mt();
          }
        }
      }, W = X && typeof X == "object" ? { ...X, destroy: _t } : { destroy: _t };
      return Fn.set(S, W), W;
    }, ut = (X) => {
      throw rt || mt(), X;
    };
    try {
      const X = f(ot, H, Y);
      return X && typeof X.then == "function" ? X.then(zt, ut) : zt(X);
    } catch (X) {
      ut(X);
    }
  };
  return ay.set(f, p), p;
}
const Ah = oy, _h = dy(ry), Eh = dy(ry);
export {
  Ah as Dashboard,
  Eh as default,
  _h as mountDashboard
};

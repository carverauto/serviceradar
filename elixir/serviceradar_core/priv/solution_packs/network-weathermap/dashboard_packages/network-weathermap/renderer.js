function ku(c) {
  return c && c.__esModule && Object.prototype.hasOwnProperty.call(c, "default") ? c.default : c;
}
var Ge = { exports: {} }, I4 = {};
var nn;
function $u() {
  if (nn) return I4;
  nn = 1;
  var c = /* @__PURE__ */ Symbol.for("react.transitional.element"), f = /* @__PURE__ */ Symbol.for("react.fragment");
  function d(r, g, D) {
    var C = null;
    if (D !== void 0 && (C = "" + D), g.key !== void 0 && (C = "" + g.key), "key" in g) {
      D = {};
      for (var U in g)
        U !== "key" && (D[U] = g[U]);
    } else D = g;
    return g = D.ref, {
      $$typeof: c,
      type: r,
      key: C,
      ref: g !== void 0 ? g : null,
      props: D
    };
  }
  return I4.Fragment = f, I4.jsx = d, I4.jsxs = d, I4;
}
var un;
function Wu() {
  return un || (un = 1, Ge.exports = $u()), Ge.exports;
}
var y = Wu(), Ze = { exports: {} }, n1 = {};
var cn;
function Fu() {
  if (cn) return n1;
  cn = 1;
  var c = /* @__PURE__ */ Symbol.for("react.transitional.element"), f = /* @__PURE__ */ Symbol.for("react.portal"), d = /* @__PURE__ */ Symbol.for("react.fragment"), r = /* @__PURE__ */ Symbol.for("react.strict_mode"), g = /* @__PURE__ */ Symbol.for("react.profiler"), D = /* @__PURE__ */ Symbol.for("react.consumer"), C = /* @__PURE__ */ Symbol.for("react.context"), U = /* @__PURE__ */ Symbol.for("react.forward_ref"), M = /* @__PURE__ */ Symbol.for("react.suspense"), p = /* @__PURE__ */ Symbol.for("react.memo"), x = /* @__PURE__ */ Symbol.for("react.lazy"), O = /* @__PURE__ */ Symbol.for("react.activity"), q = Symbol.iterator;
  function t1(b) {
    return b === null || typeof b != "object" ? null : (b = q && b[q] || b["@@iterator"], typeof b == "function" ? b : null);
  }
  var L = {
    isMounted: function() {
      return !1;
    },
    enqueueForceUpdate: function() {
    },
    enqueueReplaceState: function() {
    },
    enqueueSetState: function() {
    }
  }, W = Object.assign, e1 = {};
  function F(b, N, H) {
    this.props = b, this.context = N, this.refs = e1, this.updater = H || L;
  }
  F.prototype.isReactComponent = {}, F.prototype.setState = function(b, N) {
    if (typeof b != "object" && typeof b != "function" && b != null)
      throw Error(
        "takes an object of state variables to update or a function which returns an object of state variables."
      );
    this.updater.enqueueSetState(this, b, N, "setState");
  }, F.prototype.forceUpdate = function(b) {
    this.updater.enqueueForceUpdate(this, b, "forceUpdate");
  };
  function _1() {
  }
  _1.prototype = F.prototype;
  function l1(b, N, H) {
    this.props = b, this.context = N, this.refs = e1, this.updater = H || L;
  }
  var I = l1.prototype = new _1();
  I.constructor = l1, W(I, F.prototype), I.isPureReactComponent = !0;
  var g1 = Array.isArray;
  function u1() {
  }
  var $ = { H: null, A: null, T: null, S: null }, a1 = Object.prototype.hasOwnProperty;
  function d1(b, N, H) {
    var B = H.ref;
    return {
      $$typeof: c,
      type: b,
      key: N,
      ref: B !== void 0 ? B : null,
      props: H
    };
  }
  function x1(b, N) {
    return d1(b.type, N, b.props);
  }
  function A1(b) {
    return typeof b == "object" && b !== null && b.$$typeof === c;
  }
  function m1(b) {
    var N = { "=": "=0", ":": "=2" };
    return "$" + b.replace(/[=:]/g, function(H) {
      return N[H];
    });
  }
  var H1 = /\/+/g;
  function O1(b, N) {
    return typeof b == "object" && b !== null && b.key != null ? m1("" + b.key) : N.toString(36);
  }
  function B1(b) {
    switch (b.status) {
      case "fulfilled":
        return b.value;
      case "rejected":
        throw b.reason;
      default:
        switch (typeof b.status == "string" ? b.then(u1, u1) : (b.status = "pending", b.then(
          function(N) {
            b.status === "pending" && (b.status = "fulfilled", b.value = N);
          },
          function(N) {
            b.status === "pending" && (b.status = "rejected", b.reason = N);
          }
        )), b.status) {
          case "fulfilled":
            return b.value;
          case "rejected":
            throw b.reason;
        }
    }
    throw b;
  }
  function A(b, N, H, B, K) {
    var s1 = typeof b;
    (s1 === "undefined" || s1 === "boolean") && (b = null);
    var r1 = !1;
    if (b === null) r1 = !0;
    else
      switch (s1) {
        case "bigint":
        case "string":
        case "number":
          r1 = !0;
          break;
        case "object":
          switch (b.$$typeof) {
            case c:
            case f:
              r1 = !0;
              break;
            case x:
              return r1 = b._init, A(
                r1(b._payload),
                N,
                H,
                B,
                K
              );
          }
      }
    if (r1)
      return K = K(b), r1 = B === "" ? "." + O1(b, 0) : B, g1(K) ? (H = "", r1 != null && (H = r1.replace(H1, "$&/") + "/"), A(K, N, H, "", function(x0) {
        return x0;
      })) : K != null && (A1(K) && (K = x1(
        K,
        H + (K.key == null || b && b.key === K.key ? "" : ("" + K.key).replace(
          H1,
          "$&/"
        ) + "/") + r1
      )), N.push(K)), 1;
    r1 = 0;
    var I1 = B === "" ? "." : B + ":";
    if (g1(b))
      for (var Y1 = 0; Y1 < b.length; Y1++)
        B = b[Y1], s1 = I1 + O1(B, Y1), r1 += A(
          B,
          N,
          H,
          s1,
          K
        );
    else if (Y1 = t1(b), typeof Y1 == "function")
      for (b = Y1.call(b), Y1 = 0; !(B = b.next()).done; )
        B = B.value, s1 = I1 + O1(B, Y1++), r1 += A(
          B,
          N,
          H,
          s1,
          K
        );
    else if (s1 === "object") {
      if (typeof b.then == "function")
        return A(
          B1(b),
          N,
          H,
          B,
          K
        );
      throw N = String(b), Error(
        "Objects are not valid as a React child (found: " + (N === "[object Object]" ? "object with keys {" + Object.keys(b).join(", ") + "}" : N) + "). If you meant to render a collection of children, use an array instead."
      );
    }
    return r1;
  }
  function Y(b, N, H) {
    if (b == null) return b;
    var B = [], K = 0;
    return A(b, B, "", "", function(s1) {
      return N.call(H, s1, K++);
    }), B;
  }
  function V(b) {
    if (b._status === -1) {
      var N = b._result;
      N = N(), N.then(
        function(H) {
          (b._status === 0 || b._status === -1) && (b._status = 1, b._result = H);
        },
        function(H) {
          (b._status === 0 || b._status === -1) && (b._status = 2, b._result = H);
        }
      ), b._status === -1 && (b._status = 0, b._result = N);
    }
    if (b._status === 1) return b._result.default;
    throw b._result;
  }
  var w1 = typeof reportError == "function" ? reportError : function(b) {
    if (typeof window == "object" && typeof window.ErrorEvent == "function") {
      var N = new window.ErrorEvent("error", {
        bubbles: !0,
        cancelable: !0,
        message: typeof b == "object" && b !== null && typeof b.message == "string" ? String(b.message) : String(b),
        error: b
      });
      if (!window.dispatchEvent(N)) return;
    } else if (typeof process == "object" && typeof process.emit == "function") {
      process.emit("uncaughtException", b);
      return;
    }
    console.error(b);
  }, v1 = {
    map: Y,
    forEach: function(b, N, H) {
      Y(
        b,
        function() {
          N.apply(this, arguments);
        },
        H
      );
    },
    count: function(b) {
      var N = 0;
      return Y(b, function() {
        N++;
      }), N;
    },
    toArray: function(b) {
      return Y(b, function(N) {
        return N;
      }) || [];
    },
    only: function(b) {
      if (!A1(b))
        throw Error(
          "React.Children.only expected to receive a single React element child."
        );
      return b;
    }
  };
  return n1.Activity = O, n1.Children = v1, n1.Component = F, n1.Fragment = d, n1.Profiler = g, n1.PureComponent = l1, n1.StrictMode = r, n1.Suspense = M, n1.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = $, n1.__COMPILER_RUNTIME = {
    __proto__: null,
    c: function(b) {
      return $.H.useMemoCache(b);
    }
  }, n1.cache = function(b) {
    return function() {
      return b.apply(null, arguments);
    };
  }, n1.cacheSignal = function() {
    return null;
  }, n1.cloneElement = function(b, N, H) {
    if (b == null)
      throw Error(
        "The argument must be a React element, but you passed " + b + "."
      );
    var B = W({}, b.props), K = b.key;
    if (N != null)
      for (s1 in N.key !== void 0 && (K = "" + N.key), N)
        !a1.call(N, s1) || s1 === "key" || s1 === "__self" || s1 === "__source" || s1 === "ref" && N.ref === void 0 || (B[s1] = N[s1]);
    var s1 = arguments.length - 2;
    if (s1 === 1) B.children = H;
    else if (1 < s1) {
      for (var r1 = Array(s1), I1 = 0; I1 < s1; I1++)
        r1[I1] = arguments[I1 + 2];
      B.children = r1;
    }
    return d1(b.type, K, B);
  }, n1.createContext = function(b) {
    return b = {
      $$typeof: C,
      _currentValue: b,
      _currentValue2: b,
      _threadCount: 0,
      Provider: null,
      Consumer: null
    }, b.Provider = b, b.Consumer = {
      $$typeof: D,
      _context: b
    }, b;
  }, n1.createElement = function(b, N, H) {
    var B, K = {}, s1 = null;
    if (N != null)
      for (B in N.key !== void 0 && (s1 = "" + N.key), N)
        a1.call(N, B) && B !== "key" && B !== "__self" && B !== "__source" && (K[B] = N[B]);
    var r1 = arguments.length - 2;
    if (r1 === 1) K.children = H;
    else if (1 < r1) {
      for (var I1 = Array(r1), Y1 = 0; Y1 < r1; Y1++)
        I1[Y1] = arguments[Y1 + 2];
      K.children = I1;
    }
    if (b && b.defaultProps)
      for (B in r1 = b.defaultProps, r1)
        K[B] === void 0 && (K[B] = r1[B]);
    return d1(b, s1, K);
  }, n1.createRef = function() {
    return { current: null };
  }, n1.forwardRef = function(b) {
    return { $$typeof: U, render: b };
  }, n1.isValidElement = A1, n1.lazy = function(b) {
    return {
      $$typeof: x,
      _payload: { _status: -1, _result: b },
      _init: V
    };
  }, n1.memo = function(b, N) {
    return {
      $$typeof: p,
      type: b,
      compare: N === void 0 ? null : N
    };
  }, n1.startTransition = function(b) {
    var N = $.T, H = {};
    $.T = H;
    try {
      var B = b(), K = $.S;
      K !== null && K(H, B), typeof B == "object" && B !== null && typeof B.then == "function" && B.then(u1, w1);
    } catch (s1) {
      w1(s1);
    } finally {
      N !== null && H.types !== null && (N.types = H.types), $.T = N;
    }
  }, n1.unstable_useCacheRefresh = function() {
    return $.H.useCacheRefresh();
  }, n1.use = function(b) {
    return $.H.use(b);
  }, n1.useActionState = function(b, N, H) {
    return $.H.useActionState(b, N, H);
  }, n1.useCallback = function(b, N) {
    return $.H.useCallback(b, N);
  }, n1.useContext = function(b) {
    return $.H.useContext(b);
  }, n1.useDebugValue = function() {
  }, n1.useDeferredValue = function(b, N) {
    return $.H.useDeferredValue(b, N);
  }, n1.useEffect = function(b, N) {
    return $.H.useEffect(b, N);
  }, n1.useEffectEvent = function(b) {
    return $.H.useEffectEvent(b);
  }, n1.useId = function() {
    return $.H.useId();
  }, n1.useImperativeHandle = function(b, N, H) {
    return $.H.useImperativeHandle(b, N, H);
  }, n1.useInsertionEffect = function(b, N) {
    return $.H.useInsertionEffect(b, N);
  }, n1.useLayoutEffect = function(b, N) {
    return $.H.useLayoutEffect(b, N);
  }, n1.useMemo = function(b, N) {
    return $.H.useMemo(b, N);
  }, n1.useOptimistic = function(b, N) {
    return $.H.useOptimistic(b, N);
  }, n1.useReducer = function(b, N, H) {
    return $.H.useReducer(b, N, H);
  }, n1.useRef = function(b) {
    return $.H.useRef(b);
  }, n1.useState = function(b) {
    return $.H.useState(b);
  }, n1.useSyncExternalStore = function(b, N, H) {
    return $.H.useSyncExternalStore(
      b,
      N,
      H
    );
  }, n1.useTransition = function() {
    return $.H.useTransition();
  }, n1.version = "19.2.9", n1;
}
var sn;
function f7() {
  return sn || (sn = 1, Ze.exports = Fu()), Ze.exports;
}
var X = f7();
const c7 = /* @__PURE__ */ ku(X);
var Ve = { exports: {} }, P4 = {}, Ke = { exports: {} }, Je = {};
var rn;
function Iu() {
  return rn || (rn = 1, (function(c) {
    function f(A, Y) {
      var V = A.length;
      A.push(Y);
      t: for (; 0 < V; ) {
        var w1 = V - 1 >>> 1, v1 = A[w1];
        if (0 < g(v1, Y))
          A[w1] = Y, A[V] = v1, V = w1;
        else break t;
      }
    }
    function d(A) {
      return A.length === 0 ? null : A[0];
    }
    function r(A) {
      if (A.length === 0) return null;
      var Y = A[0], V = A.pop();
      if (V !== Y) {
        A[0] = V;
        t: for (var w1 = 0, v1 = A.length, b = v1 >>> 1; w1 < b; ) {
          var N = 2 * (w1 + 1) - 1, H = A[N], B = N + 1, K = A[B];
          if (0 > g(H, V))
            B < v1 && 0 > g(K, H) ? (A[w1] = K, A[B] = V, w1 = B) : (A[w1] = H, A[N] = V, w1 = N);
          else if (B < v1 && 0 > g(K, V))
            A[w1] = K, A[B] = V, w1 = B;
          else break t;
        }
      }
      return Y;
    }
    function g(A, Y) {
      var V = A.sortIndex - Y.sortIndex;
      return V !== 0 ? V : A.id - Y.id;
    }
    if (c.unstable_now = void 0, typeof performance == "object" && typeof performance.now == "function") {
      var D = performance;
      c.unstable_now = function() {
        return D.now();
      };
    } else {
      var C = Date, U = C.now();
      c.unstable_now = function() {
        return C.now() - U;
      };
    }
    var M = [], p = [], x = 1, O = null, q = 3, t1 = !1, L = !1, W = !1, e1 = !1, F = typeof setTimeout == "function" ? setTimeout : null, _1 = typeof clearTimeout == "function" ? clearTimeout : null, l1 = typeof setImmediate < "u" ? setImmediate : null;
    function I(A) {
      for (var Y = d(p); Y !== null; ) {
        if (Y.callback === null) r(p);
        else if (Y.startTime <= A)
          r(p), Y.sortIndex = Y.expirationTime, f(M, Y);
        else break;
        Y = d(p);
      }
    }
    function g1(A) {
      if (W = !1, I(A), !L)
        if (d(M) !== null)
          L = !0, u1 || (u1 = !0, m1());
        else {
          var Y = d(p);
          Y !== null && B1(g1, Y.startTime - A);
        }
    }
    var u1 = !1, $ = -1, a1 = 5, d1 = -1;
    function x1() {
      return e1 ? !0 : !(c.unstable_now() - d1 < a1);
    }
    function A1() {
      if (e1 = !1, u1) {
        var A = c.unstable_now();
        d1 = A;
        var Y = !0;
        try {
          t: {
            L = !1, W && (W = !1, _1($), $ = -1), t1 = !0;
            var V = q;
            try {
              e: {
                for (I(A), O = d(M); O !== null && !(O.expirationTime > A && x1()); ) {
                  var w1 = O.callback;
                  if (typeof w1 == "function") {
                    O.callback = null, q = O.priorityLevel;
                    var v1 = w1(
                      O.expirationTime <= A
                    );
                    if (A = c.unstable_now(), typeof v1 == "function") {
                      O.callback = v1, I(A), Y = !0;
                      break e;
                    }
                    O === d(M) && r(M), I(A);
                  } else r(M);
                  O = d(M);
                }
                if (O !== null) Y = !0;
                else {
                  var b = d(p);
                  b !== null && B1(
                    g1,
                    b.startTime - A
                  ), Y = !1;
                }
              }
              break t;
            } finally {
              O = null, q = V, t1 = !1;
            }
            Y = void 0;
          }
        } finally {
          Y ? m1() : u1 = !1;
        }
      }
    }
    var m1;
    if (typeof l1 == "function")
      m1 = function() {
        l1(A1);
      };
    else if (typeof MessageChannel < "u") {
      var H1 = new MessageChannel(), O1 = H1.port2;
      H1.port1.onmessage = A1, m1 = function() {
        O1.postMessage(null);
      };
    } else
      m1 = function() {
        F(A1, 0);
      };
    function B1(A, Y) {
      $ = F(function() {
        A(c.unstable_now());
      }, Y);
    }
    c.unstable_IdlePriority = 5, c.unstable_ImmediatePriority = 1, c.unstable_LowPriority = 4, c.unstable_NormalPriority = 3, c.unstable_Profiling = null, c.unstable_UserBlockingPriority = 2, c.unstable_cancelCallback = function(A) {
      A.callback = null;
    }, c.unstable_forceFrameRate = function(A) {
      0 > A || 125 < A ? console.error(
        "forceFrameRate takes a positive int between 0 and 125, forcing frame rates higher than 125 fps is not supported"
      ) : a1 = 0 < A ? Math.floor(1e3 / A) : 5;
    }, c.unstable_getCurrentPriorityLevel = function() {
      return q;
    }, c.unstable_next = function(A) {
      switch (q) {
        case 1:
        case 2:
        case 3:
          var Y = 3;
          break;
        default:
          Y = q;
      }
      var V = q;
      q = Y;
      try {
        return A();
      } finally {
        q = V;
      }
    }, c.unstable_requestPaint = function() {
      e1 = !0;
    }, c.unstable_runWithPriority = function(A, Y) {
      switch (A) {
        case 1:
        case 2:
        case 3:
        case 4:
        case 5:
          break;
        default:
          A = 3;
      }
      var V = q;
      q = A;
      try {
        return Y();
      } finally {
        q = V;
      }
    }, c.unstable_scheduleCallback = function(A, Y, V) {
      var w1 = c.unstable_now();
      switch (typeof V == "object" && V !== null ? (V = V.delay, V = typeof V == "number" && 0 < V ? w1 + V : w1) : V = w1, A) {
        case 1:
          var v1 = -1;
          break;
        case 2:
          v1 = 250;
          break;
        case 5:
          v1 = 1073741823;
          break;
        case 4:
          v1 = 1e4;
          break;
        default:
          v1 = 5e3;
      }
      return v1 = V + v1, A = {
        id: x++,
        callback: Y,
        priorityLevel: A,
        startTime: V,
        expirationTime: v1,
        sortIndex: -1
      }, V > w1 ? (A.sortIndex = V, f(p, A), d(M) === null && A === d(p) && (W ? (_1($), $ = -1) : W = !0, B1(g1, V - w1))) : (A.sortIndex = v1, f(M, A), L || t1 || (L = !0, u1 || (u1 = !0, m1()))), A;
    }, c.unstable_shouldYield = x1, c.unstable_wrapCallback = function(A) {
      var Y = q;
      return function() {
        var V = q;
        q = Y;
        try {
          return A.apply(this, arguments);
        } finally {
          q = V;
        }
      };
    };
  })(Je)), Je;
}
var fn;
function Pu() {
  return fn || (fn = 1, Ke.exports = Iu()), Ke.exports;
}
var ke = { exports: {} }, o2 = {};
var on;
function ti() {
  if (on) return o2;
  on = 1;
  var c = f7();
  function f(M) {
    var p = "https://react.dev/errors/" + M;
    if (1 < arguments.length) {
      p += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var x = 2; x < arguments.length; x++)
        p += "&args[]=" + encodeURIComponent(arguments[x]);
    }
    return "Minified React error #" + M + "; visit " + p + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function d() {
  }
  var r = {
    d: {
      f: d,
      r: function() {
        throw Error(f(522));
      },
      D: d,
      C: d,
      L: d,
      m: d,
      X: d,
      S: d,
      M: d
    },
    p: 0,
    findDOMNode: null
  }, g = /* @__PURE__ */ Symbol.for("react.portal");
  function D(M, p, x) {
    var O = 3 < arguments.length && arguments[3] !== void 0 ? arguments[3] : null;
    return {
      $$typeof: g,
      key: O == null ? null : "" + O,
      children: M,
      containerInfo: p,
      implementation: x
    };
  }
  var C = c.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE;
  function U(M, p) {
    if (M === "font") return "";
    if (typeof p == "string")
      return p === "use-credentials" ? p : "";
  }
  return o2.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE = r, o2.createPortal = function(M, p) {
    var x = 2 < arguments.length && arguments[2] !== void 0 ? arguments[2] : null;
    if (!p || p.nodeType !== 1 && p.nodeType !== 9 && p.nodeType !== 11)
      throw Error(f(299));
    return D(M, p, null, x);
  }, o2.flushSync = function(M) {
    var p = C.T, x = r.p;
    try {
      if (C.T = null, r.p = 2, M) return M();
    } finally {
      C.T = p, r.p = x, r.d.f();
    }
  }, o2.preconnect = function(M, p) {
    typeof M == "string" && (p ? (p = p.crossOrigin, p = typeof p == "string" ? p === "use-credentials" ? p : "" : void 0) : p = null, r.d.C(M, p));
  }, o2.prefetchDNS = function(M) {
    typeof M == "string" && r.d.D(M);
  }, o2.preinit = function(M, p) {
    if (typeof M == "string" && p && typeof p.as == "string") {
      var x = p.as, O = U(x, p.crossOrigin), q = typeof p.integrity == "string" ? p.integrity : void 0, t1 = typeof p.fetchPriority == "string" ? p.fetchPriority : void 0;
      x === "style" ? r.d.S(
        M,
        typeof p.precedence == "string" ? p.precedence : void 0,
        {
          crossOrigin: O,
          integrity: q,
          fetchPriority: t1
        }
      ) : x === "script" && r.d.X(M, {
        crossOrigin: O,
        integrity: q,
        fetchPriority: t1,
        nonce: typeof p.nonce == "string" ? p.nonce : void 0
      });
    }
  }, o2.preinitModule = function(M, p) {
    if (typeof M == "string")
      if (typeof p == "object" && p !== null) {
        if (p.as == null || p.as === "script") {
          var x = U(
            p.as,
            p.crossOrigin
          );
          r.d.M(M, {
            crossOrigin: x,
            integrity: typeof p.integrity == "string" ? p.integrity : void 0,
            nonce: typeof p.nonce == "string" ? p.nonce : void 0
          });
        }
      } else p == null && r.d.M(M);
  }, o2.preload = function(M, p) {
    if (typeof M == "string" && typeof p == "object" && p !== null && typeof p.as == "string") {
      var x = p.as, O = U(x, p.crossOrigin);
      r.d.L(M, x, {
        crossOrigin: O,
        integrity: typeof p.integrity == "string" ? p.integrity : void 0,
        nonce: typeof p.nonce == "string" ? p.nonce : void 0,
        type: typeof p.type == "string" ? p.type : void 0,
        fetchPriority: typeof p.fetchPriority == "string" ? p.fetchPriority : void 0,
        referrerPolicy: typeof p.referrerPolicy == "string" ? p.referrerPolicy : void 0,
        imageSrcSet: typeof p.imageSrcSet == "string" ? p.imageSrcSet : void 0,
        imageSizes: typeof p.imageSizes == "string" ? p.imageSizes : void 0,
        media: typeof p.media == "string" ? p.media : void 0
      });
    }
  }, o2.preloadModule = function(M, p) {
    if (typeof M == "string")
      if (p) {
        var x = U(p.as, p.crossOrigin);
        r.d.m(M, {
          as: typeof p.as == "string" && p.as !== "script" ? p.as : void 0,
          crossOrigin: x,
          integrity: typeof p.integrity == "string" ? p.integrity : void 0
        });
      } else r.d.m(M);
  }, o2.requestFormReset = function(M) {
    r.d.r(M);
  }, o2.unstable_batchedUpdates = function(M, p) {
    return M(p);
  }, o2.useFormState = function(M, p, x) {
    return C.H.useFormState(M, p, x);
  }, o2.useFormStatus = function() {
    return C.H.useHostTransitionStatus();
  }, o2.version = "19.2.9", o2;
}
var dn;
function ei() {
  if (dn) return ke.exports;
  dn = 1;
  function c() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(c);
      } catch (f) {
        console.error(f);
      }
  }
  return c(), ke.exports = ti(), ke.exports;
}
var mn;
function ai() {
  if (mn) return P4;
  mn = 1;
  var c = Pu(), f = f7(), d = ei();
  function r(t) {
    var e = "https://react.dev/errors/" + t;
    if (1 < arguments.length) {
      e += "?args[]=" + encodeURIComponent(arguments[1]);
      for (var a = 2; a < arguments.length; a++)
        e += "&args[]=" + encodeURIComponent(arguments[a]);
    }
    return "Minified React error #" + t + "; visit " + e + " for the full message or use the non-minified dev environment for full errors and additional helpful warnings.";
  }
  function g(t) {
    return !(!t || t.nodeType !== 1 && t.nodeType !== 9 && t.nodeType !== 11);
  }
  function D(t) {
    var e = t, a = t;
    if (t.alternate) for (; e.return; ) e = e.return;
    else {
      t = e;
      do
        e = t, (e.flags & 4098) !== 0 && (a = e.return), t = e.return;
      while (t);
    }
    return e.tag === 3 ? a : null;
  }
  function C(t) {
    if (t.tag === 13) {
      var e = t.memoizedState;
      if (e === null && (t = t.alternate, t !== null && (e = t.memoizedState)), e !== null) return e.dehydrated;
    }
    return null;
  }
  function U(t) {
    if (t.tag === 31) {
      var e = t.memoizedState;
      if (e === null && (t = t.alternate, t !== null && (e = t.memoizedState)), e !== null) return e.dehydrated;
    }
    return null;
  }
  function M(t) {
    if (D(t) !== t)
      throw Error(r(188));
  }
  function p(t) {
    var e = t.alternate;
    if (!e) {
      if (e = D(t), e === null) throw Error(r(188));
      return e !== t ? null : t;
    }
    for (var a = t, l = e; ; ) {
      var n = a.return;
      if (n === null) break;
      var u = n.alternate;
      if (u === null) {
        if (l = n.return, l !== null) {
          a = l;
          continue;
        }
        break;
      }
      if (n.child === u.child) {
        for (u = n.child; u; ) {
          if (u === a) return M(n), t;
          if (u === l) return M(n), e;
          u = u.sibling;
        }
        throw Error(r(188));
      }
      if (a.return !== l.return) a = n, l = u;
      else {
        for (var i = !1, s = n.child; s; ) {
          if (s === a) {
            i = !0, a = n, l = u;
            break;
          }
          if (s === l) {
            i = !0, l = n, a = u;
            break;
          }
          s = s.sibling;
        }
        if (!i) {
          for (s = u.child; s; ) {
            if (s === a) {
              i = !0, a = u, l = n;
              break;
            }
            if (s === l) {
              i = !0, l = u, a = n;
              break;
            }
            s = s.sibling;
          }
          if (!i) throw Error(r(189));
        }
      }
      if (a.alternate !== l) throw Error(r(190));
    }
    if (a.tag !== 3) throw Error(r(188));
    return a.stateNode.current === a ? t : e;
  }
  function x(t) {
    var e = t.tag;
    if (e === 5 || e === 26 || e === 27 || e === 6) return t;
    for (t = t.child; t !== null; ) {
      if (e = x(t), e !== null) return e;
      t = t.sibling;
    }
    return null;
  }
  var O = Object.assign, q = /* @__PURE__ */ Symbol.for("react.element"), t1 = /* @__PURE__ */ Symbol.for("react.transitional.element"), L = /* @__PURE__ */ Symbol.for("react.portal"), W = /* @__PURE__ */ Symbol.for("react.fragment"), e1 = /* @__PURE__ */ Symbol.for("react.strict_mode"), F = /* @__PURE__ */ Symbol.for("react.profiler"), _1 = /* @__PURE__ */ Symbol.for("react.consumer"), l1 = /* @__PURE__ */ Symbol.for("react.context"), I = /* @__PURE__ */ Symbol.for("react.forward_ref"), g1 = /* @__PURE__ */ Symbol.for("react.suspense"), u1 = /* @__PURE__ */ Symbol.for("react.suspense_list"), $ = /* @__PURE__ */ Symbol.for("react.memo"), a1 = /* @__PURE__ */ Symbol.for("react.lazy"), d1 = /* @__PURE__ */ Symbol.for("react.activity"), x1 = /* @__PURE__ */ Symbol.for("react.memo_cache_sentinel"), A1 = Symbol.iterator;
  function m1(t) {
    return t === null || typeof t != "object" ? null : (t = A1 && t[A1] || t["@@iterator"], typeof t == "function" ? t : null);
  }
  var H1 = /* @__PURE__ */ Symbol.for("react.client.reference");
  function O1(t) {
    if (t == null) return null;
    if (typeof t == "function")
      return t.$$typeof === H1 ? null : t.displayName || t.name || null;
    if (typeof t == "string") return t;
    switch (t) {
      case W:
        return "Fragment";
      case F:
        return "Profiler";
      case e1:
        return "StrictMode";
      case g1:
        return "Suspense";
      case u1:
        return "SuspenseList";
      case d1:
        return "Activity";
    }
    if (typeof t == "object")
      switch (t.$$typeof) {
        case L:
          return "Portal";
        case l1:
          return t.displayName || "Context";
        case _1:
          return (t._context.displayName || "Context") + ".Consumer";
        case I:
          var e = t.render;
          return t = t.displayName, t || (t = e.displayName || e.name || "", t = t !== "" ? "ForwardRef(" + t + ")" : "ForwardRef"), t;
        case $:
          return e = t.displayName || null, e !== null ? e : O1(t.type) || "Memo";
        case a1:
          e = t._payload, t = t._init;
          try {
            return O1(t(e));
          } catch {
          }
      }
    return null;
  }
  var B1 = Array.isArray, A = f.__CLIENT_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, Y = d.__DOM_INTERNALS_DO_NOT_USE_OR_WARN_USERS_THEY_CANNOT_UPGRADE, V = {
    pending: !1,
    data: null,
    method: null,
    action: null
  }, w1 = [], v1 = -1;
  function b(t) {
    return { current: t };
  }
  function N(t) {
    0 > v1 || (t.current = w1[v1], w1[v1] = null, v1--);
  }
  function H(t, e) {
    v1++, w1[v1] = t.current, t.current = e;
  }
  var B = b(null), K = b(null), s1 = b(null), r1 = b(null);
  function I1(t, e) {
    switch (H(s1, e), H(K, t), H(B, null), e.nodeType) {
      case 9:
      case 11:
        t = (t = e.documentElement) && (t = t.namespaceURI) ? T8(t) : 0;
        break;
      default:
        if (t = e.tagName, e = e.namespaceURI)
          e = T8(e), t = E8(e, t);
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
    N(B), H(B, t);
  }
  function Y1() {
    N(B), N(K), N(s1);
  }
  function x0(t) {
    t.memoizedState !== null && H(r1, t);
    var e = B.current, a = E8(e, t.type);
    e !== a && (H(K, t), H(B, a));
  }
  function t0(t) {
    K.current === t && (N(B), N(K)), r1.current === t && (N(r1), k4._currentValue = V);
  }
  var ht, u4;
  function X2(t) {
    if (ht === void 0)
      try {
        throw Error();
      } catch (a) {
        var e = a.stack.trim().match(/\n( *(at )?)/);
        ht = e && e[1] || "", u4 = -1 < a.stack.indexOf(`
    at`) ? " (<anonymous>)" : -1 < a.stack.indexOf("@") ? "@unknown:0:0" : "";
      }
    return `
` + ht + t + u4;
  }
  var _t = !1;
  function K2(t, e) {
    if (!t || _t) return "";
    _t = !0;
    var a = Error.prepareStackTrace;
    Error.prepareStackTrace = void 0;
    try {
      var l = {
        DetermineComponentFrameRoot: function() {
          try {
            if (e) {
              var j = function() {
                throw Error();
              };
              if (Object.defineProperty(j.prototype, "props", {
                set: function() {
                  throw Error();
                }
              }), typeof Reflect == "object" && Reflect.construct) {
                try {
                  Reflect.construct(j, []);
                } catch (z) {
                  var w = z;
                }
                Reflect.construct(t, [], j);
              } else {
                try {
                  j.call();
                } catch (z) {
                  w = z;
                }
                t.call(j.prototype);
              }
            } else {
              try {
                throw Error();
              } catch (z) {
                w = z;
              }
              (j = t()) && typeof j.catch == "function" && j.catch(function() {
              });
            }
          } catch (z) {
            if (z && w && typeof z.stack == "string")
              return [z.stack, w.stack];
          }
          return [null, null];
        }
      };
      l.DetermineComponentFrameRoot.displayName = "DetermineComponentFrameRoot";
      var n = Object.getOwnPropertyDescriptor(
        l.DetermineComponentFrameRoot,
        "name"
      );
      n && n.configurable && Object.defineProperty(
        l.DetermineComponentFrameRoot,
        "name",
        { value: "DetermineComponentFrameRoot" }
      );
      var u = l.DetermineComponentFrameRoot(), i = u[0], s = u[1];
      if (i && s) {
        var o = i.split(`
`), S = s.split(`
`);
        for (n = l = 0; l < o.length && !o[l].includes("DetermineComponentFrameRoot"); )
          l++;
        for (; n < S.length && !S[n].includes(
          "DetermineComponentFrameRoot"
        ); )
          n++;
        if (l === o.length || n === S.length)
          for (l = o.length - 1, n = S.length - 1; 1 <= l && 0 <= n && o[l] !== S[n]; )
            n--;
        for (; 1 <= l && 0 <= n; l--, n--)
          if (o[l] !== S[n]) {
            if (l !== 1 || n !== 1)
              do
                if (l--, n--, 0 > n || o[l] !== S[n]) {
                  var T = `
` + o[l].replace(" at new ", " at ");
                  return t.displayName && T.includes("<anonymous>") && (T = T.replace("<anonymous>", t.displayName)), T;
                }
              while (1 <= l && 0 <= n);
            break;
          }
      }
    } finally {
      _t = !1, Error.prepareStackTrace = a;
    }
    return (a = t ? t.displayName || t.name : "") ? X2(a) : "";
  }
  function l2(t, e) {
    switch (t.tag) {
      case 26:
      case 27:
      case 5:
        return X2(t.type);
      case 16:
        return X2("Lazy");
      case 13:
        return t.child !== e && e !== null ? X2("Suspense Fallback") : X2("Suspense");
      case 19:
        return X2("SuspenseList");
      case 0:
      case 15:
        return K2(t.type, !1);
      case 11:
        return K2(t.type.render, !1);
      case 1:
        return K2(t.type, !0);
      case 31:
        return X2("Activity");
      default:
        return "";
    }
  }
  function Q2(t) {
    try {
      var e = "", a = null;
      do
        e += l2(t, a), a = t, t = t.return;
      while (t);
      return e;
    } catch (l) {
      return `
Error generating stack: ` + l.message + `
` + l.stack;
    }
  }
  var J2 = Object.prototype.hasOwnProperty, W0 = c.unstable_scheduleCallback, yt = c.unstable_cancelCallback, w0 = c.unstable_shouldYield, S1 = c.unstable_requestPaint, d2 = c.unstable_now, E6 = c.unstable_getCurrentPriorityLevel, u5 = c.unstable_ImmediatePriority, i5 = c.unstable_UserBlockingPriority, e0 = c.unstable_NormalPriority, N6 = c.unstable_LowPriority, a0 = c.unstable_IdlePriority, D6 = c.log, O6 = c.unstable_setDisableYieldValue, k2 = null, f2 = null;
  function $2(t) {
    if (typeof D6 == "function" && O6(t), f2 && typeof f2.setStrictMode == "function")
      try {
        f2.setStrictMode(k2, t);
      } catch {
      }
  }
  var m2 = Math.clz32 ? Math.clz32 : i4, j6 = Math.log, c5 = Math.LN2;
  function i4(t) {
    return t >>>= 0, t === 0 ? 32 : 31 - (j6(t) / c5 | 0) | 0;
  }
  var P1 = 256, w2 = 262144, gt = 4194304;
  function l0(t) {
    var e = t & 42;
    if (e !== 0) return e;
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
  function F0(t, e, a) {
    var l = t.pendingLanes;
    if (l === 0) return 0;
    var n = 0, u = t.suspendedLanes, i = t.pingedLanes;
    t = t.warmLanes;
    var s = l & 134217727;
    return s !== 0 ? (l = s & ~u, l !== 0 ? n = l0(l) : (i &= s, i !== 0 ? n = l0(i) : a || (a = s & ~t, a !== 0 && (n = l0(a))))) : (s = l & ~u, s !== 0 ? n = l0(s) : i !== 0 ? n = l0(i) : a || (a = l & ~t, a !== 0 && (n = l0(a)))), n === 0 ? 0 : e !== 0 && e !== n && (e & u) === 0 && (u = n & -n, a = e & -e, u >= a || u === 32 && (a & 4194048) !== 0) ? e : n;
  }
  function I0(t, e) {
    return (t.pendingLanes & ~(t.suspendedLanes & ~t.pingedLanes) & e) === 0;
  }
  function C6(t, e) {
    switch (t) {
      case 1:
      case 2:
      case 4:
      case 8:
      case 64:
        return e + 250;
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
        return e + 5e3;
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
  function y1() {
    var t = gt;
    return gt <<= 1, (gt & 62914560) === 0 && (gt = 4194304), t;
  }
  function c4(t) {
    for (var e = [], a = 0; 31 > a; a++) e.push(t);
    return e;
  }
  function m(t, e) {
    t.pendingLanes |= e, e !== 268435456 && (t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0);
  }
  function R(t, e, a, l, n, u) {
    var i = t.pendingLanes;
    t.pendingLanes = a, t.suspendedLanes = 0, t.pingedLanes = 0, t.warmLanes = 0, t.expiredLanes &= a, t.entangledLanes &= a, t.errorRecoveryDisabledLanes &= a, t.shellSuspendCounter = 0;
    var s = t.entanglements, o = t.expirationTimes, S = t.hiddenUpdates;
    for (a = i & ~a; 0 < a; ) {
      var T = 31 - m2(a), j = 1 << T;
      s[T] = 0, o[T] = -1;
      var w = S[T];
      if (w !== null)
        for (S[T] = null, T = 0; T < w.length; T++) {
          var z = w[T];
          z !== null && (z.lane &= -536870913);
        }
      a &= ~j;
    }
    l !== 0 && Q(t, l, 0), u !== 0 && n === 0 && t.tag !== 0 && (t.suspendedLanes |= u & ~(i & ~e));
  }
  function Q(t, e, a) {
    t.pendingLanes |= e, t.suspendedLanes &= ~e;
    var l = 31 - m2(e);
    t.entangledLanes |= e, t.entanglements[l] = t.entanglements[l] | 1073741824 | a & 261930;
  }
  function J(t, e) {
    var a = t.entangledLanes |= e;
    for (t = t.entanglements; a; ) {
      var l = 31 - m2(a), n = 1 << l;
      n & e | t[l] & e && (t[l] |= e), a &= ~n;
    }
  }
  function E1(t, e) {
    var a = e & -e;
    return a = (a & 42) !== 0 ? 1 : t2(a), (a & (t.suspendedLanes | e)) !== 0 ? 0 : a;
  }
  function t2(t) {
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
  function j1(t) {
    return t &= -t, 2 < t ? 8 < t ? (t & 134217727) !== 0 ? 32 : 268435456 : 8 : 2;
  }
  function p2() {
    var t = Y.p;
    return t !== 0 ? t : (t = window.event, t === void 0 ? 32 : F8(t.type));
  }
  function s4(t, e) {
    var a = Y.p;
    try {
      return Y.p = t, e();
    } finally {
      Y.p = a;
    }
  }
  var M0 = Math.random().toString(36).slice(2), n2 = "__reactFiber$" + M0, h2 = "__reactProps$" + M0, vt = "__reactContainer$" + M0, U6 = "__reactEvents$" + M0, Hn = "__reactListeners$" + M0, Bn = "__reactHandles$" + M0, p7 = "__reactResources$" + M0, r4 = "__reactMarker$" + M0;
  function R6(t) {
    delete t[n2], delete t[h2], delete t[U6], delete t[Hn], delete t[Bn];
  }
  function St(t) {
    var e = t[n2];
    if (e) return e;
    for (var a = t.parentNode; a; ) {
      if (e = a[vt] || a[n2]) {
        if (a = e.alternate, e.child !== null || a !== null && a.child !== null)
          for (t = R8(t); t !== null; ) {
            if (a = t[n2]) return a;
            t = R8(t);
          }
        return e;
      }
      t = a, a = t.parentNode;
    }
    return null;
  }
  function xt(t) {
    if (t = t[n2] || t[vt]) {
      var e = t.tag;
      if (e === 5 || e === 6 || e === 13 || e === 31 || e === 26 || e === 27 || e === 3)
        return t;
    }
    return null;
  }
  function f4(t) {
    var e = t.tag;
    if (e === 5 || e === 26 || e === 27 || e === 6) return t.stateNode;
    throw Error(r(33));
  }
  function wt(t) {
    var e = t[p7];
    return e || (e = t[p7] = { hoistableStyles: /* @__PURE__ */ new Map(), hoistableScripts: /* @__PURE__ */ new Map() }), e;
  }
  function e2(t) {
    t[r4] = !0;
  }
  var b7 = /* @__PURE__ */ new Set(), h7 = {};
  function P0(t, e) {
    Mt(t, e), Mt(t + "Capture", e);
  }
  function Mt(t, e) {
    for (h7[t] = e, t = 0; t < e.length; t++)
      b7.add(e[t]);
  }
  var Yn = RegExp(
    "^[:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD][:A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD\\-.0-9\\u00B7\\u0300-\\u036F\\u203F-\\u2040]*$"
  ), _7 = {}, y7 = {};
  function Ln(t) {
    return J2.call(y7, t) ? !0 : J2.call(_7, t) ? !1 : Yn.test(t) ? y7[t] = !0 : (_7[t] = !0, !1);
  }
  function s5(t, e, a) {
    if (Ln(e))
      if (a === null) t.removeAttribute(e);
      else {
        switch (typeof a) {
          case "undefined":
          case "function":
          case "symbol":
            t.removeAttribute(e);
            return;
          case "boolean":
            var l = e.toLowerCase().slice(0, 5);
            if (l !== "data-" && l !== "aria-") {
              t.removeAttribute(e);
              return;
            }
        }
        t.setAttribute(e, "" + a);
      }
  }
  function r5(t, e, a) {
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
      t.setAttribute(e, "" + a);
    }
  }
  function n0(t, e, a, l) {
    if (l === null) t.removeAttribute(a);
    else {
      switch (typeof l) {
        case "undefined":
        case "function":
        case "symbol":
        case "boolean":
          t.removeAttribute(a);
          return;
      }
      t.setAttributeNS(e, a, "" + l);
    }
  }
  function O2(t) {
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
  function g7(t) {
    var e = t.type;
    return (t = t.nodeName) && t.toLowerCase() === "input" && (e === "checkbox" || e === "radio");
  }
  function Xn(t, e, a) {
    var l = Object.getOwnPropertyDescriptor(
      t.constructor.prototype,
      e
    );
    if (!t.hasOwnProperty(e) && typeof l < "u" && typeof l.get == "function" && typeof l.set == "function") {
      var n = l.get, u = l.set;
      return Object.defineProperty(t, e, {
        configurable: !0,
        get: function() {
          return n.call(this);
        },
        set: function(i) {
          a = "" + i, u.call(this, i);
        }
      }), Object.defineProperty(t, e, {
        enumerable: l.enumerable
      }), {
        getValue: function() {
          return a;
        },
        setValue: function(i) {
          a = "" + i;
        },
        stopTracking: function() {
          t._valueTracker = null, delete t[e];
        }
      };
    }
  }
  function q6(t) {
    if (!t._valueTracker) {
      var e = g7(t) ? "checked" : "value";
      t._valueTracker = Xn(
        t,
        e,
        "" + t[e]
      );
    }
  }
  function v7(t) {
    if (!t) return !1;
    var e = t._valueTracker;
    if (!e) return !0;
    var a = e.getValue(), l = "";
    return t && (l = g7(t) ? t.checked ? "true" : "false" : t.value), t = l, t !== a ? (e.setValue(t), !0) : !1;
  }
  function f5(t) {
    if (t = t || (typeof document < "u" ? document : void 0), typeof t > "u") return null;
    try {
      return t.activeElement || t.body;
    } catch {
      return t.body;
    }
  }
  var Qn = /[\n"\\]/g;
  function j2(t) {
    return t.replace(
      Qn,
      function(e) {
        return "\\" + e.charCodeAt(0).toString(16) + " ";
      }
    );
  }
  function H6(t, e, a, l, n, u, i, s) {
    t.name = "", i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" ? t.type = i : t.removeAttribute("type"), e != null ? i === "number" ? (e === 0 && t.value === "" || t.value != e) && (t.value = "" + O2(e)) : t.value !== "" + O2(e) && (t.value = "" + O2(e)) : i !== "submit" && i !== "reset" || t.removeAttribute("value"), e != null ? B6(t, i, O2(e)) : a != null ? B6(t, i, O2(a)) : l != null && t.removeAttribute("value"), n == null && u != null && (t.defaultChecked = !!u), n != null && (t.checked = n && typeof n != "function" && typeof n != "symbol"), s != null && typeof s != "function" && typeof s != "symbol" && typeof s != "boolean" ? t.name = "" + O2(s) : t.removeAttribute("name");
  }
  function S7(t, e, a, l, n, u, i, s) {
    if (u != null && typeof u != "function" && typeof u != "symbol" && typeof u != "boolean" && (t.type = u), e != null || a != null) {
      if (!(u !== "submit" && u !== "reset" || e != null)) {
        q6(t);
        return;
      }
      a = a != null ? "" + O2(a) : "", e = e != null ? "" + O2(e) : a, s || e === t.value || (t.value = e), t.defaultValue = e;
    }
    l = l ?? n, l = typeof l != "function" && typeof l != "symbol" && !!l, t.checked = s ? t.checked : !!l, t.defaultChecked = !!l, i != null && typeof i != "function" && typeof i != "symbol" && typeof i != "boolean" && (t.name = i), q6(t);
  }
  function B6(t, e, a) {
    e === "number" && f5(t.ownerDocument) === t || t.defaultValue === "" + a || (t.defaultValue = "" + a);
  }
  function zt(t, e, a, l) {
    if (t = t.options, e) {
      e = {};
      for (var n = 0; n < a.length; n++)
        e["$" + a[n]] = !0;
      for (a = 0; a < t.length; a++)
        n = e.hasOwnProperty("$" + t[a].value), t[a].selected !== n && (t[a].selected = n), n && l && (t[a].defaultSelected = !0);
    } else {
      for (a = "" + O2(a), e = null, n = 0; n < t.length; n++) {
        if (t[n].value === a) {
          t[n].selected = !0, l && (t[n].defaultSelected = !0);
          return;
        }
        e !== null || t[n].disabled || (e = t[n]);
      }
      e !== null && (e.selected = !0);
    }
  }
  function x7(t, e, a) {
    if (e != null && (e = "" + O2(e), e !== t.value && (t.value = e), a == null)) {
      t.defaultValue !== e && (t.defaultValue = e);
      return;
    }
    t.defaultValue = a != null ? "" + O2(a) : "";
  }
  function w7(t, e, a, l) {
    if (e == null) {
      if (l != null) {
        if (a != null) throw Error(r(92));
        if (B1(l)) {
          if (1 < l.length) throw Error(r(93));
          l = l[0];
        }
        a = l;
      }
      a == null && (a = ""), e = a;
    }
    a = O2(e), t.defaultValue = a, l = t.textContent, l === a && l !== "" && l !== null && (t.value = l), q6(t);
  }
  function At(t, e) {
    if (e) {
      var a = t.firstChild;
      if (a && a === t.lastChild && a.nodeType === 3) {
        a.nodeValue = e;
        return;
      }
    }
    t.textContent = e;
  }
  var Gn = new Set(
    "animationIterationCount aspectRatio borderImageOutset borderImageSlice borderImageWidth boxFlex boxFlexGroup boxOrdinalGroup columnCount columns flex flexGrow flexPositive flexShrink flexNegative flexOrder gridArea gridRow gridRowEnd gridRowSpan gridRowStart gridColumn gridColumnEnd gridColumnSpan gridColumnStart fontWeight lineClamp lineHeight opacity order orphans scale tabSize widows zIndex zoom fillOpacity floodOpacity stopOpacity strokeDasharray strokeDashoffset strokeMiterlimit strokeOpacity strokeWidth MozAnimationIterationCount MozBoxFlex MozBoxFlexGroup MozLineClamp msAnimationIterationCount msFlex msZoom msFlexGrow msFlexNegative msFlexOrder msFlexPositive msFlexShrink msGridColumn msGridColumnSpan msGridRow msGridRowSpan WebkitAnimationIterationCount WebkitBoxFlex WebKitBoxFlexGroup WebkitBoxOrdinalGroup WebkitColumnCount WebkitColumns WebkitFlex WebkitFlexGrow WebkitFlexPositive WebkitFlexShrink WebkitLineClamp".split(
      " "
    )
  );
  function M7(t, e, a) {
    var l = e.indexOf("--") === 0;
    a == null || typeof a == "boolean" || a === "" ? l ? t.setProperty(e, "") : e === "float" ? t.cssFloat = "" : t[e] = "" : l ? t.setProperty(e, a) : typeof a != "number" || a === 0 || Gn.has(e) ? e === "float" ? t.cssFloat = a : t[e] = ("" + a).trim() : t[e] = a + "px";
  }
  function z7(t, e, a) {
    if (e != null && typeof e != "object")
      throw Error(r(62));
    if (t = t.style, a != null) {
      for (var l in a)
        !a.hasOwnProperty(l) || e != null && e.hasOwnProperty(l) || (l.indexOf("--") === 0 ? t.setProperty(l, "") : l === "float" ? t.cssFloat = "" : t[l] = "");
      for (var n in e)
        l = e[n], e.hasOwnProperty(n) && a[n] !== l && M7(t, n, l);
    } else
      for (var u in e)
        e.hasOwnProperty(u) && M7(t, u, e[u]);
  }
  function Y6(t) {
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
  var Zn = /* @__PURE__ */ new Map([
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
  ]), Vn = /^[\u0000-\u001F ]*j[\r\n\t]*a[\r\n\t]*v[\r\n\t]*a[\r\n\t]*s[\r\n\t]*c[\r\n\t]*r[\r\n\t]*i[\r\n\t]*p[\r\n\t]*t[\r\n\t]*:/i;
  function o5(t) {
    return Vn.test("" + t) ? "javascript:throw new Error('React has blocked a javascript: URL as a security precaution.')" : t;
  }
  function u0() {
  }
  var L6 = null;
  function X6(t) {
    return t = t.target || t.srcElement || window, t.correspondingUseElement && (t = t.correspondingUseElement), t.nodeType === 3 ? t.parentNode : t;
  }
  var Tt = null, Et = null;
  function A7(t) {
    var e = xt(t);
    if (e && (t = e.stateNode)) {
      var a = t[h2] || null;
      t: switch (t = e.stateNode, e.type) {
        case "input":
          if (H6(
            t,
            a.value,
            a.defaultValue,
            a.defaultValue,
            a.checked,
            a.defaultChecked,
            a.type,
            a.name
          ), e = a.name, a.type === "radio" && e != null) {
            for (a = t; a.parentNode; ) a = a.parentNode;
            for (a = a.querySelectorAll(
              'input[name="' + j2(
                "" + e
              ) + '"][type="radio"]'
            ), e = 0; e < a.length; e++) {
              var l = a[e];
              if (l !== t && l.form === t.form) {
                var n = l[h2] || null;
                if (!n) throw Error(r(90));
                H6(
                  l,
                  n.value,
                  n.defaultValue,
                  n.defaultValue,
                  n.checked,
                  n.defaultChecked,
                  n.type,
                  n.name
                );
              }
            }
            for (e = 0; e < a.length; e++)
              l = a[e], l.form === t.form && v7(l);
          }
          break t;
        case "textarea":
          x7(t, a.value, a.defaultValue);
          break t;
        case "select":
          e = a.value, e != null && zt(t, !!a.multiple, e, !1);
      }
    }
  }
  var Q6 = !1;
  function T7(t, e, a) {
    if (Q6) return t(e, a);
    Q6 = !0;
    try {
      var l = t(e);
      return l;
    } finally {
      if (Q6 = !1, (Tt !== null || Et !== null) && (I5(), Tt && (e = Tt, t = Et, Et = Tt = null, A7(e), t)))
        for (e = 0; e < t.length; e++) A7(t[e]);
    }
  }
  function o4(t, e) {
    var a = t.stateNode;
    if (a === null) return null;
    var l = a[h2] || null;
    if (l === null) return null;
    a = l[e];
    t: switch (e) {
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
        (l = !l.disabled) || (t = t.type, l = !(t === "button" || t === "input" || t === "select" || t === "textarea")), t = !l;
        break t;
      default:
        t = !1;
    }
    if (t) return null;
    if (a && typeof a != "function")
      throw Error(
        r(231, e, typeof a)
      );
    return a;
  }
  var i0 = !(typeof window > "u" || typeof window.document > "u" || typeof window.document.createElement > "u"), G6 = !1;
  if (i0)
    try {
      var d4 = {};
      Object.defineProperty(d4, "passive", {
        get: function() {
          G6 = !0;
        }
      }), window.addEventListener("test", d4, d4), window.removeEventListener("test", d4, d4);
    } catch {
      G6 = !1;
    }
  var z0 = null, Z6 = null, d5 = null;
  function E7() {
    if (d5) return d5;
    var t, e = Z6, a = e.length, l, n = "value" in z0 ? z0.value : z0.textContent, u = n.length;
    for (t = 0; t < a && e[t] === n[t]; t++) ;
    var i = a - t;
    for (l = 1; l <= i && e[a - l] === n[u - l]; l++) ;
    return d5 = n.slice(t, 1 < l ? 1 - l : void 0);
  }
  function m5(t) {
    var e = t.keyCode;
    return "charCode" in t ? (t = t.charCode, t === 0 && e === 13 && (t = 13)) : t = e, t === 10 && (t = 13), 32 <= t || t === 13 ? t : 0;
  }
  function p5() {
    return !0;
  }
  function N7() {
    return !1;
  }
  function _2(t) {
    function e(a, l, n, u, i) {
      this._reactName = a, this._targetInst = n, this.type = l, this.nativeEvent = u, this.target = i, this.currentTarget = null;
      for (var s in t)
        t.hasOwnProperty(s) && (a = t[s], this[s] = a ? a(u) : u[s]);
      return this.isDefaultPrevented = (u.defaultPrevented != null ? u.defaultPrevented : u.returnValue === !1) ? p5 : N7, this.isPropagationStopped = N7, this;
    }
    return O(e.prototype, {
      preventDefault: function() {
        this.defaultPrevented = !0;
        var a = this.nativeEvent;
        a && (a.preventDefault ? a.preventDefault() : typeof a.returnValue != "unknown" && (a.returnValue = !1), this.isDefaultPrevented = p5);
      },
      stopPropagation: function() {
        var a = this.nativeEvent;
        a && (a.stopPropagation ? a.stopPropagation() : typeof a.cancelBubble != "unknown" && (a.cancelBubble = !0), this.isPropagationStopped = p5);
      },
      persist: function() {
      },
      isPersistent: p5
    }), e;
  }
  var tt = {
    eventPhase: 0,
    bubbles: 0,
    cancelable: 0,
    timeStamp: function(t) {
      return t.timeStamp || Date.now();
    },
    defaultPrevented: 0,
    isTrusted: 0
  }, b5 = _2(tt), m4 = O({}, tt, { view: 0, detail: 0 }), Kn = _2(m4), V6, K6, p4, h5 = O({}, m4, {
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
    getModifierState: k6,
    button: 0,
    buttons: 0,
    relatedTarget: function(t) {
      return t.relatedTarget === void 0 ? t.fromElement === t.srcElement ? t.toElement : t.fromElement : t.relatedTarget;
    },
    movementX: function(t) {
      return "movementX" in t ? t.movementX : (t !== p4 && (p4 && t.type === "mousemove" ? (V6 = t.screenX - p4.screenX, K6 = t.screenY - p4.screenY) : K6 = V6 = 0, p4 = t), V6);
    },
    movementY: function(t) {
      return "movementY" in t ? t.movementY : K6;
    }
  }), D7 = _2(h5), Jn = O({}, h5, { dataTransfer: 0 }), kn = _2(Jn), $n = O({}, m4, { relatedTarget: 0 }), J6 = _2($n), Wn = O({}, tt, {
    animationName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), Fn = _2(Wn), In = O({}, tt, {
    clipboardData: function(t) {
      return "clipboardData" in t ? t.clipboardData : window.clipboardData;
    }
  }), Pn = _2(In), t9 = O({}, tt, { data: 0 }), O7 = _2(t9), e9 = {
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
  }, a9 = {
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
  }, l9 = {
    Alt: "altKey",
    Control: "ctrlKey",
    Meta: "metaKey",
    Shift: "shiftKey"
  };
  function n9(t) {
    var e = this.nativeEvent;
    return e.getModifierState ? e.getModifierState(t) : (t = l9[t]) ? !!e[t] : !1;
  }
  function k6() {
    return n9;
  }
  var u9 = O({}, m4, {
    key: function(t) {
      if (t.key) {
        var e = e9[t.key] || t.key;
        if (e !== "Unidentified") return e;
      }
      return t.type === "keypress" ? (t = m5(t), t === 13 ? "Enter" : String.fromCharCode(t)) : t.type === "keydown" || t.type === "keyup" ? a9[t.keyCode] || "Unidentified" : "";
    },
    code: 0,
    location: 0,
    ctrlKey: 0,
    shiftKey: 0,
    altKey: 0,
    metaKey: 0,
    repeat: 0,
    locale: 0,
    getModifierState: k6,
    charCode: function(t) {
      return t.type === "keypress" ? m5(t) : 0;
    },
    keyCode: function(t) {
      return t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    },
    which: function(t) {
      return t.type === "keypress" ? m5(t) : t.type === "keydown" || t.type === "keyup" ? t.keyCode : 0;
    }
  }), i9 = _2(u9), c9 = O({}, h5, {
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
  }), j7 = _2(c9), s9 = O({}, m4, {
    touches: 0,
    targetTouches: 0,
    changedTouches: 0,
    altKey: 0,
    metaKey: 0,
    ctrlKey: 0,
    shiftKey: 0,
    getModifierState: k6
  }), r9 = _2(s9), f9 = O({}, tt, {
    propertyName: 0,
    elapsedTime: 0,
    pseudoElement: 0
  }), o9 = _2(f9), d9 = O({}, h5, {
    deltaX: function(t) {
      return "deltaX" in t ? t.deltaX : "wheelDeltaX" in t ? -t.wheelDeltaX : 0;
    },
    deltaY: function(t) {
      return "deltaY" in t ? t.deltaY : "wheelDeltaY" in t ? -t.wheelDeltaY : "wheelDelta" in t ? -t.wheelDelta : 0;
    },
    deltaZ: 0,
    deltaMode: 0
  }), m9 = _2(d9), p9 = O({}, tt, {
    newState: 0,
    oldState: 0
  }), b9 = _2(p9), h9 = [9, 13, 27, 32], $6 = i0 && "CompositionEvent" in window, b4 = null;
  i0 && "documentMode" in document && (b4 = document.documentMode);
  var _9 = i0 && "TextEvent" in window && !b4, C7 = i0 && (!$6 || b4 && 8 < b4 && 11 >= b4), U7 = " ", R7 = !1;
  function q7(t, e) {
    switch (t) {
      case "keyup":
        return h9.indexOf(e.keyCode) !== -1;
      case "keydown":
        return e.keyCode !== 229;
      case "keypress":
      case "mousedown":
      case "focusout":
        return !0;
      default:
        return !1;
    }
  }
  function H7(t) {
    return t = t.detail, typeof t == "object" && "data" in t ? t.data : null;
  }
  var Nt = !1;
  function y9(t, e) {
    switch (t) {
      case "compositionend":
        return H7(e);
      case "keypress":
        return e.which !== 32 ? null : (R7 = !0, U7);
      case "textInput":
        return t = e.data, t === U7 && R7 ? null : t;
      default:
        return null;
    }
  }
  function g9(t, e) {
    if (Nt)
      return t === "compositionend" || !$6 && q7(t, e) ? (t = E7(), d5 = Z6 = z0 = null, Nt = !1, t) : null;
    switch (t) {
      case "paste":
        return null;
      case "keypress":
        if (!(e.ctrlKey || e.altKey || e.metaKey) || e.ctrlKey && e.altKey) {
          if (e.char && 1 < e.char.length)
            return e.char;
          if (e.which) return String.fromCharCode(e.which);
        }
        return null;
      case "compositionend":
        return C7 && e.locale !== "ko" ? null : e.data;
      default:
        return null;
    }
  }
  var v9 = {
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
  function B7(t) {
    var e = t && t.nodeName && t.nodeName.toLowerCase();
    return e === "input" ? !!v9[t.type] : e === "textarea";
  }
  function Y7(t, e, a, l) {
    Tt ? Et ? Et.push(l) : Et = [l] : Tt = l, e = u6(e, "onChange"), 0 < e.length && (a = new b5(
      "onChange",
      "change",
      null,
      a,
      l
    ), t.push({ event: a, listeners: e }));
  }
  var h4 = null, _4 = null;
  function S9(t) {
    S8(t, 0);
  }
  function _5(t) {
    var e = f4(t);
    if (v7(e)) return t;
  }
  function L7(t, e) {
    if (t === "change") return e;
  }
  var X7 = !1;
  if (i0) {
    var W6;
    if (i0) {
      var F6 = "oninput" in document;
      if (!F6) {
        var Q7 = document.createElement("div");
        Q7.setAttribute("oninput", "return;"), F6 = typeof Q7.oninput == "function";
      }
      W6 = F6;
    } else W6 = !1;
    X7 = W6 && (!document.documentMode || 9 < document.documentMode);
  }
  function G7() {
    h4 && (h4.detachEvent("onpropertychange", Z7), _4 = h4 = null);
  }
  function Z7(t) {
    if (t.propertyName === "value" && _5(_4)) {
      var e = [];
      Y7(
        e,
        _4,
        t,
        X6(t)
      ), T7(S9, e);
    }
  }
  function x9(t, e, a) {
    t === "focusin" ? (G7(), h4 = e, _4 = a, h4.attachEvent("onpropertychange", Z7)) : t === "focusout" && G7();
  }
  function w9(t) {
    if (t === "selectionchange" || t === "keyup" || t === "keydown")
      return _5(_4);
  }
  function M9(t, e) {
    if (t === "click") return _5(e);
  }
  function z9(t, e) {
    if (t === "input" || t === "change")
      return _5(e);
  }
  function A9(t, e) {
    return t === e && (t !== 0 || 1 / t === 1 / e) || t !== t && e !== e;
  }
  var M2 = typeof Object.is == "function" ? Object.is : A9;
  function y4(t, e) {
    if (M2(t, e)) return !0;
    if (typeof t != "object" || t === null || typeof e != "object" || e === null)
      return !1;
    var a = Object.keys(t), l = Object.keys(e);
    if (a.length !== l.length) return !1;
    for (l = 0; l < a.length; l++) {
      var n = a[l];
      if (!J2.call(e, n) || !M2(t[n], e[n]))
        return !1;
    }
    return !0;
  }
  function V7(t) {
    for (; t && t.firstChild; ) t = t.firstChild;
    return t;
  }
  function K7(t, e) {
    var a = V7(t);
    t = 0;
    for (var l; a; ) {
      if (a.nodeType === 3) {
        if (l = t + a.textContent.length, t <= e && l >= e)
          return { node: a, offset: e - t };
        t = l;
      }
      t: {
        for (; a; ) {
          if (a.nextSibling) {
            a = a.nextSibling;
            break t;
          }
          a = a.parentNode;
        }
        a = void 0;
      }
      a = V7(a);
    }
  }
  function J7(t, e) {
    return t && e ? t === e ? !0 : t && t.nodeType === 3 ? !1 : e && e.nodeType === 3 ? J7(t, e.parentNode) : "contains" in t ? t.contains(e) : t.compareDocumentPosition ? !!(t.compareDocumentPosition(e) & 16) : !1 : !1;
  }
  function k7(t) {
    t = t != null && t.ownerDocument != null && t.ownerDocument.defaultView != null ? t.ownerDocument.defaultView : window;
    for (var e = f5(t.document); e instanceof t.HTMLIFrameElement; ) {
      try {
        var a = typeof e.contentWindow.location.href == "string";
      } catch {
        a = !1;
      }
      if (a) t = e.contentWindow;
      else break;
      e = f5(t.document);
    }
    return e;
  }
  function I6(t) {
    var e = t && t.nodeName && t.nodeName.toLowerCase();
    return e && (e === "input" && (t.type === "text" || t.type === "search" || t.type === "tel" || t.type === "url" || t.type === "password") || e === "textarea" || t.contentEditable === "true");
  }
  var T9 = i0 && "documentMode" in document && 11 >= document.documentMode, Dt = null, P6 = null, g4 = null, t3 = !1;
  function $7(t, e, a) {
    var l = a.window === a ? a.document : a.nodeType === 9 ? a : a.ownerDocument;
    t3 || Dt == null || Dt !== f5(l) || (l = Dt, "selectionStart" in l && I6(l) ? l = { start: l.selectionStart, end: l.selectionEnd } : (l = (l.ownerDocument && l.ownerDocument.defaultView || window).getSelection(), l = {
      anchorNode: l.anchorNode,
      anchorOffset: l.anchorOffset,
      focusNode: l.focusNode,
      focusOffset: l.focusOffset
    }), g4 && y4(g4, l) || (g4 = l, l = u6(P6, "onSelect"), 0 < l.length && (e = new b5(
      "onSelect",
      "select",
      null,
      e,
      a
    ), t.push({ event: e, listeners: l }), e.target = Dt)));
  }
  function et(t, e) {
    var a = {};
    return a[t.toLowerCase()] = e.toLowerCase(), a["Webkit" + t] = "webkit" + e, a["Moz" + t] = "moz" + e, a;
  }
  var Ot = {
    animationend: et("Animation", "AnimationEnd"),
    animationiteration: et("Animation", "AnimationIteration"),
    animationstart: et("Animation", "AnimationStart"),
    transitionrun: et("Transition", "TransitionRun"),
    transitionstart: et("Transition", "TransitionStart"),
    transitioncancel: et("Transition", "TransitionCancel"),
    transitionend: et("Transition", "TransitionEnd")
  }, e3 = {}, W7 = {};
  i0 && (W7 = document.createElement("div").style, "AnimationEvent" in window || (delete Ot.animationend.animation, delete Ot.animationiteration.animation, delete Ot.animationstart.animation), "TransitionEvent" in window || delete Ot.transitionend.transition);
  function at(t) {
    if (e3[t]) return e3[t];
    if (!Ot[t]) return t;
    var e = Ot[t], a;
    for (a in e)
      if (e.hasOwnProperty(a) && a in W7)
        return e3[t] = e[a];
    return t;
  }
  var F7 = at("animationend"), I7 = at("animationiteration"), P7 = at("animationstart"), E9 = at("transitionrun"), N9 = at("transitionstart"), D9 = at("transitioncancel"), ta = at("transitionend"), ea = /* @__PURE__ */ new Map(), a3 = "abort auxClick beforeToggle cancel canPlay canPlayThrough click close contextMenu copy cut drag dragEnd dragEnter dragExit dragLeave dragOver dragStart drop durationChange emptied encrypted ended error gotPointerCapture input invalid keyDown keyPress keyUp load loadedData loadedMetadata loadStart lostPointerCapture mouseDown mouseMove mouseOut mouseOver mouseUp paste pause play playing pointerCancel pointerDown pointerMove pointerOut pointerOver pointerUp progress rateChange reset resize seeked seeking stalled submit suspend timeUpdate touchCancel touchEnd touchStart volumeChange scroll toggle touchMove waiting wheel".split(
    " "
  );
  a3.push("scrollEnd");
  function G2(t, e) {
    ea.set(t, e), P0(e, [t]);
  }
  var y5 = typeof reportError == "function" ? reportError : function(t) {
    if (typeof window == "object" && typeof window.ErrorEvent == "function") {
      var e = new window.ErrorEvent("error", {
        bubbles: !0,
        cancelable: !0,
        message: typeof t == "object" && t !== null && typeof t.message == "string" ? String(t.message) : String(t),
        error: t
      });
      if (!window.dispatchEvent(e)) return;
    } else if (typeof process == "object" && typeof process.emit == "function") {
      process.emit("uncaughtException", t);
      return;
    }
    console.error(t);
  }, C2 = [], jt = 0, l3 = 0;
  function g5() {
    for (var t = jt, e = l3 = jt = 0; e < t; ) {
      var a = C2[e];
      C2[e++] = null;
      var l = C2[e];
      C2[e++] = null;
      var n = C2[e];
      C2[e++] = null;
      var u = C2[e];
      if (C2[e++] = null, l !== null && n !== null) {
        var i = l.pending;
        i === null ? n.next = n : (n.next = i.next, i.next = n), l.pending = n;
      }
      u !== 0 && aa(a, n, u);
    }
  }
  function v5(t, e, a, l) {
    C2[jt++] = t, C2[jt++] = e, C2[jt++] = a, C2[jt++] = l, l3 |= l, t.lanes |= l, t = t.alternate, t !== null && (t.lanes |= l);
  }
  function n3(t, e, a, l) {
    return v5(t, e, a, l), S5(t);
  }
  function lt(t, e) {
    return v5(t, null, null, e), S5(t);
  }
  function aa(t, e, a) {
    t.lanes |= a;
    var l = t.alternate;
    l !== null && (l.lanes |= a);
    for (var n = !1, u = t.return; u !== null; )
      u.childLanes |= a, l = u.alternate, l !== null && (l.childLanes |= a), u.tag === 22 && (t = u.stateNode, t === null || t._visibility & 1 || (n = !0)), t = u, u = u.return;
    return t.tag === 3 ? (u = t.stateNode, n && e !== null && (n = 31 - m2(a), t = u.hiddenUpdates, l = t[n], l === null ? t[n] = [e] : l.push(e), e.lane = a | 536870912), u) : null;
  }
  function S5(t) {
    if (50 < X4)
      throw X4 = 0, me = null, Error(r(185));
    for (var e = t.return; e !== null; )
      t = e, e = t.return;
    return t.tag === 3 ? t.stateNode : null;
  }
  var Ct = {};
  function O9(t, e, a, l) {
    this.tag = t, this.key = a, this.sibling = this.child = this.return = this.stateNode = this.type = this.elementType = null, this.index = 0, this.refCleanup = this.ref = null, this.pendingProps = e, this.dependencies = this.memoizedState = this.updateQueue = this.memoizedProps = null, this.mode = l, this.subtreeFlags = this.flags = 0, this.deletions = null, this.childLanes = this.lanes = 0, this.alternate = null;
  }
  function z2(t, e, a, l) {
    return new O9(t, e, a, l);
  }
  function u3(t) {
    return t = t.prototype, !(!t || !t.isReactComponent);
  }
  function c0(t, e) {
    var a = t.alternate;
    return a === null ? (a = z2(
      t.tag,
      e,
      t.key,
      t.mode
    ), a.elementType = t.elementType, a.type = t.type, a.stateNode = t.stateNode, a.alternate = t, t.alternate = a) : (a.pendingProps = e, a.type = t.type, a.flags = 0, a.subtreeFlags = 0, a.deletions = null), a.flags = t.flags & 65011712, a.childLanes = t.childLanes, a.lanes = t.lanes, a.child = t.child, a.memoizedProps = t.memoizedProps, a.memoizedState = t.memoizedState, a.updateQueue = t.updateQueue, e = t.dependencies, a.dependencies = e === null ? null : { lanes: e.lanes, firstContext: e.firstContext }, a.sibling = t.sibling, a.index = t.index, a.ref = t.ref, a.refCleanup = t.refCleanup, a;
  }
  function la(t, e) {
    t.flags &= 65011714;
    var a = t.alternate;
    return a === null ? (t.childLanes = 0, t.lanes = e, t.child = null, t.subtreeFlags = 0, t.memoizedProps = null, t.memoizedState = null, t.updateQueue = null, t.dependencies = null, t.stateNode = null) : (t.childLanes = a.childLanes, t.lanes = a.lanes, t.child = a.child, t.subtreeFlags = 0, t.deletions = null, t.memoizedProps = a.memoizedProps, t.memoizedState = a.memoizedState, t.updateQueue = a.updateQueue, t.type = a.type, e = a.dependencies, t.dependencies = e === null ? null : {
      lanes: e.lanes,
      firstContext: e.firstContext
    }), t;
  }
  function x5(t, e, a, l, n, u) {
    var i = 0;
    if (l = t, typeof t == "function") u3(t) && (i = 1);
    else if (typeof t == "string")
      i = qu(
        t,
        a,
        B.current
      ) ? 26 : t === "html" || t === "head" || t === "body" ? 27 : 5;
    else
      t: switch (t) {
        case d1:
          return t = z2(31, a, e, n), t.elementType = d1, t.lanes = u, t;
        case W:
          return nt(a.children, n, u, e);
        case e1:
          i = 8, n |= 24;
          break;
        case F:
          return t = z2(12, a, e, n | 2), t.elementType = F, t.lanes = u, t;
        case g1:
          return t = z2(13, a, e, n), t.elementType = g1, t.lanes = u, t;
        case u1:
          return t = z2(19, a, e, n), t.elementType = u1, t.lanes = u, t;
        default:
          if (typeof t == "object" && t !== null)
            switch (t.$$typeof) {
              case l1:
                i = 10;
                break t;
              case _1:
                i = 9;
                break t;
              case I:
                i = 11;
                break t;
              case $:
                i = 14;
                break t;
              case a1:
                i = 16, l = null;
                break t;
            }
          i = 29, a = Error(
            r(130, t === null ? "null" : typeof t, "")
          ), l = null;
      }
    return e = z2(i, a, e, n), e.elementType = t, e.type = l, e.lanes = u, e;
  }
  function nt(t, e, a, l) {
    return t = z2(7, t, l, e), t.lanes = a, t;
  }
  function i3(t, e, a) {
    return t = z2(6, t, null, e), t.lanes = a, t;
  }
  function na(t) {
    var e = z2(18, null, null, 0);
    return e.stateNode = t, e;
  }
  function c3(t, e, a) {
    return e = z2(
      4,
      t.children !== null ? t.children : [],
      t.key,
      e
    ), e.lanes = a, e.stateNode = {
      containerInfo: t.containerInfo,
      pendingChildren: null,
      implementation: t.implementation
    }, e;
  }
  var ua = /* @__PURE__ */ new WeakMap();
  function U2(t, e) {
    if (typeof t == "object" && t !== null) {
      var a = ua.get(t);
      return a !== void 0 ? a : (e = {
        value: t,
        source: e,
        stack: Q2(e)
      }, ua.set(t, e), e);
    }
    return {
      value: t,
      source: e,
      stack: Q2(e)
    };
  }
  var Ut = [], Rt = 0, w5 = null, v4 = 0, R2 = [], q2 = 0, A0 = null, W2 = 1, F2 = "";
  function s0(t, e) {
    Ut[Rt++] = v4, Ut[Rt++] = w5, w5 = t, v4 = e;
  }
  function ia(t, e, a) {
    R2[q2++] = W2, R2[q2++] = F2, R2[q2++] = A0, A0 = t;
    var l = W2;
    t = F2;
    var n = 32 - m2(l) - 1;
    l &= ~(1 << n), a += 1;
    var u = 32 - m2(e) + n;
    if (30 < u) {
      var i = n - n % 5;
      u = (l & (1 << i) - 1).toString(32), l >>= i, n -= i, W2 = 1 << 32 - m2(e) + n | a << n | l, F2 = u + t;
    } else
      W2 = 1 << u | a << n | l, F2 = t;
  }
  function s3(t) {
    t.return !== null && (s0(t, 1), ia(t, 1, 0));
  }
  function r3(t) {
    for (; t === w5; )
      w5 = Ut[--Rt], Ut[Rt] = null, v4 = Ut[--Rt], Ut[Rt] = null;
    for (; t === A0; )
      A0 = R2[--q2], R2[q2] = null, F2 = R2[--q2], R2[q2] = null, W2 = R2[--q2], R2[q2] = null;
  }
  function ca(t, e) {
    R2[q2++] = W2, R2[q2++] = F2, R2[q2++] = A0, W2 = e.id, F2 = e.overflow, A0 = t;
  }
  var u2 = null, L1 = null, h1 = !1, T0 = null, H2 = !1, f3 = Error(r(519));
  function E0(t) {
    var e = Error(
      r(
        418,
        1 < arguments.length && arguments[1] !== void 0 && arguments[1] ? "text" : "HTML",
        ""
      )
    );
    throw S4(U2(e, t)), f3;
  }
  function sa(t) {
    var e = t.stateNode, a = t.type, l = t.memoizedProps;
    switch (e[n2] = t, e[h2] = l, a) {
      case "dialog":
        o1("cancel", e), o1("close", e);
        break;
      case "iframe":
      case "object":
      case "embed":
        o1("load", e);
        break;
      case "video":
      case "audio":
        for (a = 0; a < G4.length; a++)
          o1(G4[a], e);
        break;
      case "source":
        o1("error", e);
        break;
      case "img":
      case "image":
      case "link":
        o1("error", e), o1("load", e);
        break;
      case "details":
        o1("toggle", e);
        break;
      case "input":
        o1("invalid", e), S7(
          e,
          l.value,
          l.defaultValue,
          l.checked,
          l.defaultChecked,
          l.type,
          l.name,
          !0
        );
        break;
      case "select":
        o1("invalid", e);
        break;
      case "textarea":
        o1("invalid", e), w7(e, l.value, l.defaultValue, l.children);
    }
    a = l.children, typeof a != "string" && typeof a != "number" && typeof a != "bigint" || e.textContent === "" + a || l.suppressHydrationWarning === !0 || z8(e.textContent, a) ? (l.popover != null && (o1("beforetoggle", e), o1("toggle", e)), l.onScroll != null && o1("scroll", e), l.onScrollEnd != null && o1("scrollend", e), l.onClick != null && (e.onclick = u0), e = !0) : e = !1, e || E0(t, !0);
  }
  function ra(t) {
    for (u2 = t.return; u2; )
      switch (u2.tag) {
        case 5:
        case 31:
        case 13:
          H2 = !1;
          return;
        case 27:
        case 3:
          H2 = !0;
          return;
        default:
          u2 = u2.return;
      }
  }
  function qt(t) {
    if (t !== u2) return !1;
    if (!h1) return ra(t), h1 = !0, !1;
    var e = t.tag, a;
    if ((a = e !== 3 && e !== 27) && ((a = e === 5) && (a = t.type, a = !(a !== "form" && a !== "button") || Ee(t.type, t.memoizedProps)), a = !a), a && L1 && E0(t), ra(t), e === 13) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(r(317));
      L1 = U8(t);
    } else if (e === 31) {
      if (t = t.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(r(317));
      L1 = U8(t);
    } else
      e === 27 ? (e = L1, Q0(t.type) ? (t = Ce, Ce = null, L1 = t) : L1 = e) : L1 = u2 ? Y2(t.stateNode.nextSibling) : null;
    return !0;
  }
  function ut() {
    L1 = u2 = null, h1 = !1;
  }
  function o3() {
    var t = T0;
    return t !== null && (S2 === null ? S2 = t : S2.push.apply(
      S2,
      t
    ), T0 = null), t;
  }
  function S4(t) {
    T0 === null ? T0 = [t] : T0.push(t);
  }
  var d3 = b(null), it = null, r0 = null;
  function N0(t, e, a) {
    H(d3, e._currentValue), e._currentValue = a;
  }
  function f0(t) {
    t._currentValue = d3.current, N(d3);
  }
  function m3(t, e, a) {
    for (; t !== null; ) {
      var l = t.alternate;
      if ((t.childLanes & e) !== e ? (t.childLanes |= e, l !== null && (l.childLanes |= e)) : l !== null && (l.childLanes & e) !== e && (l.childLanes |= e), t === a) break;
      t = t.return;
    }
  }
  function p3(t, e, a, l) {
    var n = t.child;
    for (n !== null && (n.return = t); n !== null; ) {
      var u = n.dependencies;
      if (u !== null) {
        var i = n.child;
        u = u.firstContext;
        t: for (; u !== null; ) {
          var s = u;
          u = n;
          for (var o = 0; o < e.length; o++)
            if (s.context === e[o]) {
              u.lanes |= a, s = u.alternate, s !== null && (s.lanes |= a), m3(
                u.return,
                a,
                t
              ), l || (i = null);
              break t;
            }
          u = s.next;
        }
      } else if (n.tag === 18) {
        if (i = n.return, i === null) throw Error(r(341));
        i.lanes |= a, u = i.alternate, u !== null && (u.lanes |= a), m3(i, a, t), i = null;
      } else i = n.child;
      if (i !== null) i.return = n;
      else
        for (i = n; i !== null; ) {
          if (i === t) {
            i = null;
            break;
          }
          if (n = i.sibling, n !== null) {
            n.return = i.return, i = n;
            break;
          }
          i = i.return;
        }
      n = i;
    }
  }
  function Ht(t, e, a, l) {
    t = null;
    for (var n = e, u = !1; n !== null; ) {
      if (!u) {
        if ((n.flags & 524288) !== 0) u = !0;
        else if ((n.flags & 262144) !== 0) break;
      }
      if (n.tag === 10) {
        var i = n.alternate;
        if (i === null) throw Error(r(387));
        if (i = i.memoizedProps, i !== null) {
          var s = n.type;
          M2(n.pendingProps.value, i.value) || (t !== null ? t.push(s) : t = [s]);
        }
      } else if (n === r1.current) {
        if (i = n.alternate, i === null) throw Error(r(387));
        i.memoizedState.memoizedState !== n.memoizedState.memoizedState && (t !== null ? t.push(k4) : t = [k4]);
      }
      n = n.return;
    }
    t !== null && p3(
      e,
      t,
      a,
      l
    ), e.flags |= 262144;
  }
  function M5(t) {
    for (t = t.firstContext; t !== null; ) {
      if (!M2(
        t.context._currentValue,
        t.memoizedValue
      ))
        return !0;
      t = t.next;
    }
    return !1;
  }
  function ct(t) {
    it = t, r0 = null, t = t.dependencies, t !== null && (t.firstContext = null);
  }
  function i2(t) {
    return fa(it, t);
  }
  function z5(t, e) {
    return it === null && ct(t), fa(t, e);
  }
  function fa(t, e) {
    var a = e._currentValue;
    if (e = { context: e, memoizedValue: a, next: null }, r0 === null) {
      if (t === null) throw Error(r(308));
      r0 = e, t.dependencies = { lanes: 0, firstContext: e }, t.flags |= 524288;
    } else r0 = r0.next = e;
    return a;
  }
  var j9 = typeof AbortController < "u" ? AbortController : function() {
    var t = [], e = this.signal = {
      aborted: !1,
      addEventListener: function(a, l) {
        t.push(l);
      }
    };
    this.abort = function() {
      e.aborted = !0, t.forEach(function(a) {
        return a();
      });
    };
  }, C9 = c.unstable_scheduleCallback, U9 = c.unstable_NormalPriority, J1 = {
    $$typeof: l1,
    Consumer: null,
    Provider: null,
    _currentValue: null,
    _currentValue2: null,
    _threadCount: 0
  };
  function b3() {
    return {
      controller: new j9(),
      data: /* @__PURE__ */ new Map(),
      refCount: 0
    };
  }
  function x4(t) {
    t.refCount--, t.refCount === 0 && C9(U9, function() {
      t.controller.abort();
    });
  }
  var w4 = null, h3 = 0, Bt = 0, Yt = null;
  function R9(t, e) {
    if (w4 === null) {
      var a = w4 = [];
      h3 = 0, Bt = ge(), Yt = {
        status: "pending",
        value: void 0,
        then: function(l) {
          a.push(l);
        }
      };
    }
    return h3++, e.then(oa, oa), e;
  }
  function oa() {
    if (--h3 === 0 && w4 !== null) {
      Yt !== null && (Yt.status = "fulfilled");
      var t = w4;
      w4 = null, Bt = 0, Yt = null;
      for (var e = 0; e < t.length; e++) (0, t[e])();
    }
  }
  function q9(t, e) {
    var a = [], l = {
      status: "pending",
      value: null,
      reason: null,
      then: function(n) {
        a.push(n);
      }
    };
    return t.then(
      function() {
        l.status = "fulfilled", l.value = e;
        for (var n = 0; n < a.length; n++) (0, a[n])(e);
      },
      function(n) {
        for (l.status = "rejected", l.reason = n, n = 0; n < a.length; n++)
          (0, a[n])(void 0);
      }
    ), l;
  }
  var da = A.S;
  A.S = function(t, e) {
    $l = d2(), typeof e == "object" && e !== null && typeof e.then == "function" && R9(t, e), da !== null && da(t, e);
  };
  var st = b(null);
  function _3() {
    var t = st.current;
    return t !== null ? t : q1.pooledCache;
  }
  function A5(t, e) {
    e === null ? H(st, st.current) : H(st, e.pool);
  }
  function ma() {
    var t = _3();
    return t === null ? null : { parent: J1._currentValue, pool: t };
  }
  var Lt = Error(r(460)), y3 = Error(r(474)), T5 = Error(r(542)), E5 = { then: function() {
  } };
  function pa(t) {
    return t = t.status, t === "fulfilled" || t === "rejected";
  }
  function ba(t, e, a) {
    switch (a = t[a], a === void 0 ? t.push(e) : a !== e && (e.then(u0, u0), e = a), e.status) {
      case "fulfilled":
        return e.value;
      case "rejected":
        throw t = e.reason, _a(t), t;
      default:
        if (typeof e.status == "string") e.then(u0, u0);
        else {
          if (t = q1, t !== null && 100 < t.shellSuspendCounter)
            throw Error(r(482));
          t = e, t.status = "pending", t.then(
            function(l) {
              if (e.status === "pending") {
                var n = e;
                n.status = "fulfilled", n.value = l;
              }
            },
            function(l) {
              if (e.status === "pending") {
                var n = e;
                n.status = "rejected", n.reason = l;
              }
            }
          );
        }
        switch (e.status) {
          case "fulfilled":
            return e.value;
          case "rejected":
            throw t = e.reason, _a(t), t;
        }
        throw ft = e, Lt;
    }
  }
  function rt(t) {
    try {
      var e = t._init;
      return e(t._payload);
    } catch (a) {
      throw a !== null && typeof a == "object" && typeof a.then == "function" ? (ft = a, Lt) : a;
    }
  }
  var ft = null;
  function ha() {
    if (ft === null) throw Error(r(459));
    var t = ft;
    return ft = null, t;
  }
  function _a(t) {
    if (t === Lt || t === T5)
      throw Error(r(483));
  }
  var Xt = null, M4 = 0;
  function N5(t) {
    var e = M4;
    return M4 += 1, Xt === null && (Xt = []), ba(Xt, t, e);
  }
  function z4(t, e) {
    e = e.props.ref, t.ref = e !== void 0 ? e : null;
  }
  function D5(t, e) {
    throw e.$$typeof === q ? Error(r(525)) : (t = Object.prototype.toString.call(e), Error(
      r(
        31,
        t === "[object Object]" ? "object with keys {" + Object.keys(e).join(", ") + "}" : t
      )
    ));
  }
  function ya(t) {
    function e(_, h) {
      if (t) {
        var v = _.deletions;
        v === null ? (_.deletions = [h], _.flags |= 16) : v.push(h);
      }
    }
    function a(_, h) {
      if (!t) return null;
      for (; h !== null; )
        e(_, h), h = h.sibling;
      return null;
    }
    function l(_) {
      for (var h = /* @__PURE__ */ new Map(); _ !== null; )
        _.key !== null ? h.set(_.key, _) : h.set(_.index, _), _ = _.sibling;
      return h;
    }
    function n(_, h) {
      return _ = c0(_, h), _.index = 0, _.sibling = null, _;
    }
    function u(_, h, v) {
      return _.index = v, t ? (v = _.alternate, v !== null ? (v = v.index, v < h ? (_.flags |= 67108866, h) : v) : (_.flags |= 67108866, h)) : (_.flags |= 1048576, h);
    }
    function i(_) {
      return t && _.alternate === null && (_.flags |= 67108866), _;
    }
    function s(_, h, v, E) {
      return h === null || h.tag !== 6 ? (h = i3(v, _.mode, E), h.return = _, h) : (h = n(h, v), h.return = _, h);
    }
    function o(_, h, v, E) {
      var k = v.type;
      return k === W ? T(
        _,
        h,
        v.props.children,
        E,
        v.key
      ) : h !== null && (h.elementType === k || typeof k == "object" && k !== null && k.$$typeof === a1 && rt(k) === h.type) ? (h = n(h, v.props), z4(h, v), h.return = _, h) : (h = x5(
        v.type,
        v.key,
        v.props,
        null,
        _.mode,
        E
      ), z4(h, v), h.return = _, h);
    }
    function S(_, h, v, E) {
      return h === null || h.tag !== 4 || h.stateNode.containerInfo !== v.containerInfo || h.stateNode.implementation !== v.implementation ? (h = c3(v, _.mode, E), h.return = _, h) : (h = n(h, v.children || []), h.return = _, h);
    }
    function T(_, h, v, E, k) {
      return h === null || h.tag !== 7 ? (h = nt(
        v,
        _.mode,
        E,
        k
      ), h.return = _, h) : (h = n(h, v), h.return = _, h);
    }
    function j(_, h, v) {
      if (typeof h == "string" && h !== "" || typeof h == "number" || typeof h == "bigint")
        return h = i3(
          "" + h,
          _.mode,
          v
        ), h.return = _, h;
      if (typeof h == "object" && h !== null) {
        switch (h.$$typeof) {
          case t1:
            return v = x5(
              h.type,
              h.key,
              h.props,
              null,
              _.mode,
              v
            ), z4(v, h), v.return = _, v;
          case L:
            return h = c3(
              h,
              _.mode,
              v
            ), h.return = _, h;
          case a1:
            return h = rt(h), j(_, h, v);
        }
        if (B1(h) || m1(h))
          return h = nt(
            h,
            _.mode,
            v,
            null
          ), h.return = _, h;
        if (typeof h.then == "function")
          return j(_, N5(h), v);
        if (h.$$typeof === l1)
          return j(
            _,
            z5(_, h),
            v
          );
        D5(_, h);
      }
      return null;
    }
    function w(_, h, v, E) {
      var k = h !== null ? h.key : null;
      if (typeof v == "string" && v !== "" || typeof v == "number" || typeof v == "bigint")
        return k !== null ? null : s(_, h, "" + v, E);
      if (typeof v == "object" && v !== null) {
        switch (v.$$typeof) {
          case t1:
            return v.key === k ? o(_, h, v, E) : null;
          case L:
            return v.key === k ? S(_, h, v, E) : null;
          case a1:
            return v = rt(v), w(_, h, v, E);
        }
        if (B1(v) || m1(v))
          return k !== null ? null : T(_, h, v, E, null);
        if (typeof v.then == "function")
          return w(
            _,
            h,
            N5(v),
            E
          );
        if (v.$$typeof === l1)
          return w(
            _,
            h,
            z5(_, v),
            E
          );
        D5(_, v);
      }
      return null;
    }
    function z(_, h, v, E, k) {
      if (typeof E == "string" && E !== "" || typeof E == "number" || typeof E == "bigint")
        return _ = _.get(v) || null, s(h, _, "" + E, k);
      if (typeof E == "object" && E !== null) {
        switch (E.$$typeof) {
          case t1:
            return _ = _.get(
              E.key === null ? v : E.key
            ) || null, o(h, _, E, k);
          case L:
            return _ = _.get(
              E.key === null ? v : E.key
            ) || null, S(h, _, E, k);
          case a1:
            return E = rt(E), z(
              _,
              h,
              v,
              E,
              k
            );
        }
        if (B1(E) || m1(E))
          return _ = _.get(v) || null, T(h, _, E, k, null);
        if (typeof E.then == "function")
          return z(
            _,
            h,
            v,
            N5(E),
            k
          );
        if (E.$$typeof === l1)
          return z(
            _,
            h,
            v,
            z5(h, E),
            k
          );
        D5(h, E);
      }
      return null;
    }
    function G(_, h, v, E) {
      for (var k = null, M1 = null, Z = h, c1 = h = 0, b1 = null; Z !== null && c1 < v.length; c1++) {
        Z.index > c1 ? (b1 = Z, Z = null) : b1 = Z.sibling;
        var z1 = w(
          _,
          Z,
          v[c1],
          E
        );
        if (z1 === null) {
          Z === null && (Z = b1);
          break;
        }
        t && Z && z1.alternate === null && e(_, Z), h = u(z1, h, c1), M1 === null ? k = z1 : M1.sibling = z1, M1 = z1, Z = b1;
      }
      if (c1 === v.length)
        return a(_, Z), h1 && s0(_, c1), k;
      if (Z === null) {
        for (; c1 < v.length; c1++)
          Z = j(_, v[c1], E), Z !== null && (h = u(
            Z,
            h,
            c1
          ), M1 === null ? k = Z : M1.sibling = Z, M1 = Z);
        return h1 && s0(_, c1), k;
      }
      for (Z = l(Z); c1 < v.length; c1++)
        b1 = z(
          Z,
          _,
          c1,
          v[c1],
          E
        ), b1 !== null && (t && b1.alternate !== null && Z.delete(
          b1.key === null ? c1 : b1.key
        ), h = u(
          b1,
          h,
          c1
        ), M1 === null ? k = b1 : M1.sibling = b1, M1 = b1);
      return t && Z.forEach(function(J0) {
        return e(_, J0);
      }), h1 && s0(_, c1), k;
    }
    function P(_, h, v, E) {
      if (v == null) throw Error(r(151));
      for (var k = null, M1 = null, Z = h, c1 = h = 0, b1 = null, z1 = v.next(); Z !== null && !z1.done; c1++, z1 = v.next()) {
        Z.index > c1 ? (b1 = Z, Z = null) : b1 = Z.sibling;
        var J0 = w(_, Z, z1.value, E);
        if (J0 === null) {
          Z === null && (Z = b1);
          break;
        }
        t && Z && J0.alternate === null && e(_, Z), h = u(J0, h, c1), M1 === null ? k = J0 : M1.sibling = J0, M1 = J0, Z = b1;
      }
      if (z1.done)
        return a(_, Z), h1 && s0(_, c1), k;
      if (Z === null) {
        for (; !z1.done; c1++, z1 = v.next())
          z1 = j(_, z1.value, E), z1 !== null && (h = u(z1, h, c1), M1 === null ? k = z1 : M1.sibling = z1, M1 = z1);
        return h1 && s0(_, c1), k;
      }
      for (Z = l(Z); !z1.done; c1++, z1 = v.next())
        z1 = z(Z, _, c1, z1.value, E), z1 !== null && (t && z1.alternate !== null && Z.delete(z1.key === null ? c1 : z1.key), h = u(z1, h, c1), M1 === null ? k = z1 : M1.sibling = z1, M1 = z1);
      return t && Z.forEach(function(Ju) {
        return e(_, Ju);
      }), h1 && s0(_, c1), k;
    }
    function R1(_, h, v, E) {
      if (typeof v == "object" && v !== null && v.type === W && v.key === null && (v = v.props.children), typeof v == "object" && v !== null) {
        switch (v.$$typeof) {
          case t1:
            t: {
              for (var k = v.key; h !== null; ) {
                if (h.key === k) {
                  if (k = v.type, k === W) {
                    if (h.tag === 7) {
                      a(
                        _,
                        h.sibling
                      ), E = n(
                        h,
                        v.props.children
                      ), E.return = _, _ = E;
                      break t;
                    }
                  } else if (h.elementType === k || typeof k == "object" && k !== null && k.$$typeof === a1 && rt(k) === h.type) {
                    a(
                      _,
                      h.sibling
                    ), E = n(h, v.props), z4(E, v), E.return = _, _ = E;
                    break t;
                  }
                  a(_, h);
                  break;
                } else e(_, h);
                h = h.sibling;
              }
              v.type === W ? (E = nt(
                v.props.children,
                _.mode,
                E,
                v.key
              ), E.return = _, _ = E) : (E = x5(
                v.type,
                v.key,
                v.props,
                null,
                _.mode,
                E
              ), z4(E, v), E.return = _, _ = E);
            }
            return i(_);
          case L:
            t: {
              for (k = v.key; h !== null; ) {
                if (h.key === k)
                  if (h.tag === 4 && h.stateNode.containerInfo === v.containerInfo && h.stateNode.implementation === v.implementation) {
                    a(
                      _,
                      h.sibling
                    ), E = n(h, v.children || []), E.return = _, _ = E;
                    break t;
                  } else {
                    a(_, h);
                    break;
                  }
                else e(_, h);
                h = h.sibling;
              }
              E = c3(v, _.mode, E), E.return = _, _ = E;
            }
            return i(_);
          case a1:
            return v = rt(v), R1(
              _,
              h,
              v,
              E
            );
        }
        if (B1(v))
          return G(
            _,
            h,
            v,
            E
          );
        if (m1(v)) {
          if (k = m1(v), typeof k != "function") throw Error(r(150));
          return v = k.call(v), P(
            _,
            h,
            v,
            E
          );
        }
        if (typeof v.then == "function")
          return R1(
            _,
            h,
            N5(v),
            E
          );
        if (v.$$typeof === l1)
          return R1(
            _,
            h,
            z5(_, v),
            E
          );
        D5(_, v);
      }
      return typeof v == "string" && v !== "" || typeof v == "number" || typeof v == "bigint" ? (v = "" + v, h !== null && h.tag === 6 ? (a(_, h.sibling), E = n(h, v), E.return = _, _ = E) : (a(_, h), E = i3(v, _.mode, E), E.return = _, _ = E), i(_)) : a(_, h);
    }
    return function(_, h, v, E) {
      try {
        M4 = 0;
        var k = R1(
          _,
          h,
          v,
          E
        );
        return Xt = null, k;
      } catch (Z) {
        if (Z === Lt || Z === T5) throw Z;
        var M1 = z2(29, Z, null, _.mode);
        return M1.lanes = E, M1.return = _, M1;
      }
    };
  }
  var ot = ya(!0), ga = ya(!1), D0 = !1;
  function g3(t) {
    t.updateQueue = {
      baseState: t.memoizedState,
      firstBaseUpdate: null,
      lastBaseUpdate: null,
      shared: { pending: null, lanes: 0, hiddenCallbacks: null },
      callbacks: null
    };
  }
  function v3(t, e) {
    t = t.updateQueue, e.updateQueue === t && (e.updateQueue = {
      baseState: t.baseState,
      firstBaseUpdate: t.firstBaseUpdate,
      lastBaseUpdate: t.lastBaseUpdate,
      shared: t.shared,
      callbacks: null
    });
  }
  function O0(t) {
    return { lane: t, tag: 0, payload: null, callback: null, next: null };
  }
  function j0(t, e, a) {
    var l = t.updateQueue;
    if (l === null) return null;
    if (l = l.shared, (T1 & 2) !== 0) {
      var n = l.pending;
      return n === null ? e.next = e : (e.next = n.next, n.next = e), l.pending = e, e = S5(t), aa(t, null, a), e;
    }
    return v5(t, l, e, a), S5(t);
  }
  function A4(t, e, a) {
    if (e = e.updateQueue, e !== null && (e = e.shared, (a & 4194048) !== 0)) {
      var l = e.lanes;
      l &= t.pendingLanes, a |= l, e.lanes = a, J(t, a);
    }
  }
  function S3(t, e) {
    var a = t.updateQueue, l = t.alternate;
    if (l !== null && (l = l.updateQueue, a === l)) {
      var n = null, u = null;
      if (a = a.firstBaseUpdate, a !== null) {
        do {
          var i = {
            lane: a.lane,
            tag: a.tag,
            payload: a.payload,
            callback: null,
            next: null
          };
          u === null ? n = u = i : u = u.next = i, a = a.next;
        } while (a !== null);
        u === null ? n = u = e : u = u.next = e;
      } else n = u = e;
      a = {
        baseState: l.baseState,
        firstBaseUpdate: n,
        lastBaseUpdate: u,
        shared: l.shared,
        callbacks: l.callbacks
      }, t.updateQueue = a;
      return;
    }
    t = a.lastBaseUpdate, t === null ? a.firstBaseUpdate = e : t.next = e, a.lastBaseUpdate = e;
  }
  var x3 = !1;
  function T4() {
    if (x3) {
      var t = Yt;
      if (t !== null) throw t;
    }
  }
  function E4(t, e, a, l) {
    x3 = !1;
    var n = t.updateQueue;
    D0 = !1;
    var u = n.firstBaseUpdate, i = n.lastBaseUpdate, s = n.shared.pending;
    if (s !== null) {
      n.shared.pending = null;
      var o = s, S = o.next;
      o.next = null, i === null ? u = S : i.next = S, i = o;
      var T = t.alternate;
      T !== null && (T = T.updateQueue, s = T.lastBaseUpdate, s !== i && (s === null ? T.firstBaseUpdate = S : s.next = S, T.lastBaseUpdate = o));
    }
    if (u !== null) {
      var j = n.baseState;
      i = 0, T = S = o = null, s = u;
      do {
        var w = s.lane & -536870913, z = w !== s.lane;
        if (z ? (p1 & w) === w : (l & w) === w) {
          w !== 0 && w === Bt && (x3 = !0), T !== null && (T = T.next = {
            lane: 0,
            tag: s.tag,
            payload: s.payload,
            callback: null,
            next: null
          });
          t: {
            var G = t, P = s;
            w = e;
            var R1 = a;
            switch (P.tag) {
              case 1:
                if (G = P.payload, typeof G == "function") {
                  j = G.call(R1, j, w);
                  break t;
                }
                j = G;
                break t;
              case 3:
                G.flags = G.flags & -65537 | 128;
              case 0:
                if (G = P.payload, w = typeof G == "function" ? G.call(R1, j, w) : G, w == null) break t;
                j = O({}, j, w);
                break t;
              case 2:
                D0 = !0;
            }
          }
          w = s.callback, w !== null && (t.flags |= 64, z && (t.flags |= 8192), z = n.callbacks, z === null ? n.callbacks = [w] : z.push(w));
        } else
          z = {
            lane: w,
            tag: s.tag,
            payload: s.payload,
            callback: s.callback,
            next: null
          }, T === null ? (S = T = z, o = j) : T = T.next = z, i |= w;
        if (s = s.next, s === null) {
          if (s = n.shared.pending, s === null)
            break;
          z = s, s = z.next, z.next = null, n.lastBaseUpdate = z, n.shared.pending = null;
        }
      } while (!0);
      T === null && (o = j), n.baseState = o, n.firstBaseUpdate = S, n.lastBaseUpdate = T, u === null && (n.shared.lanes = 0), H0 |= i, t.lanes = i, t.memoizedState = j;
    }
  }
  function va(t, e) {
    if (typeof t != "function")
      throw Error(r(191, t));
    t.call(e);
  }
  function Sa(t, e) {
    var a = t.callbacks;
    if (a !== null)
      for (t.callbacks = null, t = 0; t < a.length; t++)
        va(a[t], e);
  }
  var Qt = b(null), O5 = b(0);
  function xa(t, e) {
    t = g0, H(O5, t), H(Qt, e), g0 = t | e.baseLanes;
  }
  function w3() {
    H(O5, g0), H(Qt, Qt.current);
  }
  function M3() {
    g0 = O5.current, N(Qt), N(O5);
  }
  var A2 = b(null), B2 = null;
  function C0(t) {
    var e = t.alternate;
    H(V1, V1.current & 1), H(A2, t), B2 === null && (e === null || Qt.current !== null || e.memoizedState !== null) && (B2 = t);
  }
  function z3(t) {
    H(V1, V1.current), H(A2, t), B2 === null && (B2 = t);
  }
  function wa(t) {
    t.tag === 22 ? (H(V1, V1.current), H(A2, t), B2 === null && (B2 = t)) : U0();
  }
  function U0() {
    H(V1, V1.current), H(A2, A2.current);
  }
  function T2(t) {
    N(A2), B2 === t && (B2 = null), N(V1);
  }
  var V1 = b(0);
  function j5(t) {
    for (var e = t; e !== null; ) {
      if (e.tag === 13) {
        var a = e.memoizedState;
        if (a !== null && (a = a.dehydrated, a === null || Oe(a) || je(a)))
          return e;
      } else if (e.tag === 19 && (e.memoizedProps.revealOrder === "forwards" || e.memoizedProps.revealOrder === "backwards" || e.memoizedProps.revealOrder === "unstable_legacy-backwards" || e.memoizedProps.revealOrder === "together")) {
        if ((e.flags & 128) !== 0) return e;
      } else if (e.child !== null) {
        e.child.return = e, e = e.child;
        continue;
      }
      if (e === t) break;
      for (; e.sibling === null; ) {
        if (e.return === null || e.return === t) return null;
        e = e.return;
      }
      e.sibling.return = e.return, e = e.sibling;
    }
    return null;
  }
  var o0 = 0, i1 = null, C1 = null, k1 = null, C5 = !1, Gt = !1, dt = !1, U5 = 0, N4 = 0, Zt = null, H9 = 0;
  function G1() {
    throw Error(r(321));
  }
  function A3(t, e) {
    if (e === null) return !1;
    for (var a = 0; a < e.length && a < t.length; a++)
      if (!M2(t[a], e[a])) return !1;
    return !0;
  }
  function T3(t, e, a, l, n, u) {
    return o0 = u, i1 = e, e.memoizedState = null, e.updateQueue = null, e.lanes = 0, A.H = t === null || t.memoizedState === null ? il : Q3, dt = !1, u = a(l, n), dt = !1, Gt && (u = za(
      e,
      a,
      l,
      n
    )), Ma(t), u;
  }
  function Ma(t) {
    A.H = j4;
    var e = C1 !== null && C1.next !== null;
    if (o0 = 0, k1 = C1 = i1 = null, C5 = !1, N4 = 0, Zt = null, e) throw Error(r(300));
    t === null || $1 || (t = t.dependencies, t !== null && M5(t) && ($1 = !0));
  }
  function za(t, e, a, l) {
    i1 = t;
    var n = 0;
    do {
      if (Gt && (Zt = null), N4 = 0, Gt = !1, 25 <= n) throw Error(r(301));
      if (n += 1, k1 = C1 = null, t.updateQueue != null) {
        var u = t.updateQueue;
        u.lastEffect = null, u.events = null, u.stores = null, u.memoCache != null && (u.memoCache.index = 0);
      }
      A.H = cl, u = e(a, l);
    } while (Gt);
    return u;
  }
  function B9() {
    var t = A.H, e = t.useState()[0];
    return e = typeof e.then == "function" ? D4(e) : e, t = t.useState()[0], (C1 !== null ? C1.memoizedState : null) !== t && (i1.flags |= 1024), e;
  }
  function E3() {
    var t = U5 !== 0;
    return U5 = 0, t;
  }
  function N3(t, e, a) {
    e.updateQueue = t.updateQueue, e.flags &= -2053, t.lanes &= ~a;
  }
  function D3(t) {
    if (C5) {
      for (t = t.memoizedState; t !== null; ) {
        var e = t.queue;
        e !== null && (e.pending = null), t = t.next;
      }
      C5 = !1;
    }
    o0 = 0, k1 = C1 = i1 = null, Gt = !1, N4 = U5 = 0, Zt = null;
  }
  function b2() {
    var t = {
      memoizedState: null,
      baseState: null,
      baseQueue: null,
      queue: null,
      next: null
    };
    return k1 === null ? i1.memoizedState = k1 = t : k1 = k1.next = t, k1;
  }
  function K1() {
    if (C1 === null) {
      var t = i1.alternate;
      t = t !== null ? t.memoizedState : null;
    } else t = C1.next;
    var e = k1 === null ? i1.memoizedState : k1.next;
    if (e !== null)
      k1 = e, C1 = t;
    else {
      if (t === null)
        throw i1.alternate === null ? Error(r(467)) : Error(r(310));
      C1 = t, t = {
        memoizedState: C1.memoizedState,
        baseState: C1.baseState,
        baseQueue: C1.baseQueue,
        queue: C1.queue,
        next: null
      }, k1 === null ? i1.memoizedState = k1 = t : k1 = k1.next = t;
    }
    return k1;
  }
  function R5() {
    return { lastEffect: null, events: null, stores: null, memoCache: null };
  }
  function D4(t) {
    var e = N4;
    return N4 += 1, Zt === null && (Zt = []), t = ba(Zt, t, e), e = i1, (k1 === null ? e.memoizedState : k1.next) === null && (e = e.alternate, A.H = e === null || e.memoizedState === null ? il : Q3), t;
  }
  function q5(t) {
    if (t !== null && typeof t == "object") {
      if (typeof t.then == "function") return D4(t);
      if (t.$$typeof === l1) return i2(t);
    }
    throw Error(r(438, String(t)));
  }
  function O3(t) {
    var e = null, a = i1.updateQueue;
    if (a !== null && (e = a.memoCache), e == null) {
      var l = i1.alternate;
      l !== null && (l = l.updateQueue, l !== null && (l = l.memoCache, l != null && (e = {
        data: l.data.map(function(n) {
          return n.slice();
        }),
        index: 0
      })));
    }
    if (e == null && (e = { data: [], index: 0 }), a === null && (a = R5(), i1.updateQueue = a), a.memoCache = e, a = e.data[e.index], a === void 0)
      for (a = e.data[e.index] = Array(t), l = 0; l < t; l++)
        a[l] = x1;
    return e.index++, a;
  }
  function d0(t, e) {
    return typeof e == "function" ? e(t) : e;
  }
  function H5(t) {
    var e = K1();
    return j3(e, C1, t);
  }
  function j3(t, e, a) {
    var l = t.queue;
    if (l === null) throw Error(r(311));
    l.lastRenderedReducer = a;
    var n = t.baseQueue, u = l.pending;
    if (u !== null) {
      if (n !== null) {
        var i = n.next;
        n.next = u.next, u.next = i;
      }
      e.baseQueue = n = u, l.pending = null;
    }
    if (u = t.baseState, n === null) t.memoizedState = u;
    else {
      e = n.next;
      var s = i = null, o = null, S = e, T = !1;
      do {
        var j = S.lane & -536870913;
        if (j !== S.lane ? (p1 & j) === j : (o0 & j) === j) {
          var w = S.revertLane;
          if (w === 0)
            o !== null && (o = o.next = {
              lane: 0,
              revertLane: 0,
              gesture: null,
              action: S.action,
              hasEagerState: S.hasEagerState,
              eagerState: S.eagerState,
              next: null
            }), j === Bt && (T = !0);
          else if ((o0 & w) === w) {
            S = S.next, w === Bt && (T = !0);
            continue;
          } else
            j = {
              lane: 0,
              revertLane: S.revertLane,
              gesture: null,
              action: S.action,
              hasEagerState: S.hasEagerState,
              eagerState: S.eagerState,
              next: null
            }, o === null ? (s = o = j, i = u) : o = o.next = j, i1.lanes |= w, H0 |= w;
          j = S.action, dt && a(u, j), u = S.hasEagerState ? S.eagerState : a(u, j);
        } else
          w = {
            lane: j,
            revertLane: S.revertLane,
            gesture: S.gesture,
            action: S.action,
            hasEagerState: S.hasEagerState,
            eagerState: S.eagerState,
            next: null
          }, o === null ? (s = o = w, i = u) : o = o.next = w, i1.lanes |= j, H0 |= j;
        S = S.next;
      } while (S !== null && S !== e);
      if (o === null ? i = u : o.next = s, !M2(u, t.memoizedState) && ($1 = !0, T && (a = Yt, a !== null)))
        throw a;
      t.memoizedState = u, t.baseState = i, t.baseQueue = o, l.lastRenderedState = u;
    }
    return n === null && (l.lanes = 0), [t.memoizedState, l.dispatch];
  }
  function C3(t) {
    var e = K1(), a = e.queue;
    if (a === null) throw Error(r(311));
    a.lastRenderedReducer = t;
    var l = a.dispatch, n = a.pending, u = e.memoizedState;
    if (n !== null) {
      a.pending = null;
      var i = n = n.next;
      do
        u = t(u, i.action), i = i.next;
      while (i !== n);
      M2(u, e.memoizedState) || ($1 = !0), e.memoizedState = u, e.baseQueue === null && (e.baseState = u), a.lastRenderedState = u;
    }
    return [u, l];
  }
  function Aa(t, e, a) {
    var l = i1, n = K1(), u = h1;
    if (u) {
      if (a === void 0) throw Error(r(407));
      a = a();
    } else a = e();
    var i = !M2(
      (C1 || n).memoizedState,
      a
    );
    if (i && (n.memoizedState = a, $1 = !0), n = n.queue, q3(Na.bind(null, l, n, t), [
      t
    ]), n.getSnapshot !== e || i || k1 !== null && k1.memoizedState.tag & 1) {
      if (l.flags |= 2048, Vt(
        9,
        { destroy: void 0 },
        Ea.bind(
          null,
          l,
          n,
          a,
          e
        ),
        null
      ), q1 === null) throw Error(r(349));
      u || (o0 & 127) !== 0 || Ta(l, e, a);
    }
    return a;
  }
  function Ta(t, e, a) {
    t.flags |= 16384, t = { getSnapshot: e, value: a }, e = i1.updateQueue, e === null ? (e = R5(), i1.updateQueue = e, e.stores = [t]) : (a = e.stores, a === null ? e.stores = [t] : a.push(t));
  }
  function Ea(t, e, a, l) {
    e.value = a, e.getSnapshot = l, Da(e) && Oa(t);
  }
  function Na(t, e, a) {
    return a(function() {
      Da(e) && Oa(t);
    });
  }
  function Da(t) {
    var e = t.getSnapshot;
    t = t.value;
    try {
      var a = e();
      return !M2(t, a);
    } catch {
      return !0;
    }
  }
  function Oa(t) {
    var e = lt(t, 2);
    e !== null && x2(e, t, 2);
  }
  function U3(t) {
    var e = b2();
    if (typeof t == "function") {
      var a = t;
      if (t = a(), dt) {
        $2(!0);
        try {
          a();
        } finally {
          $2(!1);
        }
      }
    }
    return e.memoizedState = e.baseState = t, e.queue = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: d0,
      lastRenderedState: t
    }, e;
  }
  function ja(t, e, a, l) {
    return t.baseState = a, j3(
      t,
      C1,
      typeof l == "function" ? l : d0
    );
  }
  function Y9(t, e, a, l, n) {
    if (L5(t)) throw Error(r(485));
    if (t = e.action, t !== null) {
      var u = {
        payload: n,
        action: t,
        next: null,
        isTransition: !0,
        status: "pending",
        value: null,
        reason: null,
        listeners: [],
        then: function(i) {
          u.listeners.push(i);
        }
      };
      A.T !== null ? a(!0) : u.isTransition = !1, l(u), a = e.pending, a === null ? (u.next = e.pending = u, Ca(e, u)) : (u.next = a.next, e.pending = a.next = u);
    }
  }
  function Ca(t, e) {
    var a = e.action, l = e.payload, n = t.state;
    if (e.isTransition) {
      var u = A.T, i = {};
      A.T = i;
      try {
        var s = a(n, l), o = A.S;
        o !== null && o(i, s), Ua(t, e, s);
      } catch (S) {
        R3(t, e, S);
      } finally {
        u !== null && i.types !== null && (u.types = i.types), A.T = u;
      }
    } else
      try {
        u = a(n, l), Ua(t, e, u);
      } catch (S) {
        R3(t, e, S);
      }
  }
  function Ua(t, e, a) {
    a !== null && typeof a == "object" && typeof a.then == "function" ? a.then(
      function(l) {
        Ra(t, e, l);
      },
      function(l) {
        return R3(t, e, l);
      }
    ) : Ra(t, e, a);
  }
  function Ra(t, e, a) {
    e.status = "fulfilled", e.value = a, qa(e), t.state = a, e = t.pending, e !== null && (a = e.next, a === e ? t.pending = null : (a = a.next, e.next = a, Ca(t, a)));
  }
  function R3(t, e, a) {
    var l = t.pending;
    if (t.pending = null, l !== null) {
      l = l.next;
      do
        e.status = "rejected", e.reason = a, qa(e), e = e.next;
      while (e !== l);
    }
    t.action = null;
  }
  function qa(t) {
    t = t.listeners;
    for (var e = 0; e < t.length; e++) (0, t[e])();
  }
  function Ha(t, e) {
    return e;
  }
  function Ba(t, e) {
    if (h1) {
      var a = q1.formState;
      if (a !== null) {
        t: {
          var l = i1;
          if (h1) {
            if (L1) {
              e: {
                for (var n = L1, u = H2; n.nodeType !== 8; ) {
                  if (!u) {
                    n = null;
                    break e;
                  }
                  if (n = Y2(
                    n.nextSibling
                  ), n === null) {
                    n = null;
                    break e;
                  }
                }
                u = n.data, n = u === "F!" || u === "F" ? n : null;
              }
              if (n) {
                L1 = Y2(
                  n.nextSibling
                ), l = n.data === "F!";
                break t;
              }
            }
            E0(l);
          }
          l = !1;
        }
        l && (e = a[0]);
      }
    }
    return a = b2(), a.memoizedState = a.baseState = e, l = {
      pending: null,
      lanes: 0,
      dispatch: null,
      lastRenderedReducer: Ha,
      lastRenderedState: e
    }, a.queue = l, a = ll.bind(
      null,
      i1,
      l
    ), l.dispatch = a, l = U3(!1), u = X3.bind(
      null,
      i1,
      !1,
      l.queue
    ), l = b2(), n = {
      state: e,
      dispatch: null,
      action: t,
      pending: null
    }, l.queue = n, a = Y9.bind(
      null,
      i1,
      n,
      u,
      a
    ), n.dispatch = a, l.memoizedState = t, [e, a, !1];
  }
  function Ya(t) {
    var e = K1();
    return La(e, C1, t);
  }
  function La(t, e, a) {
    if (e = j3(
      t,
      e,
      Ha
    )[0], t = H5(d0)[0], typeof e == "object" && e !== null && typeof e.then == "function")
      try {
        var l = D4(e);
      } catch (i) {
        throw i === Lt ? T5 : i;
      }
    else l = e;
    e = K1();
    var n = e.queue, u = n.dispatch;
    return a !== e.memoizedState && (i1.flags |= 2048, Vt(
      9,
      { destroy: void 0 },
      L9.bind(null, n, a),
      null
    )), [l, u, t];
  }
  function L9(t, e) {
    t.action = e;
  }
  function Xa(t) {
    var e = K1(), a = C1;
    if (a !== null)
      return La(e, a, t);
    K1(), e = e.memoizedState, a = K1();
    var l = a.queue.dispatch;
    return a.memoizedState = t, [e, l, !1];
  }
  function Vt(t, e, a, l) {
    return t = { tag: t, create: a, deps: l, inst: e, next: null }, e = i1.updateQueue, e === null && (e = R5(), i1.updateQueue = e), a = e.lastEffect, a === null ? e.lastEffect = t.next = t : (l = a.next, a.next = t, t.next = l, e.lastEffect = t), t;
  }
  function Qa() {
    return K1().memoizedState;
  }
  function B5(t, e, a, l) {
    var n = b2();
    i1.flags |= t, n.memoizedState = Vt(
      1 | e,
      { destroy: void 0 },
      a,
      l === void 0 ? null : l
    );
  }
  function Y5(t, e, a, l) {
    var n = K1();
    l = l === void 0 ? null : l;
    var u = n.memoizedState.inst;
    C1 !== null && l !== null && A3(l, C1.memoizedState.deps) ? n.memoizedState = Vt(e, u, a, l) : (i1.flags |= t, n.memoizedState = Vt(
      1 | e,
      u,
      a,
      l
    ));
  }
  function Ga(t, e) {
    B5(8390656, 8, t, e);
  }
  function q3(t, e) {
    Y5(2048, 8, t, e);
  }
  function X9(t) {
    i1.flags |= 4;
    var e = i1.updateQueue;
    if (e === null)
      e = R5(), i1.updateQueue = e, e.events = [t];
    else {
      var a = e.events;
      a === null ? e.events = [t] : a.push(t);
    }
  }
  function Za(t) {
    var e = K1().memoizedState;
    return X9({ ref: e, nextImpl: t }), function() {
      if ((T1 & 2) !== 0) throw Error(r(440));
      return e.impl.apply(void 0, arguments);
    };
  }
  function Va(t, e) {
    return Y5(4, 2, t, e);
  }
  function Ka(t, e) {
    return Y5(4, 4, t, e);
  }
  function Ja(t, e) {
    if (typeof e == "function") {
      t = t();
      var a = e(t);
      return function() {
        typeof a == "function" ? a() : e(null);
      };
    }
    if (e != null)
      return t = t(), e.current = t, function() {
        e.current = null;
      };
  }
  function ka(t, e, a) {
    a = a != null ? a.concat([t]) : null, Y5(4, 4, Ja.bind(null, e, t), a);
  }
  function H3() {
  }
  function $a(t, e) {
    var a = K1();
    e = e === void 0 ? null : e;
    var l = a.memoizedState;
    return e !== null && A3(e, l[1]) ? l[0] : (a.memoizedState = [t, e], t);
  }
  function Wa(t, e) {
    var a = K1();
    e = e === void 0 ? null : e;
    var l = a.memoizedState;
    if (e !== null && A3(e, l[1]))
      return l[0];
    if (l = t(), dt) {
      $2(!0);
      try {
        t();
      } finally {
        $2(!1);
      }
    }
    return a.memoizedState = [l, e], l;
  }
  function B3(t, e, a) {
    return a === void 0 || (o0 & 1073741824) !== 0 && (p1 & 261930) === 0 ? t.memoizedState = e : (t.memoizedState = a, t = Fl(), i1.lanes |= t, H0 |= t, a);
  }
  function Fa(t, e, a, l) {
    return M2(a, e) ? a : Qt.current !== null ? (t = B3(t, a, l), M2(t, e) || ($1 = !0), t) : (o0 & 42) === 0 || (o0 & 1073741824) !== 0 && (p1 & 261930) === 0 ? ($1 = !0, t.memoizedState = a) : (t = Fl(), i1.lanes |= t, H0 |= t, e);
  }
  function Ia(t, e, a, l, n) {
    var u = Y.p;
    Y.p = u !== 0 && 8 > u ? u : 8;
    var i = A.T, s = {};
    A.T = s, X3(t, !1, e, a);
    try {
      var o = n(), S = A.S;
      if (S !== null && S(s, o), o !== null && typeof o == "object" && typeof o.then == "function") {
        var T = q9(
          o,
          l
        );
        O4(
          t,
          e,
          T,
          D2(t)
        );
      } else
        O4(
          t,
          e,
          l,
          D2(t)
        );
    } catch (j) {
      O4(
        t,
        e,
        { then: function() {
        }, status: "rejected", reason: j },
        D2()
      );
    } finally {
      Y.p = u, i !== null && s.types !== null && (i.types = s.types), A.T = i;
    }
  }
  function Q9() {
  }
  function Y3(t, e, a, l) {
    if (t.tag !== 5) throw Error(r(476));
    var n = Pa(t).queue;
    Ia(
      t,
      n,
      e,
      V,
      a === null ? Q9 : function() {
        return tl(t), a(l);
      }
    );
  }
  function Pa(t) {
    var e = t.memoizedState;
    if (e !== null) return e;
    e = {
      memoizedState: V,
      baseState: V,
      baseQueue: null,
      queue: {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: d0,
        lastRenderedState: V
      },
      next: null
    };
    var a = {};
    return e.next = {
      memoizedState: a,
      baseState: a,
      baseQueue: null,
      queue: {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: d0,
        lastRenderedState: a
      },
      next: null
    }, t.memoizedState = e, t = t.alternate, t !== null && (t.memoizedState = e), e;
  }
  function tl(t) {
    var e = Pa(t);
    e.next === null && (e = t.alternate.memoizedState), O4(
      t,
      e.next.queue,
      {},
      D2()
    );
  }
  function L3() {
    return i2(k4);
  }
  function el() {
    return K1().memoizedState;
  }
  function al() {
    return K1().memoizedState;
  }
  function G9(t) {
    for (var e = t.return; e !== null; ) {
      switch (e.tag) {
        case 24:
        case 3:
          var a = D2();
          t = O0(a);
          var l = j0(e, t, a);
          l !== null && (x2(l, e, a), A4(l, e, a)), e = { cache: b3() }, t.payload = e;
          return;
      }
      e = e.return;
    }
  }
  function Z9(t, e, a) {
    var l = D2();
    a = {
      lane: l,
      revertLane: 0,
      gesture: null,
      action: a,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, L5(t) ? nl(e, a) : (a = n3(t, e, a, l), a !== null && (x2(a, t, l), ul(a, e, l)));
  }
  function ll(t, e, a) {
    var l = D2();
    O4(t, e, a, l);
  }
  function O4(t, e, a, l) {
    var n = {
      lane: l,
      revertLane: 0,
      gesture: null,
      action: a,
      hasEagerState: !1,
      eagerState: null,
      next: null
    };
    if (L5(t)) nl(e, n);
    else {
      var u = t.alternate;
      if (t.lanes === 0 && (u === null || u.lanes === 0) && (u = e.lastRenderedReducer, u !== null))
        try {
          var i = e.lastRenderedState, s = u(i, a);
          if (n.hasEagerState = !0, n.eagerState = s, M2(s, i))
            return v5(t, e, n, 0), q1 === null && g5(), !1;
        } catch {
        }
      if (a = n3(t, e, n, l), a !== null)
        return x2(a, t, l), ul(a, e, l), !0;
    }
    return !1;
  }
  function X3(t, e, a, l) {
    if (l = {
      lane: 2,
      revertLane: ge(),
      gesture: null,
      action: l,
      hasEagerState: !1,
      eagerState: null,
      next: null
    }, L5(t)) {
      if (e) throw Error(r(479));
    } else
      e = n3(
        t,
        a,
        l,
        2
      ), e !== null && x2(e, t, 2);
  }
  function L5(t) {
    var e = t.alternate;
    return t === i1 || e !== null && e === i1;
  }
  function nl(t, e) {
    Gt = C5 = !0;
    var a = t.pending;
    a === null ? e.next = e : (e.next = a.next, a.next = e), t.pending = e;
  }
  function ul(t, e, a) {
    if ((a & 4194048) !== 0) {
      var l = e.lanes;
      l &= t.pendingLanes, a |= l, e.lanes = a, J(t, a);
    }
  }
  var j4 = {
    readContext: i2,
    use: q5,
    useCallback: G1,
    useContext: G1,
    useEffect: G1,
    useImperativeHandle: G1,
    useLayoutEffect: G1,
    useInsertionEffect: G1,
    useMemo: G1,
    useReducer: G1,
    useRef: G1,
    useState: G1,
    useDebugValue: G1,
    useDeferredValue: G1,
    useTransition: G1,
    useSyncExternalStore: G1,
    useId: G1,
    useHostTransitionStatus: G1,
    useFormState: G1,
    useActionState: G1,
    useOptimistic: G1,
    useMemoCache: G1,
    useCacheRefresh: G1
  };
  j4.useEffectEvent = G1;
  var il = {
    readContext: i2,
    use: q5,
    useCallback: function(t, e) {
      return b2().memoizedState = [
        t,
        e === void 0 ? null : e
      ], t;
    },
    useContext: i2,
    useEffect: Ga,
    useImperativeHandle: function(t, e, a) {
      a = a != null ? a.concat([t]) : null, B5(
        4194308,
        4,
        Ja.bind(null, e, t),
        a
      );
    },
    useLayoutEffect: function(t, e) {
      return B5(4194308, 4, t, e);
    },
    useInsertionEffect: function(t, e) {
      B5(4, 2, t, e);
    },
    useMemo: function(t, e) {
      var a = b2();
      e = e === void 0 ? null : e;
      var l = t();
      if (dt) {
        $2(!0);
        try {
          t();
        } finally {
          $2(!1);
        }
      }
      return a.memoizedState = [l, e], l;
    },
    useReducer: function(t, e, a) {
      var l = b2();
      if (a !== void 0) {
        var n = a(e);
        if (dt) {
          $2(!0);
          try {
            a(e);
          } finally {
            $2(!1);
          }
        }
      } else n = e;
      return l.memoizedState = l.baseState = n, t = {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: t,
        lastRenderedState: n
      }, l.queue = t, t = t.dispatch = Z9.bind(
        null,
        i1,
        t
      ), [l.memoizedState, t];
    },
    useRef: function(t) {
      var e = b2();
      return t = { current: t }, e.memoizedState = t;
    },
    useState: function(t) {
      t = U3(t);
      var e = t.queue, a = ll.bind(null, i1, e);
      return e.dispatch = a, [t.memoizedState, a];
    },
    useDebugValue: H3,
    useDeferredValue: function(t, e) {
      var a = b2();
      return B3(a, t, e);
    },
    useTransition: function() {
      var t = U3(!1);
      return t = Ia.bind(
        null,
        i1,
        t.queue,
        !0,
        !1
      ), b2().memoizedState = t, [!1, t];
    },
    useSyncExternalStore: function(t, e, a) {
      var l = i1, n = b2();
      if (h1) {
        if (a === void 0)
          throw Error(r(407));
        a = a();
      } else {
        if (a = e(), q1 === null)
          throw Error(r(349));
        (p1 & 127) !== 0 || Ta(l, e, a);
      }
      n.memoizedState = a;
      var u = { value: a, getSnapshot: e };
      return n.queue = u, Ga(Na.bind(null, l, u, t), [
        t
      ]), l.flags |= 2048, Vt(
        9,
        { destroy: void 0 },
        Ea.bind(
          null,
          l,
          u,
          a,
          e
        ),
        null
      ), a;
    },
    useId: function() {
      var t = b2(), e = q1.identifierPrefix;
      if (h1) {
        var a = F2, l = W2;
        a = (l & ~(1 << 32 - m2(l) - 1)).toString(32) + a, e = "_" + e + "R_" + a, a = U5++, 0 < a && (e += "H" + a.toString(32)), e += "_";
      } else
        a = H9++, e = "_" + e + "r_" + a.toString(32) + "_";
      return t.memoizedState = e;
    },
    useHostTransitionStatus: L3,
    useFormState: Ba,
    useActionState: Ba,
    useOptimistic: function(t) {
      var e = b2();
      e.memoizedState = e.baseState = t;
      var a = {
        pending: null,
        lanes: 0,
        dispatch: null,
        lastRenderedReducer: null,
        lastRenderedState: null
      };
      return e.queue = a, e = X3.bind(
        null,
        i1,
        !0,
        a
      ), a.dispatch = e, [t, e];
    },
    useMemoCache: O3,
    useCacheRefresh: function() {
      return b2().memoizedState = G9.bind(
        null,
        i1
      );
    },
    useEffectEvent: function(t) {
      var e = b2(), a = { impl: t };
      return e.memoizedState = a, function() {
        if ((T1 & 2) !== 0)
          throw Error(r(440));
        return a.impl.apply(void 0, arguments);
      };
    }
  }, Q3 = {
    readContext: i2,
    use: q5,
    useCallback: $a,
    useContext: i2,
    useEffect: q3,
    useImperativeHandle: ka,
    useInsertionEffect: Va,
    useLayoutEffect: Ka,
    useMemo: Wa,
    useReducer: H5,
    useRef: Qa,
    useState: function() {
      return H5(d0);
    },
    useDebugValue: H3,
    useDeferredValue: function(t, e) {
      var a = K1();
      return Fa(
        a,
        C1.memoizedState,
        t,
        e
      );
    },
    useTransition: function() {
      var t = H5(d0)[0], e = K1().memoizedState;
      return [
        typeof t == "boolean" ? t : D4(t),
        e
      ];
    },
    useSyncExternalStore: Aa,
    useId: el,
    useHostTransitionStatus: L3,
    useFormState: Ya,
    useActionState: Ya,
    useOptimistic: function(t, e) {
      var a = K1();
      return ja(a, C1, t, e);
    },
    useMemoCache: O3,
    useCacheRefresh: al
  };
  Q3.useEffectEvent = Za;
  var cl = {
    readContext: i2,
    use: q5,
    useCallback: $a,
    useContext: i2,
    useEffect: q3,
    useImperativeHandle: ka,
    useInsertionEffect: Va,
    useLayoutEffect: Ka,
    useMemo: Wa,
    useReducer: C3,
    useRef: Qa,
    useState: function() {
      return C3(d0);
    },
    useDebugValue: H3,
    useDeferredValue: function(t, e) {
      var a = K1();
      return C1 === null ? B3(a, t, e) : Fa(
        a,
        C1.memoizedState,
        t,
        e
      );
    },
    useTransition: function() {
      var t = C3(d0)[0], e = K1().memoizedState;
      return [
        typeof t == "boolean" ? t : D4(t),
        e
      ];
    },
    useSyncExternalStore: Aa,
    useId: el,
    useHostTransitionStatus: L3,
    useFormState: Xa,
    useActionState: Xa,
    useOptimistic: function(t, e) {
      var a = K1();
      return C1 !== null ? ja(a, C1, t, e) : (a.baseState = t, [t, a.queue.dispatch]);
    },
    useMemoCache: O3,
    useCacheRefresh: al
  };
  cl.useEffectEvent = Za;
  function G3(t, e, a, l) {
    e = t.memoizedState, a = a(l, e), a = a == null ? e : O({}, e, a), t.memoizedState = a, t.lanes === 0 && (t.updateQueue.baseState = a);
  }
  var Z3 = {
    enqueueSetState: function(t, e, a) {
      t = t._reactInternals;
      var l = D2(), n = O0(l);
      n.payload = e, a != null && (n.callback = a), e = j0(t, n, l), e !== null && (x2(e, t, l), A4(e, t, l));
    },
    enqueueReplaceState: function(t, e, a) {
      t = t._reactInternals;
      var l = D2(), n = O0(l);
      n.tag = 1, n.payload = e, a != null && (n.callback = a), e = j0(t, n, l), e !== null && (x2(e, t, l), A4(e, t, l));
    },
    enqueueForceUpdate: function(t, e) {
      t = t._reactInternals;
      var a = D2(), l = O0(a);
      l.tag = 2, e != null && (l.callback = e), e = j0(t, l, a), e !== null && (x2(e, t, a), A4(e, t, a));
    }
  };
  function sl(t, e, a, l, n, u, i) {
    return t = t.stateNode, typeof t.shouldComponentUpdate == "function" ? t.shouldComponentUpdate(l, u, i) : e.prototype && e.prototype.isPureReactComponent ? !y4(a, l) || !y4(n, u) : !0;
  }
  function rl(t, e, a, l) {
    t = e.state, typeof e.componentWillReceiveProps == "function" && e.componentWillReceiveProps(a, l), typeof e.UNSAFE_componentWillReceiveProps == "function" && e.UNSAFE_componentWillReceiveProps(a, l), e.state !== t && Z3.enqueueReplaceState(e, e.state, null);
  }
  function mt(t, e) {
    var a = e;
    if ("ref" in e) {
      a = {};
      for (var l in e)
        l !== "ref" && (a[l] = e[l]);
    }
    if (t = t.defaultProps) {
      a === e && (a = O({}, a));
      for (var n in t)
        a[n] === void 0 && (a[n] = t[n]);
    }
    return a;
  }
  function fl(t) {
    y5(t);
  }
  function ol(t) {
    console.error(t);
  }
  function dl(t) {
    y5(t);
  }
  function X5(t, e) {
    try {
      var a = t.onUncaughtError;
      a(e.value, { componentStack: e.stack });
    } catch (l) {
      setTimeout(function() {
        throw l;
      });
    }
  }
  function ml(t, e, a) {
    try {
      var l = t.onCaughtError;
      l(a.value, {
        componentStack: a.stack,
        errorBoundary: e.tag === 1 ? e.stateNode : null
      });
    } catch (n) {
      setTimeout(function() {
        throw n;
      });
    }
  }
  function V3(t, e, a) {
    return a = O0(a), a.tag = 3, a.payload = { element: null }, a.callback = function() {
      X5(t, e);
    }, a;
  }
  function pl(t) {
    return t = O0(t), t.tag = 3, t;
  }
  function bl(t, e, a, l) {
    var n = a.type.getDerivedStateFromError;
    if (typeof n == "function") {
      var u = l.value;
      t.payload = function() {
        return n(u);
      }, t.callback = function() {
        ml(e, a, l);
      };
    }
    var i = a.stateNode;
    i !== null && typeof i.componentDidCatch == "function" && (t.callback = function() {
      ml(e, a, l), typeof n != "function" && (B0 === null ? B0 = /* @__PURE__ */ new Set([this]) : B0.add(this));
      var s = l.stack;
      this.componentDidCatch(l.value, {
        componentStack: s !== null ? s : ""
      });
    });
  }
  function V9(t, e, a, l, n) {
    if (a.flags |= 32768, l !== null && typeof l == "object" && typeof l.then == "function") {
      if (e = a.alternate, e !== null && Ht(
        e,
        a,
        n,
        !0
      ), a = A2.current, a !== null) {
        switch (a.tag) {
          case 31:
          case 13:
            return B2 === null ? P5() : a.alternate === null && Z1 === 0 && (Z1 = 3), a.flags &= -257, a.flags |= 65536, a.lanes = n, l === E5 ? a.flags |= 16384 : (e = a.updateQueue, e === null ? a.updateQueue = /* @__PURE__ */ new Set([l]) : e.add(l), he(t, l, n)), !1;
          case 22:
            return a.flags |= 65536, l === E5 ? a.flags |= 16384 : (e = a.updateQueue, e === null ? (e = {
              transitions: null,
              markerInstances: null,
              retryQueue: /* @__PURE__ */ new Set([l])
            }, a.updateQueue = e) : (a = e.retryQueue, a === null ? e.retryQueue = /* @__PURE__ */ new Set([l]) : a.add(l)), he(t, l, n)), !1;
        }
        throw Error(r(435, a.tag));
      }
      return he(t, l, n), P5(), !1;
    }
    if (h1)
      return e = A2.current, e !== null ? ((e.flags & 65536) === 0 && (e.flags |= 256), e.flags |= 65536, e.lanes = n, l !== f3 && (t = Error(r(422), { cause: l }), S4(U2(t, a)))) : (l !== f3 && (e = Error(r(423), {
        cause: l
      }), S4(
        U2(e, a)
      )), t = t.current.alternate, t.flags |= 65536, n &= -n, t.lanes |= n, l = U2(l, a), n = V3(
        t.stateNode,
        l,
        n
      ), S3(t, n), Z1 !== 4 && (Z1 = 2)), !1;
    var u = Error(r(520), { cause: l });
    if (u = U2(u, a), L4 === null ? L4 = [u] : L4.push(u), Z1 !== 4 && (Z1 = 2), e === null) return !0;
    l = U2(l, a), a = e;
    do {
      switch (a.tag) {
        case 3:
          return a.flags |= 65536, t = n & -n, a.lanes |= t, t = V3(a.stateNode, l, t), S3(a, t), !1;
        case 1:
          if (e = a.type, u = a.stateNode, (a.flags & 128) === 0 && (typeof e.getDerivedStateFromError == "function" || u !== null && typeof u.componentDidCatch == "function" && (B0 === null || !B0.has(u))))
            return a.flags |= 65536, n &= -n, a.lanes |= n, n = pl(n), bl(
              n,
              t,
              a,
              l
            ), S3(a, n), !1;
      }
      a = a.return;
    } while (a !== null);
    return !1;
  }
  var K3 = Error(r(461)), $1 = !1;
  function c2(t, e, a, l) {
    e.child = t === null ? ga(e, null, a, l) : ot(
      e,
      t.child,
      a,
      l
    );
  }
  function hl(t, e, a, l, n) {
    a = a.render;
    var u = e.ref;
    if ("ref" in l) {
      var i = {};
      for (var s in l)
        s !== "ref" && (i[s] = l[s]);
    } else i = l;
    return ct(e), l = T3(
      t,
      e,
      a,
      i,
      u,
      n
    ), s = E3(), t !== null && !$1 ? (N3(t, e, n), m0(t, e, n)) : (h1 && s && s3(e), e.flags |= 1, c2(t, e, l, n), e.child);
  }
  function _l(t, e, a, l, n) {
    if (t === null) {
      var u = a.type;
      return typeof u == "function" && !u3(u) && u.defaultProps === void 0 && a.compare === null ? (e.tag = 15, e.type = u, yl(
        t,
        e,
        u,
        l,
        n
      )) : (t = x5(
        a.type,
        null,
        l,
        e,
        e.mode,
        n
      ), t.ref = e.ref, t.return = e, e.child = t);
    }
    if (u = t.child, !te(t, n)) {
      var i = u.memoizedProps;
      if (a = a.compare, a = a !== null ? a : y4, a(i, l) && t.ref === e.ref)
        return m0(t, e, n);
    }
    return e.flags |= 1, t = c0(u, l), t.ref = e.ref, t.return = e, e.child = t;
  }
  function yl(t, e, a, l, n) {
    if (t !== null) {
      var u = t.memoizedProps;
      if (y4(u, l) && t.ref === e.ref)
        if ($1 = !1, e.pendingProps = l = u, te(t, n))
          (t.flags & 131072) !== 0 && ($1 = !0);
        else
          return e.lanes = t.lanes, m0(t, e, n);
    }
    return J3(
      t,
      e,
      a,
      l,
      n
    );
  }
  function gl(t, e, a, l) {
    var n = l.children, u = t !== null ? t.memoizedState : null;
    if (t === null && e.stateNode === null && (e.stateNode = {
      _visibility: 1,
      _pendingMarkers: null,
      _retryCache: null,
      _transitions: null
    }), l.mode === "hidden") {
      if ((e.flags & 128) !== 0) {
        if (u = u !== null ? u.baseLanes | a : a, t !== null) {
          for (l = e.child = t.child, n = 0; l !== null; )
            n = n | l.lanes | l.childLanes, l = l.sibling;
          l = n & ~u;
        } else l = 0, e.child = null;
        return vl(
          t,
          e,
          u,
          a,
          l
        );
      }
      if ((a & 536870912) !== 0)
        e.memoizedState = { baseLanes: 0, cachePool: null }, t !== null && A5(
          e,
          u !== null ? u.cachePool : null
        ), u !== null ? xa(e, u) : w3(), wa(e);
      else
        return l = e.lanes = 536870912, vl(
          t,
          e,
          u !== null ? u.baseLanes | a : a,
          a,
          l
        );
    } else
      u !== null ? (A5(e, u.cachePool), xa(e, u), U0(), e.memoizedState = null) : (t !== null && A5(e, null), w3(), U0());
    return c2(t, e, n, a), e.child;
  }
  function C4(t, e) {
    return t !== null && t.tag === 22 || e.stateNode !== null || (e.stateNode = {
      _visibility: 1,
      _pendingMarkers: null,
      _retryCache: null,
      _transitions: null
    }), e.sibling;
  }
  function vl(t, e, a, l, n) {
    var u = _3();
    return u = u === null ? null : { parent: J1._currentValue, pool: u }, e.memoizedState = {
      baseLanes: a,
      cachePool: u
    }, t !== null && A5(e, null), w3(), wa(e), t !== null && Ht(t, e, l, !0), e.childLanes = n, null;
  }
  function Q5(t, e) {
    return e = Z5(
      { mode: e.mode, children: e.children },
      t.mode
    ), e.ref = t.ref, t.child = e, e.return = t, e;
  }
  function Sl(t, e, a) {
    return ot(e, t.child, null, a), t = Q5(e, e.pendingProps), t.flags |= 2, T2(e), e.memoizedState = null, t;
  }
  function K9(t, e, a) {
    var l = e.pendingProps, n = (e.flags & 128) !== 0;
    if (e.flags &= -129, t === null) {
      if (h1) {
        if (l.mode === "hidden")
          return t = Q5(e, l), e.lanes = 536870912, C4(null, t);
        if (z3(e), (t = L1) ? (t = C8(
          t,
          H2
        ), t = t !== null && t.data === "&" ? t : null, t !== null && (e.memoizedState = {
          dehydrated: t,
          treeContext: A0 !== null ? { id: W2, overflow: F2 } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, a = na(t), a.return = e, e.child = a, u2 = e, L1 = null)) : t = null, t === null) throw E0(e);
        return e.lanes = 536870912, null;
      }
      return Q5(e, l);
    }
    var u = t.memoizedState;
    if (u !== null) {
      var i = u.dehydrated;
      if (z3(e), n)
        if (e.flags & 256)
          e.flags &= -257, e = Sl(
            t,
            e,
            a
          );
        else if (e.memoizedState !== null)
          e.child = t.child, e.flags |= 128, e = null;
        else throw Error(r(558));
      else if ($1 || Ht(t, e, a, !1), n = (a & t.childLanes) !== 0, $1 || n) {
        if (l = q1, l !== null && (i = E1(l, a), i !== 0 && i !== u.retryLane))
          throw u.retryLane = i, lt(t, i), x2(l, t, i), K3;
        P5(), e = Sl(
          t,
          e,
          a
        );
      } else
        t = u.treeContext, L1 = Y2(i.nextSibling), u2 = e, h1 = !0, T0 = null, H2 = !1, t !== null && ca(e, t), e = Q5(e, l), e.flags |= 4096;
      return e;
    }
    return t = c0(t.child, {
      mode: l.mode,
      children: l.children
    }), t.ref = e.ref, e.child = t, t.return = e, t;
  }
  function G5(t, e) {
    var a = e.ref;
    if (a === null)
      t !== null && t.ref !== null && (e.flags |= 4194816);
    else {
      if (typeof a != "function" && typeof a != "object")
        throw Error(r(284));
      (t === null || t.ref !== a) && (e.flags |= 4194816);
    }
  }
  function J3(t, e, a, l, n) {
    return ct(e), a = T3(
      t,
      e,
      a,
      l,
      void 0,
      n
    ), l = E3(), t !== null && !$1 ? (N3(t, e, n), m0(t, e, n)) : (h1 && l && s3(e), e.flags |= 1, c2(t, e, a, n), e.child);
  }
  function xl(t, e, a, l, n, u) {
    return ct(e), e.updateQueue = null, a = za(
      e,
      l,
      a,
      n
    ), Ma(t), l = E3(), t !== null && !$1 ? (N3(t, e, u), m0(t, e, u)) : (h1 && l && s3(e), e.flags |= 1, c2(t, e, a, u), e.child);
  }
  function wl(t, e, a, l, n) {
    if (ct(e), e.stateNode === null) {
      var u = Ct, i = a.contextType;
      typeof i == "object" && i !== null && (u = i2(i)), u = new a(l, u), e.memoizedState = u.state !== null && u.state !== void 0 ? u.state : null, u.updater = Z3, e.stateNode = u, u._reactInternals = e, u = e.stateNode, u.props = l, u.state = e.memoizedState, u.refs = {}, g3(e), i = a.contextType, u.context = typeof i == "object" && i !== null ? i2(i) : Ct, u.state = e.memoizedState, i = a.getDerivedStateFromProps, typeof i == "function" && (G3(
        e,
        a,
        i,
        l
      ), u.state = e.memoizedState), typeof a.getDerivedStateFromProps == "function" || typeof u.getSnapshotBeforeUpdate == "function" || typeof u.UNSAFE_componentWillMount != "function" && typeof u.componentWillMount != "function" || (i = u.state, typeof u.componentWillMount == "function" && u.componentWillMount(), typeof u.UNSAFE_componentWillMount == "function" && u.UNSAFE_componentWillMount(), i !== u.state && Z3.enqueueReplaceState(u, u.state, null), E4(e, l, u, n), T4(), u.state = e.memoizedState), typeof u.componentDidMount == "function" && (e.flags |= 4194308), l = !0;
    } else if (t === null) {
      u = e.stateNode;
      var s = e.memoizedProps, o = mt(a, s);
      u.props = o;
      var S = u.context, T = a.contextType;
      i = Ct, typeof T == "object" && T !== null && (i = i2(T));
      var j = a.getDerivedStateFromProps;
      T = typeof j == "function" || typeof u.getSnapshotBeforeUpdate == "function", s = e.pendingProps !== s, T || typeof u.UNSAFE_componentWillReceiveProps != "function" && typeof u.componentWillReceiveProps != "function" || (s || S !== i) && rl(
        e,
        u,
        l,
        i
      ), D0 = !1;
      var w = e.memoizedState;
      u.state = w, E4(e, l, u, n), T4(), S = e.memoizedState, s || w !== S || D0 ? (typeof j == "function" && (G3(
        e,
        a,
        j,
        l
      ), S = e.memoizedState), (o = D0 || sl(
        e,
        a,
        o,
        l,
        w,
        S,
        i
      )) ? (T || typeof u.UNSAFE_componentWillMount != "function" && typeof u.componentWillMount != "function" || (typeof u.componentWillMount == "function" && u.componentWillMount(), typeof u.UNSAFE_componentWillMount == "function" && u.UNSAFE_componentWillMount()), typeof u.componentDidMount == "function" && (e.flags |= 4194308)) : (typeof u.componentDidMount == "function" && (e.flags |= 4194308), e.memoizedProps = l, e.memoizedState = S), u.props = l, u.state = S, u.context = i, l = o) : (typeof u.componentDidMount == "function" && (e.flags |= 4194308), l = !1);
    } else {
      u = e.stateNode, v3(t, e), i = e.memoizedProps, T = mt(a, i), u.props = T, j = e.pendingProps, w = u.context, S = a.contextType, o = Ct, typeof S == "object" && S !== null && (o = i2(S)), s = a.getDerivedStateFromProps, (S = typeof s == "function" || typeof u.getSnapshotBeforeUpdate == "function") || typeof u.UNSAFE_componentWillReceiveProps != "function" && typeof u.componentWillReceiveProps != "function" || (i !== j || w !== o) && rl(
        e,
        u,
        l,
        o
      ), D0 = !1, w = e.memoizedState, u.state = w, E4(e, l, u, n), T4();
      var z = e.memoizedState;
      i !== j || w !== z || D0 || t !== null && t.dependencies !== null && M5(t.dependencies) ? (typeof s == "function" && (G3(
        e,
        a,
        s,
        l
      ), z = e.memoizedState), (T = D0 || sl(
        e,
        a,
        T,
        l,
        w,
        z,
        o
      ) || t !== null && t.dependencies !== null && M5(t.dependencies)) ? (S || typeof u.UNSAFE_componentWillUpdate != "function" && typeof u.componentWillUpdate != "function" || (typeof u.componentWillUpdate == "function" && u.componentWillUpdate(l, z, o), typeof u.UNSAFE_componentWillUpdate == "function" && u.UNSAFE_componentWillUpdate(
        l,
        z,
        o
      )), typeof u.componentDidUpdate == "function" && (e.flags |= 4), typeof u.getSnapshotBeforeUpdate == "function" && (e.flags |= 1024)) : (typeof u.componentDidUpdate != "function" || i === t.memoizedProps && w === t.memoizedState || (e.flags |= 4), typeof u.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && w === t.memoizedState || (e.flags |= 1024), e.memoizedProps = l, e.memoizedState = z), u.props = l, u.state = z, u.context = o, l = T) : (typeof u.componentDidUpdate != "function" || i === t.memoizedProps && w === t.memoizedState || (e.flags |= 4), typeof u.getSnapshotBeforeUpdate != "function" || i === t.memoizedProps && w === t.memoizedState || (e.flags |= 1024), l = !1);
    }
    return u = l, G5(t, e), l = (e.flags & 128) !== 0, u || l ? (u = e.stateNode, a = l && typeof a.getDerivedStateFromError != "function" ? null : u.render(), e.flags |= 1, t !== null && l ? (e.child = ot(
      e,
      t.child,
      null,
      n
    ), e.child = ot(
      e,
      null,
      a,
      n
    )) : c2(t, e, a, n), e.memoizedState = u.state, t = e.child) : t = m0(
      t,
      e,
      n
    ), t;
  }
  function Ml(t, e, a, l) {
    return ut(), e.flags |= 256, c2(t, e, a, l), e.child;
  }
  var k3 = {
    dehydrated: null,
    treeContext: null,
    retryLane: 0,
    hydrationErrors: null
  };
  function $3(t) {
    return { baseLanes: t, cachePool: ma() };
  }
  function W3(t, e, a) {
    return t = t !== null ? t.childLanes & ~a : 0, e && (t |= N2), t;
  }
  function zl(t, e, a) {
    var l = e.pendingProps, n = !1, u = (e.flags & 128) !== 0, i;
    if ((i = u) || (i = t !== null && t.memoizedState === null ? !1 : (V1.current & 2) !== 0), i && (n = !0, e.flags &= -129), i = (e.flags & 32) !== 0, e.flags &= -33, t === null) {
      if (h1) {
        if (n ? C0(e) : U0(), (t = L1) ? (t = C8(
          t,
          H2
        ), t = t !== null && t.data !== "&" ? t : null, t !== null && (e.memoizedState = {
          dehydrated: t,
          treeContext: A0 !== null ? { id: W2, overflow: F2 } : null,
          retryLane: 536870912,
          hydrationErrors: null
        }, a = na(t), a.return = e, e.child = a, u2 = e, L1 = null)) : t = null, t === null) throw E0(e);
        return je(t) ? e.lanes = 32 : e.lanes = 536870912, null;
      }
      var s = l.children;
      return l = l.fallback, n ? (U0(), n = e.mode, s = Z5(
        { mode: "hidden", children: s },
        n
      ), l = nt(
        l,
        n,
        a,
        null
      ), s.return = e, l.return = e, s.sibling = l, e.child = s, l = e.child, l.memoizedState = $3(a), l.childLanes = W3(
        t,
        i,
        a
      ), e.memoizedState = k3, C4(null, l)) : (C0(e), F3(e, s));
    }
    var o = t.memoizedState;
    if (o !== null && (s = o.dehydrated, s !== null)) {
      if (u)
        e.flags & 256 ? (C0(e), e.flags &= -257, e = I3(
          t,
          e,
          a
        )) : e.memoizedState !== null ? (U0(), e.child = t.child, e.flags |= 128, e = null) : (U0(), s = l.fallback, n = e.mode, l = Z5(
          { mode: "visible", children: l.children },
          n
        ), s = nt(
          s,
          n,
          a,
          null
        ), s.flags |= 2, l.return = e, s.return = e, l.sibling = s, e.child = l, ot(
          e,
          t.child,
          null,
          a
        ), l = e.child, l.memoizedState = $3(a), l.childLanes = W3(
          t,
          i,
          a
        ), e.memoizedState = k3, e = C4(null, l));
      else if (C0(e), je(s)) {
        if (i = s.nextSibling && s.nextSibling.dataset, i) var S = i.dgst;
        i = S, l = Error(r(419)), l.stack = "", l.digest = i, S4({ value: l, source: null, stack: null }), e = I3(
          t,
          e,
          a
        );
      } else if ($1 || Ht(t, e, a, !1), i = (a & t.childLanes) !== 0, $1 || i) {
        if (i = q1, i !== null && (l = E1(i, a), l !== 0 && l !== o.retryLane))
          throw o.retryLane = l, lt(t, l), x2(i, t, l), K3;
        Oe(s) || P5(), e = I3(
          t,
          e,
          a
        );
      } else
        Oe(s) ? (e.flags |= 192, e.child = t.child, e = null) : (t = o.treeContext, L1 = Y2(
          s.nextSibling
        ), u2 = e, h1 = !0, T0 = null, H2 = !1, t !== null && ca(e, t), e = F3(
          e,
          l.children
        ), e.flags |= 4096);
      return e;
    }
    return n ? (U0(), s = l.fallback, n = e.mode, o = t.child, S = o.sibling, l = c0(o, {
      mode: "hidden",
      children: l.children
    }), l.subtreeFlags = o.subtreeFlags & 65011712, S !== null ? s = c0(
      S,
      s
    ) : (s = nt(
      s,
      n,
      a,
      null
    ), s.flags |= 2), s.return = e, l.return = e, l.sibling = s, e.child = l, C4(null, l), l = e.child, s = t.child.memoizedState, s === null ? s = $3(a) : (n = s.cachePool, n !== null ? (o = J1._currentValue, n = n.parent !== o ? { parent: o, pool: o } : n) : n = ma(), s = {
      baseLanes: s.baseLanes | a,
      cachePool: n
    }), l.memoizedState = s, l.childLanes = W3(
      t,
      i,
      a
    ), e.memoizedState = k3, C4(t.child, l)) : (C0(e), a = t.child, t = a.sibling, a = c0(a, {
      mode: "visible",
      children: l.children
    }), a.return = e, a.sibling = null, t !== null && (i = e.deletions, i === null ? (e.deletions = [t], e.flags |= 16) : i.push(t)), e.child = a, e.memoizedState = null, a);
  }
  function F3(t, e) {
    return e = Z5(
      { mode: "visible", children: e },
      t.mode
    ), e.return = t, t.child = e;
  }
  function Z5(t, e) {
    return t = z2(22, t, null, e), t.lanes = 0, t;
  }
  function I3(t, e, a) {
    return ot(e, t.child, null, a), t = F3(
      e,
      e.pendingProps.children
    ), t.flags |= 2, e.memoizedState = null, t;
  }
  function Al(t, e, a) {
    t.lanes |= e;
    var l = t.alternate;
    l !== null && (l.lanes |= e), m3(t.return, e, a);
  }
  function P3(t, e, a, l, n, u) {
    var i = t.memoizedState;
    i === null ? t.memoizedState = {
      isBackwards: e,
      rendering: null,
      renderingStartTime: 0,
      last: l,
      tail: a,
      tailMode: n,
      treeForkCount: u
    } : (i.isBackwards = e, i.rendering = null, i.renderingStartTime = 0, i.last = l, i.tail = a, i.tailMode = n, i.treeForkCount = u);
  }
  function Tl(t, e, a) {
    var l = e.pendingProps, n = l.revealOrder, u = l.tail;
    l = l.children;
    var i = V1.current, s = (i & 2) !== 0;
    if (s ? (i = i & 1 | 2, e.flags |= 128) : i &= 1, H(V1, i), c2(t, e, l, a), l = h1 ? v4 : 0, !s && t !== null && (t.flags & 128) !== 0)
      t: for (t = e.child; t !== null; ) {
        if (t.tag === 13)
          t.memoizedState !== null && Al(t, a, e);
        else if (t.tag === 19)
          Al(t, a, e);
        else if (t.child !== null) {
          t.child.return = t, t = t.child;
          continue;
        }
        if (t === e) break t;
        for (; t.sibling === null; ) {
          if (t.return === null || t.return === e)
            break t;
          t = t.return;
        }
        t.sibling.return = t.return, t = t.sibling;
      }
    switch (n) {
      case "forwards":
        for (a = e.child, n = null; a !== null; )
          t = a.alternate, t !== null && j5(t) === null && (n = a), a = a.sibling;
        a = n, a === null ? (n = e.child, e.child = null) : (n = a.sibling, a.sibling = null), P3(
          e,
          !1,
          n,
          a,
          u,
          l
        );
        break;
      case "backwards":
      case "unstable_legacy-backwards":
        for (a = null, n = e.child, e.child = null; n !== null; ) {
          if (t = n.alternate, t !== null && j5(t) === null) {
            e.child = n;
            break;
          }
          t = n.sibling, n.sibling = a, a = n, n = t;
        }
        P3(
          e,
          !0,
          a,
          null,
          u,
          l
        );
        break;
      case "together":
        P3(
          e,
          !1,
          null,
          null,
          void 0,
          l
        );
        break;
      default:
        e.memoizedState = null;
    }
    return e.child;
  }
  function m0(t, e, a) {
    if (t !== null && (e.dependencies = t.dependencies), H0 |= e.lanes, (a & e.childLanes) === 0)
      if (t !== null) {
        if (Ht(
          t,
          e,
          a,
          !1
        ), (a & e.childLanes) === 0)
          return null;
      } else return null;
    if (t !== null && e.child !== t.child)
      throw Error(r(153));
    if (e.child !== null) {
      for (t = e.child, a = c0(t, t.pendingProps), e.child = a, a.return = e; t.sibling !== null; )
        t = t.sibling, a = a.sibling = c0(t, t.pendingProps), a.return = e;
      a.sibling = null;
    }
    return e.child;
  }
  function te(t, e) {
    return (t.lanes & e) !== 0 ? !0 : (t = t.dependencies, !!(t !== null && M5(t)));
  }
  function J9(t, e, a) {
    switch (e.tag) {
      case 3:
        I1(e, e.stateNode.containerInfo), N0(e, J1, t.memoizedState.cache), ut();
        break;
      case 27:
      case 5:
        x0(e);
        break;
      case 4:
        I1(e, e.stateNode.containerInfo);
        break;
      case 10:
        N0(
          e,
          e.type,
          e.memoizedProps.value
        );
        break;
      case 31:
        if (e.memoizedState !== null)
          return e.flags |= 128, z3(e), null;
        break;
      case 13:
        var l = e.memoizedState;
        if (l !== null)
          return l.dehydrated !== null ? (C0(e), e.flags |= 128, null) : (a & e.child.childLanes) !== 0 ? zl(t, e, a) : (C0(e), t = m0(
            t,
            e,
            a
          ), t !== null ? t.sibling : null);
        C0(e);
        break;
      case 19:
        var n = (t.flags & 128) !== 0;
        if (l = (a & e.childLanes) !== 0, l || (Ht(
          t,
          e,
          a,
          !1
        ), l = (a & e.childLanes) !== 0), n) {
          if (l)
            return Tl(
              t,
              e,
              a
            );
          e.flags |= 128;
        }
        if (n = e.memoizedState, n !== null && (n.rendering = null, n.tail = null, n.lastEffect = null), H(V1, V1.current), l) break;
        return null;
      case 22:
        return e.lanes = 0, gl(
          t,
          e,
          a,
          e.pendingProps
        );
      case 24:
        N0(e, J1, t.memoizedState.cache);
    }
    return m0(t, e, a);
  }
  function El(t, e, a) {
    if (t !== null)
      if (t.memoizedProps !== e.pendingProps)
        $1 = !0;
      else {
        if (!te(t, a) && (e.flags & 128) === 0)
          return $1 = !1, J9(
            t,
            e,
            a
          );
        $1 = (t.flags & 131072) !== 0;
      }
    else
      $1 = !1, h1 && (e.flags & 1048576) !== 0 && ia(e, v4, e.index);
    switch (e.lanes = 0, e.tag) {
      case 16:
        t: {
          var l = e.pendingProps;
          if (t = rt(e.elementType), e.type = t, typeof t == "function")
            u3(t) ? (l = mt(t, l), e.tag = 1, e = wl(
              null,
              e,
              t,
              l,
              a
            )) : (e.tag = 0, e = J3(
              null,
              e,
              t,
              l,
              a
            ));
          else {
            if (t != null) {
              var n = t.$$typeof;
              if (n === I) {
                e.tag = 11, e = hl(
                  null,
                  e,
                  t,
                  l,
                  a
                );
                break t;
              } else if (n === $) {
                e.tag = 14, e = _l(
                  null,
                  e,
                  t,
                  l,
                  a
                );
                break t;
              }
            }
            throw e = O1(t) || t, Error(r(306, e, ""));
          }
        }
        return e;
      case 0:
        return J3(
          t,
          e,
          e.type,
          e.pendingProps,
          a
        );
      case 1:
        return l = e.type, n = mt(
          l,
          e.pendingProps
        ), wl(
          t,
          e,
          l,
          n,
          a
        );
      case 3:
        t: {
          if (I1(
            e,
            e.stateNode.containerInfo
          ), t === null) throw Error(r(387));
          l = e.pendingProps;
          var u = e.memoizedState;
          n = u.element, v3(t, e), E4(e, l, null, a);
          var i = e.memoizedState;
          if (l = i.cache, N0(e, J1, l), l !== u.cache && p3(
            e,
            [J1],
            a,
            !0
          ), T4(), l = i.element, u.isDehydrated)
            if (u = {
              element: l,
              isDehydrated: !1,
              cache: i.cache
            }, e.updateQueue.baseState = u, e.memoizedState = u, e.flags & 256) {
              e = Ml(
                t,
                e,
                l,
                a
              );
              break t;
            } else if (l !== n) {
              n = U2(
                Error(r(424)),
                e
              ), S4(n), e = Ml(
                t,
                e,
                l,
                a
              );
              break t;
            } else
              for (t = e.stateNode.containerInfo, t.nodeType === 9 ? t = t.body : t = t.nodeName === "HTML" ? t.ownerDocument.body : t, L1 = Y2(t.firstChild), u2 = e, h1 = !0, T0 = null, H2 = !0, a = ga(
                e,
                null,
                l,
                a
              ), e.child = a; a; )
                a.flags = a.flags & -3 | 4096, a = a.sibling;
          else {
            if (ut(), l === n) {
              e = m0(
                t,
                e,
                a
              );
              break t;
            }
            c2(t, e, l, a);
          }
          e = e.child;
        }
        return e;
      case 26:
        return G5(t, e), t === null ? (a = Y8(
          e.type,
          null,
          e.pendingProps,
          null
        )) ? e.memoizedState = a : h1 || (a = e.type, t = e.pendingProps, l = i6(
          s1.current
        ).createElement(a), l[n2] = e, l[h2] = t, s2(l, a, t), e2(l), e.stateNode = l) : e.memoizedState = Y8(
          e.type,
          t.memoizedProps,
          e.pendingProps,
          t.memoizedState
        ), null;
      case 27:
        return x0(e), t === null && h1 && (l = e.stateNode = q8(
          e.type,
          e.pendingProps,
          s1.current
        ), u2 = e, H2 = !0, n = L1, Q0(e.type) ? (Ce = n, L1 = Y2(l.firstChild)) : L1 = n), c2(
          t,
          e,
          e.pendingProps.children,
          a
        ), G5(t, e), t === null && (e.flags |= 4194304), e.child;
      case 5:
        return t === null && h1 && ((n = l = L1) && (l = wu(
          l,
          e.type,
          e.pendingProps,
          H2
        ), l !== null ? (e.stateNode = l, u2 = e, L1 = Y2(l.firstChild), H2 = !1, n = !0) : n = !1), n || E0(e)), x0(e), n = e.type, u = e.pendingProps, i = t !== null ? t.memoizedProps : null, l = u.children, Ee(n, u) ? l = null : i !== null && Ee(n, i) && (e.flags |= 32), e.memoizedState !== null && (n = T3(
          t,
          e,
          B9,
          null,
          null,
          a
        ), k4._currentValue = n), G5(t, e), c2(t, e, l, a), e.child;
      case 6:
        return t === null && h1 && ((t = a = L1) && (a = Mu(
          a,
          e.pendingProps,
          H2
        ), a !== null ? (e.stateNode = a, u2 = e, L1 = null, t = !0) : t = !1), t || E0(e)), null;
      case 13:
        return zl(t, e, a);
      case 4:
        return I1(
          e,
          e.stateNode.containerInfo
        ), l = e.pendingProps, t === null ? e.child = ot(
          e,
          null,
          l,
          a
        ) : c2(t, e, l, a), e.child;
      case 11:
        return hl(
          t,
          e,
          e.type,
          e.pendingProps,
          a
        );
      case 7:
        return c2(
          t,
          e,
          e.pendingProps,
          a
        ), e.child;
      case 8:
        return c2(
          t,
          e,
          e.pendingProps.children,
          a
        ), e.child;
      case 12:
        return c2(
          t,
          e,
          e.pendingProps.children,
          a
        ), e.child;
      case 10:
        return l = e.pendingProps, N0(e, e.type, l.value), c2(t, e, l.children, a), e.child;
      case 9:
        return n = e.type._context, l = e.pendingProps.children, ct(e), n = i2(n), l = l(n), e.flags |= 1, c2(t, e, l, a), e.child;
      case 14:
        return _l(
          t,
          e,
          e.type,
          e.pendingProps,
          a
        );
      case 15:
        return yl(
          t,
          e,
          e.type,
          e.pendingProps,
          a
        );
      case 19:
        return Tl(t, e, a);
      case 31:
        return K9(t, e, a);
      case 22:
        return gl(
          t,
          e,
          a,
          e.pendingProps
        );
      case 24:
        return ct(e), l = i2(J1), t === null ? (n = _3(), n === null && (n = q1, u = b3(), n.pooledCache = u, u.refCount++, u !== null && (n.pooledCacheLanes |= a), n = u), e.memoizedState = { parent: l, cache: n }, g3(e), N0(e, J1, n)) : ((t.lanes & a) !== 0 && (v3(t, e), E4(e, null, null, a), T4()), n = t.memoizedState, u = e.memoizedState, n.parent !== l ? (n = { parent: l, cache: l }, e.memoizedState = n, e.lanes === 0 && (e.memoizedState = e.updateQueue.baseState = n), N0(e, J1, l)) : (l = u.cache, N0(e, J1, l), l !== n.cache && p3(
          e,
          [J1],
          a,
          !0
        ))), c2(
          t,
          e,
          e.pendingProps.children,
          a
        ), e.child;
      case 29:
        throw e.pendingProps;
    }
    throw Error(r(156, e.tag));
  }
  function p0(t) {
    t.flags |= 4;
  }
  function ee(t, e, a, l, n) {
    if ((e = (t.mode & 32) !== 0) && (e = !1), e) {
      if (t.flags |= 16777216, (n & 335544128) === n)
        if (t.stateNode.complete) t.flags |= 8192;
        else if (e8()) t.flags |= 8192;
        else
          throw ft = E5, y3;
    } else t.flags &= -16777217;
  }
  function Nl(t, e) {
    if (e.type !== "stylesheet" || (e.state.loading & 4) !== 0)
      t.flags &= -16777217;
    else if (t.flags |= 16777216, !Z8(e))
      if (e8()) t.flags |= 8192;
      else
        throw ft = E5, y3;
  }
  function V5(t, e) {
    e !== null && (t.flags |= 4), t.flags & 16384 && (e = t.tag !== 22 ? y1() : 536870912, t.lanes |= e, $t |= e);
  }
  function U4(t, e) {
    if (!h1)
      switch (t.tailMode) {
        case "hidden":
          e = t.tail;
          for (var a = null; e !== null; )
            e.alternate !== null && (a = e), e = e.sibling;
          a === null ? t.tail = null : a.sibling = null;
          break;
        case "collapsed":
          a = t.tail;
          for (var l = null; a !== null; )
            a.alternate !== null && (l = a), a = a.sibling;
          l === null ? e || t.tail === null ? t.tail = null : t.tail.sibling = null : l.sibling = null;
      }
  }
  function X1(t) {
    var e = t.alternate !== null && t.alternate.child === t.child, a = 0, l = 0;
    if (e)
      for (var n = t.child; n !== null; )
        a |= n.lanes | n.childLanes, l |= n.subtreeFlags & 65011712, l |= n.flags & 65011712, n.return = t, n = n.sibling;
    else
      for (n = t.child; n !== null; )
        a |= n.lanes | n.childLanes, l |= n.subtreeFlags, l |= n.flags, n.return = t, n = n.sibling;
    return t.subtreeFlags |= l, t.childLanes = a, e;
  }
  function k9(t, e, a) {
    var l = e.pendingProps;
    switch (r3(e), e.tag) {
      case 16:
      case 15:
      case 0:
      case 11:
      case 7:
      case 8:
      case 12:
      case 9:
      case 14:
        return X1(e), null;
      case 1:
        return X1(e), null;
      case 3:
        return a = e.stateNode, l = null, t !== null && (l = t.memoizedState.cache), e.memoizedState.cache !== l && (e.flags |= 2048), f0(J1), Y1(), a.pendingContext && (a.context = a.pendingContext, a.pendingContext = null), (t === null || t.child === null) && (qt(e) ? p0(e) : t === null || t.memoizedState.isDehydrated && (e.flags & 256) === 0 || (e.flags |= 1024, o3())), X1(e), null;
      case 26:
        var n = e.type, u = e.memoizedState;
        return t === null ? (p0(e), u !== null ? (X1(e), Nl(e, u)) : (X1(e), ee(
          e,
          n,
          null,
          l,
          a
        ))) : u ? u !== t.memoizedState ? (p0(e), X1(e), Nl(e, u)) : (X1(e), e.flags &= -16777217) : (t = t.memoizedProps, t !== l && p0(e), X1(e), ee(
          e,
          n,
          t,
          l,
          a
        )), null;
      case 27:
        if (t0(e), a = s1.current, n = e.type, t !== null && e.stateNode != null)
          t.memoizedProps !== l && p0(e);
        else {
          if (!l) {
            if (e.stateNode === null)
              throw Error(r(166));
            return X1(e), null;
          }
          t = B.current, qt(e) ? sa(e) : (t = q8(n, l, a), e.stateNode = t, p0(e));
        }
        return X1(e), null;
      case 5:
        if (t0(e), n = e.type, t !== null && e.stateNode != null)
          t.memoizedProps !== l && p0(e);
        else {
          if (!l) {
            if (e.stateNode === null)
              throw Error(r(166));
            return X1(e), null;
          }
          if (u = B.current, qt(e))
            sa(e);
          else {
            var i = i6(
              s1.current
            );
            switch (u) {
              case 1:
                u = i.createElementNS(
                  "http://www.w3.org/2000/svg",
                  n
                );
                break;
              case 2:
                u = i.createElementNS(
                  "http://www.w3.org/1998/Math/MathML",
                  n
                );
                break;
              default:
                switch (n) {
                  case "svg":
                    u = i.createElementNS(
                      "http://www.w3.org/2000/svg",
                      n
                    );
                    break;
                  case "math":
                    u = i.createElementNS(
                      "http://www.w3.org/1998/Math/MathML",
                      n
                    );
                    break;
                  case "script":
                    u = i.createElement("div"), u.innerHTML = "<script><\/script>", u = u.removeChild(
                      u.firstChild
                    );
                    break;
                  case "select":
                    u = typeof l.is == "string" ? i.createElement("select", {
                      is: l.is
                    }) : i.createElement("select"), l.multiple ? u.multiple = !0 : l.size && (u.size = l.size);
                    break;
                  default:
                    u = typeof l.is == "string" ? i.createElement(n, { is: l.is }) : i.createElement(n);
                }
            }
            u[n2] = e, u[h2] = l;
            t: for (i = e.child; i !== null; ) {
              if (i.tag === 5 || i.tag === 6)
                u.appendChild(i.stateNode);
              else if (i.tag !== 4 && i.tag !== 27 && i.child !== null) {
                i.child.return = i, i = i.child;
                continue;
              }
              if (i === e) break t;
              for (; i.sibling === null; ) {
                if (i.return === null || i.return === e)
                  break t;
                i = i.return;
              }
              i.sibling.return = i.return, i = i.sibling;
            }
            e.stateNode = u;
            t: switch (s2(u, n, l), n) {
              case "button":
              case "input":
              case "select":
              case "textarea":
                l = !!l.autoFocus;
                break t;
              case "img":
                l = !0;
                break t;
              default:
                l = !1;
            }
            l && p0(e);
          }
        }
        return X1(e), ee(
          e,
          e.type,
          t === null ? null : t.memoizedProps,
          e.pendingProps,
          a
        ), null;
      case 6:
        if (t && e.stateNode != null)
          t.memoizedProps !== l && p0(e);
        else {
          if (typeof l != "string" && e.stateNode === null)
            throw Error(r(166));
          if (t = s1.current, qt(e)) {
            if (t = e.stateNode, a = e.memoizedProps, l = null, n = u2, n !== null)
              switch (n.tag) {
                case 27:
                case 5:
                  l = n.memoizedProps;
              }
            t[n2] = e, t = !!(t.nodeValue === a || l !== null && l.suppressHydrationWarning === !0 || z8(t.nodeValue, a)), t || E0(e, !0);
          } else
            t = i6(t).createTextNode(
              l
            ), t[n2] = e, e.stateNode = t;
        }
        return X1(e), null;
      case 31:
        if (a = e.memoizedState, t === null || t.memoizedState !== null) {
          if (l = qt(e), a !== null) {
            if (t === null) {
              if (!l) throw Error(r(318));
              if (t = e.memoizedState, t = t !== null ? t.dehydrated : null, !t) throw Error(r(557));
              t[n2] = e;
            } else
              ut(), (e.flags & 128) === 0 && (e.memoizedState = null), e.flags |= 4;
            X1(e), t = !1;
          } else
            a = o3(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = a), t = !0;
          if (!t)
            return e.flags & 256 ? (T2(e), e) : (T2(e), null);
          if ((e.flags & 128) !== 0)
            throw Error(r(558));
        }
        return X1(e), null;
      case 13:
        if (l = e.memoizedState, t === null || t.memoizedState !== null && t.memoizedState.dehydrated !== null) {
          if (n = qt(e), l !== null && l.dehydrated !== null) {
            if (t === null) {
              if (!n) throw Error(r(318));
              if (n = e.memoizedState, n = n !== null ? n.dehydrated : null, !n) throw Error(r(317));
              n[n2] = e;
            } else
              ut(), (e.flags & 128) === 0 && (e.memoizedState = null), e.flags |= 4;
            X1(e), n = !1;
          } else
            n = o3(), t !== null && t.memoizedState !== null && (t.memoizedState.hydrationErrors = n), n = !0;
          if (!n)
            return e.flags & 256 ? (T2(e), e) : (T2(e), null);
        }
        return T2(e), (e.flags & 128) !== 0 ? (e.lanes = a, e) : (a = l !== null, t = t !== null && t.memoizedState !== null, a && (l = e.child, n = null, l.alternate !== null && l.alternate.memoizedState !== null && l.alternate.memoizedState.cachePool !== null && (n = l.alternate.memoizedState.cachePool.pool), u = null, l.memoizedState !== null && l.memoizedState.cachePool !== null && (u = l.memoizedState.cachePool.pool), u !== n && (l.flags |= 2048)), a !== t && a && (e.child.flags |= 8192), V5(e, e.updateQueue), X1(e), null);
      case 4:
        return Y1(), t === null && we(e.stateNode.containerInfo), X1(e), null;
      case 10:
        return f0(e.type), X1(e), null;
      case 19:
        if (N(V1), l = e.memoizedState, l === null) return X1(e), null;
        if (n = (e.flags & 128) !== 0, u = l.rendering, u === null)
          if (n) U4(l, !1);
          else {
            if (Z1 !== 0 || t !== null && (t.flags & 128) !== 0)
              for (t = e.child; t !== null; ) {
                if (u = j5(t), u !== null) {
                  for (e.flags |= 128, U4(l, !1), t = u.updateQueue, e.updateQueue = t, V5(e, t), e.subtreeFlags = 0, t = a, a = e.child; a !== null; )
                    la(a, t), a = a.sibling;
                  return H(
                    V1,
                    V1.current & 1 | 2
                  ), h1 && s0(e, l.treeForkCount), e.child;
                }
                t = t.sibling;
              }
            l.tail !== null && d2() > W5 && (e.flags |= 128, n = !0, U4(l, !1), e.lanes = 4194304);
          }
        else {
          if (!n)
            if (t = j5(u), t !== null) {
              if (e.flags |= 128, n = !0, t = t.updateQueue, e.updateQueue = t, V5(e, t), U4(l, !0), l.tail === null && l.tailMode === "hidden" && !u.alternate && !h1)
                return X1(e), null;
            } else
              2 * d2() - l.renderingStartTime > W5 && a !== 536870912 && (e.flags |= 128, n = !0, U4(l, !1), e.lanes = 4194304);
          l.isBackwards ? (u.sibling = e.child, e.child = u) : (t = l.last, t !== null ? t.sibling = u : e.child = u, l.last = u);
        }
        return l.tail !== null ? (t = l.tail, l.rendering = t, l.tail = t.sibling, l.renderingStartTime = d2(), t.sibling = null, a = V1.current, H(
          V1,
          n ? a & 1 | 2 : a & 1
        ), h1 && s0(e, l.treeForkCount), t) : (X1(e), null);
      case 22:
      case 23:
        return T2(e), M3(), l = e.memoizedState !== null, t !== null ? t.memoizedState !== null !== l && (e.flags |= 8192) : l && (e.flags |= 8192), l ? (a & 536870912) !== 0 && (e.flags & 128) === 0 && (X1(e), e.subtreeFlags & 6 && (e.flags |= 8192)) : X1(e), a = e.updateQueue, a !== null && V5(e, a.retryQueue), a = null, t !== null && t.memoizedState !== null && t.memoizedState.cachePool !== null && (a = t.memoizedState.cachePool.pool), l = null, e.memoizedState !== null && e.memoizedState.cachePool !== null && (l = e.memoizedState.cachePool.pool), l !== a && (e.flags |= 2048), t !== null && N(st), null;
      case 24:
        return a = null, t !== null && (a = t.memoizedState.cache), e.memoizedState.cache !== a && (e.flags |= 2048), f0(J1), X1(e), null;
      case 25:
        return null;
      case 30:
        return null;
    }
    throw Error(r(156, e.tag));
  }
  function $9(t, e) {
    switch (r3(e), e.tag) {
      case 1:
        return t = e.flags, t & 65536 ? (e.flags = t & -65537 | 128, e) : null;
      case 3:
        return f0(J1), Y1(), t = e.flags, (t & 65536) !== 0 && (t & 128) === 0 ? (e.flags = t & -65537 | 128, e) : null;
      case 26:
      case 27:
      case 5:
        return t0(e), null;
      case 31:
        if (e.memoizedState !== null) {
          if (T2(e), e.alternate === null)
            throw Error(r(340));
          ut();
        }
        return t = e.flags, t & 65536 ? (e.flags = t & -65537 | 128, e) : null;
      case 13:
        if (T2(e), t = e.memoizedState, t !== null && t.dehydrated !== null) {
          if (e.alternate === null)
            throw Error(r(340));
          ut();
        }
        return t = e.flags, t & 65536 ? (e.flags = t & -65537 | 128, e) : null;
      case 19:
        return N(V1), null;
      case 4:
        return Y1(), null;
      case 10:
        return f0(e.type), null;
      case 22:
      case 23:
        return T2(e), M3(), t !== null && N(st), t = e.flags, t & 65536 ? (e.flags = t & -65537 | 128, e) : null;
      case 24:
        return f0(J1), null;
      case 25:
        return null;
      default:
        return null;
    }
  }
  function Dl(t, e) {
    switch (r3(e), e.tag) {
      case 3:
        f0(J1), Y1();
        break;
      case 26:
      case 27:
      case 5:
        t0(e);
        break;
      case 4:
        Y1();
        break;
      case 31:
        e.memoizedState !== null && T2(e);
        break;
      case 13:
        T2(e);
        break;
      case 19:
        N(V1);
        break;
      case 10:
        f0(e.type);
        break;
      case 22:
      case 23:
        T2(e), M3(), t !== null && N(st);
        break;
      case 24:
        f0(J1);
    }
  }
  function R4(t, e) {
    try {
      var a = e.updateQueue, l = a !== null ? a.lastEffect : null;
      if (l !== null) {
        var n = l.next;
        a = n;
        do {
          if ((a.tag & t) === t) {
            l = void 0;
            var u = a.create, i = a.inst;
            l = u(), i.destroy = l;
          }
          a = a.next;
        } while (a !== n);
      }
    } catch (s) {
      D1(e, e.return, s);
    }
  }
  function R0(t, e, a) {
    try {
      var l = e.updateQueue, n = l !== null ? l.lastEffect : null;
      if (n !== null) {
        var u = n.next;
        l = u;
        do {
          if ((l.tag & t) === t) {
            var i = l.inst, s = i.destroy;
            if (s !== void 0) {
              i.destroy = void 0, n = e;
              var o = a, S = s;
              try {
                S();
              } catch (T) {
                D1(
                  n,
                  o,
                  T
                );
              }
            }
          }
          l = l.next;
        } while (l !== u);
      }
    } catch (T) {
      D1(e, e.return, T);
    }
  }
  function Ol(t) {
    var e = t.updateQueue;
    if (e !== null) {
      var a = t.stateNode;
      try {
        Sa(e, a);
      } catch (l) {
        D1(t, t.return, l);
      }
    }
  }
  function jl(t, e, a) {
    a.props = mt(
      t.type,
      t.memoizedProps
    ), a.state = t.memoizedState;
    try {
      a.componentWillUnmount();
    } catch (l) {
      D1(t, e, l);
    }
  }
  function q4(t, e) {
    try {
      var a = t.ref;
      if (a !== null) {
        switch (t.tag) {
          case 26:
          case 27:
          case 5:
            var l = t.stateNode;
            break;
          case 30:
            l = t.stateNode;
            break;
          default:
            l = t.stateNode;
        }
        typeof a == "function" ? t.refCleanup = a(l) : a.current = l;
      }
    } catch (n) {
      D1(t, e, n);
    }
  }
  function I2(t, e) {
    var a = t.ref, l = t.refCleanup;
    if (a !== null)
      if (typeof l == "function")
        try {
          l();
        } catch (n) {
          D1(t, e, n);
        } finally {
          t.refCleanup = null, t = t.alternate, t != null && (t.refCleanup = null);
        }
      else if (typeof a == "function")
        try {
          a(null);
        } catch (n) {
          D1(t, e, n);
        }
      else a.current = null;
  }
  function Cl(t) {
    var e = t.type, a = t.memoizedProps, l = t.stateNode;
    try {
      t: switch (e) {
        case "button":
        case "input":
        case "select":
        case "textarea":
          a.autoFocus && l.focus();
          break t;
        case "img":
          a.src ? l.src = a.src : a.srcSet && (l.srcset = a.srcSet);
      }
    } catch (n) {
      D1(t, t.return, n);
    }
  }
  function ae(t, e, a) {
    try {
      var l = t.stateNode;
      _u(l, t.type, a, e), l[h2] = e;
    } catch (n) {
      D1(t, t.return, n);
    }
  }
  function Ul(t) {
    return t.tag === 5 || t.tag === 3 || t.tag === 26 || t.tag === 27 && Q0(t.type) || t.tag === 4;
  }
  function le(t) {
    t: for (; ; ) {
      for (; t.sibling === null; ) {
        if (t.return === null || Ul(t.return)) return null;
        t = t.return;
      }
      for (t.sibling.return = t.return, t = t.sibling; t.tag !== 5 && t.tag !== 6 && t.tag !== 18; ) {
        if (t.tag === 27 && Q0(t.type) || t.flags & 2 || t.child === null || t.tag === 4) continue t;
        t.child.return = t, t = t.child;
      }
      if (!(t.flags & 2)) return t.stateNode;
    }
  }
  function ne(t, e, a) {
    var l = t.tag;
    if (l === 5 || l === 6)
      t = t.stateNode, e ? (a.nodeType === 9 ? a.body : a.nodeName === "HTML" ? a.ownerDocument.body : a).insertBefore(t, e) : (e = a.nodeType === 9 ? a.body : a.nodeName === "HTML" ? a.ownerDocument.body : a, e.appendChild(t), a = a._reactRootContainer, a != null || e.onclick !== null || (e.onclick = u0));
    else if (l !== 4 && (l === 27 && Q0(t.type) && (a = t.stateNode, e = null), t = t.child, t !== null))
      for (ne(t, e, a), t = t.sibling; t !== null; )
        ne(t, e, a), t = t.sibling;
  }
  function K5(t, e, a) {
    var l = t.tag;
    if (l === 5 || l === 6)
      t = t.stateNode, e ? a.insertBefore(t, e) : a.appendChild(t);
    else if (l !== 4 && (l === 27 && Q0(t.type) && (a = t.stateNode), t = t.child, t !== null))
      for (K5(t, e, a), t = t.sibling; t !== null; )
        K5(t, e, a), t = t.sibling;
  }
  function Rl(t) {
    var e = t.stateNode, a = t.memoizedProps;
    try {
      for (var l = t.type, n = e.attributes; n.length; )
        e.removeAttributeNode(n[0]);
      s2(e, l, a), e[n2] = t, e[h2] = a;
    } catch (u) {
      D1(t, t.return, u);
    }
  }
  var b0 = !1, W1 = !1, ue = !1, ql = typeof WeakSet == "function" ? WeakSet : Set, a2 = null;
  function W9(t, e) {
    if (t = t.containerInfo, Ae = m6, t = k7(t), I6(t)) {
      if ("selectionStart" in t)
        var a = {
          start: t.selectionStart,
          end: t.selectionEnd
        };
      else
        t: {
          a = (a = t.ownerDocument) && a.defaultView || window;
          var l = a.getSelection && a.getSelection();
          if (l && l.rangeCount !== 0) {
            a = l.anchorNode;
            var n = l.anchorOffset, u = l.focusNode;
            l = l.focusOffset;
            try {
              a.nodeType, u.nodeType;
            } catch {
              a = null;
              break t;
            }
            var i = 0, s = -1, o = -1, S = 0, T = 0, j = t, w = null;
            e: for (; ; ) {
              for (var z; j !== a || n !== 0 && j.nodeType !== 3 || (s = i + n), j !== u || l !== 0 && j.nodeType !== 3 || (o = i + l), j.nodeType === 3 && (i += j.nodeValue.length), (z = j.firstChild) !== null; )
                w = j, j = z;
              for (; ; ) {
                if (j === t) break e;
                if (w === a && ++S === n && (s = i), w === u && ++T === l && (o = i), (z = j.nextSibling) !== null) break;
                j = w, w = j.parentNode;
              }
              j = z;
            }
            a = s === -1 || o === -1 ? null : { start: s, end: o };
          } else a = null;
        }
      a = a || { start: 0, end: 0 };
    } else a = null;
    for (Te = { focusedElem: t, selectionRange: a }, m6 = !1, a2 = e; a2 !== null; )
      if (e = a2, t = e.child, (e.subtreeFlags & 1028) !== 0 && t !== null)
        t.return = e, a2 = t;
      else
        for (; a2 !== null; ) {
          switch (e = a2, u = e.alternate, t = e.flags, e.tag) {
            case 0:
              if ((t & 4) !== 0 && (t = e.updateQueue, t = t !== null ? t.events : null, t !== null))
                for (a = 0; a < t.length; a++)
                  n = t[a], n.ref.impl = n.nextImpl;
              break;
            case 11:
            case 15:
              break;
            case 1:
              if ((t & 1024) !== 0 && u !== null) {
                t = void 0, a = e, n = u.memoizedProps, u = u.memoizedState, l = a.stateNode;
                try {
                  var G = mt(
                    a.type,
                    n
                  );
                  t = l.getSnapshotBeforeUpdate(
                    G,
                    u
                  ), l.__reactInternalSnapshotBeforeUpdate = t;
                } catch (P) {
                  D1(
                    a,
                    a.return,
                    P
                  );
                }
              }
              break;
            case 3:
              if ((t & 1024) !== 0) {
                if (t = e.stateNode.containerInfo, a = t.nodeType, a === 9)
                  De(t);
                else if (a === 1)
                  switch (t.nodeName) {
                    case "HEAD":
                    case "HTML":
                    case "BODY":
                      De(t);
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
              if ((t & 1024) !== 0) throw Error(r(163));
          }
          if (t = e.sibling, t !== null) {
            t.return = e.return, a2 = t;
            break;
          }
          a2 = e.return;
        }
  }
  function Hl(t, e, a) {
    var l = a.flags;
    switch (a.tag) {
      case 0:
      case 11:
      case 15:
        _0(t, a), l & 4 && R4(5, a);
        break;
      case 1:
        if (_0(t, a), l & 4)
          if (t = a.stateNode, e === null)
            try {
              t.componentDidMount();
            } catch (i) {
              D1(a, a.return, i);
            }
          else {
            var n = mt(
              a.type,
              e.memoizedProps
            );
            e = e.memoizedState;
            try {
              t.componentDidUpdate(
                n,
                e,
                t.__reactInternalSnapshotBeforeUpdate
              );
            } catch (i) {
              D1(
                a,
                a.return,
                i
              );
            }
          }
        l & 64 && Ol(a), l & 512 && q4(a, a.return);
        break;
      case 3:
        if (_0(t, a), l & 64 && (t = a.updateQueue, t !== null)) {
          if (e = null, a.child !== null)
            switch (a.child.tag) {
              case 27:
              case 5:
                e = a.child.stateNode;
                break;
              case 1:
                e = a.child.stateNode;
            }
          try {
            Sa(t, e);
          } catch (i) {
            D1(a, a.return, i);
          }
        }
        break;
      case 27:
        e === null && l & 4 && Rl(a);
      case 26:
      case 5:
        _0(t, a), e === null && l & 4 && Cl(a), l & 512 && q4(a, a.return);
        break;
      case 12:
        _0(t, a);
        break;
      case 31:
        _0(t, a), l & 4 && Ll(t, a);
        break;
      case 13:
        _0(t, a), l & 4 && Xl(t, a), l & 64 && (t = a.memoizedState, t !== null && (t = t.dehydrated, t !== null && (a = uu.bind(
          null,
          a
        ), zu(t, a))));
        break;
      case 22:
        if (l = a.memoizedState !== null || b0, !l) {
          e = e !== null && e.memoizedState !== null || W1, n = b0;
          var u = W1;
          b0 = l, (W1 = e) && !u ? y0(
            t,
            a,
            (a.subtreeFlags & 8772) !== 0
          ) : _0(t, a), b0 = n, W1 = u;
        }
        break;
      case 30:
        break;
      default:
        _0(t, a);
    }
  }
  function Bl(t) {
    var e = t.alternate;
    e !== null && (t.alternate = null, Bl(e)), t.child = null, t.deletions = null, t.sibling = null, t.tag === 5 && (e = t.stateNode, e !== null && R6(e)), t.stateNode = null, t.return = null, t.dependencies = null, t.memoizedProps = null, t.memoizedState = null, t.pendingProps = null, t.stateNode = null, t.updateQueue = null;
  }
  var Q1 = null, y2 = !1;
  function h0(t, e, a) {
    for (a = a.child; a !== null; )
      Yl(t, e, a), a = a.sibling;
  }
  function Yl(t, e, a) {
    if (f2 && typeof f2.onCommitFiberUnmount == "function")
      try {
        f2.onCommitFiberUnmount(k2, a);
      } catch {
      }
    switch (a.tag) {
      case 26:
        W1 || I2(a, e), h0(
          t,
          e,
          a
        ), a.memoizedState ? a.memoizedState.count-- : a.stateNode && (a = a.stateNode, a.parentNode.removeChild(a));
        break;
      case 27:
        W1 || I2(a, e);
        var l = Q1, n = y2;
        Q0(a.type) && (Q1 = a.stateNode, y2 = !1), h0(
          t,
          e,
          a
        ), V4(a.stateNode), Q1 = l, y2 = n;
        break;
      case 5:
        W1 || I2(a, e);
      case 6:
        if (l = Q1, n = y2, Q1 = null, h0(
          t,
          e,
          a
        ), Q1 = l, y2 = n, Q1 !== null)
          if (y2)
            try {
              (Q1.nodeType === 9 ? Q1.body : Q1.nodeName === "HTML" ? Q1.ownerDocument.body : Q1).removeChild(a.stateNode);
            } catch (u) {
              D1(
                a,
                e,
                u
              );
            }
          else
            try {
              Q1.removeChild(a.stateNode);
            } catch (u) {
              D1(
                a,
                e,
                u
              );
            }
        break;
      case 18:
        Q1 !== null && (y2 ? (t = Q1, O8(
          t.nodeType === 9 ? t.body : t.nodeName === "HTML" ? t.ownerDocument.body : t,
          a.stateNode
        ), l4(t)) : O8(Q1, a.stateNode));
        break;
      case 4:
        l = Q1, n = y2, Q1 = a.stateNode.containerInfo, y2 = !0, h0(
          t,
          e,
          a
        ), Q1 = l, y2 = n;
        break;
      case 0:
      case 11:
      case 14:
      case 15:
        R0(2, a, e), W1 || R0(4, a, e), h0(
          t,
          e,
          a
        );
        break;
      case 1:
        W1 || (I2(a, e), l = a.stateNode, typeof l.componentWillUnmount == "function" && jl(
          a,
          e,
          l
        )), h0(
          t,
          e,
          a
        );
        break;
      case 21:
        h0(
          t,
          e,
          a
        );
        break;
      case 22:
        W1 = (l = W1) || a.memoizedState !== null, h0(
          t,
          e,
          a
        ), W1 = l;
        break;
      default:
        h0(
          t,
          e,
          a
        );
    }
  }
  function Ll(t, e) {
    if (e.memoizedState === null && (t = e.alternate, t !== null && (t = t.memoizedState, t !== null))) {
      t = t.dehydrated;
      try {
        l4(t);
      } catch (a) {
        D1(e, e.return, a);
      }
    }
  }
  function Xl(t, e) {
    if (e.memoizedState === null && (t = e.alternate, t !== null && (t = t.memoizedState, t !== null && (t = t.dehydrated, t !== null))))
      try {
        l4(t);
      } catch (a) {
        D1(e, e.return, a);
      }
  }
  function F9(t) {
    switch (t.tag) {
      case 31:
      case 13:
      case 19:
        var e = t.stateNode;
        return e === null && (e = t.stateNode = new ql()), e;
      case 22:
        return t = t.stateNode, e = t._retryCache, e === null && (e = t._retryCache = new ql()), e;
      default:
        throw Error(r(435, t.tag));
    }
  }
  function J5(t, e) {
    var a = F9(t);
    e.forEach(function(l) {
      if (!a.has(l)) {
        a.add(l);
        var n = iu.bind(null, t, l);
        l.then(n, n);
      }
    });
  }
  function g2(t, e) {
    var a = e.deletions;
    if (a !== null)
      for (var l = 0; l < a.length; l++) {
        var n = a[l], u = t, i = e, s = i;
        t: for (; s !== null; ) {
          switch (s.tag) {
            case 27:
              if (Q0(s.type)) {
                Q1 = s.stateNode, y2 = !1;
                break t;
              }
              break;
            case 5:
              Q1 = s.stateNode, y2 = !1;
              break t;
            case 3:
            case 4:
              Q1 = s.stateNode.containerInfo, y2 = !0;
              break t;
          }
          s = s.return;
        }
        if (Q1 === null) throw Error(r(160));
        Yl(u, i, n), Q1 = null, y2 = !1, u = n.alternate, u !== null && (u.return = null), n.return = null;
      }
    if (e.subtreeFlags & 13886)
      for (e = e.child; e !== null; )
        Ql(e, t), e = e.sibling;
  }
  var Z2 = null;
  function Ql(t, e) {
    var a = t.alternate, l = t.flags;
    switch (t.tag) {
      case 0:
      case 11:
      case 14:
      case 15:
        g2(e, t), v2(t), l & 4 && (R0(3, t, t.return), R4(3, t), R0(5, t, t.return));
        break;
      case 1:
        g2(e, t), v2(t), l & 512 && (W1 || a === null || I2(a, a.return)), l & 64 && b0 && (t = t.updateQueue, t !== null && (l = t.callbacks, l !== null && (a = t.shared.hiddenCallbacks, t.shared.hiddenCallbacks = a === null ? l : a.concat(l))));
        break;
      case 26:
        var n = Z2;
        if (g2(e, t), v2(t), l & 512 && (W1 || a === null || I2(a, a.return)), l & 4) {
          var u = a !== null ? a.memoizedState : null;
          if (l = t.memoizedState, a === null)
            if (l === null)
              if (t.stateNode === null) {
                t: {
                  l = t.type, a = t.memoizedProps, n = n.ownerDocument || n;
                  e: switch (l) {
                    case "title":
                      u = n.getElementsByTagName("title")[0], (!u || u[r4] || u[n2] || u.namespaceURI === "http://www.w3.org/2000/svg" || u.hasAttribute("itemprop")) && (u = n.createElement(l), n.head.insertBefore(
                        u,
                        n.querySelector("head > title")
                      )), s2(u, l, a), u[n2] = t, e2(u), l = u;
                      break t;
                    case "link":
                      var i = Q8(
                        "link",
                        "href",
                        n
                      ).get(l + (a.href || ""));
                      if (i) {
                        for (var s = 0; s < i.length; s++)
                          if (u = i[s], u.getAttribute("href") === (a.href == null || a.href === "" ? null : a.href) && u.getAttribute("rel") === (a.rel == null ? null : a.rel) && u.getAttribute("title") === (a.title == null ? null : a.title) && u.getAttribute("crossorigin") === (a.crossOrigin == null ? null : a.crossOrigin)) {
                            i.splice(s, 1);
                            break e;
                          }
                      }
                      u = n.createElement(l), s2(u, l, a), n.head.appendChild(u);
                      break;
                    case "meta":
                      if (i = Q8(
                        "meta",
                        "content",
                        n
                      ).get(l + (a.content || ""))) {
                        for (s = 0; s < i.length; s++)
                          if (u = i[s], u.getAttribute("content") === (a.content == null ? null : "" + a.content) && u.getAttribute("name") === (a.name == null ? null : a.name) && u.getAttribute("property") === (a.property == null ? null : a.property) && u.getAttribute("http-equiv") === (a.httpEquiv == null ? null : a.httpEquiv) && u.getAttribute("charset") === (a.charSet == null ? null : a.charSet)) {
                            i.splice(s, 1);
                            break e;
                          }
                      }
                      u = n.createElement(l), s2(u, l, a), n.head.appendChild(u);
                      break;
                    default:
                      throw Error(r(468, l));
                  }
                  u[n2] = t, e2(u), l = u;
                }
                t.stateNode = l;
              } else
                G8(
                  n,
                  t.type,
                  t.stateNode
                );
            else
              t.stateNode = X8(
                n,
                l,
                t.memoizedProps
              );
          else
            u !== l ? (u === null ? a.stateNode !== null && (a = a.stateNode, a.parentNode.removeChild(a)) : u.count--, l === null ? G8(
              n,
              t.type,
              t.stateNode
            ) : X8(
              n,
              l,
              t.memoizedProps
            )) : l === null && t.stateNode !== null && ae(
              t,
              t.memoizedProps,
              a.memoizedProps
            );
        }
        break;
      case 27:
        g2(e, t), v2(t), l & 512 && (W1 || a === null || I2(a, a.return)), a !== null && l & 4 && ae(
          t,
          t.memoizedProps,
          a.memoizedProps
        );
        break;
      case 5:
        if (g2(e, t), v2(t), l & 512 && (W1 || a === null || I2(a, a.return)), t.flags & 32) {
          n = t.stateNode;
          try {
            At(n, "");
          } catch (G) {
            D1(t, t.return, G);
          }
        }
        l & 4 && t.stateNode != null && (n = t.memoizedProps, ae(
          t,
          n,
          a !== null ? a.memoizedProps : n
        )), l & 1024 && (ue = !0);
        break;
      case 6:
        if (g2(e, t), v2(t), l & 4) {
          if (t.stateNode === null)
            throw Error(r(162));
          l = t.memoizedProps, a = t.stateNode;
          try {
            a.nodeValue = l;
          } catch (G) {
            D1(t, t.return, G);
          }
        }
        break;
      case 3:
        if (r6 = null, n = Z2, Z2 = c6(e.containerInfo), g2(e, t), Z2 = n, v2(t), l & 4 && a !== null && a.memoizedState.isDehydrated)
          try {
            l4(e.containerInfo);
          } catch (G) {
            D1(t, t.return, G);
          }
        ue && (ue = !1, Gl(t));
        break;
      case 4:
        l = Z2, Z2 = c6(
          t.stateNode.containerInfo
        ), g2(e, t), v2(t), Z2 = l;
        break;
      case 12:
        g2(e, t), v2(t);
        break;
      case 31:
        g2(e, t), v2(t), l & 4 && (l = t.updateQueue, l !== null && (t.updateQueue = null, J5(t, l)));
        break;
      case 13:
        g2(e, t), v2(t), t.child.flags & 8192 && t.memoizedState !== null != (a !== null && a.memoizedState !== null) && ($5 = d2()), l & 4 && (l = t.updateQueue, l !== null && (t.updateQueue = null, J5(t, l)));
        break;
      case 22:
        n = t.memoizedState !== null;
        var o = a !== null && a.memoizedState !== null, S = b0, T = W1;
        if (b0 = S || n, W1 = T || o, g2(e, t), W1 = T, b0 = S, v2(t), l & 8192)
          t: for (e = t.stateNode, e._visibility = n ? e._visibility & -2 : e._visibility | 1, n && (a === null || o || b0 || W1 || pt(t)), a = null, e = t; ; ) {
            if (e.tag === 5 || e.tag === 26) {
              if (a === null) {
                o = a = e;
                try {
                  if (u = o.stateNode, n)
                    i = u.style, typeof i.setProperty == "function" ? i.setProperty("display", "none", "important") : i.display = "none";
                  else {
                    s = o.stateNode;
                    var j = o.memoizedProps.style, w = j != null && j.hasOwnProperty("display") ? j.display : null;
                    s.style.display = w == null || typeof w == "boolean" ? "" : ("" + w).trim();
                  }
                } catch (G) {
                  D1(o, o.return, G);
                }
              }
            } else if (e.tag === 6) {
              if (a === null) {
                o = e;
                try {
                  o.stateNode.nodeValue = n ? "" : o.memoizedProps;
                } catch (G) {
                  D1(o, o.return, G);
                }
              }
            } else if (e.tag === 18) {
              if (a === null) {
                o = e;
                try {
                  var z = o.stateNode;
                  n ? j8(z, !0) : j8(o.stateNode, !1);
                } catch (G) {
                  D1(o, o.return, G);
                }
              }
            } else if ((e.tag !== 22 && e.tag !== 23 || e.memoizedState === null || e === t) && e.child !== null) {
              e.child.return = e, e = e.child;
              continue;
            }
            if (e === t) break t;
            for (; e.sibling === null; ) {
              if (e.return === null || e.return === t) break t;
              a === e && (a = null), e = e.return;
            }
            a === e && (a = null), e.sibling.return = e.return, e = e.sibling;
          }
        l & 4 && (l = t.updateQueue, l !== null && (a = l.retryQueue, a !== null && (l.retryQueue = null, J5(t, a))));
        break;
      case 19:
        g2(e, t), v2(t), l & 4 && (l = t.updateQueue, l !== null && (t.updateQueue = null, J5(t, l)));
        break;
      case 30:
        break;
      case 21:
        break;
      default:
        g2(e, t), v2(t);
    }
  }
  function v2(t) {
    var e = t.flags;
    if (e & 2) {
      try {
        for (var a, l = t.return; l !== null; ) {
          if (Ul(l)) {
            a = l;
            break;
          }
          l = l.return;
        }
        if (a == null) throw Error(r(160));
        switch (a.tag) {
          case 27:
            var n = a.stateNode, u = le(t);
            K5(t, u, n);
            break;
          case 5:
            var i = a.stateNode;
            a.flags & 32 && (At(i, ""), a.flags &= -33);
            var s = le(t);
            K5(t, s, i);
            break;
          case 3:
          case 4:
            var o = a.stateNode.containerInfo, S = le(t);
            ne(
              t,
              S,
              o
            );
            break;
          default:
            throw Error(r(161));
        }
      } catch (T) {
        D1(t, t.return, T);
      }
      t.flags &= -3;
    }
    e & 4096 && (t.flags &= -4097);
  }
  function Gl(t) {
    if (t.subtreeFlags & 1024)
      for (t = t.child; t !== null; ) {
        var e = t;
        Gl(e), e.tag === 5 && e.flags & 1024 && e.stateNode.reset(), t = t.sibling;
      }
  }
  function _0(t, e) {
    if (e.subtreeFlags & 8772)
      for (e = e.child; e !== null; )
        Hl(t, e.alternate, e), e = e.sibling;
  }
  function pt(t) {
    for (t = t.child; t !== null; ) {
      var e = t;
      switch (e.tag) {
        case 0:
        case 11:
        case 14:
        case 15:
          R0(4, e, e.return), pt(e);
          break;
        case 1:
          I2(e, e.return);
          var a = e.stateNode;
          typeof a.componentWillUnmount == "function" && jl(
            e,
            e.return,
            a
          ), pt(e);
          break;
        case 27:
          V4(e.stateNode);
        case 26:
        case 5:
          I2(e, e.return), pt(e);
          break;
        case 22:
          e.memoizedState === null && pt(e);
          break;
        case 30:
          pt(e);
          break;
        default:
          pt(e);
      }
      t = t.sibling;
    }
  }
  function y0(t, e, a) {
    for (a = a && (e.subtreeFlags & 8772) !== 0, e = e.child; e !== null; ) {
      var l = e.alternate, n = t, u = e, i = u.flags;
      switch (u.tag) {
        case 0:
        case 11:
        case 15:
          y0(
            n,
            u,
            a
          ), R4(4, u);
          break;
        case 1:
          if (y0(
            n,
            u,
            a
          ), l = u, n = l.stateNode, typeof n.componentDidMount == "function")
            try {
              n.componentDidMount();
            } catch (S) {
              D1(l, l.return, S);
            }
          if (l = u, n = l.updateQueue, n !== null) {
            var s = l.stateNode;
            try {
              var o = n.shared.hiddenCallbacks;
              if (o !== null)
                for (n.shared.hiddenCallbacks = null, n = 0; n < o.length; n++)
                  va(o[n], s);
            } catch (S) {
              D1(l, l.return, S);
            }
          }
          a && i & 64 && Ol(u), q4(u, u.return);
          break;
        case 27:
          Rl(u);
        case 26:
        case 5:
          y0(
            n,
            u,
            a
          ), a && l === null && i & 4 && Cl(u), q4(u, u.return);
          break;
        case 12:
          y0(
            n,
            u,
            a
          );
          break;
        case 31:
          y0(
            n,
            u,
            a
          ), a && i & 4 && Ll(n, u);
          break;
        case 13:
          y0(
            n,
            u,
            a
          ), a && i & 4 && Xl(n, u);
          break;
        case 22:
          u.memoizedState === null && y0(
            n,
            u,
            a
          ), q4(u, u.return);
          break;
        case 30:
          break;
        default:
          y0(
            n,
            u,
            a
          );
      }
      e = e.sibling;
    }
  }
  function ie(t, e) {
    var a = null;
    t !== null && t.memoizedState !== null && t.memoizedState.cachePool !== null && (a = t.memoizedState.cachePool.pool), t = null, e.memoizedState !== null && e.memoizedState.cachePool !== null && (t = e.memoizedState.cachePool.pool), t !== a && (t != null && t.refCount++, a != null && x4(a));
  }
  function ce(t, e) {
    t = null, e.alternate !== null && (t = e.alternate.memoizedState.cache), e = e.memoizedState.cache, e !== t && (e.refCount++, t != null && x4(t));
  }
  function V2(t, e, a, l) {
    if (e.subtreeFlags & 10256)
      for (e = e.child; e !== null; )
        Zl(
          t,
          e,
          a,
          l
        ), e = e.sibling;
  }
  function Zl(t, e, a, l) {
    var n = e.flags;
    switch (e.tag) {
      case 0:
      case 11:
      case 15:
        V2(
          t,
          e,
          a,
          l
        ), n & 2048 && R4(9, e);
        break;
      case 1:
        V2(
          t,
          e,
          a,
          l
        );
        break;
      case 3:
        V2(
          t,
          e,
          a,
          l
        ), n & 2048 && (t = null, e.alternate !== null && (t = e.alternate.memoizedState.cache), e = e.memoizedState.cache, e !== t && (e.refCount++, t != null && x4(t)));
        break;
      case 12:
        if (n & 2048) {
          V2(
            t,
            e,
            a,
            l
          ), t = e.stateNode;
          try {
            var u = e.memoizedProps, i = u.id, s = u.onPostCommit;
            typeof s == "function" && s(
              i,
              e.alternate === null ? "mount" : "update",
              t.passiveEffectDuration,
              -0
            );
          } catch (o) {
            D1(e, e.return, o);
          }
        } else
          V2(
            t,
            e,
            a,
            l
          );
        break;
      case 31:
        V2(
          t,
          e,
          a,
          l
        );
        break;
      case 13:
        V2(
          t,
          e,
          a,
          l
        );
        break;
      case 23:
        break;
      case 22:
        u = e.stateNode, i = e.alternate, e.memoizedState !== null ? u._visibility & 2 ? V2(
          t,
          e,
          a,
          l
        ) : H4(t, e) : u._visibility & 2 ? V2(
          t,
          e,
          a,
          l
        ) : (u._visibility |= 2, Kt(
          t,
          e,
          a,
          l,
          (e.subtreeFlags & 10256) !== 0 || !1
        )), n & 2048 && ie(i, e);
        break;
      case 24:
        V2(
          t,
          e,
          a,
          l
        ), n & 2048 && ce(e.alternate, e);
        break;
      default:
        V2(
          t,
          e,
          a,
          l
        );
    }
  }
  function Kt(t, e, a, l, n) {
    for (n = n && ((e.subtreeFlags & 10256) !== 0 || !1), e = e.child; e !== null; ) {
      var u = t, i = e, s = a, o = l, S = i.flags;
      switch (i.tag) {
        case 0:
        case 11:
        case 15:
          Kt(
            u,
            i,
            s,
            o,
            n
          ), R4(8, i);
          break;
        case 23:
          break;
        case 22:
          var T = i.stateNode;
          i.memoizedState !== null ? T._visibility & 2 ? Kt(
            u,
            i,
            s,
            o,
            n
          ) : H4(
            u,
            i
          ) : (T._visibility |= 2, Kt(
            u,
            i,
            s,
            o,
            n
          )), n && S & 2048 && ie(
            i.alternate,
            i
          );
          break;
        case 24:
          Kt(
            u,
            i,
            s,
            o,
            n
          ), n && S & 2048 && ce(i.alternate, i);
          break;
        default:
          Kt(
            u,
            i,
            s,
            o,
            n
          );
      }
      e = e.sibling;
    }
  }
  function H4(t, e) {
    if (e.subtreeFlags & 10256)
      for (e = e.child; e !== null; ) {
        var a = t, l = e, n = l.flags;
        switch (l.tag) {
          case 22:
            H4(a, l), n & 2048 && ie(
              l.alternate,
              l
            );
            break;
          case 24:
            H4(a, l), n & 2048 && ce(l.alternate, l);
            break;
          default:
            H4(a, l);
        }
        e = e.sibling;
      }
  }
  var B4 = 8192;
  function Jt(t, e, a) {
    if (t.subtreeFlags & B4)
      for (t = t.child; t !== null; )
        Vl(
          t,
          e,
          a
        ), t = t.sibling;
  }
  function Vl(t, e, a) {
    switch (t.tag) {
      case 26:
        Jt(
          t,
          e,
          a
        ), t.flags & B4 && t.memoizedState !== null && Hu(
          a,
          Z2,
          t.memoizedState,
          t.memoizedProps
        );
        break;
      case 5:
        Jt(
          t,
          e,
          a
        );
        break;
      case 3:
      case 4:
        var l = Z2;
        Z2 = c6(t.stateNode.containerInfo), Jt(
          t,
          e,
          a
        ), Z2 = l;
        break;
      case 22:
        t.memoizedState === null && (l = t.alternate, l !== null && l.memoizedState !== null ? (l = B4, B4 = 16777216, Jt(
          t,
          e,
          a
        ), B4 = l) : Jt(
          t,
          e,
          a
        ));
        break;
      default:
        Jt(
          t,
          e,
          a
        );
    }
  }
  function Kl(t) {
    var e = t.alternate;
    if (e !== null && (t = e.child, t !== null)) {
      e.child = null;
      do
        e = t.sibling, t.sibling = null, t = e;
      while (t !== null);
    }
  }
  function Y4(t) {
    var e = t.deletions;
    if ((t.flags & 16) !== 0) {
      if (e !== null)
        for (var a = 0; a < e.length; a++) {
          var l = e[a];
          a2 = l, kl(
            l,
            t
          );
        }
      Kl(t);
    }
    if (t.subtreeFlags & 10256)
      for (t = t.child; t !== null; )
        Jl(t), t = t.sibling;
  }
  function Jl(t) {
    switch (t.tag) {
      case 0:
      case 11:
      case 15:
        Y4(t), t.flags & 2048 && R0(9, t, t.return);
        break;
      case 3:
        Y4(t);
        break;
      case 12:
        Y4(t);
        break;
      case 22:
        var e = t.stateNode;
        t.memoizedState !== null && e._visibility & 2 && (t.return === null || t.return.tag !== 13) ? (e._visibility &= -3, k5(t)) : Y4(t);
        break;
      default:
        Y4(t);
    }
  }
  function k5(t) {
    var e = t.deletions;
    if ((t.flags & 16) !== 0) {
      if (e !== null)
        for (var a = 0; a < e.length; a++) {
          var l = e[a];
          a2 = l, kl(
            l,
            t
          );
        }
      Kl(t);
    }
    for (t = t.child; t !== null; ) {
      switch (e = t, e.tag) {
        case 0:
        case 11:
        case 15:
          R0(8, e, e.return), k5(e);
          break;
        case 22:
          a = e.stateNode, a._visibility & 2 && (a._visibility &= -3, k5(e));
          break;
        default:
          k5(e);
      }
      t = t.sibling;
    }
  }
  function kl(t, e) {
    for (; a2 !== null; ) {
      var a = a2;
      switch (a.tag) {
        case 0:
        case 11:
        case 15:
          R0(8, a, e);
          break;
        case 23:
        case 22:
          if (a.memoizedState !== null && a.memoizedState.cachePool !== null) {
            var l = a.memoizedState.cachePool.pool;
            l != null && l.refCount++;
          }
          break;
        case 24:
          x4(a.memoizedState.cache);
      }
      if (l = a.child, l !== null) l.return = a, a2 = l;
      else
        t: for (a = t; a2 !== null; ) {
          l = a2;
          var n = l.sibling, u = l.return;
          if (Bl(l), l === a) {
            a2 = null;
            break t;
          }
          if (n !== null) {
            n.return = u, a2 = n;
            break t;
          }
          a2 = u;
        }
    }
  }
  var I9 = {
    getCacheForType: function(t) {
      var e = i2(J1), a = e.data.get(t);
      return a === void 0 && (a = t(), e.data.set(t, a)), a;
    },
    cacheSignal: function() {
      return i2(J1).controller.signal;
    }
  }, P9 = typeof WeakMap == "function" ? WeakMap : Map, T1 = 0, q1 = null, f1 = null, p1 = 0, N1 = 0, E2 = null, q0 = !1, kt = !1, se = !1, g0 = 0, Z1 = 0, H0 = 0, bt = 0, re = 0, N2 = 0, $t = 0, L4 = null, S2 = null, fe = !1, $5 = 0, $l = 0, W5 = 1 / 0, F5 = null, B0 = null, F1 = 0, Y0 = null, Wt = null, v0 = 0, oe = 0, de = null, Wl = null, X4 = 0, me = null;
  function D2() {
    return (T1 & 2) !== 0 && p1 !== 0 ? p1 & -p1 : A.T !== null ? ge() : p2();
  }
  function Fl() {
    if (N2 === 0)
      if ((p1 & 536870912) === 0 || h1) {
        var t = w2;
        w2 <<= 1, (w2 & 3932160) === 0 && (w2 = 262144), N2 = t;
      } else N2 = 536870912;
    return t = A2.current, t !== null && (t.flags |= 32), N2;
  }
  function x2(t, e, a) {
    (t === q1 && (N1 === 2 || N1 === 9) || t.cancelPendingCommit !== null) && (Ft(t, 0), L0(
      t,
      p1,
      N2,
      !1
    )), m(t, a), ((T1 & 2) === 0 || t !== q1) && (t === q1 && ((T1 & 2) === 0 && (bt |= a), Z1 === 4 && L0(
      t,
      p1,
      N2,
      !1
    )), P2(t));
  }
  function Il(t, e, a) {
    if ((T1 & 6) !== 0) throw Error(r(327));
    var l = !a && (e & 127) === 0 && (e & t.expiredLanes) === 0 || I0(t, e), n = l ? au(t, e) : be(t, e, !0), u = l;
    do {
      if (n === 0) {
        kt && !l && L0(t, e, 0, !1);
        break;
      } else {
        if (a = t.current.alternate, u && !tu(a)) {
          n = be(t, e, !1), u = !1;
          continue;
        }
        if (n === 2) {
          if (u = e, t.errorRecoveryDisabledLanes & u)
            var i = 0;
          else
            i = t.pendingLanes & -536870913, i = i !== 0 ? i : i & 536870912 ? 536870912 : 0;
          if (i !== 0) {
            e = i;
            t: {
              var s = t;
              n = L4;
              var o = s.current.memoizedState.isDehydrated;
              if (o && (Ft(s, i).flags |= 256), i = be(
                s,
                i,
                !1
              ), i !== 2) {
                if (se && !o) {
                  s.errorRecoveryDisabledLanes |= u, bt |= u, n = 4;
                  break t;
                }
                u = S2, S2 = n, u !== null && (S2 === null ? S2 = u : S2.push.apply(
                  S2,
                  u
                ));
              }
              n = i;
            }
            if (u = !1, n !== 2) continue;
          }
        }
        if (n === 1) {
          Ft(t, 0), L0(t, e, 0, !0);
          break;
        }
        t: {
          switch (l = t, u = n, u) {
            case 0:
            case 1:
              throw Error(r(345));
            case 4:
              if ((e & 4194048) !== e) break;
            case 6:
              L0(
                l,
                e,
                N2,
                !q0
              );
              break t;
            case 2:
              S2 = null;
              break;
            case 3:
            case 5:
              break;
            default:
              throw Error(r(329));
          }
          if ((e & 62914560) === e && (n = $5 + 300 - d2(), 10 < n)) {
            if (L0(
              l,
              e,
              N2,
              !q0
            ), F0(l, 0, !0) !== 0) break t;
            v0 = e, l.timeoutHandle = N8(
              Pl.bind(
                null,
                l,
                a,
                S2,
                F5,
                fe,
                e,
                N2,
                bt,
                $t,
                q0,
                u,
                "Throttled",
                -0,
                0
              ),
              n
            );
            break t;
          }
          Pl(
            l,
            a,
            S2,
            F5,
            fe,
            e,
            N2,
            bt,
            $t,
            q0,
            u,
            null,
            -0,
            0
          );
        }
      }
      break;
    } while (!0);
    P2(t);
  }
  function Pl(t, e, a, l, n, u, i, s, o, S, T, j, w, z) {
    if (t.timeoutHandle = -1, j = e.subtreeFlags, j & 8192 || (j & 16785408) === 16785408) {
      j = {
        stylesheets: null,
        count: 0,
        imgCount: 0,
        imgBytes: 0,
        suspenseyImages: [],
        waitingForImages: !0,
        waitingForViewTransition: !1,
        unsuspend: u0
      }, Vl(
        e,
        u,
        j
      );
      var G = (u & 62914560) === u ? $5 - d2() : (u & 4194048) === u ? $l - d2() : 0;
      if (G = Bu(
        j,
        G
      ), G !== null) {
        v0 = u, t.cancelPendingCommit = G(
          c8.bind(
            null,
            t,
            e,
            u,
            a,
            l,
            n,
            i,
            s,
            o,
            T,
            j,
            null,
            w,
            z
          )
        ), L0(t, u, i, !S);
        return;
      }
    }
    c8(
      t,
      e,
      u,
      a,
      l,
      n,
      i,
      s,
      o
    );
  }
  function tu(t) {
    for (var e = t; ; ) {
      var a = e.tag;
      if ((a === 0 || a === 11 || a === 15) && e.flags & 16384 && (a = e.updateQueue, a !== null && (a = a.stores, a !== null)))
        for (var l = 0; l < a.length; l++) {
          var n = a[l], u = n.getSnapshot;
          n = n.value;
          try {
            if (!M2(u(), n)) return !1;
          } catch {
            return !1;
          }
        }
      if (a = e.child, e.subtreeFlags & 16384 && a !== null)
        a.return = e, e = a;
      else {
        if (e === t) break;
        for (; e.sibling === null; ) {
          if (e.return === null || e.return === t) return !0;
          e = e.return;
        }
        e.sibling.return = e.return, e = e.sibling;
      }
    }
    return !0;
  }
  function L0(t, e, a, l) {
    e &= ~re, e &= ~bt, t.suspendedLanes |= e, t.pingedLanes &= ~e, l && (t.warmLanes |= e), l = t.expirationTimes;
    for (var n = e; 0 < n; ) {
      var u = 31 - m2(n), i = 1 << u;
      l[u] = -1, n &= ~i;
    }
    a !== 0 && Q(t, a, e);
  }
  function I5() {
    return (T1 & 6) === 0 ? (Q4(0), !1) : !0;
  }
  function pe() {
    if (f1 !== null) {
      if (N1 === 0)
        var t = f1.return;
      else
        t = f1, r0 = it = null, D3(t), Xt = null, M4 = 0, t = f1;
      for (; t !== null; )
        Dl(t.alternate, t), t = t.return;
      f1 = null;
    }
  }
  function Ft(t, e) {
    var a = t.timeoutHandle;
    a !== -1 && (t.timeoutHandle = -1, vu(a)), a = t.cancelPendingCommit, a !== null && (t.cancelPendingCommit = null, a()), v0 = 0, pe(), q1 = t, f1 = a = c0(t.current, null), p1 = e, N1 = 0, E2 = null, q0 = !1, kt = I0(t, e), se = !1, $t = N2 = re = bt = H0 = Z1 = 0, S2 = L4 = null, fe = !1, (e & 8) !== 0 && (e |= e & 32);
    var l = t.entangledLanes;
    if (l !== 0)
      for (t = t.entanglements, l &= e; 0 < l; ) {
        var n = 31 - m2(l), u = 1 << n;
        e |= t[n], l &= ~u;
      }
    return g0 = e, g5(), a;
  }
  function t8(t, e) {
    i1 = null, A.H = j4, e === Lt || e === T5 ? (e = ha(), N1 = 3) : e === y3 ? (e = ha(), N1 = 4) : N1 = e === K3 ? 8 : e !== null && typeof e == "object" && typeof e.then == "function" ? 6 : 1, E2 = e, f1 === null && (Z1 = 1, X5(
      t,
      U2(e, t.current)
    ));
  }
  function e8() {
    var t = A2.current;
    return t === null ? !0 : (p1 & 4194048) === p1 ? B2 === null : (p1 & 62914560) === p1 || (p1 & 536870912) !== 0 ? t === B2 : !1;
  }
  function a8() {
    var t = A.H;
    return A.H = j4, t === null ? j4 : t;
  }
  function l8() {
    var t = A.A;
    return A.A = I9, t;
  }
  function P5() {
    Z1 = 4, q0 || (p1 & 4194048) !== p1 && A2.current !== null || (kt = !0), (H0 & 134217727) === 0 && (bt & 134217727) === 0 || q1 === null || L0(
      q1,
      p1,
      N2,
      !1
    );
  }
  function be(t, e, a) {
    var l = T1;
    T1 |= 2;
    var n = a8(), u = l8();
    (q1 !== t || p1 !== e) && (F5 = null, Ft(t, e)), e = !1;
    var i = Z1;
    t: do
      try {
        if (N1 !== 0 && f1 !== null) {
          var s = f1, o = E2;
          switch (N1) {
            case 8:
              pe(), i = 6;
              break t;
            case 3:
            case 2:
            case 9:
            case 6:
              A2.current === null && (e = !0);
              var S = N1;
              if (N1 = 0, E2 = null, It(t, s, o, S), a && kt) {
                i = 0;
                break t;
              }
              break;
            default:
              S = N1, N1 = 0, E2 = null, It(t, s, o, S);
          }
        }
        eu(), i = Z1;
        break;
      } catch (T) {
        t8(t, T);
      }
    while (!0);
    return e && t.shellSuspendCounter++, r0 = it = null, T1 = l, A.H = n, A.A = u, f1 === null && (q1 = null, p1 = 0, g5()), i;
  }
  function eu() {
    for (; f1 !== null; ) n8(f1);
  }
  function au(t, e) {
    var a = T1;
    T1 |= 2;
    var l = a8(), n = l8();
    q1 !== t || p1 !== e ? (F5 = null, W5 = d2() + 500, Ft(t, e)) : kt = I0(
      t,
      e
    );
    t: do
      try {
        if (N1 !== 0 && f1 !== null) {
          e = f1;
          var u = E2;
          e: switch (N1) {
            case 1:
              N1 = 0, E2 = null, It(t, e, u, 1);
              break;
            case 2:
            case 9:
              if (pa(u)) {
                N1 = 0, E2 = null, u8(e);
                break;
              }
              e = function() {
                N1 !== 2 && N1 !== 9 || q1 !== t || (N1 = 7), P2(t);
              }, u.then(e, e);
              break t;
            case 3:
              N1 = 7;
              break t;
            case 4:
              N1 = 5;
              break t;
            case 7:
              pa(u) ? (N1 = 0, E2 = null, u8(e)) : (N1 = 0, E2 = null, It(t, e, u, 7));
              break;
            case 5:
              var i = null;
              switch (f1.tag) {
                case 26:
                  i = f1.memoizedState;
                case 5:
                case 27:
                  var s = f1;
                  if (i ? Z8(i) : s.stateNode.complete) {
                    N1 = 0, E2 = null;
                    var o = s.sibling;
                    if (o !== null) f1 = o;
                    else {
                      var S = s.return;
                      S !== null ? (f1 = S, t6(S)) : f1 = null;
                    }
                    break e;
                  }
              }
              N1 = 0, E2 = null, It(t, e, u, 5);
              break;
            case 6:
              N1 = 0, E2 = null, It(t, e, u, 6);
              break;
            case 8:
              pe(), Z1 = 6;
              break t;
            default:
              throw Error(r(462));
          }
        }
        lu();
        break;
      } catch (T) {
        t8(t, T);
      }
    while (!0);
    return r0 = it = null, A.H = l, A.A = n, T1 = a, f1 !== null ? 0 : (q1 = null, p1 = 0, g5(), Z1);
  }
  function lu() {
    for (; f1 !== null && !w0(); )
      n8(f1);
  }
  function n8(t) {
    var e = El(t.alternate, t, g0);
    t.memoizedProps = t.pendingProps, e === null ? t6(t) : f1 = e;
  }
  function u8(t) {
    var e = t, a = e.alternate;
    switch (e.tag) {
      case 15:
      case 0:
        e = xl(
          a,
          e,
          e.pendingProps,
          e.type,
          void 0,
          p1
        );
        break;
      case 11:
        e = xl(
          a,
          e,
          e.pendingProps,
          e.type.render,
          e.ref,
          p1
        );
        break;
      case 5:
        D3(e);
      default:
        Dl(a, e), e = f1 = la(e, g0), e = El(a, e, g0);
    }
    t.memoizedProps = t.pendingProps, e === null ? t6(t) : f1 = e;
  }
  function It(t, e, a, l) {
    r0 = it = null, D3(e), Xt = null, M4 = 0;
    var n = e.return;
    try {
      if (V9(
        t,
        n,
        e,
        a,
        p1
      )) {
        Z1 = 1, X5(
          t,
          U2(a, t.current)
        ), f1 = null;
        return;
      }
    } catch (u) {
      if (n !== null) throw f1 = n, u;
      Z1 = 1, X5(
        t,
        U2(a, t.current)
      ), f1 = null;
      return;
    }
    e.flags & 32768 ? (h1 || l === 1 ? t = !0 : kt || (p1 & 536870912) !== 0 ? t = !1 : (q0 = t = !0, (l === 2 || l === 9 || l === 3 || l === 6) && (l = A2.current, l !== null && l.tag === 13 && (l.flags |= 16384))), i8(e, t)) : t6(e);
  }
  function t6(t) {
    var e = t;
    do {
      if ((e.flags & 32768) !== 0) {
        i8(
          e,
          q0
        );
        return;
      }
      t = e.return;
      var a = k9(
        e.alternate,
        e,
        g0
      );
      if (a !== null) {
        f1 = a;
        return;
      }
      if (e = e.sibling, e !== null) {
        f1 = e;
        return;
      }
      f1 = e = t;
    } while (e !== null);
    Z1 === 0 && (Z1 = 5);
  }
  function i8(t, e) {
    do {
      var a = $9(t.alternate, t);
      if (a !== null) {
        a.flags &= 32767, f1 = a;
        return;
      }
      if (a = t.return, a !== null && (a.flags |= 32768, a.subtreeFlags = 0, a.deletions = null), !e && (t = t.sibling, t !== null)) {
        f1 = t;
        return;
      }
      f1 = t = a;
    } while (t !== null);
    Z1 = 6, f1 = null;
  }
  function c8(t, e, a, l, n, u, i, s, o) {
    t.cancelPendingCommit = null;
    do
      e6();
    while (F1 !== 0);
    if ((T1 & 6) !== 0) throw Error(r(327));
    if (e !== null) {
      if (e === t.current) throw Error(r(177));
      if (u = e.lanes | e.childLanes, u |= l3, R(
        t,
        a,
        u,
        i,
        s,
        o
      ), t === q1 && (f1 = q1 = null, p1 = 0), Wt = e, Y0 = t, v0 = a, oe = u, de = n, Wl = l, (e.subtreeFlags & 10256) !== 0 || (e.flags & 10256) !== 0 ? (t.callbackNode = null, t.callbackPriority = 0, cu(e0, function() {
        return d8(), null;
      })) : (t.callbackNode = null, t.callbackPriority = 0), l = (e.flags & 13878) !== 0, (e.subtreeFlags & 13878) !== 0 || l) {
        l = A.T, A.T = null, n = Y.p, Y.p = 2, i = T1, T1 |= 4;
        try {
          W9(t, e, a);
        } finally {
          T1 = i, Y.p = n, A.T = l;
        }
      }
      F1 = 1, s8(), r8(), f8();
    }
  }
  function s8() {
    if (F1 === 1) {
      F1 = 0;
      var t = Y0, e = Wt, a = (e.flags & 13878) !== 0;
      if ((e.subtreeFlags & 13878) !== 0 || a) {
        a = A.T, A.T = null;
        var l = Y.p;
        Y.p = 2;
        var n = T1;
        T1 |= 4;
        try {
          Ql(e, t);
          var u = Te, i = k7(t.containerInfo), s = u.focusedElem, o = u.selectionRange;
          if (i !== s && s && s.ownerDocument && J7(
            s.ownerDocument.documentElement,
            s
          )) {
            if (o !== null && I6(s)) {
              var S = o.start, T = o.end;
              if (T === void 0 && (T = S), "selectionStart" in s)
                s.selectionStart = S, s.selectionEnd = Math.min(
                  T,
                  s.value.length
                );
              else {
                var j = s.ownerDocument || document, w = j && j.defaultView || window;
                if (w.getSelection) {
                  var z = w.getSelection(), G = s.textContent.length, P = Math.min(o.start, G), R1 = o.end === void 0 ? P : Math.min(o.end, G);
                  !z.extend && P > R1 && (i = R1, R1 = P, P = i);
                  var _ = K7(
                    s,
                    P
                  ), h = K7(
                    s,
                    R1
                  );
                  if (_ && h && (z.rangeCount !== 1 || z.anchorNode !== _.node || z.anchorOffset !== _.offset || z.focusNode !== h.node || z.focusOffset !== h.offset)) {
                    var v = j.createRange();
                    v.setStart(_.node, _.offset), z.removeAllRanges(), P > R1 ? (z.addRange(v), z.extend(h.node, h.offset)) : (v.setEnd(h.node, h.offset), z.addRange(v));
                  }
                }
              }
            }
            for (j = [], z = s; z = z.parentNode; )
              z.nodeType === 1 && j.push({
                element: z,
                left: z.scrollLeft,
                top: z.scrollTop
              });
            for (typeof s.focus == "function" && s.focus(), s = 0; s < j.length; s++) {
              var E = j[s];
              E.element.scrollLeft = E.left, E.element.scrollTop = E.top;
            }
          }
          m6 = !!Ae, Te = Ae = null;
        } finally {
          T1 = n, Y.p = l, A.T = a;
        }
      }
      t.current = e, F1 = 2;
    }
  }
  function r8() {
    if (F1 === 2) {
      F1 = 0;
      var t = Y0, e = Wt, a = (e.flags & 8772) !== 0;
      if ((e.subtreeFlags & 8772) !== 0 || a) {
        a = A.T, A.T = null;
        var l = Y.p;
        Y.p = 2;
        var n = T1;
        T1 |= 4;
        try {
          Hl(t, e.alternate, e);
        } finally {
          T1 = n, Y.p = l, A.T = a;
        }
      }
      F1 = 3;
    }
  }
  function f8() {
    if (F1 === 4 || F1 === 3) {
      F1 = 0, S1();
      var t = Y0, e = Wt, a = v0, l = Wl;
      (e.subtreeFlags & 10256) !== 0 || (e.flags & 10256) !== 0 ? F1 = 5 : (F1 = 0, Wt = Y0 = null, o8(t, t.pendingLanes));
      var n = t.pendingLanes;
      if (n === 0 && (B0 = null), j1(a), e = e.stateNode, f2 && typeof f2.onCommitFiberRoot == "function")
        try {
          f2.onCommitFiberRoot(
            k2,
            e,
            void 0,
            (e.current.flags & 128) === 128
          );
        } catch {
        }
      if (l !== null) {
        e = A.T, n = Y.p, Y.p = 2, A.T = null;
        try {
          for (var u = t.onRecoverableError, i = 0; i < l.length; i++) {
            var s = l[i];
            u(s.value, {
              componentStack: s.stack
            });
          }
        } finally {
          A.T = e, Y.p = n;
        }
      }
      (v0 & 3) !== 0 && e6(), P2(t), n = t.pendingLanes, (a & 261930) !== 0 && (n & 42) !== 0 ? t === me ? X4++ : (X4 = 0, me = t) : X4 = 0, Q4(0);
    }
  }
  function o8(t, e) {
    (t.pooledCacheLanes &= e) === 0 && (e = t.pooledCache, e != null && (t.pooledCache = null, x4(e)));
  }
  function e6() {
    return s8(), r8(), f8(), d8();
  }
  function d8() {
    if (F1 !== 5) return !1;
    var t = Y0, e = oe;
    oe = 0;
    var a = j1(v0), l = A.T, n = Y.p;
    try {
      Y.p = 32 > a ? 32 : a, A.T = null, a = de, de = null;
      var u = Y0, i = v0;
      if (F1 = 0, Wt = Y0 = null, v0 = 0, (T1 & 6) !== 0) throw Error(r(331));
      var s = T1;
      if (T1 |= 4, Jl(u.current), Zl(
        u,
        u.current,
        i,
        a
      ), T1 = s, Q4(0, !1), f2 && typeof f2.onPostCommitFiberRoot == "function")
        try {
          f2.onPostCommitFiberRoot(k2, u);
        } catch {
        }
      return !0;
    } finally {
      Y.p = n, A.T = l, o8(t, e);
    }
  }
  function m8(t, e, a) {
    e = U2(a, e), e = V3(t.stateNode, e, 2), t = j0(t, e, 2), t !== null && (m(t, 2), P2(t));
  }
  function D1(t, e, a) {
    if (t.tag === 3)
      m8(t, t, a);
    else
      for (; e !== null; ) {
        if (e.tag === 3) {
          m8(
            e,
            t,
            a
          );
          break;
        } else if (e.tag === 1) {
          var l = e.stateNode;
          if (typeof e.type.getDerivedStateFromError == "function" || typeof l.componentDidCatch == "function" && (B0 === null || !B0.has(l))) {
            t = U2(a, t), a = pl(2), l = j0(e, a, 2), l !== null && (bl(
              a,
              l,
              e,
              t
            ), m(l, 2), P2(l));
            break;
          }
        }
        e = e.return;
      }
  }
  function he(t, e, a) {
    var l = t.pingCache;
    if (l === null) {
      l = t.pingCache = new P9();
      var n = /* @__PURE__ */ new Set();
      l.set(e, n);
    } else
      n = l.get(e), n === void 0 && (n = /* @__PURE__ */ new Set(), l.set(e, n));
    n.has(a) || (se = !0, n.add(a), t = nu.bind(null, t, e, a), e.then(t, t));
  }
  function nu(t, e, a) {
    var l = t.pingCache;
    l !== null && l.delete(e), t.pingedLanes |= t.suspendedLanes & a, t.warmLanes &= ~a, q1 === t && (p1 & a) === a && (Z1 === 4 || Z1 === 3 && (p1 & 62914560) === p1 && 300 > d2() - $5 ? (T1 & 2) === 0 && Ft(t, 0) : re |= a, $t === p1 && ($t = 0)), P2(t);
  }
  function p8(t, e) {
    e === 0 && (e = y1()), t = lt(t, e), t !== null && (m(t, e), P2(t));
  }
  function uu(t) {
    var e = t.memoizedState, a = 0;
    e !== null && (a = e.retryLane), p8(t, a);
  }
  function iu(t, e) {
    var a = 0;
    switch (t.tag) {
      case 31:
      case 13:
        var l = t.stateNode, n = t.memoizedState;
        n !== null && (a = n.retryLane);
        break;
      case 19:
        l = t.stateNode;
        break;
      case 22:
        l = t.stateNode._retryCache;
        break;
      default:
        throw Error(r(314));
    }
    l !== null && l.delete(e), p8(t, a);
  }
  function cu(t, e) {
    return W0(t, e);
  }
  var a6 = null, Pt = null, _e = !1, l6 = !1, ye = !1, X0 = 0;
  function P2(t) {
    t !== Pt && t.next === null && (Pt === null ? a6 = Pt = t : Pt = Pt.next = t), l6 = !0, _e || (_e = !0, ru());
  }
  function Q4(t, e) {
    if (!ye && l6) {
      ye = !0;
      do
        for (var a = !1, l = a6; l !== null; ) {
          if (t !== 0) {
            var n = l.pendingLanes;
            if (n === 0) var u = 0;
            else {
              var i = l.suspendedLanes, s = l.pingedLanes;
              u = (1 << 31 - m2(42 | t) + 1) - 1, u &= n & ~(i & ~s), u = u & 201326741 ? u & 201326741 | 1 : u ? u | 2 : 0;
            }
            u !== 0 && (a = !0, y8(l, u));
          } else
            u = p1, u = F0(
              l,
              l === q1 ? u : 0,
              l.cancelPendingCommit !== null || l.timeoutHandle !== -1
            ), (u & 3) === 0 || I0(l, u) || (a = !0, y8(l, u));
          l = l.next;
        }
      while (a);
      ye = !1;
    }
  }
  function su() {
    b8();
  }
  function b8() {
    l6 = _e = !1;
    var t = 0;
    X0 !== 0 && gu() && (t = X0);
    for (var e = d2(), a = null, l = a6; l !== null; ) {
      var n = l.next, u = h8(l, e);
      u === 0 ? (l.next = null, a === null ? a6 = n : a.next = n, n === null && (Pt = a)) : (a = l, (t !== 0 || (u & 3) !== 0) && (l6 = !0)), l = n;
    }
    F1 !== 0 && F1 !== 5 || Q4(t), X0 !== 0 && (X0 = 0);
  }
  function h8(t, e) {
    for (var a = t.suspendedLanes, l = t.pingedLanes, n = t.expirationTimes, u = t.pendingLanes & -62914561; 0 < u; ) {
      var i = 31 - m2(u), s = 1 << i, o = n[i];
      o === -1 ? ((s & a) === 0 || (s & l) !== 0) && (n[i] = C6(s, e)) : o <= e && (t.expiredLanes |= s), u &= ~s;
    }
    if (e = q1, a = p1, a = F0(
      t,
      t === e ? a : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), l = t.callbackNode, a === 0 || t === e && (N1 === 2 || N1 === 9) || t.cancelPendingCommit !== null)
      return l !== null && l !== null && yt(l), t.callbackNode = null, t.callbackPriority = 0;
    if ((a & 3) === 0 || I0(t, a)) {
      if (e = a & -a, e === t.callbackPriority) return e;
      switch (l !== null && yt(l), j1(a)) {
        case 2:
        case 8:
          a = i5;
          break;
        case 32:
          a = e0;
          break;
        case 268435456:
          a = a0;
          break;
        default:
          a = e0;
      }
      return l = _8.bind(null, t), a = W0(a, l), t.callbackPriority = e, t.callbackNode = a, e;
    }
    return l !== null && l !== null && yt(l), t.callbackPriority = 2, t.callbackNode = null, 2;
  }
  function _8(t, e) {
    if (F1 !== 0 && F1 !== 5)
      return t.callbackNode = null, t.callbackPriority = 0, null;
    var a = t.callbackNode;
    if (e6() && t.callbackNode !== a)
      return null;
    var l = p1;
    return l = F0(
      t,
      t === q1 ? l : 0,
      t.cancelPendingCommit !== null || t.timeoutHandle !== -1
    ), l === 0 ? null : (Il(t, l, e), h8(t, d2()), t.callbackNode != null && t.callbackNode === a ? _8.bind(null, t) : null);
  }
  function y8(t, e) {
    if (e6()) return null;
    Il(t, e, !0);
  }
  function ru() {
    Su(function() {
      (T1 & 6) !== 0 ? W0(
        u5,
        su
      ) : b8();
    });
  }
  function ge() {
    if (X0 === 0) {
      var t = Bt;
      t === 0 && (t = P1, P1 <<= 1, (P1 & 261888) === 0 && (P1 = 256)), X0 = t;
    }
    return X0;
  }
  function g8(t) {
    return t == null || typeof t == "symbol" || typeof t == "boolean" ? null : typeof t == "function" ? t : o5("" + t);
  }
  function v8(t, e) {
    var a = e.ownerDocument.createElement("input");
    return a.name = e.name, a.value = e.value, t.id && a.setAttribute("form", t.id), e.parentNode.insertBefore(a, e), t = new FormData(t), a.parentNode.removeChild(a), t;
  }
  function fu(t, e, a, l, n) {
    if (e === "submit" && a && a.stateNode === n) {
      var u = g8(
        (n[h2] || null).action
      ), i = l.submitter;
      i && (e = (e = i[h2] || null) ? g8(e.formAction) : i.getAttribute("formAction"), e !== null && (u = e, i = null));
      var s = new b5(
        "action",
        "action",
        null,
        l,
        n
      );
      t.push({
        event: s,
        listeners: [
          {
            instance: null,
            listener: function() {
              if (l.defaultPrevented) {
                if (X0 !== 0) {
                  var o = i ? v8(n, i) : new FormData(n);
                  Y3(
                    a,
                    {
                      pending: !0,
                      data: o,
                      method: n.method,
                      action: u
                    },
                    null,
                    o
                  );
                }
              } else
                typeof u == "function" && (s.preventDefault(), o = i ? v8(n, i) : new FormData(n), Y3(
                  a,
                  {
                    pending: !0,
                    data: o,
                    method: n.method,
                    action: u
                  },
                  u,
                  o
                ));
            },
            currentTarget: n
          }
        ]
      });
    }
  }
  for (var ve = 0; ve < a3.length; ve++) {
    var Se = a3[ve], ou = Se.toLowerCase(), du = Se[0].toUpperCase() + Se.slice(1);
    G2(
      ou,
      "on" + du
    );
  }
  G2(F7, "onAnimationEnd"), G2(I7, "onAnimationIteration"), G2(P7, "onAnimationStart"), G2("dblclick", "onDoubleClick"), G2("focusin", "onFocus"), G2("focusout", "onBlur"), G2(E9, "onTransitionRun"), G2(N9, "onTransitionStart"), G2(D9, "onTransitionCancel"), G2(ta, "onTransitionEnd"), Mt("onMouseEnter", ["mouseout", "mouseover"]), Mt("onMouseLeave", ["mouseout", "mouseover"]), Mt("onPointerEnter", ["pointerout", "pointerover"]), Mt("onPointerLeave", ["pointerout", "pointerover"]), P0(
    "onChange",
    "change click focusin focusout input keydown keyup selectionchange".split(" ")
  ), P0(
    "onSelect",
    "focusout contextmenu dragend focusin keydown keyup mousedown mouseup selectionchange".split(
      " "
    )
  ), P0("onBeforeInput", [
    "compositionend",
    "keypress",
    "textInput",
    "paste"
  ]), P0(
    "onCompositionEnd",
    "compositionend focusout keydown keypress keyup mousedown".split(" ")
  ), P0(
    "onCompositionStart",
    "compositionstart focusout keydown keypress keyup mousedown".split(" ")
  ), P0(
    "onCompositionUpdate",
    "compositionupdate focusout keydown keypress keyup mousedown".split(" ")
  );
  var G4 = "abort canplay canplaythrough durationchange emptied encrypted ended error loadeddata loadedmetadata loadstart pause play playing progress ratechange resize seeked seeking stalled suspend timeupdate volumechange waiting".split(
    " "
  ), mu = new Set(
    "beforetoggle cancel close invalid load scroll scrollend toggle".split(" ").concat(G4)
  );
  function S8(t, e) {
    e = (e & 4) !== 0;
    for (var a = 0; a < t.length; a++) {
      var l = t[a], n = l.event;
      l = l.listeners;
      t: {
        var u = void 0;
        if (e)
          for (var i = l.length - 1; 0 <= i; i--) {
            var s = l[i], o = s.instance, S = s.currentTarget;
            if (s = s.listener, o !== u && n.isPropagationStopped())
              break t;
            u = s, n.currentTarget = S;
            try {
              u(n);
            } catch (T) {
              y5(T);
            }
            n.currentTarget = null, u = o;
          }
        else
          for (i = 0; i < l.length; i++) {
            if (s = l[i], o = s.instance, S = s.currentTarget, s = s.listener, o !== u && n.isPropagationStopped())
              break t;
            u = s, n.currentTarget = S;
            try {
              u(n);
            } catch (T) {
              y5(T);
            }
            n.currentTarget = null, u = o;
          }
      }
    }
  }
  function o1(t, e) {
    var a = e[U6];
    a === void 0 && (a = e[U6] = /* @__PURE__ */ new Set());
    var l = t + "__bubble";
    a.has(l) || (x8(e, t, 2, !1), a.add(l));
  }
  function xe(t, e, a) {
    var l = 0;
    e && (l |= 4), x8(
      a,
      t,
      l,
      e
    );
  }
  var n6 = "_reactListening" + Math.random().toString(36).slice(2);
  function we(t) {
    if (!t[n6]) {
      t[n6] = !0, b7.forEach(function(a) {
        a !== "selectionchange" && (mu.has(a) || xe(a, !1, t), xe(a, !0, t));
      });
      var e = t.nodeType === 9 ? t : t.ownerDocument;
      e === null || e[n6] || (e[n6] = !0, xe("selectionchange", !1, e));
    }
  }
  function x8(t, e, a, l) {
    switch (F8(e)) {
      case 2:
        var n = Xu;
        break;
      case 8:
        n = Qu;
        break;
      default:
        n = Be;
    }
    a = n.bind(
      null,
      e,
      a,
      t
    ), n = void 0, !G6 || e !== "touchstart" && e !== "touchmove" && e !== "wheel" || (n = !0), l ? n !== void 0 ? t.addEventListener(e, a, {
      capture: !0,
      passive: n
    }) : t.addEventListener(e, a, !0) : n !== void 0 ? t.addEventListener(e, a, {
      passive: n
    }) : t.addEventListener(e, a, !1);
  }
  function Me(t, e, a, l, n) {
    var u = l;
    if ((e & 1) === 0 && (e & 2) === 0 && l !== null)
      t: for (; ; ) {
        if (l === null) return;
        var i = l.tag;
        if (i === 3 || i === 4) {
          var s = l.stateNode.containerInfo;
          if (s === n) break;
          if (i === 4)
            for (i = l.return; i !== null; ) {
              var o = i.tag;
              if ((o === 3 || o === 4) && i.stateNode.containerInfo === n)
                return;
              i = i.return;
            }
          for (; s !== null; ) {
            if (i = St(s), i === null) return;
            if (o = i.tag, o === 5 || o === 6 || o === 26 || o === 27) {
              l = u = i;
              continue t;
            }
            s = s.parentNode;
          }
        }
        l = l.return;
      }
    T7(function() {
      var S = u, T = X6(a), j = [];
      t: {
        var w = ea.get(t);
        if (w !== void 0) {
          var z = b5, G = t;
          switch (t) {
            case "keypress":
              if (m5(a) === 0) break t;
            case "keydown":
            case "keyup":
              z = i9;
              break;
            case "focusin":
              G = "focus", z = J6;
              break;
            case "focusout":
              G = "blur", z = J6;
              break;
            case "beforeblur":
            case "afterblur":
              z = J6;
              break;
            case "click":
              if (a.button === 2) break t;
            case "auxclick":
            case "dblclick":
            case "mousedown":
            case "mousemove":
            case "mouseup":
            case "mouseout":
            case "mouseover":
            case "contextmenu":
              z = D7;
              break;
            case "drag":
            case "dragend":
            case "dragenter":
            case "dragexit":
            case "dragleave":
            case "dragover":
            case "dragstart":
            case "drop":
              z = kn;
              break;
            case "touchcancel":
            case "touchend":
            case "touchmove":
            case "touchstart":
              z = r9;
              break;
            case F7:
            case I7:
            case P7:
              z = Fn;
              break;
            case ta:
              z = o9;
              break;
            case "scroll":
            case "scrollend":
              z = Kn;
              break;
            case "wheel":
              z = m9;
              break;
            case "copy":
            case "cut":
            case "paste":
              z = Pn;
              break;
            case "gotpointercapture":
            case "lostpointercapture":
            case "pointercancel":
            case "pointerdown":
            case "pointermove":
            case "pointerout":
            case "pointerover":
            case "pointerup":
              z = j7;
              break;
            case "toggle":
            case "beforetoggle":
              z = b9;
          }
          var P = (e & 4) !== 0, R1 = !P && (t === "scroll" || t === "scrollend"), _ = P ? w !== null ? w + "Capture" : null : w;
          P = [];
          for (var h = S, v; h !== null; ) {
            var E = h;
            if (v = E.stateNode, E = E.tag, E !== 5 && E !== 26 && E !== 27 || v === null || _ === null || (E = o4(h, _), E != null && P.push(
              Z4(h, E, v)
            )), R1) break;
            h = h.return;
          }
          0 < P.length && (w = new z(
            w,
            G,
            null,
            a,
            T
          ), j.push({ event: w, listeners: P }));
        }
      }
      if ((e & 7) === 0) {
        t: {
          if (w = t === "mouseover" || t === "pointerover", z = t === "mouseout" || t === "pointerout", w && a !== L6 && (G = a.relatedTarget || a.fromElement) && (St(G) || G[vt]))
            break t;
          if ((z || w) && (w = T.window === T ? T : (w = T.ownerDocument) ? w.defaultView || w.parentWindow : window, z ? (G = a.relatedTarget || a.toElement, z = S, G = G ? St(G) : null, G !== null && (R1 = D(G), P = G.tag, G !== R1 || P !== 5 && P !== 27 && P !== 6) && (G = null)) : (z = null, G = S), z !== G)) {
            if (P = D7, E = "onMouseLeave", _ = "onMouseEnter", h = "mouse", (t === "pointerout" || t === "pointerover") && (P = j7, E = "onPointerLeave", _ = "onPointerEnter", h = "pointer"), R1 = z == null ? w : f4(z), v = G == null ? w : f4(G), w = new P(
              E,
              h + "leave",
              z,
              a,
              T
            ), w.target = R1, w.relatedTarget = v, E = null, St(T) === S && (P = new P(
              _,
              h + "enter",
              G,
              a,
              T
            ), P.target = v, P.relatedTarget = R1, E = P), R1 = E, z && G)
              e: {
                for (P = pu, _ = z, h = G, v = 0, E = _; E; E = P(E))
                  v++;
                E = 0;
                for (var k = h; k; k = P(k))
                  E++;
                for (; 0 < v - E; )
                  _ = P(_), v--;
                for (; 0 < E - v; )
                  h = P(h), E--;
                for (; v--; ) {
                  if (_ === h || h !== null && _ === h.alternate) {
                    P = _;
                    break e;
                  }
                  _ = P(_), h = P(h);
                }
                P = null;
              }
            else P = null;
            z !== null && w8(
              j,
              w,
              z,
              P,
              !1
            ), G !== null && R1 !== null && w8(
              j,
              R1,
              G,
              P,
              !0
            );
          }
        }
        t: {
          if (w = S ? f4(S) : window, z = w.nodeName && w.nodeName.toLowerCase(), z === "select" || z === "input" && w.type === "file")
            var M1 = L7;
          else if (B7(w))
            if (X7)
              M1 = z9;
            else {
              M1 = w9;
              var Z = x9;
            }
          else
            z = w.nodeName, !z || z.toLowerCase() !== "input" || w.type !== "checkbox" && w.type !== "radio" ? S && Y6(S.elementType) && (M1 = L7) : M1 = M9;
          if (M1 && (M1 = M1(t, S))) {
            Y7(
              j,
              M1,
              a,
              T
            );
            break t;
          }
          Z && Z(t, w, S), t === "focusout" && S && w.type === "number" && S.memoizedProps.value != null && B6(w, "number", w.value);
        }
        switch (Z = S ? f4(S) : window, t) {
          case "focusin":
            (B7(Z) || Z.contentEditable === "true") && (Dt = Z, P6 = S, g4 = null);
            break;
          case "focusout":
            g4 = P6 = Dt = null;
            break;
          case "mousedown":
            t3 = !0;
            break;
          case "contextmenu":
          case "mouseup":
          case "dragend":
            t3 = !1, $7(j, a, T);
            break;
          case "selectionchange":
            if (T9) break;
          case "keydown":
          case "keyup":
            $7(j, a, T);
        }
        var c1;
        if ($6)
          t: {
            switch (t) {
              case "compositionstart":
                var b1 = "onCompositionStart";
                break t;
              case "compositionend":
                b1 = "onCompositionEnd";
                break t;
              case "compositionupdate":
                b1 = "onCompositionUpdate";
                break t;
            }
            b1 = void 0;
          }
        else
          Nt ? q7(t, a) && (b1 = "onCompositionEnd") : t === "keydown" && a.keyCode === 229 && (b1 = "onCompositionStart");
        b1 && (C7 && a.locale !== "ko" && (Nt || b1 !== "onCompositionStart" ? b1 === "onCompositionEnd" && Nt && (c1 = E7()) : (z0 = T, Z6 = "value" in z0 ? z0.value : z0.textContent, Nt = !0)), Z = u6(S, b1), 0 < Z.length && (b1 = new O7(
          b1,
          t,
          null,
          a,
          T
        ), j.push({ event: b1, listeners: Z }), c1 ? b1.data = c1 : (c1 = H7(a), c1 !== null && (b1.data = c1)))), (c1 = _9 ? y9(t, a) : g9(t, a)) && (b1 = u6(S, "onBeforeInput"), 0 < b1.length && (Z = new O7(
          "onBeforeInput",
          "beforeinput",
          null,
          a,
          T
        ), j.push({
          event: Z,
          listeners: b1
        }), Z.data = c1)), fu(
          j,
          t,
          S,
          a,
          T
        );
      }
      S8(j, e);
    });
  }
  function Z4(t, e, a) {
    return {
      instance: t,
      listener: e,
      currentTarget: a
    };
  }
  function u6(t, e) {
    for (var a = e + "Capture", l = []; t !== null; ) {
      var n = t, u = n.stateNode;
      if (n = n.tag, n !== 5 && n !== 26 && n !== 27 || u === null || (n = o4(t, a), n != null && l.unshift(
        Z4(t, n, u)
      ), n = o4(t, e), n != null && l.push(
        Z4(t, n, u)
      )), t.tag === 3) return l;
      t = t.return;
    }
    return [];
  }
  function pu(t) {
    if (t === null) return null;
    do
      t = t.return;
    while (t && t.tag !== 5 && t.tag !== 27);
    return t || null;
  }
  function w8(t, e, a, l, n) {
    for (var u = e._reactName, i = []; a !== null && a !== l; ) {
      var s = a, o = s.alternate, S = s.stateNode;
      if (s = s.tag, o !== null && o === l) break;
      s !== 5 && s !== 26 && s !== 27 || S === null || (o = S, n ? (S = o4(a, u), S != null && i.unshift(
        Z4(a, S, o)
      )) : n || (S = o4(a, u), S != null && i.push(
        Z4(a, S, o)
      ))), a = a.return;
    }
    i.length !== 0 && t.push({ event: e, listeners: i });
  }
  var bu = /\r\n?/g, hu = /\u0000|\uFFFD/g;
  function M8(t) {
    return (typeof t == "string" ? t : "" + t).replace(bu, `
`).replace(hu, "");
  }
  function z8(t, e) {
    return e = M8(e), M8(t) === e;
  }
  function U1(t, e, a, l, n, u) {
    switch (a) {
      case "children":
        typeof l == "string" ? e === "body" || e === "textarea" && l === "" || At(t, l) : (typeof l == "number" || typeof l == "bigint") && e !== "body" && At(t, "" + l);
        break;
      case "className":
        r5(t, "class", l);
        break;
      case "tabIndex":
        r5(t, "tabindex", l);
        break;
      case "dir":
      case "role":
      case "viewBox":
      case "width":
      case "height":
        r5(t, a, l);
        break;
      case "style":
        z7(t, l, u);
        break;
      case "data":
        if (e !== "object") {
          r5(t, "data", l);
          break;
        }
      case "src":
      case "href":
        if (l === "" && (e !== "a" || a !== "href")) {
          t.removeAttribute(a);
          break;
        }
        if (l == null || typeof l == "function" || typeof l == "symbol" || typeof l == "boolean") {
          t.removeAttribute(a);
          break;
        }
        l = o5("" + l), t.setAttribute(a, l);
        break;
      case "action":
      case "formAction":
        if (typeof l == "function") {
          t.setAttribute(
            a,
            "javascript:throw new Error('A React form was unexpectedly submitted. If you called form.submit() manually, consider using form.requestSubmit() instead. If you\\'re trying to use event.stopPropagation() in a submit event handler, consider also calling event.preventDefault().')"
          );
          break;
        } else
          typeof u == "function" && (a === "formAction" ? (e !== "input" && U1(t, e, "name", n.name, n, null), U1(
            t,
            e,
            "formEncType",
            n.formEncType,
            n,
            null
          ), U1(
            t,
            e,
            "formMethod",
            n.formMethod,
            n,
            null
          ), U1(
            t,
            e,
            "formTarget",
            n.formTarget,
            n,
            null
          )) : (U1(t, e, "encType", n.encType, n, null), U1(t, e, "method", n.method, n, null), U1(t, e, "target", n.target, n, null)));
        if (l == null || typeof l == "symbol" || typeof l == "boolean") {
          t.removeAttribute(a);
          break;
        }
        l = o5("" + l), t.setAttribute(a, l);
        break;
      case "onClick":
        l != null && (t.onclick = u0);
        break;
      case "onScroll":
        l != null && o1("scroll", t);
        break;
      case "onScrollEnd":
        l != null && o1("scrollend", t);
        break;
      case "dangerouslySetInnerHTML":
        if (l != null) {
          if (typeof l != "object" || !("__html" in l))
            throw Error(r(61));
          if (a = l.__html, a != null) {
            if (n.children != null) throw Error(r(60));
            t.innerHTML = a;
          }
        }
        break;
      case "multiple":
        t.multiple = l && typeof l != "function" && typeof l != "symbol";
        break;
      case "muted":
        t.muted = l && typeof l != "function" && typeof l != "symbol";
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
        if (l == null || typeof l == "function" || typeof l == "boolean" || typeof l == "symbol") {
          t.removeAttribute("xlink:href");
          break;
        }
        a = o5("" + l), t.setAttributeNS(
          "http://www.w3.org/1999/xlink",
          "xlink:href",
          a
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
        l != null && typeof l != "function" && typeof l != "symbol" ? t.setAttribute(a, "" + l) : t.removeAttribute(a);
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
        l && typeof l != "function" && typeof l != "symbol" ? t.setAttribute(a, "") : t.removeAttribute(a);
        break;
      case "capture":
      case "download":
        l === !0 ? t.setAttribute(a, "") : l !== !1 && l != null && typeof l != "function" && typeof l != "symbol" ? t.setAttribute(a, l) : t.removeAttribute(a);
        break;
      case "cols":
      case "rows":
      case "size":
      case "span":
        l != null && typeof l != "function" && typeof l != "symbol" && !isNaN(l) && 1 <= l ? t.setAttribute(a, l) : t.removeAttribute(a);
        break;
      case "rowSpan":
      case "start":
        l == null || typeof l == "function" || typeof l == "symbol" || isNaN(l) ? t.removeAttribute(a) : t.setAttribute(a, l);
        break;
      case "popover":
        o1("beforetoggle", t), o1("toggle", t), s5(t, "popover", l);
        break;
      case "xlinkActuate":
        n0(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:actuate",
          l
        );
        break;
      case "xlinkArcrole":
        n0(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:arcrole",
          l
        );
        break;
      case "xlinkRole":
        n0(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:role",
          l
        );
        break;
      case "xlinkShow":
        n0(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:show",
          l
        );
        break;
      case "xlinkTitle":
        n0(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:title",
          l
        );
        break;
      case "xlinkType":
        n0(
          t,
          "http://www.w3.org/1999/xlink",
          "xlink:type",
          l
        );
        break;
      case "xmlBase":
        n0(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:base",
          l
        );
        break;
      case "xmlLang":
        n0(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:lang",
          l
        );
        break;
      case "xmlSpace":
        n0(
          t,
          "http://www.w3.org/XML/1998/namespace",
          "xml:space",
          l
        );
        break;
      case "is":
        s5(t, "is", l);
        break;
      case "innerText":
      case "textContent":
        break;
      default:
        (!(2 < a.length) || a[0] !== "o" && a[0] !== "O" || a[1] !== "n" && a[1] !== "N") && (a = Zn.get(a) || a, s5(t, a, l));
    }
  }
  function ze(t, e, a, l, n, u) {
    switch (a) {
      case "style":
        z7(t, l, u);
        break;
      case "dangerouslySetInnerHTML":
        if (l != null) {
          if (typeof l != "object" || !("__html" in l))
            throw Error(r(61));
          if (a = l.__html, a != null) {
            if (n.children != null) throw Error(r(60));
            t.innerHTML = a;
          }
        }
        break;
      case "children":
        typeof l == "string" ? At(t, l) : (typeof l == "number" || typeof l == "bigint") && At(t, "" + l);
        break;
      case "onScroll":
        l != null && o1("scroll", t);
        break;
      case "onScrollEnd":
        l != null && o1("scrollend", t);
        break;
      case "onClick":
        l != null && (t.onclick = u0);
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
        if (!h7.hasOwnProperty(a))
          t: {
            if (a[0] === "o" && a[1] === "n" && (n = a.endsWith("Capture"), e = a.slice(2, n ? a.length - 7 : void 0), u = t[h2] || null, u = u != null ? u[a] : null, typeof u == "function" && t.removeEventListener(e, u, n), typeof l == "function")) {
              typeof u != "function" && u !== null && (a in t ? t[a] = null : t.hasAttribute(a) && t.removeAttribute(a)), t.addEventListener(e, l, n);
              break t;
            }
            a in t ? t[a] = l : l === !0 ? t.setAttribute(a, "") : s5(t, a, l);
          }
    }
  }
  function s2(t, e, a) {
    switch (e) {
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
        o1("error", t), o1("load", t);
        var l = !1, n = !1, u;
        for (u in a)
          if (a.hasOwnProperty(u)) {
            var i = a[u];
            if (i != null)
              switch (u) {
                case "src":
                  l = !0;
                  break;
                case "srcSet":
                  n = !0;
                  break;
                case "children":
                case "dangerouslySetInnerHTML":
                  throw Error(r(137, e));
                default:
                  U1(t, e, u, i, a, null);
              }
          }
        n && U1(t, e, "srcSet", a.srcSet, a, null), l && U1(t, e, "src", a.src, a, null);
        return;
      case "input":
        o1("invalid", t);
        var s = u = i = n = null, o = null, S = null;
        for (l in a)
          if (a.hasOwnProperty(l)) {
            var T = a[l];
            if (T != null)
              switch (l) {
                case "name":
                  n = T;
                  break;
                case "type":
                  i = T;
                  break;
                case "checked":
                  o = T;
                  break;
                case "defaultChecked":
                  S = T;
                  break;
                case "value":
                  u = T;
                  break;
                case "defaultValue":
                  s = T;
                  break;
                case "children":
                case "dangerouslySetInnerHTML":
                  if (T != null)
                    throw Error(r(137, e));
                  break;
                default:
                  U1(t, e, l, T, a, null);
              }
          }
        S7(
          t,
          u,
          s,
          o,
          S,
          i,
          n,
          !1
        );
        return;
      case "select":
        o1("invalid", t), l = i = u = null;
        for (n in a)
          if (a.hasOwnProperty(n) && (s = a[n], s != null))
            switch (n) {
              case "value":
                u = s;
                break;
              case "defaultValue":
                i = s;
                break;
              case "multiple":
                l = s;
              default:
                U1(t, e, n, s, a, null);
            }
        e = u, a = i, t.multiple = !!l, e != null ? zt(t, !!l, e, !1) : a != null && zt(t, !!l, a, !0);
        return;
      case "textarea":
        o1("invalid", t), u = n = l = null;
        for (i in a)
          if (a.hasOwnProperty(i) && (s = a[i], s != null))
            switch (i) {
              case "value":
                l = s;
                break;
              case "defaultValue":
                n = s;
                break;
              case "children":
                u = s;
                break;
              case "dangerouslySetInnerHTML":
                if (s != null) throw Error(r(91));
                break;
              default:
                U1(t, e, i, s, a, null);
            }
        w7(t, l, n, u);
        return;
      case "option":
        for (o in a)
          a.hasOwnProperty(o) && (l = a[o], l != null) && (o === "selected" ? t.selected = l && typeof l != "function" && typeof l != "symbol" : U1(t, e, o, l, a, null));
        return;
      case "dialog":
        o1("beforetoggle", t), o1("toggle", t), o1("cancel", t), o1("close", t);
        break;
      case "iframe":
      case "object":
        o1("load", t);
        break;
      case "video":
      case "audio":
        for (l = 0; l < G4.length; l++)
          o1(G4[l], t);
        break;
      case "image":
        o1("error", t), o1("load", t);
        break;
      case "details":
        o1("toggle", t);
        break;
      case "embed":
      case "source":
      case "link":
        o1("error", t), o1("load", t);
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
        for (S in a)
          if (a.hasOwnProperty(S) && (l = a[S], l != null))
            switch (S) {
              case "children":
              case "dangerouslySetInnerHTML":
                throw Error(r(137, e));
              default:
                U1(t, e, S, l, a, null);
            }
        return;
      default:
        if (Y6(e)) {
          for (T in a)
            a.hasOwnProperty(T) && (l = a[T], l !== void 0 && ze(
              t,
              e,
              T,
              l,
              a,
              void 0
            ));
          return;
        }
    }
    for (s in a)
      a.hasOwnProperty(s) && (l = a[s], l != null && U1(t, e, s, l, a, null));
  }
  function _u(t, e, a, l) {
    switch (e) {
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
        var n = null, u = null, i = null, s = null, o = null, S = null, T = null;
        for (z in a) {
          var j = a[z];
          if (a.hasOwnProperty(z) && j != null)
            switch (z) {
              case "checked":
                break;
              case "value":
                break;
              case "defaultValue":
                o = j;
              default:
                l.hasOwnProperty(z) || U1(t, e, z, null, l, j);
            }
        }
        for (var w in l) {
          var z = l[w];
          if (j = a[w], l.hasOwnProperty(w) && (z != null || j != null))
            switch (w) {
              case "type":
                u = z;
                break;
              case "name":
                n = z;
                break;
              case "checked":
                S = z;
                break;
              case "defaultChecked":
                T = z;
                break;
              case "value":
                i = z;
                break;
              case "defaultValue":
                s = z;
                break;
              case "children":
              case "dangerouslySetInnerHTML":
                if (z != null)
                  throw Error(r(137, e));
                break;
              default:
                z !== j && U1(
                  t,
                  e,
                  w,
                  z,
                  l,
                  j
                );
            }
        }
        H6(
          t,
          i,
          s,
          o,
          S,
          T,
          u,
          n
        );
        return;
      case "select":
        z = i = s = w = null;
        for (u in a)
          if (o = a[u], a.hasOwnProperty(u) && o != null)
            switch (u) {
              case "value":
                break;
              case "multiple":
                z = o;
              default:
                l.hasOwnProperty(u) || U1(
                  t,
                  e,
                  u,
                  null,
                  l,
                  o
                );
            }
        for (n in l)
          if (u = l[n], o = a[n], l.hasOwnProperty(n) && (u != null || o != null))
            switch (n) {
              case "value":
                w = u;
                break;
              case "defaultValue":
                s = u;
                break;
              case "multiple":
                i = u;
              default:
                u !== o && U1(
                  t,
                  e,
                  n,
                  u,
                  l,
                  o
                );
            }
        e = s, a = i, l = z, w != null ? zt(t, !!a, w, !1) : !!l != !!a && (e != null ? zt(t, !!a, e, !0) : zt(t, !!a, a ? [] : "", !1));
        return;
      case "textarea":
        z = w = null;
        for (s in a)
          if (n = a[s], a.hasOwnProperty(s) && n != null && !l.hasOwnProperty(s))
            switch (s) {
              case "value":
                break;
              case "children":
                break;
              default:
                U1(t, e, s, null, l, n);
            }
        for (i in l)
          if (n = l[i], u = a[i], l.hasOwnProperty(i) && (n != null || u != null))
            switch (i) {
              case "value":
                w = n;
                break;
              case "defaultValue":
                z = n;
                break;
              case "children":
                break;
              case "dangerouslySetInnerHTML":
                if (n != null) throw Error(r(91));
                break;
              default:
                n !== u && U1(t, e, i, n, l, u);
            }
        x7(t, w, z);
        return;
      case "option":
        for (var G in a)
          w = a[G], a.hasOwnProperty(G) && w != null && !l.hasOwnProperty(G) && (G === "selected" ? t.selected = !1 : U1(
            t,
            e,
            G,
            null,
            l,
            w
          ));
        for (o in l)
          w = l[o], z = a[o], l.hasOwnProperty(o) && w !== z && (w != null || z != null) && (o === "selected" ? t.selected = w && typeof w != "function" && typeof w != "symbol" : U1(
            t,
            e,
            o,
            w,
            l,
            z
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
        for (var P in a)
          w = a[P], a.hasOwnProperty(P) && w != null && !l.hasOwnProperty(P) && U1(t, e, P, null, l, w);
        for (S in l)
          if (w = l[S], z = a[S], l.hasOwnProperty(S) && w !== z && (w != null || z != null))
            switch (S) {
              case "children":
              case "dangerouslySetInnerHTML":
                if (w != null)
                  throw Error(r(137, e));
                break;
              default:
                U1(
                  t,
                  e,
                  S,
                  w,
                  l,
                  z
                );
            }
        return;
      default:
        if (Y6(e)) {
          for (var R1 in a)
            w = a[R1], a.hasOwnProperty(R1) && w !== void 0 && !l.hasOwnProperty(R1) && ze(
              t,
              e,
              R1,
              void 0,
              l,
              w
            );
          for (T in l)
            w = l[T], z = a[T], !l.hasOwnProperty(T) || w === z || w === void 0 && z === void 0 || ze(
              t,
              e,
              T,
              w,
              l,
              z
            );
          return;
        }
    }
    for (var _ in a)
      w = a[_], a.hasOwnProperty(_) && w != null && !l.hasOwnProperty(_) && U1(t, e, _, null, l, w);
    for (j in l)
      w = l[j], z = a[j], !l.hasOwnProperty(j) || w === z || w == null && z == null || U1(t, e, j, w, l, z);
  }
  function A8(t) {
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
  function yu() {
    if (typeof performance.getEntriesByType == "function") {
      for (var t = 0, e = 0, a = performance.getEntriesByType("resource"), l = 0; l < a.length; l++) {
        var n = a[l], u = n.transferSize, i = n.initiatorType, s = n.duration;
        if (u && s && A8(i)) {
          for (i = 0, s = n.responseEnd, l += 1; l < a.length; l++) {
            var o = a[l], S = o.startTime;
            if (S > s) break;
            var T = o.transferSize, j = o.initiatorType;
            T && A8(j) && (o = o.responseEnd, i += T * (o < s ? 1 : (s - S) / (o - S)));
          }
          if (--l, e += 8 * (u + i) / (n.duration / 1e3), t++, 10 < t) break;
        }
      }
      if (0 < t) return e / t / 1e6;
    }
    return navigator.connection && (t = navigator.connection.downlink, typeof t == "number") ? t : 5;
  }
  var Ae = null, Te = null;
  function i6(t) {
    return t.nodeType === 9 ? t : t.ownerDocument;
  }
  function T8(t) {
    switch (t) {
      case "http://www.w3.org/2000/svg":
        return 1;
      case "http://www.w3.org/1998/Math/MathML":
        return 2;
      default:
        return 0;
    }
  }
  function E8(t, e) {
    if (t === 0)
      switch (e) {
        case "svg":
          return 1;
        case "math":
          return 2;
        default:
          return 0;
      }
    return t === 1 && e === "foreignObject" ? 0 : t;
  }
  function Ee(t, e) {
    return t === "textarea" || t === "noscript" || typeof e.children == "string" || typeof e.children == "number" || typeof e.children == "bigint" || typeof e.dangerouslySetInnerHTML == "object" && e.dangerouslySetInnerHTML !== null && e.dangerouslySetInnerHTML.__html != null;
  }
  var Ne = null;
  function gu() {
    var t = window.event;
    return t && t.type === "popstate" ? t === Ne ? !1 : (Ne = t, !0) : (Ne = null, !1);
  }
  var N8 = typeof setTimeout == "function" ? setTimeout : void 0, vu = typeof clearTimeout == "function" ? clearTimeout : void 0, D8 = typeof Promise == "function" ? Promise : void 0, Su = typeof queueMicrotask == "function" ? queueMicrotask : typeof D8 < "u" ? function(t) {
    return D8.resolve(null).then(t).catch(xu);
  } : N8;
  function xu(t) {
    setTimeout(function() {
      throw t;
    });
  }
  function Q0(t) {
    return t === "head";
  }
  function O8(t, e) {
    var a = e, l = 0;
    do {
      var n = a.nextSibling;
      if (t.removeChild(a), n && n.nodeType === 8)
        if (a = n.data, a === "/$" || a === "/&") {
          if (l === 0) {
            t.removeChild(n), l4(e);
            return;
          }
          l--;
        } else if (a === "$" || a === "$?" || a === "$~" || a === "$!" || a === "&")
          l++;
        else if (a === "html")
          V4(t.ownerDocument.documentElement);
        else if (a === "head") {
          a = t.ownerDocument.head, V4(a);
          for (var u = a.firstChild; u; ) {
            var i = u.nextSibling, s = u.nodeName;
            u[r4] || s === "SCRIPT" || s === "STYLE" || s === "LINK" && u.rel.toLowerCase() === "stylesheet" || a.removeChild(u), u = i;
          }
        } else
          a === "body" && V4(t.ownerDocument.body);
      a = n;
    } while (a);
    l4(e);
  }
  function j8(t, e) {
    var a = t;
    t = 0;
    do {
      var l = a.nextSibling;
      if (a.nodeType === 1 ? e ? (a._stashedDisplay = a.style.display, a.style.display = "none") : (a.style.display = a._stashedDisplay || "", a.getAttribute("style") === "" && a.removeAttribute("style")) : a.nodeType === 3 && (e ? (a._stashedText = a.nodeValue, a.nodeValue = "") : a.nodeValue = a._stashedText || ""), l && l.nodeType === 8)
        if (a = l.data, a === "/$") {
          if (t === 0) break;
          t--;
        } else
          a !== "$" && a !== "$?" && a !== "$~" && a !== "$!" || t++;
      a = l;
    } while (a);
  }
  function De(t) {
    var e = t.firstChild;
    for (e && e.nodeType === 10 && (e = e.nextSibling); e; ) {
      var a = e;
      switch (e = e.nextSibling, a.nodeName) {
        case "HTML":
        case "HEAD":
        case "BODY":
          De(a), R6(a);
          continue;
        case "SCRIPT":
        case "STYLE":
          continue;
        case "LINK":
          if (a.rel.toLowerCase() === "stylesheet") continue;
      }
      t.removeChild(a);
    }
  }
  function wu(t, e, a, l) {
    for (; t.nodeType === 1; ) {
      var n = a;
      if (t.nodeName.toLowerCase() !== e.toLowerCase()) {
        if (!l && (t.nodeName !== "INPUT" || t.type !== "hidden"))
          break;
      } else if (l) {
        if (!t[r4])
          switch (e) {
            case "meta":
              if (!t.hasAttribute("itemprop")) break;
              return t;
            case "link":
              if (u = t.getAttribute("rel"), u === "stylesheet" && t.hasAttribute("data-precedence"))
                break;
              if (u !== n.rel || t.getAttribute("href") !== (n.href == null || n.href === "" ? null : n.href) || t.getAttribute("crossorigin") !== (n.crossOrigin == null ? null : n.crossOrigin) || t.getAttribute("title") !== (n.title == null ? null : n.title))
                break;
              return t;
            case "style":
              if (t.hasAttribute("data-precedence")) break;
              return t;
            case "script":
              if (u = t.getAttribute("src"), (u !== (n.src == null ? null : n.src) || t.getAttribute("type") !== (n.type == null ? null : n.type) || t.getAttribute("crossorigin") !== (n.crossOrigin == null ? null : n.crossOrigin)) && u && t.hasAttribute("async") && !t.hasAttribute("itemprop"))
                break;
              return t;
            default:
              return t;
          }
      } else if (e === "input" && t.type === "hidden") {
        var u = n.name == null ? null : "" + n.name;
        if (n.type === "hidden" && t.getAttribute("name") === u)
          return t;
      } else return t;
      if (t = Y2(t.nextSibling), t === null) break;
    }
    return null;
  }
  function Mu(t, e, a) {
    if (e === "") return null;
    for (; t.nodeType !== 3; )
      if ((t.nodeType !== 1 || t.nodeName !== "INPUT" || t.type !== "hidden") && !a || (t = Y2(t.nextSibling), t === null)) return null;
    return t;
  }
  function C8(t, e) {
    for (; t.nodeType !== 8; )
      if ((t.nodeType !== 1 || t.nodeName !== "INPUT" || t.type !== "hidden") && !e || (t = Y2(t.nextSibling), t === null)) return null;
    return t;
  }
  function Oe(t) {
    return t.data === "$?" || t.data === "$~";
  }
  function je(t) {
    return t.data === "$!" || t.data === "$?" && t.ownerDocument.readyState !== "loading";
  }
  function zu(t, e) {
    var a = t.ownerDocument;
    if (t.data === "$~") t._reactRetry = e;
    else if (t.data !== "$?" || a.readyState !== "loading")
      e();
    else {
      var l = function() {
        e(), a.removeEventListener("DOMContentLoaded", l);
      };
      a.addEventListener("DOMContentLoaded", l), t._reactRetry = l;
    }
  }
  function Y2(t) {
    for (; t != null; t = t.nextSibling) {
      var e = t.nodeType;
      if (e === 1 || e === 3) break;
      if (e === 8) {
        if (e = t.data, e === "$" || e === "$!" || e === "$?" || e === "$~" || e === "&" || e === "F!" || e === "F")
          break;
        if (e === "/$" || e === "/&") return null;
      }
    }
    return t;
  }
  var Ce = null;
  function U8(t) {
    t = t.nextSibling;
    for (var e = 0; t; ) {
      if (t.nodeType === 8) {
        var a = t.data;
        if (a === "/$" || a === "/&") {
          if (e === 0)
            return Y2(t.nextSibling);
          e--;
        } else
          a !== "$" && a !== "$!" && a !== "$?" && a !== "$~" && a !== "&" || e++;
      }
      t = t.nextSibling;
    }
    return null;
  }
  function R8(t) {
    t = t.previousSibling;
    for (var e = 0; t; ) {
      if (t.nodeType === 8) {
        var a = t.data;
        if (a === "$" || a === "$!" || a === "$?" || a === "$~" || a === "&") {
          if (e === 0) return t;
          e--;
        } else a !== "/$" && a !== "/&" || e++;
      }
      t = t.previousSibling;
    }
    return null;
  }
  function q8(t, e, a) {
    switch (e = i6(a), t) {
      case "html":
        if (t = e.documentElement, !t) throw Error(r(452));
        return t;
      case "head":
        if (t = e.head, !t) throw Error(r(453));
        return t;
      case "body":
        if (t = e.body, !t) throw Error(r(454));
        return t;
      default:
        throw Error(r(451));
    }
  }
  function V4(t) {
    for (var e = t.attributes; e.length; )
      t.removeAttributeNode(e[0]);
    R6(t);
  }
  var L2 = /* @__PURE__ */ new Map(), H8 = /* @__PURE__ */ new Set();
  function c6(t) {
    return typeof t.getRootNode == "function" ? t.getRootNode() : t.nodeType === 9 ? t : t.ownerDocument;
  }
  var S0 = Y.d;
  Y.d = {
    f: Au,
    r: Tu,
    D: Eu,
    C: Nu,
    L: Du,
    m: Ou,
    X: Cu,
    S: ju,
    M: Uu
  };
  function Au() {
    var t = S0.f(), e = I5();
    return t || e;
  }
  function Tu(t) {
    var e = xt(t);
    e !== null && e.tag === 5 && e.type === "form" ? tl(e) : S0.r(t);
  }
  var t4 = typeof document > "u" ? null : document;
  function B8(t, e, a) {
    var l = t4;
    if (l && typeof e == "string" && e) {
      var n = j2(e);
      n = 'link[rel="' + t + '"][href="' + n + '"]', typeof a == "string" && (n += '[crossorigin="' + a + '"]'), H8.has(n) || (H8.add(n), t = { rel: t, crossOrigin: a, href: e }, l.querySelector(n) === null && (e = l.createElement("link"), s2(e, "link", t), e2(e), l.head.appendChild(e)));
    }
  }
  function Eu(t) {
    S0.D(t), B8("dns-prefetch", t, null);
  }
  function Nu(t, e) {
    S0.C(t, e), B8("preconnect", t, e);
  }
  function Du(t, e, a) {
    S0.L(t, e, a);
    var l = t4;
    if (l && t && e) {
      var n = 'link[rel="preload"][as="' + j2(e) + '"]';
      e === "image" && a && a.imageSrcSet ? (n += '[imagesrcset="' + j2(
        a.imageSrcSet
      ) + '"]', typeof a.imageSizes == "string" && (n += '[imagesizes="' + j2(
        a.imageSizes
      ) + '"]')) : n += '[href="' + j2(t) + '"]';
      var u = n;
      switch (e) {
        case "style":
          u = e4(t);
          break;
        case "script":
          u = a4(t);
      }
      L2.has(u) || (t = O(
        {
          rel: "preload",
          href: e === "image" && a && a.imageSrcSet ? void 0 : t,
          as: e
        },
        a
      ), L2.set(u, t), l.querySelector(n) !== null || e === "style" && l.querySelector(K4(u)) || e === "script" && l.querySelector(J4(u)) || (e = l.createElement("link"), s2(e, "link", t), e2(e), l.head.appendChild(e)));
    }
  }
  function Ou(t, e) {
    S0.m(t, e);
    var a = t4;
    if (a && t) {
      var l = e && typeof e.as == "string" ? e.as : "script", n = 'link[rel="modulepreload"][as="' + j2(l) + '"][href="' + j2(t) + '"]', u = n;
      switch (l) {
        case "audioworklet":
        case "paintworklet":
        case "serviceworker":
        case "sharedworker":
        case "worker":
        case "script":
          u = a4(t);
      }
      if (!L2.has(u) && (t = O({ rel: "modulepreload", href: t }, e), L2.set(u, t), a.querySelector(n) === null)) {
        switch (l) {
          case "audioworklet":
          case "paintworklet":
          case "serviceworker":
          case "sharedworker":
          case "worker":
          case "script":
            if (a.querySelector(J4(u)))
              return;
        }
        l = a.createElement("link"), s2(l, "link", t), e2(l), a.head.appendChild(l);
      }
    }
  }
  function ju(t, e, a) {
    S0.S(t, e, a);
    var l = t4;
    if (l && t) {
      var n = wt(l).hoistableStyles, u = e4(t);
      e = e || "default";
      var i = n.get(u);
      if (!i) {
        var s = { loading: 0, preload: null };
        if (i = l.querySelector(
          K4(u)
        ))
          s.loading = 5;
        else {
          t = O(
            { rel: "stylesheet", href: t, "data-precedence": e },
            a
          ), (a = L2.get(u)) && Ue(t, a);
          var o = i = l.createElement("link");
          e2(o), s2(o, "link", t), o._p = new Promise(function(S, T) {
            o.onload = S, o.onerror = T;
          }), o.addEventListener("load", function() {
            s.loading |= 1;
          }), o.addEventListener("error", function() {
            s.loading |= 2;
          }), s.loading |= 4, s6(i, e, l);
        }
        i = {
          type: "stylesheet",
          instance: i,
          count: 1,
          state: s
        }, n.set(u, i);
      }
    }
  }
  function Cu(t, e) {
    S0.X(t, e);
    var a = t4;
    if (a && t) {
      var l = wt(a).hoistableScripts, n = a4(t), u = l.get(n);
      u || (u = a.querySelector(J4(n)), u || (t = O({ src: t, async: !0 }, e), (e = L2.get(n)) && Re(t, e), u = a.createElement("script"), e2(u), s2(u, "link", t), a.head.appendChild(u)), u = {
        type: "script",
        instance: u,
        count: 1,
        state: null
      }, l.set(n, u));
    }
  }
  function Uu(t, e) {
    S0.M(t, e);
    var a = t4;
    if (a && t) {
      var l = wt(a).hoistableScripts, n = a4(t), u = l.get(n);
      u || (u = a.querySelector(J4(n)), u || (t = O({ src: t, async: !0, type: "module" }, e), (e = L2.get(n)) && Re(t, e), u = a.createElement("script"), e2(u), s2(u, "link", t), a.head.appendChild(u)), u = {
        type: "script",
        instance: u,
        count: 1,
        state: null
      }, l.set(n, u));
    }
  }
  function Y8(t, e, a, l) {
    var n = (n = s1.current) ? c6(n) : null;
    if (!n) throw Error(r(446));
    switch (t) {
      case "meta":
      case "title":
        return null;
      case "style":
        return typeof a.precedence == "string" && typeof a.href == "string" ? (e = e4(a.href), a = wt(
          n
        ).hoistableStyles, l = a.get(e), l || (l = {
          type: "style",
          instance: null,
          count: 0,
          state: null
        }, a.set(e, l)), l) : { type: "void", instance: null, count: 0, state: null };
      case "link":
        if (a.rel === "stylesheet" && typeof a.href == "string" && typeof a.precedence == "string") {
          t = e4(a.href);
          var u = wt(
            n
          ).hoistableStyles, i = u.get(t);
          if (i || (n = n.ownerDocument || n, i = {
            type: "stylesheet",
            instance: null,
            count: 0,
            state: { loading: 0, preload: null }
          }, u.set(t, i), (u = n.querySelector(
            K4(t)
          )) && !u._p && (i.instance = u, i.state.loading = 5), L2.has(t) || (a = {
            rel: "preload",
            as: "style",
            href: a.href,
            crossOrigin: a.crossOrigin,
            integrity: a.integrity,
            media: a.media,
            hrefLang: a.hrefLang,
            referrerPolicy: a.referrerPolicy
          }, L2.set(t, a), u || Ru(
            n,
            t,
            a,
            i.state
          ))), e && l === null)
            throw Error(r(528, ""));
          return i;
        }
        if (e && l !== null)
          throw Error(r(529, ""));
        return null;
      case "script":
        return e = a.async, a = a.src, typeof a == "string" && e && typeof e != "function" && typeof e != "symbol" ? (e = a4(a), a = wt(
          n
        ).hoistableScripts, l = a.get(e), l || (l = {
          type: "script",
          instance: null,
          count: 0,
          state: null
        }, a.set(e, l)), l) : { type: "void", instance: null, count: 0, state: null };
      default:
        throw Error(r(444, t));
    }
  }
  function e4(t) {
    return 'href="' + j2(t) + '"';
  }
  function K4(t) {
    return 'link[rel="stylesheet"][' + t + "]";
  }
  function L8(t) {
    return O({}, t, {
      "data-precedence": t.precedence,
      precedence: null
    });
  }
  function Ru(t, e, a, l) {
    t.querySelector('link[rel="preload"][as="style"][' + e + "]") ? l.loading = 1 : (e = t.createElement("link"), l.preload = e, e.addEventListener("load", function() {
      return l.loading |= 1;
    }), e.addEventListener("error", function() {
      return l.loading |= 2;
    }), s2(e, "link", a), e2(e), t.head.appendChild(e));
  }
  function a4(t) {
    return '[src="' + j2(t) + '"]';
  }
  function J4(t) {
    return "script[async]" + t;
  }
  function X8(t, e, a) {
    if (e.count++, e.instance === null)
      switch (e.type) {
        case "style":
          var l = t.querySelector(
            'style[data-href~="' + j2(a.href) + '"]'
          );
          if (l)
            return e.instance = l, e2(l), l;
          var n = O({}, a, {
            "data-href": a.href,
            "data-precedence": a.precedence,
            href: null,
            precedence: null
          });
          return l = (t.ownerDocument || t).createElement(
            "style"
          ), e2(l), s2(l, "style", n), s6(l, a.precedence, t), e.instance = l;
        case "stylesheet":
          n = e4(a.href);
          var u = t.querySelector(
            K4(n)
          );
          if (u)
            return e.state.loading |= 4, e.instance = u, e2(u), u;
          l = L8(a), (n = L2.get(n)) && Ue(l, n), u = (t.ownerDocument || t).createElement("link"), e2(u);
          var i = u;
          return i._p = new Promise(function(s, o) {
            i.onload = s, i.onerror = o;
          }), s2(u, "link", l), e.state.loading |= 4, s6(u, a.precedence, t), e.instance = u;
        case "script":
          return u = a4(a.src), (n = t.querySelector(
            J4(u)
          )) ? (e.instance = n, e2(n), n) : (l = a, (n = L2.get(u)) && (l = O({}, a), Re(l, n)), t = t.ownerDocument || t, n = t.createElement("script"), e2(n), s2(n, "link", l), t.head.appendChild(n), e.instance = n);
        case "void":
          return null;
        default:
          throw Error(r(443, e.type));
      }
    else
      e.type === "stylesheet" && (e.state.loading & 4) === 0 && (l = e.instance, e.state.loading |= 4, s6(l, a.precedence, t));
    return e.instance;
  }
  function s6(t, e, a) {
    for (var l = a.querySelectorAll(
      'link[rel="stylesheet"][data-precedence],style[data-precedence]'
    ), n = l.length ? l[l.length - 1] : null, u = n, i = 0; i < l.length; i++) {
      var s = l[i];
      if (s.dataset.precedence === e) u = s;
      else if (u !== n) break;
    }
    u ? u.parentNode.insertBefore(t, u.nextSibling) : (e = a.nodeType === 9 ? a.head : a, e.insertBefore(t, e.firstChild));
  }
  function Ue(t, e) {
    t.crossOrigin == null && (t.crossOrigin = e.crossOrigin), t.referrerPolicy == null && (t.referrerPolicy = e.referrerPolicy), t.title == null && (t.title = e.title);
  }
  function Re(t, e) {
    t.crossOrigin == null && (t.crossOrigin = e.crossOrigin), t.referrerPolicy == null && (t.referrerPolicy = e.referrerPolicy), t.integrity == null && (t.integrity = e.integrity);
  }
  var r6 = null;
  function Q8(t, e, a) {
    if (r6 === null) {
      var l = /* @__PURE__ */ new Map(), n = r6 = /* @__PURE__ */ new Map();
      n.set(a, l);
    } else
      n = r6, l = n.get(a), l || (l = /* @__PURE__ */ new Map(), n.set(a, l));
    if (l.has(t)) return l;
    for (l.set(t, null), a = a.getElementsByTagName(t), n = 0; n < a.length; n++) {
      var u = a[n];
      if (!(u[r4] || u[n2] || t === "link" && u.getAttribute("rel") === "stylesheet") && u.namespaceURI !== "http://www.w3.org/2000/svg") {
        var i = u.getAttribute(e) || "";
        i = t + i;
        var s = l.get(i);
        s ? s.push(u) : l.set(i, [u]);
      }
    }
    return l;
  }
  function G8(t, e, a) {
    t = t.ownerDocument || t, t.head.insertBefore(
      a,
      e === "title" ? t.querySelector("head > title") : null
    );
  }
  function qu(t, e, a) {
    if (a === 1 || e.itemProp != null) return !1;
    switch (t) {
      case "meta":
      case "title":
        return !0;
      case "style":
        if (typeof e.precedence != "string" || typeof e.href != "string" || e.href === "")
          break;
        return !0;
      case "link":
        if (typeof e.rel != "string" || typeof e.href != "string" || e.href === "" || e.onLoad || e.onError)
          break;
        return e.rel === "stylesheet" ? (t = e.disabled, typeof e.precedence == "string" && t == null) : !0;
      case "script":
        if (e.async && typeof e.async != "function" && typeof e.async != "symbol" && !e.onLoad && !e.onError && e.src && typeof e.src == "string")
          return !0;
    }
    return !1;
  }
  function Z8(t) {
    return !(t.type === "stylesheet" && (t.state.loading & 3) === 0);
  }
  function Hu(t, e, a, l) {
    if (a.type === "stylesheet" && (typeof l.media != "string" || matchMedia(l.media).matches !== !1) && (a.state.loading & 4) === 0) {
      if (a.instance === null) {
        var n = e4(l.href), u = e.querySelector(
          K4(n)
        );
        if (u) {
          e = u._p, e !== null && typeof e == "object" && typeof e.then == "function" && (t.count++, t = f6.bind(t), e.then(t, t)), a.state.loading |= 4, a.instance = u, e2(u);
          return;
        }
        u = e.ownerDocument || e, l = L8(l), (n = L2.get(n)) && Ue(l, n), u = u.createElement("link"), e2(u);
        var i = u;
        i._p = new Promise(function(s, o) {
          i.onload = s, i.onerror = o;
        }), s2(u, "link", l), a.instance = u;
      }
      t.stylesheets === null && (t.stylesheets = /* @__PURE__ */ new Map()), t.stylesheets.set(a, e), (e = a.state.preload) && (a.state.loading & 3) === 0 && (t.count++, a = f6.bind(t), e.addEventListener("load", a), e.addEventListener("error", a));
    }
  }
  var qe = 0;
  function Bu(t, e) {
    return t.stylesheets && t.count === 0 && d6(t, t.stylesheets), 0 < t.count || 0 < t.imgCount ? function(a) {
      var l = setTimeout(function() {
        if (t.stylesheets && d6(t, t.stylesheets), t.unsuspend) {
          var u = t.unsuspend;
          t.unsuspend = null, u();
        }
      }, 6e4 + e);
      0 < t.imgBytes && qe === 0 && (qe = 62500 * yu());
      var n = setTimeout(
        function() {
          if (t.waitingForImages = !1, t.count === 0 && (t.stylesheets && d6(t, t.stylesheets), t.unsuspend)) {
            var u = t.unsuspend;
            t.unsuspend = null, u();
          }
        },
        (t.imgBytes > qe ? 50 : 800) + e
      );
      return t.unsuspend = a, function() {
        t.unsuspend = null, clearTimeout(l), clearTimeout(n);
      };
    } : null;
  }
  function f6() {
    if (this.count--, this.count === 0 && (this.imgCount === 0 || !this.waitingForImages)) {
      if (this.stylesheets) d6(this, this.stylesheets);
      else if (this.unsuspend) {
        var t = this.unsuspend;
        this.unsuspend = null, t();
      }
    }
  }
  var o6 = null;
  function d6(t, e) {
    t.stylesheets = null, t.unsuspend !== null && (t.count++, o6 = /* @__PURE__ */ new Map(), e.forEach(Yu, t), o6 = null, f6.call(t));
  }
  function Yu(t, e) {
    if (!(e.state.loading & 4)) {
      var a = o6.get(t);
      if (a) var l = a.get(null);
      else {
        a = /* @__PURE__ */ new Map(), o6.set(t, a);
        for (var n = t.querySelectorAll(
          "link[data-precedence],style[data-precedence]"
        ), u = 0; u < n.length; u++) {
          var i = n[u];
          (i.nodeName === "LINK" || i.getAttribute("media") !== "not all") && (a.set(i.dataset.precedence, i), l = i);
        }
        l && a.set(null, l);
      }
      n = e.instance, i = n.getAttribute("data-precedence"), u = a.get(i) || l, u === l && a.set(null, n), a.set(i, n), this.count++, l = f6.bind(this), n.addEventListener("load", l), n.addEventListener("error", l), u ? u.parentNode.insertBefore(n, u.nextSibling) : (t = t.nodeType === 9 ? t.head : t, t.insertBefore(n, t.firstChild)), e.state.loading |= 4;
    }
  }
  var k4 = {
    $$typeof: l1,
    Provider: null,
    Consumer: null,
    _currentValue: V,
    _currentValue2: V,
    _threadCount: 0
  };
  function Lu(t, e, a, l, n, u, i, s, o) {
    this.tag = 1, this.containerInfo = t, this.pingCache = this.current = this.pendingChildren = null, this.timeoutHandle = -1, this.callbackNode = this.next = this.pendingContext = this.context = this.cancelPendingCommit = null, this.callbackPriority = 0, this.expirationTimes = c4(-1), this.entangledLanes = this.shellSuspendCounter = this.errorRecoveryDisabledLanes = this.expiredLanes = this.warmLanes = this.pingedLanes = this.suspendedLanes = this.pendingLanes = 0, this.entanglements = c4(0), this.hiddenUpdates = c4(null), this.identifierPrefix = l, this.onUncaughtError = n, this.onCaughtError = u, this.onRecoverableError = i, this.pooledCache = null, this.pooledCacheLanes = 0, this.formState = o, this.incompleteTransitions = /* @__PURE__ */ new Map();
  }
  function V8(t, e, a, l, n, u, i, s, o, S, T, j) {
    return t = new Lu(
      t,
      e,
      a,
      i,
      o,
      S,
      T,
      j,
      s
    ), e = 1, u === !0 && (e |= 24), u = z2(3, null, null, e), t.current = u, u.stateNode = t, e = b3(), e.refCount++, t.pooledCache = e, e.refCount++, u.memoizedState = {
      element: l,
      isDehydrated: a,
      cache: e
    }, g3(u), t;
  }
  function K8(t) {
    return t ? (t = Ct, t) : Ct;
  }
  function J8(t, e, a, l, n, u) {
    n = K8(n), l.context === null ? l.context = n : l.pendingContext = n, l = O0(e), l.payload = { element: a }, u = u === void 0 ? null : u, u !== null && (l.callback = u), a = j0(t, l, e), a !== null && (x2(a, t, e), A4(a, t, e));
  }
  function k8(t, e) {
    if (t = t.memoizedState, t !== null && t.dehydrated !== null) {
      var a = t.retryLane;
      t.retryLane = a !== 0 && a < e ? a : e;
    }
  }
  function He(t, e) {
    k8(t, e), (t = t.alternate) && k8(t, e);
  }
  function $8(t) {
    if (t.tag === 13 || t.tag === 31) {
      var e = lt(t, 67108864);
      e !== null && x2(e, t, 67108864), He(t, 67108864);
    }
  }
  function W8(t) {
    if (t.tag === 13 || t.tag === 31) {
      var e = D2();
      e = t2(e);
      var a = lt(t, e);
      a !== null && x2(a, t, e), He(t, e);
    }
  }
  var m6 = !0;
  function Xu(t, e, a, l) {
    var n = A.T;
    A.T = null;
    var u = Y.p;
    try {
      Y.p = 2, Be(t, e, a, l);
    } finally {
      Y.p = u, A.T = n;
    }
  }
  function Qu(t, e, a, l) {
    var n = A.T;
    A.T = null;
    var u = Y.p;
    try {
      Y.p = 8, Be(t, e, a, l);
    } finally {
      Y.p = u, A.T = n;
    }
  }
  function Be(t, e, a, l) {
    if (m6) {
      var n = Ye(l);
      if (n === null)
        Me(
          t,
          e,
          l,
          p6,
          a
        ), I8(t, l);
      else if (Zu(
        n,
        t,
        e,
        a,
        l
      ))
        l.stopPropagation();
      else if (I8(t, l), e & 4 && -1 < Gu.indexOf(t)) {
        for (; n !== null; ) {
          var u = xt(n);
          if (u !== null)
            switch (u.tag) {
              case 3:
                if (u = u.stateNode, u.current.memoizedState.isDehydrated) {
                  var i = l0(u.pendingLanes);
                  if (i !== 0) {
                    var s = u;
                    for (s.pendingLanes |= 2, s.entangledLanes |= 2; i; ) {
                      var o = 1 << 31 - m2(i);
                      s.entanglements[1] |= o, i &= ~o;
                    }
                    P2(u), (T1 & 6) === 0 && (W5 = d2() + 500, Q4(0));
                  }
                }
                break;
              case 31:
              case 13:
                s = lt(u, 2), s !== null && x2(s, u, 2), I5(), He(u, 2);
            }
          if (u = Ye(l), u === null && Me(
            t,
            e,
            l,
            p6,
            a
          ), u === n) break;
          n = u;
        }
        n !== null && l.stopPropagation();
      } else
        Me(
          t,
          e,
          l,
          null,
          a
        );
    }
  }
  function Ye(t) {
    return t = X6(t), Le(t);
  }
  var p6 = null;
  function Le(t) {
    if (p6 = null, t = St(t), t !== null) {
      var e = D(t);
      if (e === null) t = null;
      else {
        var a = e.tag;
        if (a === 13) {
          if (t = C(e), t !== null) return t;
          t = null;
        } else if (a === 31) {
          if (t = U(e), t !== null) return t;
          t = null;
        } else if (a === 3) {
          if (e.stateNode.current.memoizedState.isDehydrated)
            return e.tag === 3 ? e.stateNode.containerInfo : null;
          t = null;
        } else e !== t && (t = null);
      }
    }
    return p6 = t, null;
  }
  function F8(t) {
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
        switch (E6()) {
          case u5:
            return 2;
          case i5:
            return 8;
          case e0:
          case N6:
            return 32;
          case a0:
            return 268435456;
          default:
            return 32;
        }
      default:
        return 32;
    }
  }
  var Xe = !1, G0 = null, Z0 = null, V0 = null, $4 = /* @__PURE__ */ new Map(), W4 = /* @__PURE__ */ new Map(), K0 = [], Gu = "mousedown mouseup touchcancel touchend touchstart auxclick dblclick pointercancel pointerdown pointerup dragend dragstart drop compositionend compositionstart keydown keypress keyup input textInput copy cut paste click change contextmenu reset".split(
    " "
  );
  function I8(t, e) {
    switch (t) {
      case "focusin":
      case "focusout":
        G0 = null;
        break;
      case "dragenter":
      case "dragleave":
        Z0 = null;
        break;
      case "mouseover":
      case "mouseout":
        V0 = null;
        break;
      case "pointerover":
      case "pointerout":
        $4.delete(e.pointerId);
        break;
      case "gotpointercapture":
      case "lostpointercapture":
        W4.delete(e.pointerId);
    }
  }
  function F4(t, e, a, l, n, u) {
    return t === null || t.nativeEvent !== u ? (t = {
      blockedOn: e,
      domEventName: a,
      eventSystemFlags: l,
      nativeEvent: u,
      targetContainers: [n]
    }, e !== null && (e = xt(e), e !== null && $8(e)), t) : (t.eventSystemFlags |= l, e = t.targetContainers, n !== null && e.indexOf(n) === -1 && e.push(n), t);
  }
  function Zu(t, e, a, l, n) {
    switch (e) {
      case "focusin":
        return G0 = F4(
          G0,
          t,
          e,
          a,
          l,
          n
        ), !0;
      case "dragenter":
        return Z0 = F4(
          Z0,
          t,
          e,
          a,
          l,
          n
        ), !0;
      case "mouseover":
        return V0 = F4(
          V0,
          t,
          e,
          a,
          l,
          n
        ), !0;
      case "pointerover":
        var u = n.pointerId;
        return $4.set(
          u,
          F4(
            $4.get(u) || null,
            t,
            e,
            a,
            l,
            n
          )
        ), !0;
      case "gotpointercapture":
        return u = n.pointerId, W4.set(
          u,
          F4(
            W4.get(u) || null,
            t,
            e,
            a,
            l,
            n
          )
        ), !0;
    }
    return !1;
  }
  function P8(t) {
    var e = St(t.target);
    if (e !== null) {
      var a = D(e);
      if (a !== null) {
        if (e = a.tag, e === 13) {
          if (e = C(a), e !== null) {
            t.blockedOn = e, s4(t.priority, function() {
              W8(a);
            });
            return;
          }
        } else if (e === 31) {
          if (e = U(a), e !== null) {
            t.blockedOn = e, s4(t.priority, function() {
              W8(a);
            });
            return;
          }
        } else if (e === 3 && a.stateNode.current.memoizedState.isDehydrated) {
          t.blockedOn = a.tag === 3 ? a.stateNode.containerInfo : null;
          return;
        }
      }
    }
    t.blockedOn = null;
  }
  function b6(t) {
    if (t.blockedOn !== null) return !1;
    for (var e = t.targetContainers; 0 < e.length; ) {
      var a = Ye(t.nativeEvent);
      if (a === null) {
        a = t.nativeEvent;
        var l = new a.constructor(
          a.type,
          a
        );
        L6 = l, a.target.dispatchEvent(l), L6 = null;
      } else
        return e = xt(a), e !== null && $8(e), t.blockedOn = a, !1;
      e.shift();
    }
    return !0;
  }
  function tn(t, e, a) {
    b6(t) && a.delete(e);
  }
  function Vu() {
    Xe = !1, G0 !== null && b6(G0) && (G0 = null), Z0 !== null && b6(Z0) && (Z0 = null), V0 !== null && b6(V0) && (V0 = null), $4.forEach(tn), W4.forEach(tn);
  }
  function h6(t, e) {
    t.blockedOn === e && (t.blockedOn = null, Xe || (Xe = !0, c.unstable_scheduleCallback(
      c.unstable_NormalPriority,
      Vu
    )));
  }
  var _6 = null;
  function en(t) {
    _6 !== t && (_6 = t, c.unstable_scheduleCallback(
      c.unstable_NormalPriority,
      function() {
        _6 === t && (_6 = null);
        for (var e = 0; e < t.length; e += 3) {
          var a = t[e], l = t[e + 1], n = t[e + 2];
          if (typeof l != "function") {
            if (Le(l || a) === null)
              continue;
            break;
          }
          var u = xt(a);
          u !== null && (t.splice(e, 3), e -= 3, Y3(
            u,
            {
              pending: !0,
              data: n,
              method: a.method,
              action: l
            },
            l,
            n
          ));
        }
      }
    ));
  }
  function l4(t) {
    function e(o) {
      return h6(o, t);
    }
    G0 !== null && h6(G0, t), Z0 !== null && h6(Z0, t), V0 !== null && h6(V0, t), $4.forEach(e), W4.forEach(e);
    for (var a = 0; a < K0.length; a++) {
      var l = K0[a];
      l.blockedOn === t && (l.blockedOn = null);
    }
    for (; 0 < K0.length && (a = K0[0], a.blockedOn === null); )
      P8(a), a.blockedOn === null && K0.shift();
    if (a = (t.ownerDocument || t).$$reactFormReplay, a != null)
      for (l = 0; l < a.length; l += 3) {
        var n = a[l], u = a[l + 1], i = n[h2] || null;
        if (typeof u == "function")
          i || en(a);
        else if (i) {
          var s = null;
          if (u && u.hasAttribute("formAction")) {
            if (n = u, i = u[h2] || null)
              s = i.formAction;
            else if (Le(n) !== null) continue;
          } else s = i.action;
          typeof s == "function" ? a[l + 1] = s : (a.splice(l, 3), l -= 3), en(a);
        }
      }
  }
  function an() {
    function t(u) {
      u.canIntercept && u.info === "react-transition" && u.intercept({
        handler: function() {
          return new Promise(function(i) {
            return n = i;
          });
        },
        focusReset: "manual",
        scroll: "manual"
      });
    }
    function e() {
      n !== null && (n(), n = null), l || setTimeout(a, 20);
    }
    function a() {
      if (!l && !navigation.transition) {
        var u = navigation.currentEntry;
        u && u.url != null && navigation.navigate(u.url, {
          state: u.getState(),
          info: "react-transition",
          history: "replace"
        });
      }
    }
    if (typeof navigation == "object") {
      var l = !1, n = null;
      return navigation.addEventListener("navigate", t), navigation.addEventListener("navigatesuccess", e), navigation.addEventListener("navigateerror", e), setTimeout(a, 100), function() {
        l = !0, navigation.removeEventListener("navigate", t), navigation.removeEventListener("navigatesuccess", e), navigation.removeEventListener("navigateerror", e), n !== null && (n(), n = null);
      };
    }
  }
  function Qe(t) {
    this._internalRoot = t;
  }
  y6.prototype.render = Qe.prototype.render = function(t) {
    var e = this._internalRoot;
    if (e === null) throw Error(r(409));
    var a = e.current, l = D2();
    J8(a, l, t, e, null, null);
  }, y6.prototype.unmount = Qe.prototype.unmount = function() {
    var t = this._internalRoot;
    if (t !== null) {
      this._internalRoot = null;
      var e = t.containerInfo;
      J8(t.current, 2, null, t, null, null), I5(), e[vt] = null;
    }
  };
  function y6(t) {
    this._internalRoot = t;
  }
  y6.prototype.unstable_scheduleHydration = function(t) {
    if (t) {
      var e = p2();
      t = { blockedOn: null, target: t, priority: e };
      for (var a = 0; a < K0.length && e !== 0 && e < K0[a].priority; a++) ;
      K0.splice(a, 0, t), a === 0 && P8(t);
    }
  };
  var ln = f.version;
  if (ln !== "19.2.9")
    throw Error(
      r(
        527,
        ln,
        "19.2.9"
      )
    );
  Y.findDOMNode = function(t) {
    var e = t._reactInternals;
    if (e === void 0)
      throw typeof t.render == "function" ? Error(r(188)) : (t = Object.keys(t).join(","), Error(r(268, t)));
    return t = p(e), t = t !== null ? x(t) : null, t = t === null ? null : t.stateNode, t;
  };
  var Ku = {
    bundleType: 0,
    version: "19.2.9",
    rendererPackageName: "react-dom",
    currentDispatcherRef: A,
    reconcilerVersion: "19.2.9"
  };
  if (typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ < "u") {
    var g6 = __REACT_DEVTOOLS_GLOBAL_HOOK__;
    if (!g6.isDisabled && g6.supportsFiber)
      try {
        k2 = g6.inject(
          Ku
        ), f2 = g6;
      } catch {
      }
  }
  return P4.createRoot = function(t, e) {
    if (!g(t)) throw Error(r(299));
    var a = !1, l = "", n = fl, u = ol, i = dl;
    return e != null && (e.unstable_strictMode === !0 && (a = !0), e.identifierPrefix !== void 0 && (l = e.identifierPrefix), e.onUncaughtError !== void 0 && (n = e.onUncaughtError), e.onCaughtError !== void 0 && (u = e.onCaughtError), e.onRecoverableError !== void 0 && (i = e.onRecoverableError)), e = V8(
      t,
      1,
      !1,
      null,
      null,
      a,
      l,
      null,
      n,
      u,
      i,
      an
    ), t[vt] = e.current, we(t), new Qe(e);
  }, P4.hydrateRoot = function(t, e, a) {
    if (!g(t)) throw Error(r(299));
    var l = !1, n = "", u = fl, i = ol, s = dl, o = null;
    return a != null && (a.unstable_strictMode === !0 && (l = !0), a.identifierPrefix !== void 0 && (n = a.identifierPrefix), a.onUncaughtError !== void 0 && (u = a.onUncaughtError), a.onCaughtError !== void 0 && (i = a.onCaughtError), a.onRecoverableError !== void 0 && (s = a.onRecoverableError), a.formState !== void 0 && (o = a.formState)), e = V8(
      t,
      1,
      !0,
      e,
      a ?? null,
      l,
      n,
      o,
      u,
      i,
      s,
      an
    ), e.context = K8(null), a = e.current, l = D2(), l = t2(l), n = O0(l), n.callback = null, j0(a, n, l), a = l, e.current.lanes = a, m(e, a), P2(e), t[vt] = e.current, we(t), new y6(e);
  }, P4.version = "19.2.9", P4;
}
var pn;
function li() {
  if (pn) return Ve.exports;
  pn = 1;
  function c() {
    if (!(typeof __REACT_DEVTOOLS_GLOBAL_HOOK__ > "u" || typeof __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE != "function"))
      try {
        __REACT_DEVTOOLS_GLOBAL_HOOK__.checkDCE(c);
      } catch (f) {
        console.error(f);
      }
  }
  return c(), Ve.exports = ai(), Ve.exports;
}
var ni = li();
function o7(c) {
  return String(c ?? "").trim().replace(/\s+/g, "\\ ");
}
function En(c) {
  return `(${Array.from(c || []).map(o7).filter(Boolean).join(",")})`;
}
function ui(c = {}) {
  const d = [`in:${String(c.entity || "devices").trim() || "devices"}`], r = String(c.search || "").trim(), g = String(c.searchField || "").trim();
  r && g && d.push(`${g}:%${o7(r)}%`), bn(d, c.include, ""), bn(d, c.exclude, "!");
  for (const C of Array.from(c.where || [])) {
    const U = String(C || "").trim();
    U && d.push(U);
  }
  const D = Number(c.limit);
  return Number.isInteger(D) && D > 0 && d.push(`limit:${D}`), d.join(" ");
}
function ii(c) {
  const f = c?.srql || {}, d = typeof f.query == "function" ? f.query.bind(f) : () => "", r = typeof f.update == "function" ? f.update.bind(f) : null, g = typeof c?.setSrqlQuery == "function" ? c.setSrqlQuery.bind(c) : null, D = (M, p = {}) => {
    r && r(M, p), g && f.update !== c?.setSrqlQuery && g(M, p);
  }, C = typeof f.page == "function" ? f.page.bind(f) : null;
  return {
    query: d,
    update: D,
    updateQuery: D,
    setQuery: D,
    page: (M, p) => {
      const x = String(M || "").trim(), O = String(p || "").trim();
      if (!x || !O)
        throw new Error("dashboard frame page requires frame id and cursor");
      C && C(x, O);
    },
    escapeValue: o7,
    list: En,
    build: ui
  };
}
function bn(c, f, d) {
  const r = Object.keys(f || {}).filter((g) => String(g || "").trim()).sort();
  for (const g of r) {
    const D = Array.from(f[g] || []).filter(Boolean);
    D.length > 0 && c.push(`${d}${String(g).trim()}:${En(D)}`);
  }
}
function $e(c) {
  return Array.isArray(c?.results) ? c.results : Array.isArray(c?.rows) ? c.rows : [];
}
function ci(c) {
  if (!c) return "";
  const f = [
    String(c.id ?? ""),
    String(c.encoding ?? ""),
    String(c.row_count ?? c.rowCount ?? ""),
    String(c.refreshed_at ?? c.refreshedAt ?? ""),
    String(c.generated_at ?? c.generatedAt ?? ""),
    String(c.status ?? ""),
    String(c.query ?? "")
  ], d = c.payload;
  return d != null ? typeof d == "string" ? f.push(`s:${d.length}`) : typeof d.byteLength == "number" && f.push(`b:${d.byteLength}`) : typeof c.payload_base64 == "string" && f.push(`p64:${c.payload_base64.length}`), f.join("|");
}
function x6(c) {
  return String(c?.encoding || "") === "arrow_ipc";
}
function si(c) {
  if (!c) return new Uint8Array();
  const f = c.payload;
  return f instanceof Uint8Array ? f : f instanceof ArrayBuffer ? new Uint8Array(f) : ArrayBuffer.isView(f) ? new Uint8Array(f.buffer, f.byteOffset, f.byteLength) : typeof f == "string" && c.payload_encoding === "base64" ? hn(f) : typeof c.payload_base64 == "string" ? hn(c.payload_base64) : new Uint8Array();
}
function hn(c) {
  const f = String(c || "");
  if (typeof atob == "function") {
    const d = atob(f), r = new Uint8Array(d.length);
    for (let g = 0; g < d.length; g += 1)
      r[g] = d.charCodeAt(g);
    return r;
  }
  if (typeof Buffer < "u")
    return new Uint8Array(Buffer.from(f, "base64"));
  throw new Error("base64 decoding is unavailable in this runtime");
}
let We = null;
async function ri() {
  return We || (We = oi()), We;
}
async function fi(c) {
  if (!x6(c))
    throw new Error(`dashboard frame ${c?.id || "unknown"} is ${c?.encoding || "unencoded"}, not arrow_ipc`);
  const f = si(c);
  return !f || f.byteLength === 0 ? { table: null, rows: [] } : (await ri())(f, c);
}
async function oi() {
  const c = "apache-arrow";
  let f;
  try {
    f = await di(c);
  } catch (d) {
    const r = new Error(
      "ServiceRadar dashboard SDK could not load apache-arrow. Install apache-arrow as a dependency of your dashboard package, or call setArrowDecoder() to provide a custom decoder."
    );
    throw r.cause = d, r;
  }
  return (d) => {
    const r = f.tableFromIPC(d);
    return { table: r, rows: mi(r) };
  };
}
const di = (c) => import(
  /* @vite-ignore */
  /* webpackIgnore: true */
  c
);
function mi(c) {
  if (!c || typeof c.numRows != "number") return [];
  const f = c.numRows, d = new Array(f), g = (c.schema?.fields || []).map((D) => D?.name).filter(Boolean);
  for (let D = 0; D < f; D += 1) {
    const C = c.get ? c.get(D) : null;
    if (!C) {
      d[D] = {};
      continue;
    }
    if (typeof C.toJSON == "function") {
      d[D] = C.toJSON();
      continue;
    }
    const U = {};
    for (const M of g) U[M] = C[M];
    d[D] = U;
  }
  return d;
}
const Nn = X.createContext(null);
function pi({ host: c, api: f, lifecycle: d, children: r }) {
  const g = X.useMemo(() => ({ host: c, api: f, lifecycle: d }), [c, f, d]);
  return c7.createElement(Nn.Provider, { value: g }, r);
}
function bi() {
  return $0().api;
}
function hi() {
  const { api: c } = $0(), f = X.useRef({ frames: [], digests: [] }), d = X.useCallback((D) => {
    const C = Array.isArray(D) ? D : [], U = C.map(ci), M = f.current;
    if (M.frames.length === C.length) {
      let x = !0;
      for (let O = 0; O < C.length; O += 1)
        if (M.digests[O] !== U[O]) {
          x = !1;
          break;
        }
      if (x) return M.frames;
    }
    const p = C.map((x, O) => {
      const q = M.digests.indexOf(U[O]);
      return q >= 0 ? M.frames[q] : x;
    });
    return f.current = { frames: p, digests: U }, p;
  }, []), [r, g] = X.useState(() => d(Fe(c)));
  return X.useEffect(() => (g(d(Fe(c))), c?.onFrameUpdate?.(({ frames: D }) => {
    const C = Array.isArray(D) ? D : Fe(c), U = d(C);
    g((M) => M === U ? M : U);
  })), [c, d]), r;
}
function _i(c) {
  const f = hi(), d = String(c);
  return X.useMemo(() => f.find((r) => String(r?.id) === d), [f, d]);
}
function yi(c, f) {
  const d = _i(c);
  return Mi(d, f);
}
function gi() {
  const { api: c } = $0(), [f, d] = X.useState(() => Ie(c));
  return X.useEffect(() => (d(Ie(c)), c?.onThemeChange?.((r) => d(r || Ie(c)))), [c]), f;
}
function vi() {
  const { api: c } = $0();
  return X.useMemo(() => ii(c), [c]);
}
function Dn() {
  const { host: c } = $0();
  return c?.settings || c?.instance?.settings || {};
}
function _n(c) {
  const { api: f } = $0();
  return typeof f?.capabilityAllowed == "function" ? f.capabilityAllowed(c) : !1;
}
function Si() {
  const { api: c } = $0();
  return X.useMemo(() => ({
    open(f) {
      typeof c?.navigate == "function" ? c.navigate(f) : typeof f == "string" && f.trim() && window.location.assign(f);
    },
    toDevice(f) {
      const d = String(f || "").trim();
      d && (typeof c?.navigate == "function" ? c.navigate({ type: "device", uid: d }) : window.location.assign(`/devices/${encodeURIComponent(d)}`));
    },
    toDashboard(f) {
      const d = String(f || "").trim();
      d && (typeof c?.navigate == "function" ? c.navigate({ type: "dashboard", route_slug: d }) : window.location.assign(`/dashboards/${encodeURIComponent(d)}`));
    }
  }), [c]);
}
function xi() {
  const { api: c } = $0(), f = Dn();
  return X.useMemo(() => ({
    all() {
      return typeof c?.preferences?.all == "function" ? c.preferences.all() : f.preferences && typeof f.preferences == "object" ? { ...f.preferences } : {};
    },
    get(d, r = void 0) {
      if (typeof c?.preferences?.get == "function") return c.preferences.get(d, r);
      const g = f.preferences && typeof f.preferences == "object" ? f.preferences : {}, D = String(d || "");
      return Object.prototype.hasOwnProperty.call(g, D) ? g[D] : r;
    },
    set(d, r) {
      if (typeof c?.preferences?.set == "function") return c.preferences.set(d, r);
      throw new Error("dashboard preferences write API is unavailable");
    }
  }), [c, f]);
}
function wi(c, f = {}) {
  return async function(r, g, D) {
    const C = ni.createRoot(r);
    let U = null, M = !1, p;
    const x = new Promise((q) => {
      p = q;
    }), O = {
      ready(q) {
        if (M) {
          q && q !== U && yn(q);
          return;
        }
        M = !0, U = q || null, p();
      }
    };
    return C.render(
      c7.createElement(
        pi,
        { host: g, api: D, lifecycle: O },
        c7.createElement(c, { host: g, api: D })
      )
    ), f.waitForReady && await x, {
      destroy() {
        yn(U), U = null, C.unmount();
      }
    };
  };
}
function $0() {
  const c = X.useContext(Nn);
  if (!c) throw new Error("ServiceRadar dashboard hooks must be used inside DashboardProvider");
  return c;
}
function Fe(c) {
  return Array.isArray(c?.frames?.()) ? [...c.frames()] : [];
}
function Ie(c) {
  return c?.theme?.() || (c?.isDarkMode?.() ? "dark" : "light");
}
function yn(c) {
  c && (typeof c == "function" ? c() : typeof c.destroy == "function" && c.destroy());
}
const gn = /* @__PURE__ */ new WeakMap(), v6 = /* @__PURE__ */ new WeakMap(), On = Object.freeze([]);
function Mi(c, f) {
  const d = f?.decode || "auto", r = f?.shape || null, g = Array.isArray(f?.fallback) ? f.fallback : On, D = X.useMemo(() => c ? d === "arrow" ? v6.get(c) || g : d === "json" || !x6(c) ? t5(c, $e(c), r) : v6.get(c) || g : g, [c, d, r, g]), [C, U] = X.useState(D);
  return X.useEffect(() => {
    if (!c) {
      U(g);
      return;
    }
    if (d === "json" || d === "auto" && !x6(c)) {
      U(t5(c, $e(c), r));
      return;
    }
    if (!x6(c)) {
      U(t5(c, $e(c), r));
      return;
    }
    const M = v6.get(c);
    if (Array.isArray(M)) {
      U(t5(c, M, r));
      return;
    }
    let p = !1;
    return fi(c).then(({ rows: x }) => {
      p || (v6.set(c, x), U(t5(c, x, r)));
    }).catch(() => {
      p || U(g);
    }), () => {
      p = !0;
    };
  }, [c, d, r, g]), C;
}
function t5(c, f, d) {
  const r = Array.isArray(f) ? f : On;
  if (!d) return r;
  let g = gn.get(c);
  g || (g = /* @__PURE__ */ new Map(), gn.set(c, g));
  const D = g.get(d);
  if (D) return D;
  const C = r.map((U) => zi(U, d));
  return g.set(d, C), C;
}
function zi(c, f) {
  if (!c || typeof c != "object") return {};
  const d = {};
  for (const r of Object.keys(f)) {
    const g = f[r];
    typeof g == "function" ? d[r] = g(c) : typeof g == "string" ? d[r] = c[g] : d[r] = c[r];
  }
  return d;
}
const vn = [{ b: [252, -224, 330, -156], p: [313, -224, 294, -222, 290, -218, 280, -216, 277, -211, 277, -205, 273, -205, 272, -201, 262, -195, 253, -178, 270, -180, 279, -169, 288, -165, 289, -160, 297, -156, 304, -156, 304, -160, 312, -160, 329, -167, 330, -184, 327, -189, 330, -200, 325, -207, 324, -213, 313, -224] }, { b: [220, -180, 337, -82], p: [304, -156, 289, -160, 288, -165, 279, -169, 268, -180, 247, -175, 234, -176, 220, -163, 220, -130, 240, -130, 240, -109, 244, -111, 244, -114, 253, -112, 253, -116, 260, -119, 268, -120, 272, -116, 276, -122, 284, -125, 290, -134, 296, -132, 298, -134, 298, -122, 295, -124, 291, -123, 284, -115, 286, -106, 284, -92, 289, -85, 307, -82, 310, -86, 332, -96, 337, -106, 333, -109, 333, -121, 335, -123, 330, -126, 327, -136, 332, -140, 302, -150, 304, -156] }, { b: [427, 126, 531, 190], p: [531, 166, 523, 163, 522, 157, 516, 153, 494, 146, 487, 141, 457, 133, 450, 128, 440, 126, 435, 127, 429, 149, 427, 152, 428, 164, 432, 167, 433, 175, 467, 173, 471, 169, 482, 182, 494, 187, 520, 190, 531, 166] }, { b: [533, 123, 545, 127], p: [538, 126, 545, 126, 537, 123, 533, 125, 538, 126] }, { b: [1021, 86, 1094, 233], p: [1080, 215, 1072, 209, 1067, 210, 1068, 207, 1060, 199, 1056, 190, 1065, 179, 1064, 178, 1088, 154, 1094, 126, 1092, 126, 1093, 120, 1090, 113, 1073, 104, 1070, 107, 1069, 104, 1066, 105, 1068, 103, 1065, 103, 1068, 101, 1066, 99, 1061, 102, 1066, 96, 1064, 96, 1058, 100, 1062, 94, 1048, 86, 1048, 96, 1051, 99, 1044, 104, 1048, 105, 1050, 109, 1062, 108, 1059, 116, 1064, 117, 1064, 119, 1075, 124, 1076, 134, 1073, 141, 1077, 153, 1072, 158, 1074, 160, 1067, 165, 1065, 170, 1052, 183, 1051, 187, 1039, 193, 1040, 197, 1046, 196, 1049, 200, 1044, 204, 1046, 206, 1041, 209, 1036, 207, 1031, 209, 1029, 213, 1029, 217, 1027, 217, 1021, 224, 1025, 228, 1030, 224, 1033, 228, 1039, 225, 1053, 233, 1058, 229, 1068, 228, 1066, 225, 1067, 220, 1080, 215] }, { b: [-644, 109, -638, 112], p: [-638, 111, -639, 109, -644, 110, -638, 111] }, { b: [-734, 7, -598, 122], p: [-600, 85, -598, 82, -607, 75, -604, 70, -611, 67, -611, 62, -614, 59, -606, 49, -616, 43, -627, 40, -629, 36, -633, 39, -640, 39, -648, 43, -642, 36, -640, 25, -634, 24, -634, 22, -656, 7, -656, 10, -663, 8, -669, 12, -672, 24, -679, 28, -673, 34, -679, 45, -675, 62, -694, 61, -701, 70, -720, 70, -725, 75, -724, 82, -728, 91, -734, 92, -727, 108, -720, 117, -713, 119, -720, 116, -716, 107, -721, 98, -717, 91, -712, 92, -711, 97, -715, 108, -698, 115, -703, 119, -700, 122, -696, 115, -684, 112, -681, 105, -662, 106, -651, 101, -637, 105, -643, 106, -619, 107, -629, 105, -623, 98, -621, 100, -617, 96, -616, 99, -608, 94, -612, 86, -616, 86, -613, 84, -600, 85] }, { b: [1665, -156, 1672, -146], p: [1667, -148, 1668, -152, 1671, -149, 1671, -156, 1668, -156, 1666, -154, 1666, -146, 1667, -148] }, { b: [1672, -166, 1678, -159], p: [1674, -161, 1678, -164, 1675, -166, 1672, -159, 1674, -161] }, { b: [1682, -178, 1686, -175], p: [1684, -175, 1685, -178, 1682, -177, 1684, -175] }, { b: [560, 372, 731, 456], p: [709, 422, 712, 422, 702, 415, 714, 411, 717, 415, 722, 410, 731, 408, 717, 402, 706, 402, 704, 404, 707, 407, 704, 410, 697, 407, 694, 408, 693, 402, 686, 402, 690, 401, 685, 396, 674, 395, 674, 392, 681, 389, 681, 385, 684, 382, 678, 372, 665, 373, 666, 380, 638, 392, 625, 400, 619, 411, 601, 414, 602, 418, 600, 422, 586, 428, 582, 426, 585, 423, 580, 425, 570, 419, 570, 413, 560, 413, 560, 450, 586, 456, 610, 444, 620, 435, 649, 437, 658, 429, 661, 430, 660, 420, 665, 420, 667, 412, 679, 412, 680, 408, 684, 406, 692, 414, 709, 422] }, { b: [-584, -349, -531, -301], p: [-534, -337, -538, -344, -549, -349, -562, -349, -572, -345, -579, -344, -584, -337, -581, -330, -582, -319, -576, -302, -568, -301, -560, -308, -560, -311, -556, -309, -538, -321, -531, -327, -535, -332, -534, -337] }, { b: [-673, 179, -656, 185], p: [-661, 184, -656, 182, -661, 179, -672, 180, -672, 185, -661, 184] }, { b: [-1718, 630, -1687, 637], p: [-1715, 636, -1704, 637, -1687, 633, -1697, 630, -1705, 634, -1718, 634, -1717, 637, -1715, 636] }, { b: [-1674, 598, -1656, 604], p: [-1661, 604, -1657, 603, -1656, 599, -1661, 598, -1674, 602, -1661, 604] }, { b: [-1547, 568, -1522, 580], p: [-1529, 578, -1524, 578, -1522, 576, -1529, 575, -1527, 573, -1540, 568, -1538, 570, -1542, 571, -1543, 569, -1547, 573, -1541, 577, -1537, 573, -1538, 579, -1529, 578] }, { b: [-1681, 548, -1300, 714], p: [-1300, 559, -1300, 553, -1306, 548, -1310, 552, -1307, 553, -1310, 561, -1321, 556, -1322, 558, -1316, 562, -1322, 564, -1328, 571, -1335, 572, -1336, 576, -1331, 576, -1335, 579, -1332, 579, -1340, 581, -1339, 585, -1342, 582, -1348, 585, -1354, 594, -1355, 592, -1351, 582, -1359, 584, -1360, 588, -1358, 589, -1361, 590, -1362, 588, -1370, 590, -1371, 589, -1361, 585, -1366, 582, -1398, 595, -1395, 600, -1393, 596, -1390, 598, -1394, 600, -1404, 597, -1414, 599, -1414, 601, -1441, 600, -1449, 603, -1447, 607, -1452, 604, -1466, 607, -1464, 608, -1466, 610, -1464, 611, -1478, 609, -1480, 610, -1478, 612, -1483, 611, -1486, 608, -1483, 606, -1486, 605, -1480, 605, -1484, 600, -1494, 601, -1496, 598, -1497, 599, -1509, 592, -1519, 593, -1510, 598, -1519, 598, -1514, 603, -1513, 607, -1504, 610, -1491, 609, -1501, 612, -1494, 615, -1509, 612, -1517, 609, -1524, 603, -1530, 603, -1526, 600, -1537, 596, -1542, 592, -1534, 590, -1534, 588, -1542, 582, -1564, 574, -1566, 570, -1584, 564, -1586, 563, -1583, 562, -1585, 561, -1612, 554, -1615, 554, -1612, 555, -1615, 556, -1621, 551, -1626, 552, -1627, 550, -1631, 551, -1633, 548, -1633, 551, -1617, 559, -1603, 558, -1605, 560, -1603, 563, -1587, 568, -1583, 573, -1575, 575, -1577, 577, -1576, 581, -1572, 582, -1575, 584, -1570, 587, -1568, 591, -1582, 586, -1585, 589, -1581, 590, -1588, 590, -1590, 584, -1597, 589, -1604, 591, -1621, 586, -1617, 588, -1616, 591, -1620, 591, -1618, 596, -1624, 603, -1619, 607, -1627, 603, -1626, 600, -1639, 598, -1654, 605, -1648, 609, -1643, 608, -1644, 606, -1640, 608, -1637, 606, -1634, 608, -1639, 609, -1636, 609, -1651, 609, -1649, 611, -1653, 613, -1656, 611, -1662, 617, -1658, 617, -1661, 618, -1656, 619, -1657, 621, -1652, 625, -1648, 625, -1646, 627, -1648, 626, -1648, 629, -1644, 630, -1644, 632, -1633, 630, -1623, 635, -1609, 637, -1608, 638, -1610, 643, -1615, 644, -1609, 646, -1609, 648, -1618, 648, -1627, 644, -1632, 647, -1631, 644, -1661, 646, -1669, 652, -1662, 653, -1681, 657, -1645, 666, -1636, 666, -1639, 666, -1640, 662, -1637, 661, -1610, 662, -1626, 669, -1624, 669, -1616, 665, -1602, 664, -1604, 666, -1619, 667, -1617, 670, -1635, 671, -1641, 676, -1668, 684, -1664, 684, -1662, 689, -1639, 690, -1619, 703, -1621, 702, -1601, 706, -1599, 703, -1598, 705, -1594, 705, -1601, 706, -1597, 708, -1579, 709, -1565, 714, -1556, 711, -1561, 709, -1560, 708, -1549, 711, -1542, 708, -1523, 708, -1525, 707, -1518, 706, -1519, 705, -1493, 705, -1446, 700, -1432, 701, -1410, 697, -1410, 603, -1391, 603, -1392, 601, -1376, 592, -1374, 589, -1366, 592, -1363, 596, -1355, 598, -1334, 584, -1318, 566, -1301, 561, -1300, 559] }, { b: [-1649, 544, -1631, 551], p: [-1635, 550, -1631, 547, -1646, 544, -1649, 545, -1645, 549, -1635, 550] }, { b: [-1337, 553, -1333, 556], p: [-1333, 555, -1336, 553, -1337, 555, -1333, 555] }, { b: [-1327, 559, -1321, 565], p: [-1321, 561, -1324, 559, -1327, 562, -1324, 565, -1321, 561] }, { b: [-1318, 552, -1310, 560], p: [-1310, 555, -1312, 552, -1314, 554, -1318, 552, -1318, 554, -1316, 558, -1313, 560, -1310, 555] }, { b: [-1340, 565, -1330, 571], p: [-1334, 570, -1330, 569, -1330, 566, -1333, 568, -1332, 565, -1336, 565, -1340, 570, -1334, 570] }, { b: [-1335, 547, -1326, 553], p: [-1329, 549, -1326, 549, -1327, 547, -1334, 553, -1329, 549] }, { b: [-1467, 603, -1461, 605], p: [-1464, 605, -1461, 604, -1467, 604, -1464, 605] }, { b: [-1479, 598, -1470, 604], p: [-1477, 598, -1472, 604, -1470, 603, -1477, 598] }, { b: [-1731, 603, -1722, 606], p: [-1727, 605, -1722, 603, -1731, 605, -1727, 605] }, { b: [-1777, 517, -1771, 519], p: [-1771, 517, -1777, 517, -1771, 519, -1771, 517] }, { b: [-1358, 562, -1346, 575], p: [-1350, 574, -1346, 568, -1347, 562, -1355, 572, -1358, 570, -1358, 573, -1354, 575, -1350, 574] }, { b: [-1349, 570, -1338, 584], p: [-1347, 582, -1342, 581, -1338, 576, -1343, 580, -1339, 574, -1344, 571, -1349, 584, -1347, 582] }, { b: [-1366, 574, -1349, 583], p: [-1357, 582, -1356, 580, -1350, 580, -1353, 578, -1350, 577, -1349, 575, -1356, 577, -1359, 574, -1366, 580, -1357, 582] }, { b: [-1338, 547, -1320, 563], p: [-1336, 563, -1332, 563, -1322, 555, -1326, 555, -1320, 552, -1320, 547, -1331, 553, -1330, 556, -1337, 558, -1332, 559, -1337, 560, -1336, 563] }, { b: [-1344, 561, -1337, 569], p: [-1340, 568, -1337, 566, -1342, 561, -1341, 565, -1344, 568, -1340, 568] }, { b: [-1534, 580, -1520, 585], p: [-1524, 584, -1520, 582, -1534, 581, -1528, 584, -1524, 584] }, { b: [-1691, 528, -1678, 536], p: [-1680, 533, -1691, 528, -1683, 535, -1678, 535, -1680, 533] }, { b: [-1678, 533, -1662, 540], p: [-1666, 539, -1662, 539, -1668, 535, -1678, 533, -1667, 537, -1670, 539, -1666, 539] }, { b: [-1740, 520, -1730, 521], p: [-1736, 521, -1730, 521, -1740, 521, -1736, 521] }, { b: [-1753, 520, -1740, 524], p: [-1747, 520, -1753, 520, -1740, 523, -1747, 520] }, { b: [-1770, 516, -1764, 520], p: [-1766, 519, -1764, 518, -1770, 516, -1766, 519] }, { b: [-1782, 516, -1776, 519], p: [-1779, 517, -1782, 519, -1776, 518, -1779, 517] }, { b: [1772, 518, 1777, 521], p: [1774, 519, 1772, 519, 1777, 521, 1774, 519] }, { b: [1725, 528, 1734, 530], p: [1728, 530, 1734, 529, 1725, 529, 1728, 530] }, { b: [-1560, 190, -1548, 203], p: [-1556, 190, -1559, 191, -1560, 197, -1558, 203, -1548, 195, -1556, 190] }, { b: [-1567, 206, -1560, 210], p: [-1565, 209, -1560, 208, -1564, 206, -1567, 209, -1565, 209] }, { b: [-1583, 213, -1576, 217], p: [-1578, 215, -1576, 213, -1581, 213, -1583, 216, -1580, 217, -1578, 215] }, { b: [-1598, 219, -1593, 222], p: [-1594, 219, -1598, 220, -1594, 222, -1594, 219] }, { b: [-1247, 251, -670, 494], p: [-747, 450, -715, 450, -713, 453, -709, 453, -703, 459, -700, 467, -692, 475, -689, 472, -683, 474, -678, 471, -678, 457, -674, 456, -675, 453, -670, 448, -681, 444, -684, 445, -685, 443, -688, 443, -688, 446, -691, 440, -703, 437, -708, 428, -706, 426, -710, 423, -704, 418, -700, 418, -701, 421, -699, 417, -712, 415, -711, 417, -714, 418, -715, 414, -729, 413, -740, 408, -740, 412, -739, 409, -743, 405, -740, 404, -741, 398, -741, 400, -748, 390, -755, 395, -751, 400, -756, 396, -750, 384, -759, 372, -757, 380, -759, 380, -759, 384, -763, 384, -760, 386, -763, 387, -759, 395, -766, 393, -764, 384, -767, 385, -763, 381, -772, 384, -770, 389, -773, 386, -773, 384, -763, 379, -765, 377, -771, 382, -763, 376, -765, 373, -768, 375, -763, 371, -773, 373, -765, 369, -760, 369, -755, 358, -759, 367, -758, 361, -761, 363, -766, 360, -767, 362, -767, 360, -761, 360, -761, 357, -758, 358, -762, 354, -770, 355, -765, 353, -768, 350, -771, 352, -770, 350, -764, 348, -774, 347, -779, 339, -780, 342, -780, 339, -788, 337, -799, 327, -806, 325, -806, 323, -808, 324, -807, 322, -814, 314, -815, 308, -813, 298, -805, 285, -805, 279, -808, 288, -800, 268, -801, 258, -805, 252, -811, 251, -809, 253, -817, 260, -820, 265, -818, 267, -820, 266, -820, 270, -823, 269, -827, 275, -824, 279, -828, 278, -827, 289, -837, 299, -843, 301, -853, 297, -856, 303, -865, 304, -863, 305, -872, 303, -870, 306, -880, 302, -878, 303, -880, 307, -881, 304, -903, 303, -902, 300, -894, 300, -894, 298, -897, 296, -890, 292, -894, 290, -902, 295, -902, 291, -913, 293, -912, 296, -919, 298, -923, 296, -938, 297, -938, 300, -939, 297, -948, 294, -945, 295, -950, 297, -949, 294, -953, 290, -962, 285, -960, 286, -966, 287, -964, 285, -972, 281, -971, 280, -974, 278, -974, 273, -978, 275, -975, 272, -974, 265, -971, 261, -974, 259, -991, 264, -995, 275, -1014, 297, -1023, 299, -1033, 290, -1044, 296, -1049, 306, -1064, 318, -1082, 318, -1082, 313, -1110, 313, -1148, 325, -1147, 327, -1171, 325, -1175, 333, -1184, 337, -1185, 340, -1206, 346, -1206, 351, -1219, 363, -1218, 369, -1224, 372, -1225, 375, -1224, 378, -1221, 375, -1223, 380, -1215, 381, -1224, 381, -1225, 378, -1230, 380, -1229, 382, -1237, 389, -1238, 398, -1243, 403, -1241, 415, -1245, 428, -1241, 437, -1240, 462, -1232, 462, -1241, 463, -1239, 467, -1241, 469, -1238, 470, -1241, 470, -1247, 484, -1228, 481, -1227, 479, -1231, 474, -1225, 479, -1226, 473, -1230, 471, -1227, 471, -1224, 474, -1222, 480, -1225, 482, -1225, 487, -1228, 490, -952, 490, -952, 494, -949, 493, -946, 487, -930, 486, -915, 481, -909, 482, -895, 480, -884, 483, -849, 469, -846, 465, -841, 465, -840, 461, -836, 461, -836, 458, -826, 453, -821, 436, -825, 426, -831, 421, -827, 417, -790, 428, -792, 435, -788, 436, -768, 436, -761, 443, -747, 450] }, { b: [-740, 406, -719, 412], p: [-725, 410, -719, 411, -740, 406, -723, 412, -725, 410] }, { b: [-1227, 479, -1224, 484], p: [-1226, 482, -1224, 479, -1227, 482, -1226, 484, -1226, 482] }, { b: [-380, -549, -358, -540], p: [-371, -541, -363, -543, -358, -548, -361, -549, -380, -540, -371, -541] }, { b: [-597, -523, -578, -513], p: [-589, -513, -583, -516, -580, -514, -578, -516, -595, -522, -596, -519, -591, -517, -589, -513] }, { b: [-610, -522, -593, -514], p: [-603, -515, -593, -514, -604, -522, -610, -521, -602, -518, -606, -517, -602, -516, -606, -514, -603, -515] }, { b: [-48, 541, -43, 544], p: [-44, 542, -48, 541, -44, 544, -44, 542] }, { b: [-61, 500, 17, 586], p: [-27, 516, -33, 514, -36, 514, -39, 516, -42, 516, -41, 517, -44, 517, -49, 516, -53, 519, -41, 523, -40, 525, -41, 529, -47, 528, -43, 531, -34, 533, -31, 533, -32, 534, -31, 534, -27, 533, -31, 535, -29, 542, -32, 541, -36, 546, -35, 548, -30, 550, -36, 549, -40, 548, -48, 548, -49, 547, -51, 549, -52, 550, -47, 555, -49, 557, -48, 559, -46, 559, -48, 561, -48, 562, -52, 559, -52, 561, -50, 562, -54, 560, -56, 554, -58, 554, -55, 558, -56, 558, -55, 563, -52, 568, -57, 565, -61, 567, -57, 569, -59, 569, -56, 572, -58, 574, -56, 575, -57, 577, -56, 579, -52, 579, -54, 581, -53, 582, -50, 583, -51, 584, -50, 586, -31, 586, -32, 583, -40, 580, -40, 579, -39, 578, -41, 576, -33, 577, -19, 576, -18, 575, -25, 566, -33, 564, -29, 564, -27, 563, -34, 560, -38, 561, -21, 559, -17, 556, -12, 547, -1, 541, -2, 540, 1, 536, -7, 537, -3, 537, 3, 533, 4, 532, 0, 529, 3, 528, 6, 530, 13, 529, 17, 528, 17, 526, 16, 521, 12, 520, 13, 518, 8, 517, 9, 516, 4, 515, 14, 514, 14, 512, 10, 509, 2, 508, -14, 509, -13, 508, -20, 507, -20, 506, -30, 507, -34, 506, -37, 502, -42, 504, -47, 503, -51, 500, -57, 501, -49, 505, -42, 512, -31, 512, -24, 517, -27, 516] }, { b: [-46, 531, -40, 534], p: [-42, 533, -40, 533, -44, 531, -46, 534, -42, 533] }, { b: [-17, 599, -11, 606], p: [-13, 605, -11, 604, -13, 599, -13, 602, -17, 603, -14, 603, -16, 605, -13, 605] }, { b: [-34, 589, -28, 591], p: [-31, 590, -28, 590, -34, 590, -32, 591, -31, 590] }, { b: [-63, 563, -58, 566], p: [-58, 563, -63, 563, -61, 565, -63, 566, -61, 566, -58, 565, -58, 563] }, { b: [-65, 556, -61, 559], p: [-61, 559, -61, 557, -63, 556, -63, 558, -65, 557, -64, 559, -61, 559] }, { b: [-71, 578, -62, 585], p: [-62, 584, -66, 581, -64, 580, -70, 578, -71, 578, -69, 579, -71, 580, -70, 582, -67, 582, -68, 583, -62, 585, -62, 584] }, { b: [-68, 570, -57, 577], p: [-61, 575, -61, 573, -57, 572, -60, 570, -60, 572, -63, 572, -68, 574, -64, 577, -61, 575] }, { b: [-75, 575, -71, 577], p: [-72, 577, -71, 576, -72, 575, -75, 576, -72, 577] }, { b: [-81, 541, -55, 552], p: [-62, 541, -67, 541, -71, 544, -73, 541, -76, 541, -81, 545, -78, 546, -79, 547, -76, 548, -72, 551, -61, 552, -57, 548, -59, 546, -56, 547, -55, 545, -57, 545, -56, 543, -60, 541, -62, 541] }, { b: [-16, 506, -11, 508], p: [-11, 507, -13, 506, -16, 507, -13, 508, -11, 507] }, { b: [516, 226, 564, 261], p: [563, 257, 564, 250, 561, 247, 560, 250, 558, 249, 558, 242, 560, 241, 555, 239, 551, 226, 526, 229, 516, 241, 516, 243, 519, 240, 539, 241, 544, 243, 561, 261, 563, 257] }, { b: [221, 452, 401, 524], p: [382, 471, 358, 466, 350, 461, 352, 464, 349, 462, 349, 457, 338, 462, 325, 461, 318, 463, 320, 464, 316, 466, 326, 466, 320, 466, 318, 472, 319, 467, 308, 466, 302, 459, 296, 457, 297, 453, 294, 454, 288, 452, 282, 455, 289, 460, 290, 465, 301, 464, 291, 475, 291, 480, 275, 485, 249, 477, 245, 479, 229, 479, 221, 486, 225, 491, 228, 490, 227, 496, 241, 505, 236, 516, 244, 519, 259, 519, 277, 515, 291, 516, 293, 514, 302, 515, 305, 513, 306, 517, 310, 520, 337, 523, 344, 518, 341, 517, 342, 513, 353, 510, 356, 504, 366, 502, 374, 504, 380, 499, 383, 501, 401, 496, 401, 493, 397, 490, 400, 488, 396, 486, 400, 483, 398, 479, 384, 476, 382, 471] }, { b: [315, 462, 322, 464], p: [320, 462, 322, 462, 316, 463, 315, 464, 320, 462] }, { b: [296, -15, 350, 42], p: [339, -10, 308, -10, 299, -15, 296, -14, 299, 8, 313, 20, 307, 25, 310, 37, 318, 38, 321, 35, 330, 39, 335, 38, 340, 42, 344, 37, 350, 17, 339, 2, 339, -10] }, { b: [525, 352, 666, 428], p: [560, 413, 570, 413, 570, 419, 580, 425, 585, 423, 582, 426, 586, 428, 600, 422, 602, 418, 601, 414, 619, 411, 625, 400, 638, 392, 666, 380, 665, 373, 658, 376, 656, 373, 648, 371, 645, 363, 631, 358, 631, 354, 623, 352, 613, 356, 611, 366, 603, 366, 593, 375, 583, 377, 572, 382, 554, 381, 547, 375, 539, 373, 539, 389, 537, 392, 532, 393, 532, 396, 536, 395, 535, 399, 530, 400, 530, 398, 527, 404, 529, 410, 539, 406, 544, 407, 547, 411, 541, 415, 538, 421, 530, 420, 529, 412, 525, 418, 531, 421, 541, 423, 549, 420, 554, 413, 560, 413] }, { b: [261, 358, 448, 421], p: [415, 415, 428, 416, 436, 409, 437, 401, 448, 397, 446, 398, 444, 394, 440, 394, 445, 383, 442, 379, 446, 377, 448, 371, 443, 370, 441, 373, 428, 374, 425, 371, 422, 373, 407, 371, 394, 367, 382, 369, 374, 366, 367, 368, 366, 362, 361, 358, 358, 363, 362, 367, 360, 369, 354, 366, 347, 368, 337, 362, 328, 360, 314, 368, 306, 369, 304, 363, 297, 362, 290, 367, 275, 367, 282, 370, 273, 370, 275, 372, 271, 377, 272, 380, 263, 383, 264, 386, 267, 383, 271, 385, 268, 387, 270, 389, 267, 393, 269, 396, 261, 395, 262, 400, 267, 404, 290, 404, 288, 405, 298, 407, 291, 409, 291, 412, 313, 411, 333, 420, 350, 421, 353, 417, 361, 417, 364, 413, 384, 409, 394, 411, 403, 410, 415, 415] }, { b: [260, 401, 291, 421], p: [280, 420, 282, 416, 291, 412, 290, 410, 282, 411, 275, 410, 273, 407, 262, 401, 263, 403, 268, 406, 261, 406, 260, 407, 263, 410, 263, 412, 266, 414, 266, 416, 263, 418, 266, 420, 272, 421, 275, 419, 280, 420] }, { b: [75, 302, 115, 373], p: [115, 332, 115, 324, 103, 317, 102, 308, 95, 302, 90, 321, 83, 325, 75, 338, 82, 347, 82, 365, 86, 369, 97, 373, 98, 371, 102, 372, 104, 367, 111, 371, 111, 369, 105, 362, 111, 352, 100, 341, 103, 337, 110, 336, 115, 332] }, { b: [-619, 101, -609, 108], p: [-610, 101, -619, 101, -615, 103, -617, 107, -609, 108, -610, 101] }, { b: [-1, 61, 18, 111], p: [9, 110, 8, 104, 13, 100, 16, 91, 15, 70, 18, 63, 12, 61, 5, 69, 7, 83, 4, 88, 5, 94, 2, 95, 4, 103, -1, 107, -1, 111, 9, 110] }, { b: [1249, -95, 1273, -83], p: [1251, -95, 1251, -90, 1249, -89, 1252, -86, 1273, -84, 1251, -95] }, { b: [974, 56, 1056, 204], p: [1001, 203, 1005, 202, 1005, 196, 1012, 195, 1010, 175, 1021, 182, 1027, 178, 1033, 184, 1039, 183, 1047, 175, 1048, 165, 1056, 157, 1055, 145, 1051, 142, 1048, 144, 1032, 143, 1023, 135, 1029, 117, 1018, 126, 1009, 127, 1010, 134, 1006, 136, 1e3, 134, 1e3, 122, 992, 103, 992, 97, 993, 93, 998, 93, 1004, 72, 1015, 69, 1021, 62, 1019, 58, 1011, 56, 1011, 62, 1003, 67, 1001, 64, 996, 74, 982, 84, 988, 107, 996, 118, 991, 130, 991, 137, 982, 150, 989, 164, 987, 163, 974, 185, 977, 186, 980, 197, 989, 198, 991, 201, 995, 202, 995, 204, 1001, 203] }, { b: [392, -65, 396, -57], p: [395, -62, 395, -65, 392, -62, 393, -57, 395, -62] }, { b: [396, -54, 399, -49], p: [399, -49, 397, -54, 397, -49, 399, -49] }, { b: [293, -117, 405, -10], p: [329, -94, 310, -86, 302, -70, 295, -63, 294, -44, 299, -43, 308, -32, 304, -28, 309, -21, 305, -11, 340, -10, 376, -30, 376, -35, 392, -47, 388, -61, 395, -70, 393, -75, 393, -84, 397, -100, 405, -105, 393, -111, 385, -114, 379, -113, 374, -117, 363, -117, 359, -115, 350, -116, 346, -111, 343, -97, 329, -94] }, { b: [674, 367, 751, 410], p: [678, 372, 684, 382, 681, 385, 681, 389, 674, 392, 674, 395, 685, 395, 690, 401, 686, 402, 693, 402, 694, 408, 697, 407, 704, 410, 707, 407, 704, 404, 709, 402, 705, 399, 700, 402, 695, 401, 693, 399, 693, 395, 705, 396, 708, 394, 715, 396, 722, 392, 736, 394, 738, 386, 748, 385, 751, 374, 737, 372, 734, 375, 717, 367, 714, 371, 716, 379, 713, 379, 713, 383, 709, 385, 702, 379, 702, 376, 695, 376, 693, 371, 689, 373, 681, 369, 678, 372] }, { b: [1201, 219, 1219, 253], p: [1210, 226, 1208, 219, 1202, 227, 1201, 237, 1210, 250, 1216, 253, 1219, 250, 1214, 232, 1210, 226] }, { b: [358, 323, 424, 373], p: [359, 359, 362, 358, 366, 362, 367, 368, 374, 366, 382, 369, 394, 367, 407, 371, 422, 373, 424, 371, 413, 364, 414, 356, 410, 344, 368, 323, 358, 327, 360, 337, 364, 338, 366, 342, 364, 347, 360, 346, 359, 359] }, { b: [60, 458, 105, 478], p: [95, 475, 96, 475, 95, 471, 101, 469, 103, 470, 105, 469, 104, 465, 101, 466, 101, 462, 99, 464, 95, 463, 93, 465, 90, 458, 88, 461, 85, 462, 84, 464, 78, 459, 71, 459, 68, 462, 68, 464, 64, 464, 60, 462, 62, 466, 70, 473, 69, 474, 71, 475, 84, 476, 86, 478, 95, 475] }, { b: [181, 569, 191, 579], p: [191, 578, 188, 577, 188, 575, 189, 574, 181, 569, 183, 571, 181, 573, 181, 576, 185, 578, 191, 578] }, { b: [164, 562, 171, 573], p: [165, 563, 164, 563, 164, 566, 170, 573, 171, 573, 165, 563] }, { b: [111, 553, 242, 690], p: [114, 590, 116, 589, 118, 593, 117, 596, 119, 599, 125, 601, 126, 605, 123, 610, 127, 611, 129, 614, 122, 617, 123, 623, 121, 626, 121, 629, 122, 630, 120, 633, 122, 635, 122, 636, 128, 640, 140, 640, 141, 642, 141, 645, 136, 646, 145, 653, 146, 658, 145, 661, 155, 663, 154, 665, 164, 671, 164, 672, 161, 674, 162, 675, 173, 681, 179, 680, 182, 682, 182, 685, 200, 684, 202, 685, 200, 685, 203, 688, 201, 690, 209, 690, 220, 685, 229, 684, 236, 680, 235, 679, 235, 675, 237, 674, 236, 671, 240, 668, 237, 665, 237, 663, 242, 658, 231, 657, 224, 659, 223, 656, 216, 654, 216, 653, 214, 653, 216, 651, 211, 648, 215, 645, 208, 639, 186, 632, 183, 630, 185, 630, 185, 629, 182, 628, 179, 629, 179, 627, 180, 626, 174, 625, 176, 622, 174, 619, 175, 617, 172, 617, 171, 616, 172, 607, 177, 605, 180, 606, 190, 598, 180, 594, 186, 593, 183, 591, 170, 587, 162, 586, 169, 585, 167, 584, 168, 582, 166, 578, 167, 575, 165, 573, 165, 571, 159, 562, 147, 561, 148, 560, 142, 558, 143, 555, 142, 554, 129, 554, 130, 557, 125, 563, 128, 563, 127, 564, 129, 565, 129, 566, 124, 569, 119, 577, 117, 577, 117, 580, 114, 581, 114, 583, 112, 584, 111, 590, 114, 590] }, { b: [308, -273, 321, -257], p: [319, -260, 320, -273, 311, -271, 308, -266, 311, -260, 314, -257, 319, -260] }, { b: [-581, 18, -540, 60], p: [-542, 54, -545, 50, -544, 45, -540, 36, -544, 25, -560, 25, -561, 23, -560, 19, -567, 20, -573, 34, -576, 34, -580, 40, -579, 49, -573, 50, -570, 60, -559, 57, -558, 60, -544, 59, -541, 58, -542, 54] }, { b: [241, 35, 353, 122], p: [340, 42, 335, 38, 330, 39, 321, 35, 318, 38, 312, 38, 308, 35, 296, 46, 292, 44, 281, 44, 274, 50, 271, 57, 265, 61, 264, 66, 253, 74, 249, 81, 242, 84, 241, 87, 245, 89, 250, 102, 259, 104, 266, 95, 279, 96, 280, 93, 288, 93, 300, 103, 308, 97, 312, 98, 324, 111, 321, 120, 332, 122, 331, 107, 339, 102, 341, 87, 340, 84, 333, 84, 330, 79, 339, 75, 347, 67, 353, 55, 340, 42] }, { b: [218, 87, 386, 222], p: [341, 95, 339, 95, 339, 102, 331, 107, 332, 122, 327, 122, 327, 120, 321, 120, 324, 111, 312, 98, 308, 97, 300, 103, 288, 93, 280, 93, 279, 96, 267, 95, 258, 104, 251, 103, 245, 89, 241, 87, 235, 88, 236, 98, 229, 109, 229, 113, 226, 116, 224, 127, 218, 128, 222, 133, 221, 138, 225, 142, 224, 146, 229, 152, 229, 155, 240, 157, 240, 200, 250, 200, 250, 220, 312, 220, 314, 222, 314, 220, 369, 220, 373, 211, 375, 188, 386, 180, 374, 171, 370, 171, 364, 151, 365, 143, 361, 128, 357, 126, 351, 118, 349, 109, 343, 107, 341, 95] }, { b: [797, 59, 819, 98], p: [800, 98, 807, 94, 819, 73, 816, 64, 807, 60, 801, 62, 799, 68, 797, 82, 798, 80, 801, 96, 804, 95, 800, 98] }, { b: [24, 393, 35, 400], p: [31, 398, 35, 397, 31, 393, 27, 395, 24, 396, 32, 400, 31, 398] }, { b: [38, 398, 43, 401], p: [43, 398, 39, 400, 39, 401, 42, 400, 43, 398] }, { b: [-92, 360, 33, 438], p: [-18, 434, -14, 432, -14, 430, -13, 431, 0, 427, 6, 427, 7, 428, 13, 427, 14, 424, 17, 425, 20, 424, 27, 423, 32, 424, 32, 419, 21, 413, 10, 411, 7, 408, 9, 407, 6, 406, -3, 395, -2, 391, 2, 388, -5, 383, -8, 378, -7, 376, -13, 376, -16, 374, -21, 368, -44, 367, -47, 365, -52, 364, -54, 361, -56, 360, -60, 362, -64, 366, -62, 369, -64, 368, -69, 373, -74, 372, -74, 377, -70, 382, -71, 382, -73, 385, -70, 391, -75, 397, -70, 398, -69, 400, -70, 402, -68, 403, -69, 410, -62, 415, -65, 417, -66, 419, -82, 418, -81, 420, -83, 421, -89, 419, -87, 424, -88, 426, -90, 426, -89, 428, -92, 430, -92, 432, -82, 434, -83, 436, -77, 438, -71, 436, -58, 436, -45, 434, -36, 435, -23, 433, -18, 434] }, { b: [-169, 280, -161, 286], p: [-163, 284, -167, 280, -169, 283, -161, 286, -163, 284] }, { b: [-145, 281, -138, 287], p: [-142, 282, -145, 281, -139, 287, -139, 283, -142, 282] }, { b: [-158, 277, -154, 282], p: [-154, 281, -154, 278, -158, 279, -154, 281] }, { b: [1262, 343, 1296, 386], p: [1266, 378, 1271, 383, 1280, 383, 1284, 386, 1294, 371, 1296, 359, 1292, 352, 1285, 351, 1284, 349, 1277, 350, 1277, 347, 1274, 348, 1273, 345, 1272, 348, 1265, 343, 1263, 347, 1266, 348, 1263, 352, 1268, 359, 1265, 367, 1262, 368, 1265, 370, 1270, 369, 1266, 378] }, { b: [1262, 332, 1269, 336], p: [1263, 332, 1262, 333, 1263, 335, 1269, 334, 1263, 332] }, { b: [164, -348, 329, -221], p: [294, -222, 313, -224, 320, -243, 319, -260, 312, -258, 308, -268, 313, -272, 317, -273, 320, -273, 320, -268, 329, -269, 324, -285, 313, -294, 303, -310, 279, -331, 266, -337, 258, -337, 256, -340, 226, -340, 200, -348, 188, -344, 188, -341, 185, -343, 184, -337, 179, -328, 183, -325, 182, -317, 164, -286, 169, -281, 174, -283, 174, -287, 192, -289, 200, -285, 200, -248, 208, -259, 207, -268, 217, -268, 226, -261, 231, -253, 247, -258, 254, -257, 259, -247, 268, -242, 271, -236, 282, -227, 294, -222] }, { b: [410, -17, 514, 120], p: [415, -17, 410, -9, 410, 28, 420, 41, 428, 43, 436, 49, 449, 49, 480, 80, 489, 95, 489, 113, 501, 115, 508, 120, 513, 118, 510, 104, 514, 104, 509, 103, 508, 94, 480, 45, 460, 25, 435, 6, 415, -17] }, { b: [427, 80, 489, 115], p: [489, 113, 489, 95, 480, 80, 470, 80, 440, 90, 434, 95, 427, 106, 432, 115, 444, 104, 458, 108, 466, 107, 474, 112, 489, 113] }, { b: [1572, -86, 1579, -80], p: [1578, -82, 1578, -86, 1576, -83, 1572, -83, 1575, -80, 1578, -82] }, { b: [1596, -99, 1608, -93], p: [1597, -93, 1604, -94, 1608, -99, 1599, -98, 1596, -95, 1597, -93] }, { b: [1565, -74, 1575, -66], p: [1575, -73, 1571, -73, 1565, -66, 1575, -73] }, { b: [1606, -96, 1614, -83], p: [1608, -83, 1614, -96, 1608, -90, 1606, -84, 1608, -83] }, { b: [1613, -108, 1624, -102], p: [1617, -104, 1624, -108, 1618, -107, 1613, -102, 1617, -104] }, { b: [169, 478, 225, 496], p: [225, 491, 221, 484, 217, 483, 215, 486, 205, 485, 203, 483, 199, 481, 196, 482, 188, 480, 187, 478, 176, 478, 171, 480, 169, 484, 171, 488, 178, 489, 186, 495, 192, 494, 194, 496, 198, 494, 198, 492, 201, 492, 204, 494, 209, 493, 214, 494, 225, 491] }, { b: [134, 454, 165, 469], p: [165, 465, 163, 465, 162, 464, 156, 462, 157, 459, 153, 457, 153, 455, 152, 454, 148, 455, 146, 457, 144, 455, 136, 455, 139, 456, 135, 460, 136, 462, 134, 463, 137, 465, 145, 464, 149, 466, 160, 467, 161, 469, 163, 469, 165, 465] }, { b: [-133, 69, -103, 100], p: [-103, 85, -115, 69, -125, 74, -125, 78, -129, 79, -133, 84, -129, 86, -132, 86, -131, 89, -133, 90, -124, 99, -113, 100, -107, 93, -105, 87, -107, 83, -103, 85] }, { b: [-130, 74, -125, 76], p: [-125, 74, -130, 76, -126, 76, -125, 74] }, { b: [188, 422, 230, 462], p: [227, 442, 224, 440, 224, 438, 226, 435, 230, 432, 229, 431, 225, 428, 225, 425, 224, 423, 216, 422, 218, 427, 214, 428, 208, 433, 203, 428, 192, 434, 193, 436, 195, 436, 192, 440, 196, 440, 191, 444, 193, 449, 190, 449, 191, 452, 194, 452, 190, 454, 191, 455, 188, 458, 195, 462, 202, 461, 208, 457, 208, 455, 215, 451, 214, 450, 215, 449, 214, 448, 221, 445, 226, 447, 227, 446, 225, 444, 227, 442] }, { b: [-175, 123, -114, 167], p: [-123, 148, -121, 136, -114, 129, -114, 124, -152, 127, -167, 124, -164, 126, -168, 126, -166, 132, -158, 132, -152, 136, -142, 132, -138, 134, -151, 138, -155, 136, -166, 136, -168, 139, -166, 140, -175, 148, -168, 153, -162, 165, -150, 167, -135, 161, -123, 148] }, { b: [418, 166, 422, 170], p: [420, 167, 422, 166, 418, 168, 419, 170, 420, 167] }, { b: [346, 164, 556, 321], p: [520, 190, 490, 186, 482, 182, 471, 169, 467, 173, 434, 175, 432, 174, 432, 167, 428, 164, 408, 198, 397, 204, 393, 210, 390, 219, 391, 226, 385, 237, 375, 243, 372, 253, 352, 280, 346, 281, 350, 294, 361, 292, 368, 299, 375, 300, 380, 305, 370, 315, 391, 321, 404, 319, 421, 311, 447, 292, 474, 290, 477, 285, 484, 285, 488, 277, 502, 267, 500, 261, 506, 251, 509, 246, 514, 246, 513, 243, 526, 229, 552, 227, 556, 220, 550, 200, 520, 190] }, { b: [-1728, -138, -1722, -135], p: [-1723, -135, -1722, -138, -1728, -135, -1723, -135] }, { b: [289, -28, 309, -11], p: [296, -14, 299, -15, 305, -11, 308, -16, 308, -23, 299, -23, 297, -28, 289, -27, 291, -18, 296, -14] }, { b: [1060, 782, 1067, 783], p: [1063, 782, 1060, 782, 1067, 783, 1063, 782] }, { b: [863, 748, 871, 750], p: [867, 750, 871, 749, 863, 749, 867, 750] }, { b: [-1800, 412, 1799, 777], p: [1307, 423, 1304, 427, 1311, 429, 1313, 434, 1310, 448, 1319, 453, 1331, 451, 1339, 462, 1342, 473, 1348, 477, 1347, 483, 1331, 481, 1325, 477, 1310, 477, 1306, 489, 1295, 494, 1276, 498, 1276, 502, 1260, 527, 1257, 530, 1236, 535, 1210, 533, 1201, 528, 1207, 526, 1207, 520, 1201, 516, 1192, 504, 1193, 501, 1179, 495, 1143, 503, 1128, 495, 1107, 491, 1086, 493, 1080, 497, 1079, 499, 1067, 503, 1054, 505, 1033, 502, 1023, 506, 1021, 514, 989, 521, 978, 511, 983, 505, 982, 502, 974, 497, 946, 500, 943, 506, 924, 509, 901, 501, 891, 495, 882, 495, 874, 491, 866, 496, 867, 498, 862, 495, 852, 496, 850, 501, 843, 502, 839, 508, 834, 510, 815, 507, 807, 513, 800, 508, 779, 533, 765, 540, 768, 544, 754, 541, 744, 535, 734, 534, 733, 537, 737, 540, 726, 541, 724, 539, 722, 543, 711, 542, 712, 546, 707, 553, 702, 552, 690, 554, 682, 550, 655, 546, 651, 543, 612, 540, 610, 536, 615, 535, 612, 533, 621, 530, 610, 530, 608, 527, 610, 523, 600, 519, 616, 513, 614, 509, 609, 507, 601, 508, 595, 505, 578, 511, 574, 509, 565, 510, 557, 506, 546, 510, 546, 505, 533, 515, 522, 517, 513, 515, 508, 517, 486, 506, 488, 499, 483, 499, 474, 504, 469, 497, 468, 494, 470, 492, 467, 484, 471, 482, 473, 477, 482, 477, 490, 468, 485, 466, 492, 463, 487, 461, 487, 459, 475, 457, 471, 448, 467, 446, 473, 441, 475, 436, 476, 439, 475, 430, 486, 418, 479, 412, 475, 412, 467, 418, 456, 422, 457, 425, 449, 428, 438, 426, 428, 432, 406, 435, 400, 434, 387, 443, 367, 451, 369, 453, 368, 454, 376, 454, 379, 460, 385, 461, 378, 466, 385, 467, 384, 468, 393, 470, 392, 473, 382, 471, 382, 473, 388, 478, 398, 479, 400, 483, 396, 486, 400, 488, 397, 490, 401, 493, 401, 496, 383, 501, 380, 499, 374, 504, 366, 502, 356, 504, 353, 510, 342, 513, 341, 517, 344, 518, 337, 523, 318, 521, 313, 530, 314, 532, 321, 531, 327, 534, 318, 538, 318, 540, 308, 548, 309, 556, 283, 561, 279, 568, 276, 568, 278, 573, 274, 575, 278, 579, 274, 588, 282, 594, 281, 598, 302, 600, 286, 604, 285, 607, 278, 605, 312, 625, 315, 629, 300, 637, 305, 641, 300, 645, 301, 647, 296, 650, 298, 651, 296, 652, 297, 656, 301, 658, 291, 669, 300, 677, 287, 682, 285, 685, 288, 688, 284, 689, 302, 696, 309, 695, 309, 698, 315, 697, 320, 700, 330, 697, 321, 696, 324, 695, 335, 694, 331, 691, 337, 693, 359, 692, 410, 677, 414, 672, 412, 668, 401, 663, 387, 661, 345, 666, 329, 671, 319, 672, 337, 664, 334, 663, 347, 660, 344, 654, 350, 644, 374, 638, 381, 641, 380, 643, 372, 644, 366, 648, 369, 652, 398, 646, 404, 648, 398, 653, 398, 656, 422, 665, 432, 664, 441, 660, 444, 669, 438, 673, 442, 683, 433, 687, 459, 685, 467, 678, 455, 678, 449, 674, 465, 668, 477, 670, 479, 676, 488, 677, 488, 679, 520, 685, 524, 684, 527, 685, 523, 686, 538, 690, 545, 690, 538, 689, 539, 684, 533, 683, 549, 682, 554, 686, 571, 686, 591, 690, 594, 687, 591, 684, 597, 684, 599, 687, 609, 690, 602, 696, 609, 698, 642, 695, 685, 683, 691, 690, 685, 690, 676, 696, 669, 696, 673, 707, 667, 708, 668, 711, 666, 711, 683, 717, 694, 730, 715, 729, 728, 727, 726, 720, 719, 715, 727, 710, 725, 703, 726, 690, 736, 685, 731, 682, 731, 678, 718, 670, 714, 670, 715, 667, 707, 665, 704, 666, 707, 667, 690, 668, 700, 664, 721, 663, 738, 670, 748, 678, 744, 684, 746, 688, 751, 689, 765, 690, 772, 685, 772, 678, 789, 676, 776, 678, 777, 682, 780, 683, 777, 689, 760, 692, 738, 692, 739, 694, 736, 698, 743, 706, 731, 714, 737, 718, 750, 721, 751, 724, 748, 728, 756, 726, 757, 723, 753, 720, 755, 717, 753, 714, 757, 713, 790, 709, 764, 716, 760, 719, 782, 719, 774, 721, 785, 724, 794, 724, 817, 717, 831, 717, 830, 715, 823, 713, 822, 706, 822, 704, 826, 709, 830, 709, 827, 702, 831, 701, 837, 705, 832, 711, 835, 717, 808, 725, 807, 727, 808, 729, 804, 732, 806, 736, 869, 739, 858, 734, 867, 731, 859, 734, 876, 738, 860, 743, 872, 744, 858, 746, 875, 750, 870, 752, 942, 760, 929, 760, 933, 761, 956, 761, 961, 761, 957, 759, 965, 759, 987, 762, 998, 760, 995, 758, 998, 761, 988, 765, 1016, 764, 1009, 766, 1011, 767, 1009, 769, 1040, 777, 1061, 774, 1042, 771, 1074, 769, 1064, 765, 1111, 767, 1126, 764, 1127, 761, 1133, 763, 1136, 759, 1139, 759, 1136, 756, 1125, 758, 1137, 755, 1129, 750, 1073, 736, 1051, 728, 1109, 737, 1097, 738, 1103, 740, 1115, 740, 1112, 740, 1121, 737, 1130, 739, 1134, 736, 1132, 735, 1135, 733, 1132, 728, 1137, 726, 1132, 728, 1139, 733, 1135, 735, 1141, 736, 1185, 736, 1189, 735, 1185, 735, 1184, 732, 1197, 730, 1225, 729, 1236, 732, 1233, 734, 1234, 736, 1245, 738, 1266, 733, 1277, 735, 1291, 731, 1286, 729, 1293, 727, 1284, 725, 1293, 724, 1293, 721, 1277, 724, 1289, 718, 1292, 719, 1295, 717, 1288, 717, 1298, 711, 1310, 707, 1320, 712, 1327, 719, 1337, 714, 1361, 716, 1379, 711, 1383, 713, 1379, 714, 1382, 716, 1400, 715, 1397, 719, 1394, 720, 1402, 722, 1392, 722, 1391, 723, 1411, 726, 1407, 728, 1408, 729, 1463, 724, 1443, 722, 1468, 723, 1461, 719, 1462, 721, 1458, 722, 1458, 719, 1451, 719, 1452, 717, 1473, 723, 1495, 722, 1500, 719, 1489, 717, 1507, 715, 1501, 712, 1516, 713, 1521, 710, 1518, 710, 1525, 708, 1559, 711, 1587, 709, 1599, 705, 1598, 698, 1609, 696, 1613, 689, 1609, 685, 1616, 689, 1615, 694, 1632, 697, 1669, 695, 1679, 697, 1683, 693, 1693, 691, 1696, 688, 1705, 688, 1710, 691, 1706, 696, 1702, 696, 1705, 701, 1733, 698, 1759, 699, 1799, 690, -1800, 690, -1789, 688, -1781, 683, -1778, 683, -1784, 686, -1753, 677, -1754, 674, -1748, 673, -1749, 666, -1744, 663, -1741, 665, -1741, 662, -1738, 664, -1742, 666, -1741, 669, -1745, 671, -1732, 671, -1733, 668, -1725, 670, -1730, 671, -1718, 669, -1706, 662, -1697, 661, -1704, 659, -1707, 656, -1714, 658, -1712, 655, -1728, 657, -1722, 655, -1727, 652, -1722, 650, -1731, 648, -1724, 644, -1729, 645, -1732, 643, -1733, 645, -1737, 644, -1754, 648, -1761, 655, -1784, 655, -1789, 660, -1785, 664, -1797, 662, -1798, 659, -1794, 655, -1800, 651, 1798, 650, 1785, 646, 1769, 651, 1763, 650, 1772, 649, 1761, 650, 1745, 647, 1761, 649, 1763, 647, 1761, 646, 1774, 648, 1777, 643, 1782, 644, 1787, 638, 1785, 636, 1793, 632, 1796, 628, 1791, 623, 1770, 628, 1772, 626, 1729, 615, 1724, 611, 1706, 604, 1704, 600, 1692, 606, 1685, 606, 1672, 604, 1663, 599, 1664, 605, 1651, 601, 1650, 598, 1644, 601, 1635, 599, 1633, 593, 1620, 581, 1624, 577, 1627, 579, 1632, 578, 1628, 572, 1628, 568, 1633, 567, 1633, 562, 1628, 561, 1626, 562, 1630, 565, 1627, 565, 1621, 561, 1617, 555, 1621, 548, 1601, 542, 1598, 538, 1600, 531, 1585, 530, 1585, 524, 1581, 518, 1567, 510, 1556, 552, 1560, 568, 1568, 573, 1569, 578, 1583, 580, 1621, 605, 1637, 609, 1636, 610, 1640, 613, 1638, 615, 1642, 623, 1654, 625, 1644, 627, 1633, 626, 1631, 616, 1624, 617, 1602, 606, 1604, 610, 1598, 610, 1603, 619, 1571, 617, 1543, 598, 1541, 595, 1550, 595, 1552, 592, 1534, 592, 1528, 589, 1513, 589, 1511, 591, 1523, 592, 1496, 598, 1488, 595, 1490, 594, 1487, 593, 1465, 595, 1460, 592, 1456, 594, 1439, 594, 1423, 592, 1408, 583, 1404, 578, 1387, 570, 1377, 561, 1352, 548, 1359, 546, 1368, 546, 1368, 538, 1372, 538, 1371, 542, 1377, 543, 1373, 541, 1378, 539, 1373, 535, 1380, 536, 1385, 540, 1383, 535, 1385, 535, 1387, 543, 1397, 543, 1414, 533, 1412, 530, 1408, 531, 1413, 528, 1411, 524, 1415, 522, 1405, 508, 1406, 501, 1401, 484, 1351, 435, 1332, 427, 1323, 429, 1323, 433, 1319, 431, 1319, 433, 1312, 426, 1307, 427, 1307, 423] }, { b: [449, 804, 487, 809], p: [474, 809, 487, 806, 477, 808, 461, 804, 449, 806, 474, 809] }, { b: [466, 801, 517, 809], p: [503, 809, 517, 807, 489, 804, 487, 803, 490, 802, 484, 801, 466, 803, 491, 805, 492, 808, 503, 809] }, { b: [538, 733, 689, 770], p: [678, 762, 614, 753, 597, 746, 585, 745, 586, 742, 578, 740, 578, 738, 573, 738, 575, 737, 566, 733, 543, 734, 538, 738, 553, 744, 561, 745, 556, 746, 565, 750, 558, 751, 576, 753, 589, 759, 609, 761, 612, 763, 645, 764, 675, 770, 689, 767, 678, 762] }, { b: [514, 706, 576, 734], p: [553, 733, 564, 732, 561, 728, 554, 725, 555, 722, 553, 719, 565, 711, 576, 707, 563, 707, 564, 706, 537, 708, 534, 709, 542, 711, 534, 713, 534, 715, 518, 715, 514, 718, 516, 721, 526, 723, 529, 727, 526, 728, 534, 729, 532, 732, 553, 733] }, { b: [915, 800, 979, 813], p: [965, 811, 979, 807, 971, 806, 974, 803, 972, 802, 939, 800, 915, 804, 928, 806, 933, 808, 926, 808, 934, 810, 952, 813, 965, 811] }, { b: [931, 788, 1001, 802], p: [977, 802, 980, 800, 977, 798, 986, 801, 999, 798, 997, 793, 990, 793, 999, 790, 976, 788, 931, 795, 950, 801, 977, 802] }, { b: [993, 780, 1053, 794], p: [1029, 793, 1024, 788, 1038, 791, 1053, 786, 1047, 783, 993, 780, 1004, 788, 1010, 788, 1011, 791, 1016, 793, 1031, 793, 1029, 793] }, { b: [1369, 747, 1454, 762], p: [1401, 758, 1408, 756, 1410, 760, 1415, 761, 1454, 755, 1440, 750, 1428, 753, 1427, 754, 1429, 757, 1423, 757, 1421, 757, 1422, 754, 1431, 750, 1397, 750, 1391, 747, 1381, 748, 1369, 753, 1373, 753, 1373, 757, 1377, 758, 1376, 760, 1382, 761, 1389, 762, 1401, 758] }, { b: [1461, 748, 1508, 756], p: [1468, 754, 1508, 752, 1506, 749, 1491, 748, 1461, 752, 1464, 756, 1468, 754] }, { b: [1417, 459, 1447, 544], p: [1428, 544, 1433, 530, 1432, 519, 1447, 486, 1441, 492, 1431, 492, 1426, 477, 1436, 464, 1434, 460, 1433, 466, 1426, 467, 1421, 459, 1418, 465, 1422, 480, 1419, 487, 1421, 496, 1422, 512, 1417, 517, 1417, 523, 1418, 533, 1425, 534, 1427, 539, 1423, 543, 1428, 544] }, { b: [-1800, 708, 1799, 716], p: [-1800, 715, -1784, 715, -1775, 712, -1794, 709, -1800, 710, 1799, 710, 1788, 708, 1787, 711, 1799, 715, -1800, 715] }, { b: [522, 710, 532, 714], p: [529, 714, 532, 712, 531, 710, 522, 713, 529, 714] }, { b: [1611, 689, 1616, 696], p: [1615, 689, 1611, 694, 1615, 696, 1615, 689] }, { b: [1484, 766, 1494, 768], p: [1492, 767, 1484, 766, 1494, 768, 1492, 767] }, { b: [1120, 765, 1127, 766], p: [1125, 766, 1127, 765, 1120, 766, 1125, 766] }, { b: [953, 770, 966, 772], p: [963, 770, 953, 770, 966, 772, 963, 770] }, { b: [891, 772, 897, 773], p: [895, 772, 891, 772, 897, 773, 895, 772] }, { b: [741, 729, 750, 731], p: [747, 729, 741, 730, 750, 731, 747, 729] }, { b: [753, 734, 761, 736], p: [755, 735, 753, 734, 761, 735, 755, 735] }, { b: [695, 665, 701, 668], p: [700, 665, 695, 667, 701, 667, 700, 665] }, { b: [496, 801, 503, 802], p: [501, 801, 496, 802, 503, 802, 501, 801] }, { b: [504, 810, 509, 812], p: [508, 810, 504, 811, 509, 811, 508, 810] }, { b: [589, 799, 599, 801], p: [597, 800, 589, 800, 599, 800, 597, 800] }, { b: [572, 808, 589, 811], p: [586, 810, 589, 808, 572, 810, 586, 810] }, { b: [483, 687, 503, 695], p: [503, 692, 489, 687, 483, 690, 484, 693, 490, 695, 503, 692] }, { b: [625, 807, 654, 812], p: [634, 807, 625, 808, 646, 812, 654, 809, 634, 807] }, { b: [570, 801, 593, 805], p: [580, 801, 573, 802, 570, 805, 593, 803, 580, 801] }, { b: [593, 804, 622, 809], p: [622, 808, 621, 806, 611, 804, 593, 806, 597, 808, 622, 808] }, { b: [601, 809, 616, 811], p: [611, 810, 601, 810, 616, 811, 611, 810] }, { b: [522, 802, 539, 804], p: [535, 802, 522, 803, 539, 803, 535, 802] }, { b: [557, 801, 571, 804], p: [571, 804, 570, 801, 557, 801, 560, 803, 571, 804] }, { b: [555, 811, 586, 816], p: [578, 815, 586, 814, 575, 811, 555, 813, 578, 815] }, { b: [540, 806, 577, 811], p: [547, 811, 577, 808, 559, 806, 541, 808, 547, 811] }, { b: [579, 817, 594, 819], p: [583, 817, 579, 817, 594, 818, 583, 817] }, { b: [911, 797, 938, 801], p: [927, 797, 911, 800, 938, 799, 927, 797] }, { b: [1401, 739, 1411, 743], p: [1410, 740, 1404, 739, 1401, 742, 1409, 743, 1410, 740] }, { b: [1397, 732, 1435, 739], p: [1422, 739, 1433, 736, 1435, 732, 1397, 734, 1411, 739, 1422, 739] }, { b: [1355, 754, 1362, 758], p: [1359, 754, 1355, 754, 1357, 758, 1362, 756, 1359, 754] }, { b: [1372, 547, 1382, 552], p: [1379, 551, 1382, 550, 1377, 547, 1372, 548, 1376, 552, 1379, 551] }, { b: [1678, 696, 1694, 700], p: [1692, 696, 1678, 698, 1684, 700, 1694, 699, 1692, 696] }, { b: [1634, 585, 1647, 592], p: [1636, 586, 1634, 585, 1638, 590, 1646, 592, 1646, 589, 1636, 586] }, { b: [1658, 547, 1667, 554], p: [1667, 548, 1658, 553, 1663, 553, 1667, 548] }, { b: [1552, 500, 1561, 508], p: [1559, 503, 1554, 500, 1552, 503, 1561, 508, 1559, 503] }, { b: [1517, 468, 1523, 471], p: [1520, 469, 1517, 469, 1523, 471, 1520, 469] }, { b: [1494, 456, 1506, 462], p: [1497, 456, 1494, 456, 1506, 462, 1497, 456] }, { b: [1469, 444, 1488, 455], p: [1486, 453, 1469, 444, 1479, 454, 1488, 455, 1486, 453] }, { b: [1454, 437, 1466, 445], p: [1462, 445, 1466, 444, 1454, 437, 1462, 445] }, { b: [1115, 741, 1134, 745], p: [1134, 744, 1128, 741, 1115, 744, 1121, 745, 1134, 744] }, { b: [761, 795, 776, 797], p: [763, 797, 776, 795, 761, 796, 763, 797] }, { b: [790, 808, 804, 810], p: [800, 808, 790, 808, 804, 809, 800, 808] }, { b: [699, 730, 716, 735], p: [707, 731, 699, 731, 704, 735, 716, 732, 707, 731] }, { b: [769, 723, 784, 726], p: [776, 723, 769, 723, 776, 726, 784, 725, 776, 723] }, { b: [786, 727, 795, 731], p: [795, 727, 786, 729, 792, 731, 795, 729, 795, 727] }, { b: [585, 697, 605, 705], p: [605, 699, 604, 697, 596, 697, 585, 703, 590, 705, 605, 699] }, { b: [196, 543, 228, 553], p: [210, 553, 206, 550, 212, 549, 212, 553, 214, 553, 221, 551, 226, 551, 228, 549, 227, 546, 228, 544, 196, 545, 199, 546, 200, 549, 205, 550, 210, 553] }, { b: [325, 444, 366, 462], p: [336, 461, 347, 460, 355, 453, 366, 454, 364, 451, 355, 451, 338, 444, 334, 446, 336, 451, 325, 454, 337, 459, 336, 461] }, { b: [202, 437, 297, 483], p: [282, 455, 288, 452, 294, 454, 297, 453, 296, 448, 290, 448, 291, 450, 289, 449, 286, 437, 271, 442, 262, 440, 255, 437, 229, 438, 229, 439, 230, 441, 225, 444, 227, 446, 225, 447, 221, 445, 214, 448, 215, 449, 214, 450, 215, 451, 208, 455, 208, 457, 202, 461, 211, 463, 220, 475, 231, 481, 246, 479, 249, 477, 262, 480, 263, 482, 267, 483, 270, 482, 276, 473, 281, 470, 282, 466, 281, 456, 282, 455] }, { b: [508, 246, 516, 262], p: [513, 246, 509, 247, 508, 254, 513, 262, 515, 259, 516, 251, 513, 246] }, { b: [-172, 326, -167, 329], p: [-172, 329, -167, 328, -170, 327, -172, 329] }, { b: [-95, 370, -62, 421], p: [-88, 419, -83, 421, -81, 420, -82, 418, -66, 419, -65, 417, -62, 415, -69, 410, -68, 403, -70, 402, -69, 400, -70, 398, -75, 397, -70, 391, -73, 385, -71, 382, -70, 382, -74, 377, -74, 372, -78, 370, -86, 371, -90, 370, -88, 374, -89, 384, -87, 384, -88, 385, -92, 384, -93, 387, -90, 387, -88, 391, -91, 387, -95, 387, -94, 393, -88, 401, -87, 408, -88, 417, -89, 418, -88, 419] }, { b: [-258, 377, -252, 379], p: [-256, 378, -252, 378, -258, 379, -256, 378] }, { b: [141, 490, 241, 548], p: [236, 515, 241, 509, 240, 508, 241, 505, 234, 502, 226, 495, 228, 490, 216, 494, 204, 494, 201, 492, 198, 492, 198, 494, 194, 496, 190, 494, 186, 499, 176, 501, 177, 503, 174, 503, 169, 504, 170, 502, 166, 501, 162, 504, 164, 506, 163, 507, 160, 506, 150, 510, 150, 509, 148, 509, 150, 513, 146, 518, 148, 521, 146, 524, 146, 525, 141, 529, 144, 532, 143, 537, 146, 536, 146, 538, 142, 539, 162, 543, 166, 546, 181, 548, 188, 547, 184, 547, 187, 544, 190, 543, 196, 545, 229, 544, 235, 541, 239, 530, 239, 527, 232, 523, 237, 520, 236, 515] }, { b: [1198, 126, 1241, 186], p: [1211, 186, 1218, 183, 1223, 185, 1222, 177, 1225, 171, 1221, 162, 1216, 159, 1214, 153, 1218, 142, 1222, 139, 1222, 141, 1226, 143, 1231, 137, 1233, 141, 1238, 138, 1235, 136, 1238, 131, 1241, 130, 1241, 126, 1239, 129, 1233, 130, 1226, 139, 1226, 132, 1218, 139, 1213, 136, 1206, 138, 1209, 146, 1206, 149, 1204, 145, 1201, 149, 1198, 163, 1204, 161, 1206, 185, 1211, 186] }, { b: [1172, 84, 1197, 113], p: [1173, 84, 1173, 87, 1192, 105, 1196, 113, 1197, 105, 1173, 84] }, { b: [1219, 104, 1232, 119], p: [1225, 116, 1232, 115, 1231, 113, 1228, 108, 1220, 104, 1221, 116, 1219, 119, 1225, 116] }, { b: [1224, 91, 1236, 110], p: [1231, 91, 1224, 98, 1229, 101, 1230, 109, 1233, 110, 1236, 108, 1232, 99, 1233, 93, 1231, 91] }, { b: [1243, 100, 1253, 115], p: [1246, 113, 1250, 112, 1253, 103, 1250, 104, 1250, 100, 1248, 102, 1248, 108, 1244, 109, 1243, 115, 1246, 113] }, { b: [1243, 111, 1257, 126], p: [1252, 125, 1255, 122, 1257, 111, 1250, 113, 1250, 118, 1244, 122, 1243, 126, 1252, 125] }, { b: [1203, 122, 1215, 135], p: [1207, 135, 1215, 131, 1215, 126, 1212, 122, 1203, 134, 1207, 135] }, { b: [1219, 56, 1266, 98], p: [1260, 93, 1263, 90, 1261, 86, 1265, 82, 1266, 72, 1262, 69, 1262, 63, 1257, 73, 1254, 67, 1257, 60, 1253, 56, 1252, 61, 1249, 59, 1241, 64, 1240, 70, 1242, 74, 1237, 78, 1234, 74, 1226, 78, 1221, 69, 1219, 71, 1222, 79, 1229, 82, 1234, 87, 1239, 84, 1238, 80, 1244, 86, 1247, 86, 1249, 90, 1255, 90, 1255, 98, 1260, 93] }, { b: [1233, 94, 1241, 113], p: [1234, 94, 1234, 100, 1240, 113, 1240, 104, 1234, 94] }, { b: [1209, 59, 1214, 61], p: [1212, 61, 1214, 59, 1209, 60, 1212, 61] }, { b: [1199, 120, 1203, 123], p: [1201, 122, 1203, 120, 1200, 120, 1199, 123, 1201, 122] }, { b: [1238, 96, 1246, 102], p: [1246, 98, 1241, 96, 1238, 98, 1243, 102, 1246, 98] }, { b: [1218, 64, 1223, 67], p: [1221, 64, 1218, 67, 1223, 66, 1221, 64] }, { b: [1255, 99, 1257, 104], p: [1257, 99, 1255, 101, 1257, 104, 1257, 99] }, { b: [1219, 121, 1221, 127], p: [1221, 124, 1220, 121, 1221, 127, 1221, 124] }, { b: [1232, 118, 1241, 126], p: [1237, 123, 1240, 118, 1235, 122, 1232, 119, 1232, 126, 1237, 123] }, { b: [1240, 135, 1244, 141], p: [1244, 136, 1240, 137, 1242, 141, 1244, 136] }, { b: [-813, -183, -687, 0], p: [-700, -42, -708, -42, -729, -51, -732, -61, -731, -65, -738, -69, -737, -73, -740, -76, -730, -90, -732, -94, -724, -95, -722, -100, -712, -100, -705, -94, -706, -110, -696, -110, -687, -125, -691, -137, -689, -142, -694, -148, -692, -152, -694, -156, -692, -161, -688, -163, -696, -172, -695, -175, -699, -177, -699, -182, -704, -183, -715, -173, -751, -154, -759, -146, -764, -139, -762, -134, -776, -113, -788, -86, -800, -68, -811, -61, -809, -56, -813, -47, -812, -42, -803, -34, -802, -39, -805, -40, -805, -44, -796, -45, -793, -49, -790, -50, -783, -34, -767, -26, -756, -15, -753, -6, -756, -1, -752, 0, -737, -12, -729, -24, -710, -22, -701, -27, -707, -38, -703, -38, -700, -42] }, { b: [-626, -276, -542, -193], p: [-582, -202, -578, -210, -580, -221, -569, -223, -564, -221, -558, -223, -554, -240, -546, -238, -542, -240, -548, -265, -557, -274, -562, -273, -564, -276, -586, -273, -576, -253, -599, -241, -610, -238, -626, -222, -623, -206, -618, -196, -591, -193, -582, -198, -582, -202] }, { b: [1507, -48, 1531, -26], p: [1530, -48, 1523, -36, 1507, -27, 1508, -26, 1530, -41, 1530, -48] }, { b: [1483, -63, 1524, -42], p: [1519, -43, 1524, -43, 1524, -48, 1520, -51, 1521, -55, 1515, -56, 1505, -63, 1497, -63, 1483, -57, 1484, -55, 1498, -55, 1501, -50, 1502, -55, 1507, -55, 1517, -49, 1516, -42, 1519, -43] }, { b: [1409, -107, 1509, -26], p: [1410, -91, 1410, -26, 1445, -38, 1458, -48, 1457, -54, 1476, -61, 1478, -67, 1470, -68, 1472, -74, 1481, -81, 1486, -91, 1492, -90, 1493, -95, 1500, -97, 1498, -98, 1499, -100, 1509, -102, 1504, -103, 1506, -105, 1503, -107, 1498, -104, 1478, -101, 1460, -81, 1445, -76, 1441, -78, 1437, -75, 1439, -79, 1435, -80, 1436, -82, 1422, -82, 1431, -85, 1434, -90, 1426, -93, 1410, -91] }, { b: [1508, -102, 1513, -97], p: [1511, -100, 1513, -100, 1512, -102, 1508, -97, 1511, -100] }, { b: [1465, -22, 1474, -19], p: [1471, -20, 1474, -21, 1465, -22, 1467, -20, 1471, -20] }, { b: [1500, -27, 1505, -24], p: [1504, -27, 1500, -25, 1502, -24, 1504, -27] }, { b: [1504, -97, 1509, -93], p: [1505, -93, 1509, -97, 1504, -96, 1505, -93] }, { b: [1532, -116, 1538, -113], p: [1535, -115, 1538, -116, 1532, -113, 1535, -115] }, { b: [1547, -69, 1560, -54], p: [1560, -67, 1557, -69, 1553, -67, 1548, -59, 1547, -54, 1560, -67] }, { b: [-830, 72, -772, 96], p: [-774, 87, -772, 80, -775, 76, -778, 77, -779, 72, -784, 81, -781, 84, -778, 81, -781, 85, -784, 84, -791, 90, -795, 90, -805, 82, -800, 75, -807, 72, -809, 73, -811, 79, -813, 76, -817, 81, -827, 83, -829, 81, -830, 83, -827, 89, -829, 91, -828, 96, -824, 94, -821, 89, -818, 90, -819, 91, -814, 88, -796, 96, -791, 95, -781, 92, -774, 87] }, { b: [608, 238, 770, 370], p: [768, 357, 770, 351, 766, 347, 757, 345, 740, 347, 739, 341, 743, 339, 740, 337, 742, 335, 740, 332, 747, 328, 747, 325, 753, 323, 746, 318, 746, 310, 738, 301, 734, 299, 729, 291, 723, 288, 719, 280, 708, 277, 704, 280, 695, 271, 695, 267, 701, 265, 701, 259, 706, 257, 710, 244, 698, 242, 688, 243, 687, 240, 681, 238, 675, 239, 672, 248, 667, 249, 667, 252, 663, 256, 661, 255, 665, 254, 647, 252, 641, 254, 616, 252, 618, 262, 632, 267, 633, 272, 628, 273, 628, 282, 619, 285, 608, 299, 625, 294, 641, 294, 662, 299, 663, 308, 668, 313, 675, 312, 682, 318, 689, 316, 693, 319, 695, 330, 703, 334, 699, 340, 711, 340, 710, 345, 716, 352, 712, 360, 722, 367, 751, 370, 759, 366, 761, 358, 766, 359, 768, 357] }, { b: [520, 166, 598, 250], p: [531, 166, 520, 190, 550, 200, 556, 220, 552, 230, 555, 239, 560, 241, 558, 242, 558, 249, 560, 250, 561, 247, 564, 250, 571, 240, 588, 235, 594, 227, 598, 225, 598, 222, 585, 204, 582, 206, 579, 202, 578, 190, 568, 188, 564, 180, 555, 178, 551, 170, 531, 166] }, { b: [561, 256, 564, 264], p: [563, 257, 561, 261, 564, 264, 563, 257] }, { b: [49, 580, 310, 711], p: [206, 690, 201, 690, 203, 688, 200, 685, 202, 685, 200, 684, 183, 686, 182, 685, 182, 682, 179, 680, 173, 681, 168, 679, 166, 676, 161, 674, 164, 672, 164, 671, 154, 665, 155, 663, 145, 661, 146, 658, 145, 653, 136, 646, 141, 645, 141, 641, 128, 640, 122, 636, 122, 635, 120, 633, 122, 630, 121, 629, 121, 626, 123, 623, 122, 617, 129, 614, 127, 611, 123, 610, 126, 605, 125, 601, 119, 599, 117, 596, 118, 593, 116, 589, 115, 589, 114, 591, 108, 592, 106, 594, 106, 598, 106, 596, 104, 595, 104, 593, 102, 590, 98, 590, 96, 591, 97, 590, 82, 581, 70, 580, 69, 582, 66, 581, 67, 583, 61, 584, 55, 587, 56, 590, 61, 589, 64, 590, 61, 590, 59, 591, 60, 593, 64, 596, 52, 592, 53, 596, 62, 598, 57, 599, 63, 604, 66, 604, 65, 602, 67, 604, 70, 605, 62, 603, 51, 596, 52, 601, 57, 601, 53, 602, 51, 604, 56, 607, 51, 606, 50, 610, 68, 611, 70, 610, 70, 611, 76, 612, 73, 613, 74, 614, 72, 612, 66, 613, 64, 611, 51, 612, 50, 614, 53, 615, 49, 617, 49, 619, 60, 618, 67, 619, 53, 619, 51, 620, 51, 622, 57, 624, 67, 625, 61, 624, 64, 626, 75, 625, 77, 626, 75, 627, 81, 627, 67, 627, 69, 629, 76, 631, 81, 631, 86, 628, 82, 632, 86, 633, 84, 635, 87, 636, 91, 636, 92, 635, 97, 636, 100, 634, 108, 635, 107, 636, 114, 638, 112, 639, 115, 640, 111, 640, 109, 639, 110, 638, 109, 638, 101, 635, 96, 637, 106, 644, 116, 648, 113, 648, 115, 650, 122, 652, 125, 651, 129, 653, 124, 652, 121, 653, 123, 656, 127, 659, 130, 660, 128, 661, 140, 663, 131, 662, 131, 664, 132, 666, 140, 668, 137, 669, 141, 671, 154, 672, 144, 673, 150, 676, 156, 673, 157, 675, 152, 676, 153, 678, 148, 677, 148, 678, 151, 680, 156, 679, 153, 680, 160, 682, 163, 679, 163, 680, 164, 681, 162, 683, 176, 684, 165, 685, 174, 688, 177, 691, 181, 692, 181, 693, 183, 695, 189, 693, 186, 695, 197, 698, 196, 694, 200, 698, 203, 699, 203, 696, 201, 693, 205, 695, 207, 695, 205, 697, 206, 699, 212, 699, 214, 700, 220, 698, 218, 701, 214, 702, 227, 704, 234, 700, 234, 702, 244, 707, 243, 708, 247, 710, 258, 709, 252, 705, 250, 702, 250, 701, 265, 709, 267, 709, 266, 707, 266, 704, 270, 705, 272, 707, 275, 708, 272, 709, 276, 711, 284, 710, 283, 708, 279, 707, 283, 707, 282, 702, 288, 709, 297, 706, 301, 707, 302, 705, 310, 703, 303, 701, 288, 701, 296, 700, 297, 697, 301, 697, 302, 699, 304, 697, 309, 698, 309, 697, 308, 695, 302, 696, 301, 694, 294, 693, 290, 690, 288, 692, 293, 695, 291, 697, 277, 701, 265, 699, 261, 697, 258, 693, 257, 690, 249, 686, 240, 688, 233, 686, 224, 687, 216, 693, 211, 692, 211, 690, 206, 690] }, { b: [83, 637, 88, 638], p: [85, 637, 83, 637, 88, 638, 85, 637] }, { b: [220, 705, 234, 708], p: [234, 708, 228, 705, 224, 705, 220, 707, 234, 708] }, { b: [253, 710, 261, 711], p: [256, 711, 261, 710, 253, 710, 256, 711] }, { b: [229, 703, 236, 706], p: [236, 706, 233, 703, 229, 704, 236, 706] }, { b: [132, 680, 141, 683], p: [139, 683, 141, 682, 132, 680, 133, 682, 139, 683] }, { b: [144, 686, 154, 690], p: [152, 689, 154, 688, 152, 686, 144, 687, 150, 689, 150, 690, 152, 689] }, { b: [196, 701, 201, 703], p: [198, 702, 201, 701, 198, 701, 196, 703, 198, 702] }, { b: [181, 695, 196, 702], p: [193, 701, 196, 700, 188, 696, 181, 696, 187, 698, 190, 700, 191, 702, 193, 701] }, { b: [107, 648, 112, 650], p: [112, 649, 107, 649, 110, 650, 112, 649] }, { b: [168, 690, 181, 696], p: [175, 696, 181, 694, 180, 692, 175, 692, 171, 690, 168, 691, 170, 691, 170, 694, 174, 694, 172, 695, 175, 696] }, { b: [143, 682, 165, 693], p: [158, 686, 163, 689, 165, 687, 160, 684, 143, 682, 154, 686, 156, 689, 154, 689, 155, 690, 161, 693, 158, 690, 159, 687, 158, 686] }, { b: [-91, 708, -80, 712], p: [-90, 708, -91, 709, -83, 711, -80, 711, -90, 708] }, { b: [315, 801, 336, 802], p: [325, 801, 315, 801, 336, 802, 325, 801] }, { b: [202, 773, 249, 786], p: [216, 786, 220, 786, 223, 782, 235, 782, 231, 780, 249, 778, 228, 773, 224, 773, 227, 776, 211, 774, 209, 776, 217, 779, 202, 785, 216, 786] }, { b: [179, 792, 272, 805], p: [209, 802, 223, 800, 225, 804, 230, 805, 233, 804, 231, 802, 244, 804, 269, 802, 272, 799, 239, 792, 201, 795, 197, 796, 208, 797, 187, 798, 183, 799, 189, 800, 179, 801, 193, 801, 195, 802, 192, 803, 198, 802, 197, 805, 209, 802] }, { b: [107, 766, 214, 801], p: [168, 799, 178, 798, 177, 794, 184, 796, 188, 794, 187, 793, 206, 791, 208, 791, 205, 790, 214, 787, 192, 784, 167, 766, 140, 775, 169, 779, 141, 778, 137, 780, 172, 784, 165, 785, 168, 787, 154, 785, 154, 788, 147, 787, 144, 785, 146, 784, 131, 782, 114, 790, 124, 790, 120, 790, 120, 793, 112, 791, 107, 798, 137, 799, 139, 798, 126, 796, 140, 793, 146, 798, 163, 790, 158, 797, 162, 800, 168, 799] }, { b: [106, 782, 121, 789], p: [113, 786, 121, 782, 111, 785, 106, 789, 113, 786] }, { b: [279, 788, 297, 790], p: [290, 789, 297, 789, 279, 789, 290, 789] }, { b: [1243, 377, 1307, 430], p: [1284, 386, 1280, 383, 1271, 383, 1266, 378, 1258, 380, 1254, 377, 1250, 379, 1252, 381, 1247, 381, 1256, 387, 1252, 388, 1254, 395, 1246, 396, 1244, 401, 1260, 409, 1269, 418, 1281, 414, 1283, 416, 1280, 420, 1289, 420, 1297, 424, 1299, 430, 1301, 430, 1307, 423, 1298, 417, 1297, 409, 1275, 397, 1274, 392, 1284, 386] }, { b: [27, 43, 146, 139], p: [136, 137, 141, 131, 142, 124, 146, 122, 146, 115, 137, 109, 132, 96, 124, 86, 114, 65, 111, 65, 106, 71, 101, 70, 91, 60, 86, 48, 82, 49, 83, 46, 71, 47, 69, 44, 68, 47, 69, 44, 62, 43, 56, 46, 54, 53, 55, 55, 52, 55, 55, 56, 51, 56, 44, 63, 35, 64, 37, 66, 27, 64, 28, 90, 30, 91, 38, 104, 35, 114, 36, 125, 44, 136, 55, 139, 63, 137, 69, 130, 78, 133, 96, 128, 105, 133, 125, 131, 136, 137] }, { b: [2, 117, 160, 235], p: [136, 137, 125, 131, 105, 133, 96, 128, 78, 133, 69, 130, 63, 137, 55, 139, 47, 137, 41, 135, 36, 125, 36, 117, 28, 124, 24, 122, 24, 119, 21, 123, 21, 127, 16, 126, 10, 130, 10, 134, 12, 134, 6, 137, 2, 145, 2, 150, 9, 150, 13, 153, 35, 154, 42, 166, 42, 191, 58, 195, 75, 209, 120, 235, 135, 232, 142, 226, 150, 230, 152, 215, 160, 203, 157, 199, 155, 169, 134, 144, 136, 137] }, { b: [-877, 107, -832, 150], p: [-832, 150, -834, 148, -832, 143, -836, 133, -835, 124, -836, 127, -838, 125, -837, 108, -857, 111, -877, 129, -870, 131, -867, 138, -860, 141, -857, 139, -849, 148, -845, 146, -832, 150] }, { b: [1665, -466, 1744, -405], p: [1731, -413, 1739, -409, 1738, -413, 1740, -410, 1743, -410, 1740, -412, 1744, -411, 1741, -414, 1742, -419, 1725, -435, 1731, -438, 1720, -437, 1722, -439, 1712, -443, 1708, -459, 1697, -466, 1691, -466, 1684, -466, 1675, -461, 1668, -462, 1669, -460, 1665, -460, 1670, -457, 1667, -455, 1669, -453, 1672, -454, 1670, -451, 1679, -447, 1684, -441, 1692, -439, 1710, -429, 1723, -408, 1729, -405, 1727, -407, 1731, -413] }, { b: [1675, -473, 1683, -467], p: [1681, -469, 1682, -471, 1675, -473, 1678, -467, 1681, -469] }, { b: [1727, -416, 1785, -344], p: [1733, -349, 1743, -352, 1748, -363, 1747, -368, 1755, -372, 1755, -365, 1761, -376, 1773, -380, 1780, -376, 1785, -377, 1779, -392, 1771, -392, 1768, -402, 1760, -412, 1753, -416, 1749, -412, 1746, -413, 1752, -402, 1738, -393, 1746, -388, 1749, -378, 1746, -371, 1749, -371, 1745, -369, 1742, -365, 1744, -366, 1744, -362, 1739, -359, 1741, -364, 1734, -355, 1736, -353, 1733, -354, 1727, -345, 1730, -344, 1733, -349] }, { b: [-1768, -441, -1762, -437], p: [-1762, -437, -1765, -438, -1763, -440, -1765, -441, -1766, -439, -1768, -438, -1762, -437] }, { b: [35, 508, 72, 534], p: [60, 508, 56, 508, 58, 512, 52, 513, 50, 515, 45, 515, 44, 514, 35, 515, 43, 515, 40, 516, 42, 516, 39, 518, 45, 523, 48, 529, 51, 530, 59, 534, 68, 534, 72, 533, 70, 527, 67, 525, 70, 524, 70, 523, 67, 521, 67, 519, 59, 518, 62, 515, 61, 511, 59, 510, 60, 509, 60, 508] }, { b: [33, 512, 42, 514], p: [42, 514, 39, 512, 34, 512, 33, 514, 42, 514] }, { b: [801, 264, 882, 304], p: [881, 279, 881, 264, 873, 264, 852, 268, 841, 275, 827, 275, 801, 289, 806, 300, 819, 304, 836, 292, 841, 292, 842, 289, 852, 286, 851, 283, 857, 283, 860, 279, 861, 281, 881, 279] }, { b: [117, -289, 253, -170], p: [234, -176, 247, -175, 253, -178, 244, -180, 236, -185, 232, -180, 210, -183, 210, -220, 200, -220, 200, -285, 192, -289, 181, -289, 174, -287, 171, -280, 164, -286, 153, -273, 145, -242, 145, -224, 118, -180, 117, -173, 131, -170, 140, -174, 184, -174, 190, -178, 207, -180, 234, -176] }, { b: [302, -269, 408, -105], p: [313, -224, 324, -213, 325, -207, 330, -200, 327, -189, 330, -184, 329, -167, 312, -160, 304, -160, 302, -150, 332, -140, 336, -146, 344, -144, 346, -151, 342, -159, 353, -171, 352, -166, 354, -162, 358, -161, 359, -149, 352, -139, 346, -134, 344, -122, 346, -116, 359, -115, 363, -117, 374, -117, 379, -113, 385, -114, 393, -111, 405, -105, 404, -130, 408, -147, 406, -155, 398, -164, 375, -176, 364, -188, 349, -198, 346, -197, 353, -224, 355, -221, 355, -223, 355, -241, 350, -247, 328, -256, 326, -260, 328, -263, 330, -261, 329, -269, 321, -268, 320, -245, 313, -224] }, { b: [-170, 214, -11, 359], p: [-22, 351, -18, 348, -17, 333, -11, 325, -12, 321, -29, 321, -30, 318, -38, 317, -37, 310, -50, 305, -54, 300, -72, 296, -87, 287, -88, 271, -98, 268, -114, 269, -117, 261, -121, 260, -124, 248, -139, 237, -142, 223, -148, 215, -170, 214, -159, 238, -149, 247, -144, 263, -136, 267, -129, 279, -116, 283, -102, 294, -97, 301, -98, 314, -92, 326, -85, 333, -69, 340, -59, 358, -53, 359, -53, 356, -46, 352, -30, 354, -28, 351, -22, 351] }, { b: [-171, 208, -87, 277], p: [-87, 277, -87, 260, -120, 260, -120, 235, -132, 228, -130, 213, -170, 213, -171, 209, -170, 214, -148, 215, -142, 223, -139, 237, -124, 248, -121, 260, -117, 261, -114, 269, -98, 268, -88, 271, -87, 277] }, { b: [184, 419, 203, 435], p: [192, 435, 196, 432, 203, 429, 201, 428, 201, 425, 198, 425, 197, 426, 193, 422, 193, 419, 184, 425, 185, 426, 185, 430, 186, 430, 189, 433, 190, 433, 190, 435, 192, 435] }, { b: [877, 416, 1199, 521], p: [878, 492, 924, 509, 943, 506, 946, 500, 974, 497, 982, 502, 983, 505, 978, 511, 989, 521, 1021, 514, 1023, 506, 1033, 502, 1054, 505, 1067, 503, 1079, 499, 1080, 497, 1086, 493, 1107, 491, 1128, 495, 1143, 503, 1154, 499, 1164, 500, 1167, 498, 1155, 481, 1156, 479, 1174, 477, 1178, 480, 1185, 480, 1197, 472, 1199, 467, 1174, 466, 1173, 464, 1166, 463, 1157, 455, 1146, 454, 1136, 447, 1119, 451, 1114, 444, 1119, 437, 1110, 433, 1104, 428, 1093, 424, 1068, 423, 1050, 416, 1045, 417, 1045, 419, 1037, 418, 1022, 422, 1015, 425, 964, 427, 953, 443, 935, 449, 909, 452, 907, 455, 910, 466, 903, 477, 880, 486, 878, 492] }, { b: [266, 455, 301, 485], p: [266, 483, 275, 485, 291, 480, 291, 475, 295, 473, 296, 470, 299, 468, 299, 465, 301, 464, 290, 465, 289, 460, 285, 457, 285, 455, 282, 455, 281, 456, 282, 466, 281, 470, 276, 473, 270, 482, 266, 483] }, { b: [-1171, 145, -868, 327], p: [-1171, 325, -1147, 327, -1148, 325, -1110, 313, -1082, 313, -1082, 318, -1064, 318, -1049, 306, -1044, 296, -1033, 290, -1026, 298, -1014, 298, -995, 275, -991, 264, -971, 260, -977, 244, -978, 225, -973, 216, -974, 213, -978, 220, -972, 207, -959, 188, -952, 187, -945, 182, -924, 187, -915, 185, -913, 186, -914, 189, -907, 194, -904, 210, -885, 216, -873, 214, -874, 216, -871, 216, -868, 212, -877, 196, -874, 196, -878, 184, -881, 188, -892, 178, -910, 178, -910, 173, -914, 173, -904, 164, -904, 161, -917, 161, -922, 153, -922, 145, -944, 163, -940, 160, -949, 164, -950, 163, -948, 162, -965, 157, -1008, 172, -1019, 180, -1034, 183, -1039, 188, -1049, 193, -1055, 200, -1057, 204, -1053, 206, -1055, 208, -1052, 215, -1056, 220, -1058, 226, -1078, 245, -1075, 245, -1080, 246, -1083, 251, -1080, 251, -1090, 255, -1089, 257, -1093, 256, -1094, 260, -1091, 263, -1093, 265, -1104, 272, -1105, 279, -1111, 280, -1122, 290, -1131, 307, -1130, 312, -1149, 319, -1146, 300, -1129, 284, -1127, 278, -1119, 267, -1117, 266, -1118, 269, -1116, 267, -1107, 249, -1107, 243, -1104, 241, -1103, 243, -1094, 235, -1098, 229, -1104, 236, -1121, 248, -1122, 259, -1132, 269, -1136, 267, -1150, 277, -1143, 279, -1141, 277, -1143, 279, -1140, 284, -1157, 298, -1171, 325] }, { b: [-1125, 288, -1122, 292], p: [-1122, 290, -1123, 288, -1125, 288, -1124, 292, -1122, 290] }, { b: [-1123, 245, -1121, 253], p: [-1121, 245, -1123, 248, -1122, 253, -1121, 245] }, { b: [573, -205, 578, -200], p: [577, -205, 573, -204, 577, -200, 577, -205] }, { b: [-171, 147, -48, 273], p: [-123, 148, -134, 161, -145, 167, -162, 165, -165, 158, -160, 182, -165, 194, -162, 202, -169, 211, -170, 208, -170, 213, -130, 213, -132, 228, -120, 235, -120, 260, -87, 260, -87, 273, -48, 250, -66, 250, -56, 166, -54, 163, -55, 155, -92, 155, -94, 157, -94, 155, -107, 154, -109, 152, -115, 156, -119, 149, -123, 148] }, { b: [-123, 101, 42, 250], p: [-114, 124, -114, 129, -121, 136, -123, 148, -119, 149, -115, 156, -109, 152, -107, 154, -94, 155, -94, 157, -92, 155, -55, 155, -54, 163, -56, 166, -66, 250, -48, 250, 11, 211, 12, 208, 18, 203, 31, 199, 33, 190, 42, 191, 42, 166, 35, 154, 13, 153, 9, 150, 2, 149, -7, 151, -20, 145, -21, 142, -26, 142, -30, 136, -32, 137, -33, 133, -39, 134, -43, 131, -44, 123, -53, 118, -55, 104, -60, 102, -63, 107, -67, 107, -70, 101, -75, 104, -80, 102, -83, 110, -87, 110, -84, 114, -88, 117, -91, 124, -94, 125, -97, 120, -103, 122, -107, 119, -109, 122, -113, 120, -114, 124] }, { b: [1001, 13, 1043, 67], p: [1001, 64, 1003, 67, 1011, 62, 1011, 56, 1016, 59, 1018, 58, 1023, 62, 1031, 54, 1035, 47, 1034, 29, 1038, 26, 1043, 14, 1040, 16, 1035, 13, 1013, 29, 1013, 33, 1007, 40, 1001, 64] }, { b: [1095, 9, 1193, 70], p: [1176, 42, 1158, 43, 1155, 30, 1151, 29, 1152, 25, 1148, 23, 1145, 15, 1136, 12, 1125, 16, 1118, 10, 1105, 9, 1095, 18, 1096, 20, 1112, 14, 1110, 16, 1112, 24, 1114, 24, 1116, 28, 1130, 32, 1140, 46, 1147, 40, 1147, 47, 1150, 49, 1151, 44, 1153, 44, 1151, 49, 1156, 51, 1154, 54, 1159, 56, 1168, 70, 1168, 66, 1171, 70, 1176, 65, 1175, 59, 1180, 61, 1180, 57, 1184, 58, 1193, 54, 1191, 51, 1183, 50, 1185, 44, 1176, 42] }, { b: [327, -171, 359, -94], p: [332, -140, 327, -136, 330, -126, 335, -123, 333, -121, 333, -109, 337, -106, 330, -94, 339, -97, 340, -95, 345, -100, 346, -111, 350, -116, 346, -116, 344, -122, 346, -134, 352, -139, 359, -149, 358, -161, 354, -162, 352, -166, 353, -171, 342, -159, 345, -153, 345, -146, 343, -144, 336, -146, 332, -140] }, { b: [433, -256, 505, -121], p: [495, -124, 499, -131, 504, -156, 502, -160, 499, -155, 497, -155, 498, -165, 494, -172, 494, -183, 472, -248, 467, -252, 451, -255, 440, -250, 433, -224, 435, -214, 444, -199, 440, -174, 445, -162, 462, -157, 464, -159, 465, -155, 469, -152, 471, -154, 474, -148, 475, -150, 480, -147, 478, -144, 479, -137, 483, -137, 488, -133, 488, -125, 492, -121, 495, -124] }, { b: [205, 409, 230, 424], p: [216, 422, 223, 424, 228, 420, 230, 417, 229, 414, 226, 411, 220, 411, 216, 409, 207, 409, 205, 413, 206, 419, 207, 419, 208, 421, 216, 422] }, { b: [57, 494, 65, 502], p: [61, 501, 62, 499, 65, 498, 63, 495, 58, 495, 59, 496, 57, 499, 60, 502, 61, 501] }, { b: [210, 539, 268, 564], p: [228, 544, 227, 546, 228, 549, 226, 551, 212, 553, 210, 561, 221, 564, 241, 563, 248, 564, 251, 562, 257, 561, 266, 557, 265, 553, 268, 553, 259, 549, 255, 543, 257, 543, 257, 541, 255, 543, 249, 541, 248, 540, 236, 539, 234, 542, 228, 544] }, { b: [93, 195, 252, 332], p: [95, 302, 102, 308, 103, 317, 115, 324, 115, 332, 152, 324, 157, 314, 178, 309, 191, 303, 201, 310, 200, 321, 211, 328, 222, 329, 231, 326, 233, 322, 250, 320, 252, 317, 249, 313, 250, 308, 247, 302, 250, 292, 250, 200, 240, 200, 240, 195, 160, 234, 142, 226, 135, 232, 120, 235, 115, 243, 103, 245, 94, 261, 99, 268, 98, 291, 93, 301, 95, 302] }, { b: [-115, 44, -74, 85], p: [-115, 69, -103, 85, -97, 85, -95, 74, -89, 73, -86, 77, -83, 71, -86, 65, -75, 58, -75, 44, -91, 51, -115, 69] }, { b: [271, -306, 294, -286], p: [287, -301, 284, -301, 281, -306, 278, -306, 271, -296, 277, -289, 286, -286, 294, -293, 291, -299, 287, -301] }, { b: [351, 331, 366, 347], p: [360, 346, 364, 347, 366, 342, 355, 331, 351, 331, 360, 346] }, { b: [210, 557, 282, 581], p: [266, 557, 257, 561, 251, 562, 248, 564, 241, 563, 221, 564, 210, 561, 210, 566, 217, 576, 226, 577, 233, 571, 239, 570, 244, 573, 243, 579, 253, 580, 265, 575, 275, 575, 278, 573, 276, 568, 278, 569, 281, 565, 281, 561, 276, 558, 271, 558, 266, 557] }, { b: [1001, 139, 1077, 225], p: [1021, 224, 1027, 217, 1029, 217, 1029, 213, 1031, 209, 1036, 207, 1041, 209, 1046, 206, 1044, 204, 1049, 200, 1046, 196, 1040, 197, 1039, 193, 1051, 187, 1052, 183, 1065, 170, 1067, 165, 1074, 160, 1072, 158, 1077, 153, 1074, 146, 1068, 143, 1065, 146, 1062, 145, 1060, 143, 1061, 139, 1052, 142, 1056, 157, 1048, 165, 1047, 175, 1039, 183, 1033, 184, 1027, 178, 1021, 182, 1012, 175, 1009, 176, 1012, 195, 1004, 196, 1005, 201, 1003, 204, 1001, 203, 1002, 206, 1011, 216, 1012, 212, 1018, 212, 1015, 223, 1017, 225, 1021, 224] }, { b: [692, 392, 802, 432], p: [710, 402, 717, 402, 731, 408, 722, 410, 717, 415, 714, 411, 702, 415, 712, 422, 709, 423, 714, 428, 735, 424, 736, 430, 742, 432, 754, 428, 770, 430, 791, 428, 802, 421, 787, 416, 781, 411, 769, 410, 763, 404, 757, 403, 755, 406, 748, 405, 740, 400, 737, 395, 722, 392, 715, 396, 708, 394, 705, 396, 693, 395, 693, 399, 695, 401, 700, 402, 705, 399, 710, 402] }, { b: [465, 285, 484, 301], p: [484, 285, 477, 285, 474, 290, 465, 291, 471, 300, 478, 301, 481, 296, 477, 294, 481, 294, 484, 285] }, { b: [200, 419, 218, 433], p: [203, 428, 208, 433, 214, 428, 218, 427, 216, 422, 208, 421, 207, 419, 206, 419, 205, 422, 201, 425, 201, 428, 203, 428] }, { b: [339, -47, 419, 55], p: [339, -10, 339, 2, 350, 18, 344, 37, 340, 42, 353, 55, 357, 53, 360, 45, 369, 44, 381, 36, 395, 35, 408, 43, 411, 40, 419, 40, 410, 28, 410, -9, 415, -17, 402, -27, 394, -46, 378, -37, 376, -30, 339, -10] }, { b: [466, 406, 873, 554], p: [709, 422, 692, 414, 684, 406, 680, 408, 679, 412, 667, 412, 665, 420, 660, 420, 661, 430, 658, 429, 649, 437, 620, 435, 610, 444, 586, 456, 560, 450, 560, 413, 554, 413, 549, 420, 541, 423, 531, 421, 525, 418, 526, 428, 513, 432, 508, 442, 503, 445, 515, 445, 510, 449, 514, 454, 532, 453, 528, 456, 531, 462, 531, 469, 512, 471, 492, 463, 486, 466, 486, 468, 490, 468, 482, 477, 473, 477, 471, 482, 467, 484, 470, 492, 468, 495, 475, 504, 483, 499, 488, 499, 486, 506, 508, 517, 513, 515, 522, 517, 533, 515, 546, 505, 546, 510, 557, 506, 565, 510, 574, 509, 578, 511, 595, 505, 601, 508, 609, 507, 614, 509, 616, 513, 600, 519, 610, 523, 608, 527, 610, 530, 621, 530, 612, 533, 615, 535, 610, 536, 612, 540, 651, 543, 655, 546, 682, 550, 690, 554, 702, 552, 707, 553, 712, 546, 711, 542, 722, 543, 724, 539, 726, 541, 737, 540, 733, 537, 734, 534, 744, 535, 754, 541, 768, 544, 765, 540, 779, 533, 800, 508, 807, 513, 815, 507, 834, 510, 839, 508, 843, 502, 850, 501, 852, 496, 862, 495, 867, 498, 866, 496, 873, 491, 868, 490, 866, 485, 858, 484, 855, 471, 848, 468, 830, 472, 823, 456, 826, 454, 825, 451, 817, 453, 799, 449, 805, 447, 804, 441, 808, 432, 802, 427, 802, 422, 791, 428, 770, 430, 754, 428, 742, 432, 736, 430, 735, 424, 718, 428, 713, 427, 709, 422] }, { b: [350, 292, 393, 334], p: [358, 327, 368, 323, 388, 334, 390, 323, 393, 322, 370, 315, 380, 305, 360, 292, 350, 294, 356, 326, 358, 327] }, { b: [1382, 378, 1386, 383], p: [1383, 378, 1383, 381, 1385, 383, 1383, 378] }, { b: [1398, 414, 1458, 455], p: [1438, 441, 1447, 439, 1454, 443, 1451, 437, 1453, 433, 1458, 434, 1440, 429, 1432, 420, 1419, 426, 1410, 423, 1405, 426, 1403, 423, 1412, 418, 1400, 415, 1399, 426, 1404, 430, 1404, 433, 1414, 433, 1418, 445, 1417, 454, 1419, 455, 1438, 441] }, { b: [1296, 310, 1320, 339], p: [1312, 336, 1317, 336, 1315, 333, 1319, 333, 1320, 329, 1313, 314, 1311, 314, 1307, 310, 1308, 317, 1306, 312, 1301, 314, 1305, 328, 1302, 332, 1303, 327, 1298, 326, 1297, 331, 1300, 329, 1296, 332, 1307, 339, 1312, 336] }, { b: [1320, 328, 1347, 344], p: [1344, 343, 1346, 342, 1347, 338, 1342, 332, 1336, 335, 1328, 328, 1325, 329, 1324, 334, 1320, 333, 1329, 341, 1332, 339, 1339, 343, 1344, 343] }, { b: [1309, 335, 1420, 415], p: [1412, 414, 1415, 414, 1414, 407, 1418, 403, 1420, 394, 1415, 384, 1410, 381, 1410, 371, 1406, 362, 1409, 357, 1404, 352, 1398, 350, 1401, 356, 1398, 357, 1397, 351, 1393, 353, 1389, 346, 1387, 351, 1382, 346, 1371, 346, 1373, 348, 1369, 347, 1368, 351, 1365, 347, 1369, 343, 1363, 342, 1357, 335, 1351, 340, 1354, 346, 1347, 348, 1331, 343, 1323, 343, 1321, 338, 1317, 341, 1309, 340, 1310, 344, 1329, 355, 1352, 357, 1353, 355, 1359, 356, 1367, 367, 1368, 374, 1373, 375, 1369, 371, 1372, 368, 1383, 372, 1394, 381, 1398, 389, 1401, 396, 1397, 399, 1400, 403, 1400, 407, 1404, 412, 1407, 408, 1411, 409, 1412, 412, 1408, 413, 1409, 415, 1412, 414] }, { b: [1276, 261, 1283, 269], p: [1283, 267, 1277, 261, 1279, 267, 1283, 269, 1283, 267] }, { b: [1292, 281, 1297, 285], p: [1295, 282, 1292, 283, 1297, 285, 1295, 282] }, { b: [-783, 177, -762, 185], p: [-773, 185, -762, 179, -769, 180, -772, 177, -783, 183, -773, 185] }, { b: [66, 379, 185, 471], p: [70, 459, 78, 459, 84, 464, 85, 462, 88, 461, 90, 458, 93, 465, 95, 463, 99, 464, 101, 462, 101, 466, 104, 465, 105, 469, 110, 468, 112, 470, 122, 471, 122, 469, 124, 467, 137, 465, 134, 463, 136, 462, 135, 460, 139, 456, 137, 456, 136, 458, 132, 458, 123, 454, 122, 452, 125, 450, 122, 447, 124, 442, 136, 436, 140, 427, 145, 422, 152, 419, 162, 419, 159, 415, 180, 407, 185, 402, 184, 399, 183, 398, 181, 399, 179, 403, 175, 403, 172, 405, 169, 405, 165, 397, 171, 394, 172, 390, 166, 388, 165, 384, 161, 379, 157, 379, 156, 382, 158, 383, 159, 387, 162, 388, 162, 389, 157, 400, 149, 402, 149, 405, 148, 407, 143, 406, 145, 407, 140, 408, 137, 412, 130, 413, 116, 423, 111, 424, 112, 425, 105, 430, 102, 439, 100, 440, 88, 444, 80, 439, 75, 438, 76, 442, 73, 441, 69, 443, 68, 445, 70, 448, 66, 451, 71, 452, 71, 454, 68, 457, 70, 459] }, { b: [124, 367, 156, 383], p: [156, 382, 151, 375, 153, 371, 151, 367, 145, 368, 141, 371, 126, 376, 124, 378, 127, 382, 129, 380, 134, 382, 138, 380, 156, 382] }, { b: [82, 389, 98, 413], p: [96, 409, 98, 405, 96, 403, 96, 392, 91, 392, 90, 390, 86, 389, 84, 392, 85, 398, 84, 399, 85, 403, 82, 407, 82, 409, 87, 409, 92, 413, 96, 410, 96, 409] }, { b: [342, 295, 359, 334], p: [359, 334, 359, 329, 356, 324, 352, 325, 350, 322, 350, 318, 352, 318, 349, 314, 355, 315, 349, 295, 342, 312, 351, 331, 359, 334] }, { b: [349, 314, 356, 325], p: [356, 324, 355, 315, 349, 314, 352, 318, 350, 318, 351, 325, 356, 324] }, { b: [-104, 515, -60, 554], p: [-72, 551, -76, 548, -79, 547, -78, 546, -81, 545, -76, 541, -73, 541, -70, 544, -67, 541, -62, 541, -63, 539, -61, 536, -60, 529, -65, 523, -63, 522, -69, 522, -70, 522, -81, 518, -84, 519, -84, 517, -93, 515, -98, 515, -95, 517, -101, 516, -96, 519, -103, 518, -99, 521, -104, 522, -98, 523, -99, 524, -96, 525, -88, 527, -90, 528, -99, 526, -95, 528, -93, 531, -89, 532, -101, 534, -101, 535, -97, 536, -99, 537, -96, 538, -99, 539, -99, 541, -101, 542, -101, 543, -85, 542, -86, 543, -81, 546, -88, 547, -84, 549, -83, 551, -77, 553, -76, 551, -77, 550, -75, 550, -75, 552, -73, 553, -74, 554, -70, 552, -72, 551] }, { b: [388, 291, 485, 374], p: [424, 371, 428, 374, 441, 373, 443, 370, 447, 372, 454, 360, 463, 358, 460, 356, 461, 351, 455, 346, 454, 340, 460, 334, 461, 330, 474, 324, 478, 318, 477, 310, 480, 310, 480, 305, 485, 300, 472, 300, 465, 291, 447, 292, 421, 311, 404, 319, 391, 321, 393, 322, 390, 323, 388, 334, 410, 344, 414, 356, 413, 364, 424, 371] }, { b: [440, 251, 633, 398], p: [539, 373, 547, 375, 554, 381, 572, 382, 583, 377, 593, 375, 603, 366, 612, 366, 613, 355, 605, 337, 609, 335, 606, 331, 608, 315, 617, 314, 618, 309, 608, 299, 619, 285, 628, 283, 628, 273, 633, 271, 632, 267, 618, 262, 616, 252, 573, 258, 570, 269, 564, 272, 548, 265, 537, 267, 513, 281, 501, 302, 496, 300, 490, 305, 489, 301, 484, 300, 480, 305, 480, 310, 477, 310, 478, 318, 474, 324, 461, 330, 460, 334, 454, 340, 455, 346, 461, 351, 460, 356, 463, 358, 454, 360, 451, 365, 446, 377, 442, 379, 445, 383, 440, 394, 444, 394, 446, 398, 455, 390, 462, 389, 480, 397, 483, 394, 481, 392, 483, 390, 480, 389, 489, 384, 491, 377, 501, 374, 511, 367, 540, 368, 539, 373] }, { b: [971, 6, 979, 15], p: [975, 15, 979, 10, 978, 6, 971, 14, 975, 15] }, { b: [986, -18, 993, -9], p: [992, -18, 988, -16, 987, -10, 989, -10, 992, -18] }, { b: [1159, -89, 1167, -82], p: [1166, -86, 1166, -89, 1159, -88, 1164, -82, 1167, -83, 1166, -86] }, { b: [1145, -88, 1157, -81], p: [1154, -82, 1157, -84, 1151, -88, 1145, -82, 1154, -82] }, { b: [1051, -31, 1068, -15], p: [1060, -17, 1064, -25, 1068, -26, 1067, -31, 1060, -28, 1058, -22, 1051, -20, 1055, -16, 1060, -17] }, { b: [1226, -57, 1232, -44], p: [1232, -46, 1230, -51, 1232, -53, 1226, -57, 1229, -46, 1231, -44, 1232, -46] }, { b: [1223, -54, 1228, -46], p: [1226, -53, 1223, -53, 1224, -48, 1227, -46, 1226, -53] }, { b: [1080, 37, 1084, 42], p: [1083, 37, 1080, 40, 1082, 42, 1083, 37] }, { b: [1076, -32, 1083, -25], p: [1082, -30, 1081, -32, 1076, -32, 1077, -26, 1082, -27, 1082, -30] }, { b: [1354, -12, 1364, -7], p: [1354, -7, 1364, -11, 1359, -12, 1354, -7] }, { b: [1355, -19, 1369, -16], p: [1355, -16, 1369, -18, 1362, -19, 1355, -16] }, { b: [1302, -4, 1313, 0], p: [1308, 0, 1313, -3, 1306, -1, 1309, -3, 1308, -4, 1302, -2, 1308, 0] }, { b: [1282, 20, 1287, 26], p: [1285, 21, 1282, 23, 1286, 26, 1285, 21] }, { b: [1274, -17, 1282, -13], p: [1282, -17, 1274, -16, 1276, -13, 1282, -17] }, { b: [1254, -19, 1263, -18], p: [1260, -18, 1263, -18, 1254, -18, 1260, -18] }, { b: [1243, -20, 1253, -16], p: [1250, -17, 1253, -19, 1243, -19, 1244, -17, 1250, -17] }, { b: [1311, -80, 1317, -71], p: [1313, -80, 1311, -80, 1311, -77, 1316, -71, 1313, -80] }, { b: [1258, -80, 1268, -76], p: [1268, -77, 1265, -80, 1258, -80, 1260, -77, 1268, -77] }, { b: [1244, -84, 1251, -81], p: [1246, -81, 1251, -83, 1244, -84, 1246, -81] }, { b: [1307, -13, 1311, -9], p: [1310, -13, 1307, -10, 1310, -9, 1310, -13] }, { b: [952, -59, 1061, 56], p: [965, 52, 975, 52, 983, 41, 997, 32, 1005, 22, 1009, 19, 1008, 22, 1010, 23, 1024, 8, 1030, 6, 1025, 2, 1033, 5, 1037, 3, 1038, 0, 1034, -2, 1034, -6, 1044, -11, 1045, -18, 1048, -21, 1047, -26, 1054, -24, 1060, -31, 1057, -58, 1046, -55, 1046, -59, 1016, -32, 1009, -22, 1003, -8, 992, 4, 986, 19, 977, 24, 970, 36, 956, 47, 952, 56, 965, 52] }, { b: [1198, -89, 1230, -81], p: [1228, -86, 1210, -89, 1198, -87, 1199, -84, 1206, -82, 1223, -86, 1229, -81, 1228, -86] }, { b: [1190, -103, 1208, -93], p: [1200, -94, 1208, -101, 1203, -102, 1190, -95, 1200, -94] }, { b: [1168, -91, 1191, -81], p: [1182, -83, 1189, -83, 1191, -87, 1168, -90, 1168, -85, 1172, -84, 1180, -87, 1182, -86, 1178, -81, 1182, -83] }, { b: [1188, -57, 1252, 17], p: [1249, 10, 1244, 5, 1238, 3, 1206, 5, 1202, 3, 1201, -6, 1207, -14, 1212, -13, 1216, -8, 1220, -9, 1232, -6, 1234, -8, 1234, -10, 1229, -9, 1223, -16, 1214, -19, 1223, -29, 1223, -36, 1228, -41, 1229, -44, 1221, -45, 1220, -48, 1216, -48, 1216, -41, 1209, -35, 1211, -28, 1207, -27, 1203, -29, 1204, -56, 1196, -56, 1194, -53, 1196, -40, 1195, -35, 1189, -35, 1188, -27, 1193, -19, 1195, -9, 1197, -7, 1198, -9, 1197, -1, 1203, 10, 1206, 9, 1211, 13, 1228, 8, 1238, 8, 1251, 17, 1252, 15, 1249, 10] }, { b: [1052, -88, 1146, -59], p: [1074, -60, 1083, -63, 1087, -68, 1104, -69, 1108, -64, 1125, -69, 1130, -77, 1144, -78, 1146, -88, 1133, -83, 1115, -83, 1093, -77, 1079, -77, 1065, -74, 1065, -71, 1062, -69, 1053, -68, 1061, -59, 1074, -60] }, { b: [1089, -42, 1190, 44], p: [1096, 20, 1097, 16, 1105, 9, 1118, 10, 1125, 16, 1136, 12, 1145, 15, 1148, 23, 1152, 25, 1151, 29, 1155, 30, 1157, 42, 1171, 43, 1176, 42, 1178, 37, 1171, 36, 1181, 23, 1178, 20, 1190, 10, 1185, 8, 1179, 11, 1175, 2, 1176, -8, 1169, -12, 1167, -10, 1168, -13, 1163, -18, 1166, -23, 1163, -31, 1160, -36, 1147, -42, 1143, -32, 1137, -35, 1130, -29, 1128, -33, 1119, -36, 1117, -29, 1103, -30, 1100, -13, 1093, -8, 1093, 0, 1089, 4, 1091, 15, 1096, 20] }, { b: [1274, -9, 1289, 22], p: [1277, 8, 1287, 16, 1287, 11, 1283, 7, 1289, 2, 1280, 5, 1279, 3, 1284, -9, 1277, -2, 1274, 11, 1276, 18, 1280, 22, 1280, 13, 1277, 8] }, { b: [1279, -39, 1309, -28], p: [1298, -29, 1306, -31, 1308, -39, 1298, -33, 1295, -35, 1289, -32, 1285, -34, 1281, -32, 1279, -35, 1282, -29, 1298, -29] }, { b: [1260, -38, 1272, -31], p: [1269, -31, 1272, -36, 1267, -38, 1261, -34, 1261, -31, 1269, -31] }, { b: [1236, -103, 1251, -89], p: [1249, -89, 1251, -90, 1250, -97, 1244, -101, 1236, -103, 1237, -96, 1249, -89] }, { b: [1342, -64, 1348, -54], p: [1347, -57, 1347, -63, 1344, -63, 1342, -61, 1342, -57, 1346, -54, 1347, -57] }, { b: [1341, -69, 1345, -62], p: [1345, -64, 1343, -68, 1341, -68, 1341, -62, 1345, -64] }, { b: [1376, -84, 1390, -74], p: [1385, -83, 1376, -84, 1381, -76, 1388, -74, 1390, -77, 1385, -83] }, { b: [1310, -91, 1410, -3], p: [1410, -26, 1410, -91, 1400, -82, 1401, -79, 1389, -82, 1391, -76, 1387, -73, 1392, -72, 1386, -69, 1389, -69, 1384, -63, 1383, -57, 1381, -57, 1373, -49, 1352, -45, 1347, -41, 1349, -39, 1340, -38, 1337, -35, 1338, -31, 1334, -39, 1329, -41, 1328, -33, 1320, -28, 1327, -28, 1332, -24, 1337, -26, 1339, -21, 1323, -22, 1319, -16, 1310, -14, 1313, -9, 1324, -4, 1340, -7, 1343, -14, 1342, -23, 1345, -28, 1346, -25, 1349, -32, 1353, -34, 1364, -23, 1371, -21, 1371, -18, 1378, -15, 1410, -26] }, { b: [1025, 7, 1030, 11], p: [1030, 7, 1025, 9, 1025, 11, 1030, 7] }, { b: [1044, -3, 1050, 0], p: [1048, -2, 1050, -3, 1044, -2, 1045, 0, 1048, -2] }, { b: [1127, -72, 1141, -69], p: [1138, -71, 1127, -71, 1131, -69, 1141, -70, 1138, -71] }, { b: [1273, -9, 1279, -3], p: [1276, -3, 1278, -8, 1275, -8, 1273, -5, 1276, -3] }, { b: [1297, -21, 1304, -17], p: [1304, -17, 1302, -20, 1297, -19, 1304, -17] }, { b: [1228, -16, 1235, -12], p: [1232, -12, 1235, -14, 1232, -16, 1232, -13, 1229, -16, 1229, -12, 1232, -12] }, { b: [1204, -65, 1205, -58], p: [1205, -63, 1205, -65, 1205, -58, 1205, -63] }, { b: [1160, -41, 1163, -33], p: [1163, -39, 1161, -41, 1160, -36, 1163, -33, 1163, -39] }, { b: [1228, -109, 1234, -105], p: [1230, -109, 1228, -108, 1234, -105, 1230, -109] }, { b: [1232, -86, 1239, -82], p: [1239, -83, 1232, -85, 1234, -83, 1239, -83] }, { b: [682, 81, 973, 355], p: [682, 239, 687, 240, 688, 243, 698, 242, 710, 244, 706, 257, 701, 259, 701, 265, 695, 267, 695, 271, 704, 280, 708, 277, 719, 280, 723, 288, 729, 291, 734, 299, 738, 301, 746, 310, 746, 318, 753, 322, 740, 332, 742, 335, 740, 337, 743, 339, 739, 341, 740, 347, 757, 345, 766, 347, 778, 355, 780, 355, 783, 346, 790, 343, 787, 340, 792, 325, 784, 325, 787, 320, 787, 313, 791, 314, 810, 302, 804, 297, 801, 288, 827, 275, 841, 275, 852, 268, 880, 264, 881, 279, 888, 280, 887, 272, 891, 268, 920, 269, 921, 273, 916, 276, 916, 278, 925, 279, 933, 286, 946, 293, 954, 290, 960, 294, 964, 292, 961, 289, 964, 291, 966, 288, 963, 284, 973, 282, 973, 279, 969, 276, 971, 271, 962, 273, 951, 266, 951, 260, 946, 253, 947, 250, 941, 239, 933, 241, 934, 231, 929, 220, 926, 220, 922, 237, 919, 237, 916, 230, 913, 231, 912, 236, 914, 241, 919, 242, 925, 249, 921, 252, 898, 253, 897, 262, 894, 260, 890, 264, 888, 263, 884, 266, 881, 259, 890, 253, 885, 252, 880, 246, 887, 243, 886, 237, 889, 232, 891, 217, 887, 216, 886, 221, 886, 217, 881, 216, 882, 221, 879, 224, 882, 221, 879, 218, 869, 212, 870, 207, 868, 203, 862, 199, 852, 198, 852, 196, 854, 196, 841, 183, 824, 171, 823, 166, 813, 163, 810, 158, 803, 157, 801, 151, 803, 135, 801, 136, 803, 134, 797, 113, 798, 103, 793, 103, 789, 96, 794, 92, 784, 91, 781, 84, 775, 81, 766, 89, 763, 99, 749, 126, 744, 145, 733, 165, 729, 186, 730, 190, 728, 191, 730, 193, 727, 198, 729, 207, 726, 215, 731, 218, 725, 217, 726, 222, 728, 222, 722, 223, 720, 218, 723, 215, 720, 212, 710, 207, 705, 208, 690, 223, 702, 226, 705, 231, 697, 228, 692, 228, 684, 236, 688, 239, 682, 236, 682, 239] }, { b: [937, 67, 939, 72], p: [939, 68, 937, 70, 938, 72, 939, 68] }, { b: [925, 115, 931, 135], p: [927, 115, 925, 119, 931, 135, 927, 115] }, { b: [-245, 634, -136, 665], p: [-155, 662, -146, 664, -151, 661, -147, 660, -148, 658, -144, 658, -145, 656, -136, 655, -138, 654, -136, 651, -146, 644, -187, 634, -202, 636, -212, 639, -227, 638, -227, 641, -221, 641, -215, 644, -221, 643, -216, 646, -240, 649, -219, 650, -218, 652, -225, 652, -218, 654, -245, 655, -239, 655, -241, 658, -233, 658, -238, 658, -235, 659, -238, 660, -235, 662, -224, 659, -229, 662, -225, 663, -231, 663, -229, 664, -214, 660, -214, 657, -217, 657, -211, 653, -208, 656, -205, 656, -202, 661, -195, 658, -194, 661, -188, 662, -181, 657, -183, 662, -176, 660, -165, 662, -165, 664, -162, 665, -155, 662] }, { b: [161, 458, 229, 486], p: [221, 484, 229, 479, 220, 475, 213, 464, 207, 461, 196, 462, 184, 458, 178, 458, 165, 465, 163, 469, 161, 469, 165, 470, 164, 474, 167, 475, 164, 477, 171, 477, 171, 480, 178, 478, 187, 478, 188, 480, 196, 482, 199, 481, 203, 483, 205, 485, 215, 486, 217, 483, 221, 484] }, { b: [-894, 130, -832, 160], p: [-832, 150, -845, 146, -850, 148, -857, 139, -860, 141, -868, 137, -867, 133, -871, 130, -878, 134, -878, 139, -885, 139, -894, 144, -891, 151, -877, 159, -869, 158, -850, 160, -843, 158, -838, 154, -841, 154, -832, 150] }, { b: [-745, 180, -716, 199], p: [-718, 197, -716, 192, -720, 186, -718, 180, -734, 183, -739, 180, -745, 184, -742, 187, -724, 186, -728, 191, -727, 194, -734, 197, -733, 199, -718, 197] }, { b: [-614, 12, -565, 85], p: [-607, 52, -614, 59, -611, 62, -611, 67, -604, 70, -607, 75, -598, 82, -600, 85, -585, 74, -587, 64, -583, 69, -572, 62, -572, 52, -579, 49, -581, 41, -576, 34, -573, 34, -572, 29, -565, 19, -573, 20, -588, 12, -592, 14, -597, 19, -600, 27, -599, 36, -595, 39, -597, 44, -601, 45, -601, 52, -607, 52] }, { b: [-167, 109, -137, 127], p: [-167, 124, -152, 127, -137, 127, -137, 123, -139, 122, -137, 117, -147, 115, -150, 109, -155, 114, -151, 116, -155, 117, -151, 120, -159, 118, -163, 121, -162, 122, -167, 124] }, { b: [-150, 72, -77, 127], p: [-103, 85, -107, 83, -105, 87, -112, 100, -124, 99, -133, 90, -137, 95, -137, 99, -144, 102, -148, 109, -150, 108, -147, 115, -137, 117, -139, 122, -137, 123, -137, 127, -124, 123, -114, 124, -113, 120, -109, 122, -107, 119, -103, 122, -98, 120, -94, 123, -94, 125, -90, 124, -88, 117, -84, 114, -87, 110, -83, 110, -83, 105, -80, 103, -81, 95, -79, 94, -80, 88, -77, 84, -82, 85, -80, 81, -82, 76, -87, 77, -91, 72, -95, 74, -95, 83, -103, 85] }, { b: [-922, 137, -882, 178], p: [-922, 145, -922, 153, -917, 161, -904, 161, -904, 164, -914, 173, -910, 173, -910, 178, -892, 178, -892, 159, -886, 158, -886, 160, -882, 157, -892, 150, -892, 146, -901, 137, -914, 140, -922, 145] }, { b: [204, 381, 208, 385], p: [206, 384, 208, 381, 204, 382, 206, 385, 206, 384] }, { b: [196, 394, 201, 398], p: [201, 394, 199, 395, 196, 398, 199, 398, 198, 397, 201, 394] }, { b: [229, 380, 246, 390], p: [234, 390, 235, 388, 241, 386, 243, 382, 246, 381, 246, 380, 244, 380, 240, 384, 237, 384, 233, 388, 229, 389, 233, 390, 234, 390] }, { b: [266, 376, 271, 378], p: [268, 378, 271, 377, 266, 377, 268, 378] }, { b: [258, 382, 262, 386], p: [261, 382, 259, 382, 260, 384, 258, 386, 262, 385, 261, 382] }, { b: [258, 390, 266, 394], p: [264, 393, 265, 390, 262, 390, 263, 392, 261, 391, 258, 392, 262, 394, 264, 393] }, { b: [277, 359, 282, 364], p: [278, 359, 277, 360, 277, 362, 282, 364, 281, 361, 278, 359] }, { b: [235, 349, 263, 357], p: [239, 355, 242, 356, 241, 355, 243, 354, 257, 353, 258, 351, 263, 353, 262, 350, 248, 349, 245, 352, 236, 353, 236, 355, 237, 357, 239, 355] }, { b: [200, 364, 266, 417], p: [263, 417, 266, 416, 266, 414, 263, 412, 264, 410, 261, 407, 251, 410, 238, 407, 239, 404, 242, 403, 243, 401, 237, 403, 240, 401, 239, 400, 234, 403, 235, 401, 237, 400, 234, 400, 233, 402, 229, 404, 229, 406, 226, 405, 226, 400, 233, 392, 232, 391, 232, 393, 229, 393, 229, 392, 231, 390, 226, 389, 240, 383, 241, 377, 235, 380, 230, 379, 235, 374, 232, 373, 227, 375, 232, 364, 227, 368, 224, 365, 221, 370, 219, 367, 217, 369, 216, 371, 217, 374, 211, 379, 214, 382, 220, 383, 229, 380, 229, 381, 232, 381, 224, 384, 215, 383, 213, 385, 212, 383, 208, 389, 211, 389, 211, 390, 208, 390, 203, 393, 200, 397, 202, 397, 204, 398, 203, 400, 207, 401, 210, 406, 210, 409, 216, 409, 220, 411, 225, 411, 227, 412, 228, 413, 241, 415, 245, 416, 253, 412, 259, 413, 262, 414, 261, 417, 263, 417] }, { b: [-32, 48, 12, 112], p: [-1, 111, -1, 107, 4, 103, 2, 95, 5, 94, 4, 88, 7, 84, 5, 69, 12, 61, 9, 58, 3, 58, -20, 48, -31, 51, -28, 54, -32, 68, -25, 82, -28, 110, -6, 109, -1, 111] }, { b: [59, 473, 150, 549], p: [95, 475, 86, 478, 84, 476, 76, 476, 76, 482, 81, 490, 75, 492, 67, 492, 63, 495, 65, 498, 61, 501, 64, 503, 63, 505, 59, 510, 61, 511, 62, 514, 59, 518, 67, 519, 67, 521, 70, 522, 70, 524, 67, 525, 70, 526, 72, 530, 72, 533, 71, 534, 72, 537, 80, 537, 81, 535, 82, 534, 83, 536, 85, 534, 86, 539, 92, 539, 98, 536, 90, 539, 89, 543, 86, 543, 90, 545, 87, 549, 96, 549, 100, 547, 99, 545, 107, 543, 110, 544, 110, 542, 108, 541, 109, 540, 114, 539, 126, 545, 137, 542, 139, 539, 143, 537, 144, 532, 141, 529, 146, 525, 146, 524, 148, 521, 146, 518, 147, 515, 149, 514, 150, 511, 148, 508, 143, 510, 144, 509, 129, 504, 125, 504, 123, 502, 121, 503, 125, 499, 124, 497, 126, 495, 138, 488, 138, 486, 135, 486, 134, 484, 128, 481, 130, 479, 129, 477, 131, 477, 130, 475, 127, 477, 122, 477, 122, 476, 110, 474, 104, 476, 102, 473, 100, 475, 95, 475] }, { b: [132, 542, 137, 547], p: [137, 544, 137, 543, 134, 542, 132, 544, 132, 545, 134, 547, 137, 544] }, { b: [400, 411, 467, 436], p: [434, 411, 428, 416, 415, 415, 418, 420, 415, 427, 400, 434, 406, 435, 428, 432, 438, 426, 452, 427, 464, 419, 462, 416, 467, 413, 465, 411, 453, 414, 434, 411] }, { b: [-168, 131, -138, 138], p: [-166, 136, -155, 136, -151, 138, -138, 134, -142, 132, -152, 136, -158, 132, -168, 131, -167, 135, -164, 133, -154, 135, -164, 133, -166, 136] }, { b: [87, -39, 145, 23], p: [133, 22, 132, 13, 142, 14, 144, 9, 139, 4, 139, -2, 145, -6, 144, -19, 140, -25, 137, -21, 135, -24, 130, -23, 126, -18, 124, -23, 116, -23, 115, -28, 119, -33, 119, -37, 115, -35, 111, -39, 97, -25, 101, -25, 96, -24, 90, -13, 95, -16, 91, -13, 87, -6, 89, -7, 93, -4, 94, 3, 98, 0, 100, 2, 93, 6, 96, 6, 96, 10, 113, 10, 113, 23, 133, 22] }, { b: [86, 414, 96, 430], p: [95, 428, 96, 422, 92, 414, 88, 416, 89, 417, 86, 419, 87, 421, 86, 424, 88, 426, 93, 427, 94, 430, 95, 428] }, { b: [-48, 423, 81, 511], p: [76, 476, 73, 474, 70, 475, 70, 473, 65, 469, 60, 462, 62, 462, 64, 464, 68, 464, 68, 462, 70, 459, 68, 457, 72, 454, 71, 452, 66, 451, 70, 448, 68, 445, 69, 443, 73, 441, 76, 442, 75, 438, 66, 432, 61, 431, 54, 432, 51, 434, 47, 434, 39, 436, 33, 432, 31, 429, 32, 424, 20, 424, 17, 426, 8, 428, 6, 427, 0, 427, -15, 431, -14, 432, -18, 434, -15, 436, -12, 446, -11, 447, -12, 447, -11, 455, -5, 450, -8, 455, -12, 457, -10, 457, -11, 463, -18, 465, -21, 468, -20, 470, -22, 472, -20, 473, -17, 472, -25, 473, -24, 475, -28, 475, -28, 476, -43, 478, -47, 480, -43, 482, -46, 483, -42, 483, -48, 485, -45, 486, -32, 488, -27, 485, -24, 486, -20, 486, -19, 487, -14, 487, -16, 488, -16, 492, -19, 497, -13, 497, -11, 494, -2, 493, 4, 494, 1, 495, 2, 497, 12, 500, 16, 503, 17, 509, 25, 511, 28, 508, 31, 508, 33, 505, 36, 505, 37, 503, 42, 502, 41, 500, 45, 500, 48, 502, 49, 498, 55, 495, 62, 495, 67, 492, 75, 492, 81, 490, 76, 482, 75, 477, 76, 476] }, { b: [552, -214, 558, -209], p: [558, -213, 554, -213, 553, -209, 557, -209, 558, -213] }, { b: [-612, 144, -608, 149], p: [-608, 145, -611, 145, -612, 148, -608, 145] }, { b: [-546, 21, -517, 58], p: [-546, 23, -540, 36, -544, 41, -545, 49, -539, 58, -529, 54, -521, 47, -520, 44, -518, 46, -517, 41, -527, 24, -530, 22, -538, 24, -541, 21, -546, 23] }, { b: [-1496, -179, -1492, -175], p: [-1493, -177, -1492, -179, -1496, -176, -1493, -177] }, { b: [1640, -224, 1670, -201], p: [1642, -202, 1652, -208, 1670, -223, 1665, -223, 1649, -213, 1641, -201, 1642, -202] }, { b: [1670, -212, 1674, -207], p: [1674, -212, 1671, -207, 1673, -207, 1674, -212] }, { b: [688, -497, 706, -487], p: [692, -491, 696, -490, 695, -493, 706, -492, 704, -494, 698, -494, 703, -496, 701, -497, 692, -495, 688, -497, 690, -487, 692, -491] }, { b: [197, 601, 203, 604], p: [200, 604, 203, 603, 200, 601, 197, 601, 197, 603, 198, 602, 198, 604, 200, 604] }, { b: [206, 598, 315, 701], p: [242, 658, 237, 663, 237, 665, 240, 668, 236, 671, 237, 674, 235, 675, 235, 679, 236, 680, 229, 684, 220, 685, 206, 690, 211, 690, 211, 692, 216, 693, 224, 687, 233, 686, 240, 688, 249, 686, 257, 690, 258, 693, 260, 697, 265, 699, 279, 701, 291, 697, 293, 695, 288, 692, 290, 690, 284, 689, 288, 688, 285, 685, 287, 682, 293, 681, 300, 677, 291, 669, 301, 658, 301, 657, 297, 656, 298, 656, 296, 652, 298, 651, 296, 650, 301, 647, 300, 645, 305, 642, 305, 641, 300, 637, 312, 632, 315, 629, 309, 623, 278, 605, 265, 604, 266, 606, 264, 604, 260, 605, 260, 603, 258, 603, 230, 598, 232, 600, 229, 602, 228, 601, 225, 600, 226, 604, 214, 606, 214, 610, 215, 616, 216, 616, 213, 620, 213, 623, 211, 626, 215, 630, 217, 630, 215, 632, 223, 633, 222, 634, 225, 636, 236, 640, 246, 648, 253, 649, 253, 655, 247, 657, 246, 659, 242, 658] }, { b: [246, 650, 250, 651], p: [248, 650, 246, 650, 250, 650, 248, 650] }, { b: [1785, -170, 1800, -162], p: [1800, -162, 1796, -166, 1799, -165, 1799, -167, 1792, -167, 1787, -170, 1785, -168, 1800, -162] }, { b: [1773, -183, 1787, -173], p: [1783, -174, 1787, -181, 1780, -183, 1773, -181, 1775, -175, 1783, -174] }, { b: [330, 35, 480, 149], p: [353, 55, 347, 67, 339, 75, 330, 80, 333, 84, 341, 86, 343, 105, 346, 109, 349, 109, 351, 118, 357, 126, 361, 128, 365, 143, 373, 145, 376, 141, 379, 149, 384, 144, 391, 146, 408, 141, 424, 125, 418, 117, 418, 110, 429, 110, 427, 106, 428, 102, 440, 90, 470, 80, 480, 80, 449, 49, 435, 48, 419, 40, 411, 40, 408, 43, 395, 35, 381, 36, 369, 44, 360, 45, 357, 53, 353, 55] }, { b: [234, 575, 282, 596], p: [274, 575, 265, 575, 253, 580, 243, 579, 245, 584, 241, 583, 238, 584, 235, 587, 237, 588, 234, 589, 235, 592, 244, 595, 254, 595, 255, 596, 270, 595, 280, 595, 282, 594, 279, 593, 274, 588, 275, 582, 278, 579, 275, 578, 274, 575] }, { b: [219, 579, 233, 586], p: [226, 586, 233, 585, 224, 582, 220, 579, 222, 582, 219, 583, 220, 584, 219, 585, 226, 586] }, { b: [221, 587, 230, 591], p: [229, 588, 225, 587, 224, 589, 221, 589, 226, 591, 229, 590, 230, 588, 229, 588] }, { b: [364, 124, 431, 180], p: [365, 143, 364, 151, 370, 171, 374, 171, 386, 180, 398, 151, 399, 155, 402, 150, 412, 146, 431, 127, 427, 124, 424, 125, 408, 141, 401, 145, 390, 146, 384, 144, 379, 149, 376, 141, 373, 145, 365, 143] }, { b: [399, 156, 404, 159], p: [401, 157, 404, 156, 400, 156, 400, 159, 401, 157] }, { b: [84, 32, 90, 38], p: [87, 38, 89, 36, 87, 32, 85, 33, 87, 38] }, { b: [94, 10, 113, 23], p: [113, 22, 113, 10, 94, 11, 98, 23, 113, 22] }, { b: [-901, 132, -877, 144], p: [-894, 144, -885, 139, -877, 138, -878, 133, -887, 133, -885, 132, -901, 137, -894, 144] }, { b: [247, 220, 369, 317], p: [369, 220, 314, 220, 314, 222, 312, 220, 250, 220, 250, 292, 247, 302, 250, 308, 249, 313, 252, 317, 259, 316, 291, 308, 311, 316, 319, 315, 321, 313, 319, 315, 318, 313, 321, 311, 322, 313, 326, 311, 342, 313, 349, 295, 342, 278, 332, 286, 326, 300, 324, 296, 335, 279, 340, 266, 352, 245, 358, 239, 355, 238, 357, 229, 369, 220] }, { b: [-810, -50, -752, 15], p: [-753, -1, -756, -1, -753, -6, -756, -15, -767, -26, -783, -34, -790, -50, -793, -49, -796, -45, -805, -44, -805, -40, -802, -39, -803, -34, -797, -26, -798, -21, -799, -25, -800, -24, -803, -27, -809, -23, -808, -19, -809, -11, -803, -6, -805, -4, -800, 2, -800, 8, -789, 12, -789, 15, -777, 8, -774, 4, -765, 2, -763, 4, -753, -1] }, { b: [-916, -10, -908, 1], p: [-913, 0, -908, -8, -911, -10, -915, -9, -911, -6, -916, 0, -913, 0] }, { b: [-720, 176, -683, 199], p: [-718, 180, -720, 186, -717, 187, -718, 197, -716, 199, -700, 197, -697, 193, -692, 193, -696, 191, -683, 186, -687, 182, -693, 184, -710, 183, -714, 176, -718, 180] }, { b: [418, 109, 434, 127], p: [432, 115, 429, 110, 418, 110, 418, 117, 424, 125, 427, 124, 431, 127, 434, 121, 425, 116, 432, 115] }, { b: [-728, 598, -114, 836], p: [-300, 820, -258, 820, -320, 820, -251, 820, -245, 820, -215, 820, -231, 820, -299, 820, -251, 820, -243, 817, -229, 820, -211, 819, -215, 814, -231, 808, -196, 816, -175, 814, -154, 818, -114, 815, -145, 810, -142, 809, -145, 808, -168, 806, -159, 804, -165, 803, -194, 803, -202, 800, -201, 798, -194, 797, -194, 793, -190, 792, -211, 787, -210, 786, -217, 777, -209, 779, -195, 777, -193, 776, -207, 776, -202, 774, -184, 773, -183, 769, -226, 767, -215, 763, -199, 761, -194, 755, -195, 752, -222, 751, -210, 751, -208, 749, -210, 747, -209, 746, -200, 750, -193, 743, -211, 741, -220, 742, -218, 745, -220, 746, -223, 743, -221, 740, -204, 738, -206, 735, -223, 733, -242, 738, -247, 736, -255, 739, -248, 735, -261, 733, -273, 734, -265, 732, -276, 731, -241, 734, -220, 729, -223, 721, -241, 725, -246, 730, -267, 727, -248, 729, -247, 725, -252, 724, -220, 717, -225, 714, -218, 715, -215, 705, -224, 705, -224, 709, -227, 704, -233, 705, -240, 706, -246, 712, -271, 716, -258, 715, -257, 713, -267, 710, -284, 710, -280, 708, -291, 704, -265, 704, -276, 700, -274, 700, -255, 704, -222, 701, -239, 697, -237, 696, -243, 696, -265, 687, -310, 681, -323, 684, -322, 680, -332, 676, -346, 664, -352, 662, -359, 664, -356, 661, -378, 656, -380, 657, -373, 663, -382, 664, -378, 663, -381, 659, -385, 660, -382, 657, -402, 656, -396, 653, -411, 650, -402, 645, -408, 642, -416, 643, -406, 641, -405, 637, -414, 631, -422, 632, -416, 630, -419, 627, -429, 627, -422, 626, -423, 622, -421, 619, -426, 617, -423, 617, -430, 605, -439, 606, -432, 604, -431, 601, -440, 600, -437, 599, -439, 598, -444, 599, -442, 603, -446, 600, -454, 602, -448, 607, -454, 604, -460, 606, -459, 612, -469, 608, -482, 608, -478, 610, -484, 610, -493, 616, -494, 619, -488, 621, -496, 620, -496, 622, -503, 625, -498, 630, -504, 628, -515, 636, -515, 640, -503, 642, -517, 642, -507, 647, -500, 644, -501, 647, -510, 652, -507, 648, -513, 648, -519, 642, -525, 653, -511, 658, -526, 655, -532, 656, -531, 660, -534, 660, -512, 669, -536, 662, -534, 666, -524, 669, -537, 670, -538, 674, -525, 678, -506, 675, -512, 677, -510, 678, -523, 678, -537, 675, -532, 682, -516, 681, -512, 684, -534, 683, -530, 686, -511, 686, -508, 688, -512, 687, -511, 691, -503, 692, -511, 692, -503, 700, -523, 701, -545, 707, -528, 708, -507, 704, -518, 710, -510, 710, -531, 713, -518, 717, -534, 716, -531, 718, -538, 723, -537, 724, -539, 723, -535, 719, -540, 717, -540, 715, -556, 716, -553, 721, -548, 724, -556, 722, -553, 724, -556, 725, -549, 726, -547, 729, -557, 730, -553, 733, -561, 736, -558, 738, -562, 741, -572, 741, -563, 745, -586, 754, -583, 755, -585, 757, -633, 764, -671, 762, -668, 760, -683, 761, -695, 764, -681, 767, -699, 768, -697, 770, -706, 768, -712, 771, -681, 774, -664, 773, -663, 775, -668, 777, -694, 775, -706, 777, -701, 778, -713, 778, -728, 782, -716, 786, -658, 792, -648, 800, -642, 801, -668, 801, -672, 803, -645, 810, -631, 809, -632, 811, -630, 812, -614, 811, -611, 814, -612, 817, -604, 819, -566, 814, -593, 820, -545, 820, -537, 820, -536, 817, -530, 819, -530, 820, -509, 819, -495, 819, -510, 820, -500, 820, -447, 818, -443, 820, -456, 820, -414, 820, -465, 820, -430, 820, -413, 820, -404, 820, -382, 820, -379, 820, -387, 820, -300, 820] }, { b: [-549, 693, -519, 703], p: [-527, 699, -519, 696, -538, 693, -542, 694, -537, 695, -538, 695, -549, 697, -548, 699, -543, 699, -548, 701, -544, 703, -527, 699] }, { b: [-513, 695, -507, 699], p: [-510, 696, -513, 699, -507, 698, -510, 696] }, { b: [-540, 710, -534, 713], p: [-535, 710, -540, 711, -536, 713, -535, 710] }, { b: [-562, 726, -550, 728], p: [-550, 728, -556, 726, -562, 727, -550, 728] }, { b: [-725, 773, -714, 775], p: [-717, 773, -725, 774, -714, 774, -717, 773] }, { b: [-280, 705, -253, 710], p: [-254, 709, -254, 707, -262, 705, -280, 705, -276, 709, -254, 709] }, { b: [-191, 797, -174, 801], p: [-176, 798, -191, 799, -175, 800, -176, 798] }, { b: [-193, 779, -189, 784], p: [-190, 780, -193, 783, -189, 784, -190, 780] }, { b: [-191, 760, -186, 767], p: [-186, 760, -191, 764, -191, 767, -187, 766, -186, 760] }, { b: [-189, 750, -174, 754], p: [-180, 754, -174, 750, -189, 751, -189, 753, -180, 754] }, { b: [-182, 776, -176, 779], p: [-180, 776, -182, 777, -177, 779, -180, 776] }, { b: [-468, 607, -462, 609], p: [-463, 608, -468, 608, -462, 609, -463, 608] }, { b: [-72, 620, -66, 623], p: [-66, 622, -67, 621, -68, 621, -67, 620, -72, 623, -66, 622] }, { b: [110, 548, 126, 561], p: [126, 558, 122, 555, 124, 553, 121, 552, 121, 548, 119, 548, 117, 552, 113, 552, 110, 557, 113, 558, 116, 560, 118, 557, 119, 560, 122, 561, 126, 561, 126, 558] }, { b: [81, 548, 109, 577], p: [97, 548, 87, 549, 86, 554, 81, 556, 82, 566, 87, 565, 89, 567, 92, 567, 93, 570, 91, 570, 88, 567, 85, 567, 83, 568, 86, 571, 94, 572, 100, 576, 106, 577, 105, 576, 105, 572, 103, 570, 103, 566, 109, 564, 108, 562, 104, 563, 102, 559, 99, 558, 100, 558, 96, 555, 97, 553, 95, 550, 97, 550, 97, 548] }, { b: [99, 550, 108, 556], p: [106, 556, 108, 553, 106, 551, 100, 552, 99, 554, 99, 555, 106, 556] }, { b: [110, 546, 118, 550], p: [114, 549, 117, 548, 118, 547, 115, 546, 110, 548, 111, 549, 114, 549] }, { b: [121, 549, 125, 551], p: [125, 550, 121, 549, 123, 551, 125, 550] }, { b: [147, 550, 151, 553], p: [151, 550, 147, 551, 147, 552, 151, 551, 151, 550] }, { b: [121, 486, 188, 510], p: [188, 495, 182, 493, 181, 491, 178, 489, 171, 488, 170, 486, 165, 488, 161, 488, 150, 490, 147, 486, 142, 486, 127, 494, 124, 497, 125, 499, 121, 503, 123, 502, 125, 504, 129, 504, 144, 509, 143, 510, 147, 508, 150, 509, 150, 510, 160, 506, 164, 506, 162, 504, 166, 501, 170, 502, 169, 504, 174, 503, 177, 503, 176, 501, 186, 499, 188, 495] }, { b: [327, 350, 346, 357], p: [340, 351, 335, 350, 334, 352, 327, 352, 329, 352, 329, 354, 336, 354, 346, 357, 339, 353, 340, 351] }, { b: [323, 346, 341, 352], p: [327, 352, 341, 350, 337, 350, 329, 346, 324, 347, 323, 350, 323, 351, 327, 352] }, { b: [-849, 199, -741, 232], p: [-818, 232, -798, 229, -793, 224, -775, 219, -769, 213, -757, 211, -757, 207, -749, 207, -742, 202, -751, 199, -777, 199, -771, 204, -772, 206, -781, 208, -787, 216, -794, 216, -812, 223, -818, 222, -821, 224, -817, 225, -818, 227, -827, 227, -840, 219, -849, 219, -843, 221, -844, 224, -840, 227, -818, 232] }, { b: [-832, 214, -826, 219], p: [-826, 216, -832, 216, -830, 216, -830, 219, -826, 216] }, { b: [135, 429, 194, 465], p: [136, 455, 144, 455, 146, 457, 148, 455, 153, 455, 153, 457, 157, 459, 156, 462, 162, 464, 163, 465, 167, 464, 178, 458, 184, 458, 189, 459, 190, 454, 194, 452, 191, 452, 191, 449, 189, 449, 187, 451, 178, 451, 169, 453, 165, 452, 163, 450, 160, 452, 158, 452, 157, 448, 161, 445, 163, 441, 173, 434, 176, 430, 176, 429, 169, 434, 160, 435, 152, 442, 151, 443, 155, 443, 150, 446, 149, 451, 145, 453, 143, 453, 139, 448, 136, 451, 136, 455] }, { b: [164, 433, 169, 434], p: [168, 433, 164, 433, 169, 433, 168, 433] }, { b: [143, 446, 145, 452], p: [145, 447, 143, 449, 143, 452, 145, 447] }, { b: [170, 424, 185, 430], p: [184, 426, 185, 424, 170, 430, 178, 429, 184, 426] }, { b: [-86, 44, -25, 107], p: [-80, 102, -75, 104, -70, 101, -67, 107, -63, 107, -61, 102, -56, 104, -46, 97, -32, 99, -27, 95, -25, 82, -32, 66, -28, 52, -32, 54, -33, 51, -53, 52, -51, 51, -75, 44, -75, 58, -86, 65, -83, 70, -85, 76, -82, 76, -80, 81, -82, 85, -77, 84, -80, 88, -79, 94, -81, 95, -80, 102] }, { b: [-859, 81, -826, 112], p: [-826, 96, -829, 94, -827, 89, -830, 83, -829, 81, -833, 87, -835, 87, -833, 84, -836, 85, -837, 92, -846, 96, -850, 101, -853, 103, -849, 98, -851, 96, -856, 99, -858, 103, -857, 107, -859, 109, -856, 112, -839, 107, -836, 109, -826, 96] }, { b: [122, -135, 313, 53], p: [307, -82, 289, -85, 284, -92, 286, -98, 285, -118, 291, -123, 295, -124, 298, -122, 298, -134, 296, -132, 291, -134, 284, -125, 275, -122, 272, -116, 268, -120, 260, -119, 253, -116, 253, -112, 244, -114, 244, -111, 240, -109, 223, -112, 223, -103, 218, -95, 218, -73, 206, -73, 206, -69, 199, -70, 195, -71, 193, -80, 176, -81, 164, -59, 125, -60, 122, -58, 125, -57, 125, -51, 128, -47, 131, -46, 134, -48, 137, -45, 144, -43, 144, -48, 147, -49, 160, -38, 162, -22, 169, -12, 178, -5, 181, 20, 186, 33, 186, 43, 191, 49, 197, 51, 206, 45, 224, 41, 229, 47, 251, 50, 255, 53, 271, 52, 282, 44, 297, 46, 309, 35, 307, 25, 313, 21, 299, 8, 296, -14, 289, -24, 292, -31, 295, -63, 302, -70, 307, -82] }, { b: [111, -50, 186, 37], p: [111, -39, 115, -35, 119, -37, 119, -33, 115, -28, 116, -23, 124, -23, 126, -18, 130, -23, 135, -24, 137, -21, 140, -25, 144, -19, 145, -6, 139, -2, 139, 4, 144, 9, 142, 14, 132, 13, 133, 22, 146, 22, 161, 17, 166, 35, 185, 36, 186, 33, 181, 20, 178, -5, 169, -12, 162, -22, 161, -35, 159, -39, 147, -49, 144, -48, 144, -43, 137, -45, 134, -48, 128, -44, 120, -50, 111, -39] }, { b: [432, -119, 435, -114], p: [435, -119, 432, -118, 433, -114, 435, -119] }, { b: [-790, -42, -669, 124], p: [-713, 119, -720, 117, -727, 108, -734, 92, -728, 91, -724, 82, -725, 75, -720, 70, -701, 70, -694, 61, -675, 62, -679, 45, -673, 34, -679, 28, -672, 24, -669, 14, -671, 12, -674, 21, -679, 17, -682, 20, -682, 17, -698, 17, -699, 11, -693, 11, -692, 6, -701, 6, -701, -1, -696, -5, -694, -12, -700, -42, -703, -38, -707, -38, -701, -27, -710, -22, -729, -24, -737, -12, -742, -10, -748, -2, -763, 4, -765, 2, -774, 4, -777, 8, -790, 16, -786, 18, -786, 24, -778, 27, -771, 39, -775, 42, -773, 47, -775, 55, -772, 58, -775, 62, -774, 66, -779, 72, -778, 77, -775, 76, -772, 80, -774, 86, -768, 79, -769, 86, -756, 94, -755, 102, -757, 101, -748, 111, -743, 110, -744, 108, -741, 113, -733, 113, -717, 124, -713, 123, -713, 119] }, { b: [736, 203, 1348, 536], p: [1080, 215, 1067, 220, 1066, 225, 1068, 228, 1058, 229, 1053, 233, 1039, 225, 1036, 228, 1030, 225, 1025, 228, 1021, 224, 1017, 225, 1015, 223, 1017, 212, 1012, 212, 1011, 218, 1001, 215, 999, 220, 992, 222, 995, 230, 989, 232, 987, 239, 988, 241, 976, 239, 975, 246, 978, 253, 987, 259, 986, 276, 983, 275, 981, 281, 977, 285, 973, 282, 963, 284, 966, 288, 964, 291, 961, 289, 964, 292, 960, 294, 954, 290, 946, 293, 933, 286, 925, 279, 920, 277, 899, 283, 889, 273, 886, 281, 876, 278, 866, 281, 860, 279, 857, 283, 851, 283, 852, 286, 842, 289, 841, 292, 836, 292, 820, 303, 814, 303, 811, 300, 791, 314, 788, 313, 787, 320, 784, 325, 792, 325, 787, 340, 790, 343, 783, 347, 780, 355, 762, 358, 758, 366, 744, 371, 751, 374, 749, 376, 748, 384, 738, 386, 736, 394, 739, 396, 740, 400, 748, 405, 755, 406, 757, 403, 763, 404, 769, 410, 781, 411, 787, 416, 802, 420, 802, 427, 808, 432, 804, 441, 805, 447, 799, 449, 817, 453, 825, 451, 826, 454, 823, 456, 830, 472, 848, 468, 855, 471, 857, 483, 866, 485, 869, 491, 878, 492, 880, 486, 903, 477, 910, 466, 907, 455, 909, 452, 935, 449, 953, 443, 964, 427, 1015, 425, 1022, 422, 1037, 418, 1045, 419, 1045, 417, 1050, 416, 1068, 423, 1093, 424, 1104, 428, 1110, 433, 1119, 437, 1114, 444, 1119, 451, 1136, 447, 1146, 454, 1157, 455, 1166, 463, 1173, 464, 1174, 466, 1199, 467, 1197, 472, 1185, 480, 1178, 480, 1174, 477, 1168, 479, 1159, 477, 1155, 481, 1167, 498, 1179, 495, 1193, 501, 1192, 504, 1208, 521, 1207, 526, 1200, 527, 1210, 533, 1236, 535, 1257, 530, 1263, 524, 1276, 502, 1276, 498, 1295, 494, 1306, 489, 1310, 477, 1325, 477, 1331, 481, 1347, 483, 1348, 477, 1342, 473, 1339, 462, 1331, 451, 1319, 453, 1310, 448, 1313, 434, 1311, 429, 1304, 427, 1305, 425, 1299, 430, 1297, 424, 1289, 420, 1280, 420, 1283, 416, 1281, 414, 1267, 417, 1260, 409, 1243, 399, 1228, 396, 1212, 387, 1211, 389, 1218, 394, 1213, 395, 1223, 405, 1218, 410, 1212, 409, 1205, 402, 1194, 398, 1190, 392, 1178, 391, 1177, 384, 1189, 380, 1191, 372, 1198, 372, 1208, 378, 1216, 375, 1227, 374, 1223, 368, 1219, 370, 1208, 366, 1206, 361, 1202, 362, 1203, 360, 1192, 348, 1203, 343, 1209, 327, 1218, 319, 1218, 317, 1205, 321, 1200, 319, 1207, 320, 1218, 311, 1208, 304, 1202, 302, 1213, 303, 1221, 299, 1215, 295, 1220, 295, 1219, 291, 1214, 291, 1217, 290, 1215, 286, 1216, 283, 1211, 283, 1207, 280, 1200, 266, 1196, 268, 1199, 263, 1191, 261, 1196, 260, 1196, 254, 1192, 255, 1193, 252, 1190, 252, 1187, 246, 1178, 245, 1181, 242, 1174, 236, 1169, 236, 1165, 229, 1140, 225, 1135, 231, 1133, 229, 1136, 222, 1131, 222, 1126, 218, 1124, 220, 1123, 217, 1119, 218, 1116, 216, 1104, 213, 1102, 209, 1105, 205, 1103, 203, 1099, 204, 1097, 209, 1099, 215, 1096, 217, 1091, 214, 1085, 219, 1085, 216, 1080, 215] }, { b: [1086, 182, 1110, 201], p: [1109, 200, 1110, 197, 1100, 184, 1095, 182, 1087, 185, 1087, 193, 1093, 199, 1107, 201, 1109, 200] }, { b: [1139, 223, 1143, 226], p: [1140, 225, 1143, 224, 1139, 224, 1140, 225] }, { b: [-757, -539, -670, -175], p: [-704, -183, -699, -182, -699, -177, -695, -175, -691, -181, -690, -190, -685, -194, -688, -204, -682, -213, -679, -228, -670, -230, -674, -240, -686, -247, -684, -251, -686, -265, -683, -270, -688, -272, -697, -284, -700, -293, -698, -302, -705, -311, -701, -332, -698, -333, -699, -342, -706, -352, -704, -361, -712, -368, -708, -385, -714, -389, -717, -396, -719, -408, -718, -420, -721, -423, -721, -426, -721, -431, -718, -432, -718, -444, -712, -446, -713, -448, -721, -448, -714, -452, -717, -456, -717, -467, -725, -479, -723, -482, -726, -488, -736, -496, -732, -507, -723, -507, -724, -515, -720, -520, -685, -523, -692, -522, -708, -528, -710, -538, -713, -539, -724, -534, -719, -532, -718, -535, -712, -528, -723, -531, -725, -535, -731, -532, -727, -528, -715, -526, -727, -525, -731, -531, -736, -528, -731, -525, -740, -526, -743, -521, -738, -522, -728, -519, -726, -522, -727, -524, -725, -523, -725, -517, -732, -515, -726, -518, -735, -520, -742, -517, -739, -516, -739, -513, -748, -511, -751, -507, -747, -507, -746, -504, -738, -509, -737, -505, -740, -508, -742, -506, -740, -505, -746, -502, -740, -500, -743, -496, -738, -496, -741, -494, -739, -490, -742, -495, -744, -494, -743, -486, -740, -485, -745, -485, -746, -480, -734, -481, -737, -477, -742, -480, -747, -477, -741, -476, -745, -474, -742, -472, -743, -468, -750, -467, -750, -465, -755, -467, -754, -469, -757, -467, -749, -462, -751, -459, -742, -458, -740, -454, -740, -461, -744, -462, -740, -462, -737, -458, -738, -466, -736, -459, -737, -455, -729, -455, -734, -451, -727, -446, -733, -442, -731, -433, -728, -430, -728, -423, -724, -424, -725, -420, -728, -419, -723, -415, -737, -417, -740, -410, -732, -392, -737, -373, -732, -372, -722, -351, -715, -327, -717, -308, -713, -297, -715, -289, -706, -263, -704, -236, -706, -233, -701, -215, -704, -183] }, { b: [-719, -549, -686, -525], p: [-686, -527, -687, -549, -719, -546, -708, -543, -703, -545, -709, -541, -705, -536, -705, -541, -693, -546, -690, -544, -702, -539, -694, -534, -703, -534, -704, -531, -701, -529, -704, -528, -699, -528, -694, -525, -686, -527] }, { b: [-683, -553, -671, -549], p: [-671, -552, -681, -552, -683, -550, -671, -552] }, { b: [-744, -434, -734, -418], p: [-738, -433, -744, -432, -740, -418, -735, -419, -734, -422, -738, -426, -734, -429, -738, -433] }, { b: [-756, -500, -745, -487], p: [-745, -491, -746, -500, -749, -497, -747, -494, -750, -498, -755, -498, -749, -487, -745, -488, -745, -491] }, { b: [-756, -488, -752, -480], p: [-755, -488, -756, -486, -754, -480, -752, -486, -755, -488] }, { b: [-747, -534, -731, -527], p: [-744, -529, -731, -534, -747, -527, -744, -529] }, { b: [-752, -486, -746, -478], p: [-746, -486, -749, -486, -752, -480, -748, -479, -746, -486] }, { b: [-738, -541, -722, -534], p: [-729, -535, -722, -538, -729, -541, -728, -539, -732, -540, -738, -535, -729, -535] }, { b: [-751, -523, -745, -516], p: [-748, -516, -745, -520, -747, -523, -751, -518, -748, -516] }, { b: [-700, -557, -680, -549], p: [-697, -549, -685, -550, -686, -552, -680, -556, -692, -552, -694, -553, -692, -555, -695, -554, -700, -551, -697, -549] }, { b: [-722, -544, -710, -539], p: [-714, -540, -710, -542, -719, -543, -722, -540, -714, -540] }, { b: [-746, -453, -737, -441], p: [-737, -444, -740, -446, -738, -453, -741, -453, -746, -446, -740, -441, -737, -444] }, { b: [-734, -449, -728, -443], p: [-730, -448, -734, -448, -733, -444, -728, -445, -730, -448] }, { b: [-756, -492, -751, -488], p: [-751, -488, -756, -492, -756, -489, -751, -488] }, { b: [-753, -516, -746, -512], p: [-746, -513, -753, -516, -752, -513, -746, -513] }, { b: [-754, -504, -748, -500], p: [-751, -503, -754, -503, -753, -500, -749, -501, -751, -503] }, { b: [-747, -458, -742, -452], p: [-743, -457, -747, -457, -743, -452, -743, -457] }, { b: [-714, -552, -703, -548], p: [-710, -549, -703, -551, -714, -549, -710, -549] }, { b: [134, 75, 240, 234], p: [240, 195, 240, 157, 229, 155, 229, 152, 224, 146, 225, 142, 221, 138, 222, 133, 218, 128, 224, 125, 226, 116, 229, 113, 229, 109, 225, 110, 218, 106, 216, 102, 203, 91, 190, 89, 191, 87, 186, 80, 176, 80, 168, 76, 165, 79, 160, 75, 155, 75, 151, 86, 140, 97, 142, 100, 157, 100, 151, 106, 148, 125, 145, 130, 141, 131, 134, 144, 155, 169, 157, 199, 160, 203, 152, 215, 150, 230, 160, 234, 240, 195] }, { b: [144, 23, 274, 110], p: [241, 87, 243, 83, 249, 81, 253, 74, 264, 66, 265, 61, 271, 57, 274, 51, 255, 53, 251, 50, 229, 47, 224, 41, 206, 45, 195, 51, 186, 43, 186, 35, 175, 37, 166, 35, 162, 23, 161, 29, 151, 38, 147, 46, 144, 61, 155, 75, 160, 75, 165, 79, 168, 76, 176, 80, 186, 80, 191, 87, 189, 89, 206, 93, 220, 108, 229, 109, 236, 98, 235, 88, 241, 87] }, { b: [-1331, 532, -1317, 542], p: [-1327, 541, -1322, 540, -1325, 537, -1317, 541, -1320, 533, -1327, 533, -1324, 533, -1328, 535, -1331, 540, -1327, 541] }, { b: [-1325, 522, -1311, 532], p: [-1318, 532, -1316, 529, -1320, 529, -1315, 527, -1316, 526, -1312, 522, -1325, 531, -1318, 532] }, { b: [-1284, 483, -1233, 509], p: [-1272, 506, -1255, 503, -1248, 495, -1239, 491, -1233, 484, -1250, 487, -1248, 492, -1255, 490, -1259, 494, -1266, 494, -1261, 497, -1271, 499, -1272, 501, -1279, 501, -1279, 504, -1275, 504, -1275, 506, -1284, 507, -1279, 509, -1272, 506] }, { b: [-1410, 417, -557, 720], p: [-1300, 559, -1301, 561, -1318, 566, -1334, 584, -1355, 598, -1363, 596, -1366, 592, -1374, 589, -1376, 592, -1392, 601, -1391, 603, -1410, 603, -1410, 697, -1392, 695, -1353, 687, -1359, 691, -1345, 695, -1344, 697, -1339, 695, -1342, 693, -1307, 701, -1295, 701, -1327, 693, -1334, 688, -1332, 687, -1333, 688, -1326, 688, -1327, 691, -1318, 694, -1311, 695, -1310, 692, -1301, 697, -1289, 700, -1292, 698, -1289, 698, -1277, 703, -1282, 704, -1280, 706, -1257, 694, -1252, 694, -1253, 697, -1246, 702, -1241, 697, -1243, 694, -1235, 694, -1230, 698, -1217, 698, -1172, 689, -1154, 689, -1140, 684, -1154, 679, -1151, 678, -1124, 677, -1101, 680, -1080, 673, -1085, 671, -1073, 664, -1077, 670, -1072, 669, -1080, 678, -1057, 686, -1077, 682, -1087, 683, -1083, 686, -1062, 689, -1045, 681, -1035, 681, -1023, 677, -984, 678, -986, 681, -975, 676, -971, 678, -982, 679, -986, 684, -974, 685, -964, 683, -967, 680, -960, 682, -964, 675, -954, 670, -964, 670, -958, 666, -960, 669, -954, 669, -953, 673, -957, 677, -955, 680, -934, 686, -939, 690, -946, 688, -941, 691, -943, 693, -936, 694, -937, 692, -935, 695, -960, 698, -966, 702, -959, 705, -965, 708, -964, 712, -956, 713, -954, 715, -959, 716, -946, 720, -930, 713, -930, 709, -916, 702, -923, 702, -925, 701, -920, 700, -929, 697, -904, 695, -912, 693, -905, 689, -906, 685, -902, 683, -893, 693, -880, 688, -878, 683, -883, 683, -883, 679, -874, 672, -866, 675, -857, 687, -849, 688, -851, 688, -849, 691, -854, 692, -855, 698, -824, 696, -828, 695, -814, 692, -820, 689, -813, 687, -826, 684, -813, 675, -815, 671, -834, 664, -845, 670, -851, 669, -842, 667, -839, 662, -856, 666, -867, 665, -860, 661, -875, 653, -898, 659, -914, 659, -899, 658, -890, 653, -870, 652, -881, 642, -891, 640, -900, 641, -899, 640, -902, 640, -902, 637, -908, 636, -937, 641, -936, 639, -922, 637, -925, 636, -918, 637, -907, 633, -908, 630, -924, 628, -919, 626, -926, 625, -928, 623, -925, 622, -932, 624, -929, 622, -936, 619, -933, 618, -939, 615, -948, 605, -950, 591, -943, 587, -943, 583, -941, 587, -932, 587, -924, 573, -928, 569, -906, 572, -888, 568, -875, 560, -857, 556, -852, 553, -854, 551, -839, 553, -824, 551, -822, 548, -824, 542, -821, 538, -823, 530, -816, 524, -818, 522, -807, 518, -804, 514, -809, 511, -801, 513, -793, 508, -797, 513, -793, 516, -789, 512, -787, 515, -790, 518, -784, 523, -791, 537, -790, 540, -797, 547, -778, 553, -765, 564, -766, 572, -769, 578, -785, 587, -777, 597, -773, 596, -773, 600, -776, 601, -775, 605, -778, 606, -776, 608, -782, 608, -775, 616, -780, 618, -781, 623, -774, 626, -746, 621, -737, 625, -727, 621, -728, 618, -722, 618, -720, 617, -722, 616, -716, 616, -719, 614, -714, 612, -700, 609, -695, 610, -698, 605, -697, 601, -707, 600, -697, 599, -697, 593, -693, 593, -695, 589, -702, 588, -684, 587, -684, 582, -690, 579, -684, 581, -680, 585, -681, 581, -678, 584, -677, 580, -664, 588, -660, 584, -660, 588, -654, 591, -657, 592, -655, 595, -650, 594, -654, 598, -650, 598, -652, 599, -648, 603, -645, 603, -648, 600, -643, 601, -642, 597, -638, 595, -639, 594, -634, 592, -640, 591, -632, 591, -633, 589, -629, 587, -635, 583, -626, 585, -633, 580, -625, 582, -620, 579, -620, 576, -625, 575, -613, 570, -614, 567, -625, 568, -614, 564, -617, 562, -614, 562, -615, 560, -603, 558, -602, 555, -606, 551, -598, 553, -594, 552, -598, 548, -593, 552, -588, 548, -580, 549, -574, 546, -604, 537, -601, 535, -603, 533, -579, 541, -583, 542, -574, 542, -571, 538, -575, 536, -573, 535, -565, 538, -560, 535, -558, 526, -563, 525, -557, 525, -560, 524, -557, 522, -570, 515, -585, 513, -601, 503, -664, 502, -669, 500, -674, 493, -683, 492, -697, 482, -710, 485, -698, 481, -713, 468, -743, 455, -740, 453, -754, 448, -768, 436, -788, 436, -792, 435, -790, 428, -827, 417, -831, 421, -825, 426, -821, 436, -826, 453, -836, 458, -836, 461, -840, 461, -841, 465, -846, 465, -849, 469, -884, 483, -895, 480, -909, 482, -915, 481, -930, 486, -946, 487, -949, 493, -952, 494, -952, 490, -1231, 490, -1232, 493, -1229, 494, -1233, 493, -1232, 497, -1235, 494, -1240, 496, -1236, 497, -1239, 497, -1238, 501, -1243, 498, -1248, 500, -1251, 504, -1249, 509, -1251, 505, -1261, 505, -1264, 506, -1259, 507, -1265, 507, -1265, 511, -1271, 509, -1277, 512, -1274, 516, -1267, 517, -1277, 515, -1278, 522, -1272, 524, -1267, 521, -1272, 525, -1270, 528, -1281, 518, -1284, 522, -1279, 525, -1283, 524, -1281, 529, -1284, 528, -1292, 535, -1289, 537, -1279, 533, -1287, 536, -1288, 537, -1285, 539, -1290, 538, -1296, 533, -1303, 537, -1300, 541, -1296, 542, -1304, 544, -1296, 555, -1298, 556, -1300, 551, -1300, 559] }, { b: [-1133, 783, -1093, 788], p: [-1098, 787, -1094, 784, -1133, 783, -1109, 787, -1098, 787] }, { b: [-1133, 773, -1096, 781], p: [-1105, 781, -1096, 781, -1109, 778, -1102, 778, -1102, 775, -1120, 773, -1132, 775, -1133, 778, -1105, 781] }, { b: [-1229, 758, -1155, 775], p: [-1156, 774, -1163, 771, -1158, 769, -1163, 769, -1159, 767, -1170, 765, -1172, 763, -1180, 764, -1179, 768, -1188, 765, -1186, 764, -1190, 761, -1196, 763, -1197, 761, -1195, 760, -1199, 759, -1204, 758, -1208, 762, -1224, 759, -1229, 761, -1191, 773, -1168, 773, -1170, 775, -1165, 775, -1156, 774] }, { b: [-1176, 744, -1055, 768], p: [-1083, 761, -1077, 760, -1080, 758, -1072, 759, -1069, 757, -1067, 760, -1059, 760, -1055, 757, -1061, 751, -1088, 751, -1125, 744, -1144, 747, -1110, 752, -1137, 751, -1139, 753, -1135, 754, -1140, 754, -1145, 753, -1145, 751, -1157, 750, -1176, 753, -1151, 757, -1172, 756, -1150, 759, -1167, 760, -1162, 762, -1148, 762, -1158, 763, -1150, 765, -1127, 762, -1111, 755, -1091, 755, -1089, 757, -1099, 759, -1094, 761, -1103, 764, -1088, 768, -1085, 767, -1086, 766, -1081, 762, -1083, 761] }, { b: [-1190, 685, -1009, 734], p: [-1145, 726, -1136, 727, -1131, 730, -1113, 727, -1119, 724, -1117, 723, -1102, 727, -1107, 730, -1100, 730, -1088, 726, -1082, 717, -1078, 716, -1073, 719, -1077, 721, -1082, 732, -1079, 732, -1080, 733, -1065, 732, -1054, 728, -1044, 716, -1045, 711, -1036, 706, -1011, 701, -1009, 698, -1022, 698, -1026, 696, -1034, 697, -1030, 695, -1031, 692, -1022, 695, -1018, 692, -1029, 688, -1051, 689, -1050, 691, -1061, 692, -1067, 694, -1074, 690, -1095, 687, -1130, 685, -1136, 688, -1137, 692, -1165, 694, -1172, 701, -1116, 703, -1138, 707, -1176, 706, -1184, 710, -1153, 715, -1179, 714, -1182, 715, -1177, 717, -1190, 718, -1189, 720, -1182, 723, -1184, 725, -1166, 731, -1142, 733, -1141, 729, -1145, 726] }, { b: [-1258, 711, -1154, 745], p: [-1197, 741, -1175, 742, -1154, 735, -1190, 727, -1202, 722, -1206, 715, -1228, 711, -1240, 717, -1258, 720, -1250, 726, -1250, 728, -1246, 729, -1248, 731, -1238, 738, -1247, 743, -1215, 745, -1196, 742, -1197, 741] }, { b: [-917, 762, -612, 831], p: [-695, 820, -664, 820, -685, 820, -649, 820, -635, 820, -636, 820, -631, 820, -632, 820, -612, 820, -687, 813, -648, 815, -696, 804, -707, 805, -703, 802, -721, 801, -706, 801, -714, 798, -744, 799, -747, 798, -732, 796, -769, 795, -745, 792, -745, 791, -786, 791, -744, 787, -764, 785, -752, 783, -760, 780, -780, 779, -781, 775, -785, 774, -817, 775, -813, 774, -821, 773, -795, 772, -792, 769, -780, 769, -783, 766, -808, 762, -810, 765, -825, 767, -822, 765, -839, 765, -842, 767, -843, 764, -865, 766, -867, 764, -875, 766, -875, 764, -884, 764, -885, 768, -885, 764, -896, 765, -895, 768, -886, 771, -868, 772, -877, 774, -880, 778, -868, 779, -845, 774, -836, 774, -826, 780, -838, 775, -849, 775, -853, 776, -855, 779, -842, 782, -849, 782, -848, 785, -856, 781, -862, 781, -859, 783, -876, 782, -868, 788, -818, 790, -844, 790, -846, 791, -836, 791, -864, 798, -865, 803, -837, 802, -805, 796, -801, 797, -810, 797, -830, 803, -769, 809, -787, 810, -769, 814, -810, 807, -851, 805, -866, 806, -833, 811, -858, 810, -877, 807, -893, 809, -849, 813, -896, 810, -900, 811, -892, 813, -897, 813, -894, 814, -876, 815, -903, 814, -906, 814, -898, 816, -917, 816, -881, 820, -850, 820, -866, 820, -849, 820, -794, 819, -824, 820, -817, 820, -821, 820, -808, 820, -812, 820, -810, 820, -787, 820, -802, 820, -799, 820, -775, 820, -760, 820, -756, 820, -771, 820, -744, 820, -727, 820, -734, 820, -695, 820] }, { b: [-963, 775, -931, 778], p: [-955, 778, -931, 777, -938, 775, -963, 776, -955, 778] }, { b: [-966, 746, -935, 756], p: [-935, 750, -936, 747, -945, 746, -966, 751, -960, 754, -949, 756, -939, 754, -935, 750] }, { b: [-1027, 713, -964, 739], p: [-1e3, 739, -992, 737, -971, 738, -970, 737, -976, 735, -973, 734, -984, 730, -976, 730, -971, 726, -965, 727, -965, 724, -968, 723, -966, 718, -976, 716, -983, 719, -982, 714, -992, 714, -1006, 722, -1027, 728, -1022, 731, -1013, 727, -1001, 729, -1005, 732, -998, 732, -1015, 735, -1005, 734, -1010, 738, -1e3, 739] }, { b: [-872, 631, -803, 659], p: [-849, 653, -845, 655, -821, 646, -817, 642, -819, 640, -808, 641, -803, 638, -810, 635, -833, 641, -846, 633, -854, 631, -858, 637, -872, 636, -863, 641, -864, 646, -858, 658, -852, 658, -849, 653] }, { b: [-1028, 750, -973, 767], p: [-977, 765, -975, 761, -979, 758, -974, 757, -973, 754, -979, 754, -977, 752, -981, 752, -980, 750, -1002, 750, -1005, 752, -1001, 752, -1007, 753, -992, 757, -1028, 756, -1021, 759, -1010, 758, -1019, 761, -1016, 762, -1021, 763, -1018, 765, -999, 759, -997, 760, -1001, 761, -995, 761, -1009, 765, -1001, 766, -989, 765, -990, 766, -987, 767, -977, 765] }, { b: [-1056, 778, -990, 794], p: [-1034, 793, -1026, 789, -1017, 791, -1e3, 787, -996, 786, -998, 783, -990, 780, -1e3, 778, -1011, 782, -1045, 783, -1050, 785, -1036, 785, -1040, 786, -1034, 787, -1042, 788, -1039, 789, -1042, 790, -1049, 788, -1047, 790, -1056, 791, -1054, 793, -1034, 793] }, { b: [-968, 782, -850, 814], p: [-919, 811, -906, 806, -892, 805, -889, 802, -882, 801, -886, 803, -885, 804, -877, 804, -879, 801, -870, 799, -873, 796, -856, 796, -850, 793, -876, 787, -879, 788, -878, 790, -880, 790, -883, 787, -880, 785, -887, 786, -888, 782, -900, 786, -895, 782, -914, 782, -928, 785, -919, 785, -933, 786, -936, 788, -932, 788, -942, 790, -913, 794, -951, 793, -957, 794, -944, 797, -959, 797, -968, 801, -943, 802, -964, 803, -956, 804, -962, 806, -959, 807, -939, 806, -955, 808, -953, 810, -932, 811, -942, 813, -919, 811] }, { b: [-969, 745, -794, 771], p: [-943, 769, -932, 768, -935, 764, -913, 767, -905, 765, -914, 765, -893, 763, -914, 762, -893, 758, -896, 756, -889, 755, -886, 757, -860, 754, -839, 758, -822, 758, -797, 754, -795, 753, -804, 750, -794, 749, -803, 749, -801, 748, -803, 746, -819, 745, -829, 746, -835, 749, -833, 748, -835, 746, -844, 745, -884, 745, -883, 748, -885, 748, -896, 746, -909, 748, -915, 747, -924, 753, -921, 757, -922, 758, -931, 764, -953, 763, -960, 765, -957, 766, -969, 768, -964, 768, -968, 770, -958, 771, -943, 769] }, { b: [-983, 778, -949, 788], p: [-962, 785, -949, 784, -953, 782, -949, 781, -970, 778, -977, 781, -969, 782, -980, 783, -983, 788, -962, 785] }, { b: [-956, 720, -904, 742], p: [-932, 742, -904, 739, -921, 728, -942, 728, -935, 724, -941, 720, -952, 720, -956, 729, -956, 737, -947, 737, -952, 739, -950, 740, -932, 742] }, { b: [-996, 685, -953, 699], p: [-974, 696, -953, 688, -966, 685, -996, 690, -985, 693, -985, 696, -980, 695, -983, 697, -981, 698, -974, 696] }, { b: [-615, 456, -598, 470], p: [-611, 459, -609, 460, -611, 457, -607, 458, -603, 463, -598, 460, -607, 456, -615, 457, -614, 462, -605, 470, -605, 463, -611, 459] }, { b: [-747, 435, -610, 493], p: [-671, 452, -678, 457, -678, 471, -683, 474, -689, 472, -692, 475, -700, 467, -703, 459, -709, 453, -713, 453, -715, 450, -747, 450, -736, 454, -732, 460, -721, 466, -705, 470, -688, 484, -655, 493, -646, 491, -642, 489, -645, 488, -643, 485, -653, 480, -659, 482, -667, 480, -656, 477, -647, 477, -653, 471, -648, 471, -645, 462, -628, 456, -620, 459, -614, 456, -615, 454, -610, 453, -636, 447, -636, 445, -643, 445, -643, 443, -655, 435, -661, 438, -662, 441, -659, 446, -661, 445, -644, 453, -641, 450, -634, 454, -649, 454, -643, 458, -646, 459, -648, 456, -659, 452, -660, 454, -664, 451, -671, 452] }, { b: [-594, 466, -527, 516], p: [-555, 515, -560, 513, -558, 510, -568, 496, -562, 501, -562, 499, -555, 500, -561, 496, -552, 495, -554, 491, -545, 495, -544, 493, -536, 493, -536, 491, -542, 488, -537, 487, -541, 484, -530, 486, -539, 480, -536, 480, -539, 478, -537, 476, -529, 481, -532, 475, -528, 478, -527, 475, -531, 467, -536, 466, -536, 471, -542, 469, -539, 474, -542, 479, -545, 474, -558, 469, -559, 470, -548, 477, -556, 475, -561, 475, -559, 478, -568, 476, -593, 476, -593, 479, -583, 485, -592, 486, -587, 486, -584, 491, -580, 490, -582, 494, -578, 495, -579, 497, -570, 510, -560, 516, -555, 515] }, { b: [-900, 619, -613, 739], p: [-866, 710, -848, 710, -847, 716, -859, 720, -853, 722, -843, 720, -857, 727, -853, 730, -843, 728, -855, 731, -834, 736, -816, 737, -803, 728, -812, 723, -806, 725, -809, 719, -799, 722, -801, 723, -798, 724, -790, 723, -790, 720, -786, 719, -789, 721, -787, 724, -775, 722, -784, 726, -773, 727, -751, 723, -759, 717, -751, 721, -743, 720, -743, 718, -752, 717, -747, 717, -750, 712, -745, 716, -739, 718, -737, 717, -742, 714, -737, 716, -732, 713, -733, 715, -729, 717, -716, 715, -712, 713, -726, 708, -707, 711, -708, 708, -719, 704, -713, 705, -714, 701, -710, 706, -701, 708, -685, 706, -685, 704, -701, 700, -688, 702, -690, 700, -687, 699, -679, 703, -672, 698, -693, 695, -667, 693, -690, 691, -678, 690, -679, 688, -693, 689, -667, 684, -670, 683, -669, 681, -662, 683, -665, 679, -659, 681, -655, 680, -654, 677, -654, 679, -650, 680, -650, 678, -638, 676, -646, 673, -630, 672, -637, 668, -621, 670, -613, 666, -621, 666, -616, 664, -619, 663, -626, 664, -620, 660, -626, 660, -624, 658, -627, 656, -635, 659, -637, 657, -633, 656, -634, 652, -636, 649, -643, 652, -643, 654, -646, 651, -654, 658, -644, 663, -658, 660, -657, 662, -661, 661, -670, 666, -673, 666, -672, 663, -679, 665, -672, 660, -674, 659, -687, 662, -682, 661, -679, 658, -679, 656, -671, 654, -673, 653, -667, 648, -666, 650, -662, 647, -659, 649, -654, 647, -653, 646, -655, 645, -651, 644, -656, 643, -647, 640, -648, 639, -644, 637, -647, 632, -652, 638, -647, 629, -652, 629, -651, 626, -667, 633, -667, 631, -679, 637, -677, 634, -689, 637, -660, 622, -663, 619, -713, 631, -720, 634, -714, 636, -725, 638, -735, 644, -733, 646, -741, 644, -747, 648, -749, 648, -747, 645, -769, 642, -782, 646, -781, 650, -774, 652, -773, 655, -758, 652, -755, 648, -754, 650, -758, 653, -736, 655, -744, 662, -722, 673, -733, 684, -738, 684, -739, 687, -744, 686, -749, 688, -749, 691, -766, 687, -766, 690, -756, 692, -765, 695, -762, 697, -771, 696, -769, 698, -776, 698, -778, 702, -791, 706, -794, 704, -788, 702, -791, 699, -817, 701, -809, 697, -816, 699, -858, 700, -863, 701, -864, 705, -879, 703, -888, 705, -895, 711, -871, 710, -897, 714, -900, 719, -897, 722, -898, 725, -887, 734, -868, 738, -850, 738, -867, 728, -863, 725, -862, 719, -850, 714, -866, 710] }, { b: [-645, 491, -617, 499], p: [-618, 491, -630, 492, -645, 499, -629, 497, -618, 491] }, { b: [-644, 460, -620, 471], p: [-638, 465, -620, 464, -628, 460, -630, 463, -636, 462, -644, 467, -640, 471, -641, 468, -638, 465] }, { b: [-839, 622, -819, 630], p: [-820, 630, -821, 627, -830, 622, -837, 622, -839, 624, -834, 629, -820, 630] }, { b: [-803, 616, -793, 624], p: [-795, 624, -793, 622, -797, 616, -803, 618, -802, 622, -795, 624] }, { b: [-773, 672, -751, 683], p: [-757, 683, -751, 681, -751, 675, -754, 674, -769, 672, -773, 677, -767, 683, -757, 683] }, { b: [-809, 728, -761, 738], p: [-795, 737, -772, 735, -761, 729, -795, 728, -808, 733, -809, 737, -795, 737] }, { b: [-820, 527, -807, 532], p: [-807, 527, -820, 530, -811, 532, -807, 527] }, { b: [-800, 558, -789, 566], p: [-789, 563, -792, 559, -792, 562, -795, 559, -798, 558, -795, 561, -800, 559, -795, 565, -795, 562, -793, 566, -789, 563] }, { b: [-912, 772, -897, 777], p: [-898, 773, -910, 773, -912, 776, -902, 776, -897, 774, -898, 773] }, { b: [-1061, 771, -1045, 778], p: [-1046, 771, -1052, 772, -1061, 777, -1053, 776, -1045, 773, -1046, 771] }, { b: [-1001, 797, -988, 801], p: [-988, 800, -989, 797, -1001, 800, -988, 800] }, { b: [-1069, 729, -1046, 738], p: [-1053, 729, -1069, 735, -1055, 738, -1046, 736, -1046, 733, -1053, 729] }, { b: [-1044, 758, -1020, 763], p: [-1022, 760, -1020, 759, -1033, 758, -1030, 759, -1044, 761, -1027, 763, -1022, 760] }, { b: [-1046, 763, -1030, 767], p: [-1040, 766, -1030, 764, -1043, 763, -1046, 766, -1040, 766] }, { b: [-1194, 755, -1175, 761], p: [-1183, 756, -1194, 756, -1175, 761, -1183, 756] }, { b: [-1150, 777, -1136, 781], p: [-1138, 778, -1150, 780, -1143, 781, -1136, 778, -1138, 778] }, { b: [-1305, 532, -1298, 536], p: [-1298, 532, -1305, 535, -1299, 534, -1298, 532] }, { b: [-1292, 523, -1285, 533], p: [-1286, 529, -1287, 523, -1287, 528, -1292, 530, -1290, 533, -1286, 529] }, { b: [-740, 454, -735, 457], p: [-736, 455, -740, 454, -735, 457, -736, 455] }, { b: [-650, 624, -644, 626], p: [-648, 626, -644, 625, -650, 625, -648, 626] }, { b: [-684, 602, -678, 606], p: [-682, 602, -681, 606, -678, 605, -682, 602] }, { b: [-654, 614, -647, 617], p: [-648, 614, -654, 616, -648, 617, -648, 614] }, { b: [-682, 695, -678, 697], p: [-679, 695, -682, 696, -678, 696, -679, 695] }, { b: [-629, 670, -624, 672], p: [-627, 671, -629, 671, -624, 672, -627, 671] }, { b: [-797, 758, -788, 761], p: [-791, 759, -797, 759, -788, 761, -791, 759] }, { b: [-747, 678, -734, 681], p: [-736, 678, -747, 680, -734, 680, -736, 678] }, { b: [-785, 631, -775, 635], p: [-779, 635, -775, 632, -779, 631, -785, 634, -779, 635] }, { b: [-949, 757, -943, 760], p: [-945, 757, -949, 759, -943, 758, -945, 757] }, { b: [-971, 729, -966, 732], p: [-968, 729, -971, 731, -966, 731, -968, 729] }, { b: [-994, 738, -977, 741], p: [-983, 739, -994, 739, -977, 741, -983, 739] }, { b: [-754, 683, -748, 687], p: [-749, 683, -754, 686, -750, 686, -749, 683] }, { b: [-808, 695, -794, 698], p: [-794, 698, -800, 695, -808, 697, -794, 698] }, { b: [-794, 688, -782, 694], p: [-792, 688, -794, 689, -787, 694, -782, 693, -792, 688] }, { b: [-774, 691, -767, 694], p: [-770, 691, -773, 694, -767, 694, -770, 691] }, { b: [-873, 700, -865, 701], p: [-869, 701, -865, 700, -873, 701, -869, 701] }, { b: [-845, 656, -832, 661], p: [-837, 658, -832, 657, -841, 658, -845, 661, -837, 658] }, { b: [-870, 677, -864, 683], p: [-866, 677, -870, 681, -867, 683, -864, 682, -866, 677] }, { b: [-1016, 766, -1003, 768], p: [-1012, 766, -1016, 766, -1003, 767, -1012, 766] }, { b: [-1033, 781, -1028, 783], p: [-1030, 781, -1033, 782, -1028, 782, -1030, 781] }, { b: [-1025, 777, -1010, 779], p: [-1017, 777, -1025, 779, -1010, 777, -1017, 777] }, { b: [-906, 765, -897, 768], p: [-897, 765, -906, 768, -899, 768, -897, 765] }, { b: [-1049, 750, -1036, 754], p: [-1041, 750, -1049, 751, -1043, 754, -1036, 752, -1041, 750] }, { b: [-1006, 687, -1002, 690], p: [-1002, 688, -1006, 688, -1006, 690, -1002, 688] }, { b: [-960, 693, -954, 696], p: [-955, 696, -955, 694, -958, 696, -960, 694, -955, 696] }, { b: [-1023, 686, -1017, 688], p: [-1018, 686, -1023, 687, -1018, 688, -1018, 686] }, { b: [85, 17, 162, 131], p: [86, 48, 90, 59, 98, 68, 106, 71, 112, 64, 119, 71, 122, 83, 128, 88, 135, 106, 139, 111, 146, 115, 146, 122, 142, 124, 141, 131, 145, 130, 151, 118, 151, 106, 157, 100, 142, 100, 140, 97, 151, 86, 156, 77, 144, 60, 151, 39, 161, 29, 161, 17, 146, 22, 100, 22, 98, 23, 99, 32, 96, 38, 97, 41, 90, 41, 89, 46, 86, 45, 86, 48] }, { b: [1023, 104, 1076, 147], p: [1075, 147, 1073, 141, 1076, 134, 1075, 124, 1064, 119, 1064, 117, 1059, 116, 1062, 108, 1050, 109, 1048, 105, 1044, 104, 1036, 106, 1037, 109, 1035, 111, 1032, 109, 1023, 135, 1030, 143, 1048, 144, 1061, 139, 1060, 143, 1062, 145, 1069, 143, 1075, 147] }, { b: [922, 100, 1011, 285], p: [1001, 203, 995, 204, 995, 202, 991, 201, 989, 198, 980, 197, 977, 186, 974, 185, 987, 163, 989, 164, 982, 150, 991, 137, 991, 130, 996, 118, 986, 100, 985, 107, 989, 117, 986, 117, 986, 132, 982, 140, 981, 137, 978, 149, 976, 160, 977, 166, 974, 165, 968, 174, 968, 167, 964, 165, 962, 168, 963, 164, 954, 157, 953, 161, 952, 158, 949, 158, 949, 162, 947, 159, 947, 165, 942, 160, 946, 176, 940, 193, 939, 189, 935, 194, 938, 192, 940, 194, 937, 199, 932, 201, 931, 199, 931, 204, 928, 202, 922, 213, 926, 213, 926, 220, 932, 222, 933, 241, 941, 239, 947, 250, 946, 253, 951, 260, 951, 266, 962, 273, 971, 271, 969, 276, 973, 279, 975, 285, 981, 281, 983, 275, 986, 276, 987, 268, 987, 259, 978, 253, 976, 248, 976, 239, 988, 241, 987, 239, 989, 232, 995, 230, 992, 221, 999, 220, 1002, 215, 1011, 217, 1001, 203] }, { b: [290, -45, 308, -23], p: [306, -24, 304, -29, 308, -30, 308, -33, 299, -43, 294, -44, 290, -27, 297, -28, 299, -23, 306, -24] }, { b: [-55, 94, 24, 151], p: [9, 110, -3, 112, -6, 109, -28, 110, -28, 94, -32, 99, -46, 97, -55, 104, -53, 118, -44, 123, -42, 133, -35, 132, -26, 142, -21, 142, -20, 145, -7, 151, 2, 149, 4, 140, 12, 134, 10, 134, 10, 130, 22, 125, 21, 124, 24, 119, 23, 117, 20, 114, 14, 114, 9, 110] }, { b: [223, 412, 286, 442], p: [280, 420, 275, 419, 272, 421, 266, 420, 263, 417, 261, 417, 261, 414, 259, 413, 253, 412, 245, 416, 229, 413, 230, 417, 223, 423, 225, 424, 225, 428, 227, 429, 230, 432, 225, 435, 224, 440, 227, 442, 230, 441, 229, 439, 229, 438, 255, 437, 262, 440, 271, 442, 286, 437, 285, 434, 281, 434, 279, 432, 279, 427, 275, 425, 280, 420] }, { b: [1150, 43, 1153, 49], p: [1151, 49, 1153, 44, 1151, 46, 1151, 49] }, { b: [1141, 40, 1150, 50], p: [1150, 49, 1147, 47, 1147, 40, 1141, 46, 1150, 49] }, { b: [-740, -337, -348, 53], p: [-669, 12, -663, 8, -657, 10, -655, 7, -634, 22, -634, 24, -640, 25, -642, 36, -648, 43, -640, 39, -633, 39, -629, 36, -625, 41, -610, 45, -606, 49, -607, 52, -600, 51, -601, 45, -597, 44, -595, 39, -599, 36, -600, 27, -597, 17, -589, 12, -571, 20, -560, 19, -561, 23, -560, 25, -550, 26, -541, 21, -538, 24, -530, 22, -515, 43, -507, 21, -500, 17, -499, 12, -513, -1, -520, -14, -527, -16, -519, -16, -509, -9, -504, -20, -493, -17, -496, -27, -492, -19, -484, -15, -485, -11, -481, -7, -473, -6, -455, -14, -453, -17, -451, -15, -447, -17, -445, -21, -448, -23, -444, -22, -444, -24, -447, -32, -442, -25, -442, -28, -434, -24, -415, -29, -400, -29, -385, -37, -372, -49, -355, -51, -352, -56, -348, -73, -350, -84, -356, -95, -374, -113, -382, -128, -385, -130, -387, -126, -389, -128, -391, -136, -389, -159, -392, -177, -396, -183, -398, -196, -410, -212, -410, -220, -417, -223, -420, -229, -430, -230, -432, -227, -432, -230, -446, -231, -446, -233, -455, -238, -469, -242, -482, -254, -487, -254, -484, -256, -487, -263, -486, -272, -488, -286, -497, -294, -509, -313, -520, -321, -521, -318, -513, -315, -506, -304, -506, -303, -510, -304, -513, -300, -513, -308, -520, -314, -527, -331, -534, -337, -535, -332, -531, -327, -538, -321, -556, -309, -560, -311, -560, -308, -568, -301, -576, -302, -557, -282, -538, -271, -537, -263, -539, -257, -546, -256, -542, -240, -546, -238, -554, -240, -558, -224, -564, -221, -569, -223, -580, -221, -578, -210, -582, -202, -579, -200, -581, -197, -575, -182, -578, -175, -584, -172, -583, -163, -602, -163, -602, -155, -606, -151, -603, -151, -605, -138, -611, -135, -618, -135, -631, -127, -644, -124, -650, -120, -654, -112, -654, -97, -666, -99, -686, -111, -706, -110, -705, -94, -712, -100, -722, -100, -724, -95, -732, -94, -730, -90, -740, -76, -737, -73, -738, -69, -731, -65, -732, -61, -729, -51, -708, -42, -700, -43, -694, -12, -696, -5, -701, -1, -701, 6, -692, 6, -693, 11, -699, 11, -698, 17, -682, 17, -682, 20, -679, 17, -674, 21, -671, 12, -669, 12] }, { b: [-508, -18, -484, -1], p: [-496, -2, -484, -3, -488, -14, -498, -18, -505, -18, -508, -9, -506, -3, -496, -2] }, { b: [-503, 0, -497, 3], p: [-497, 3, -499, 0, -503, 0, -497, 3] }, { b: [-498, -1, -494, 1], p: [-494, -1, -498, -1, -495, 1, -494, -1] }, { b: [-506, 0, -503, 6], p: [-504, 1, -506, 1, -504, 6, -504, 1] }, { b: [-519, -15, -512, -5], p: [-518, -14, -515, -7, -513, -5, -513, -10, -518, -14] }, { b: [200, -269, 294, -178], p: [253, -178, 262, -195, 272, -201, 273, -205, 277, -205, 277, -211, 280, -216, 290, -218, 294, -222, 282, -227, 271, -236, 268, -242, 259, -247, 254, -257, 243, -257, 232, -253, 226, -261, 217, -268, 207, -268, 208, -259, 200, -248, 200, -220, 210, -220, 210, -183, 232, -180, 236, -185, 244, -180, 253, -178] }, { b: [157, 426, 196, 453], p: [192, 435, 190, 435, 190, 433, 189, 433, 186, 430, 185, 430, 185, 426, 177, 429, 173, 434, 163, 441, 161, 445, 157, 448, 158, 452, 160, 452, 163, 450, 165, 452, 169, 453, 193, 449, 191, 444, 196, 440, 192, 440, 195, 436, 192, 435] }, { b: [-696, -229, -575, -97], p: [-695, -175, -696, -172, -688, -163, -692, -161, -694, -156, -692, -152, -694, -148, -689, -142, -691, -137, -687, -125, -696, -110, -686, -111, -666, -99, -654, -97, -654, -112, -650, -120, -644, -124, -631, -127, -618, -135, -611, -135, -605, -138, -603, -151, -606, -151, -602, -155, -602, -163, -583, -163, -584, -172, -578, -175, -575, -182, -581, -197, -579, -200, -581, -202, -582, -198, -591, -193, -618, -196, -623, -206, -626, -222, -628, -220, -639, -220, -643, -228, -646, -222, -658, -221, -662, -218, -672, -228, -677, -229, -682, -213, -688, -204, -685, -194, -690, -190, -691, -181, -695, -175] }, { b: [887, 267, 921, 283], p: [916, 278, 916, 276, 921, 273, 921, 269, 898, 267, 887, 272, 900, 283, 904, 281, 913, 281, 916, 278] }, { b: [8, 62, 38, 124], p: [16, 62, 16, 91, 13, 100, 8, 104, 8, 107, 14, 114, 20, 114, 24, 118, 24, 122, 28, 124, 36, 117, 35, 114, 38, 106, 30, 91, 28, 90, 27, 64, 16, 62] }, { b: [-892, 159, -881, 185], p: [-892, 178, -885, 184, -881, 184, -883, 166, -889, 159, -892, 159, -892, 178] }, { b: [25, 495, 64, 515], p: [42, 514, 50, 515, 52, 513, 58, 511, 56, 508, 62, 506, 64, 503, 57, 499, 58, 496, 55, 495, 49, 498, 48, 502, 45, 500, 41, 500, 42, 502, 37, 503, 36, 505, 33, 505, 31, 508, 28, 508, 25, 511, 33, 514, 34, 512, 39, 512, 42, 514] }, { b: [232, 513, 327, 561], p: [318, 521, 311, 521, 308, 519, 305, 516, 306, 514, 305, 513, 302, 515, 293, 514, 291, 516, 287, 514, 282, 516, 277, 515, 271, 518, 258, 519, 244, 519, 240, 516, 237, 516, 236, 515, 237, 520, 232, 523, 239, 528, 235, 539, 243, 539, 255, 543, 255, 542, 257, 542, 255, 543, 258, 548, 268, 553, 265, 553, 266, 557, 271, 558, 276, 558, 281, 561, 288, 559, 294, 559, 295, 557, 302, 558, 309, 556, 308, 553, 310, 551, 308, 548, 312, 546, 311, 545, 314, 542, 318, 540, 318, 538, 324, 537, 327, 534, 321, 531, 314, 532, 313, 530, 316, 528, 316, 523, 318, 521] }, { b: [880, 208, 926, 266], p: [891, 221, 889, 232, 886, 237, 887, 243, 880, 246, 885, 252, 890, 253, 881, 259, 884, 266, 888, 263, 890, 264, 894, 260, 897, 262, 898, 253, 921, 252, 925, 249, 922, 249, 919, 242, 914, 241, 912, 237, 913, 231, 916, 230, 919, 237, 922, 237, 926, 213, 922, 214, 923, 208, 919, 223, 915, 229, 909, 226, 906, 236, 903, 235, 906, 233, 904, 228, 906, 224, 902, 218, 902, 222, 899, 221, 900, 225, 896, 218, 895, 223, 894, 217, 891, 221] }, { b: [905, 221, 909, 229], p: [908, 221, 905, 221, 907, 223, 905, 228, 909, 225, 908, 221] }, { b: [-780, 237, -775, 243], p: [-777, 242, -776, 237, -780, 242, -777, 242] }, { b: [-779, 259, -770, 269], p: [-772, 259, -774, 260, -772, 266, -779, 269, -775, 269, -771, 265, -772, 259] }, { b: [-784, 243, -777, 252], p: [-777, 247, -780, 243, -784, 246, -782, 247, -782, 252, -777, 247] }, { b: [-790, 265, -779, 268], p: [-785, 267, -779, 267, -787, 265, -790, 267, -785, 267] }, { b: [-768, 247, -761, 256], p: [-767, 255, -761, 251, -762, 247, -762, 251, -767, 255] }, { b: [-753, 229, -748, 237], p: [-748, 229, -752, 232, -753, 237, -748, 229] }, { b: [-757, 241, -753, 247], p: [-753, 242, -755, 241, -757, 247, -753, 242] }, { b: [448, 389, 461, 398], p: [448, 397, 458, 395, 461, 389, 455, 390, 448, 397] }, { b: [450, 384, 504, 419], p: [489, 384, 480, 389, 483, 390, 481, 392, 483, 394, 480, 397, 465, 389, 465, 396, 456, 400, 460, 402, 455, 405, 456, 408, 450, 413, 453, 414, 465, 411, 467, 413, 462, 417, 464, 419, 478, 412, 487, 418, 495, 408, 504, 403, 496, 402, 489, 384] }, { b: [95, 464, 171, 490], p: [95, 473, 96, 475, 95, 475, 98, 476, 102, 473, 104, 476, 110, 474, 122, 476, 122, 477, 127, 477, 130, 475, 131, 477, 129, 477, 130, 479, 128, 481, 128, 482, 134, 484, 135, 486, 137, 485, 138, 488, 140, 486, 147, 486, 150, 490, 169, 487, 169, 484, 171, 480, 171, 477, 164, 477, 167, 475, 164, 474, 165, 470, 160, 468, 160, 467, 149, 466, 145, 464, 125, 467, 122, 469, 122, 471, 112, 470, 110, 468, 103, 470, 101, 469, 96, 471, 95, 473] }, { b: [1132, -391, 1536, -107], p: [1432, -120, 1438, -143, 1445, -142, 1453, -149, 1454, -164, 1459, -169, 1460, -183, 1464, -190, 1488, -203, 1489, -205, 1487, -206, 1492, -211, 1497, -224, 1500, -226, 1501, -222, 1505, -226, 1507, -224, 1508, -235, 1518, -241, 1532, -260, 1531, -272, 1536, -287, 1529, -314, 1525, -324, 1513, -336, 1508, -350, 1502, -358, 1499, -375, 1479, -379, 1469, -387, 1462, -387, 1465, -388, 1464, -391, 1454, -385, 1455, -382, 1450, -385, 1447, -383, 1451, -381, 1449, -379, 1435, -388, 1425, -384, 1414, -384, 1404, -379, 1398, -372, 1397, -364, 1390, -356, 1393, -356, 1393, -354, 1382, -356, 1385, -350, 1381, -342, 1377, -351, 1369, -352, 1370, -349, 1374, -349, 1375, -342, 1379, -336, 1378, -326, 1372, -336, 1364, -340, 1359, -347, 1360, -350, 1356, -349, 1351, -346, 1354, -346, 1352, -340, 1347, -333, 1343, -332, 1342, -325, 1311, -315, 1289, -317, 1273, -323, 1259, -323, 1242, -330, 1235, -339, 1199, -340, 1179, -351, 1165, -350, 1150, -343, 1150, -335, 1154, -336, 1157, -332, 1157, -317, 1151, -306, 1149, -291, 1142, -281, 1140, -273, 1132, -262, 1134, -261, 1136, -266, 1138, -265, 1134, -256, 1137, -261, 1142, -263, 1142, -259, 1134, -244, 1140, -219, 1141, -225, 1147, -218, 1167, -207, 1174, -207, 1191, -200, 1210, -196, 1223, -181, 1221, -174, 1223, -171, 1230, -164, 1236, -175, 1236, -170, 1238, -171, 1239, -169, 1235, -165, 1236, -162, 1248, -164, 1244, -163, 1246, -159, 1244, -158, 1244, -155, 1247, -153, 1251, -154, 1248, -152, 1254, -151, 1252, -147, 1256, -143, 1257, -145, 1260, -145, 1261, -140, 1266, -142, 1269, -137, 1275, -140, 1282, -147, 1281, -153, 1286, -148, 1296, -151, 1296, -149, 1298, -148, 1294, -144, 1306, -124, 1309, -126, 1313, -121, 1314, -123, 1327, -121, 1327, -116, 1318, -113, 1320, -112, 1350, -122, 1359, -118, 1357, -122, 1359, -122, 1361, -124, 1365, -120, 1369, -123, 1365, -132, 1359, -133, 1360, -139, 1355, -149, 1382, -167, 1390, -169, 1392, -173, 1400, -177, 1405, -176, 1408, -174, 1414, -161, 1416, -151, 1415, -138, 1416, -129, 1419, -127, 1417, -124, 1425, -107, 1428, -111, 1429, -118, 1432, -120] }, { b: [1391, -167, 1397, -164], p: [1395, -166, 1391, -167, 1393, -165, 1397, -165, 1395, -166] }, { b: [1363, -143, 1370, -137], p: [1367, -138, 1369, -138, 1369, -143, 1363, -142, 1364, -139, 1367, -138] }, { b: [1300, -118, 1306, -113], p: [1305, -117, 1306, -118, 1300, -118, 1303, -113, 1305, -117] }, { b: [1304, -119, 1315, -112], p: [1306, -114, 1313, -112, 1315, -114, 1309, -119, 1305, -116, 1304, -112, 1306, -114] }, { b: [1365, -361, 1381, -356], p: [1376, -357, 1381, -359, 1374, -361, 1365, -359, 1373, -356, 1376, -357] }, { b: [1446, -436, 1483, -407], p: [1450, -408, 1463, -412, 1482, -409, 1483, -422, 1482, -420, 1480, -423, 1480, -432, 1473, -428, 1469, -436, 1460, -435, 1462, -433, 1455, -429, 1452, -422, 1455, -424, 1448, -414, 1447, -407, 1450, -408] }, { b: [1438, -401, 1441, -396], p: [1439, -401, 1440, -396, 1441, -400, 1439, -401] }, { b: [1478, -403, 1483, -397], p: [1480, -398, 1483, -402, 1481, -403, 1478, -399, 1480, -398] }, { b: [1480, -405, 1485, -403], p: [1483, -403, 1484, -405, 1480, -404, 1483, -403] }, { b: [434, 389, 466, 413], p: [448, 397, 437, 401, 437, 407, 434, 411, 450, 413, 456, 408, 455, 405, 460, 402, 456, 400, 465, 396, 465, 389, 461, 389, 458, 396, 448, 397] }, { b: [-736, -524, -537, -218], p: [-576, -302, -582, -319, -582, -330, -584, -331, -585, -343, -572, -354, -574, -359, -567, -364, -567, -370, -575, -381, -582, -384, -611, -390, -623, -388, -623, -392, -621, -394, -624, -409, -636, -412, -651, -408, -650, -421, -644, -424, -638, -421, -636, -427, -640, -429, -645, -425, -650, -427, -643, -430, -653, -436, -653, -444, -656, -447, -656, -450, -669, -453, -676, -461, -675, -464, -668, -470, -659, -472, -658, -476, -662, -478, -658, -479, -675, -490, -679, -500, -683, -501, -687, -498, -690, -500, -684, -502, -689, -504, -694, -510, -691, -515, -695, -516, -690, -517, -684, -523, -720, -520, -724, -515, -723, -507, -732, -507, -736, -496, -726, -488, -723, -482, -725, -479, -717, -467, -717, -456, -714, -452, -721, -448, -713, -448, -712, -446, -718, -444, -718, -432, -721, -430, -721, -423, -718, -420, -719, -407, -714, -389, -709, -386, -712, -368, -704, -361, -706, -352, -699, -342, -698, -333, -701, -332, -706, -313, -702, -304, -698, -302, -700, -293, -697, -284, -688, -272, -683, -270, -686, -265, -684, -262, -685, -246, -674, -240, -670, -230, -672, -228, -662, -218, -658, -221, -646, -222, -643, -228, -639, -220, -628, -220, -610, -238, -599, -241, -576, -253, -586, -273, -564, -276, -562, -273, -557, -274, -548, -265, -546, -256, -539, -257, -537, -263, -538, -271, -557, -282, -576, -302] }, { b: [-687, -550, -652, -527], p: [-687, -549, -686, -527, -682, -531, -685, -533, -673, -540, -662, -545, -652, -547, -665, -550, -687, -549] }, { b: [-648, -549, -638, -547], p: [-646, -547, -638, -547, -648, -548, -646, -547] }, { b: [120, -58, 131, -44], p: [131, -46, 125, -51, 125, -57, 122, -58, 120, -50, 128, -44, 131, -46] }, { b: [117, -180, 240, -59], p: [240, -109, 240, -130, 220, -130, 220, -163, 234, -176, 207, -180, 190, -178, 184, -174, 140, -174, 131, -170, 117, -173, 118, -158, 126, -134, 136, -123, 138, -111, 130, -90, 134, -84, 123, -61, 132, -59, 164, -59, 176, -81, 193, -80, 195, -71, 199, -70, 206, -69, 206, -73, 218, -73, 218, -95, 223, -103, 222, -111, 240, -109] }, { b: [-87, 190, 120, 371], p: [86, 369, 82, 365, 82, 347, 75, 338, 83, 325, 90, 321, 95, 302, 93, 301, 98, 292, 99, 266, 94, 261, 103, 246, 115, 243, 120, 235, 75, 209, 58, 195, 33, 190, 31, 199, 18, 203, 12, 208, 11, 211, -87, 273, -87, 287, -83, 290, -71, 296, -54, 300, -50, 305, -37, 310, -38, 317, -30, 318, -29, 321, -12, 321, -11, 325, -17, 333, -18, 348, -22, 351, 13, 365, 38, 369, 53, 366, 65, 371, 86, 369] }, { b: [193, 397, 210, 426], p: [193, 419, 193, 422, 197, 426, 198, 425, 201, 425, 205, 422, 205, 413, 207, 409, 209, 409, 210, 406, 207, 401, 203, 400, 204, 398, 202, 397, 200, 397, 199, 400, 193, 404, 195, 404, 193, 407, 196, 418, 193, 419] }, { b: [605, 294, 749, 385], p: [665, 373, 677, 372, 681, 369, 689, 373, 693, 371, 695, 376, 702, 376, 702, 379, 709, 385, 713, 383, 713, 379, 716, 379, 714, 371, 717, 367, 734, 375, 737, 374, 737, 372, 743, 374, 749, 372, 740, 368, 723, 367, 712, 361, 716, 352, 710, 345, 711, 340, 699, 340, 703, 334, 695, 330, 693, 319, 689, 316, 682, 318, 675, 312, 668, 313, 663, 308, 662, 298, 641, 294, 625, 294, 608, 299, 618, 309, 617, 314, 608, 315, 606, 331, 609, 335, 605, 336, 605, 341, 609, 343, 607, 345, 611, 349, 613, 356, 623, 352, 627, 353, 631, 354, 631, 358, 645, 363, 648, 371, 656, 373, 658, 376, 665, 373] }, { b: [768, 351, 778, 357], p: [770, 351, 768, 357, 778, 355, 770, 351] }], e5 = Object.freeze({
  auto: { id: "auto", label: "Auto-fit Sites", bounds: null },
  europe: { id: "europe", label: "Europe", bounds: { minLon: -12.5, maxLon: 26.5, minLat: 36.2, maxLat: 61.8 } },
  north_america: { id: "north_america", label: "North America", bounds: { minLon: -129, maxLon: -65, minLat: 24, maxLat: 51.5 } },
  asia_pacific: { id: "asia_pacific", label: "Asia-Pacific", bounds: { minLon: 92, maxLon: 158, minLat: -39, maxLat: 45 } },
  global: { id: "global", label: "Global", bounds: { minLon: -155, maxLon: 168, minLat: -46, maxLat: 68 } }
}), w6 = Math.PI / 180;
function Pe(c) {
  const d = Math.max(-80, Math.min(82, Number(c) || 0)) * w6;
  return Math.log(Math.tan(Math.PI / 4 + d / 2));
}
function Ai(c, f, d, r, g = { zoom: 1, panX: 0, panY: 0 }) {
  let C = (e5[f] || e5.auto).bounds;
  if (!C) {
    const d1 = (Array.isArray(c) ? c : []).filter(
      (x1) => Number.isFinite(x1?.latitude) && Number.isFinite(x1?.longitude)
    );
    if (d1.length === 0)
      C = e5.europe.bounds;
    else if (d1.length === 1) {
      const x1 = d1[0];
      C = {
        minLon: x1.longitude - 8,
        maxLon: x1.longitude + 8,
        minLat: Math.max(-58, x1.latitude - 5),
        maxLat: Math.min(78, x1.latitude + 5)
      };
    } else {
      let x1 = 1 / 0, A1 = -1 / 0, m1 = 1 / 0, H1 = -1 / 0;
      for (const A of d1)
        A.longitude < x1 && (x1 = A.longitude), A.longitude > A1 && (A1 = A.longitude), A.latitude < m1 && (m1 = A.latitude), A.latitude > H1 && (H1 = A.latitude);
      const O1 = Math.max(4, A1 - x1), B1 = Math.max(3, H1 - m1);
      C = {
        minLon: Math.max(-175, x1 - O1 * 0.24),
        maxLon: Math.min(178, A1 + O1 * 0.24),
        minLat: Math.max(-58, m1 - B1 * 0.22),
        maxLat: Math.min(78, H1 + B1 * 0.24)
      };
    }
  }
  const U = C.minLon * w6, M = C.maxLon * w6, p = Pe(C.minLat), x = Pe(C.maxLat), O = Math.max(0.01, M - U), q = Math.max(0.01, x - p), t1 = d * 0.04, L = r * 0.05, W = Math.max(100, d - t1 * 2), e1 = Math.max(100, r - L * 2), F = Math.min(W / O, e1 / q), _1 = Math.max(0.6, Math.min(8, Number(g?.zoom) || 1)), l1 = F * _1, I = (U + M) / 2, g1 = (p + x) / 2, u1 = Number(g?.panX) || 0, $ = Number(g?.panY) || 0;
  return { bounds: C, width: d, height: r, scale: l1, centerX: I, centerY: g1, panX: u1, panY: $, zoom: _1, project: (d1, x1) => {
    const A1 = (Number(x1) || 0) * w6, m1 = Pe(d1);
    return {
      x: d / 2 + (A1 - I) * l1 + u1,
      y: r / 2 - (m1 - g1) * l1 + $
    };
  } };
}
function Ti(c) {
  if (!c) return [];
  const { width: f, height: d, project: r } = c, g = 120, D = [];
  for (let C = 0; C < vn.length; C += 1) {
    const U = vn[C], [M, p, x, O] = U.b, q = r(O / 10, M / 10), t1 = r(p / 10, x / 10);
    if (t1.x < -g || q.x > f + g || t1.y < -g || q.y > d + g)
      continue;
    const L = U.p, W = [];
    for (let e1 = 0; e1 < L.length; e1 += 2) {
      const F = r(L[e1 + 1] / 10, L[e1] / 10);
      W.push((e1 === 0 ? "M" : "L") + F.x.toFixed(1) + "," + F.y.toFixed(1));
    }
    W.push("Z"), D.push(W.join(""));
  }
  return D;
}
const t7 = "weathermap_config_v1", Ei = 5, Ni = 300, jn = 15, z6 = 50, A6 = 80, Di = Object.freeze([10, 15, 30, 60, 120]), a5 = Object.freeze(["dark", "light", "auto"]), n4 = "in:devices has_location:true limit:500", l5 = "in:interfaces limit:2000", n5 = "in:snmp_metrics time:last_24h sort:timestamp:desc limit:4000";
function r2(c) {
  if (c == null || c === "") return null;
  const f = Number(c);
  return Number.isFinite(f) ? f : null;
}
function Oi(c, f) {
  return !(typeof c != "number" || typeof f != "number" || !Number.isFinite(c) || !Number.isFinite(f) || c < -90 || c > 90 || f < -180 || f > 180 || c === 0 && f === 0);
}
function Cn(c) {
  const f = r2(c);
  return f === null ? jn : Math.max(Ei, Math.min(Ni, Math.round(f)));
}
function k0(c, f, d = 1, r = 100) {
  const g = r2(c);
  return g === null ? f : Math.max(d, Math.min(r, Math.round(g * 10) / 10));
}
function s7(c) {
  const f = Math.max(0, r2(c) ?? 0);
  if (f === 0) return "0";
  if (f >= 1e12) {
    const d = f / 1e12;
    return `${d >= 10 ? Math.round(d) : d.toFixed(1)}T`;
  }
  if (f >= 1e9) {
    const d = f / 1e9;
    return `${d >= 10 ? Math.round(d) : d.toFixed(1)}G`;
  }
  if (f >= 1e6) {
    const d = f / 1e6;
    return `${d >= 10 ? Math.round(d) : d.toFixed(1)}M`;
  }
  if (f >= 1e3) {
    const d = f / 1e3;
    return `${d >= 10 ? Math.round(d) : d.toFixed(1)}K`;
  }
  return `${Math.round(f)}b`;
}
function T6(c, f = "dark") {
  const d = String(c || "").trim().toLowerCase();
  return a5.includes(d) ? d : a5.includes(f) ? f : "dark";
}
function ji(c, f = "dark") {
  const d = T6(c, "dark");
  return d === "light" ? "light" : d === "dark" ? "dark" : String(f || "").toLowerCase() === "light" ? "light" : "dark";
}
function Sn(c, f = z6, d = A6, r = "up", g = "dark") {
  const D = g === "light";
  if (String(r || "up").toLowerCase() === "down")
    return {
      band: "down",
      fill: D ? "#64748b" : "#475569",
      hoverFill: D ? "#475569" : "#64748b",
      label: "Down",
      dashed: !0
    };
  const U = Math.max(0, Math.min(100, r2(c) ?? 0)), M = k0(f, z6, 5, 95), p = Math.max(M + 5, k0(d, A6, 10, 100));
  return U >= p ? {
    band: "critical",
    fill: D ? "#c53030" : "#d9534f",
    hoverFill: D ? "#9b2c2c" : "#ef6c68",
    label: "Critical",
    dashed: !1
  } : U >= M ? {
    band: "warning",
    fill: D ? "#b7791f" : "#c89635",
    hoverFill: D ? "#975a16" : "#dfa946",
    label: "Elevated",
    dashed: !1
  } : {
    band: "healthy",
    fill: D ? "#2f7d46" : "#4f9a62",
    hoverFill: D ? "#27673a" : "#64b579",
    label: "Healthy",
    dashed: !1
  };
}
function xn(c, f = 0) {
  const d = Math.max(r2(c) ?? 0, (r2(f) ?? 0) * 0.25);
  if (d <= 0) return 3.2;
  const r = Math.log10(Math.max(1e7, d)), g = Math.max(0, Math.min(1, (r - 7) / 4.2));
  return Math.round((3.4 + g * 5.8) * 10) / 10;
}
function d7(c = {}) {
  const f = String(c.devices_srql || n4).trim() || n4, d = String(c.interfaces_srql || l5).trim() || l5, r = String(c.metrics_srql || n5).trim() || n5, g = k0(c.utilization_warn_pct, z6, 5, 95), D = Math.max(g + 5, k0(c.utilization_crit_pct, A6, 10, 100));
  return [
    {
      id: "eu-backbone",
      name: "European Backbone",
      caption: "A day of traffic on a NetMap",
      region: "europe",
      preview_scenario: "europe",
      devices_query: f,
      interfaces_query: d,
      metrics_query: r,
      warn_pct: g,
      crit_pct: D
    },
    {
      id: "na-core",
      name: "North America Core",
      caption: "North America Core Backbone",
      region: "north_america",
      preview_scenario: "north_america",
      devices_query: f,
      interfaces_query: d,
      metrics_query: r,
      warn_pct: g,
      crit_pct: D
    },
    {
      id: "global-edge",
      name: "Global Transoceanic Edge",
      caption: "Global Transoceanic Edge",
      region: "global",
      preview_scenario: "global",
      devices_query: f,
      interfaces_query: d,
      metrics_query: r,
      warn_pct: g,
      crit_pct: D
    }
  ];
}
function Ci(c, f = 0, d = {}) {
  const r = d7(d)[0], g = c && typeof c == "object" ? c : {}, D = String(g.id || "").trim().toLowerCase().replace(/[^a-z0-9_-]+/g, "-").replace(/^-+|-+$/g, "") || `map-${f + 1}`, C = String(g.name || "").trim() || `Weathermap ${f + 1}`, U = String(g.caption || "").trim() || C, M = String(g.region || "auto").trim(), p = Object.prototype.hasOwnProperty.call(e5, M) ? M : "auto", x = k0(g.warn_pct, r.warn_pct, 5, 95), O = Math.max(x + 5, k0(g.crit_pct, r.crit_pct, 10, 100));
  return {
    id: D,
    name: C,
    caption: U,
    region: p,
    preview_scenario: String(g.preview_scenario || (p === "auto" ? "europe" : p)).trim() || "europe",
    devices_query: String(g.devices_query || r.devices_query).trim() || r.devices_query,
    interfaces_query: String(g.interfaces_query || r.interfaces_query).trim() || r.interfaces_query,
    metrics_query: String(g.metrics_query || r.metrics_query).trim() || r.metrics_query,
    warn_pct: x,
    crit_pct: O
  };
}
function M6(c = {}, f = null) {
  const d = f && typeof f == "object" ? f : {}, r = Array.isArray(d.maps) && d.maps.length > 0 ? d.maps : d7(c), g = /* @__PURE__ */ new Set(), D = r.map((e1, F) => {
    const _1 = Ci(e1, F, c);
    let l1 = _1.id, I = 2;
    for (; g.has(l1); )
      l1 = `${_1.id}-${I}`, I += 1;
    return g.add(l1), { ..._1, id: l1 };
  }), C = c.tour_enabled === !0, U = typeof d.tour_enabled == "boolean" ? d.tour_enabled : C, M = Cn(
    d.tour_interval_seconds ?? c.tour_interval_seconds ?? jn
  ), p = typeof d.pause_tour_on_hover == "boolean" ? d.pause_tour_on_hover : !0, x = T6(c.map_theme, "dark"), O = T6(d.map_theme ?? x, x), q = c.show_basemap !== !1, t1 = typeof d.show_basemap == "boolean" ? d.show_basemap : q, L = String(d.active_map_id || "").trim(), W = D.some((e1) => e1.id === L) ? L : D[0].id;
  return {
    maps: D,
    active_map_id: W,
    tour_enabled: U,
    tour_interval_seconds: M,
    pause_tour_on_hover: p,
    map_theme: O,
    show_basemap: t1
  };
}
function e7(c, f, d = 1) {
  const r = Math.max(0, Math.floor(Number(f) || 0));
  if (r <= 1) return 0;
  const g = Math.floor(Number(c) || 0), D = Math.floor(Number(d) || 1);
  return ((g + D) % r + r) % r;
}
function Ui(c) {
  if (!c || typeof c != "object")
    return {
      primaryQuery: n4,
      frameQueries: {
        devices: n4,
        interfaces: l5,
        snmp_metrics: n5
      }
    };
  const f = String(c.devices_query || n4).trim() || n4, d = String(c.interfaces_query || l5).trim() || l5, r = String(c.metrics_query || n5).trim() || n5;
  return {
    primaryQuery: f,
    frameQueries: {
      devices: f,
      interfaces: d,
      snmp_metrics: r
    }
  };
}
function Ri(c, f = {}) {
  const d = JSON.parse(String(c || ""));
  if (!d || typeof d != "object" || !Array.isArray(d.maps) || d.maps.length === 0)
    throw new Error("Configuration JSON must contain a non-empty maps array.");
  return M6(f, d);
}
function qi(c, f, d = 5, r = 5) {
  const g = f.x - c.x, D = f.y - c.y, C = Math.hypot(g, D);
  if (C < 16) return null;
  const U = g / C, M = D / C, p = -M, x = U, O = Math.min(10, C * 0.12), q = 2, t1 = C / 2 - O - q;
  if (t1 < 6) return null;
  const L = (c.x + f.x) / 2, W = (c.y + f.y) / 2, e1 = (F, _1, l1, I) => {
    const g1 = F.x + _1 * O, u1 = F.y + l1 * O, $ = C / 2 - q, a1 = F.x + _1 * $, d1 = F.y + l1 * $, x1 = Math.min(Math.max(12, I * 3.1), t1 * 0.44), A1 = $ - x1, m1 = F.x + _1 * A1, H1 = F.y + l1 * A1, O1 = Math.max(2, I * 0.72), B1 = I, Y = [
      [g1 + p * O1, u1 + x * O1],
      [m1 + p * B1, H1 + x * B1],
      [a1, d1],
      [m1 - p * B1, H1 - x * B1],
      [g1 - p * O1, u1 - x * O1]
    ].map(([b, N], H) => `${H === 0 ? "M" : "L"}${b.toFixed(1)},${N.toFixed(1)}`).join(" ") + " Z", V = O + t1 * 0.5, w1 = F.x + _1 * V, v1 = F.y + l1 * V;
    return { path: Y, labelX: w1, labelY: v1 };
  };
  return {
    dist: C,
    midX: L,
    midY: W,
    forward: e1(c, U, M, d),
    reverse: e1(f, -U, -M, r)
  };
}
function Hi(c = []) {
  const f = c.map((C) => ({ ...C })), d = 4, r = 3, g = 8;
  for (let C = 0; C < g; C += 1) {
    let U = !1;
    for (let M = 0; M < f.length; M += 1)
      for (let p = M + 1; p < f.length; p += 1) {
        const x = f[M], O = f[p], q = (x.w + O.w) / 2 + d - Math.abs(x.x - O.x), t1 = (x.h + O.h) / 2 + r - Math.abs(x.y - O.y);
        if (q > 0 && t1 > 0)
          if (U = !0, t1 <= q) {
            const L = x.y <= O.y ? -1 : 1, W = t1 / 2 + 0.5;
            x.y += L * W, O.y -= L * W;
          } else {
            const L = x.x <= O.x ? -1 : 1, W = q / 2 + 0.5;
            x.x += L * W, O.x -= L * W;
          }
      }
    if (!U) break;
  }
  const D = /* @__PURE__ */ new Map();
  for (const C of f) D.set(C.key, { x: C.x, y: C.y });
  return D;
}
function Bi(c, f, d) {
  const r = /* @__PURE__ */ new Map();
  for (const U of c) r.set(U.site_id, []);
  for (const U of f) {
    const M = d.get(U.source_site_id), p = d.get(U.target_site_id);
    !M || !p || (r.get(U.source_site_id)?.push(Math.atan2(p.y - M.y, p.x - M.x)), r.get(U.target_site_id)?.push(Math.atan2(M.y - p.y, M.x - p.x)));
  }
  const g = [
    { angle: 0, dx: 13, dy: 4, anchor: "start" },
    { angle: Math.PI, dx: -13, dy: 4, anchor: "end" },
    { angle: -Math.PI / 2, dx: 0, dy: -13, anchor: "middle" },
    { angle: Math.PI / 2, dx: 0, dy: 20, anchor: "middle" },
    { angle: -Math.PI / 4, dx: 11, dy: -10, anchor: "start" },
    { angle: -3 * Math.PI / 4, dx: -11, dy: -10, anchor: "end" },
    { angle: Math.PI / 4, dx: 11, dy: 17, anchor: "start" },
    { angle: 3 * Math.PI / 4, dx: -11, dy: 17, anchor: "end" }
  ], D = (U, M) => {
    let p = Math.abs(U - M) % (Math.PI * 2);
    return p > Math.PI && (p = Math.PI * 2 - p), p;
  }, C = /* @__PURE__ */ new Map();
  for (const U of c) {
    const M = r.get(U.site_id) || [];
    let p = g[0], x = -1;
    for (const O of g) {
      if (M.length === 0) {
        p = g[2];
        break;
      }
      let q = Math.PI;
      for (const W of M) {
        const e1 = D(O.angle, W);
        e1 < q && (q = e1);
      }
      const t1 = Math.abs(O.dx) === 13 || O.dx === 0 ? 0.08 : 0, L = q + t1;
      L > x && (x = L, p = O);
    }
    C.set(U.site_id, p);
  }
  return C;
}
function Yi(c) {
  const f = c && typeof c == "object" ? c.data : null;
  return !f || typeof f != "object" ? { frames: [], live: null, meta: null } : {
    frames: Array.isArray(f.frames) ? f.frames : [],
    live: f.live && typeof f.live == "object" ? f.live : null,
    meta: f.meta && typeof f.meta == "object" ? f.meta : null
  };
}
function Li(c, f) {
  const d = String(c?.site_code || "").trim(), r = String(c?.site_name || "").trim();
  if (d)
    return { site_id: `site:${d.toUpperCase()}`, site_code: d, site_name: r || d };
  if (r)
    return { site_id: `site:${r.toLowerCase()}`, site_code: null, site_name: r };
  const g = String(c?.hostname || c?.ip || f).trim() || f;
  return { site_id: `device:${f}`, site_code: null, site_name: g };
}
function a7(c = []) {
  const f = /* @__PURE__ */ new Map(), d = /* @__PURE__ */ new Map();
  for (const g of Array.isArray(c) ? c : []) {
    const D = String(g?.uid || g?.device_id || "").trim(), C = r2(g?.latitude), U = r2(g?.longitude);
    if (!D || !Oi(C, U)) continue;
    const M = Li(g, D);
    d.set(D, M.site_id), f.has(M.site_id) || f.set(M.site_id, {
      site_id: M.site_id,
      site_name: M.site_name,
      site_code: M.site_code,
      latSum: 0,
      lonSum: 0,
      count: 0,
      availableCount: 0,
      alert_count: 0,
      devices: []
    });
    const p = f.get(M.site_id);
    p.latSum += C, p.lonSum += U, p.count += 1, g?.is_available !== !1 && (p.availableCount += 1), p.alert_count += Math.max(0, Math.floor(r2(g?.alert_count) ?? 0)), p.devices.push({
      uid: D,
      hostname: String(g?.hostname || g?.ip || D),
      ip: String(g?.ip || ""),
      is_available: g?.is_available !== !1
    });
  }
  const r = [];
  for (const g of f.values()) {
    const D = g.devices[0]?.uid || null;
    r.push({
      site_id: g.site_id,
      site_name: g.site_name,
      site_code: g.site_code,
      latitude: g.latSum / g.count,
      longitude: g.lonSum / g.count,
      device_count: g.count,
      is_available: g.availableCount > 0,
      alert_count: g.alert_count,
      devices: g.devices,
      drilldown_url: D ? `/devices/${encodeURIComponent(D)}` : null
    });
  }
  return { sites: r, deviceToSite: d };
}
function l7(c = [], f = [], d = /* @__PURE__ */ new Map(), r, g, D = "dark") {
  const C = new Map(f.map((p) => [p.site_id, p])), U = /* @__PURE__ */ new Map();
  for (const p of Array.isArray(c) ? c : []) {
    const x = String(p?.source_uid || "").trim(), O = String(p?.target_uid || "").trim(), q = d.get(x), t1 = d.get(O);
    if (!q || !t1 || q === t1 || !C.has(q) || !C.has(t1)) continue;
    const L = q < t1, W = L ? q : t1, e1 = L ? t1 : q, F = `${W}<->${e1}`, _1 = Math.max(0, r2(p?.tx_bps) ?? 0), l1 = Math.max(0, r2(p?.rx_bps) ?? 0), I = Math.max(0, r2(p?.capacity_bps) ?? 0), g1 = String(p?.status || "up").toLowerCase();
    U.has(F) || U.set(F, {
      id: p?.id || F,
      source_site_id: W,
      target_site_id: e1,
      source_name: C.get(W).site_name,
      target_name: C.get(e1).site_name,
      source_uid: L ? x : O,
      target_uid: L ? O : x,
      source_if: L ? p?.source_if : p?.target_if,
      target_if: L ? p?.target_if : p?.source_if,
      forward_bps: 0,
      reverse_bps: 0,
      capacity_bps: 0,
      errors_per_sec: 0,
      discards_per_sec: 0,
      status: "up",
      member_count: 0
    });
    const u1 = U.get(F);
    u1.forward_bps += L ? _1 : l1, u1.reverse_bps += L ? l1 : _1, u1.capacity_bps += I, u1.errors_per_sec += Math.max(0, r2(p?.errors_per_sec) ?? 0), u1.discards_per_sec += Math.max(0, r2(p?.discards_per_sec) ?? 0), g1 === "down" && (u1.status = "down"), u1.member_count += 1;
  }
  const M = [];
  for (const p of U.values()) {
    const x = p.capacity_bps, O = x > 0 ? Math.min(100, Math.round(p.forward_bps / x * 1e3) / 10) : 0, q = x > 0 ? Math.min(100, Math.round(p.reverse_bps / x * 1e3) / 10) : 0;
    M.push({
      ...p,
      forward_label: s7(p.forward_bps),
      reverse_label: s7(p.reverse_bps),
      forward_pct: O,
      reverse_pct: q,
      forward_tone: Sn(O, r, g, p.status, D),
      reverse_tone: Sn(q, r, g, p.status, D),
      forward_half_w: xn(p.forward_bps, x),
      reverse_half_w: xn(p.reverse_bps, x)
    });
  }
  return M;
}
function Xi(c = [], f = 176, d = 28) {
  const r = Array.isArray(c) ? c.map((O) => Math.max(0, r2(O) ?? 0)) : [];
  if (r.length === 0)
    return { areaPath: "", linePath: "", points: [] };
  const g = Math.max(1, ...r), D = r.length > 1 ? f / (r.length - 1) : f, U = Math.max(6, d - 3 - 1), M = r.map((O, q) => {
    const t1 = r.length > 1 ? q * D : f / 2, L = O / g, W = d - Math.max(2, L * U);
    return { x: t1, y: W };
  }), p = M.map((O, q) => `${q === 0 ? "M" : "L"}${O.x.toFixed(1)},${O.y.toFixed(1)}`).join(" ");
  return { areaPath: `${p} L${f.toFixed(1)},${d.toFixed(1)} L0,${d.toFixed(1)} Z`, linePath: p, points: M };
}
function Qi({
  devices: c = [],
  liveEdges: f = [],
  replayFrames: d = [],
  timelineIndex: r = null,
  activeMap: g = null,
  syntheticScenario: D = null,
  forceSynthetic: C = !1,
  effectiveTheme: U = "dark"
}) {
  const M = g?.warn_pct ?? z6, p = g?.crit_pct ?? A6, x = a7(c), O = l7(
    f,
    x.sites,
    x.deviceToSite,
    M,
    p,
    U
  ), q = x.sites.length > 0 && (O.length > 0 || d.length > 0);
  if ((C || !q && !!D) && D) {
    const a1 = D.frames || [], d1 = r !== null && a1.length > 0 ? Math.max(0, Math.min(a1.length - 1, Math.floor(r))) : Math.min(D.defaultIndex ?? 0, Math.max(0, a1.length - 1)), x1 = a1[d1] || a1[0], A1 = a7(x1?.nodes || []), m1 = l7(
      x1?.edges || [],
      A1.sites,
      A1.deviceToSite,
      M,
      p,
      U
    ), H1 = a1.map((O1) => O1.total_bps || 0);
    return {
      source: "preview",
      sites: A1.sites,
      links: m1,
      timeline: {
        count: a1.length,
        index: d1,
        clock: x1?.clock || "11:55",
        series: H1
      },
      summary: {
        siteCount: A1.sites.length,
        linkCount: m1.length,
        totalBps: m1.reduce((O1, B1) => O1 + B1.forward_bps + B1.reverse_bps, 0),
        congestedCount: m1.filter(
          (O1) => O1.forward_tone.band === "warning" || O1.forward_tone.band === "critical" || O1.reverse_tone.band === "warning" || O1.reverse_tone.band === "critical"
        ).length
      }
    };
  }
  const L = Array.isArray(d) ? d : [], W = r === null || L.length === 0 || r >= L.length - 1, e1 = L.length > 0 ? W ? L.length - 1 : Math.max(0, Math.min(L.length - 1, Math.floor(r))) : 0, F = !W && L[e1] ? L[e1] : null, _1 = F?.edges || f, l1 = F?.nodes?.length ? F.nodes : c, I = a7(l1), g1 = l7(_1, I.sites, I.deviceToSite, M, p, U), u1 = L.length > 1 ? L.map(
    (a1) => (Array.isArray(a1.edges) ? a1.edges : []).reduce(
      (d1, x1) => d1 + Math.max(0, r2(x1?.tx_bps) ?? 0) + Math.max(0, r2(x1?.rx_bps) ?? 0),
      0
    )
  ) : [g1.reduce((a1, d1) => a1 + d1.forward_bps + d1.reverse_bps, 0)];
  let $ = "LIVE";
  if (F?.captured_at || F?.timestamp) {
    const a1 = new Date(F.captured_at || F.timestamp);
    Number.isNaN(a1.getTime()) || ($ = `${String(a1.getUTCHours()).padStart(2, "0")}:${String(a1.getUTCMinutes()).padStart(2, "0")}`);
  }
  return {
    source: "live",
    sites: I.sites,
    links: g1,
    timeline: {
      count: Math.max(1, L.length),
      index: e1,
      clock: $,
      series: u1
    },
    summary: {
      siteCount: I.sites.length,
      linkCount: g1.length,
      totalBps: g1.reduce((a1, d1) => a1 + d1.forward_bps + d1.reverse_bps, 0),
      congestedCount: g1.filter(
        (a1) => a1.forward_tone.band === "warning" || a1.forward_tone.band === "critical" || a1.reverse_tone.band === "warning" || a1.reverse_tone.band === "critical"
      ).length
    }
  };
}
function n7(c, f = 0) {
  const d = (c + f + 24) % 24, r = Math.sin((d - 6.5) / 24 * Math.PI * 2), g = 0.35 * Math.sin((d - 10) / 12 * Math.PI * 2), D = 0.62 + 0.34 * r + 0.14 * g;
  return Math.max(0.18, Math.min(1.28, D));
}
function Gi(c) {
  const f = (Math.round(c) % 1440 + 1440) % 1440, d = String(Math.floor(f / 60)).padStart(2, "0"), r = String(f % 60).padStart(2, "0");
  return `${d}:${r}`;
}
function u7(c, f, d = 0, r = null, g = 715) {
  const C = [], U = Date.UTC(2027, 0, 2, 0, 0, 0);
  for (let M = 0; M < 49; M += 1) {
    const p = M === 24 ? 715 : M * 30, x = p / 60, O = n7(x, d), q = f.map((L, W) => {
      const e1 = (W % 5 - 2) * 0.45, F = M === 24 ? 1 : n7(x, d + e1) / n7(11.92, d + e1), _1 = r && L.id === r && Math.abs(p - g) <= 90, l1 = _1 && M !== 24 ? 1.15 : 1, I = Math.max(1e6, Math.round(L.tx_bps * F * l1)), g1 = Math.max(1e6, Math.round(L.rx_bps * F * 1)), u1 = L.capacity_bps, $ = u1 > 0 ? Math.min(99, Math.round(Math.max(I, g1) / u1 * 1e3) / 10) : 0;
      return {
        ...L,
        tx_bps: I,
        rx_bps: g1,
        utilization_pct: $,
        tx_utilization_pct: u1 > 0 ? Math.min(99, Math.round(I / u1 * 1e3) / 10) : 0,
        rx_utilization_pct: u1 > 0 ? Math.min(99, Math.round(g1 / u1 * 1e3) / 10) : 0
      };
    }), t1 = q.reduce((L, W) => L + W.tx_bps + W.rx_bps, 0);
    C.push({
      id: `bucket-${M}`,
      timestamp: new Date(U + p * 6e4).toISOString(),
      clock: Gi(p),
      total_bps: t1,
      scale: O,
      nodes: c,
      edges: q
    });
  }
  return C;
}
const Zi = [
  { uid: "sr:eu-dub-01", hostname: "dub-core-01.example.net", ip: "192.0.2.11", site_code: "DUB", site_name: "Dublin", latitude: 53.35, longitude: -6.26, is_available: !0, alert_count: 0 },
  { uid: "sr:eu-lon-01", hostname: "lon-core-01.example.net", ip: "192.0.2.12", site_code: "LON", site_name: "London", latitude: 51.51, longitude: -0.13, is_available: !0, alert_count: 0 },
  { uid: "sr:eu-ams-01", hostname: "ams-core-01.example.net", ip: "192.0.2.13", site_code: "AMS", site_name: "Amsterdam", latitude: 52.37, longitude: 4.9, is_available: !0, alert_count: 0 },
  { uid: "sr:eu-sto-01", hostname: "sto-core-01.example.net", ip: "192.0.2.14", site_code: "STO", site_name: "Stockholm", latitude: 59.33, longitude: 18.07, is_available: !0, alert_count: 0 },
  { uid: "sr:eu-par-01", hostname: "par-core-01.example.net", ip: "192.0.2.15", site_code: "PAR", site_name: "Paris", latitude: 48.86, longitude: 2.35, is_available: !0, alert_count: 0 },
  { uid: "sr:eu-fra-01", hostname: "fra-core-01.example.net", ip: "192.0.2.16", site_code: "FRA", site_name: "Frankfurt", latitude: 50.11, longitude: 8.68, is_available: !0, alert_count: 0 },
  { uid: "sr:eu-mil-01", hostname: "mil-core-01.example.net", ip: "192.0.2.17", site_code: "MIL", site_name: "Milan", latitude: 45.46, longitude: 9.19, is_available: !0, alert_count: 0 },
  { uid: "sr:eu-mad-01", hostname: "mad-core-01.example.net", ip: "192.0.2.18", site_code: "MAD", site_name: "Madrid", latitude: 40.42, longitude: -3.7, is_available: !0, alert_count: 0 }
], Vi = [
  { id: "dub-lon", source_uid: "sr:eu-dub-01", target_uid: "sr:eu-lon-01", source_if: "et-0/0/1", target_if: "et-0/0/1", capacity_bps: 1e10, tx_bps: 35e8, rx_bps: 293e6, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "lon-ams", source_uid: "sr:eu-lon-01", target_uid: "sr:eu-ams-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 1e11, tx_bps: 22e9, rx_bps: 39e9, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "lon-par", source_uid: "sr:eu-lon-01", target_uid: "sr:eu-par-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 1e11, tx_bps: 18e8, rx_bps: 21e9, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "ams-sto", source_uid: "sr:eu-ams-01", target_uid: "sr:eu-sto-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 4e10, tx_bps: 17e8, rx_bps: 81e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "ams-fra", source_uid: "sr:eu-ams-01", target_uid: "sr:eu-fra-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 1e11, tx_bps: 23e9, rx_bps: 21e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "fra-sto", source_uid: "sr:eu-fra-01", target_uid: "sr:eu-sto-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 4e10, tx_bps: 54e8, rx_bps: 15e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "par-fra", source_uid: "sr:eu-par-01", target_uid: "sr:eu-fra-01", source_if: "et-0/0/2", target_if: "et-0/0/3", capacity_bps: 4e10, tx_bps: 14e9, rx_bps: 81e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "fra-mil", source_uid: "sr:eu-fra-01", target_uid: "sr:eu-mil-01", source_if: "et-0/0/4", target_if: "et-0/0/1", capacity_bps: 6e9, tx_bps: 49e7, rx_bps: 39e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "par-mad", source_uid: "sr:eu-par-01", target_uid: "sr:eu-mad-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 1e10, tx_bps: 38e8, rx_bps: 433e6, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "mil-mad", source_uid: "sr:eu-mil-01", target_uid: "sr:eu-mad-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 1e10, tx_bps: 11e8, rx_bps: 1e9, status: "up", errors_per_sec: 0, discards_per_sec: 0 }
], Ki = [
  { uid: "sr:na-sea-01", hostname: "sea-core-01.example.net", ip: "198.51.100.11", site_code: "SEA", site_name: "Seattle", latitude: 47.61, longitude: -122.33, is_available: !0, alert_count: 0 },
  { uid: "sr:na-sjc-01", hostname: "sjc-core-01.example.net", ip: "198.51.100.12", site_code: "SJC", site_name: "San Jose", latitude: 37.34, longitude: -121.89, is_available: !0, alert_count: 0 },
  { uid: "sr:na-den-01", hostname: "den-core-01.example.net", ip: "198.51.100.13", site_code: "DEN", site_name: "Denver", latitude: 39.74, longitude: -104.99, is_available: !0, alert_count: 0 },
  { uid: "sr:na-dfw-01", hostname: "dfw-core-01.example.net", ip: "198.51.100.14", site_code: "DFW", site_name: "Dallas", latitude: 32.78, longitude: -96.8, is_available: !0, alert_count: 0 },
  { uid: "sr:na-ord-01", hostname: "ord-core-01.example.net", ip: "198.51.100.15", site_code: "ORD", site_name: "Chicago", latitude: 41.88, longitude: -87.63, is_available: !0, alert_count: 0 },
  { uid: "sr:na-iad-01", hostname: "iad-core-01.example.net", ip: "198.51.100.16", site_code: "IAD", site_name: "Ashburn", latitude: 39.04, longitude: -77.49, is_available: !0, alert_count: 0 },
  { uid: "sr:na-nyc-01", hostname: "nyc-core-01.example.net", ip: "198.51.100.17", site_code: "NYC", site_name: "New York", latitude: 40.71, longitude: -74.01, is_available: !0, alert_count: 0 },
  { uid: "sr:na-atl-01", hostname: "atl-core-01.example.net", ip: "198.51.100.18", site_code: "ATL", site_name: "Atlanta", latitude: 33.75, longitude: -84.39, is_available: !0, alert_count: 0 }
], Ji = [
  { id: "sea-sjc", source_uid: "sr:na-sea-01", target_uid: "sr:na-sjc-01", source_if: "et-0/0/1", target_if: "et-0/0/1", capacity_bps: 1e11, tx_bps: 184e8, rx_bps: 112e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "sea-den", source_uid: "sr:na-sea-01", target_uid: "sr:na-den-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 4e10, tx_bps: 62e8, rx_bps: 48e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "sjc-den", source_uid: "sr:na-sjc-01", target_uid: "sr:na-den-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 1e11, tx_bps: 31e9, rx_bps: 145e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "sjc-dfw", source_uid: "sr:na-sjc-01", target_uid: "sr:na-dfw-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 1e11, tx_bps: 24e9, rx_bps: 19e9, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "den-ord", source_uid: "sr:na-den-01", target_uid: "sr:na-ord-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 1e11, tx_bps: 275e8, rx_bps: 162e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "dfw-ord", source_uid: "sr:na-dfw-01", target_uid: "sr:na-ord-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 4e10, tx_bps: 94e8, rx_bps: 121e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "dfw-atl", source_uid: "sr:na-dfw-01", target_uid: "sr:na-atl-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 4e10, tx_bps: 256e8, rx_bps: 82e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "ord-nyc", source_uid: "sr:na-ord-01", target_uid: "sr:na-nyc-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 1e11, tx_bps: 44e9, rx_bps: 38e9, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "ord-iad", source_uid: "sr:na-ord-01", target_uid: "sr:na-iad-01", source_if: "et-0/0/4", target_if: "et-0/0/1", capacity_bps: 1e11, tx_bps: 21e9, rx_bps: 195e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "iad-nyc", source_uid: "sr:na-iad-01", target_uid: "sr:na-nyc-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 1e11, tx_bps: 56e9, rx_bps: 41e9, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "atl-iad", source_uid: "sr:na-atl-01", target_uid: "sr:na-iad-01", source_if: "et-0/0/2", target_if: "et-0/0/3", capacity_bps: 4e10, tx_bps: 138e8, rx_bps: 114e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 }
], ki = [
  { uid: "sr:gl-sjc-01", hostname: "sjc-edge-01.example.net", ip: "203.0.113.11", site_code: "SJC", site_name: "San Jose", latitude: 37.34, longitude: -121.89, is_available: !0, alert_count: 0 },
  { uid: "sr:gl-nyc-01", hostname: "nyc-edge-01.example.net", ip: "203.0.113.12", site_code: "NYC", site_name: "New York", latitude: 40.71, longitude: -74.01, is_available: !0, alert_count: 0 },
  { uid: "sr:gl-lon-01", hostname: "lon-edge-01.example.net", ip: "203.0.113.13", site_code: "LON", site_name: "London", latitude: 51.51, longitude: -0.13, is_available: !0, alert_count: 0 },
  { uid: "sr:gl-fra-01", hostname: "fra-edge-01.example.net", ip: "203.0.113.14", site_code: "FRA", site_name: "Frankfurt", latitude: 50.11, longitude: 8.68, is_available: !0, alert_count: 0 },
  { uid: "sr:gl-sin-01", hostname: "sin-edge-01.example.net", ip: "203.0.113.15", site_code: "SIN", site_name: "Singapore", latitude: 1.35, longitude: 103.82, is_available: !0, alert_count: 0 },
  { uid: "sr:gl-tyo-01", hostname: "tyo-edge-01.example.net", ip: "203.0.113.16", site_code: "TYO", site_name: "Tokyo", latitude: 35.68, longitude: 139.69, is_available: !0, alert_count: 0 },
  { uid: "sr:gl-syd-01", hostname: "syd-edge-01.example.net", ip: "203.0.113.17", site_code: "SYD", site_name: "Sydney", latitude: -33.87, longitude: 151.21, is_available: !0, alert_count: 0 }
], $i = [
  { id: "sjc-nyc", source_uid: "sr:gl-sjc-01", target_uid: "sr:gl-nyc-01", source_if: "et-0/0/1", target_if: "et-0/0/1", capacity_bps: 1e11, tx_bps: 42e9, rx_bps: 37e9, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "nyc-lon", source_uid: "sr:gl-nyc-01", target_uid: "sr:gl-lon-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 1e11, tx_bps: 64e9, rx_bps: 48e9, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "lon-fra", source_uid: "sr:gl-lon-01", target_uid: "sr:gl-fra-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 1e11, tx_bps: 34e9, rx_bps: 29e9, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "fra-sin", source_uid: "sr:gl-fra-01", target_uid: "sr:gl-sin-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 4e10, tx_bps: 152e8, rx_bps: 118e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "sin-tyo", source_uid: "sr:gl-sin-01", target_uid: "sr:gl-tyo-01", source_if: "et-0/0/2", target_if: "et-0/0/1", capacity_bps: 4e10, tx_bps: 185e8, rx_bps: 141e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "sin-syd", source_uid: "sr:gl-sin-01", target_uid: "sr:gl-syd-01", source_if: "et-0/0/3", target_if: "et-0/0/1", capacity_bps: 2e10, tx_bps: 64e8, rx_bps: 52e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 },
  { id: "tyo-syd", source_uid: "sr:gl-tyo-01", target_uid: "sr:gl-syd-01", source_if: "et-0/0/2", target_if: "et-0/0/2", capacity_bps: 2e10, tx_bps: 41e8, rx_bps: 37e8, status: "up", errors_per_sec: 0, discards_per_sec: 0 }
], i7 = Object.freeze({
  europe: {
    id: "europe",
    name: "European Backbone",
    caption: "A day of traffic on a NetMap",
    region: "europe",
    defaultIndex: 24,
    frames: u7(Zi, Vi, 0, "fra-mil", 715)
  },
  north_america: {
    id: "north_america",
    name: "North America Core",
    caption: "North America Core Backbone",
    region: "north_america",
    defaultIndex: 24,
    frames: u7(Ki, Ji, -5, "iad-nyc", 715)
  },
  global: {
    id: "global",
    name: "Global Transoceanic Edge",
    caption: "Global Transoceanic Edge",
    region: "global",
    defaultIndex: 24,
    frames: u7(ki, $i, 3, "nyc-lon", 715)
  }
});
function Wi(c) {
  return c && i7[c] ? i7[c] : i7.europe;
}
const Fi = `
.sr-wm-root {
  --wm-bg: radial-gradient(circle at 50% 44%, #111c2c 0%, #0b131e 68%, #070d15 100%);
  --wm-land: #152233;
  --wm-border: #3c5672;
  --wm-grid: rgba(148, 163, 184, 0.08);
  --wm-text: #e6eef7;
  --wm-text-strong: #f8fafc;
  --wm-text-muted: #9fb3c8;
  --wm-caption: #cbd5e1;
  --wm-surface: rgba(12, 20, 31, 0.86);
  --wm-surface-solid: #0e1724;
  --wm-surface-deep: #0a121c;
  --wm-surface-card: rgba(16, 27, 42, 0.65);
  --wm-surface-border: rgba(148, 163, 184, 0.26);
  --wm-btn-bg: rgba(18, 29, 44, 0.8);
  --wm-btn-hover: rgba(30, 48, 72, 0.92);
  --wm-btn-border: rgba(226, 232, 240, 0.28);
  --wm-btn-active-bg: rgba(79, 154, 98, 0.24);
  --wm-btn-active-border: #5bc274;
  --wm-btn-active-text: #dcfce7;
  --wm-pill-bg: #0f1824;
  --wm-pill-border: rgba(226, 232, 240, 0.56);
  --wm-pill-text: #f1f5f9;
  --wm-node-halo: #0b131e;
  --wm-node-core: #0c1522;
  --wm-node-label: #f1f5f9;
  --wm-node-label-stroke: #0b131e;
  --wm-playhead: #ffffff;
  --wm-spark-fill: #4f9a62;
  --wm-spark-stroke: #76c88a;
  --wm-focus: #6ee78b;
  --wm-arrow-stroke: rgba(11, 19, 30, 0.45);
  --wm-backdrop: rgba(4, 8, 14, 0.68);
  color-scheme: dark;
  position: relative;
  width: 100%;
  height: 100%;
  min-height: 640px;
  overflow: hidden;
  background: var(--wm-bg);
  color: var(--wm-text);
  font-family: -apple-system, BlinkMacSystemFont, "Inter", "Segoe UI", Roboto, sans-serif;
  user-select: none;
  border-radius: 6px;
}

.sr-wm-root[data-theme="light"] {
  --wm-bg: radial-gradient(circle at 50% 44%, #eef4fa 0%, #e4edf6 70%, #d8e4f0 100%);
  --wm-land: #f9fbfd;
  --wm-border: #8fa6bf;
  --wm-grid: rgba(51, 65, 85, 0.08);
  --wm-text: #0f172a;
  --wm-text-strong: #020617;
  --wm-text-muted: #475569;
  --wm-caption: #334155;
  --wm-surface: rgba(255, 255, 255, 0.92);
  --wm-surface-solid: #ffffff;
  --wm-surface-deep: #f8fafc;
  --wm-surface-card: #f1f5f9;
  --wm-surface-border: rgba(71, 85, 105, 0.28);
  --wm-btn-bg: #ffffff;
  --wm-btn-hover: #f1f5f9;
  --wm-btn-border: rgba(71, 85, 105, 0.36);
  --wm-btn-active-bg: rgba(47, 125, 70, 0.14);
  --wm-btn-active-border: #2f7d46;
  --wm-btn-active-text: #14532d;
  --wm-pill-bg: #ffffff;
  --wm-pill-border: #475569;
  --wm-pill-text: #0f172a;
  --wm-node-halo: #e4edf6;
  --wm-node-core: #ffffff;
  --wm-node-label: #0f172a;
  --wm-node-label-stroke: #f8fafc;
  --wm-playhead: #0f172a;
  --wm-spark-fill: #2f7d46;
  --wm-spark-stroke: #1f6334;
  --wm-focus: #1f6334;
  --wm-arrow-stroke: rgba(255, 255, 255, 0.65);
  --wm-backdrop: rgba(15, 23, 42, 0.45);
  color-scheme: light;
}

.sr-wm-stage {
  position: absolute;
  inset: 0;
  cursor: grab;
  touch-action: none;
}

.sr-wm-stage[data-dragging="true"] {
  cursor: grabbing;
}

.sr-wm-svg {
  width: 100%;
  height: 100%;
  display: block;
}

.sr-wm-country {
  fill: var(--wm-land);
  stroke: var(--wm-border);
  stroke-width: 0.9;
  stroke-linejoin: round;
  vector-effect: non-scaling-stroke;
}

.sr-wm-arrow {
  transition: opacity 120ms ease, filter 120ms ease;
  cursor: pointer;
}

.sr-wm-arrow:hover {
  filter: brightness(1.12);
}

.sr-wm-rate-box {
  fill: var(--wm-pill-bg);
  fill-opacity: 0.95;
  stroke: var(--wm-pill-border);
  stroke-width: 1;
}

.sr-wm-rate-text {
  fill: var(--wm-pill-text);
  font-size: 11px;
  font-weight: 600;
  font-variant-numeric: tabular-nums;
  pointer-events: none;
}

.sr-wm-node-label {
  fill: var(--wm-node-label);
  font-size: 14.5px;
  font-weight: 600;
  letter-spacing: -0.01em;
  paint-order: stroke;
  stroke: var(--wm-node-label-stroke);
  stroke-width: 3.6px;
  stroke-linejoin: round;
  pointer-events: none;
}

.sr-wm-hud-top {
  position: absolute;
  top: 14px;
  right: 14px;
  z-index: 10;
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: flex-end;
  gap: 8px;
  pointer-events: none;
}

.sr-wm-hud-group {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  background: var(--wm-surface);
  backdrop-filter: blur(8px);
  border: 1px solid var(--wm-surface-border);
  border-radius: 6px;
  padding: 4px 6px;
  pointer-events: auto;
}

.sr-wm-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  min-block-size: 28px;
  min-inline-size: 28px;
  padding: 4px 10px;
  border-radius: 4px;
  border: 1px solid var(--wm-btn-border);
  background: var(--wm-btn-bg);
  color: var(--wm-text-strong);
  font: inherit;
  font-size: 12px;
  font-weight: 500;
  line-height: 1.2;
  cursor: pointer;
  transition: background-color 120ms ease, border-color 120ms ease;
}

.sr-wm-btn:hover {
  background: var(--wm-btn-hover);
}

.sr-wm-btn[aria-pressed="true"] {
  background: var(--wm-btn-active-bg);
  border-color: var(--wm-btn-active-border);
  color: var(--wm-btn-active-text);
}

.sr-wm-btn:focus-visible,
.sr-wm-select:focus-visible,
.sr-wm-input:focus-visible,
.sr-wm-textarea:focus-visible {
  outline: 2px solid var(--wm-focus);
  outline-offset: 2px;
}

.sr-wm-btn-ghost {
  border-color: transparent;
  background: transparent;
  padding: 4px 6px;
}

.sr-wm-btn-ghost:hover {
  background: rgba(148, 163, 184, 0.18);
  border-color: transparent;
}

.sr-wm-btn-primary {
  background: #2f7d46;
  border-color: #2f7d46;
  color: #ffffff;
}

.sr-wm-btn-primary:hover {
  background: #3b9155;
}

.sr-wm-btn-danger {
  border-color: rgba(220, 38, 38, 0.45);
  color: #ef4444;
}

.sr-wm-root[data-theme="dark"] .sr-wm-btn-danger {
  color: #fecaca;
}

.sr-wm-btn-danger:hover {
  background: rgba(220, 38, 38, 0.18);
}

.sr-wm-select {
  min-block-size: 28px;
  padding: 3px 8px;
  border-radius: 4px;
  border: 1px solid var(--wm-surface-border);
  background: var(--wm-surface-deep);
  color: var(--wm-text-strong);
  font: inherit;
  font-size: 12px;
  font-weight: 500;
}

.sr-wm-tour-dot {
  width: 7px;
  height: 7px;
  border-radius: 999px;
  background: #52c46d;
  box-shadow: 0 0 0 2px rgba(82, 196, 109, 0.28);
}

.sr-wm-inspector {
  position: absolute;
  top: 14px;
  left: 14px;
  z-index: 10;
  width: 288px;
  max-width: calc(100% - 28px);
  background: var(--wm-surface);
  backdrop-filter: blur(8px);
  border: 1px solid var(--wm-surface-border);
  border-radius: 6px;
  padding: 10px 12px;
  font-size: 12px;
  color: var(--wm-text);
  user-select: text;
}

.sr-wm-inspector-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  margin-bottom: 6px;
}

.sr-wm-inspector-title {
  margin: 0;
  font-size: 13px;
  font-weight: 600;
  color: var(--wm-text-strong);
}

.sr-wm-inspector-grid {
  display: grid;
  grid-template-columns: 1fr 1fr;
  gap: 6px;
  margin-top: 6px;
  font-variant-numeric: tabular-nums;
}

.sr-wm-metric-pill {
  border: 1px solid var(--wm-surface-border);
  border-radius: 4px;
  padding: 5px 7px;
  background: var(--wm-surface-card);
}

.sr-wm-metric-label {
  display: block;
  font-size: 10.5px;
  color: var(--wm-text-muted);
  margin-bottom: 2px;
}

.sr-wm-metric-val {
  font-size: 13px;
  font-weight: 600;
  color: var(--wm-text-strong);
}

.sr-wm-bottom-wrap {
  position: absolute;
  left: 0;
  right: 0;
  bottom: 16px;
  z-index: 10;
  display: flex;
  justify-content: center;
  padding: 0 16px;
  pointer-events: none;
}

.sr-wm-bottom-bar {
  position: relative;
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 14px;
  padding: 8px 16px;
  background: var(--wm-surface);
  backdrop-filter: blur(8px);
  border: 1px solid var(--wm-surface-border);
  border-radius: 6px;
  pointer-events: auto;
  max-width: 100%;
  overflow: hidden;
}

.sr-wm-pause-btn {
  min-inline-size: 74px;
  min-block-size: 32px;
  padding: 4px 14px;
  border-radius: 3px;
  border: 1px solid var(--wm-btn-border);
  background: var(--wm-btn-bg);
  color: var(--wm-text-strong);
  font: inherit;
  font-size: 13.5px;
  font-weight: 500;
  cursor: pointer;
}

.sr-wm-pause-btn:hover {
  background: var(--wm-btn-hover);
}

.sr-wm-pause-btn:focus-visible {
  outline: 2px solid var(--wm-focus);
  outline-offset: 2px;
}

.sr-wm-scrubber-box {
  position: relative;
  width: 184px;
  height: 32px;
  display: flex;
  align-items: center;
}

.sr-wm-sparkline-svg {
  width: 100%;
  height: 28px;
  display: block;
  pointer-events: none;
}

.sr-wm-range {
  --slider-track-size: 28px;
  --slider-thumb-size: 4px;
  appearance: none;
  position: absolute;
  inset: 0;
  inline-size: 100%;
  block-size: 32px;
  margin: 0;
  padding: 0;
  border: 0;
  background: transparent;
  cursor: ew-resize;
}

.sr-wm-range::-webkit-slider-runnable-track {
  block-size: var(--slider-track-size);
  border: 0;
  background: transparent;
}

.sr-wm-range::-webkit-slider-thumb {
  -webkit-appearance: none;
  appearance: none;
  inline-size: 3px;
  block-size: 30px;
  margin-block-start: -1px;
  border: 0;
  border-radius: 1px;
  background: var(--wm-playhead);
}

.sr-wm-range::-moz-range-track {
  block-size: var(--slider-track-size);
  border: 0;
  background: transparent;
}

.sr-wm-range::-moz-range-thumb {
  inline-size: 3px;
  block-size: 30px;
  border: 0;
  border-radius: 1px;
  background: var(--wm-playhead);
}

.sr-wm-range:focus-visible {
  outline: 2px solid var(--wm-focus);
  outline-offset: 3px;
  border-radius: 3px;
}

.sr-wm-clock {
  font-size: 14px;
  font-weight: 700;
  font-variant-numeric: tabular-nums;
  color: var(--wm-text-strong);
  min-width: 44px;
}

.sr-wm-caption {
  font-size: 14px;
  font-weight: 400;
  color: var(--wm-caption);
  white-space: nowrap;
}

.sr-wm-tour-chip {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 2px 8px;
  border-radius: 999px;
  background: var(--wm-btn-active-bg);
  border: 1px solid var(--wm-btn-active-border);
  color: var(--wm-btn-active-text);
  font-size: 11.5px;
  font-weight: 600;
  font-variant-numeric: tabular-nums;
}

.sr-wm-tour-progress {
  position: absolute;
  left: 0;
  right: 0;
  bottom: 0;
  height: 2px;
  background: rgba(148, 163, 184, 0.16);
}

.sr-wm-tour-progress-fill {
  height: 100%;
  background: #4f9a62;
  transition: width 250ms linear;
}

.sr-wm-zoom-group {
  position: absolute;
  right: 14px;
  bottom: 72px;
  z-index: 9;
  display: flex;
  flex-direction: column;
  gap: 4px;
  background: var(--wm-surface);
  border: 1px solid var(--wm-surface-border);
  border-radius: 6px;
  padding: 4px;
}

/* Native <dialog> slide-over drawer following modern-web-guidance dialog rules */
dialog.sr-wm-dialog {
  margin: 0 0 0 auto;
  padding: 0;
  width: min(520px, 96vw);
  max-width: 100vw;
  height: 100dvh;
  max-height: 100dvh;
  border: 0;
  border-left: 1px solid var(--wm-surface-border);
  background: var(--wm-surface-solid);
  color: var(--wm-text);
  user-select: text;
}

dialog.sr-wm-dialog[open] {
  display: flex;
  flex-direction: column;
}

dialog.sr-wm-dialog:modal {
  overscroll-behavior: contain;
}

dialog.sr-wm-dialog::backdrop {
  background: var(--wm-backdrop);
  backdrop-filter: blur(3px);
  overflow: hidden;
  overscroll-behavior: contain;
}

.sr-wm-dialog-header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 14px 18px;
  border-bottom: 1px solid var(--wm-surface-border);
}

.sr-wm-dialog-title {
  margin: 0;
  font-size: 16px;
  font-weight: 600;
  color: var(--wm-text-strong);
}

.sr-wm-dialog-body {
  flex: 1;
  overflow-y: auto;
  padding: 16px 18px;
  display: flex;
  flex-direction: column;
  gap: 16px;
}

.sr-wm-dialog-footer {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding: 12px 18px;
  border-top: 1px solid var(--wm-surface-border);
  background: var(--wm-surface-deep);
}

.sr-wm-section {
  border: 1px solid var(--wm-surface-border);
  border-radius: 6px;
  padding: 12px;
  background: var(--wm-surface-card);
  display: flex;
  flex-direction: column;
  gap: 10px;
}

.sr-wm-section-title {
  margin: 0;
  font-size: 13px;
  font-weight: 600;
  text-transform: uppercase;
  letter-spacing: 0.04em;
  color: var(--wm-text-muted);
}

.sr-wm-field {
  display: flex;
  flex-direction: column;
  gap: 4px;
}

.sr-wm-field label {
  font-size: 12px;
  font-weight: 500;
  color: var(--wm-text);
}

.sr-wm-hint {
  font-size: 11px;
  color: var(--wm-text-muted);
}

.sr-wm-input,
.sr-wm-textarea {
  width: 100%;
  box-sizing: border-box;
  padding: 7px 9px;
  border-radius: 4px;
  border: 1px solid var(--wm-surface-border);
  background: var(--wm-surface-deep);
  color: var(--wm-text-strong);
  font: inherit;
  font-size: 12.5px;
}

.sr-wm-textarea {
  font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
  font-size: 11.5px;
  resize: vertical;
  min-height: 48px;
}

.sr-wm-row {
  display: grid;
  grid-template-columns: 1fr 1fr;
  gap: 10px;
}

.sr-wm-check-row {
  display: flex;
  align-items: center;
  gap: 8px;
  font-size: 13px;
  color: var(--wm-text-strong);
}

.sr-wm-check-row input[type="checkbox"] {
  accent-color: #2f7d46;
  width: 16px;
  height: 16px;
}

.sr-wm-preset-row {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
}

.sr-wm-map-list {
  list-style: none;
  margin: 0;
  padding: 0;
  display: flex;
  flex-direction: column;
  gap: 6px;
}

.sr-wm-map-item {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding: 7px 9px;
  border-radius: 4px;
  border: 1px solid var(--wm-surface-border);
  background: var(--wm-surface-deep);
}

.sr-wm-map-item[data-selected="true"] {
  border-color: var(--wm-btn-active-border);
  background: var(--wm-btn-active-bg);
}

.sr-wm-map-item-btn {
  flex: 1;
  text-align: left;
  background: transparent;
  border: 0;
  padding: 2px 4px;
  color: var(--wm-text-strong);
  font: inherit;
  font-size: 12.5px;
  font-weight: 500;
  cursor: pointer;
}

.sr-wm-map-item-btn:focus-visible {
  outline: 2px solid var(--wm-focus);
  outline-offset: 2px;
  border-radius: 3px;
}

.sr-wm-table {
  width: 100%;
  border-collapse: collapse;
  font-size: 11.5px;
  font-variant-numeric: tabular-nums;
}

.sr-wm-table th,
.sr-wm-table td {
  padding: 5px 6px;
  border-bottom: 1px solid var(--wm-surface-border);
  text-align: left;
}

.sr-wm-table th {
  color: var(--wm-text-muted);
  font-weight: 600;
}

.sr-wm-sr-only {
  position: absolute !important;
  clip-path: inset(50%) !important;
  overflow: hidden !important;
  width: 1px !important;
  height: 1px !important;
  margin: -1px !important;
  padding: 0 !important;
  border: 0 !important;
  white-space: nowrap !important;
}

@media (forced-colors: active) {
  .sr-wm-btn,
  .sr-wm-pause-btn,
  .sr-wm-hud-group,
  .sr-wm-bottom-bar,
  dialog.sr-wm-dialog {
    border: 1px solid ButtonText;
  }
  .sr-wm-range:focus-visible,
  .sr-wm-btn:focus-visible {
    outline: 2px solid Highlight;
  }
}
`;
function wn(c) {
  const f = String(c || "").length;
  return Math.max(36, f * 7.2 + 12);
}
function Un() {
  const c = bi(), f = Dn(), d = xi(), r = vi(), g = Si(), D = gi(), C = _n("dashboard.preferences.write"), U = _n("navigation.open"), M = yi("devices", { decode: "auto" }), p = X.useMemo(() => {
    let m = null;
    try {
      m = d.get(t7, null);
    } catch {
      m = null;
    }
    return M6(f, m);
  }, [f, d]), [x, O] = X.useState(p), [q, t1] = X.useState([]), [L, W] = X.useState([]), [e1, F] = X.useState(!1), [_1, l1] = X.useState(null), [I, g1] = X.useState(!1), [u1, $] = X.useState(null), [a1, d1] = X.useState(null), [x1, A1] = X.useState(""), [m1, H1] = X.useState({ zoom: 1, panX: 0, panY: 0 }), [O1, B1] = X.useState(!1), [A, Y] = X.useState(!1), [V, w1] = X.useState({ width: 1120, height: 680 }), [v1, b] = X.useState(x.tour_interval_seconds), [N, H] = X.useState(!1), [B, K] = X.useState(x), [s1, r1] = X.useState(x.active_map_id), [I1, Y1] = X.useState(""), [x0, t0] = X.useState(""), ht = X.useRef(null), u4 = X.useRef(null), X2 = X.useRef(null), _t = X.useRef("");
  X.useEffect(() => {
    const m = ht.current;
    if (!m || typeof ResizeObserver > "u") return;
    const R = () => {
      const J = m.getBoundingClientRect();
      J.width > 120 && J.height > 120 && w1({ width: Math.round(J.width), height: Math.round(J.height) });
    };
    R();
    const Q = new ResizeObserver(R);
    return Q.observe(m), () => Q.disconnect();
  }, []), X.useEffect(() => {
    const m = typeof c?.fetch == "function" ? c.fetch : typeof fetch == "function" ? fetch : null;
    if (!m) return;
    let R = !0;
    return m("/api/v1/topology/replay", {
      credentials: "same-origin",
      headers: { accept: "application/json" }
    }).then((Q) => Q && Q.ok ? Q.json() : null).then((Q) => {
      if (!R || !Q) return;
      const J = Yi(Q);
      Array.isArray(J.live?.edges) && t1(J.live.edges), Array.isArray(J.frames) && W(J.frames);
    }).catch(() => {
    }), () => {
      R = !1;
    };
  }, [c]);
  const K2 = X.useMemo(() => {
    const m = x.maps.findIndex((R) => R.id === x.active_map_id);
    return m >= 0 ? m : 0;
  }, [x.maps, x.active_map_id]), l2 = x.maps[K2] || x.maps[0], Q2 = X.useCallback(
    (m) => {
      if (O(m), !!C)
        try {
          d.set(t7, m);
        } catch {
        }
    },
    [C, d]
  ), J2 = X.useCallback(
    (m) => {
      if (!m || typeof r?.update != "function") return;
      const { primaryQuery: R, frameQueries: Q } = Ui(m), J = JSON.stringify({ primaryQuery: R, frameQueries: Q });
      if (J !== _t.current) {
        _t.current = J;
        try {
          r.update(R, Q);
        } catch {
        }
      }
    },
    [r]
  ), W0 = X.useCallback(
    (m, { announce: R = !1 } = {}) => {
      const Q = x.maps[m];
      if (!Q) return;
      const J = { ...x, active_map_id: Q.id };
      Q2(J), H1({ zoom: 1, panX: 0, panY: 0 }), d1(null), $(null), l1(null), b(J.tour_interval_seconds), J2(Q), R && A1(`Switched weathermap to ${Q.name}`);
    },
    [x, Q2, J2]
  );
  X.useEffect(() => {
    b(x.tour_interval_seconds);
  }, [x.tour_interval_seconds, x.active_map_id, x.tour_enabled]), X.useEffect(() => {
    if (!x.tour_enabled || x.maps.length <= 1 || N || x.pause_tour_on_hover && A) return;
    const R = setInterval(() => {
      b((Q) => {
        if (Q <= 1) {
          const J = e7(K2, x.maps.length, 1), E1 = x.maps[J];
          return E1 && (O((t2) => {
            const j1 = { ...t2, active_map_id: E1.id };
            if (C)
              try {
                d.set(t7, j1);
              } catch {
              }
            return j1;
          }), H1({ zoom: 1, panX: 0, panY: 0 }), d1(null), l1(null), J2(E1), A1(`Tour advanced to ${E1.name}`)), x.tour_interval_seconds;
        }
        return Q - 1;
      });
    }, 1e3);
    return () => clearInterval(R);
  }, [
    x.tour_enabled,
    x.tour_interval_seconds,
    x.pause_tour_on_hover,
    x.maps,
    K2,
    N,
    A,
    C,
    d,
    J2
  ]);
  const yt = X.useMemo(
    () => Wi(l2?.preview_scenario || l2?.region),
    [l2?.preview_scenario, l2?.region]
  ), w0 = X.useMemo(
    () => ji(x.map_theme, D),
    [x.map_theme, D]
  ), S1 = X.useMemo(
    () => Qi({
      devices: M,
      liveEdges: q,
      replayFrames: L,
      timelineIndex: _1,
      activeMap: l2,
      syntheticScenario: yt,
      forceSynthetic: I,
      effectiveTheme: w0
    }),
    [M, q, L, _1, l2, yt, I, w0]
  );
  X.useEffect(() => {
    if (!e1 || S1.timeline.count <= 1) return;
    const m = setInterval(() => {
      l1((R) => ((R === null ? S1.timeline.index : R) + 1) % S1.timeline.count);
    }, 900);
    return () => clearInterval(m);
  }, [e1, S1.timeline.count, S1.timeline.index]), X.useEffect(() => {
    const m = u4.current;
    if (!m) return;
    N ? m.open || (typeof m.showModal == "function" ? m.showModal() : m.setAttribute("open", "")) : m.open && m.close();
    const R = () => {
      m.returnValue = "", H(!1);
    };
    m.addEventListener("close", R);
    let Q = !1;
    const J = (j1) => {
      const p2 = m.getBoundingClientRect();
      return j1.clientX < p2.left || j1.clientX > p2.right || j1.clientY < p2.top || j1.clientY > p2.bottom;
    }, E1 = (j1) => {
      Q = J(j1);
    }, t2 = (j1) => {
      Q && J(j1) && !("closedBy" in HTMLDialogElement.prototype) && m.close(), Q = !1;
    };
    return m.addEventListener("pointerdown", E1), m.addEventListener("pointerup", t2), () => {
      m.removeEventListener("close", R), m.removeEventListener("pointerdown", E1), m.removeEventListener("pointerup", t2);
    };
  }, [N]);
  const d2 = X.useCallback(() => {
    K(x), r1(x.active_map_id), Y1(JSON.stringify(x, null, 2)), t0(""), H(!0);
  }, [x]), E6 = X.useCallback(
    (m) => {
      m.preventDefault();
      const R = M6(f, B);
      Q2(R);
      const Q = R.maps.find((J) => J.id === R.active_map_id) || R.maps[0];
      J2(Q), b(R.tour_interval_seconds), A1("Weathermap configuration saved"), H(!1);
    },
    [B, f, Q2, J2]
  ), u5 = X.useCallback(() => {
    const m = { ...x, tour_enabled: !x.tour_enabled };
    Q2(m), b(m.tour_interval_seconds), A1(m.tour_enabled ? `Tour mode started (${m.tour_interval_seconds}s interval)` : "Tour mode paused");
  }, [x, Q2]), i5 = X.useCallback(() => {
    const m = a5.indexOf(x.map_theme), R = a5[(m + 1) % a5.length], Q = { ...x, map_theme: R };
    Q2(Q), A1(`Map theme switched to ${R}`);
  }, [x, Q2]), e0 = X.useMemo(
    () => Ai(S1.sites, l2?.region || "auto", V.width, V.height, m1),
    [S1.sites, l2?.region, V.width, V.height, m1]
  ), N6 = X.useMemo(() => Ti(e0), [e0]), a0 = X.useMemo(() => {
    const m = /* @__PURE__ */ new Map();
    for (const R of S1.sites)
      m.set(R.site_id, e0.project(R.latitude, R.longitude));
    return m;
  }, [S1.sites, e0]), D6 = X.useMemo(
    () => Bi(S1.sites, S1.links, a0),
    [S1.sites, S1.links, a0]
  ), O6 = X.useMemo(() => {
    const m = [], R = [];
    for (const J of S1.links) {
      const E1 = a0.get(J.source_site_id), t2 = a0.get(J.target_site_id);
      if (!E1 || !t2) continue;
      const j1 = qi(E1, t2, J.forward_half_w, J.reverse_half_w);
      if (!j1) continue;
      const p2 = wn(J.forward_label), s4 = wn(J.reverse_label);
      R.push({ key: `${J.id}:fwd`, x: j1.forward.labelX, y: j1.forward.labelY, w: p2, h: 20 }), R.push({ key: `${J.id}:rev`, x: j1.reverse.labelX, y: j1.reverse.labelY, w: s4, h: 20 }), m.push({ link: J, geom: j1, fwdPillW: p2, revPillW: s4 });
    }
    const Q = Hi(R);
    return m.map((J) => ({
      ...J,
      fwdPos: Q.get(`${J.link.id}:fwd`) || { x: J.geom.forward.labelX, y: J.geom.forward.labelY },
      revPos: Q.get(`${J.link.id}:rev`) || { x: J.geom.reverse.labelX, y: J.geom.reverse.labelY }
    }));
  }, [S1.links, a0]), k2 = X.useMemo(
    () => Xi(S1.timeline.series, 184, 28),
    [S1.timeline.series]
  ), f2 = S1.timeline.count > 1 ? S1.timeline.index / (S1.timeline.count - 1) * 100 : 100, $2 = X.useCallback((m) => {
    m.preventDefault();
    const R = m.deltaY < 0 ? 1.15 : 0.87;
    H1((Q) => ({
      ...Q,
      zoom: Math.max(0.65, Math.min(6, Math.round(Q.zoom * R * 100) / 100))
    }));
  }, []), m2 = X.useCallback((m) => {
    m.button === 0 && (m.target.closest("button, input, select, a, .sr-wm-arrow, .sr-wm-node") || (X2.current = { startX: m.clientX, startY: m.clientY, origPanX: m1.panX, origPanY: m1.panY }, B1(!0)));
  }, [m1.panX, m1.panY]), j6 = X.useCallback((m) => {
    const R = X2.current;
    R && H1((Q) => ({
      ...Q,
      panX: R.origPanX + (m.clientX - R.startX),
      panY: R.origPanY + (m.clientY - R.startY)
    }));
  }, []), c5 = X.useCallback(() => {
    X2.current = null, B1(!1);
  }, []), i4 = X.useCallback(
    (m) => {
      if (!(!m || !U))
        try {
          g.toDevice(m);
        } catch {
        }
    },
    [U, g]
  ), P1 = B.maps.find((m) => m.id === s1) || B.maps[0], w2 = (m) => {
    P1 && K((R) => ({
      ...R,
      maps: R.maps.map((Q) => Q.id === P1.id ? { ...Q, ...m } : Q)
    }));
  }, gt = () => {
    const m = B.maps.length + 1, Q = {
      ...d7(f)[0],
      id: `weathermap-${Date.now().toString(36)}`,
      name: `Custom Weathermap ${m}`,
      caption: `Custom Weathermap ${m}`,
      region: "auto"
    };
    K((J) => ({ ...J, maps: [...J.maps, Q] })), r1(Q.id);
  }, l0 = (m) => {
    const R = {
      ...m,
      id: `${m.id}-copy-${Date.now().toString(36)}`,
      name: `${m.name} (Copy)`,
      caption: `${m.caption} (Copy)`
    };
    K((Q) => ({ ...Q, maps: [...Q.maps, R] })), r1(R.id);
  }, F0 = (m, R) => {
    const Q = m + R;
    Q < 0 || Q >= B.maps.length || K((J) => {
      const E1 = [...J.maps], [t2] = E1.splice(m, 1);
      return E1.splice(Q, 0, t2), { ...J, maps: E1 };
    });
  }, I0 = (m) => {
    B.maps.length <= 1 || K((R) => {
      const Q = R.maps.filter((E1) => E1.id !== m), J = R.active_map_id === m ? Q[0].id : R.active_map_id;
      return s1 === m && r1(Q[0].id), { ...R, maps: Q, active_map_id: J };
    });
  }, C6 = () => {
    try {
      const m = Ri(I1, f);
      K(m), r1(m.active_map_id), t0("");
    } catch (m) {
      t0(m?.message || "Invalid JSON configuration");
    }
  }, y1 = a1 || u1, c4 = x.tour_enabled && x.tour_interval_seconds > 0 ? Math.max(0, Math.min(100, (x.tour_interval_seconds - v1) / x.tour_interval_seconds * 100)) : 0;
  return /* @__PURE__ */ y.jsxs(
    "div",
    {
      className: "sr-wm-root",
      "data-theme": w0,
      onMouseEnter: () => Y(!0),
      onMouseLeave: () => Y(!1),
      children: [
        /* @__PURE__ */ y.jsx("style", { children: Fi }),
        /* @__PURE__ */ y.jsx("div", { className: "sr-wm-sr-only", "aria-live": "polite", "aria-atomic": "true", children: x1 }),
        /* @__PURE__ */ y.jsx(
          "div",
          {
            ref: ht,
            className: "sr-wm-stage",
            "data-dragging": O1 ? "true" : "false",
            onWheel: $2,
            onPointerDown: m2,
            onPointerMove: j6,
            onPointerUp: c5,
            onPointerCancel: c5,
            children: /* @__PURE__ */ y.jsxs(
              "svg",
              {
                className: "sr-wm-svg",
                viewBox: `0 0 ${V.width} ${V.height}`,
                role: "img",
                "aria-label": `Network weathermap: ${l2?.caption || l2?.name || "Network Weathermap"} showing ${S1.summary.siteCount} sites and ${S1.summary.linkCount} bidirectional links`,
                children: [
                  /* @__PURE__ */ y.jsx("title", { children: l2?.caption || l2?.name || "Network Weathermap" }),
                  x.show_basemap ? /* @__PURE__ */ y.jsx("g", { "aria-hidden": "true", children: N6.map((m, R) => /* @__PURE__ */ y.jsx("path", { d: m, className: "sr-wm-country" }, R)) }) : null,
                  /* @__PURE__ */ y.jsx("g", { children: O6.map(({ link: m, geom: R, fwdPillW: Q, revPillW: J, fwdPos: E1, revPos: t2 }) => {
                    const j1 = a1?.kind === "link" && a1.data.id === m.id;
                    return /* @__PURE__ */ y.jsxs(
                      "g",
                      {
                        className: "sr-wm-arrow",
                        opacity: j1 ? 1 : 0.94,
                        onMouseEnter: () => $({ kind: "link", data: m }),
                        onMouseLeave: () => $((p2) => p2?.kind === "link" && p2.data.id === m.id ? null : p2),
                        onClick: () => d1({ kind: "link", data: m }),
                        children: [
                          /* @__PURE__ */ y.jsx(
                            "path",
                            {
                              d: R.forward.path,
                              fill: m.forward_tone.fill,
                              stroke: j1 ? w0 === "light" ? "#0f172a" : "#ffffff" : "var(--wm-arrow-stroke)",
                              strokeWidth: j1 ? 1.5 : 0.7,
                              strokeDasharray: m.forward_tone.dashed ? "5 3" : void 0,
                              children: /* @__PURE__ */ y.jsx("title", { children: `${m.source_name} -> ${m.target_name}: ${m.forward_label} (${m.forward_pct}% ${m.forward_tone.label})` })
                            }
                          ),
                          /* @__PURE__ */ y.jsx(
                            "path",
                            {
                              d: R.reverse.path,
                              fill: m.reverse_tone.fill,
                              stroke: j1 ? w0 === "light" ? "#0f172a" : "#ffffff" : "var(--wm-arrow-stroke)",
                              strokeWidth: j1 ? 1.5 : 0.7,
                              strokeDasharray: m.reverse_tone.dashed ? "5 3" : void 0,
                              children: /* @__PURE__ */ y.jsx("title", { children: `${m.target_name} -> ${m.source_name}: ${m.reverse_label} (${m.reverse_pct}% ${m.reverse_tone.label})` })
                            }
                          ),
                          /* @__PURE__ */ y.jsx(
                            "rect",
                            {
                              x: E1.x - Q / 2,
                              y: E1.y - 10,
                              width: Q,
                              height: 20,
                              rx: 2,
                              className: "sr-wm-rate-box"
                            }
                          ),
                          /* @__PURE__ */ y.jsx(
                            "text",
                            {
                              x: E1.x,
                              y: E1.y + 3.8,
                              textAnchor: "middle",
                              className: "sr-wm-rate-text",
                              children: m.forward_label
                            }
                          ),
                          /* @__PURE__ */ y.jsx(
                            "rect",
                            {
                              x: t2.x - J / 2,
                              y: t2.y - 10,
                              width: J,
                              height: 20,
                              rx: 2,
                              className: "sr-wm-rate-box"
                            }
                          ),
                          /* @__PURE__ */ y.jsx(
                            "text",
                            {
                              x: t2.x,
                              y: t2.y + 3.8,
                              textAnchor: "middle",
                              className: "sr-wm-rate-text",
                              children: m.reverse_label
                            }
                          )
                        ]
                      },
                      m.id
                    );
                  }) }),
                  /* @__PURE__ */ y.jsx("g", { children: S1.sites.map((m) => {
                    const R = a0.get(m.site_id);
                    if (!R) return null;
                    const Q = D6.get(m.site_id) || { dx: 12, dy: 4, anchor: "start" }, J = m.is_available ? m.alert_count > 0 ? "#ca8a04" : w0 === "light" ? "#1f7a3d" : "#52c46d" : "#dc2626";
                    return /* @__PURE__ */ y.jsxs(
                      "g",
                      {
                        className: "sr-wm-node",
                        transform: `translate(${R.x.toFixed(1)}, ${R.y.toFixed(1)})`,
                        style: { cursor: "pointer" },
                        onMouseEnter: () => $({ kind: "site", data: m }),
                        onMouseLeave: () => $((E1) => E1?.kind === "site" && E1.data.site_id === m.site_id ? null : E1),
                        onClick: () => d1({ kind: "site", data: m }),
                        children: [
                          /* @__PURE__ */ y.jsx("circle", { r: 7.2, fill: "var(--wm-node-halo)", opacity: 0.85 }),
                          /* @__PURE__ */ y.jsx("circle", { r: 5.1, fill: "var(--wm-node-core)", stroke: J, strokeWidth: 2.3 }),
                          /* @__PURE__ */ y.jsx(
                            "text",
                            {
                              x: Q.dx,
                              y: Q.dy,
                              textAnchor: Q.anchor,
                              className: "sr-wm-node-label",
                              children: m.site_name
                            }
                          )
                        ]
                      },
                      m.site_id
                    );
                  }) })
                ]
              }
            )
          }
        ),
        y1 ? /* @__PURE__ */ y.jsxs("aside", { className: "sr-wm-inspector", "aria-label": "Selected network element details", children: [
          /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-inspector-head", children: [
            /* @__PURE__ */ y.jsx("h2", { className: "sr-wm-inspector-title", children: y1.kind === "link" ? `${y1.data.source_name} <-> ${y1.data.target_name}` : y1.data.site_name }),
            a1 ? /* @__PURE__ */ y.jsx(
              "button",
              {
                type: "button",
                className: "sr-wm-btn sr-wm-btn-ghost",
                "aria-label": "Close inspector",
                onClick: () => d1(null),
                children: "x"
              }
            ) : null
          ] }),
          y1.kind === "link" ? /* @__PURE__ */ y.jsxs(y.Fragment, { children: [
            /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-hint", children: [
              "Capacity: ",
              s7(y1.data.capacity_bps),
              "bps",
              y1.data.source_if ? ` | ${y1.data.source_if}` : ""
            ] }),
            /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-inspector-grid", children: [
              /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-metric-pill", children: [
                /* @__PURE__ */ y.jsx("span", { className: "sr-wm-metric-label", children: `${y1.data.source_name} -> ${y1.data.target_name}` }),
                /* @__PURE__ */ y.jsxs("span", { className: "sr-wm-metric-val", children: [
                  y1.data.forward_label,
                  " (",
                  y1.data.forward_pct,
                  "% ",
                  y1.data.forward_tone.label,
                  ")"
                ] })
              ] }),
              /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-metric-pill", children: [
                /* @__PURE__ */ y.jsx("span", { className: "sr-wm-metric-label", children: `${y1.data.target_name} -> ${y1.data.source_name}` }),
                /* @__PURE__ */ y.jsxs("span", { className: "sr-wm-metric-val", children: [
                  y1.data.reverse_label,
                  " (",
                  y1.data.reverse_pct,
                  "% ",
                  y1.data.reverse_tone.label,
                  ")"
                ] })
              ] })
            ] }),
            U && y1.data.source_uid ? /* @__PURE__ */ y.jsxs("div", { style: { marginTop: "8px", display: "flex", gap: "6px" }, children: [
              /* @__PURE__ */ y.jsxs(
                "button",
                {
                  type: "button",
                  className: "sr-wm-btn",
                  onClick: () => i4(y1.data.source_uid),
                  children: [
                    "Open ",
                    y1.data.source_name
                  ]
                }
              ),
              y1.data.target_uid ? /* @__PURE__ */ y.jsxs(
                "button",
                {
                  type: "button",
                  className: "sr-wm-btn",
                  onClick: () => i4(y1.data.target_uid),
                  children: [
                    "Open ",
                    y1.data.target_name
                  ]
                }
              ) : null
            ] }) : null
          ] }) : /* @__PURE__ */ y.jsxs(y.Fragment, { children: [
            /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-hint", children: [
              y1.data.device_count,
              " device(s) |",
              " ",
              y1.data.is_available ? "Available" : "Unavailable",
              " |",
              " ",
              y1.data.alert_count,
              " active alerts"
            ] }),
            U && y1.data.devices?.[0]?.uid ? /* @__PURE__ */ y.jsx("div", { style: { marginTop: "8px" }, children: /* @__PURE__ */ y.jsxs(
              "button",
              {
                type: "button",
                className: "sr-wm-btn",
                onClick: () => i4(y1.data.devices[0].uid),
                children: [
                  "Inspect ",
                  y1.data.devices[0].hostname
                ]
              }
            ) }) : null
          ] })
        ] }) : null,
        /* @__PURE__ */ y.jsxs("nav", { className: "sr-wm-hud-top", "aria-label": "Weathermap controls", children: [
          x.maps.length > 1 ? /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-hud-group", children: [
            /* @__PURE__ */ y.jsx(
              "button",
              {
                type: "button",
                className: "sr-wm-btn sr-wm-btn-ghost",
                "aria-label": "Previous weathermap",
                onClick: () => W0(e7(K2, x.maps.length, -1), { announce: !0 }),
                children: "<"
              }
            ),
            /* @__PURE__ */ y.jsx(
              "select",
              {
                className: "sr-wm-select",
                "aria-label": "Active weathermap",
                value: l2?.id || "",
                onChange: (m) => {
                  const R = x.maps.findIndex((Q) => Q.id === m.target.value);
                  R >= 0 && W0(R, { announce: !0 });
                },
                children: x.maps.map((m, R) => /* @__PURE__ */ y.jsx("option", { value: m.id, children: `${R + 1}/${x.maps.length} ${m.name}` }, m.id))
              }
            ),
            /* @__PURE__ */ y.jsx(
              "button",
              {
                type: "button",
                className: "sr-wm-btn sr-wm-btn-ghost",
                "aria-label": "Next weathermap",
                onClick: () => W0(e7(K2, x.maps.length, 1), { announce: !0 }),
                children: ">"
              }
            )
          ] }) : null,
          /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-hud-group", children: [
            /* @__PURE__ */ y.jsxs(
              "button",
              {
                type: "button",
                className: "sr-wm-btn",
                "aria-pressed": x.tour_enabled ? "true" : "false",
                onClick: u5,
                children: [
                  x.tour_enabled ? /* @__PURE__ */ y.jsx("span", { className: "sr-wm-tour-dot", "aria-hidden": "true" }) : null,
                  x.tour_enabled ? `Tour ON (${v1}s)` : "Tour"
                ]
              }
            ),
            /* @__PURE__ */ y.jsx(
              "button",
              {
                type: "button",
                className: "sr-wm-btn",
                onClick: i5,
                "aria-label": `Switch map theme (current: ${x.map_theme})`,
                children: `Theme: ${x.map_theme[0].toUpperCase()}${x.map_theme.slice(1)}`
              }
            ),
            /* @__PURE__ */ y.jsx(
              "button",
              {
                type: "button",
                className: "sr-wm-btn",
                "aria-pressed": S1.source === "preview" ? "true" : "false",
                onClick: () => g1((m) => !m),
                title: "Switch between Live SRQL topology and Synthetic Demo preview",
                children: S1.source === "preview" ? "Demo" : "Live"
              }
            ),
            /* @__PURE__ */ y.jsx(
              "button",
              {
                type: "button",
                className: "sr-wm-btn",
                onClick: d2,
                children: "Configure"
              }
            )
          ] })
        ] }),
        /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-zoom-group", role: "group", "aria-label": "Map zoom controls", children: [
          /* @__PURE__ */ y.jsx(
            "button",
            {
              type: "button",
              className: "sr-wm-btn sr-wm-btn-ghost",
              "aria-label": "Zoom in",
              onClick: () => H1((m) => ({ ...m, zoom: Math.min(6, Math.round(m.zoom * 1.25 * 100) / 100) })),
              children: "+"
            }
          ),
          /* @__PURE__ */ y.jsx(
            "button",
            {
              type: "button",
              className: "sr-wm-btn sr-wm-btn-ghost",
              "aria-label": "Zoom out",
              onClick: () => H1((m) => ({ ...m, zoom: Math.max(0.65, Math.round(m.zoom * 0.8 * 100) / 100) })),
              children: "-"
            }
          ),
          /* @__PURE__ */ y.jsx(
            "button",
            {
              type: "button",
              className: "sr-wm-btn sr-wm-btn-ghost",
              "aria-label": "Reset map view",
              onClick: () => H1({ zoom: 1, panX: 0, panY: 0 }),
              children: "Fit"
            }
          )
        ] }),
        /* @__PURE__ */ y.jsx("footer", { className: "sr-wm-bottom-wrap", children: /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-bottom-bar", children: [
          /* @__PURE__ */ y.jsx(
            "button",
            {
              type: "button",
              className: "sr-wm-pause-btn",
              "aria-pressed": e1 ? "true" : "false",
              onClick: () => F((m) => !m),
              children: e1 ? "Pause" : "Play"
            }
          ),
          /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-scrubber-box", children: [
            /* @__PURE__ */ y.jsxs(
              "svg",
              {
                className: "sr-wm-sparkline-svg",
                viewBox: "0 0 184 28",
                preserveAspectRatio: "none",
                "aria-hidden": "true",
                children: [
                  k2.areaPath ? /* @__PURE__ */ y.jsx("path", { d: k2.areaPath, fill: "var(--wm-spark-fill)", fillOpacity: "0.82" }) : null,
                  k2.linePath ? /* @__PURE__ */ y.jsx("path", { d: k2.linePath, fill: "none", stroke: "var(--wm-spark-stroke)", strokeWidth: "1.2" }) : null,
                  /* @__PURE__ */ y.jsx(
                    "line",
                    {
                      x1: f2 / 100 * 184,
                      y1: 0,
                      x2: f2 / 100 * 184,
                      y2: 28,
                      stroke: "var(--wm-playhead)",
                      strokeWidth: "2"
                    }
                  )
                ]
              }
            ),
            /* @__PURE__ */ y.jsx(
              "input",
              {
                type: "range",
                className: "sr-wm-range",
                "aria-label": "Traffic timeline scrubber",
                "aria-valuetext": S1.timeline.clock,
                min: 0,
                max: Math.max(0, S1.timeline.count - 1),
                step: 1,
                value: S1.timeline.index,
                onChange: (m) => {
                  F(!1), l1(Number(m.target.value));
                }
              }
            )
          ] }),
          /* @__PURE__ */ y.jsx("span", { className: "sr-wm-clock", children: S1.timeline.clock }),
          /* @__PURE__ */ y.jsx("span", { className: "sr-wm-caption", children: l2?.caption || l2?.name || "Network Weathermap" }),
          x.tour_enabled && x.maps.length > 1 ? /* @__PURE__ */ y.jsx("span", { className: "sr-wm-tour-chip", children: `Tour ${K2 + 1}/${x.maps.length} | ${v1}s` }) : null,
          x.tour_enabled && x.maps.length > 1 ? /* @__PURE__ */ y.jsx("div", { className: "sr-wm-tour-progress", "aria-hidden": "true", children: /* @__PURE__ */ y.jsx("div", { className: "sr-wm-tour-progress-fill", style: { width: `${c4}%` } }) }) : null
        ] }) }),
        /* @__PURE__ */ y.jsxs(
          "dialog",
          {
            ref: u4,
            className: "sr-wm-dialog",
            closedby: "any",
            "aria-labelledby": "wm-config-title",
            children: [
              /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-dialog-header", children: [
                /* @__PURE__ */ y.jsx("h1", { id: "wm-config-title", className: "sr-wm-dialog-title", children: "Configure Weathermaps & Tour" }),
                /* @__PURE__ */ y.jsx(
                  "button",
                  {
                    type: "button",
                    className: "sr-wm-btn sr-wm-btn-ghost",
                    "aria-label": "Close configuration drawer",
                    onClick: () => H(!1),
                    children: "Close"
                  }
                )
              ] }),
              /* @__PURE__ */ y.jsxs("form", { onSubmit: E6, style: { display: "flex", flexDirection: "column", flex: 1, minHeight: 0 }, children: [
                /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-dialog-body", children: [
                  /* @__PURE__ */ y.jsxs("section", { className: "sr-wm-section", children: [
                    /* @__PURE__ */ y.jsx("h2", { className: "sr-wm-section-title", children: "Tour Mode & Dwell Timer" }),
                    /* @__PURE__ */ y.jsxs("label", { className: "sr-wm-check-row", htmlFor: "wm-tour-enabled", children: [
                      /* @__PURE__ */ y.jsx(
                        "input",
                        {
                          id: "wm-tour-enabled",
                          type: "checkbox",
                          checked: B.tour_enabled,
                          onChange: (m) => K((R) => ({ ...R, tour_enabled: m.target.checked }))
                        }
                      ),
                      /* @__PURE__ */ y.jsx("span", { children: "Cycle automatically through configured weathermaps" })
                    ] }),
                    /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-field", children: [
                      /* @__PURE__ */ y.jsx("label", { htmlFor: "wm-tour-interval", children: "Display duration per map (seconds, 5-300)" }),
                      /* @__PURE__ */ y.jsx("span", { id: "wm-tour-interval-hint", className: "sr-wm-hint", children: "Delay before advancing to the next weathermap during an active Tour." }),
                      /* @__PURE__ */ y.jsx(
                        "input",
                        {
                          id: "wm-tour-interval",
                          type: "number",
                          min: 5,
                          max: 300,
                          step: 1,
                          "aria-describedby": "wm-tour-interval-hint",
                          className: "sr-wm-input",
                          value: B.tour_interval_seconds,
                          onChange: (m) => K((R) => ({
                            ...R,
                            tour_interval_seconds: Cn(m.target.value)
                          }))
                        }
                      )
                    ] }),
                    /* @__PURE__ */ y.jsx("div", { className: "sr-wm-preset-row", role: "group", "aria-label": "Tour delay presets", children: Di.map((m) => /* @__PURE__ */ y.jsxs(
                      "button",
                      {
                        type: "button",
                        className: "sr-wm-btn",
                        "aria-pressed": B.tour_interval_seconds === m ? "true" : "false",
                        onClick: () => K((R) => ({ ...R, tour_interval_seconds: m })),
                        children: [
                          m,
                          "s"
                        ]
                      },
                      m
                    )) }),
                    /* @__PURE__ */ y.jsxs("label", { className: "sr-wm-check-row", htmlFor: "wm-tour-hover", children: [
                      /* @__PURE__ */ y.jsx(
                        "input",
                        {
                          id: "wm-tour-hover",
                          type: "checkbox",
                          checked: B.pause_tour_on_hover,
                          onChange: (m) => K((R) => ({ ...R, pause_tour_on_hover: m.target.checked }))
                        }
                      ),
                      /* @__PURE__ */ y.jsx("span", { children: "Pause Tour countdown while hovering over the map" })
                    ] })
                  ] }),
                  /* @__PURE__ */ y.jsxs("section", { className: "sr-wm-section", children: [
                    /* @__PURE__ */ y.jsx("h2", { className: "sr-wm-section-title", children: "Appearance & Basemap" }),
                    /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-field", children: [
                      /* @__PURE__ */ y.jsx("label", { htmlFor: "wm-map-theme", children: "Map Theme" }),
                      /* @__PURE__ */ y.jsxs(
                        "select",
                        {
                          id: "wm-map-theme",
                          className: "sr-wm-select",
                          value: B.map_theme,
                          onChange: (m) => K((R) => ({
                            ...R,
                            map_theme: T6(m.target.value, "dark")
                          })),
                          children: [
                            /* @__PURE__ */ y.jsx("option", { value: "dark", children: "Dark (Midnight Navy)" }),
                            /* @__PURE__ */ y.jsx("option", { value: "light", children: "Light (Daylight Slate)" }),
                            /* @__PURE__ */ y.jsx("option", { value: "auto", children: "Auto (Match ServiceRadar UI)" })
                          ]
                        }
                      )
                    ] }),
                    /* @__PURE__ */ y.jsxs("label", { className: "sr-wm-check-row", htmlFor: "wm-show-basemap", children: [
                      /* @__PURE__ */ y.jsx(
                        "input",
                        {
                          id: "wm-show-basemap",
                          type: "checkbox",
                          checked: B.show_basemap,
                          onChange: (m) => K((R) => ({ ...R, show_basemap: m.target.checked }))
                        }
                      ),
                      /* @__PURE__ */ y.jsx("span", { children: "Show geographic vector country outlines" })
                    ] })
                  ] }),
                  /* @__PURE__ */ y.jsxs("section", { className: "sr-wm-section", children: [
                    /* @__PURE__ */ y.jsxs("div", { style: { display: "flex", alignItems: "center", justifyContent: "space-between", gap: "8px" }, children: [
                      /* @__PURE__ */ y.jsxs("h2", { className: "sr-wm-section-title", children: [
                        "Weathermap Views (",
                        B.maps.length,
                        ")"
                      ] }),
                      /* @__PURE__ */ y.jsx("button", { type: "button", className: "sr-wm-btn", onClick: gt, children: "+ Add Map" })
                    ] }),
                    /* @__PURE__ */ y.jsx("ul", { className: "sr-wm-map-list", role: "list", children: B.maps.map((m, R) => /* @__PURE__ */ y.jsxs("li", { className: "sr-wm-map-item", "data-selected": m.id === P1?.id ? "true" : "false", children: [
                      /* @__PURE__ */ y.jsx(
                        "button",
                        {
                          type: "button",
                          className: "sr-wm-map-item-btn",
                          onClick: () => r1(m.id),
                          children: `${R + 1}. ${m.name}`
                        }
                      ),
                      /* @__PURE__ */ y.jsx(
                        "button",
                        {
                          type: "button",
                          className: "sr-wm-btn sr-wm-btn-ghost",
                          "aria-label": `Move ${m.name} up`,
                          disabled: R === 0,
                          onClick: () => F0(R, -1),
                          children: "Up"
                        }
                      ),
                      /* @__PURE__ */ y.jsx(
                        "button",
                        {
                          type: "button",
                          className: "sr-wm-btn sr-wm-btn-ghost",
                          "aria-label": `Move ${m.name} down`,
                          disabled: R === B.maps.length - 1,
                          onClick: () => F0(R, 1),
                          children: "Dn"
                        }
                      ),
                      /* @__PURE__ */ y.jsx(
                        "button",
                        {
                          type: "button",
                          className: "sr-wm-btn sr-wm-btn-ghost",
                          "aria-label": `Duplicate ${m.name}`,
                          onClick: () => l0(m),
                          children: "Copy"
                        }
                      ),
                      /* @__PURE__ */ y.jsx(
                        "button",
                        {
                          type: "button",
                          className: "sr-wm-btn sr-wm-btn-danger",
                          "aria-label": `Delete ${m.name}`,
                          disabled: B.maps.length <= 1,
                          onClick: () => I0(m.id),
                          children: "Del"
                        }
                      )
                    ] }, m.id)) })
                  ] }),
                  P1 ? /* @__PURE__ */ y.jsxs("section", { className: "sr-wm-section", children: [
                    /* @__PURE__ */ y.jsxs("h2", { className: "sr-wm-section-title", children: [
                      "Edit Map: ",
                      P1.name
                    ] }),
                    /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-row", children: [
                      /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-field", children: [
                        /* @__PURE__ */ y.jsx("label", { htmlFor: "wm-map-name", children: "Map Name" }),
                        /* @__PURE__ */ y.jsx(
                          "input",
                          {
                            id: "wm-map-name",
                            type: "text",
                            className: "sr-wm-input",
                            value: P1.name,
                            onChange: (m) => w2({ name: m.target.value })
                          }
                        )
                      ] }),
                      /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-field", children: [
                        /* @__PURE__ */ y.jsx("label", { htmlFor: "wm-map-region", children: "Region Framing" }),
                        /* @__PURE__ */ y.jsx(
                          "select",
                          {
                            id: "wm-map-region",
                            className: "sr-wm-select",
                            value: P1.region,
                            onChange: (m) => w2({ region: m.target.value }),
                            children: Object.values(e5).map((m) => /* @__PURE__ */ y.jsx("option", { value: m.id, children: m.label }, m.id))
                          }
                        )
                      ] })
                    ] }),
                    /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-field", children: [
                      /* @__PURE__ */ y.jsx("label", { htmlFor: "wm-map-caption", children: "Bottom Bar Caption" }),
                      /* @__PURE__ */ y.jsx(
                        "input",
                        {
                          id: "wm-map-caption",
                          type: "text",
                          className: "sr-wm-input",
                          value: P1.caption,
                          onChange: (m) => w2({ caption: m.target.value })
                        }
                      )
                    ] }),
                    /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-field", children: [
                      /* @__PURE__ */ y.jsx("label", { htmlFor: "wm-srql-devices", children: "Devices SRQL Query" }),
                      /* @__PURE__ */ y.jsx(
                        "textarea",
                        {
                          id: "wm-srql-devices",
                          className: "sr-wm-textarea",
                          value: P1.devices_query,
                          onChange: (m) => w2({ devices_query: m.target.value })
                        }
                      )
                    ] }),
                    /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-field", children: [
                      /* @__PURE__ */ y.jsx("label", { htmlFor: "wm-srql-interfaces", children: "Interfaces SRQL Query" }),
                      /* @__PURE__ */ y.jsx(
                        "textarea",
                        {
                          id: "wm-srql-interfaces",
                          className: "sr-wm-textarea",
                          value: P1.interfaces_query,
                          onChange: (m) => w2({ interfaces_query: m.target.value })
                        }
                      )
                    ] }),
                    /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-field", children: [
                      /* @__PURE__ */ y.jsx("label", { htmlFor: "wm-srql-metrics", children: "Traffic Metrics SRQL Query" }),
                      /* @__PURE__ */ y.jsx(
                        "textarea",
                        {
                          id: "wm-srql-metrics",
                          className: "sr-wm-textarea",
                          value: P1.metrics_query,
                          onChange: (m) => w2({ metrics_query: m.target.value })
                        }
                      )
                    ] }),
                    /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-row", children: [
                      /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-field", children: [
                        /* @__PURE__ */ y.jsx("label", { htmlFor: "wm-warn-pct", children: "Warning Threshold (%)" }),
                        /* @__PURE__ */ y.jsx(
                          "input",
                          {
                            id: "wm-warn-pct",
                            type: "number",
                            min: 5,
                            max: 95,
                            className: "sr-wm-input",
                            value: P1.warn_pct,
                            onChange: (m) => w2({ warn_pct: k0(m.target.value, 50, 5, 95) })
                          }
                        )
                      ] }),
                      /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-field", children: [
                        /* @__PURE__ */ y.jsx("label", { htmlFor: "wm-crit-pct", children: "Critical Threshold (%)" }),
                        /* @__PURE__ */ y.jsx(
                          "input",
                          {
                            id: "wm-crit-pct",
                            type: "number",
                            min: 10,
                            max: 100,
                            className: "sr-wm-input",
                            value: P1.crit_pct,
                            onChange: (m) => w2({ crit_pct: k0(m.target.value, 80, 10, 100) })
                          }
                        )
                      ] })
                    ] })
                  ] }) : null,
                  /* @__PURE__ */ y.jsxs("section", { className: "sr-wm-section", children: [
                    /* @__PURE__ */ y.jsxs("h2", { className: "sr-wm-section-title", children: [
                      "Active Link Summary (",
                      S1.links.length,
                      ")"
                    ] }),
                    /* @__PURE__ */ y.jsxs("table", { className: "sr-wm-table", children: [
                      /* @__PURE__ */ y.jsx("caption", { className: "sr-wm-sr-only", children: "Current weathermap directional link rates and utilization" }),
                      /* @__PURE__ */ y.jsx("thead", { children: /* @__PURE__ */ y.jsxs("tr", { children: [
                        /* @__PURE__ */ y.jsx("th", { scope: "col", children: "Link" }),
                        /* @__PURE__ */ y.jsx("th", { scope: "col", children: "Forward" }),
                        /* @__PURE__ */ y.jsx("th", { scope: "col", children: "Reverse" })
                      ] }) }),
                      /* @__PURE__ */ y.jsx("tbody", { children: S1.links.map((m) => /* @__PURE__ */ y.jsxs("tr", { children: [
                        /* @__PURE__ */ y.jsx("td", { children: `${m.source_name} <-> ${m.target_name}` }),
                        /* @__PURE__ */ y.jsx("td", { children: `${m.forward_label} (${m.forward_pct}% ${m.forward_tone.label})` }),
                        /* @__PURE__ */ y.jsx("td", { children: `${m.reverse_label} (${m.reverse_pct}% ${m.reverse_tone.label})` })
                      ] }, m.id)) })
                    ] })
                  ] }),
                  /* @__PURE__ */ y.jsxs("section", { className: "sr-wm-section", children: [
                    /* @__PURE__ */ y.jsx("h2", { className: "sr-wm-section-title", children: "Export / Import JSON" }),
                    /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-field", children: [
                      /* @__PURE__ */ y.jsx("label", { htmlFor: "wm-json-io", children: "Multi-map & Tour JSON" }),
                      /* @__PURE__ */ y.jsx(
                        "textarea",
                        {
                          id: "wm-json-io",
                          className: "sr-wm-textarea",
                          style: { minHeight: "88px" },
                          value: I1,
                          onChange: (m) => Y1(m.target.value)
                        }
                      )
                    ] }),
                    x0 ? /* @__PURE__ */ y.jsx("div", { style: { color: "#fca5a5", fontSize: "12px" }, children: x0 }) : null,
                    /* @__PURE__ */ y.jsxs("div", { style: { display: "flex", gap: "8px" }, children: [
                      /* @__PURE__ */ y.jsx(
                        "button",
                        {
                          type: "button",
                          className: "sr-wm-btn",
                          onClick: () => {
                            Y1(JSON.stringify(B, null, 2)), t0("");
                          },
                          children: "Refresh JSON"
                        }
                      ),
                      /* @__PURE__ */ y.jsx("button", { type: "button", className: "sr-wm-btn", onClick: C6, children: "Load JSON" })
                    ] })
                  ] })
                ] }),
                /* @__PURE__ */ y.jsxs("div", { className: "sr-wm-dialog-footer", children: [
                  /* @__PURE__ */ y.jsx(
                    "button",
                    {
                      type: "button",
                      className: "sr-wm-btn",
                      onClick: () => {
                        const m = M6(f, null);
                        K(m), r1(m.active_map_id);
                      },
                      children: "Reset Defaults"
                    }
                  ),
                  /* @__PURE__ */ y.jsxs("div", { style: { display: "flex", gap: "8px" }, children: [
                    /* @__PURE__ */ y.jsx("button", { type: "button", className: "sr-wm-btn", onClick: () => H(!1), children: "Cancel" }),
                    /* @__PURE__ */ y.jsx("button", { type: "submit", className: "sr-wm-btn sr-wm-btn-primary", children: "Save & Apply" })
                  ] })
                ] })
              ] })
            ]
          }
        )
      ]
    }
  );
}
const Rn = wi(Un), m7 = /* @__PURE__ */ new Map(), Mn = /* @__PURE__ */ new WeakMap(), S6 = /* @__PURE__ */ new WeakMap(), zn = /* @__PURE__ */ new WeakMap(), An = /* @__PURE__ */ new Set();
m7.set("__bundle__", "");
function Ii() {
  for (const c of m7.values())
    if (c) return !0;
  return !1;
}
function Pi() {
  const c = [];
  for (const f of m7.values())
    f && c.push(f);
  return c.join(`
`);
}
function r7(c) {
  if (c) {
    if (typeof c.remove == "function") {
      c.remove();
      return;
    }
    c.parentNode?.removeChild?.(c);
  }
}
function tc(c) {
  if (c?.children)
    for (const f of Array.from(c.children))
      (f?.hasAttribute?.("data-sr-dashboard-styles") || f?.hasAttribute?.("data-sr-dashboard-mount")) && r7(f);
}
function Tn(c) {
  typeof c == "function" ? c() : c?.destroy?.();
}
function qn(c) {
  if (typeof c != "function") return c;
  const f = Mn.get(c);
  if (f) return f;
  const d = function(g, D, C) {
    if (!g || typeof g.ownerDocument?.createElement != "function")
      return c(g, D, C);
    const U = S6.get(g);
    U && U.destroy(), tc(g);
    const M = /* @__PURE__ */ Symbol("sr-dashboard-mount");
    zn.set(g, M);
    const p = g.ownerDocument, x = Ii();
    let O = null, q = null, t1 = g;
    x && (O = p.createElement("style"), O.setAttribute("data-sr-dashboard-styles", "true"), O.textContent = Pi(), g.appendChild(O), q = p.createElement("div"), q.setAttribute("data-sr-dashboard-mount", "true"), q.style && (q.style.cssText = "width:100%;height:100%;min-height:inherit"), g.appendChild(q), t1 = q);
    const L = { root: g, styleEl: O };
    An.add(L);
    let W = !1, e1 = !1;
    const F = () => {
      An.delete(L), r7(q), r7(L.styleEl), L.styleEl = null, O = null, q = null;
    }, _1 = (I) => {
      if (zn.get(g) !== M) {
        try {
          Tn(I);
        } finally {
          F();
        }
        return { destroy() {
        } };
      }
      W = !0;
      const g1 = () => {
        if (!e1) {
          e1 = !0, S6.get(g) === u1 && S6.delete(g);
          try {
            Tn(I);
          } finally {
            F();
          }
        }
      }, u1 = I && typeof I == "object" ? { ...I, destroy: g1 } : { destroy: g1 };
      return S6.set(g, u1), u1;
    }, l1 = (I) => {
      throw W || F(), I;
    };
    try {
      const I = c(t1, D, C);
      return I && typeof I.then == "function" ? I.then(_1, l1) : _1(I);
    } catch (I) {
      l1(I);
    }
  };
  return Mn.set(c, d), d;
}
const ec = Un, ac = qn(Rn), lc = qn(Rn);
export {
  ec as NetworkWeathermapDashboard,
  lc as default,
  ac as mountDashboard
};

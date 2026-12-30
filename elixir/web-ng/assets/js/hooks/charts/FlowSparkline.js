/**
 * FlowSparkline — lightweight inline area chart.
 *
 * Uses <canvas> (no D3) for minimal overhead. Designed for embedding in
 * stat cards and table cells.
 *
 * Data attrs:
 *   data-points  — JSON array of {t: epoch_ms, v: number}
 *   data-color   — CSS color for fill/stroke (default: oklch primary)
 */
export default {
  mounted() {
    this.draw()
    this._resizeObserver = new ResizeObserver(() => this.draw())
    this._resizeObserver.observe(this.el)

    const root = this.el.ownerDocument?.documentElement || globalThis.document?.documentElement
    if (root && typeof MutationObserver !== "undefined") {
      this._themeObserver = new MutationObserver(() => this.draw())
      this._themeObserver.observe(root, {
        attributes: true,
        attributeFilter: ["data-theme", "class"],
      })
    }
  },

  updated() {
    this.draw()
  },

  destroyed() {
    if (this._resizeObserver) this._resizeObserver.disconnect()
    if (this._themeObserver) this._themeObserver.disconnect()
  },

  draw() {
    const canvas = this.el.querySelector("canvas")
    if (!canvas) return

    let points = []
    try {
      const parsed = JSON.parse(this.el.dataset.points || "[]")
      points = Array.isArray(parsed)
        ? parsed
            .map((p) => ({ t: p?.t, v: Number(p?.v) }))
            .filter((p) => Number.isFinite(p.v))
        : []
    } catch (_e) {
      points = []
    }
    if (points.length < 2) return

    const dpr = window.devicePixelRatio || 1
    const rect = this.el.getBoundingClientRect()
    const w = Math.max(0, Math.floor(rect.width))
    const h = Math.max(0, Math.floor(rect.height))
    if (w === 0 || h === 0) return

    canvas.width = w * dpr
    canvas.height = h * dpr
    canvas.style.width = `${w}px`
    canvas.style.height = `${h}px`

    const ctx = canvas.getContext("2d")
    if (!ctx) return
    ctx.setTransform(1, 0, 0, 1, 0, 0)
    ctx.scale(dpr, dpr)
    ctx.clearRect(0, 0, w, h)

    const values = points.map((p) => p.v)
    const min = Math.min(...values)
    const max = Math.max(...values)
    const range = max - min || 1
    const padY = h * 0.1

    // Canvas does NOT resolve CSS custom properties or CSS Color 4/5
    // expressions such as `light-dark(...)`, `color-mix(...)`, or `var(...)`:
    // assigning them to fillStyle/strokeStyle is silently ignored, leaving the
    // canvas default black (invisible on dark cards). Resolve the expression
    // through a hidden probe element attached to `this.el` so it inherits the
    // active theme and `color-scheme`.
    const color = resolveColor(this.el.dataset.color, this.el)

    // Draw filled area
    ctx.beginPath()
    ctx.moveTo(0, h)

    for (let i = 0; i < points.length; i++) {
      const x = (i / (points.length - 1)) * w
      const y = h - padY - ((values[i] - min) / range) * (h - 2 * padY)
      if (i === 0) ctx.lineTo(x, y)
      else ctx.lineTo(x, y)
    }

    ctx.lineTo(w, h)
    ctx.closePath()
    ctx.fillStyle = color
    ctx.globalAlpha = 0.15
    ctx.fill()

    // Draw line
    ctx.globalAlpha = 1
    ctx.beginPath()

    for (let i = 0; i < points.length; i++) {
      const x = (i / (points.length - 1)) * w
      const y = h - padY - ((values[i] - min) / range) * (h - 2 * padY)
      if (i === 0) ctx.moveTo(x, y)
      else ctx.lineTo(x, y)
    }

    ctx.strokeStyle = color
    ctx.lineWidth = 1.5
    ctx.stroke()
  },
}

/**
 * Resolve any CSS colour expression (`var(...)`, `light-dark(...)`,
 * `color-mix(...)`, `oklch(...)`, etc.) into a concrete colour value canvas
 * can use. Returns the fallback when a token is undefined or cannot be
 * resolved to a canvas-safe value, so a theme token degrades to a visible line
 * instead of canvas default black.
 */
export function resolveColor(raw, el, fallback = "#3ecf87") {
  const value = (raw || "").trim()
  if (!value) return fallback

  let candidate = value
  const match = value.match(/^var\(\s*(--[\w-]+)\s*(?:,\s*(.+?)\s*)?\)$/)
  if (match && el) {
    const [, token, inlineFallback] = match
    const tokenValue = globalThis.getComputedStyle(el).getPropertyValue(token).trim()
    candidate = tokenValue || (inlineFallback || "").trim()
    if (!candidate) return fallback
  }

  const resolved = resolveViaProbe(candidate, el)
  if (!resolved || /\b(?:var|light-dark)\(/i.test(resolved)) {
    return fallback
  }
  return resolved
}

function resolveViaProbe(value, el) {
  const doc = el?.ownerDocument || globalThis.document
  if (!doc?.createElement || !el?.appendChild) {
    return value
  }

  const probe = doc.createElement("span")
  probe.setAttribute("aria-hidden", "true")
  probe.style.position = "absolute"
  probe.style.width = "0"
  probe.style.height = "0"
  probe.style.overflow = "hidden"
  probe.style.visibility = "hidden"
  probe.style.pointerEvents = "none"
  probe.style.color = value

  if (!probe.style.color) {
    return ""
  }

  el.appendChild(probe)
  try {
    return (globalThis.getComputedStyle(probe).color || "").trim()
  } finally {
    probe.remove()
  }
}

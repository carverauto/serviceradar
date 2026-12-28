const NORMAL_ROOT_CLASSES = ["relative"]
const NATIVE_ROOT_CLASSES = ["relative", "h-screen", "w-screen", "bg-sr-canvas"]
const FALLBACK_ROOT_CLASSES = ["fixed", "inset-0", "z-50", "h-screen", "w-screen", "bg-sr-canvas"]
const NORMAL_STREAM_CLASSES = ["h-[70vh]", "min-h-[480px]", "rounded-lg", "border", "border-sr-line"]
const FULLSCREEN_STREAM_CLASSES = ["h-full", "rounded-none", "border-0"]

const EDITABLE_TAGS = new Set(["INPUT", "TEXTAREA", "SELECT"])

function isEditableTarget(target) {
  if (!target) return false
  if (EDITABLE_TAGS.has(target.tagName)) return true
  return target.isContentEditable === true
}

function hasOpenInnerOverlay(root) {
  return Boolean(root?.querySelector?.('[role="dialog"]:not([hidden]), [data-god-view-popup]:not([hidden])'))
}

function canUseNativeFullscreen(element, doc) {
  return Boolean(
    element &&
      typeof element.requestFullscreen === "function" &&
      doc?.fullscreenEnabled !== false &&
      typeof doc?.exitFullscreen === "function",
  )
}

function applyClasses(element, toRemove, toAdd) {
  if (!element?.classList) return
  if (toRemove.length > 0) element.classList.remove(...toRemove)
  if (toAdd.length > 0) element.classList.add(...toAdd)
}

function dispatchResize(streamEl) {
  if (!streamEl || typeof streamEl.dispatchEvent !== "function") return
  const event =
    typeof globalThis.CustomEvent === "function"
      ? new globalThis.CustomEvent("god_view:resize")
      : {type: "god_view:resize"}
  streamEl.dispatchEvent(event)
}

// Manages full-screen mode on the God-View topology surface root so the canvas
// and all floating overlays/controls remain usable together. Uses the browser
// Fullscreen API when supported and falls back to a fixed viewport overlay.
export default {
  mounted() {
    this.mode = "none"
    this.isDestroyed = false
    this.previousBodyOverflow = null
    this.bodyOverflowLocked = false
    this.resizeRaf = null
    this.lifetime = new globalThis.AbortController()

    const doc = this.doc()
    if (doc.fullscreenElement === this.el) {
      this.mode = "native"
    }

    doc.addEventListener("click", event => this.onDocumentClick(event), {signal: this.lifetime.signal})
    doc.addEventListener("fullscreenchange", () => this.onFullscreenChange(), {signal: this.lifetime.signal})
    this.win()?.addEventListener?.("keydown", event => this.onKeyDown(event), {signal: this.lifetime.signal})

    this.syncState()
  },

  updated() {
    if (this.isDestroyed) return
    this.syncState()
  },

  destroyed() {
    this.isDestroyed = true
    this.lifetime?.abort()
    this.cancelPendingResize()
    this.unlockBodyScroll()
    const doc = this.doc()
    if (this.mode === "native" && doc?.fullscreenElement === this.el && typeof doc.exitFullscreen === "function") {
      doc.exitFullscreen()?.catch?.(() => {})
    }
    this.mode = "none"
  },

  doc() {
    return globalThis.document
  },

  win() {
    return globalThis.window
  },

  streamEl() {
    return this.el?.querySelector?.("#god-view-binary-stream") || null
  },

  triggers() {
    const doc = this.doc()
    if (!doc?.querySelectorAll || !this.el?.id) return []
    return Array.from(doc.querySelectorAll(`[data-god-view-fullscreen-trigger][aria-controls="${this.el.id}"]`))
  },

  onDocumentClick(event) {
    const trigger = event?.target?.closest?.("[data-god-view-fullscreen-trigger]")
    if (!trigger || trigger.getAttribute?.("aria-controls") !== this.el?.id) return
    event.preventDefault?.()
    this.toggle()
  },

  onFullscreenChange() {
    if (this.isDestroyed) return
    const doc = this.doc()
    if (doc.fullscreenElement === this.el) {
      this.unlockBodyScroll()
      this.mode = "native"
      this.syncState()
      this.notifyResize()
    } else if (this.mode === "native") {
      this.deactivate()
    }
  },

  onKeyDown(event) {
    if (this.isDestroyed || this.mode !== "fallback" || event?.key !== "Escape") return
    if (event.defaultPrevented || isEditableTarget(event.target) || hasOpenInnerOverlay(this.el)) return
    event.preventDefault?.()
    this.deactivate()
  },

  toggle() {
    if (this.mode === "none") this.enter()
    else this.exit()
  },

  enter() {
    if (this.isDestroyed || this.mode !== "none") return
    const doc = this.doc()
    if (canUseNativeFullscreen(this.el, doc)) {
      let pending
      try {
        pending = this.el.requestFullscreen()
      } catch {
        this.activateFallback()
        return
      }
      if (pending && typeof pending.then === "function") {
        pending.then(
          () => {
            if (!this.isDestroyed && doc.fullscreenElement === this.el) {
              this.unlockBodyScroll()
              this.mode = "native"
              this.syncState()
              this.notifyResize()
            }
          },
          () => {
            if (!this.isDestroyed) this.activateFallback()
          },
        )
        return
      }
      if (doc.fullscreenElement === this.el) {
        this.mode = "native"
        this.syncState()
        this.notifyResize()
      } else {
        this.activateFallback()
      }
      return
    }
    this.activateFallback()
  },

  exit() {
    if (this.mode === "native") {
      const doc = this.doc()
      if (doc?.fullscreenElement === this.el && typeof doc.exitFullscreen === "function") {
        let pending
        try {
          pending = doc.exitFullscreen()
        } catch {
          this.deactivate()
          return
        }
        if (pending && typeof pending.then === "function") {
          pending.then(
            () => {
              if (!this.isDestroyed && this.mode === "native") this.deactivate()
            },
            () => {
              if (!this.isDestroyed) this.deactivate()
            },
          )
          return
        }
      }
    }
    this.deactivate()
  },

  activateFallback() {
    this.lockBodyScroll()
    this.mode = "fallback"
    this.syncState()
    this.notifyResize()
  },

  deactivate() {
    this.unlockBodyScroll()
    this.mode = "none"
    this.syncState()
    this.notifyResize()
  },

  lockBodyScroll() {
    const body = this.doc()?.body
    if (!body?.style || this.bodyOverflowLocked) return
    this.previousBodyOverflow = body.style.overflow
    body.style.overflow = "hidden"
    this.bodyOverflowLocked = true
  },

  unlockBodyScroll() {
    const body = this.doc()?.body
    if (!body?.style || !this.bodyOverflowLocked) return
    body.style.overflow = this.previousBodyOverflow ?? ""
    this.previousBodyOverflow = null
    this.bodyOverflowLocked = false
  },

  syncState() {
    const active = this.mode !== "none"
    if (this.el?.dataset) {
      this.el.dataset.fullscreen = active ? "true" : "false"
      if (active) this.el.dataset.fullscreenMode = this.mode
      else delete this.el.dataset.fullscreenMode
    }

    if (this.mode === "fallback") {
      applyClasses(this.el, [...NORMAL_ROOT_CLASSES, ...NATIVE_ROOT_CLASSES], FALLBACK_ROOT_CLASSES)
    } else if (this.mode === "native") {
      applyClasses(this.el, FALLBACK_ROOT_CLASSES, NATIVE_ROOT_CLASSES)
    } else {
      applyClasses(this.el, [...FALLBACK_ROOT_CLASSES, ...NATIVE_ROOT_CLASSES], NORMAL_ROOT_CLASSES)
    }

    const streamEl = this.streamEl()
    if (active) {
      applyClasses(streamEl, NORMAL_STREAM_CLASSES, FULLSCREEN_STREAM_CLASSES)
    } else {
      applyClasses(streamEl, FULLSCREEN_STREAM_CLASSES, NORMAL_STREAM_CLASSES)
    }

    for (const button of this.triggers()) {
      button.setAttribute?.("aria-pressed", active ? "true" : "false")
      button.setAttribute?.("title", active ? "Exit full screen (Esc)" : "Full screen")
      button.setAttribute?.("aria-label", active ? "Exit full screen" : "Full screen")

      const visibility = button.dataset?.fullscreenVisibility
      if (visibility === "fullscreen-only") {
        button.classList?.toggle?.("hidden", !active)
        button.classList?.toggle?.("inline-flex", active)
      } else if (visibility === "normal-only") {
        button.classList?.toggle?.("hidden", active)
        button.classList?.toggle?.("inline-flex", !active)
      }

      for (const el of button.querySelectorAll?.("[data-fullscreen-enter]") || []) {
        el.classList?.toggle?.("hidden", active)
      }
      for (const el of button.querySelectorAll?.("[data-fullscreen-exit]") || []) {
        el.classList?.toggle?.("hidden", !active)
      }
    }
  },

  cancelPendingResize() {
    if (this.resizeRaf === null) return
    const cancel = globalThis.cancelAnimationFrame
    if (typeof cancel === "function") cancel(this.resizeRaf)
    this.resizeRaf = null
  },

  notifyResize() {
    const streamEl = this.streamEl()
    dispatchResize(streamEl)
    this.cancelPendingResize()
    const raf = globalThis.requestAnimationFrame
    if (typeof raf === "function") {
      this.resizeRaf = raf(() => {
        this.resizeRaf = null
        if (!this.isDestroyed) dispatchResize(this.streamEl())
      })
    }
  },
}

import {DEFAULT_HIDDEN_RELEASE_GRACE_MS} from "../lib/camera_relay/dashboard_camera"

// Tells the server which of a camera grid's tiles are in view, so that only
// those hold live sessions. A tile that leaves the view, or a hidden browser
// tab, is reported after a grace period; one that leaves the page is forgotten
// at once, because the server already released it.
export default {
  mounted() {
    this.tiles = new Map()
    this.inView = new Set()
    this.reported = new Set()
    this.leaving = new Map()
    this.sent = null
    this.observer = new IntersectionObserver((entries) => this.intersect(entries))
    this.onVisibilityChange = () => this.settle()
    document.addEventListener("visibilitychange", this.onVisibilityChange)
    this.observeTiles()
  },

  updated() {
    this.observeTiles()
    this.report()
  },

  // The server starts over after a reconnect and knows of no visible tile.
  reconnected() {
    this.sent = null
    this.observeTiles()
    this.report()
  },

  destroyed() {
    this.observer.disconnect()
    document.removeEventListener("visibilitychange", this.onVisibilityChange)
    this.leaving.forEach((timer) => clearTimeout(timer))
  },

  observeTiles() {
    for (const [element, id] of this.tiles) {
      if (this.el.contains(element)) continue
      this.observer.unobserve(element)
      this.tiles.delete(element)
      this.inView.delete(id)
      this.forget(id)
    }

    this.el.querySelectorAll("[data-camera-id]").forEach((element) => {
      if (this.tiles.has(element)) return
      this.tiles.set(element, element.dataset.cameraId)
      this.observer.observe(element)
    })
  },

  intersect(entries) {
    entries.forEach(({target, isIntersecting}) => {
      const id = this.tiles.get(target)
      if (!id) return
      if (isIntersecting) this.inView.add(id)
      else this.inView.delete(id)
    })
    this.settle()
  },

  settle() {
    const wanted = document.hidden ? new Set() : this.inView

    wanted.forEach((id) => {
      clearTimeout(this.leaving.get(id))
      this.leaving.delete(id)
      this.reported.add(id)
    })
    this.reported.forEach((id) => {
      if (wanted.has(id) || this.leaving.has(id)) return
      this.leaving.set(
        id,
        setTimeout(() => {
          this.forget(id)
          this.report()
        }, DEFAULT_HIDDEN_RELEASE_GRACE_MS)
      )
    })
    this.report()
  },

  forget(id) {
    clearTimeout(this.leaving.get(id))
    this.leaving.delete(id)
    this.reported.delete(id)
  },

  report() {
    const ids = [...this.reported].sort()
    const key = ids.join()
    if (key === this.sent) return
    this.sent = key
    // Not delivered while disconnected; reconnected() reports again.
    Promise.resolve(this.pushEvent("visible_cameras", {ids})).catch(() => {})
  },
}

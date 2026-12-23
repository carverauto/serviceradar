import GodViewRenderer from "../../lib/god_view/WorldMapRenderer"

export default {
  mounted() {
    const csrfToken = document.querySelector("meta[name='csrf-token']")?.getAttribute("content") || ""
    this.renderer = new GodViewRenderer(
      this.el,
      this.pushEvent.bind(this),
      this.handleEvent.bind(this),
      {csrfToken},
    )
    this.renderer.mount()
  },
  updated() {
    this.renderer?.update?.()
  },
  destroyed() {
    this.renderer?.destroy?.()
    this.renderer = null
  },
}

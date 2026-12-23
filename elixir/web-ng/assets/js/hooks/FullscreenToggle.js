import {toggleFullscreen} from "../lib/fullscreen"

// A button that shows the element named by data-target full screen.
export default {
  mounted() {
    this.updated()
    this.el.addEventListener("click", () => toggleFullscreen(this.target()))
  },
  // Runs after each server patch too, which would show a hidden button again.
  updated() {
    // iPhone browsers can only show a single video full screen.
    this.el.hidden = !this.target()?.requestFullscreen
  },
  target() {
    return document.getElementById(this.el.dataset.target)
  },
}

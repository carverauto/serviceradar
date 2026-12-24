// The panels of an authored dashboard. The server reloads them on a timer, but
// only while it knows that the tab is visible. A reload must not close a panel
// menu that is open: the browser owns `open`, and a patch would strip it.
export default {
  mounted() {
    this.openMenus = []
    this.onVisibilityChange = () => this.report()
    this.onClick = ({target}) => {
      const item = target.closest(".sr-ui-dropdown-item button")
      if (item) item.closest("details").open = false
    }
    document.addEventListener("visibilitychange", this.onVisibilityChange)
    this.el.addEventListener("click", this.onClick)
    this.report()
  },

  // The server starts over after a reconnect.
  reconnected() {
    this.report()
  },

  beforeUpdate() {
    this.openMenus = [...this.el.querySelectorAll("details[open]")]
  },

  updated() {
    this.openMenus.forEach((menu) => (menu.open = true))
  },

  destroyed() {
    document.removeEventListener("visibilitychange", this.onVisibilityChange)
    this.el.removeEventListener("click", this.onClick)
  },

  report() {
    const visible = document.visibilityState === "visible"
    // Not delivered while disconnected; reconnected() reports again.
    Promise.resolve(this.pushEvent("dashboard_tab_visibility", {visible})).catch(() => {})
  },
}

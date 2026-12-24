// @vitest-environment happy-dom
import {afterEach, beforeEach, describe, expect, it, vi} from "vitest"

import DashboardPanels from "./DashboardPanels"

let hook

function setTab(state) {
  vi.spyOn(document, "visibilityState", "get").mockReturnValue(state)
  document.dispatchEvent(new Event("visibilitychange"))
}

describe("DashboardPanels hook", () => {
  beforeEach(() => {
    document.body.innerHTML = `
      <section>
        <details><summary>Actions</summary><ul><li class="sr-ui-dropdown-item"><button>Refresh</button></li></ul></details>
      </section>`
    vi.spyOn(document, "visibilityState", "get").mockReturnValue("visible")
    const pushEvent = vi.fn(async () => {})
    hook = Object.assign(Object.create(DashboardPanels), {el: document.querySelector("section"), pushEvent})
    hook.mounted()
  })

  afterEach(() => {
    hook.destroyed()
    vi.restoreAllMocks()
  })

  const reports = () => hook.pushEvent.mock.calls.map(([event, {visible}]) => [event, visible])

  it("reports the tab when it opens, is hidden and shown, and again to a new server process", () => {
    setTab("hidden")
    setTab("visible")
    hook.reconnected()

    expect(reports()).toEqual([true, false, true, true].map((visible) => ["dashboard_tab_visibility", visible]))
  })

  it("stops reporting when the panels leave the page", () => {
    hook.destroyed()
    setTab("hidden")

    expect(reports()).toHaveLength(1)
  })

  it("keeps an open panel menu open through a reload, and closes it once an action is chosen", () => {
    const menu = hook.el.querySelector("details")
    menu.open = true

    hook.beforeUpdate()
    menu.removeAttribute("open")
    hook.updated()
    expect(menu.open).toBe(true)

    menu.querySelector("button").click()
    hook.beforeUpdate()
    hook.updated()
    expect(menu.open).toBe(false)
  })
})

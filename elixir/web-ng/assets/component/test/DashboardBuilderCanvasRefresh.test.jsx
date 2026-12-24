// @vitest-environment happy-dom
import React, {act} from "react"
import {createRoot} from "react-dom/client"
import {afterEach, beforeEach, expect, it, vi} from "vitest"

import {Component} from "../src/DashboardBuilderCanvas.jsx"

const grid = vi.hoisted(() => ({
  on: vi.fn(),
  getGridItems: vi.fn(() => []),
  batchUpdate: vi.fn(),
  makeWidget: vi.fn(),
  update: vi.fn(),
  enableMove: vi.fn(),
  enableResize: vi.fn(),
  destroy: vi.fn(),
}))
vi.mock("gridstack", () => ({GridStack: {init: () => grid}}))

let root

function render(rows, layout) {
  // As the hook does: every patch parses the panels anew and binds a new pushEvent.
  const panels = [{
    id: "events",
    title: "Events",
    visual_type: "table",
    layout,
    preview: {fields: [{name: "message", type: "string"}], rows},
  }]
  act(() => root.render(<Component panels={panels} canManage pushEvent={() => {}} />))
}

beforeEach(() => {
  globalThis.IS_REACT_ACT_ENVIRONMENT = true
  document.body.innerHTML = "<div></div>"
  root = createRoot(document.querySelector("div"))
})

afterEach(() => {
  act(() => root.unmount())
  vi.clearAllMocks()
})

it("leaves the grid alone when a panel only gets new rows, so a drag is not undone", () => {
  render([{message: "first"}], {x: 0, y: 0, w: 12, h: 8})
  const placed = grid.update.mock.calls.length
  expect(placed).toBeGreaterThan(0)

  render([{message: "second"}], {x: 0, y: 0, w: 12, h: 8})
  expect(document.body.textContent).toContain("second")
  expect(grid.update).toHaveBeenCalledTimes(placed)

  render([{message: "second"}], {x: 0, y: 4, w: 12, h: 8})
  expect(grid.update).toHaveBeenLastCalledWith(expect.anything(), expect.objectContaining({y: 4}))
})

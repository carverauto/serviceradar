// The /mobile page of `dashboard dev`: the mobile view at phone size, drawn from
// the sample frames. The phone apps draw the same data natively, so this page is
// for checking rows, colours, sizes and the detail sheet, not for exact looks.

import {Deck, MapView} from "@deck.gl/core"
import {ArcLayer, LineLayer, ScatterplotLayer, TextLayer} from "@deck.gl/layers"

import {initialVariables, sampleRows, variableOptions} from "./mobile-data.js"
import {mapLayers, PALETTE, prepareMap, sheetFor, startView} from "./mobile-map.js"
import {drawContent, element, MAX_ROWS, panelContent} from "./mobile-panels.js"

const LAYER_CLASSES = {scatterplot: ScatterplotLayer, text: TextLayer, line: LineLayer, arc: ArcLayer}
const THEME_KEY = "sr-dashboard-theme"

const state = JSON.parse(document.getElementById("sr-state").textContent)
const screen = document.querySelector("[data-screen]")
const problems = document.querySelector("[data-problems]")
const sheet = document.querySelector("[data-sheet]")

let view = null
let frames = []
// Only what was chosen on this page, so that an edited default takes effect.
let chosen = {}
let theme = localStorage.getItem(THEME_KEY) === "dark" ? "dark" : "light"
let maps = []

function draw() {
  for (const map of maps) map.deck.finalize()
  maps = []
  sheet.hidden = true
  screen.replaceChildren()
  if (!view) return
  screen.append(...variableInputs())
  let currentSection = null
  for (const panel of view.panels) {
    if (panel.section && panel.section !== currentSection) {
      currentSection = panel.section
      screen.append(element("h3", {class: "section-heading"}, currentSection))
    }
    const card = element("section", {}, element("h2", {}, panel.title))
    screen.append(card)
    if (panel.visual_type === "map") drawMap(panel, card)
    else drawPanel(panel, card)
  }
}

function drawPanel(panel, card) {
  const {rows, notes} = sampleRows(panel, context())
  const content = panelContent(panel, rows)
  if (rows.length > MAX_ROWS && ["bars", "list", "table"].includes(content.kind)) {
    notes.push(`The first ${MAX_ROWS} of ${rows.length} rows.`)
  }
  card.append(drawContent(content, {onSheet: showSheet}), ...notes.map(note))
}

function drawMap(panel, card) {
  const prepared = prepareMap(panel, context())
  const box = element("div", {class: "map"})
  card.append(box, ...[...new Set(prepared.flatMap((entry) => entry.notes))].map(note))

  const initialViewState = startView(panel, prepared, {width: box.clientWidth, height: box.clientHeight})
  const map = {zoom: initialViewState.zoom}
  const layers = () => mapLayers(prepared, {zoom: map.zoom, theme})
    .map(({type, props}) => new LAYER_CLASSES[type](props))
  map.deck = new Deck({
    parent: box,
    views: new MapView({repeat: true}),
    controller: {dragRotate: false, touchRotate: false},
    initialViewState: {...initialViewState, minZoom: 0, maxZoom: 22},
    layers: layers(),
    pickingRadius: 8,
    onViewStateChange: ({viewState}) => {
      if (viewState.zoom === map.zoom) return
      map.zoom = viewState.zoom
      map.redraw()
    },
    onClick: ({object, layer}) => {
      const entry = object && prepared.find(({layer: {id}}) => id === layer.id)
      showSheet(entry ? sheetFor(entry.layer, object) : null)
    },
    onError: (error) => showProblems([`The map could not be drawn: ${error.message}`]),
  })
  map.redraw = () => map.deck.setProps({layers: layers()})
  maps.push(map)
}

function showSheet(content) {
  sheet.hidden = !content
  if (!content) return
  sheet.replaceChildren(
    element("h2", {}, content.title),
    element("dl", {}, ...content.fields.flatMap(({label, text}) => [element("dt", {}, label), element("dd", {}, text)])),
  )
  if (content.link) sheet.append(element("p", {class: "link"}, `Opens ${content.link.type} ${content.link.target}`))
}

function variableInputs() {
  return Object.entries(view.variables || {}).map(([name, variable]) => {
    const change = (event) => {
      chosen[name] = event.target.value
      draw()
    }
    const value = context().variables[name]
    const listed = variableOptions(variable).map(String)
    const input = listed.length > 0
      ? element("select", {}, ...[...new Set(["", value, ...listed])]
        .map((option) => element("option", {value: option}, option || "All")))
      : element("input", {type: "text"})
    input.value = value
    input.addEventListener("change", change)
    return element("label", {class: "variable"}, String(variable?.label ?? name), input)
  })
}

const context = () => ({
  frames,
  variables: {...initialVariables(view), ...chosen},
  manifest: state.manifest,
})
const note = (text) => element("p", {class: "note"}, text)

function showProblems(messages) {
  problems.hidden = messages.length === 0
  problems.replaceChildren(...messages.map((message) => element("li", {}, message)))
}

/** Draws a view after the checks `dashboard validate` makes; a view that fails them is not drawn. */
async function setView(next) {
  let failures = ["dashboard.config has no mobile view. Add one as `mobile`, or give its module a default export."]
  if (next !== null && next !== undefined) {
    const response = await fetch("/@harness/mobile-check", {method: "POST", body: JSON.stringify(next)})
    failures = (await response.json()).failures
  }
  showProblems(failures)
  view = failures.length === 0 ? next : null
  if (view) chosen = Object.fromEntries(Object.entries(chosen).filter(([name]) => Object.hasOwn(view.variables || {}, name)))
  draw()
}

async function loadFrames(url) {
  if (!url) return
  const response = await fetch(url)
  if (!response.ok) throw new Error(`${url} answered HTTP ${response.status}`)
  const payload = await response.json()
  frames = Array.isArray(payload) ? payload : payload.frames || []
}

function applyTheme() {
  const root = document.documentElement
  root.dataset.theme = theme
  for (const [name, value] of Object.entries(PALETTE[theme])) root.style.setProperty(`--${name}`, value)
  for (const map of maps) map.redraw()
}

document.querySelector("[data-theme-toggle]").addEventListener("click", () => {
  theme = theme === "dark" ? "light" : "dark"
  localStorage.setItem(THEME_KEY, theme)
  applyTheme()
})

const fixtures = document.querySelector("[data-fixtures]")
fixtures.append(...Object.keys(state.fixtures).map((name) => element("option", {value: name}, name)))
fixtures.hidden = fixtures.options.length === 0
fixtures.addEventListener("change", () =>
  loadFrames(state.fixtures[fixtures.value]).then(draw, (error) => showProblems([error.message])))

applyTheme()
// Registered before the first import, so that a view that does not load at first
// appears once it is repaired.
import.meta.hot?.accept("./mobile-view.js", (next) => next && setView(next.default))
try {
  await loadFrames(state.fixtures[fixtures.value] ?? state.samples.frames)
  await setView((await import("./mobile-view.js")).default)
} catch (error) {
  showProblems([`The mobile view could not be loaded: ${error.message}`])
}

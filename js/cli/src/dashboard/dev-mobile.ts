// Server side of the /mobile page of `dashboard dev` (harness/mobile.js).

import type {IncomingMessage, ServerResponse} from "node:http"
import {join, sep} from "node:path"

import {escapeJsonForHtml, htmlEscape, relativeUrl} from "../utils.js"
import {checkMobileView, mobileViewPath} from "./mobile-view.js"

interface MobilePageState {
  manifest: Record<string, any>
  samples: Record<string, string>
  fixtures: Record<string, string>
}

/**
 * Source of `/@harness/mobile-view.js`. A view in its own file is imported, so
 * Vite sends the page every change to it and to the modules it imports.
 */
export function mobileViewModule(projectDir: string, config: Record<string, any>): string {
  const path = mobileViewPath(projectDir, config.mobile)
  if (!path) return `export default ${JSON.stringify(config.mobile ?? null)}\n`
  const url = path.startsWith(projectDir + sep)
    ? `/${relativeUrl(projectDir, path)}`
    : join("/@fs", path).split(sep).join("/")
  return `import view from ${JSON.stringify(url)}\nexport default view\n`
}

/** Answers with what `dashboard validate` would say about the posted view. */
export async function answerMobileCheck(
  request: IncomingMessage,
  response: ServerResponse,
  manifest: Record<string, any>,
): Promise<void> {
  const chunks: Buffer[] = []
  for await (const chunk of request) chunks.push(chunk as Buffer)
  const view = JSON.parse(Buffer.concat(chunks).toString("utf8"))
  const failures = await checkMobileView(view, manifest)
  response.writeHead(200, {"content-type": "application/json; charset=utf-8"})
  response.end(JSON.stringify({failures}))
}

export function mobilePageHtml(state: MobilePageState): string {
  const name = htmlEscape(state.manifest.name || "Dashboard")
  return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${name} (mobile view)</title>
  <link rel="stylesheet" href="/@harness/mobile.css">
</head>
<body>
  <nav>
    <a href="/">Web version</a>
    <button type="button" data-theme-toggle>Light / dark</button>
    <select data-fixtures aria-label="Fixture"></select>
  </nav>
  <ul data-problems role="alert" hidden></ul>
  <div class="phone">
    <main data-screen></main>
    <aside data-sheet hidden></aside>
  </div>
  <script id="sr-state" type="application/json">${escapeJsonForHtml(state)}</script>
  <script type="module" src="/@harness/mobile.js"></script>
</body>
</html>`
}

// Canvas drawing for the dev harness camera mock: an animated test pattern for
// live tiles and playback, a still for posters, and a text card for tiles that
// show no picture. No media is fetched.

const BARS = ["#e5e5e5", "#e5e500", "#00e5e5", "#00e500", "#e500e5", "#e50000", "#0000e5"]

export function drawTestPattern(context, width, height, label, frame, caption) {
  const barWidth = width / BARS.length
  BARS.forEach((color, index) => {
    context.fillStyle = color
    context.fillRect(index * barWidth, 0, barWidth + 1, height)
  })

  const sweep = (frame * 4) % width
  context.fillStyle = "rgba(0, 0, 0, 0.55)"
  context.fillRect(sweep, 0, 6, height)
  context.fillRect(0, height - 28, width, 28)
  context.fillStyle = "#ffffff"
  context.font = "14px monospace"
  const text = caption ?? `${new Date().toISOString().slice(11, 19)}  (dev harness)`
  context.fillText(`${label}  ${text}`, 8, height - 9)
}

export function drawCard(context, width, height, lines) {
  context.fillStyle = "#1f2933"
  context.fillRect(0, 0, width, height)
  context.fillStyle = "#e5e5e5"
  context.font = "16px monospace"
  lines.forEach((line, index) => context.fillText(line, 12, 28 + index * 22))
}

// Appends a 16:9 canvas filling `element`; null when there is no DOM.
export function mountCanvas(documentRef, element) {
  if (!documentRef?.createElement) return null
  const canvas = documentRef.createElement("canvas")
  canvas.width = 640
  canvas.height = 360
  canvas.style.width = "100%"
  canvas.style.height = "100%"
  element.appendChild(canvas)
  return canvas
}

// Redraws `draw(context, frame)` every animation frame until the returned stop
// function runs or `draw` returns false.
export function animateCanvas(canvas, draw) {
  let frame = 0
  let animation = null
  const step = () => {
    const context = canvas?.getContext?.("2d")
    if (!context || draw(context, frame) === false) return
    frame += 1
    animation = globalThis.requestAnimationFrame?.(step) ?? null
  }
  step()
  return () => {
    if (animation !== null) globalThis.cancelAnimationFrame?.(animation)
    animation = null
  }
}

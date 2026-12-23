// What a camera tile shows while it has no live session. A snapshot poster can
// replace it here without touching the camera API.

const LABELS = {
  page_hidden: "Paused",
  paused: "Paused",
}

export function createTilePlaceholder({documentRef, reason}) {
  const element = documentRef.createElement("div")
  Object.assign(element.style, {
    width: "100%",
    height: "100%",
    display: "flex",
    alignItems: "center",
    justifyContent: "center",
  })

  const label = documentRef.createElement("span")
  label.textContent = LABELS[reason] || "Not live"
  element.appendChild(label)

  return element
}

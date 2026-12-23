// What a camera tile shows while it has no live session. A snapshot poster can
// replace it here without touching the camera API.

const LABELS = {
  live_budget_exhausted: "Live camera limit reached",
  page_hidden: "Paused",
  paused: "Paused",
}

export function createTilePlaceholder({documentRef, reason, onPromote}) {
  const element = documentRef.createElement("div")
  Object.assign(element.style, {
    width: "100%",
    height: "100%",
    display: "flex",
    flexDirection: "column",
    alignItems: "center",
    justifyContent: "center",
    gap: "8px",
  })

  const label = documentRef.createElement("span")
  label.textContent = LABELS[reason] || "Not live"
  element.appendChild(label)

  if (reason === "live_budget_exhausted") {
    const button = documentRef.createElement("button")
    button.type = "button"
    button.textContent = "Watch live"
    button.addEventListener("click", onPromote)
    element.appendChild(button)
  }

  return element
}

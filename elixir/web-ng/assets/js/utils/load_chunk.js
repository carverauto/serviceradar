// A deploy replaces the hashed chunks, so a page opened before it can ask for a
// file that no longer exists. Reload once to pick up the new app.js. The marker
// is consumed at startup: a page that is itself the result of such a reload
// reports the failure instead of reloading again.
const RELOAD_MARKER = "sr:chunk-reload"

function takeReloadMarker(storage) {
  const marked = storage.getItem(RELOAD_MARKER) !== null
  storage.removeItem(RELOAD_MARKER)
  return marked
}

export function createChunkLoader({storage, reload}) {
  let mayReload = !takeReloadMarker(storage)

  return async function loadChunk(load) {
    try {
      return await load()
    } catch (error) {
      if (!mayReload) throw error
      mayReload = false
      storage.setItem(RELOAD_MARKER, "1")
      console.warn("Reloading: a script chunk could not be loaded", error)
      reload()
      return new Promise(() => {})
    }
  }
}

export const loadChunk = createChunkLoader({
  storage: window.sessionStorage,
  reload: () => window.location.reload(),
})

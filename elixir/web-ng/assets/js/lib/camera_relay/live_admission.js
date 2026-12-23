// Decides which camera tiles on a page hold a live session: the ones in the
// viewport. A tile that leaves the viewport, or a page that is hidden, keeps its
// sessions for the grace period. There is no limit on how many play at once.

export function createLiveAdmission({
  graceMs,
  start,
  stop,
  wait = () => {},
  setTimer = (callback, delayMs) => globalThis.setTimeout(callback, delayMs),
  clearTimer = (timer) => globalThis.clearTimeout(timer),
}) {
  // tile -> {live, visible, paused, ended, graceTimer}
  const tiles = new Map()
  let pageAway = false
  let pageTimer = null

  const graceDelay = () => {
    const delay = Number(graceMs)
    return Number.isFinite(delay) && delay > 0 ? delay : 0
  }

  const cancelGrace = (entry) => {
    if (entry.graceTimer === null) return
    clearTimer(entry.graceTimer)
    entry.graceTimer = null
  }

  const startIfDue = (tile, entry) => {
    if (pageAway || entry.live || !entry.visible || entry.paused || entry.ended) return
    entry.live = true
    start(tile)
  }

  const demote = (tile, entry, reason) => {
    cancelGrace(entry)
    entry.live = false
    stop(tile, reason)
  }

  const leavePage = () => {
    pageAway = true
    tiles.forEach((entry, tile) => {
      entry.ended = false
      if (entry.live) demote(tile, entry, "page_hidden")
      else wait(tile, "page_hidden")
    })
  }

  const cancelPageTimer = () => {
    if (pageTimer === null) return
    clearTimer(pageTimer)
    pageTimer = null
  }

  return {
    add(tile, {visible = true} = {}) {
      const entry = {live: false, visible, paused: false, ended: false, graceTimer: null}
      tiles.set(tile, entry)
      if (!visible) wait(tile, "out_of_view")
      else if (pageAway) wait(tile, "page_hidden")
      startIfDue(tile, entry)
    },
    remove(tile) {
      const entry = tiles.get(tile)
      if (!entry) return
      cancelGrace(entry)
      tiles.delete(tile)
      if (entry.live) stop(tile, null)
    },
    setVisible(tile, visible) {
      const entry = tiles.get(tile)
      if (!entry || entry.visible === visible) return
      entry.visible = visible
      cancelGrace(entry)

      if (visible) {
        startIfDue(tile, entry)
      } else if (entry.live) {
        const delay = graceDelay()
        if (delay === 0) demote(tile, entry, "out_of_view")
        else entry.graceTimer = setTimer(() => demote(tile, entry, "out_of_view"), delay)
      } else if (!entry.paused && !entry.ended) {
        wait(tile, "out_of_view")
      }
    },
    setPaused(tile, paused) {
      const entry = tiles.get(tile)
      if (!entry) return
      entry.paused = paused
      entry.ended = false
      if (!paused) startIfDue(tile, entry)
      else if (entry.live) demote(tile, entry, "paused")
      else wait(tile, "paused")
    },
    // The tile's session failed. It stays as it is until the page is left and
    // seen again.
    end(tile) {
      const entry = tiles.get(tile)
      if (!entry?.live) return
      entry.ended = true
      demote(tile, entry, null)
    },
    leavePage,
    pageHidden() {
      if (pageTimer !== null) return
      const delay = graceDelay()
      if (delay === 0) return leavePage()
      pageTimer = setTimer(() => {
        pageTimer = null
        leavePage()
      }, delay)
    },
    pageVisible() {
      cancelPageTimer()
      pageAway = false
      tiles.forEach((entry, tile) => startIfDue(tile, entry))
    },
    dispose: cancelPageTimer,
  }
}

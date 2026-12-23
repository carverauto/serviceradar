// Decides which camera tiles on a page hold a live session.
//
// Only tiles in the viewport go live, up to `limit`. A tile that leaves the
// viewport keeps its session for the grace period, unless a visible tile is
// waiting for the slot. Promoting a tile demotes one that is out of view, or else
// the least recently focused live one. A slot is free again only once `stop` has finished, so the page never asks
// the server for more sessions than its limit.
//
// The limit is the viewer's budget across all their tabs, so the server can
// refuse before this page reaches it. After a refusal nothing new starts until a
// slot here is released or `checkAvailable` reports room.

const FIRST_RETRY_MS = 1_000
const RETRY_MS = 15_000

export function createLiveAdmission({
  limit,
  graceMs,
  start,
  stop,
  wait = () => {},
  checkAvailable = async () => 0,
  setTimer = (callback, delayMs) => globalThis.setTimeout(callback, delayMs),
  clearTimer = (timer) => globalThis.clearTimeout(timer),
}) {
  // tile -> {live, visible, paused, ended, focus, graceTimer}, in the order added.
  const tiles = new Map()
  let releasing = 0
  let focusCount = 0
  let pageAway = false
  let pageTimer = null
  let refusedByServer = false
  let retryTimer = null
  let retries = 0

  const entries = () => [...tiles.entries()].map(([tile, entry]) => ({tile, entry}))
  const live = () => entries().filter(({entry}) => entry.live)
  const byLeastFocused = (a, b) => a.entry.focus - b.entry.focus

  const graceDelay = () => {
    const delay = Number(graceMs)
    return Number.isFinite(delay) && delay > 0 ? delay : 0
  }

  const cancelGrace = (entry) => {
    if (entry.graceTimer === null) return
    clearTimer(entry.graceTimer)
    entry.graceTimer = null
  }

  const cancelRetry = () => {
    if (retryTimer === null) return
    clearTimer(retryTimer)
    retryTimer = null
  }

  // Holds the slot until the session is really gone.
  const releaseSlot = (tile, reason) => {
    releasing += 1
    void Promise.resolve(stop(tile, reason))
      .catch(() => {})
      .then(() => {
        releasing -= 1
        fill(refusedByServer ? 1 : Infinity)
      })
  }

  const demote = ({tile, entry}, reason) => {
    cancelGrace(entry)
    entry.live = false
    releaseSlot(tile, reason)
  }

  const scheduleRetry = () => {
    if (retryTimer !== null) return
    retryTimer = setTimer(async () => {
      const available = await Promise.resolve(checkAvailable()).catch(() => 0)
      retryTimer = null
      retries += 1
      fill(available)
    }, retries === 0 ? FIRST_RETRY_MS : RETRY_MS)
  }

  const fill = (most = refusedByServer ? 0 : Infinity) => {
    if (pageAway) return

    const waiting = entries()
      .filter(({entry}) => entry.visible && !entry.live && !entry.paused && !entry.ended)
      .sort((a, b) => b.entry.focus - a.entry.focus)
    const free = Math.max(Math.min(limit - live().length - releasing, most), 0)
    const blocked = waiting.slice(free)

    if (blocked.length === 0) {
      refusedByServer = false
      retries = 0
      cancelRetry()
    }

    waiting.slice(0, free).forEach(({tile, entry}) => {
      entry.live = true
      start(tile)
    })

    blocked.forEach(({tile}) => wait(tile, "live_budget_exhausted"))
    live()
      .filter(({entry}) => !entry.visible)
      .sort(byLeastFocused)
      .slice(0, Math.max(blocked.length - releasing, 0))
      .forEach((item) => demote(item, "out_of_view"))

    if (blocked.length > 0 && refusedByServer) scheduleRetry()
  }

  const leavePage = () => {
    pageAway = true
    cancelRetry()
    entries().forEach(({tile, entry}) => {
      entry.ended = false
      if (entry.live) demote({tile, entry}, "page_hidden")
      else wait(tile, "page_hidden")
    })
  }

  const cancelPageTimer = () => {
    if (pageTimer === null) return
    clearTimer(pageTimer)
    pageTimer = null
  }

  return {
    get limit() {
      return limit
    },
    add(tile, {visible = true} = {}) {
      tiles.set(tile, {live: false, visible, paused: false, ended: false, focus: 0, graceTimer: null})
      if (!visible) wait(tile, "out_of_view")
      else if (pageAway) wait(tile, "page_hidden")
      fill()
    },
    remove(tile) {
      const entry = tiles.get(tile)
      if (!entry) return
      cancelGrace(entry)
      tiles.delete(tile)
      if (entry.live) releaseSlot(tile, null)
      else fill()
    },
    setVisible(tile, visible) {
      const entry = tiles.get(tile)
      if (!entry || entry.visible === visible) return
      entry.visible = visible
      cancelGrace(entry)

      if (!visible && entry.live) {
        const delay = graceDelay()
        if (delay === 0) demote({tile, entry}, "out_of_view")
        else entry.graceTimer = setTimer(() => demote({tile, entry}, "out_of_view"), delay)
      } else if (!visible && !entry.paused && !entry.ended) {
        wait(tile, "out_of_view")
      }

      fill()
    },
    setPaused(tile, paused) {
      const entry = tiles.get(tile)
      if (!entry) return
      entry.paused = paused
      entry.ended = false
      if (paused && entry.live) demote({tile, entry}, "paused")
      else if (paused) wait(tile, "paused")
      else fill()
    },
    // Puts the tile first in line. When there is no room a live tile makes
    // way for it.
    promote(tile) {
      const entry = tiles.get(tile)
      if (!entry) return
      focusCount += 1
      entry.focus = focusCount
      if (entry.live) return
      entry.paused = false
      entry.ended = false

      if (entry.visible && !pageAway && (refusedByServer || live().length + releasing >= limit)) {
        const [victim] = live().sort((a, b) => a.entry.visible - b.entry.visible || byLeastFocused(a, b))
        if (victim) demote(victim, "live_budget_exhausted")
      }

      fill()
    },
    // The tile's session failed: its slot goes to the next tile in line, and the
    // tile stays as it is until it is resumed or promoted.
    end(tile) {
      const entry = tiles.get(tile)
      if (!entry?.live) return
      cancelGrace(entry)
      entry.ended = true
      entry.live = false
      releaseSlot(tile, null)
    },
    // The server refused the tile's session for lack of budget.
    refuse(tile) {
      const entry = tiles.get(tile)
      if (!entry?.live) return
      cancelGrace(entry)
      refusedByServer = true
      entry.live = false
      releasing += 1
      void Promise.resolve(stop(tile, "live_budget_exhausted")).then(() => {
        releasing -= 1
        fill(0)
      })
    },
    setLimit(next) {
      if (!Number.isInteger(next) || next < 1 || next === limit) return
      limit = next
      fill()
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
      fill()
    },
    dispose() {
      cancelPageTimer()
      cancelRetry()
    },
  }
}

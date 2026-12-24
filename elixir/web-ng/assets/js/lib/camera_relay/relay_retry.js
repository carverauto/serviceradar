// Spaces a tile's requests for a new relay after the one it played ended, as
// CameraRelayRetry does for the tiles of LiveView pages. Each wait is cut by up to
// half at random, so a page of tiles that lost one agent does not ask for all
// their relays at once.
const DELAYS_MS = [2_000, 10_000, 15_000, 30_000, 60_000]
const MAX_ATTEMPTS = 20
// Video that played this long ended an outage; the next one is counted afresh.
const STABLE_MS = 120_000

export function createRelayRetry({setTimer, clearTimer, random = Math.random, now = () => Date.now()}) {
  let attempts = 0
  let timer = null
  let playingSince = null

  return {
    playing() {
      playingSince ??= now()
    },
    // Runs `retry` after the next wait; false once the attempts are used up.
    schedule(retry) {
      if (playingSince !== null && now() - playingSince >= STABLE_MS) attempts = 0
      playingSince = null
      if (attempts >= MAX_ATTEMPTS) return false

      const delay = DELAYS_MS[Math.min(attempts, DELAYS_MS.length - 1)]
      attempts += 1
      timer = setTimer(() => {
        timer = null
        retry()
      }, Math.round(delay * (1 - random() / 2)))
      return true
    },
    cancel() {
      if (timer !== null) clearTimer(timer)
      timer = null
      attempts = 0
      playingSince = null
    },
  }
}

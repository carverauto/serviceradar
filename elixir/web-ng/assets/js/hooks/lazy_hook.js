import {loadChunk} from "../utils/load_chunk"

// Registers a LiveView hook whose code is fetched when its element first mounts.
//
// `load` imports the hook module. `libraries` returns further imports to start
// alongside it, for libraries the hook itself loads with import(); the hook
// mounts without waiting for them, and its own import() reports a failure.
//
// `events` must name every event the hook passes to handleEvent: LiveView
// delivers a push_event only to handlers that already exist, so these are held
// until the real hook registers for them.
export function lazyHook(load, {events = [], libraries = () => []} = {}) {
  return {
    async mounted() {
      holdEvents(this, events)

      loadChunk(() => Promise.all(libraries())).catch(() => {})
      const module = await loadChunk(load)
      if (this.lazyDestroyed) return

      // LiveView calls lifecycle callbacks on this instance, so from here on it
      // reaches the real ones directly.
      Object.assign(this, module.default)
      this.mounted()
      if (this.lazyDisconnected) this.disconnected()
    },
    disconnected() {
      this.lazyDisconnected = true
    },
    reconnected() {
      this.lazyDisconnected = false
    },
    destroyed() {
      this.lazyDestroyed = true
    },
  }
}

function holdEvents(hook, events) {
  const handleEvent = hook.handleEvent.bind(hook)
  const held = new Map()

  for (const event of events) {
    const payloads = []
    held.set(event, {payloads, ref: handleEvent(event, payload => payloads.push(payload))})
  }

  hook.handleEvent = (event, callback) => {
    if (!events.includes(event)) {
      console.error(`Lazy hook handles "${event}" without naming it in events; one sent while loading is lost`)
    }
    const pending = held.get(event)
    if (pending) {
      held.delete(event)
      hook.removeHandleEvent(pending.ref)
      // The hook may register before the rest of its mounted() has run.
      queueMicrotask(() => pending.payloads.forEach(payload => callback(payload)))
    }
    return handleEvent(event, callback)
  }
}

import {VIDEO_STATE_EVENT, hasPlayingVideo} from "../lib/camera_relay/stage"
import {canonicalUtcInstant, formatUserTime} from "../utils/user_time"

// A camera that has no still yet is asked for one, which takes a few seconds.
const MAX_REQUESTS = 6
const DEFAULT_RETRY_SECONDS = 5
const MAX_RETRY_SECONDS = 60

function retryDelayMs(response) {
  const seconds = Number(response.headers.get("retry-after"))
  const usable = Number.isFinite(seconds) && seconds > 0 ? seconds : DEFAULT_RETRY_SECONDS
  return Math.min(usable, MAX_RETRY_SECONDS) * 1000
}

async function isPending(response) {
  if (response.status !== 404) return false
  const body = await response.json().catch(() => null)
  return body?.reason === "pending"
}

// The page's content security policy allows data: images but not blob: ones.
function dataUrl(blob) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader()
    reader.onload = () => resolve(reader.result)
    reader.onerror = () => reject(reader.error)
    reader.readAsDataURL(blob)
  })
}

// Shows a camera's latest still under its live player until video plays.
export default {
  mounted() {
    this.image = this.el.querySelector("img")
    this.caption = this.el.querySelector("figcaption")
    this.stage = this.el.parentElement
    this.relaySession = this.el.dataset.relaySession
    this.requests = 0
    this.retryAt = 0
    this.finished = false
    this.videoPlaying = hasPlayingVideo(this.stage)
    this.onVideoState = (event) => this.setVideoPlaying(event.detail.playing)
    this.stage.addEventListener(VIDEO_STATE_EVENT, this.onVideoState)
    this.load()
  },

  // A replaced or ended session took its video with it.
  updated() {
    if (this.el.dataset.relaySession === this.relaySession) return
    this.relaySession = this.el.dataset.relaySession
    this.setVideoPlaying(hasPlayingVideo(this.stage))
  },

  destroyed() {
    this.finished = true
    this.cancel()
    this.stage.removeEventListener(VIDEO_STATE_EVENT, this.onVideoState)
  },

  setVideoPlaying(playing) {
    this.videoPlaying = playing
    this.showCaption()

    if (playing) this.cancel()
    else this.load()
  },

  showCaption() {
    this.caption.hidden = this.videoPlaying || !this.el.classList.contains("is-loaded")
  },

  cancel() {
    clearTimeout(this.retryTimer)
    this.retryTimer = null
    this.request?.abort()
    this.request = null
  },

  async load() {
    if (this.finished || this.videoPlaying || this.request || this.retryTimer) return
    if (this.requests >= MAX_REQUESTS) return
    const wait = this.retryAt - Date.now()
    if (wait > 0) {
      this.retryLater(wait)
      return
    }

    const request = new AbortController()
    this.request = request
    this.requests += 1

    try {
      const response = await fetch(this.el.dataset.src, {
        credentials: "same-origin",
        headers: {accept: "image/jpeg, application/json"},
        signal: request.signal,
      })

      if (response.ok) {
        const capturedAt = canonicalUtcInstant(response.headers.get("x-camera-captured-at"))
        const source = capturedAt && (await dataUrl(await response.blob()))
        if (this.request !== request) return
        this.finished = true
        if (source) this.show(source, capturedAt)
      } else {
        const pending = await isPending(response)
        if (this.request !== request) return
        if (pending) this.retryLater(retryDelayMs(response))
        else this.finished = true
      }
    } catch (_error) {
      // Aborted by playing video or removal, or the network failed: the
      // viewport keeps its placeholder.
      if (this.request === request) this.finished = true
    } finally {
      if (this.request === request) this.request = null
    }
  },

  retryLater(delay) {
    this.retryAt = Date.now() + delay
    this.retryTimer = setTimeout(() => {
      this.retryTimer = null
      this.load()
    }, delay)
  },

  // The element stays invisible until the image has loaded, so a broken one is
  // never shown.
  show(source, capturedAt) {
    const time = this.caption.querySelector("time")
    time.dateTime = capturedAt
    time.textContent =
      formatUserTime(capturedAt, {timeZone: this.el.dataset.timezone, style: "compact"})?.text || capturedAt

    this.image.addEventListener(
      "load",
      () => {
        this.el.classList.add("is-loaded")
        this.showCaption()
      },
      {once: true}
    )
    this.image.src = source
  },
}

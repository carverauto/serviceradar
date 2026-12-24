export const VIDEO_STATE_EVENT = "camera-video-state"
const PLAYING_CLASS = "is-playing"
const FAILED_CLASS = "is-failed"

// Tells whatever surrounds a relay player (its camera's still) whether the
// player shows live video: true on its first picture, false once the surface
// showing it is lost. A loss nothing takes over marks the player failed, so
// its status lies over the still until the next picture. A player that is
// reconnecting carries both classes: it holds its last picture under its status.
export function announceVideoState(player, playing, failed = false) {
  player.classList.toggle(PLAYING_CLASS, playing)
  if (playing || failed) player.classList.toggle(FAILED_CLASS, failed)
  player.dispatchEvent(new globalThis.CustomEvent(VIDEO_STATE_EVENT, {bubbles: true, detail: {playing}}))
}

export function hasPlayingVideo(stage) {
  return stage.querySelector(`.${PLAYING_CLASS}`) !== null
}

export const VIDEO_STATE_EVENT = "camera-video-state"
const PLAYING_CLASS = "is-playing"

// Tells whatever surrounds a relay player (its camera's still) whether the
// player shows live video: true on its first picture, false once the surface
// showing it is lost.
export function announceVideoState(player, playing) {
  player.classList.toggle(PLAYING_CLASS, playing)
  player.dispatchEvent(new CustomEvent(VIDEO_STATE_EVENT, {bubbles: true, detail: {playing}}))
}

export function hasPlayingVideo(stage) {
  return stage.querySelector(`.${PLAYING_CLASS}`) !== null
}

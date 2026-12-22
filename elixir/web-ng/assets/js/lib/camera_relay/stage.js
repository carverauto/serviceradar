import {CAMERA_VIEWER_STATES} from "./viewer"

export const VIDEO_STATE_EVENT = "camera-video-state"
const PLAYING_CLASS = "is-playing"

// Tells whatever surrounds a relay player (its camera's still) whether the
// player shows live video. A viewer that is connecting or reconnecting says
// nothing: only a first picture or a failure changes what the viewport shows.
export function announceVideoState(player, state) {
  if (state !== CAMERA_VIEWER_STATES.PLAYING && state !== CAMERA_VIEWER_STATES.FAILED) return

  const playing = state === CAMERA_VIEWER_STATES.PLAYING
  player.classList.toggle(PLAYING_CLASS, playing)
  player.dispatchEvent(new CustomEvent(VIDEO_STATE_EVENT, {bubbles: true, detail: {playing}}))
}

export function hasPlayingVideo(stage) {
  return stage.querySelector(`.${PLAYING_CLASS}`) !== null
}

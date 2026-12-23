// Shows an element full screen, or leaves full screen. iPhone browsers can only
// do this for a video element, with their own player.
export function toggleFullscreen(element, video) {
  if (document.fullscreenElement) {
    document.exitFullscreen?.()?.catch?.(() => {})
  } else if (element?.requestFullscreen) {
    element.requestFullscreen()?.catch?.(() => {})
  } else if (video?.webkitEnterFullscreen) {
    video.webkitEnterFullscreen()
  }
}

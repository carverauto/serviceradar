// The middle of a stick's travel, where a hand at rest or a worn hardware stick
// must not move the camera.
export const DEAD_ZONE = 0.12
const FULL_SPEED = 100

// How fast `travel` (0 to 1) asks the camera to go. Squared, so that the first
// half of the travel is for careful aiming.
function speed(travel) {
  const used = (Math.min(1, travel) - DEAD_ZONE) / (1 - DEAD_ZONE)
  return used <= 0 ? 0 : Math.max(1, FULL_SPEED * used * used)
}

/** The speed, -100 to 100, for one axis pushed to `position` (-1 to 1). */
export function axisSpeed(position) {
  // Adding 0 turns -0 into 0.
  return Math.sign(position) * Math.round(speed(Math.abs(position))) + 0
}

/** Pan and tilt speeds for a stick pushed right by `x` and up by `y` (-1 to 1). */
export function stickSpeeds(x, y) {
  const travel = Math.hypot(x, y)
  if (!travel) return {pan: 0, tilt: 0}
  const scale = speed(travel) / travel
  return {pan: Math.round(x * scale) + 0, tilt: Math.round(y * scale) + 0}
}

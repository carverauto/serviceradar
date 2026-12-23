import {afterEach, describe, expect, it, vi} from "vitest"

import {toggleFullscreen} from "./fullscreen"

describe("toggleFullscreen", () => {
  afterEach(() => vi.unstubAllGlobals())

  it("shows the element full screen, and leaves full screen when something is", () => {
    const element = {requestFullscreen: vi.fn(() => Promise.resolve())}
    const page = {fullscreenElement: null, exitFullscreen: vi.fn(() => Promise.resolve())}
    vi.stubGlobal("document", page)

    toggleFullscreen(element)
    expect(element.requestFullscreen).toHaveBeenCalledTimes(1)
    expect(page.exitFullscreen).not.toHaveBeenCalled()

    page.fullscreenElement = element
    toggleFullscreen(element)
    expect(element.requestFullscreen).toHaveBeenCalledTimes(1)
    expect(page.exitFullscreen).toHaveBeenCalledTimes(1)
  })

  it("uses the video's own player where only a video can go full screen", () => {
    vi.stubGlobal("document", {})
    const video = {webkitEnterFullscreen: vi.fn()}
    toggleFullscreen({}, video)
    expect(video.webkitEnterFullscreen).toHaveBeenCalledTimes(1)
  })
})

import {afterEach, describe, expect, it, vi} from "vitest"

import {formatUserTime} from "./user_time"
import {available, ceremony, localDestination, passkeyHistory} from "../hooks/Passkeys"

const origin = "https://monitor.example.org:8443"
const url = "/console/auth/passkeys/options"
const signal = new AbortController().signal

function fixture() {
  const publicKey = {challenge: "test-options"}
  const json = {id: "synthetic-id"}
  const prompt = vi.fn(async () => ({toJSON: () => json}))
  const codec = {
    prototype: {toJSON() {}},
    parseCreationOptionsFromJSON: vi.fn(value => ({creation: value})),
    parseRequestOptionsFromJSON: vi.fn(value => ({request: value})),
  }
  const browser = {
    location: new URL(origin),
    isSecureContext: true,
    navigator: {credentials: {create: prompt, get: prompt}},
    PublicKeyCredential: codec,
  }
  vi.stubGlobal("document", {querySelector: selector => selector === 'meta[name="csrf-token"]'
    ? {content: "synthetic-csrf"}
    : null})
  vi.stubGlobal("fetch", vi.fn()
    .mockResolvedValueOnce(Response.json({publicKey}))
    .mockResolvedValueOnce(Response.json({redirect_to: "/console/consent"})))
  return {browser, prompt, publicKey, json}
}

afterEach(() => vi.unstubAllGlobals())

describe("browser passkeys", () => {
  it("shows the enrollment date before and after the first sign-in", () => {
    const inserted_at = "2026-01-01T12:00:00Z"
    const last_used_at = "2026-02-03T14:30:00Z"
    const zone = "America/Chicago"
    const enrolled = formatUserTime(inserted_at, {timeZone: zone}).text
    const used = formatUserTime(last_used_at, {timeZone: zone}).text
    expect(passkeyHistory(inserted_at, null, "invalid")).toBe(`Added ${inserted_at} · Not used yet`)

    expect(passkeyHistory(inserted_at, null, zone)).toBe(`Added ${enrolled} · Not used yet`)
    expect(passkeyHistory(inserted_at, last_used_at, zone)).toBe(`Added ${enrolled} · Last used ${used}`)
  })

  it("requires exact origin including port, secure context and native JSON support", () => {
    const {browser} = fixture()
    expect(available(origin, true, browser)).toBe(true)
    expect(available("https://monitor.example.org", true, browser)).toBe(false)
    expect(available(origin, false, {...browser, isSecureContext: false})).toBe(false)
    delete browser.PublicKeyCredential.parseRequestOptionsFromJSON
    expect(available(origin, false, browser)).toBe(false)
    expect(available(origin, true, browser)).toBe(true)
    delete browser.PublicKeyCredential.prototype.toJSON
    expect(available(origin, true, browser)).toBe(false)
  })

  it("signs in without an email and preserves the browser consent path", async () => {
    const {browser, prompt, publicKey, json} = fixture()
    const result = await ceremony(url, null, signal, browser)
    expect(prompt).toHaveBeenCalledWith({publicKey: {request: publicKey}, signal})
    expect(fetch).toHaveBeenNthCalledWith(1, url, expect.objectContaining({
      method: "POST", body: "{}", mode: "same-origin", credentials: "same-origin",
      redirect: "error", headers: expect.objectContaining({"x-csrf-token": "synthetic-csrf"}),
    }))
    expect(fetch).toHaveBeenNthCalledWith(2, "/console/auth/passkeys/finish", expect.objectContaining({
      body: JSON.stringify({credential: json}),
    }))
    expect(localDestination(result.redirect_to, origin)).toBe(origin + "/console/consent")
    for (const path of ["//example.org", "/\\example.org", "https://elsewhere.example.org/", null]) {
      expect(localDestination(path, origin)).toBeNull()
    }
  })

  it("sends password proof only to registration options and uses the creation ceremony", async () => {
    const {browser, prompt, publicKey, json} = fixture()
    const proof = {password: "synthetic proof", label: "Work phone"}
    await ceremony("/api/v1/user/passkeys/registration/options", proof, signal, browser)
    expect(prompt).toHaveBeenCalledWith({publicKey: {creation: publicKey}, signal})
    expect(JSON.parse(fetch.mock.calls[0][1].body)).toEqual(proof)
    expect(JSON.parse(fetch.mock.calls[1][1].body)).toEqual({credential: json})
  })

  it("does not send a finish request after a prompt is cancelled", async () => {
    const {browser, prompt} = fixture()
    prompt.mockRejectedValueOnce(new DOMException("Cancelled", "NotAllowedError"))
    await expect(ceremony(url, null, signal, browser)).rejects.toMatchObject({name: "NotAllowedError"})
    expect(fetch).toHaveBeenCalledTimes(1)
  })

  it("requires a session and never prompts on denied options", async () => {
    const {browser, prompt} = fixture()
    fetch.mockReset().mockResolvedValueOnce(new Response(null, {status: 403}))
    await expect(ceremony(url, null, signal, browser)).rejects.toMatchObject({status: 403})
    vi.stubGlobal("document", {querySelector: () => null})
    await expect(ceremony(url, null, signal, browser)).rejects.toThrow("Missing session")
    expect(fetch).toHaveBeenCalledTimes(1)
    expect(prompt).not.toHaveBeenCalled()
  })
})

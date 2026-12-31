import {formatUserTime} from "../utils/user_time"

// Only the browser's WebAuthn implementation translates credentials to and from JSON.
export function available(origin, enrolling, browser = window) {
  const credential = browser.PublicKeyCredential
  const method = enrolling ? "create" : "get"
  const parser = enrolling ? "parseCreationOptionsFromJSON" : "parseRequestOptionsFromJSON"

  return browser.isSecureContext === true &&
    browser.location.protocol === "https:" &&
    browser.location.origin === origin &&
    typeof browser.navigator.credentials?.[method] === "function" &&
    typeof credential?.[parser] === "function" &&
    typeof credential.prototype?.toJSON === "function"
}

export function localDestination(path, origin) {
  if (typeof path !== "string" || !path.startsWith("/") || path.startsWith("//")) return null
  const destination = new URL(path, origin)
  return destination.origin === origin ? destination.href : null
}

export async function request(url, method, body, signal) {
  const headers = {Accept: "*/*"}
  if (method !== "GET") {
    const token = document.querySelector('meta[name="csrf-token"]')?.content
    if (!token) throw new Error("Missing session")
    headers["x-csrf-token"] = token
    if (body !== undefined) headers["content-type"] = "application/json"
  }

  const response = await fetch(url, {
    method,
    headers,
    body: JSON.stringify(body),
    credentials: "same-origin",
    mode: "same-origin",
    redirect: "error",
    cache: "no-store",
    signal,
  })
  if (!response.ok) {
    const err = new Error("Request failed")
    err.status = response.status
    throw err
  }
  return response.status === 204 ? {} : response.json()
}

export async function ceremony(url, proof, signal, browser = window) {
  const creation = proof !== null
  const {publicKey} = await request(url, "POST", proof ?? {}, signal)
  const {PublicKeyCredential: codec, navigator: {credentials}} = browser
  const result = creation
    ? await credentials.create({publicKey: codec.parseCreationOptionsFromJSON(publicKey), signal})
    : await credentials.get({publicKey: codec.parseRequestOptionsFromJSON(publicKey), signal})

  if (!result || signal.aborted) throw new DOMException("Cancelled", "AbortError")
  return request(url.replace(/\/options$/, "/finish"), "POST", {credential: result.toJSON()}, signal)
}

function failure(err, login) {
  if (err.name === "NotAllowedError" || err.name === "AbortError") {
    return "Passkey prompt cancelled or timed out."
  }
  if (err.status === 429) return "Too many attempts. Please try again later."
  if (login) return "Could not sign in with this passkey. Try another sign-in method."
  if (err.status === 401 || err.status === 403) {
    return "Access denied. Check your password and sign-in permissions."
  }
  return "Could not complete the passkey request. Refresh the page and try again."
}

export function passkeyHistory(added, lastUsed, timeZone) {
  const display = iso => formatUserTime(iso, {timeZone})?.text || iso
  const used = lastUsed ? "Last used " + display(lastUsed) : "Not used yet"
  return `Added ${display(added)} · ${used}`
}

function updateHistory(root) {
  for (const node of root.querySelectorAll("[data-list] [data-used]")) {
    const {added, lastUsed} = node.dataset
    node.textContent = passkeyHistory(added, lastUsed, root.dataset.timezone)
  }
}

function renderList(root, passkeys) {
  const list = root.querySelector("[data-list]")
  const template = root.querySelector("template")
  const rows = passkeys.map(key => {
    const row = template.content.firstElementChild.cloneNode(true)
    const form = row.querySelector("form")
    form.dataset.id = key.id
    form.elements.namedItem("label").value = key.label
    const history = row.querySelector("[data-used]")
    history.dataset.added = key.inserted_at
    if (key.last_used_at) history.dataset.lastUsed = key.last_used_at
    return row
  })
  list.replaceChildren(...rows)
  updateHistory(root)
}

async function loadProfile(root, url, signal) {
  const {eligible, origin, passkeys} = await request(url, "GET", undefined, signal)
  const supported = available(origin, true)
  renderList(root, passkeys)
  root.querySelector("[data-enroll]").hidden = !eligible || !supported
  root.querySelector("[data-unsupported]").hidden = !eligible || supported
  root.hidden = !eligible && passkeys.length === 0
}

function policyState(root, {enabled, origin}) {
  const toggle = root.querySelector("[data-policy]")
  toggle.checked = enabled
  toggle.disabled = !enabled && !origin
  root.querySelector("[data-origin-info]").textContent = origin
    ? "Passkeys use " + origin
    : "Configure an HTTPS domain to enable passkeys."
}

export default {
  mounted() {
    const root = this.el
    const {mode, url, origin} = root.dataset
    this.controller = new AbortController()
    const {signal} = this.controller
    const status = root.querySelector("[data-status]")
    let busy = false

    const run = async (operation) => {
      if (busy || signal.aborted) return
      busy = true
      status.textContent = ""
      root.setAttribute("aria-busy", "true")
      root.querySelectorAll("button").forEach(button => { button.disabled = true })
      try {
        const notice = await operation()
        status.textContent = notice || ""
      } catch (err) {
        if (!signal.aborted) {
          root.hidden = false
          status.textContent = failure(err, mode === "login")
        }
      } finally {
        busy = false
        root.removeAttribute("aria-busy")
        root.querySelectorAll("button").forEach(button => { button.disabled = false })
      }
    }

    if (mode === "login" && available(origin, false)) {
      root.hidden = false
      root.querySelector("[data-login]").addEventListener("click", () => run(async () => {
        const result = await ceremony(url, null, signal)
        const target = localDestination(result.redirect_to, origin)
        if (!target) throw new Error("Invalid destination")
        if (!signal.aborted) window.location.assign(target)
      }), {signal})
    } else if (mode === "policy") {
      const toggle = root.querySelector("[data-policy]")
      run(async () => policyState(root, await request(url, "GET", undefined, signal)))
      toggle.addEventListener("change", () => run(async () => {
        const enabled = toggle.checked
        toggle.disabled = true
        toggle.checked = !enabled
        try {
          policyState(root, await request(url, "PUT", {enabled}, signal))
          return "Passkey policy saved."
        } catch (error) {
          toggle.disabled = false
          throw error
        }
      }), {signal})
    } else if (mode === "clear") {
      root.querySelector("[data-clear]").addEventListener("click", () => {
        if (!window.confirm("Remove every passkey for this user? This cannot be undone.")) return
        run(async () => {
          await request(url, "DELETE", undefined, signal)
          return "Removed all passkeys for this user."
        })
      }, {signal})
    } else if (mode === "profile") {
      profileActions(root, url, signal, run)
    }
  },

  updated() {
    if (this.el.dataset.mode === "profile") updateHistory(this.el)
  },

  destroyed() {
    this.controller.abort()
  },
}

function profileActions(root, url, signal, run) {
  const reload = () => loadProfile(root, url, signal)
  const item = form => url + "/" + encodeURIComponent(form.dataset.id)
  run(reload)
  root.addEventListener("submit", event => {
    event.preventDefault()
    const form = event.target
    const label = form.elements.namedItem("label").value.trim()
    run(async () => {
      if (form.matches("[data-enroll]")) {
        const input = form.elements.namedItem("password")
        const password = input.value
        input.value = ""
        await ceremony(url + "/registration/options", {password, label}, signal)
        form.reset()
        await reload()
        return "Passkey added."
      }
      await request(item(form), "PATCH", {label}, signal)
      await reload()
      return "Passkey renamed."
    })
  }, {signal})

  root.addEventListener("click", event => {
    const button = event.target.closest("[data-remove]")
    if (!button || !window.confirm("Remove this passkey on all synced devices?")) return
    run(async () => {
      await request(item(button.form), "DELETE", undefined, signal)
      await reload()
      return "Passkey removed."
    })
  }, {signal})
}

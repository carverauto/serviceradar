// Minimal DOM stand-in for harness camera tests: elements that record their
// children and click listeners. Canvases have no 2D context, so nothing draws.
// Not a test file: node --test only runs tests/*.test.mjs.

export function fakeElement(tagName = "div") {
  const element = {
    tagName,
    style: {},
    children: [],
    parent: null,
    listeners: {},
    textContent: "",
    disabled: false,
    appendChild(child) {
      child.parent = element
      element.children.push(child)
      return child
    },
    remove() {
      if (!element.parent) return
      element.parent.children = element.parent.children.filter((child) => child !== element)
      element.parent = null
    },
    addEventListener(type, listener) {
      element.listeners[type] = listener
    },
    click() {
      if (!element.disabled) element.listeners.click?.()
    },
    getContext: () => null,
  }
  return element
}

export function fakeDocument() {
  return {createElement: (tagName) => fakeElement(tagName)}
}

// Every element under `root` (inclusive) whose tag matches.
export function descendants(root, tagName) {
  const found = root.tagName === tagName ? [root] : []
  for (const child of root.children) found.push(...descendants(child, tagName))
  return found
}

export const settle = () => new Promise((resolve) => setTimeout(resolve, 0))

// The parts of the DOM that the dashboard camera tests need.

function fakeElement(tagName) {
  const element = {
    tagName,
    style: {},
    children: [],
    listeners: {},
    parent: null,
    appendChild(child) {
      child.parent = element
      element.children.push(child)
    },
    addEventListener(type, listener) {
      element.listeners[type] = listener
    },
    remove() {
      if (element.parent) element.parent.children = element.parent.children.filter((child) => child !== element)
      element.parent = null
    },
  }
  return element
}

export function fakeDocument() {
  return {createElement: (tagName) => fakeElement(tagName)}
}

export function fakeContainerElement() {
  return {
    children: [],
    appendChild(child) {
      child.parent = this
      this.children.push(child)
    },
  }
}

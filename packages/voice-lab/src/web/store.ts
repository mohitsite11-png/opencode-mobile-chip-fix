import { useSyncExternalStore } from "react"

/** A tiny observable store: `set` replaces fields, React reads with `useStore`. */
export class Store<T extends object> {
  private listeners = new Set<() => void>()
  constructor(public state: T) {}
  get = () => this.state
  set(patch: Partial<T> | ((state: T) => Partial<T>)) {
    const next = typeof patch === "function" ? patch(this.state) : patch
    this.state = { ...this.state, ...next }
    for (const l of this.listeners) l()
  }
  subscribe = (listener: () => void) => {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }
}

export function useStore<T extends object>(store: Store<T>): T {
  return useSyncExternalStore(store.subscribe, store.get)
}

/** Coalesces bursts (wire events, audio levels) into one update per frame. */
export function frameBatcher(flush: () => void) {
  let queued = false
  return () => {
    if (queued) return
    queued = true
    requestAnimationFrame(() => {
      queued = false
      flush()
    })
  }
}

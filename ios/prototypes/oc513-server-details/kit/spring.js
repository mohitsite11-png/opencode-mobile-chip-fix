// ios-kit spring.js: SwiftUI-compatible springs for prototypes.
//
// Configs match SwiftUI's parameterisation: `response` is the period of the
// undamped oscillation in seconds and `dampingFraction` is ζ (1 = critically
// damped). The presets follow Apple's definitions:
//   .spring()                    response 0.5,  ζ 0.825
//   .smooth(duration, bounce)    ζ = 1 − bounce (bounce 0 by default)
//   .snappy(duration, bounce)    bounce 0.15 by default
//   .bouncy(duration, bounce)    bounce 0.3 by default
//   .interactiveSpring()         response 0.15, ζ 0.86
// For a negative bounce, ζ = 1 / (1 + bounce).
//
// Values are stepped analytically from their current position and velocity,
// so retargeting mid-flight carries velocity and never jumps.

export const springs = {
  spring: (response = 0.5, dampingFraction = 0.825) => ({ response, dampingFraction }),
  smooth: (duration = 0.5, extraBounce = 0) => fromBounce(duration, extraBounce),
  snappy: (duration = 0.5, extraBounce = 0) => fromBounce(duration, 0.15 + extraBounce),
  bouncy: (duration = 0.5, extraBounce = 0) => fromBounce(duration, 0.3 + extraBounce),
  interactive: (response = 0.15, dampingFraction = 0.86) => ({ response, dampingFraction }),
}

export function fromBounce(duration, bounce) {
  return { response: duration, dampingFraction: bounce >= 0 ? 1 - bounce : 1 / (1 + bounce) }
}

/**
 * Advances a damped harmonic oscillator by `t` seconds.
 * x0 is the displacement from the target, v0 the velocity. Returns [x, v].
 */
export function solve(x0, v0, t, { response, dampingFraction: z }) {
  const w = (2 * Math.PI) / Math.max(1e-4, response)
  if (z < 1) {
    const wd = w * Math.sqrt(1 - z * z)
    const e = Math.exp(-z * w * t)
    const c = Math.cos(wd * t), s = Math.sin(wd * t)
    const b = (v0 + z * w * x0) / wd
    const x = e * (x0 * c + b * s)
    const v = e * ((-z * w) * (x0 * c + b * s) + (-x0 * wd * s + b * wd * c))
    return [x, v]
  }
  if (z === 1) {
    const e = Math.exp(-w * t)
    const b = v0 + w * x0
    return [e * (x0 + b * t), e * (b - w * (x0 + b * t))]
  }
  const r = Math.sqrt(z * z - 1)
  const r1 = -w * (z - r), r2 = -w * (z + r)
  const c1 = (v0 - r2 * x0) / (r1 - r2), c2 = x0 - c1
  const e1 = Math.exp(r1 * t), e2 = Math.exp(r2 * t)
  return [c1 * e1 + c2 * e2, c1 * r1 * e1 + c2 * r2 * e2]
}

/** One animated number. */
export class SpringValue {
  constructor(value = 0, { config = springs.smooth(), precision = 0.005 } = {}) {
    this.value = value
    this.target = value
    this.velocity = 0
    this.config = config
    this.precision = precision
  }
  /** Retarget, keeping the current value and velocity. `immediate` jumps. */
  to(target, config, immediate = false) {
    if (config) this.config = config
    this.target = target
    if (immediate) { this.value = target; this.velocity = 0 }
    return this
  }
  set(value) { this.value = this.target = value; this.velocity = 0; return this }
  get settled() { return Math.abs(this.value - this.target) < this.precision && Math.abs(this.velocity) < this.precision * 10 }
  step(dt) {
    if (this.settled) { this.value = this.target; this.velocity = 0; return false }
    const [x, v] = solve(this.value - this.target, this.velocity, dt, this.config)
    this.value = this.target + x
    this.velocity = v
    return true
  }
}

/**
 * A named set of springs, e.g. { x, y, scale, opacity }.
 * `to({ x: 10, opacity: 1 }, config)` retargets only the keys given.
 */
export class SpringSet {
  constructor(initial = {}, { precision = {} } = {}) {
    this.v = {}
    for (const [k, val] of Object.entries(initial)) this.v[k] = new SpringValue(val, { precision: precision[k] ?? defaultPrecision(k) })
  }
  to(targets, config, immediate = false) {
    for (const [k, t] of Object.entries(targets)) {
      if (t == null) continue
      if (!this.v[k]) this.v[k] = new SpringValue(t, { precision: defaultPrecision(k) })
      const c = typeof config === 'function' ? config(k) : config
      this.v[k].to(t, c, immediate)
    }
    return this
  }
  set(values) { for (const [k, t] of Object.entries(values)) (this.v[k] ||= new SpringValue(t)).set(t); return this }
  step(dt) {
    let moving = false
    for (const s of Object.values(this.v)) moving = s.step(dt) || moving
    return moving
  }
  get(k) { return this.v[k]?.value ?? 0 }
  target(k) { return this.v[k]?.target ?? 0 }
  get settled() { return Object.values(this.v).every((s) => s.settled) }
}

const defaultPrecision = (k) => (/^(x|y|w|h|left|right|top|bottom|inset)/i.test(k) ? 0.02 : 0.002)

// ───────── one shared frame clock ─────────
const subscribers = new Set()
let raf = 0, last = 0
/** The timestamp (s) of the frame the springs last stepped to; tests label samples with it. */
export const clock = { t: 0 }
function frame(now) {
  const dt = last ? Math.min(1 / 30, (now - last) / 1000) : 1 / 60
  last = now
  clock.t = now / 1000
  for (const fn of [...subscribers]) { if (fn(dt, now / 1000) === false) subscribers.delete(fn) }
  raf = subscribers.size ? requestAnimationFrame(frame) : 0
  if (!raf) last = 0
}
/** Calls `fn(dt, seconds)` every animation frame until it returns false or the returned stop() is called. */
export function onFrame(fn) {
  subscribers.add(fn)
  if (!raf) raf = requestAnimationFrame(frame)
  return () => subscribers.delete(fn)
}

/**
 * One-shot spring animation of several numbers, e.g. a send flight:
 * animate({ from: { x: 40, y: 80, s: .3, o: 0 }, to: { x: 0, y: 0, s: 1, o: 1 }, config, onUpdate }).
 * Returns a handle with `retarget(to)` and `stop()`.
 */
export function animate({ from, to, config = springs.smooth(), onUpdate, onDone }) {
  const set = new SpringSet(from)
  set.to(to, config)
  let stopped = false
  const stop = onFrame((dt) => {
    if (stopped) return false
    const moving = set.step(dt)
    onUpdate?.(Object.fromEntries(Object.keys(set.v).map((k) => [k, set.get(k)])))
    if (!moving) { onDone?.(); return false }
  })
  return { set, retarget: (t, c) => set.to(t, c || config), stop: () => { stopped = true; stop() } }
}

export default { springs, fromBounce, solve, SpringValue, SpringSet, onFrame, animate, clock }

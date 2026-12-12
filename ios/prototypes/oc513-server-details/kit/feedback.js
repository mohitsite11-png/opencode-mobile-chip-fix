// Shared Feedback & Annotation Module for Problems (Prototypes, Image Options, and Before/After Video Reviews).
// Combines:
//   - Liquid Glass chrome (`gpu-gallery/web/core/glass.ts`)
//   - 480 Hz fixed-substep spring physics (`gpu-gallery/web/core/motion.ts`)
//   - 120 Hz WebGPU / high-DPI LED dot-matrix voice oscilloscope (`DotScope`)
//   - Scrawl's 4-layer optical diode laser beam + `perfect-freehand` pressure ink + numbered target pins
//   - Multi-timestamp video keyframe grouping (`clientMarks`, `sameFrame`)

import { LASER_MS, paint as paintFreehand } from './board-link.js'

export { LASER_MS }
export const SCALE = 10000

// ───────── 480 Hz Fixed-Substep Spring (from @kit/gpu-canvas motion.ts) ─────────
export class Spring {
  constructor(x = 0, omega = 22, zeta = 0.88) {
    this.x = x
    this.target = x
    this.v = 0
    this.omega = omega
    this.zeta = zeta
  }
  set(target) { this.target = target; return this }
  snap(x) { this.x = this.target = x; this.v = 0; return this }
  step(dt) {
    if (this.x === this.target && this.v === 0) return this.x
    const h = 1 / 480
    const clamped = Math.min(0.1, Math.max(0, dt))
    for (let t = 0; t < clamped; t += h) {
      const k = Math.min(h, clamped - t)
      const a = -this.omega * this.omega * (this.x - this.target) - 2 * this.zeta * this.omega * this.v
      this.v += a * k
      this.x += this.v * k
    }
    if (this.resting) { this.x = this.target; this.v = 0 }
    return this.x
  }
  get resting() { return Math.abs(this.x - this.target) < 0.005 && Math.abs(this.v) < 0.02 }
}

// ───────── Multi-timestamp video frame grouping ─────────
export const sameFrame = (a, b) =>
  ((a.vt == null && b.vt == null) || (a.vt != null && b.vt != null && Math.abs(a.vt - b.vt) <= 0.05)) &&
  (a.view ?? '') === (b.view ?? '') &&
  ((a.wipe == null && b.wipe == null) || (a.wipe != null && b.wipe != null && Math.abs(a.wipe - b.wipe) <= 0.02))

export function clientMarks(strokes) {
  const groups = []
  strokes.forEach((s, i) => {
    if (s.laser) return
    const g = groups.at(-1)
    const prev = g && strokes[g.at(-1)]
    if (g && prev && !prev.pin && !s.pin && (prev.option ?? '') === (s.option ?? '') && sameFrame(prev, s) && s.t0 - prev.t1 <= 1200 && g.length < 6) g.push(i)
    else groups.push([i])
  })
  return groups.map((g) => {
    const first = strokes[g[0]]
    return {
      strokes: g,
      option: first.option,
      vt: first.vt,
      view: first.view,
      wipe: first.wipe,
      pin: first.pin,
      t0: first.t0,
      t1: Math.max(...g.map((i) => strokes[i].t1)),
    }
  })
}

// ───────── Scrawl 4-layer Optical Diode Laser + Freehand Ink Renderer ─────────
const lerpPt = (a, b, t) => [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t]
const distPt = (a, b) => Math.hypot(a[0] - b[0], a[1] - b[1])

function sliceLaserWindow(pts, t0, nowMs, tailMs, toScreen) {
  if (!pts.length || tailMs <= 0) return []
  const cutoff = nowMs - tailMs
  const out = []
  for (let i = 0; i < pts.length; i += 3) {
    const nx = pts[i] / SCALE, ny = pts[i + 1] / SCALE, t = (t0 ?? 0) + pts[i + 2]
    if (t > nowMs + 50) break
    if (t < cutoff) {
      if (i + 5 < pts.length) {
        const nx1 = pts[i + 3] / SCALE, ny1 = pts[i + 4] / SCALE, t1 = (t0 ?? 0) + pts[i + 5]
        if (t1 >= cutoff && t1 > t) {
          const frac = Math.min(1, Math.max(0, (cutoff - t) / (t1 - t)))
          out.push([lerpPt(toScreen(nx, ny), toScreen(nx1, ny1), frac), 0])
        }
      }
      continue
    }
    const life = Math.min(1, Math.max(0, 1 - (nowMs - t) / tailMs))
    out.push([toScreen(nx, ny), life])
  }
  return out
}

function smoothLaserPoints(points) {
  if (points.length <= 1) return points.slice()
  const alpha = 0.47
  const filtered = [points[0]]
  for (let i = 1; i < points.length; i++) {
    const [pt, life] = points[i]
    const prev = filtered[filtered.length - 1][0]
    const nextPt = lerpPt(prev, pt, alpha)
    if (distPt(prev, nextPt) >= 0.4) filtered.push([nextPt, life])
  }
  const last = points[points.length - 1]
  const prev = filtered[filtered.length - 1][0]
  if (distPt(prev, last[0]) >= 0.4) {
    filtered.push([lerpPt(prev, last[0], 0.65), last[1]])
    filtered.push(last)
  } else filtered[filtered.length - 1] = last
  if (filtered.length < 2) return filtered

  const curve = []
  if (filtered.length === 2) {
    const [a, la] = filtered[0], [b, lb] = filtered[1]
    const steps = Math.min(16, Math.max(2, Math.ceil(distPt(a, b) / 2.5)))
    for (let s = 0; s <= steps; s++) {
      const t = s / steps
      curve.push([lerpPt(a, b, t), la + (lb - la) * t])
    }
  } else {
    const [first, second] = filtered
    const m0 = [lerpPt(first[0], second[0], 0.5), (first[1] + second[1]) * 0.5]
    const startSteps = Math.min(8, Math.max(2, Math.ceil(distPt(first[0], m0[0]) / 2.5)))
    for (let s = 0; s < startSteps; s++) {
      const t = s / startSteps
      curve.push([lerpPt(first[0], m0[0], t), first[1] + (m0[1] - first[1]) * t])
    }
    for (let i = 1; i < filtered.length - 1; i++) {
      const p0 = filtered[i - 1], ctrl = filtered[i], p1 = filtered[i + 1]
      const a = [lerpPt(p0[0], ctrl[0], 0.5), (p0[1] + ctrl[1]) * 0.5]
      const b = i + 1 === filtered.length - 1 ? p1 : [lerpPt(ctrl[0], p1[0], 0.5), (ctrl[1] + p1[1]) * 0.5]
      const span = distPt(a[0], ctrl[0]) + distPt(ctrl[0], b[0])
      const steps = Math.min(14, Math.max(3, Math.ceil(span / 2.2)))
      for (let s = 0; s < steps; s++) {
        const u = s / steps, inv = 1 - u
        curve.push([
          [inv * inv * a[0][0] + 2 * inv * u * ctrl[0][0] + u * u * b[0][0], inv * inv * a[0][1] + 2 * inv * u * ctrl[0][1] + u * u * b[0][1]],
          inv * inv * a[1] + 2 * inv * u * ctrl[1] + u * u * b[1],
        ])
      }
    }
    curve.push(filtered[filtered.length - 1])
  }

  const lengths = [0]
  let total = 0
  for (let i = 1; i < curve.length; i++) {
    total += distPt(curve[i - 1][0], curve[i][0])
    lengths.push(total)
  }
  const taperDist = Math.min(140, Math.max(16, total))
  for (let i = 0; i < curve.length; i++) {
    const u = Math.min(1, Math.max(0, lengths[i] / taperDist))
    const arcTaper = u * (2 - u)
    const life = Math.min(1, Math.max(0, curve[i][1]))
    const timeTaper = life * life * (3 - 2 * life)
    curve[i][1] = Math.min(1, Math.max(0, arcTaper * timeTaper))
  }
  return curve
}

function drawOpticalLaser(ctx, stroke, r, vis, until) {
  const ox = r.left - vis.left, oy = r.top - vis.top
  const raw = sliceLaserWindow(stroke.pts, stroke.t0 ?? 0, until, LASER_MS, (nx, ny) => [ox + nx * r.width, oy + ny * r.height])
  if (!raw.length) return
  const pts = smoothLaserPoints(raw)
  const layers = [
    [7.5, 0.10, 1.1, 'rgb(255, 22, 38)'],
    [4.2, 0.25, 1.2, 'rgb(255, 36, 48)'],
    [2.1, 0.82, 1.3, 'rgb(255, 59, 48)'],
    [0.95, 0.95, 1.5, 'rgb(255, 245, 245)'],
  ]
  ctx.save()
  ctx.lineCap = 'round'
  ctx.lineJoin = 'round'
  for (const [radius, alpha, power, color] of layers) {
    ctx.strokeStyle = color
    ctx.fillStyle = color
    if (pts.length === 1) {
      ctx.globalAlpha = alpha * Math.pow(pts[0][1], power)
      ctx.beginPath()
      ctx.arc(pts[0][0][0], pts[0][0][1], radius, 0, Math.PI * 2)
      ctx.fill()
      continue
    }
    for (let i = 1; i < pts.length; i++) {
      const [a, fa] = pts[i - 1], [b, fb] = pts[i]
      const life = (fa + fb) * 0.5
      if (life <= 0.01) continue
      ctx.globalAlpha = alpha * Math.pow(life, power)
      ctx.lineWidth = Math.max(0.5, radius * 2 * Math.pow(life, 0.7))
      ctx.beginPath()
      ctx.moveTo(a[0], a[1])
      ctx.lineTo(b[0], b[1])
      ctx.stroke()
    }
  }
  const [tip, tipAge] = pts[pts.length - 1]
  if (tipAge > 0.2) {
    for (const [rad, a, col] of [
      [9.5, 0.14 * tipAge, 'rgb(255, 20, 36)'],
      [5.5, 0.34 * tipAge, 'rgb(255, 36, 48)'],
      [3.0, 0.88 * tipAge, 'rgb(255, 59, 48)'],
      [1.5, tipAge, '#ffffff'],
    ]) {
      ctx.globalAlpha = a
      ctx.fillStyle = col
      ctx.beginPath()
      ctx.arc(tip[0], tip[1], rad, 0, Math.PI * 2)
      ctx.fill()
    }
  }
  ctx.restore()
}

/**
 * Paints ink strokes, numbered pins, and Scrawl's 4-layer optical diode laser onto `canvas`.
 */
export function paintStage(canvas, strokes, r, vis = r, until = Infinity) {
  const nonLaser = strokes.filter((s) => !s.laser)
  const lasers = strokes.filter((s) => s.laser)
  paintFreehand(canvas, nonLaser, r, vis, until)
  if (lasers.length) {
    const dpr = devicePixelRatio || 1
    const ctx = canvas.getContext('2d')
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
    for (const s of lasers) drawOpticalLaser(ctx, s, r, vis, until)
    ctx.globalAlpha = 1
  }
}

// ───────── Live WebGPU / High-DPI LED Dot-Matrix Voice Scope ─────────
let dotScopeModPromise = null
function loadDotScope() {
  return (dotScopeModPromise ||= import('../orb/ios-kit/dot-scope/index.js').catch(() => null))
}

/**
 * Mounts a live LED dot-matrix oscilloscope into `canvas` inside the Liquid Glass recording bar.
 * Uses the WebGPU `DotScope` shader when available, with a crisp high-DPI Canvas2D LED matrix fallback.
 */
export function mountVoiceScope(canvas, { width = 96, height = 24, dark = true } = {}) {
  let stopped = false
  let scope = null
  let raf = 0
  let t0 = performance.now() / 1000
  let customLevel = null

  // High-DPI LED dot-matrix fallback when WebGPU is unavailable.
  const startFallback = () => {
    const tick = (now) => {
      if (stopped || scope) return
      const t = now / 1000 - t0
      const dpr = devicePixelRatio || 1
      const pw = Math.round(width * dpr), ph = Math.round(height * dpr)
      if (canvas.width !== pw || canvas.height !== ph) {
        canvas.width = pw
        canvas.height = ph
        canvas.style.width = `${width}px`
        canvas.style.height = `${height}px`
      }
      const ctx = canvas.getContext('2d')
      if (ctx) {
        ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
        ctx.clearRect(0, 0, width, height)
        const cols = 19, rows = 5
        const pitchX = (width - 8) / cols, pitchY = (height - 4) / rows
        const lvl = customLevel ? customLevel(t) : Math.min(1, Math.max(0.15, 0.45 + 0.4 * Math.sin(t * 7.1) * Math.cos(t * 3.3)))
        for (let cx = 0; cx < cols; cx++) {
          const u = cx / (cols - 1)
          const env = Math.sin(u * Math.PI)
          const wave = 0.5 + 0.5 * Math.sin(t * 9.5 - cx * 0.55) * Math.cos(t * 4.2 + cx * 0.3)
          const colEnergy = env * (0.2 + 0.8 * lvl * wave)
          for (let cy = 0; cy < rows; cy++) {
            const distY = Math.abs(cy - (rows - 1) / 2) / ((rows - 1) / 2)
            const lit = Math.max(0, colEnergy - distY * 0.55)
            const alpha = 0.14 + 0.84 * Math.min(1, lit * 1.5)
            const r = 1.05 + 0.55 * Math.min(1, lit)
            ctx.fillStyle = lit > 0.35 ? `rgba(255, 92, 77, ${alpha.toFixed(2)})` : dark ? `rgba(255, 255, 255, ${alpha.toFixed(2)})` : `rgba(20, 20, 24, ${alpha.toFixed(2)})`
            ctx.beginPath()
            ctx.arc(4 + (cx + 0.5) * pitchX, 2 + (cy + 0.5) * pitchY, r, 0, Math.PI * 2)
            ctx.fill()
          }
        }
      }
      raf = requestAnimationFrame(tick)
    }
    raf = requestAnimationFrame(tick)
  }

  if (navigator.gpu) {
    loadDotScope().then((mod) => {
      if (stopped) return
      if (mod?.DotScope) {
        scope = new mod.DotScope(canvas, { width, height, insets: [6, 6], fade: 10, dark })
        scope.level = (t) => (customLevel ? customLevel(t) : mod.levels.speech()(t))
        scope.start()
      } else {
        startFallback()
      }
    })
  } else {
    startFallback()
  }

  return {
    setLevel(fnOrNum) {
      customLevel = typeof fnOrNum === 'function' ? fnOrNum : () => fnOrNum
      if (scope) scope.level = customLevel
    },
    stop() {
      stopped = true
      cancelAnimationFrame(raf)
      scope?.stop()
    },
  }
}

// ───────── Liquid Glass CSS (from @kit/gpu-canvas glass.ts) ─────────
let glassMounted = false
export function mountFeedbackGlass() {
  if (glassMounted || typeof document === 'undefined') return
  glassMounted = true
  const style = document.createElement('style')
  style.id = 'fb-glass-styles'
  style.textContent = `
    :where(.fb-glass) {
      position: relative;
    }
    .fb-glass {
      background: linear-gradient(180deg, rgba(38, 38, 42, .82), rgba(22, 22, 26, .88) 58%, rgba(28, 28, 32, .86));
      backdrop-filter: blur(18px) saturate(1.9) brightness(1.06);
      -webkit-backdrop-filter: blur(18px) saturate(1.9) brightness(1.06);
      box-shadow:
        inset 0 .5px 0 rgba(255, 255, 255, .32),
        inset 0 -.5px 0 rgba(255, 255, 255, .08),
        inset 0 0 16px rgba(255, 255, 255, .04),
        0 12px 32px rgba(0, 0, 0, .42),
        0 2px 6px rgba(0, 0, 0, .28);
      isolation: isolate;
    }
    html[data-theme="light"] .fb-glass {
      background: linear-gradient(180deg, rgba(255, 255, 255, .86), rgba(244, 244, 248, .88) 58%, rgba(250, 250, 252, .86));
      box-shadow:
        inset 0 .5px 0 rgba(255, 255, 255, .9),
        inset 0 -.5px 0 rgba(0, 0, 0, .06),
        0 10px 28px rgba(0, 0, 0, .14),
        0 1px 3px rgba(0, 0, 0, .08);
    }
    .fb-glass::before {
      content: "";
      position: absolute;
      inset: 0;
      border-radius: inherit;
      padding: 1px;
      pointer-events: none;
      z-index: -1;
      background: linear-gradient(135deg, rgba(255, 255, 255, .45), rgba(255, 255, 255, .06) 32%, rgba(255, 255, 255, 0) 58%, rgba(255, 255, 255, .18));
      -webkit-mask: linear-gradient(#000 0 0) content-box, linear-gradient(#000 0 0);
      -webkit-mask-composite: xor;
      mask: linear-gradient(#000 0 0) content-box exclude, linear-gradient(#000 0 0);
    }
    .fb-scope {
      display: block;
      width: 92px;
      height: 22px;
      border-radius: 7px;
      flex: none;
    }
  `
  document.head.append(style)
}

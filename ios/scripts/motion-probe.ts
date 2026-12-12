#!/usr/bin/env bun
// On-device MotionProbe captures (OpenCode/Diagnostics/MotionProbe.swift) in the
// tune page's Review Player.
//
//   bun scripts/motion-probe.ts serve [--port 4890]        # a player-only tune server, no phone listener
//   bun scripts/motion-probe.ts pull [--device <udid>] [--out <dir>]   # copy Documents/motion-probe.jsonl off a phone
//   bun scripts/motion-probe.ts import <motion-probe.jsonl> [--server http://127.0.0.1:4890] [--label phone] [--who "Kit’s iPhone"] [--json]
//
// `import` turns each run of bursts from one source (taps within 20 s) into a
// MotionCaptureWire-shaped capture: one frame per display frame with the glass,
// tint and label boxes cropped to the control, and key moments (any box stepping
// more than 4 pt in a frame, the tint or a label changing, a layer added or
// dropped) as the capture's jumps, which the player marks on its timeline.
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { tmpdir } from 'node:os'

const repoRoot = join(dirname(new URL(import.meta.url).pathname), '..')
const args = process.argv.slice(2)
const flag = (name: string) => {
  const i = args.indexOf('--' + name)
  return i >= 0 ? args[i + 1] : undefined
}
const has = (name: string) => args.includes('--' + name)

type Layer = { n: string; k: string; f: [number, number, number, number]; o: number; a: number; x?: string; c?: string; fs?: number }
type Line =
  | { type: 'burst'; burst: number; t: number; wall?: number; scale?: number; source: string; event: string; device: string; model: string }
  | { type: 'frame'; burst: number; t: number; vt?: number; scale?: number; vsync?: number; target?: number; src: string; layers: Layer[] }
type Box = { id: string; kind: string; x: number; y: number; w: number; h: number; alpha: number; text?: string; color?: string; fs?: number }
type KeyMoment = { id: string; frame: number; kind: string; detail: string; rows: string[]; magnitude: number }

export const STEP_LIMIT = 4

const glassy = /Glass|Backdrop|SDF|Portal|VisualEffect|Material/i

function shortKind(k: string) {
  return k.split('/').map((part) => part.replace(/^_+/, '').replace(/^(CA|UI|SwiftUI\.)/, '')).join('/')
}

/** Boxes for one source's layers: roles named by the source keep their names. */
function boxesFor(src: string, layers: Layer[]): Box[] {
  const boxes: Box[] = []
  for (const l of layers) {
    const [x, y, w, h] = l.f
    let id = l.n
    let kind = 'layer'
    if (src.endsWith('.label')) { id = 'swiftui.label'; kind = 'label' }
    else if (l.n === 'anchor') { id = 'swiftui.layout'; kind = 'layout' }
    else if (l.n === 'glass') kind = 'glass'
    else if (l.n === 'tint') kind = 'tint'
    else if (l.n.startsWith('label.')) kind = 'label'
    else if (l.n.startsWith('glass.sub:') || glassy.test(l.k)) { kind = 'glass-layer'; id = l.n.replace('glass.sub:', 'g:') + ' ' + shortKind(l.k) }
    else id = l.n + ' ' + shortKind(l.k)
    const box: Box = { id, kind, x, y, w, h, alpha: l.o }
    if (l.x !== undefined) box.text = l.x
    if (l.c) box.color = l.c
    if (l.fs) box.fs = l.fs
    boxes.push(box)
  }
  // SwiftUI glass has no view: call the widest glass-like layer about as tall
  // as the pill "glass", so both implementations compare on the same box.
  if (src === 'photoPill.swiftui') {
    const layout = boxes.find((b) => b.kind === 'layout')
    const candidates = boxes.filter((b) => b.kind !== 'layout' && b.h >= 36 && b.h <= 56 && (!layout || b.x + b.w > layout.x + 4))
    const pick = candidates.filter((b) => b.kind === 'glass-layer').sort((a, b) => b.w - a.w)[0]
      ?? candidates.sort((a, b) => b.w - a.w)[0]
    if (pick) boxes.push({ ...pick, id: 'glass', kind: 'glass' })
  }
  return boxes
}

export function importProbe(text: string, label = 'phone', who = label) {
  const lines: Line[] = text.split('\n').filter(Boolean).flatMap((l) => {
    try { return [JSON.parse(l)] } catch { return [] }
  })
  const bursts = new Map<number, Extract<Line, { type: 'burst' }>>()
  for (const l of lines) if (l.type === 'burst') bursts.set(l.burst, l)

  // Runs: consecutive bursts of one source, under 20 s apart.
  type Run = { source: string; bursts: number[]; device: string }
  const runs: Run[] = []
  let lastT = -Infinity
  for (const b of [...bursts.values()].sort((a, b) => a.t - b.t || a.burst - b.burst)) {
    const run = runs.at(-1)
    if (run && run.source === b.source && b.t - lastT < 20) run.bursts.push(b.burst)
    else runs.push({ source: b.source, bursts: [b.burst], device: b.device })
    lastT = b.t
  }

  return runs.map((run, runIndex) => {
    const impl = run.source.replace('photoPill.', '')
    const wanted = (src: string) => src === run.source || src.startsWith(run.source + '.')
    // One player frame per sampled instant: a source's label anchor shares the instant.
    const frames: any[] = []
    const events: string[] = []
    for (const id of run.bursts) {
      const burst = bursts.get(id)!
      events.push(burst.event)
      const instants: { t: number; vt?: number; scale?: number; vsync?: number; target?: number; boxes: Box[] }[] = []
      for (const l of lines) {
        if (l.type !== 'frame' || l.burst !== id || !wanted(l.src)) continue
        let instant = instants.find((i) => Math.abs(i.t - l.t) < 0.0005)
        if (!instant) { instant = { t: l.t, vt: l.vt, scale: l.scale, vsync: l.vsync, target: l.target, boxes: [] }; instants.push(instant) }
        instant.boxes.push(...boxesFor(l.src, l.layers))
      }
      instants.sort((a, b) => a.t - b.t)
      instants.forEach((instant, i) => {
        frames.push({
          launch: label, index: frames.length + 1, sequence: frames.length + 1, elapsed: 1,
          periodMs: instant.vsync && instant.target ? +((instant.target - instant.vsync) * 1000).toFixed(2) : 16.67,
          wall: +(instant.t * 1000).toFixed(2), t: instant.t,
          // Virtual (animation) time and the slow-motion scale; epoch seconds
          // when the phone stamped the burst, for syncing a screen recording.
          vt: instant.vt ?? instant.t, scale: instant.scale ?? burst.scale ?? 1,
          epoch: burst.wall !== undefined ? +(burst.wall + (instant.t - burst.t)).toFixed(4) : undefined,
          offset: 0, insetTop: 0, insetBottom: 0, contentHeight: 0, height: 0, cardX: 0, width: 0,
          gesture: false, motions: [burst.event], phase: impl + ' ' + burst.event + (i === 0 ? ' (tap)' : ''),
          reduceMotion: false, session: 'probe', rows: [], events: [], boxes: instant.boxes, burst: id,
        })
      })
    }

    // Crop to the control: the glass, layout and label boxes over the run.
    const key = frames.flatMap((f) => f.boxes.filter((b: Box) => ['glass', 'layout', 'label', 'tint'].includes(b.kind)))
    const pad = 28
    const minX = Math.min(...key.map((b: Box) => b.x)) - pad
    const minY = Math.min(...key.map((b: Box) => b.y)) - pad
    const maxX = Math.max(...key.map((b: Box) => b.x + b.w)) + pad
    const maxY = Math.max(...key.map((b: Box) => b.y + b.h)) + pad
    const cropX = Number.isFinite(minX) ? Math.floor(minX) : 0
    const cropY = Number.isFinite(minY) ? Math.floor(minY) : 0
    const cropW = Number.isFinite(maxX) ? Math.ceil(maxX - cropX) : 440
    const cropH = Number.isFinite(maxY) ? Math.ceil(maxY - cropY) : 956
    for (const f of frames) {
      f.width = cropW
      f.height = cropH
      f.boxes = f.boxes
        .filter((b: Box) => b.x + b.w >= cropX && b.x <= cropX + cropW && b.y + b.h >= cropY && b.y <= cropY + cropH)
        .map((b: Box) => ({ ...b, x: +(b.x - cropX).toFixed(2), y: +(b.y - cropY).toFixed(2), w: +b.w.toFixed(2), h: +b.h.toFixed(2), alpha: +b.alpha.toFixed(3) }))
    }

    const moments = keyMoments(frames)
    const stamp = new Date().toISOString().replace(/[-:]/g, '').slice(0, 15)
    const id = `probe-${label}-${impl}-${stamp}-${runIndex + 1}`
    return {
      capture: {
        id,
        scenarioID: 'motion-probe:' + run.source,
        title: `Photo pill · ${impl === 'uikit' ? 'UIKit' : 'SwiftUI'} · ${who} · ${events.join(', ')}`,
        playground: 'probe',
        seed: 0,
        appBuild: '?',
        device: run.device,
        timeScale: Math.min(1, ...frames.map((f) => f.scale ?? 1)),
        values: {},
        frames,
        jumps: moments,
        crop: { x: cropX, y: cropY, w: cropW, h: cropH },
      },
      summary: summarize(frames, moments),
    }
  })
}

/** Key moments: any box stepping more than 4 pt between two display frames
 *  of one burst, a tint or label change, a layer added or dropped, a tap. */
export function keyMoments(frames: any[]): KeyMoment[] {
  const out: KeyMoment[] = []
  const add = (frame: number, kind: string, detail: string, rows: string[], magnitude = 0) => {
    const same = out.find((m) => m.frame === frame && m.kind === kind)
    if (same) {
      same.detail += '; ' + detail
      same.rows.push(...rows.filter((r) => !same.rows.includes(r)))
      same.magnitude = Math.max(same.magnitude, magnitude)
    } else out.push({ id: `key-f${frame}-${kind}`, frame, kind, detail, rows, magnitude })
  }
  for (let i = 0; i < frames.length; i++) {
    const f = frames[i]
    const prev = frames[i - 1]
    if (!prev || prev.burst !== f.burst) {
      add(f.index, 'tap', f.motions[0], [])
      continue
    }
    const before = new Map<string, Box>(prev.boxes.map((b: Box) => [b.id, b]))
    const now = new Map<string, Box>(f.boxes.map((b: Box) => [b.id, b]))
    for (const b of f.boxes as Box[]) {
      const p = before.get(b.id)
      if (!p) {
        if (b.kind !== 'layer') add(f.index, 'layer-added', b.id, [b.id])
        continue
      }
      // In slow motion a display frame covers less animation: scale the step
      // back to what one 1× frame would show.
      const k = 1 / Math.max(f.scale ?? 1, 0.05)
      const steps = { 'Δw': (b.w - p.w) * k, 'Δx': (b.x - p.x) * k, 'Δh': (b.h - p.h) * k, 'Δy': (b.y - p.y) * k }
      const [axis, value] = Object.entries(steps).sort((a, c) => Math.abs(c[1]) - Math.abs(a[1]))[0]
      if (Math.abs(value) > STEP_LIMIT) add(f.index, 'step', `${b.id} ${axis} ${value > 0 ? '+' : ''}${value.toFixed(1)} pt`, [b.id], Math.abs(value))
      const dAlpha = b.alpha - p.alpha
      if (b.kind === 'tint' && (Math.abs(dAlpha) >= 0.2 || (p.alpha < 0.5) !== (b.alpha < 0.5)))
        add(f.index, 'tint', `${b.id} α ${p.alpha.toFixed(2)}→${b.alpha.toFixed(2)}`, [b.id], Math.abs(dAlpha))
      if (b.kind === 'label' && (p.alpha < 0.5) !== (b.alpha < 0.5))
        add(f.index, 'label', `${b.id} α ${p.alpha.toFixed(2)}→${b.alpha.toFixed(2)}`, [b.id], Math.abs(dAlpha))
    }
    for (const p of prev.boxes as Box[]) {
      if (!now.has(p.id) && p.kind !== 'layer') add(f.index, 'layer-removed', p.id, [p.id])
    }
  }
  return out
}

function summarize(frames: any[], moments: KeyMoment[]) {
  let maxWidthStep = 0
  let maxWidthFrame = 0
  let maxTrailingStep = 0
  const perBurst: Record<string, { from: number; to: number; frames: number; maxStep: number }> = {}
  for (let i = 1; i < frames.length; i++) {
    const f = frames[i]
    const p = frames[i - 1]
    if (p.burst !== f.burst) continue
    const g = f.boxes.find((b: Box) => b.id === 'glass')
    const pg = p.boxes.find((b: Box) => b.id === 'glass')
    if (!g || !pg) continue
    const k = 1 / Math.max(f.scale ?? 1, 0.05)
    const dw = Math.abs(g.w - pg.w) * k
    const dTrailing = Math.abs(g.x + g.w - (pg.x + pg.w)) * k
    if (dw > maxWidthStep) { maxWidthStep = dw; maxWidthFrame = f.index }
    maxTrailingStep = Math.max(maxTrailingStep, dTrailing)
    const key = f.motions[0]
    perBurst[key] ??= { from: pg.w, to: g.w, frames: 0, maxStep: 0 }
    perBurst[key].to = g.w
    perBurst[key].frames++
    perBurst[key].maxStep = Math.max(perBurst[key].maxStep, dw)
  }
  const periods = frames.map((f) => f.periodMs).filter(Boolean)
  return {
    frames: frames.length,
    periodMs: periods.length ? +(periods.reduce((a, b) => a + b, 0) / periods.length).toFixed(2) : undefined,
    maxGlassWidthStep: +maxWidthStep.toFixed(2),
    maxGlassWidthStepFrame: maxWidthFrame,
    maxGlassTrailingStep: +maxTrailingStep.toFixed(2),
    bursts: perBurst,
    keyMoments: moments.filter((m) => m.kind !== 'tap').map((m) => `f${m.frame} ${m.kind}: ${m.detail}`),
  }
}

const safeId = (id: string) => /^[A-Za-z0-9._-]{1,160}$/.test(id) && !id.includes('..') ? id : undefined

/** The probe player (`scripts/probe-player.html`) and its captures, stored
 *  as `<dir>/<id>/capture.json` like the tune server's. Loopback only; serve
 *  it on the tailnet with `tailscale serve`. Recordings dropped into
 *  `<dir>/videos/` load with `?video=/videos/<name>`. */
export function serveProbePlayer(port: number, capturesDir: string) {
  const page = join(repoRoot, 'scripts', 'probe-player.html')
  const load = (id: string) => {
    const file = join(capturesDir, id, 'capture.json')
    return existsSync(file) ? JSON.parse(readFileSync(file, 'utf8')) : undefined
  }
  return Bun.serve({
    port,
    hostname: '127.0.0.1',
    async fetch(req) {
      const url = new URL(req.url)
      if (url.pathname === '/' || url.pathname === '/index.html')
        return new Response(Bun.file(page), { headers: { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' } })
      if (url.pathname === '/api/captures' && req.method === 'GET') {
        const items = readdirSync(capturesDir).flatMap((d) => {
          try {
            const c = load(d)
            return c ? [{ id: c.id, title: c.title, frames: c.frames.length, createdAt: c.createdAt ?? '' }] : []
          } catch { return [] }
        })
        items.sort((a, b) => b.createdAt.localeCompare(a.createdAt))
        return Response.json(items)
      }
      if (url.pathname === '/api/captures' && req.method === 'POST') {
        const capture = await req.json()
        const id = safeId(String(capture.id ?? ''))
        if (!id) return new Response('bad id', { status: 400 })
        capture.createdAt ??= new Date().toISOString()
        mkdirSync(join(capturesDir, id), { recursive: true })
        writeFileSync(join(capturesDir, id, 'capture.json'), JSON.stringify(capture) + '\n')
        return Response.json({ id })
      }
      const one = /^\/api\/captures\/([^/]+)$/.exec(url.pathname)
      if (one) {
        const id = safeId(decodeURIComponent(one[1]))
        const c = id && load(id)
        return c ? Response.json(c) : new Response('not found', { status: 404 })
      }
      const video = /^\/videos\/([^/]+)$/.exec(url.pathname)
      if (video) {
        const name = safeId(decodeURIComponent(video[1]))
        const file = name && join(capturesDir, 'videos', name)
        if (file && existsSync(file)) {
          // Safari plays video only over byte ranges.
          const size = statSync(file).size
          const range = /bytes=(\d*)-(\d*)/.exec(req.headers.get('range') ?? '')
          if (!range) return new Response(Bun.file(file), { headers: { 'accept-ranges': 'bytes' } })
          const start = range[1] ? Number(range[1]) : Math.max(0, size - Number(range[2]))
          const end = range[1] && range[2] ? Math.min(Number(range[2]), size - 1) : size - 1
          return new Response(Bun.file(file).slice(start, end + 1), {
            status: 206,
            headers: { 'accept-ranges': 'bytes', 'content-range': `bytes ${start}-${end}/${size}`, 'content-length': String(end - start + 1) },
          })
        }
      }
      return new Response('not found', { status: 404 })
    },
  })
}

async function main() {
  const command = args[0]
  if (command === 'serve') {
    const port = Number(flag('port') ?? process.env.PORT ?? 4890)
    const capturesDir = flag('captures') ?? join(repoRoot, '.lab-output', 'probe-captures')
    mkdirSync(capturesDir, { recursive: true })
    const srv = serveProbePlayer(port, capturesDir)
    console.log(`Probe Player: http://127.0.0.1:${srv.port}/ (captures in ${capturesDir})`)
    return
  }
  if (command === 'pull') {
    const device = flag('device') ?? '00008160-00150DA40120000A'
    const out = flag('out') ?? join(tmpdir(), 'motion-probe-' + Date.now())
    mkdirSync(out, { recursive: true })
    const proc = Bun.spawnSync(['xcrun', 'devicectl', 'device', 'copy', 'from', '--device', device,
      '--domain-type', 'appDataContainer', '--domain-identifier', 'ai.opencode.mobilecode',
      '--source', 'Documents/motion-probe.jsonl', '--destination', join(out, 'motion-probe.jsonl')], { stdout: 'inherit', stderr: 'inherit' })
    if (proc.exitCode !== 0) process.exit(proc.exitCode ?? 1)
    console.log(join(out, 'motion-probe.jsonl'))
    return
  }
  if (command === 'import') {
    const file = args[1]
    if (!file || !existsSync(file)) throw new Error('usage: motion-probe.ts import <motion-probe.jsonl>')
    const server = flag('server') ?? 'http://127.0.0.1:4890'
    const publicBase = flag('public') ?? 'https://studio.taila8e7c7.ts.net:4890'
    const results = importProbe(readFileSync(file, 'utf8'), flag('label') ?? 'phone', flag('who'))
    const report = []
    for (const { capture, summary } of results) {
      const res = await fetch(server + '/api/captures', {
        method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(capture),
      })
      if (!res.ok) throw new Error(`Couldn’t save ${capture.id}: ${res.status} ${await res.text()}`)
      const worst = summary.maxGlassWidthStepFrame || 1
      report.push({ id: capture.id, title: capture.title, link: `${publicBase}/?capture=${encodeURIComponent(capture.id)}&frame=${worst}`, ...summary })
    }
    if (has('json')) console.log(JSON.stringify(report, null, 2))
    else for (const r of report) {
      console.log(`${r.title}\n  ${r.link}\n  ${r.frames} frames @ ${r.periodMs} ms · max glass Δw ${r.maxGlassWidthStep} pt/frame (f${r.maxGlassWidthStepFrame}) · max trailing-edge step ${r.maxGlassTrailingStep} pt`)
      for (const [event, b] of Object.entries(r.bursts)) console.log(`  ${event}: ${b.from.toFixed(1)}→${b.to.toFixed(1)} pt over ${b.frames} frames, max step ${b.maxStep.toFixed(2)}`)
      for (const m of r.keyMoments.slice(0, 20)) console.log('  · ' + m)
    }
    return
  }
  console.log('usage: motion-probe.ts serve | pull | import <file>')
}

if (import.meta.main) await main()

#!/usr/bin/env bun
// Motion debug harness CLI for agents and Kit: run deterministic seeded scenarios,
// inspect frame-by-frame captures and annotations, compare two builds/captures
// side by side, and post structured jump reports to the Problems board.
//
//   bun scripts/motion.ts scenarios [--json]
//   bun scripts/motion.ts run <scenario-id> [--slowmo 0.25] [--loop] [--no-wait] [--json]
//   bun scripts/motion.ts captures [--json]
//   bun scripts/motion.ts inspect <capture-id> [--frame <n>] [--json]
//   bun scripts/motion.ts annotate <capture-id> --frame <n> --note "this jumps here" [--rect x,y,w,h]
//   bun scripts/motion.ts compare <before-capture-id> <after-capture-id> [--json]
//   bun scripts/motion.ts report [capture-id] [--feature OC-303] [--note "…"] [--video <path>]
import { existsSync, readdirSync, readFileSync } from 'node:fs'
import { basename, dirname, join } from 'node:path'
import { compareCaptures, loadScenarios, normalizeFrameBoxes, type MotionCapture } from './tune-server'
import { stateDir } from './tune-shared'

const root = join(dirname(new URL(import.meta.url).pathname), '..')
const capturesDir = process.env.TUNE_CAPTURES_DIR ?? join(root, '.lab-output', 'captures')
const [command, ...rest] = Bun.argv.slice(2)

const flag = (name: string) => {
  const i = rest.indexOf(`--${name}`)
  return i >= 0 ? rest[i + 1] : undefined
}
const has = (name: string) => rest.includes(`--${name}`)
const valued = new Set(['--slowmo', '--frame', '--note', '--rect', '--feature', '--video'])
const positional = rest.filter((a, i) => !a.startsWith('--') && !valued.has(rest[i - 1]))
const fail = (message: string): never => {
  console.error(message)
  process.exit(1)
}

function serverBase(): string | undefined {
  if (process.env.TUNE_URL) return process.env.TUNE_URL.replace(/\/$/, '')
  const file = join(stateDir, 'server.json')
  if (!existsSync(file)) return undefined
  try {
    const saved = JSON.parse(readFileSync(file, 'utf8'))
    return `http://127.0.0.1:${saved.loopbackPort}`
  } catch {
    return undefined
  }
}

async function api<T>(path: string, body?: unknown): Promise<T> {
  const base = serverBase()
  if (!base) fail('No tune server running. Start one: nexus run opencode-ios-tune -- bun scripts/tune-server.ts')
  let res: Response
  try {
    res = await fetch(
      base + path,
      body === undefined ? {} : { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) },
    )
  } catch {
    return fail('The tune server isn’t reachable. Start it: nexus run opencode-ios-tune -- bun scripts/tune-server.ts')
  }
  const text = await res.text()
  if (!res.ok) fail(JSON.parse(text || '{}').error ?? `${res.status} ${text}`)
  return JSON.parse(text) as T
}

function loadLocalCapture(id: string): { capture: MotionCapture; annotations: any[] } | undefined {
  const safeId = basename(id)
  const dir = join(capturesDir, safeId)
  const capFile = join(dir, 'capture.json')
  if (!existsSync(capFile)) return undefined
  const capture = JSON.parse(readFileSync(capFile, 'utf8')) as MotionCapture
  const annFile = join(dir, 'annotations.json')
  const annotations = existsSync(annFile) ? JSON.parse(readFileSync(annFile, 'utf8')) : []
  return { capture, annotations }
}

switch (command) {
  case 'scenarios': {
    const scenarios = loadScenarios()
    if (has('json')) {
      console.log(JSON.stringify(scenarios, null, 2))
      break
    }
    for (const s of scenarios) {
      console.log(`${s.id.padEnd(22)}  [${s.playground.padEnd(11)}]  seed=${s.seed}  ${s.durationMs}ms  ${s.title}`)
      console.log(`  ${s.description}`)
    }
    break
  }

  case 'run': {
    const id = positional[0] ?? fail('Usage: motion.ts run <scenario-id> [--slowmo 0.25] [--loop] [--no-wait]')
    const slowmo = flag('slowmo') ? Number(flag('slowmo')) : undefined
    const loop = has('loop')
    const wait = !has('no-wait') && !loop
    const res = await api<any>('/api/scenarios/run', { id, slowmo, loop, wait })
    if (has('json')) {
      console.log(JSON.stringify(res, null, 2))
      break
    }
    if (res.capture) {
      console.log(
        `Captured ${res.capture.id}: ${res.capture.frames?.length ?? 0} frames, ${res.capture.jumps?.length ?? 0} jumps (${res.capture.appBuild})`,
      )
    } else {
      console.log(`Triggered scenario ${id}${loop ? ' (looping)' : ''}`)
    }
    break
  }

  case 'captures': {
    let captures: any[] = []
    if (existsSync(capturesDir)) {
      for (const d of readdirSync(capturesDir)) {
        const loaded = loadLocalCapture(d)
        if (!loaded) continue
        const { capture, annotations } = loaded
        captures.push({
          id: capture.id,
          scenarioID: capture.scenarioID,
          title: capture.title,
          playground: capture.playground,
          seed: capture.seed,
          appBuild: capture.appBuild,
          timeScale: capture.timeScale,
          frameCount: (capture.frames ?? []).length,
          jumpCount: (capture.jumps ?? []).length,
          annotationCount: annotations.length,
          createdAt: capture.createdAt ?? '',
        })
      }
      captures.sort((a, b) => String(b.createdAt).localeCompare(String(a.createdAt)))
    }
    if (has('json')) {
      console.log(JSON.stringify(captures, null, 2))
      break
    }
    if (captures.length === 0) {
      console.log('No saved captures yet. Run one: bun scripts/motion.ts run stream-reply')
      break
    }
    for (const c of captures) {
      console.log(
        `${c.id}  [${c.scenarioID}]  ${c.frameCount}f  ${c.jumpCount} jumps  ${c.annotationCount} annotations  ${c.timeScale ?? 1}×  ${c.appBuild}`,
      )
    }
    break
  }

  case 'inspect': {
    const id = positional[0] ?? fail('Usage: motion.ts inspect <capture-id> [--frame <n>] [--json]')
    const loaded = loadLocalCapture(id) ?? (await api<any>(`/api/captures/${encodeURIComponent(id)}`))
    if (!loaded?.capture) fail(`No capture ${id}`)
    const { capture, annotations } = loaded
    const frameArg = flag('frame') ? Number(flag('frame')) : undefined
    if (has('json')) {
      if (frameArg !== undefined) {
        const frame =
          capture.frames.find((f: any) => Number(f.index ?? f.f) === frameArg) ??
          capture.frames[Math.max(0, Math.min(capture.frames.length - 1, frameArg - 1))]
        console.log(JSON.stringify({ frame, boxes: normalizeFrameBoxes(frame), annotations: annotations.filter((a: any) => a.frame === frameArg) }, null, 2))
      } else {
        console.log(JSON.stringify({ capture, annotations }, null, 2))
      }
      break
    }
    console.log(`${capture.id} · ${capture.title} (scenario=${capture.scenarioID}, seed=${capture.seed}, build=${capture.appBuild}, scale=${capture.timeScale ?? 1}×)`)
    console.log(`Frames: ${capture.frames.length} · Jumps: ${capture.jumps?.length ?? 0} · Annotations: ${annotations.length}`)
    for (const j of capture.jumps ?? []) {
      const mag = typeof j.magnitudePt === 'number' ? ` · ${j.magnitudePt.toFixed(1)} pt` : ''
      console.log(`  [JUMP] f${j.frame} ${j.kind}${mag} (${(j.rows ?? []).join(', ')}) — ${j.detail}`)
    }
    for (const a of annotations) {
      console.log(`  [NOTE] f${a.frame} [${(a.elements ?? []).join(', ')}]: ${a.note}`)
    }
    if (frameArg !== undefined) {
      const frame =
        capture.frames.find((f: any) => Number(f.index ?? f.f) === frameArg) ??
        capture.frames[Math.max(0, Math.min(capture.frames.length - 1, frameArg - 1))]
      console.log(`\nFrame f${frameArg} elements:`)
      for (const b of normalizeFrameBoxes(frame)) {
        console.log(`  ${b.kind.padEnd(10)} ${b.id.padEnd(28)} x=${b.x.toFixed(1)} y=${b.y.toFixed(1)} w=${b.w.toFixed(1)} h=${b.h.toFixed(1)} α=${b.alpha.toFixed(2)}`)
      }
    }
    break
  }

  case 'annotate': {
    const id = positional[0] ?? fail('Usage: motion.ts annotate <capture-id> --frame <n> --note "…" [--rect x,y,w,h]')
    const frame = Number(flag('frame') ?? 1)
    const note = flag('note') ?? 'this jumps here'
    const rectStr = flag('rect')
    const rect = rectStr
      ? (() => {
          const [x, y, w, h] = rectStr.split(',').map(Number)
          return { x: x || 0, y: y || 0, w: w || 120, h: h || 60 }
        })()
      : { x: 20, y: 120, w: 400, h: 80 }
    const res = await api<{ annotations: any[] }>(`/api/captures/${encodeURIComponent(id)}/annotations`, { frame, note, rect })
    const latest = res.annotations[res.annotations.length - 1]
    console.log(`Annotated ${id} at f${frame} (elements: ${(latest?.elements ?? []).join(', ') || 'none'}): "${note}"`)
    break
  }

  case 'compare': {
    const [beforeId, afterId] = positional
    if (!beforeId || !afterId) fail('Usage: motion.ts compare <before-capture-id> <after-capture-id> [--json]')
    const b = loadLocalCapture(beforeId)?.capture
    const a = loadLocalCapture(afterId)?.capture
    const comparison = b && a ? compareCaptures(b, a) : (await api<any>(`/api/compare?before=${encodeURIComponent(beforeId)}&after=${encodeURIComponent(afterId)}`)).comparison
    if (has('json')) {
      console.log(JSON.stringify(comparison, null, 2))
      break
    }
    console.log(`Compare ${comparison.beforeId} (${comparison.beforeBuild}) -> ${comparison.afterId} (${comparison.afterBuild})`)
    console.log(`Jumps: ${comparison.beforeJumpCount} -> ${comparison.afterJumpCount} (delta ${comparison.deltaJumps >= 0 ? '+' : ''}${comparison.deltaJumps})`)
    console.log(`Max position delta: Δy=${comparison.maxDeltaY.toFixed(1)} pt, Δh=${comparison.maxDeltaH.toFixed(1)} pt`)
    if (comparison.fixedJumps.length) {
      console.log(`Fixed jumps (${comparison.fixedJumps.length}): ${comparison.fixedJumps.map((j: any) => `${j.kind}@f${j.frame}`).join(', ')}`)
    }
    if (comparison.newJumps.length) {
      console.log(`New jumps (${comparison.newJumps.length}): ${comparison.newJumps.map((j: any) => `${j.kind}@f${j.frame}`).join(', ')}`)
    }
    break
  }

  case 'report': {
    const captureId = positional[0]
    const res = await api<any>('/api/report', {
      captureId,
      feature: flag('feature') ?? 'OC-303',
      note: flag('note'),
      videoPath: flag('video'),
    })
    console.log(
      `Report ${res.reportId} saved to ${res.tracePath} (${res.jumpCount} jumps, ${res.annotationCount ?? 0} annotations, ${res.videoJumps?.length ?? 0} video flags)`,
    )
    if (res.boardPosted) console.log(`Posted to ${res.feature} (routed to @${res.routedTo})`)
    break
  }

  default:
    console.log(
      readFileSync(new URL(import.meta.url), 'utf8')
        .split('\n')
        .filter((l) => l.startsWith('//'))
        .map((l) => l.slice(3))
        .join('\n'),
    )
}

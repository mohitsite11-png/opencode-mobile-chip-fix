#!/usr/bin/env bun
// The tune server: the phone's tuning panel connects here, so values can be dialled in
// from the Mac (a web page with the same controls) or by an agent (`bun scripts/tune.ts`).
//   nexus run opencode-ios-tune -- bun scripts/tune-server.ts     (Kit's Macs: a named preview)
//   bun scripts/tune-server.ts [--port 4792] [--phone-port 4791] [--lan] [--new-code]
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs'
import { hostname, networkInterfaces } from 'node:os'
import { basename, dirname, extname, join } from 'node:path'
import type { ServerWebSocket } from 'bun'
import { type Descriptor, type Value, stateDir, swift, valuesText } from './tune-shared'

let browserBundle: Promise<string> | undefined
function tunePageBundle() {
  return browserBundle ??= Bun.build({
    entrypoints: [join(import.meta.dir, 'tune-page/index.ts')],
    target: 'browser', conditions: ['development'], minify: true,
  }).then(async result => {
    if (!result.success) throw new AggregateError(result.logs, 'Build the knobs package and install scripts/tune-page dependencies first')
    return result.outputs[0]!.text()
  }).catch(error => { browserBundle = undefined; throw error })
}

export type Context = { id: string; groups: string[]; label?: string }
export type PresetSet = { key: string; label: string; group: string; keys: string[]; presets: { name: string; values: Record<string, Value> }[] }
export type PlaygroundStatus = {
  active?: 'transcript' | 'sessionList' | 'composer' | null
  controlsOnMac?: boolean
  timeScale?: number
  eventSpeed?: number
  isReplaying?: boolean
  lastReplay?: string | null
  transcriptPreset?: string
  drawer?: {
    preset?: string
    shortcuts?: string
    sections?: string
    longTitles?: boolean
    includesMuted?: boolean
    showsDeletionError?: boolean
  }
  composerCategory?: string
  composerState?: string
  appearance?: string
  textSize?: string
  reduceMotion?: boolean
  usesNewModelPicker?: boolean
  frameCount?: number
  jumpCount?: number
}
export type PlaygroundReplayContext = {
  playground: string
  preset: string
  action: string
  timeScale: number
}
export type MotionJump = {
  id: string
  wallDate?: string
  monotonicSeconds?: number
  sessionID?: string | null
  kind: string
  rowKinds: string[]
  rows: string[]
  detail: string
  frame: number
  magnitudePt?: number | null
  runningMotions?: string[]
  replayContext?: PlaygroundReplayContext | null
  frames?: any[]
}
export type ScenarioStep = {
  atMs: number
  action: string
  value?: string
  key?: string
  flag?: boolean
}
export type PlaygroundScenario = {
  id: string
  title: string
  description: string
  playground: 'transcript' | 'sessionList' | 'composer'
  seed: number
  initialPreset: string
  tunables?: Record<string, Value>
  timeScale?: number
  eventSpeed?: number
  durationMs: number
  steps: ScenarioStep[]
}
export type CaptureAnnotation = {
  id: string
  frame: number
  timeMs?: number
  rect: { x: number; y: number; w: number; h: number }
  elements: string[]
  note: string
  createdAt: string
}
export type MotionCapture = {
  id: string
  scenarioID: string
  title: string
  playground: string
  seed: number
  appBuild: string
  device: string
  timeScale: number
  values: Record<string, Value>
  frames: any[]
  jumps: MotionJump[]
  createdAt?: string
}
export type Phone = {
  id: string
  device: string
  app: string
  connectedAt: string
  capabilities?: string[]
  schema: Descriptor[]
  values: Record<string, Value>
  context: Context
  hidden: string[]
  canUndo: string[]
  presets: PresetSet[]
  playgroundStatus: PlaygroundStatus
  jumps: MotionJump[]
}
type SocketData = { role: 'phone' | 'ui'; trusted: boolean; phone?: Phone }
type BoardConfig = { url: string; name: string; token: string }

const repoRoot = join(dirname(new URL(import.meta.url).pathname), '..')
const defaultScenariosDir = join(repoRoot, 'scripts', 'scenarios')
const defaultCapturesDir = join(repoRoot, '.lab-output', 'captures')

export function sanitizeCaptureId(raw: string): string {
  const cleaned = String(raw ?? '')
    .trim()
    .replace(/[^a-zA-Z0-9._-]/g, '_')
  if (!cleaned || cleaned === '.' || cleaned === '..') throw new Error('Invalid capture ID')
  return cleaned
}

export function loadScenarios(scenariosDir = defaultScenariosDir): PlaygroundScenario[] {
  if (!existsSync(scenariosDir)) return []
  const files = readdirSync(scenariosDir)
    .filter((f) => f.endsWith('.json'))
    .sort()
  const list: PlaygroundScenario[] = []
  for (const file of files) {
    try {
      const parsed = JSON.parse(readFileSync(join(scenariosDir, file), 'utf8'))
      if (parsed?.id && parsed?.playground) list.push(parsed)
    } catch {}
  }
  return list
}

export function normalizeFrameBoxes(frame: any): {
  id: string
  kind: string
  x: number
  y: number
  w: number
  h: number
  alpha: number
  animated: boolean
}[] {
  if (!frame) return []
  const vw = Number(frame.width ?? frame.vw ?? 440)
  const vx = Number(frame.cardX ?? frame.vx ?? 0)
  const items: { id: string; kind: string; x: number; y: number; w: number; h: number; alpha: number; animated: boolean }[] = []

  // Chrome boxes
  const rawBoxes = frame.boxes ?? frame.bx ?? []
  for (const b of rawBoxes) {
    if (Array.isArray(b) && b.length >= 7) {
      items.push({
        id: String(b[0]),
        kind: String(b[1]),
        x: Number(b[2]),
        y: Number(b[3]),
        w: Number(b[4]),
        h: Number(b[5]),
        alpha: Number(b[6]),
        animated: false,
      })
    } else if (b && typeof b === 'object' && b.id) {
      items.push({
        id: String(b.id),
        kind: String(b.kind || 'chrome'),
        x: Number(b.x ?? 0),
        y: Number(b.y ?? 0),
        w: Number(b.w ?? vw),
        h: Number(b.h ?? 0),
        alpha: Number(b.alpha ?? 1),
        animated: false,
      })
    }
  }

  // Transcript rows
  const rawRows = frame.rows ?? frame.r ?? []
  for (const r of rawRows) {
    if (Array.isArray(r) && r.length >= 6) {
      items.push({
        id: String(r[0]),
        y: Number(r[1]),
        h: Number(r[2]),
        alpha: Number(r[3]),
        kind: String(r[4]),
        animated: Number(r[5]) === 1,
        x: vx + 16,
        w: Math.max(40, vw - 32),
      })
    } else if (r && typeof r === 'object' && r.id) {
      items.push({
        id: String(r.id),
        y: Number(r.y ?? 0),
        h: Number(r.h ?? 0),
        alpha: Number(r.alpha ?? 1),
        kind: String(r.kind || 'row'),
        animated: !!r.animated,
        x: vx + 16,
        w: Math.max(40, vw - 32),
      })
    }
  }
  return items
}

export function resolveElementsInRect(
  frame: any,
  rect?: { x: number; y: number; w: number; h: number },
): string[] {
  if (!frame || !rect) return []
  const vw = Number(frame.width ?? frame.vw ?? 440)
  const vh = Number(frame.height ?? frame.vh ?? 956)
  // Support both normalized (0..1) and point coordinates
  const isNormalized = rect.x <= 1 && rect.y <= 1 && rect.w <= 1 && rect.h <= 1
  const rx0 = isNormalized ? rect.x * vw : rect.x
  const ry0 = isNormalized ? rect.y * vh : rect.y
  const rx1 = rx0 + Math.max(4, isNormalized ? rect.w * vw : rect.w)
  const ry1 = ry0 + Math.max(4, isNormalized ? rect.h * vh : rect.h)

  const boxes = normalizeFrameBoxes(frame)
  const hit: string[] = []
  for (const b of boxes) {
    const bx1 = b.x + b.w
    const by1 = b.y + b.h
    if (rx0 <= bx1 && rx1 >= b.x && ry0 <= by1 && ry1 >= b.y) {
      if (!hit.includes(b.id)) hit.push(b.id)
    }
  }
  return hit
}

export function compareCaptures(before: MotionCapture, after: MotionCapture) {
  const bFrames = before.frames ?? []
  const aFrames = after.frames ?? []
  const bScale = Math.max(0.05, before.timeScale || 1)
  const aScale = Math.max(0.05, after.timeScale || 1)
  const bStartWall = Number(bFrames[0]?.wall ?? bFrames[0]?.w ?? 0)
  const aStartWall = Number(aFrames[0]?.wall ?? aFrames[0]?.w ?? 0)

  const virtualMs = (f: any, startWall: number, scale: number, idx: number) => {
    const w = Number(f?.wall ?? f?.w ?? startWall + idx * 16)
    return Math.max(0, Math.round((w - startWall) * scale))
  }

  const bWithTime = bFrames.map((f, i) => ({ frame: f, index: i, tMs: virtualMs(f, bStartWall, bScale, i) }))
  const pairs: {
    stepIndex: number
    tMs: number
    beforeFrameArrayIndex: number
    afterFrameArrayIndex: number
    beforeFrameIndex: number
    afterFrameIndex: number
    maxDeltaY: number
    maxDeltaH: number
    divergentElements: { id: string; kind: string; deltaY: number; deltaH: number }[]
  }[] = []

  let overallMaxDeltaY = 0
  let overallMaxDeltaH = 0
  const allDivergentIds = new Set<string>()

  const count = Math.max(bFrames.length, aFrames.length)
  for (let i = 0; i < aFrames.length; i++) {
    const af = aFrames[i]
    const tMs = virtualMs(af, aStartWall, aScale, i)
    // Find closest frame in `before` by virtual scenario time `tMs`
    let bestB = bWithTime[Math.min(i, Math.max(0, bWithTime.length - 1))]
    let bestDist = bestB ? Math.abs(bestB.tMs - tMs) : Infinity
    for (const cand of bWithTime) {
      const d = Math.abs(cand.tMs - tMs)
      if (d < bestDist) {
        bestDist = d
        bestB = cand
      }
    }
    const bf = bestB?.frame
    const bBoxes = new Map(normalizeFrameBoxes(bf).map((b) => [b.id, b]))
    const aBoxes = new Map(normalizeFrameBoxes(af).map((b) => [b.id, b]))
    let maxDeltaY = 0
    let maxDeltaH = 0
    const divergentElements: { id: string; kind: string; deltaY: number; deltaH: number }[] = []

    for (const [id, bb] of bBoxes) {
      const ab = aBoxes.get(id)
      if (!ab) continue
      const dy = +(ab.y - bb.y).toFixed(1)
      const dh = +(ab.h - bb.h).toFixed(1)
      if (Math.abs(dy) > maxDeltaY) maxDeltaY = Math.abs(dy)
      if (Math.abs(dh) > maxDeltaH) maxDeltaH = Math.abs(dh)
      if (Math.abs(dy) > 1.0 || Math.abs(dh) > 1.0) {
        divergentElements.push({ id, kind: bb.kind, deltaY: dy, deltaH: dh })
        allDivergentIds.add(id)
      }
    }
    if (maxDeltaY > overallMaxDeltaY) overallMaxDeltaY = maxDeltaY
    if (maxDeltaH > overallMaxDeltaH) overallMaxDeltaH = maxDeltaH

    pairs.push({
      stepIndex: i,
      tMs,
      beforeFrameArrayIndex: bestB?.index ?? 0,
      afterFrameArrayIndex: i,
      beforeFrameIndex: Number(bf?.index ?? bf?.f ?? (bestB?.index ?? 0) + 1),
      afterFrameIndex: Number(af?.index ?? af?.f ?? i + 1),
      maxDeltaY,
      maxDeltaH,
      divergentElements,
    })
  }

  const jumpKey = (j: MotionJump) => `${j.kind}:${(j.rows ?? []).join(',')}`
  const bJumpKeys = new Set((before.jumps ?? []).map(jumpKey))
  const aJumpKeys = new Set((after.jumps ?? []).map(jumpKey))
  const fixedJumps = (before.jumps ?? []).filter((j) => !aJumpKeys.has(jumpKey(j)))
  const newJumps = (after.jumps ?? []).filter((j) => !bJumpKeys.has(jumpKey(j)))

  return {
    scenarioID: before.scenarioID || after.scenarioID,
    beforeId: before.id,
    afterId: after.id,
    beforeBuild: before.appBuild,
    afterBuild: after.appBuild,
    beforeFrameCount: bFrames.length,
    afterFrameCount: aFrames.length,
    beforeJumpCount: (before.jumps ?? []).length,
    afterJumpCount: (after.jumps ?? []).length,
    deltaJumps: (after.jumps ?? []).length - (before.jumps ?? []).length,
    maxDeltaY: overallMaxDeltaY,
    maxDeltaH: overallMaxDeltaH,
    divergentElementIds: [...allDivergentIds],
    fixedJumps,
    newJumps,
    pairs,
    frameCount: count,
  }
}

export function loadBoardConfig(): BoardConfig | undefined {
  if (process.env.TUNE_DISABLE_BOARD === '1') return undefined
  if (process.env.TUNE_BOARD_URL && process.env.TUNE_BOARD_TOKEN) {
    return { url: process.env.TUNE_BOARD_URL.replace(/\/$/, ''), name: 'Kit', token: process.env.TUNE_BOARD_TOKEN }
  }
  const file = '.board.local.json'
  const common = Bun.spawnSync(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir'], { cwd: repoRoot, stderr: 'ignore' })
    .stdout.toString()
    .trim()
  const main = common ? dirname(common) : repoRoot
  const candidates = process.env.BOARD_LOCAL ? [process.env.BOARD_LOCAL] : [join(repoRoot, file), join(main, file)]
  for (const p of candidates) {
    if (existsSync(p)) {
      try {
        const parsed = JSON.parse(readFileSync(p, 'utf8'))
        if (parsed?.token) return { url: (parsed.url || 'https://opencode-team-board.anomalyco.workers.dev').replace(/\/$/, ''), name: parsed.name || 'Kit', token: parsed.token }
      } catch {}
    }
  }
  const devVars = '/Users/kit/code/open-source/team-board/.dev.vars'
  if (existsSync(devVars)) {
    try {
      const text = readFileSync(devVars, 'utf8')
      const match = text.match(/TEAM_TOKENS='(.*)'/)
      if (match) {
        const tokens = JSON.parse(match[1]) as Record<string, string>
        if (tokens.kit) return { url: 'https://opencode-team-board.anomalyco.workers.dev', name: 'Kit', token: tokens.kit }
      }
    } catch {}
  }
  return undefined
}

export function runFindJumpsOnVideo(videoPath: string, outDir: string, reportId: string): { jumps: any[]; sheetPath?: string; jsonPath?: string } {
  mkdirSync(outDir, { recursive: true })
  const jsonPath = join(outDir, `${reportId}-video-jumps.json`)
  const sheetPath = join(outDir, `${reportId}-contact-sheet.jpg`)
  const scriptPath = join(repoRoot, 'scripts', 'find-jumps.py')
  if (!existsSync(scriptPath) || !existsSync(videoPath)) return { jumps: [] }
  const proc = Bun.spawnSync(['python3', scriptPath, videoPath, '--json', jsonPath, '--sheet', sheetPath, '--top', '10'], {
    cwd: repoRoot,
    stderr: 'pipe',
  })
  if (!proc.success || !existsSync(jsonPath)) return { jumps: [] }
  try {
    const parsed = JSON.parse(readFileSync(jsonPath, 'utf8'))
    return {
      jumps: Array.isArray(parsed.jumps) ? parsed.jumps : [],
      sheetPath: existsSync(sheetPath) ? sheetPath : undefined,
      jsonPath,
    }
  } catch {
    return { jumps: [] }
  }
}

export function formatJumpReportMarkdown(opts: {
  reportId: string
  device: string
  appBuild: string
  playgroundStatus: PlaygroundStatus
  jumps: MotionJump[]
  annotations?: CaptureAnnotation[]
  videoJumps: any[]
  valuesSnippet: string
  note?: string
  sheetUrl?: string
  videoUrl?: string
  playerUrl?: string
  captureId?: string
}): string {
  const lines: string[] = []
  const pg = opts.playgroundStatus?.active ?? 'session'
  const preset =
    pg === 'transcript'
      ? opts.playgroundStatus?.transcriptPreset
      : pg === 'sessionList'
        ? opts.playgroundStatus?.drawer?.preset
        : pg === 'composer'
          ? opts.playgroundStatus?.composerState
          : undefined
  const scale = opts.playgroundStatus?.timeScale ?? 1
  lines.push(`### Animation Feedback Report (\`${opts.reportId}\`)`)
  if (opts.note?.trim()) {
    lines.push('', `> ${opts.note.trim().replace(/\n/g, '\n> ')}`)
  }
  lines.push(
    '',
    `- **Device:** ${opts.device} · **Build:** \`${opts.appBuild || '?'}\``,
    `- **Surface:** \`${pg}\`${preset ? ` (preset/state: \`${preset}\`)` : ''} · **Slow-Mo:** \`${scale}×\` · **Event Speed:** \`${opts.playgroundStatus?.eventSpeed ?? 1}×\``,
  )
  if (opts.captureId) {
    lines.push(`- **Capture ID:** \`${opts.captureId}\``)
  }
  if (opts.playgroundStatus?.lastReplay) {
    lines.push(`- **Last Action:** \`${opts.playgroundStatus.lastReplay}\``)
  }
  if (opts.playerUrl) {
    lines.push(`- **Review Player:** [Open Capture in Tune Page](${opts.playerUrl})`)
  }
  if (opts.videoUrl) {
    lines.push(`- **Screen Recording:** [Attached Video](${opts.videoUrl})`)
  }

  if (opts.annotations && opts.annotations.length > 0) {
    lines.push('', `#### Frame Annotations (${opts.annotations.length})`)
    lines.push('| Frame | Region (x, y, w, h) | Implicated Elements | Note |')
    lines.push('| --- | --- | --- | --- |')
    for (const a of opts.annotations) {
      const r = a.rect ? `${Math.round(a.rect.x)},${Math.round(a.rect.y)} ${Math.round(a.rect.w)}×${Math.round(a.rect.h)}` : '—'
      const els = a.elements?.length ? a.elements.join(', ') : '—'
      lines.push(`| \`f${a.frame}\` | \`${r}\` | \`${els}\` | ${a.note} |`)
    }
  }

  lines.push('', `#### Motion Watch Detections (${opts.jumps.length})`)
  if (opts.jumps.length === 0) {
    lines.push('_No live Motion Watch jumps selected._')
  } else {
    lines.push('| Frame | Kind | Magnitude | Elements (Kind: Stable ID) | Running Motions | Detail |')
    lines.push('| --- | --- | --- | --- | --- | --- |')
    for (const j of opts.jumps) {
      const mag = typeof j.magnitudePt === 'number' ? `${j.magnitudePt.toFixed(1)} pt` : '—'
      const kinds = j.rowKinds?.length ? j.rowKinds.join(',') : 'transcript'
      const rows = j.rows?.length ? j.rows.join(', ') : '—'
      const motions = j.runningMotions?.length ? j.runningMotions.join('+') : 'none'
      const frameCount = Array.isArray(j.frames) ? ` (${j.frames.length}f trace)` : ''
      lines.push(`| \`f${j.frame}\` | **${j.kind}** | \`${mag}\` | \`${kinds}: ${rows}\` | \`${motions}\` | ${j.detail}${frameCount} |`)
    }
  }

  if (opts.videoJumps.length > 0) {
    lines.push('', `#### Video Analysis (\`find-jumps.py\` Top ${opts.videoJumps.length})`)
    lines.push('| Rank | Time | Frames | Severity | Kind | Score | BBox (px) | Detail |')
    lines.push('| --- | --- | --- | --- | --- | --- | --- | --- |')
    for (const vj of opts.videoJumps.slice(0, 10)) {
      const bbox = Array.isArray(vj.bbox_px) ? `${vj.bbox_px[0]},${vj.bbox_px[1]} ${vj.bbox_px[2]}×${vj.bbox_px[3]}` : '—'
      lines.push(
        `| #${vj.rank} | \`${vj.timestamp_str}\` | \`f${vj.prev_frame}->f${vj.frame}\` | ${vj.severity} | **${vj.kind}** | ${vj.score} | \`${bbox}\` | ${vj.detail} |`,
      )
    }
  }

  if (opts.sheetUrl) {
    lines.push('', `![Jump Contact Sheet](${opts.sheetUrl})`)
  }

  if (opts.valuesSnippet.trim()) {
    lines.push('', '#### Tuned Values', '```ini', opts.valuesSnippet.trim(), '```')
  }

  return lines.join('\n')
}

const args = Bun.argv.slice(2)
const flag = (name: string) => {
  const i = args.indexOf(`--${name}`)
  return i >= 0 ? args[i + 1] : undefined
}
const has = (name: string) => args.includes(`--${name}`)

const codeFile = join(stateDir, 'code')
const serverFile = join(stateDir, 'server.json')

function pairingCode(): string {
  if (!has('new-code') && existsSync(codeFile)) {
    const saved = readFileSync(codeFile, 'utf8').trim()
    if (/^[A-Z0-9]{6,16}$/.test(saved)) return saved
  }
  const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'
  const bytes = crypto.getRandomValues(new Uint8Array(6))
  const code = [...bytes].map((b) => alphabet[b % alphabet.length]).join('')
  mkdirSync(stateDir, { recursive: true, mode: 0o700 })
  writeFileSync(codeFile, code + '\n', { mode: 0o600 })
  return code
}

function tailnet(): { ip?: string; host?: string } {
  try {
    const status = Bun.spawnSync(['tailscale', 'status', '--self', '--json'], { stderr: 'ignore' })
    const self = JSON.parse(status.stdout.toString()).Self
    return { ip: self?.TailscaleIPs?.find((ip: string) => ip.includes('.')), host: self?.DNSName?.replace(/\.$/, '') }
  } catch {
    return {}
  }
}

export function createTuneServer(options?: {
  port?: number
  phonePort?: number
  simPort?: number
  code?: string
  noTailnet?: boolean
  lan?: boolean
  noLan?: boolean
  scenariosDir?: string
  capturesDir?: string
  boardConfig?: BoardConfig | null
}) {
  const code = options?.code ?? pairingCode()
  const loopbackPort = options?.port ?? Number(flag('port') ?? process.env.PORT ?? 4792)
  const phonePort = options?.phonePort ?? Number(flag('phone-port') ?? process.env.TUNE_PHONE_PORT ?? 4791)
  const rawSimPort = options?.simPort ?? Number(flag('sim-port') ?? process.env.TUNE_SIM_PORT ?? 0)
  const simPort = Number.isFinite(rawSimPort) && rawSimPort > 0 ? rawSimPort : undefined
  const useNoTailnet = options?.noTailnet ?? has('no-tailnet')
  const useLan = options?.lan ?? has('lan')
  const useNoLan = options?.noLan ?? has('no-lan')
  const scenariosDir = options?.scenariosDir ?? defaultScenariosDir
  const capturesDir = options?.capturesDir ?? defaultCapturesDir
  const net = useLan ? { ip: '0.0.0.0', host: hostname() } : useNoTailnet ? {} : tailnet()

  function lanAddresses(): string[] {
    if (useNoLan || useLan || useNoTailnet) return []
    const isPrivate = (ip: string) => /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.)/.test(ip)
    return Object.values(networkInterfaces())
      .flat()
      .filter((i) => i && i.family === 'IPv4' && !i.internal && isPrivate(i.address) && i.address !== net.ip)
      .map((i) => i!.address)
  }
  const lan = lanAddresses()

  const phones = new Map<ServerWebSocket<SocketData>, Phone>()
  const uis = new Set<ServerWebSocket<SocketData>>()
  const echoes: { key: string; expected: Value | null; resolve: (value: Value | null) => void }[] = []
  const captureWaiters: { scenarioID?: string; resolve: (cap: MotionCapture) => void }[] = []

  function saveCapture(capture: MotionCapture): MotionCapture {
    const safeId = sanitizeCaptureId(capture.id)
    const stamped: MotionCapture = {
      ...capture,
      id: safeId,
      createdAt: capture.createdAt ?? new Date().toISOString(),
    }
    const dir = join(capturesDir, safeId)
    mkdirSync(dir, { recursive: true })
    writeFileSync(join(dir, 'capture.json'), JSON.stringify(stamped, null, 2) + '\n')
    for (let i = captureWaiters.length - 1; i >= 0; i--) {
      if (!captureWaiters[i].scenarioID || captureWaiters[i].scenarioID === stamped.scenarioID) {
        captureWaiters[i].resolve(stamped)
        captureWaiters.splice(i, 1)
      }
    }
    return stamped
  }

  function loadCapture(id: string): { capture: MotionCapture; annotations: CaptureAnnotation[] } | undefined {
    let safeId: string
    try {
      safeId = sanitizeCaptureId(id)
    } catch {
      return undefined
    }
    const dir = join(capturesDir, safeId)
    const capFile = join(dir, 'capture.json')
    if (!existsSync(capFile)) return undefined
    try {
      const capture = JSON.parse(readFileSync(capFile, 'utf8')) as MotionCapture
      const annFile = join(dir, 'annotations.json')
      const annotations: CaptureAnnotation[] = existsSync(annFile) ? JSON.parse(readFileSync(annFile, 'utf8')) : []
      return { capture, annotations }
    } catch {
      return undefined
    }
  }

  function listCaptures() {
    if (!existsSync(capturesDir)) return []
    const dirs = readdirSync(capturesDir)
    const items: any[] = []
    for (const d of dirs) {
      const loaded = loadCapture(d)
      if (!loaded) continue
      const { capture, annotations } = loaded
      items.push({
        id: capture.id,
        scenarioID: capture.scenarioID,
        title: capture.title,
        playground: capture.playground,
        seed: capture.seed,
        appBuild: capture.appBuild,
        device: capture.device,
        timeScale: capture.timeScale,
        frameCount: (capture.frames ?? []).length,
        jumpCount: (capture.jumps ?? []).length,
        annotationCount: annotations.length,
        createdAt: capture.createdAt ?? '',
      })
    }
    return items.sort((a, b) => String(b.createdAt).localeCompare(String(a.createdAt)))
  }

  function saveAnnotation(captureId: string, input: Partial<CaptureAnnotation>): CaptureAnnotation[] {
    const loaded = loadCapture(captureId)
    if (!loaded) throw new Error(`No capture ${captureId}`)
    const frameNum = Number(input.frame ?? 1)
    const frameObj =
      loaded.capture.frames.find((f: any) => Number(f.index ?? f.f) === frameNum) ??
      loaded.capture.frames[Math.max(0, Math.min(loaded.capture.frames.length - 1, frameNum - 1))]
    const rect = input.rect ?? { x: 0, y: 0, w: 440, h: 956 }
    const elements =
      Array.isArray(input.elements) && input.elements.length > 0
        ? input.elements
        : resolveElementsInRect(frameObj, rect)
    const annotation: CaptureAnnotation = {
      id: input.id ?? `ann_${Date.now().toString(36)}_${crypto.randomUUID().slice(0, 4)}`,
      frame: frameNum,
      timeMs: input.timeMs ?? Number(frameObj?.wall ?? frameObj?.w ?? 0),
      rect,
      elements,
      note: String(input.note ?? 'Jump here'),
      createdAt: new Date().toISOString(),
    }
    const existing = loaded.annotations.filter((a) => a.id !== annotation.id)
    existing.push(annotation)
    const dir = join(capturesDir, sanitizeCaptureId(captureId))
    writeFileSync(join(dir, 'annotations.json'), JSON.stringify(existing, null, 2) + '\n')
    return existing
  }

  const phoneLink = (hosts: string[], port: number) => {
    const [first, ...rest] = hosts
    if (!first) return undefined
    const address = (host: string) => encodeURIComponent(`ws://${host}:${port}/phone`)
    return `opencode://tune?u=${address(first)}${rest.map((h) => `&a=${address(h)}`).join('')}&c=${code}`
  }

  let actualLoopbackPort = loopbackPort
  const links = () => ({
    phone: phoneLink([net.host ?? net.ip, ...lan].filter((h): h is string => !!h && h !== '0.0.0.0'), phonePort),
    simulator: phoneLink(['127.0.0.1'], actualLoopbackPort),
  })

  function state() {
    return {
      code,
      simPort,
      links: links(),
      scenarios: loadScenarios(scenariosDir),
      captures: listCaptures(),
      phones: [...phones.values()].map((p) => ({
        ...p,
        jumps: (p.jumps ?? []).map((j) => ({
          ...j,
          frameCount: Array.isArray(j.frames) ? j.frames.length : 0,
        })),
      })),
    }
  }

  let broadcastTimer: ReturnType<typeof setTimeout> | undefined
  function broadcast() {
    if (broadcastTimer) return
    broadcastTimer = setTimeout(() => {
      broadcastTimer = undefined
      const message = JSON.stringify({ type: 'state', state: state() })
      for (const ui of uis) ui.send(message)
    }, 16)
  }

  function descriptor(key: string): Descriptor | undefined {
    for (const phone of phones.values()) {
      const found = phone.schema.find((d) => d.key === key)
      if (found) return found
    }
  }

  function coerce(d: Descriptor | undefined, raw: unknown): Value | null {
    if (raw === null || raw === 'default' || raw === 'reset') return null
    if (!d) return typeof raw === 'string' && /^-?\d*\.?\d+$/.test(raw) ? Number(raw) : (raw as Value)
    switch (d.kind) {
      case 'number': {
        const n = typeof raw === 'number' ? raw : Number(raw)
        if (!Number.isFinite(n)) throw new Error(`${d.key} takes a number`)
        return n
      }
      case 'bool':
        if (typeof raw === 'boolean') return raw
        if (raw === 'true' || raw === 'on' || raw === '1') return true
        if (raw === 'false' || raw === 'off' || raw === '0') return false
        throw new Error(`${d.key} takes true or false`)
      case 'choice':
        if (typeof raw === 'string' && d.choices?.includes(raw)) return raw
        throw new Error(`${d.key} takes one of ${d.choices?.join(', ')}`)
    }
  }

  function same(a: Value | null, b: Value | null) {
    return typeof a === 'number' && typeof b === 'number' ? Math.abs(a - b) < 1e-9 : a === b
  }

  function toPhones(message: object) {
    const text = JSON.stringify(message)
    for (const ws of phones.keys()) ws.send(text)
  }

  function setValues(raw: unknown) {
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return
    const values: Record<string, Value | null> = {}
    // Validate the whole command before sending any of it.
    for (const [key, value] of Object.entries(raw)) {
      const d = descriptor(key)
      if (!d) return
      values[key] = coerce(d, value)
    }
    if (!Object.keys(values).length) return
    for (const [socket, phone] of phones) {
      if (phone.capabilities?.includes('setValues')) socket.send(JSON.stringify({ type: 'setValues', values }))
      else for (const [key, value] of Object.entries(values)) socket.send(JSON.stringify({ type: 'set', key, value }))
    }
  }

  function receiveValue(phone: Phone, key: string, value: Value | null) {
    if (value == null) delete phone.values[key]
    else phone.values[key] = value
    const index = echoes.findIndex(e => e.key === key && same(e.expected, value ?? null))
    if (index >= 0) echoes.splice(index, 1)[0]!.resolve(value ?? null)
  }

  function applyOptimisticCommand(cmd: any) {
    for (const phone of phones.values()) {
      phone.playgroundStatus ||= {}
      if (cmd.action === 'select') {
        phone.playgroundStatus.active = cmd.value ?? null
      } else if (cmd.action === 'transcriptPreset' && cmd.value) {
        phone.playgroundStatus.active = 'transcript'
        phone.playgroundStatus.transcriptPreset = cmd.value
      } else if (cmd.action === 'drawerPreset' && cmd.value) {
        phone.playgroundStatus.active = 'sessionList'
        phone.playgroundStatus.drawer = { ...(phone.playgroundStatus.drawer ?? {}), preset: cmd.value }
      } else if (cmd.action === 'composerState' && cmd.value) {
        phone.playgroundStatus.active = 'composer'
        phone.playgroundStatus.composerState = cmd.value
      } else if (cmd.action === 'composerCategory' && cmd.value) {
        phone.playgroundStatus.active = 'composer'
        phone.playgroundStatus.composerCategory = cmd.value
      } else if (cmd.action === 'eventSpeed' && typeof cmd.number === 'number') {
        phone.playgroundStatus.eventSpeed = cmd.number
      } else if (cmd.action === 'timeScale' && typeof cmd.number === 'number') {
        phone.playgroundStatus.timeScale = cmd.number
      } else if (cmd.action === 'controlsOnMac' && typeof cmd.flag === 'boolean') {
        phone.playgroundStatus.controlsOnMac = cmd.flag
      } else if (cmd.action === 'replay' && cmd.value) {
        phone.playgroundStatus.lastReplay = cmd.value
      } else if (cmd.action === 'runScenario' && cmd.scenario) {
        phone.playgroundStatus.active = cmd.scenario.playground
        phone.playgroundStatus.lastReplay = `scenario:${cmd.scenario.id}`
      } else if (cmd.action === 'clearJumps') {
        phone.jumps = []
        phone.playgroundStatus.jumpCount = 0
      }
    }
    broadcast()
  }

  async function setValue(key: string, raw: unknown): Promise<{ key: string; value: Value | null; stored: (Value | null)[] }> {
    const d = descriptor(key)
    if (!d && phones.size > 0) throw new Error(`No tunable ${key} on the phone (bun scripts/tune.ts list)`)
    const value = coerce(d, raw)
    let expected = value
    if (d && typeof value === 'number') {
      expected = Math.min(Math.max(value, d.min ?? -Infinity), d.max ?? Infinity)
      if (d.swiftType === 'Int') expected = Math.round(expected)
    }
    if (d && same(expected, d.default)) expected = null
    const waits = [...phones.entries()].map(
      ([, phone]) =>
        new Promise<Value | null>((resolve) => {
          if (same(phone.values[key] ?? null, expected)) return resolve(expected)
          const entry = { key, expected, resolve }
          echoes.push(entry)
          setTimeout(() => {
            const i = echoes.indexOf(entry)
            if (i >= 0) echoes.splice(i, 1)
            resolve(phone.values[key] ?? null)
          }, 1500)
        }),
    )
    toPhones({ type: 'set', key, value })
    return { key, value, stored: await Promise.all(waits) }
  }

  function qrSVG(text: string): string | undefined {
    const result = Bun.spawnSync(['qrencode', '-t', 'SVG', '-m', '1', '-o', '-', text], { stderr: 'ignore' })
    return result.success ? result.stdout.toString() : undefined
  }

  const json = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body, null, 2), { status, headers: { 'content-type': 'application/json' } })

  function isLocalOrigin(origin: string) {
    try {
      const host = new URL(origin).hostname
      return (
        host === '127.0.0.1' ||
        host === 'localhost' ||
        host === '[::1]' ||
        host.endsWith('.localhost') ||
        host.endsWith('.ts.net')
      )
    } catch {
      return false
    }
  }

  function isLoopback(address: string | undefined) {
    return address === '127.0.0.1' || address === '::1' || address === '::ffff:127.0.0.1'
  }

  async function handleSendReport(req: Request, trustedLoopback: boolean): Promise<Response> {
    const body = (await req.json().catch(() => ({}))) as {
      jumpIds?: string[]
      captureId?: string
      note?: string
      feature?: string
      to?: string
      videoBase64?: string
      videoName?: string
      videoPath?: string
    }
    const phone = [...phones.values()][0]
    const loadedCap = body.captureId ? loadCapture(body.captureId) : undefined
    const allJumps = loadedCap ? loadedCap.capture.jumps : (phone?.jumps ?? [])
    const selectedJumps = Array.isArray(body.jumpIds)
      ? allJumps.filter((j) => body.jumpIds!.includes(j.id))
      : allJumps
    const annotations = loadedCap?.annotations ?? []

    const reportId = `rpt_${Date.now().toString(36)}_${crypto.randomUUID().slice(0, 6)}`
    const outDir = join(repoRoot, '.lab-output', 'reports')
    mkdirSync(outDir, { recursive: true })

    let resolvedVideoPath: string | undefined
    if (body.videoPath) {
      if (!trustedLoopback) return json({ error: 'Local videoPath is only allowed from trusted loopback' }, 403)
      const ext = extname(body.videoPath).toLowerCase()
      if (!['.mp4', '.mov'].includes(ext)) return json({ error: 'videoPath must be a .mp4 or .mov file' }, 400)
      if (existsSync(body.videoPath)) resolvedVideoPath = body.videoPath
    } else if (body.videoBase64) {
      const rawExt = extname(body.videoName || '.mp4').toLowerCase()
      const ext = ['.mp4', '.mov'].includes(rawExt) ? rawExt : '.mp4'
      resolvedVideoPath = join(outDir, `${reportId}-video${ext}`)
      const raw = body.videoBase64.replace(/^data:[^;]+;base64,/, '')
      writeFileSync(resolvedVideoPath, Buffer.from(raw, 'base64'))
    }

    const videoAnalysis = resolvedVideoPath
      ? runFindJumpsOnVideo(resolvedVideoPath, outDir, reportId)
      : { jumps: [] }
    // Only upload a video file that passed video probing/analysis (`jsonPath` written by find-jumps.py).
    const verifiedVideoPath = videoAnalysis.jsonPath ? resolvedVideoPath : undefined

    const effectiveValues = loadedCap?.capture.values ?? phone?.values ?? {}
    const effectiveApp = loadedCap?.capture.appBuild ?? phone?.app ?? '?'
    const effectiveDevice = loadedCap?.capture.device ?? phone?.device ?? 'iPhone'
    const valuesSnippet = phone ? valuesText(phone.schema, effectiveValues, undefined, effectiveApp) : ''
    const playgroundStatus: PlaygroundStatus = loadedCap
      ? {
          active: loadedCap.capture.playground as any,
          timeScale: loadedCap.capture.timeScale,
          lastReplay: `scenario:${loadedCap.capture.scenarioID}`,
        }
      : (phone?.playgroundStatus ?? {})

    const tracePayload = {
      reportId,
      captureId: body.captureId,
      createdAt: new Date().toISOString(),
      device: effectiveDevice,
      appBuild: effectiveApp,
      playgroundStatus,
      values: effectiveValues,
      valuesSnippet,
      jumps: selectedJumps,
      annotations,
      videoJumps: videoAnalysis.jumps,
      note: body.note ?? '',
    }
    const tracePath = join(outDir, `${reportId}.json`)
    writeFileSync(tracePath, JSON.stringify(tracePayload, null, 2) + '\n')

    const feature = (body.feature?.trim() || 'OC-303').toUpperCase()
    const routeTo = body.to?.trim() || 'grizzlefoot'
    const playerTarget = body.captureId ? `capture=${encodeURIComponent(body.captureId)}` : `report=${encodeURIComponent(reportId)}`
    const playerUrl = `http://127.0.0.1:${actualLoopbackPort}/?${playerTarget}`

    let sheetUrl: string | undefined
    let videoUrl: string | undefined
    let boardPosted = false
    let boardError: string | undefined

    const board = options?.boardConfig !== undefined ? (options.boardConfig ?? undefined) : loadBoardConfig()
    if (board) {
      const uploadMedia = async (filePath: string, contentType: string): Promise<string | undefined> => {
        try {
          const res = await fetch(`${board.url}/api/media`, {
            method: 'POST',
            headers: {
              Authorization: `Bearer ${board.token}`,
              'Content-Type': contentType,
              'X-Filename': basename(filePath),
            },
            body: Bun.file(filePath),
          })
          if (!res.ok) return undefined
          const data = (await res.json()) as { url?: string }
          return data.url
        } catch {
          return undefined
        }
      }

      if (videoAnalysis.sheetPath) {
        sheetUrl = await uploadMedia(videoAnalysis.sheetPath, 'image/jpeg')
      }
      if (verifiedVideoPath) {
        const ext = extname(verifiedVideoPath).toLowerCase()
        const mime = ext === '.mov' ? 'video/quicktime' : 'video/mp4'
        videoUrl = await uploadMedia(verifiedVideoPath, mime)
      }
    }

    const markdown = formatJumpReportMarkdown({
      reportId,
      device: effectiveDevice,
      appBuild: effectiveApp,
      playgroundStatus,
      jumps: selectedJumps,
      annotations,
      videoJumps: videoAnalysis.jumps,
      valuesSnippet,
      note: body.note,
      sheetUrl,
      videoUrl,
      playerUrl,
      captureId: body.captureId,
    })

    if (board) {
      try {
        const rpcBody = {
          jsonrpc: '2.0',
          id: 1,
          method: 'tools/call',
          params: {
            name: 'comment',
            arguments: {
              as: 'Zompbean',
              feature,
              to: routeTo,
              text: markdown,
            },
          },
        }
        const res = await fetch(`${board.url}/mcp`, {
          method: 'POST',
          headers: {
            Authorization: `Bearer ${board.token}`,
            'Content-Type': 'application/json',
            Accept: 'application/json, text/event-stream',
          },
          body: JSON.stringify(rpcBody),
        })
        if (res.ok) {
          boardPosted = true
        } else {
          boardError = `${res.status} ${await res.text()}`
        }
      } catch (e) {
        boardError = (e as Error).message
      }
    }

    return json({
      ok: true,
      reportId,
      captureId: body.captureId,
      feature,
      routedTo: routeTo,
      boardPosted,
      boardError,
      tracePath,
      jumpCount: selectedJumps.length,
      annotationCount: annotations.length,
      videoJumps: videoAnalysis.jumps,
      markdown,
    })
  }

  function makeHandler(listener: 'loopback' | 'phone') {
    return async (req: Request, server: import('bun').Server<SocketData>): Promise<Response | undefined> => {
      const url = new URL(req.url)
      const origin = req.headers.get('origin')
      const trusted = listener === 'loopback' && isLoopback(server.requestIP(req)?.address) && (!origin || isLocalOrigin(origin))
      const authorized = trusted || url.searchParams.get('code') === code || req.headers.get('x-tune-code') === code

      if (url.pathname === '/phone') {
        return server.upgrade(req, { data: { role: 'phone', trusted } satisfies SocketData })
          ? undefined
          : new Response('Expected a WebSocket', { status: 400 })
      }
      if (listener === 'phone' && !authorized) return new Response('Not found', { status: 404 })
      if (!authorized) return new Response('Pairing code required', { status: 401 })

      try {
        // Dynamic capture routes: /api/captures/:id and /api/captures/:id/annotations
        const capMatch = url.pathname.match(/^\/api\/captures\/([^/]+)(?:\/(annotations))?$/)
        if (capMatch) {
          const capId = decodeURIComponent(capMatch[1])
          const sub = capMatch[2]
          if (req.method === 'GET' && !sub) {
            const loaded = loadCapture(capId)
            return loaded ? json(loaded) : json({ error: `No capture ${capId}` }, 404)
          }
          if (req.method === 'POST' && sub === 'annotations') {
            const body = (await req.json()) as Partial<CaptureAnnotation>
            const annotations = saveAnnotation(capId, body)
            broadcast()
            return json({ ok: true, annotations })
          }
        }

        switch (`${req.method} ${url.pathname}`) {
          case 'GET /':
            return new Response(page, { headers: { 'content-type': 'text/html; charset=utf-8' } })
          case 'GET /tune-page.js':
            return new Response(await tunePageBundle(), { headers: { 'content-type': 'text/javascript; charset=utf-8' } })
          case 'GET /ui':
            return server.upgrade(req, { data: { role: 'ui', trusted } satisfies SocketData })
              ? undefined
              : new Response('Expected a WebSocket', { status: 400 })
          case 'GET /api/state':
            return json(state())
          case 'GET /api/scenarios':
            return json({ scenarios: loadScenarios(scenariosDir) })
          case 'POST /api/scenarios/run': {
            const body = (await req.json().catch(() => ({}))) as {
              id?: string
              scenario?: PlaygroundScenario
              slowmo?: number
              loop?: boolean
              wait?: boolean
              timeoutMs?: number
            }
            const scenarios = loadScenarios(scenariosDir)
            const found = body.scenario ?? scenarios.find((s) => s.id === body.id)
            if (!found) return json({ error: `Unknown scenario ${body.id ?? ''}` }, 404)
            const scenario: PlaygroundScenario = {
              ...found,
              ...(typeof body.slowmo === 'number' ? { timeScale: body.slowmo } : {}),
            }
            const cmd = { action: 'runScenario', flag: !!body.loop, scenario }
            let waitPromise: Promise<MotionCapture | null> | undefined
            if (body.wait && !body.loop && phones.size > 0) {
              const timeoutMs = body.timeoutMs ?? 20_000
              waitPromise = new Promise<MotionCapture | null>((resolve) => {
                const waiter = { scenarioID: scenario.id, resolve: (c: MotionCapture) => resolve(c) }
                captureWaiters.push(waiter)
                setTimeout(() => {
                  const idx = captureWaiters.indexOf(waiter)
                  if (idx >= 0) captureWaiters.splice(idx, 1)
                  resolve(null)
                }, timeoutMs)
              })
            }
            toPhones({ type: 'playgroundCommand', command: cmd })
            applyOptimisticCommand(cmd)
            const capture = waitPromise ? await waitPromise : undefined
            return json({ ok: true, scenario, capture, phones: phones.size })
          }
          case 'GET /api/captures':
            return json({ captures: listCaptures() })
          case 'POST /api/captures': {
            const body = (await req.json()) as MotionCapture
            if (!body.id || !Array.isArray(body.frames)) return json({ error: 'Expected {id, frames}' }, 400)
            const saved = saveCapture(body)
            broadcast()
            return json({ ok: true, capture: saved })
          }
          case 'GET /api/compare': {
            const beforeId = url.searchParams.get('before') ?? ''
            const afterId = url.searchParams.get('after') ?? ''
            const b = loadCapture(beforeId)?.capture
            const a = loadCapture(afterId)?.capture
            if (!b || !a) return json({ error: 'Both before and after capture IDs are required' }, 404)
            return json({ ok: true, comparison: compareCaptures(b, a), before: b, after: a })
          }
          case 'POST /api/compare': {
            const body = (await req.json()) as { beforeId?: string; afterId?: string; before?: MotionCapture; after?: MotionCapture }
            const b = body.before ?? (body.beforeId ? loadCapture(body.beforeId)?.capture : undefined)
            const a = body.after ?? (body.afterId ? loadCapture(body.afterId)?.capture : undefined)
            if (!b || !a) return json({ error: 'Expected {beforeId, afterId} or {before, after}' }, 400)
            return json({ ok: true, comparison: compareCaptures(b, a) })
          }
          case 'GET /api/jumps': {
            const phone = [...phones.values()][0]
            return json({
              jumps: phone?.jumps ?? [],
              playgroundStatus: phone?.playgroundStatus ?? null,
            })
          }
          case 'POST /api/jumps/clear': {
            const cmd = { action: 'clearJumps' }
            toPhones({ type: 'playgroundCommand', command: cmd })
            applyOptimisticCommand(cmd)
            return json({ ok: true, phones: phones.size })
          }
          case 'POST /api/slowmo': {
            const body = (await req.json().catch(() => ({}))) as { scale?: number }
            const scale = Number(body.scale)
            if (!Number.isFinite(scale) || scale <= 0) return json({ error: 'Expected {scale}' }, 400)
            toPhones({ type: 'slowmo', scale })
            applyOptimisticCommand({ action: 'timeScale', number: scale })
            return json({ ok: true, scale, phones: phones.size })
          }
          case 'POST /api/report':
            return await handleSendReport(req, trusted)
          case 'GET /qr.svg': {
            const link = url.searchParams.get('simulator') ? links().simulator : links().phone ?? links().simulator
            const svg = link && qrSVG(link)
            return svg ? new Response(svg, { headers: { 'content-type': 'image/svg+xml' } }) : new Response('No QR (brew install qrencode)', { status: 404 })
          }
          case 'POST /api/set': {
            const body = (await req.json()) as { key?: string; value?: unknown; values?: Record<string, unknown> }
            const pairs = body.values ? Object.entries(body.values) : body.key ? [[body.key, body.value] as const] : []
            if (pairs.length === 0) return json({ error: 'Expected {key, value} or {values}' }, 400)
            if (phones.size === 0) return json({ error: 'No phone connected' }, 409)
            const results = await Promise.all(pairs.map(([k, v]) => setValue(k, v)))
            return json({ ok: true, results })
          }
          case 'POST /api/reset': {
            const body = (await req.json().catch(() => ({}))) as { key?: string; group?: string }
            if (phones.size === 0) return json({ error: 'No phone connected' }, 409)
            if (body.key) return json({ ok: true, results: [await setValue(body.key, null)] })
            toPhones({ type: 'resetAll', group: body.group ?? null })
            return json({ ok: true })
          }
          case 'POST /api/preset': {
            const body = (await req.json()) as { key?: string; index?: number }
            if (!body.key || typeof body.index !== 'number') return json({ error: 'Expected {key, index}' }, 400)
            toPhones({ type: 'preset', key: body.key, index: body.index })
            return json({ ok: true, phones: phones.size })
          }
          case 'POST /api/randomize': {
            const body = (await req.json()) as { group?: string }
            if (!body.group) return json({ error: 'Expected {group}' }, 400)
            if (phones.size === 0) return json({ error: 'No phone connected' }, 409)
            toPhones({ type: 'randomize', group: body.group })
            return json({ ok: true, phones: phones.size })
          }
          case 'POST /api/undo': {
            const body = (await req.json()) as { group?: string }
            if (!body.group) return json({ error: 'Expected {group}' }, 400)
            if (phones.size === 0) return json({ error: 'No phone connected' }, 409)
            toPhones({ type: 'undoRoll', group: body.group })
            return json({ ok: true, phones: phones.size })
          }
          case 'POST /api/hide': {
            const body = (await req.json()) as { group?: string; hidden?: boolean }
            if (!body.group) return json({ error: 'Expected {group, hidden}' }, 400)
            toPhones({ type: 'hide', group: body.group, hidden: body.hidden !== false })
            return json({ ok: true, phones: phones.size })
          }
          case 'POST /api/panel': {
            const body = (await req.json()) as { shown?: boolean }
            toPhones({ type: 'panel', shown: !!body.shown })
            return json({ ok: true, phones: phones.size })
          }
          case 'POST /api/playground': {
            const body = (await req.json().catch(() => ({}))) as {
              playground?: string | null
              command?: any
              action?: string
              value?: string
              key?: string
              number?: number
              flag?: boolean
              scenario?: PlaygroundScenario
            }
            if (body.command || body.action) {
              const cmd = body.command ?? {
                action: body.action,
                value: body.value,
                key: body.key,
                number: body.number,
                flag: body.flag,
                scenario: body.scenario,
              }
              toPhones({ type: 'playgroundCommand', command: cmd })
              applyOptimisticCommand(cmd)
              return json({ ok: true, command: cmd, phones: phones.size })
            }
            const pg = body.playground ?? null
            toPhones({ type: 'playground', playground: pg })
            applyOptimisticCommand({ action: 'select', value: pg })
            return json({ ok: true, playground: pg, phones: phones.size })
          }
          case 'GET /api/values': {
            const phone = [...phones.values()][0]
            return new Response(
              phone ? valuesText(phone.schema, phone.values, url.searchParams.get('group') ?? undefined, phone.app || '?') : '',
              { headers: { 'content-type': 'text/plain; charset=utf-8' } },
            )
          }
          case 'GET /api/swift': {
            const phone = [...phones.values()][0]
            return new Response(phone ? swift(phone.schema, phone.values, url.searchParams.get('group') ?? undefined) : '', {
              headers: { 'content-type': 'text/plain; charset=utf-8' },
            })
          }
        }
      } catch (error) {
        return json({ error: (error as Error).message }, 400)
      }
      return new Response('Not found', { status: 404 })
    }
  }

  const websocket = {
    open(ws: ServerWebSocket<SocketData>) {
      if (ws.data.role === 'ui') {
        uis.add(ws)
        ws.send(JSON.stringify({ type: 'state', state: state() }))
        return
      }
      setTimeout(() => {
        if (!phones.has(ws)) ws.close(4401, 'Pairing code required')
      }, 5000)
    },
    message(ws: ServerWebSocket<SocketData>, raw: string | Buffer) {
      let message: any
      try {
        message = JSON.parse(String(raw))
      } catch {
        return
      }
      if (ws.data.role === 'ui') {
        if (message.type === 'set') setValue(message.key, message.value).catch(() => {})
        if (message.type === 'setValues') { try { setValues(message.values) } catch {} }
        if (message.type === 'resetAll') toPhones({ type: 'resetAll', group: message.group ?? null })
        if (message.type === 'randomize' && message.group) toPhones({ type: 'randomize', group: message.group })
        if (message.type === 'undoRoll' && message.group) toPhones({ type: 'undoRoll', group: message.group })
        if (message.type === 'panel') toPhones({ type: 'panel', shown: !!message.shown })
        if (message.type === 'playground') {
          toPhones({ type: 'playground', playground: message.playground ?? null })
          applyOptimisticCommand({ action: 'select', value: message.playground ?? null })
        }
        if (message.type === 'playgroundCommand' && message.command) {
          toPhones({ type: 'playgroundCommand', command: message.command })
          applyOptimisticCommand(message.command)
        }
        if (message.type === 'slowmo' && typeof message.scale === 'number') {
          toPhones({ type: 'slowmo', scale: message.scale })
          applyOptimisticCommand({ action: 'timeScale', number: message.scale })
        }
        if (message.type === 'preset') toPhones({ type: 'preset', key: message.key, index: message.index })
        if (message.type === 'hide') toPhones({ type: 'hide', group: message.group, hidden: !!message.hidden })
        return
      }
      if (!phones.has(ws)) {
        if (message.type !== 'hello' || message.code !== code) {
          ws.close(4401, 'Wrong pairing code')
          return
        }
        const phone: Phone = {
          id: crypto.randomUUID().slice(0, 8),
          device: String(message.device ?? 'iPhone'),
          app: String(message.app ?? ''),
          connectedAt: new Date().toISOString(),
          capabilities: Array.isArray(message.capabilities) ? message.capabilities.filter((c: unknown) => typeof c === 'string') : [],
          schema: Array.isArray(message.schema) ? message.schema : [],
          values: message.values ?? {},
          context: message.context ?? { id: 'session', groups: [] },
          hidden: Array.isArray(message.hidden) ? message.hidden : [],
          canUndo: Array.isArray(message.canUndo) ? message.canUndo : [],
          presets: Array.isArray(message.presets) ? message.presets : [],
          playgroundStatus: message.playgroundStatus ?? {},
          jumps: Array.isArray(message.jumps) ? message.jumps : [],
        }
        phones.set(ws, phone)
        ws.send(JSON.stringify({ type: 'welcome', name: hostname().split('.')[0], capabilities: ['values'] }))
        console.log(`${phone.device} connected (${phone.app}), ${phone.schema.length} tunables`)
        broadcast()
        return
      }
      const phone = phones.get(ws)!
      if (message.type === 'registered' && message.descriptor?.key) {
        if (!phone.schema.some((d) => d.key === message.descriptor.key)) phone.schema.push(message.descriptor)
      } else if (message.type === 'context' && message.context?.id) {
        phone.context = message.context
      } else if (message.type === 'hidden' && Array.isArray(message.groups)) {
        phone.hidden = message.groups
      } else if (message.type === 'canUndo' && Array.isArray(message.groups)) {
        phone.canUndo = message.groups
      } else if (message.type === 'presets' && message.set?.key) {
        phone.presets = [...phone.presets.filter((p) => p.key !== message.set.key), message.set]
      } else if (message.type === 'playgroundStatus' && message.playgroundStatus) {
        phone.playgroundStatus = message.playgroundStatus
      } else if (message.type === 'jumps' && Array.isArray(message.jumps)) {
        phone.jumps = message.jumps
      } else if (message.type === 'capture' && message.capture?.id) {
        saveCapture(message.capture as MotionCapture)
      } else if (message.type === 'value' && typeof message.key === 'string') {
        receiveValue(phone, message.key, message.value)
      } else if (message.type === 'values' && message.values && typeof message.values === 'object' && !Array.isArray(message.values)) {
        for (const [key, value] of Object.entries(message.values)) receiveValue(phone, key, value as Value | null)
      }
      broadcast()
    },
    close(ws: ServerWebSocket<SocketData>) {
      uis.delete(ws)
      const phone = phones.get(ws)
      if (phone) {
        phones.delete(ws)
        console.log(`${phone.device} disconnected`)
        broadcast()
      }
    },
  }

  const loopback = Bun.serve<SocketData>({ hostname: '127.0.0.1', port: loopbackPort, fetch: makeHandler('loopback'), websocket })
  actualLoopbackPort = loopback.port
  let phoneServer: import('bun').Server<SocketData> | undefined
  if (net.ip) {
    phoneServer = Bun.serve<SocketData>({ hostname: net.ip, port: phonePort, fetch: makeHandler('phone'), websocket })
  }
  for (const ip of lan) {
    try {
      const server = Bun.serve<SocketData>({ hostname: ip, port: phonePort, fetch: makeHandler('phone'), websocket })
      phoneServer ??= server
    } catch (error) {
      console.log(`Couldn’t listen on ${ip}: ${(error as Error).message}`)
    }
  }

  return {
    loopback,
    phoneServer,
    code,
    links,
    stop() {
      loopback.stop(true)
      phoneServer?.stop(true)
    },
  }
}

const page = /* html */ `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Tune</title>
<style>
  :root { color-scheme: light dark; --bg: #f5f5f7; --card: #fff; --line: #00000012; --dim: #6e6e73; --hot: #ff9500; --tint: #0a84ff; --red: #ff3b30; --purple: #af52de; --green: #34c759 }
  @media (prefers-color-scheme: dark) { :root { --bg: #000; --card: #1c1c1e; --line: #ffffff1a; --dim: #98989d } }
  * { box-sizing: border-box } body { margin: 0; font: 13px -apple-system, system-ui, sans-serif; background: var(--bg) }
  .connection-header { display: flex; align-items: center; gap: 12px; padding: 8px 20px; border-bottom: 1px solid var(--line); font-size: 12px }
  .connection-header button { margin-left: auto; border: 0; background: none; color: var(--dim); font: inherit; cursor: pointer }
  #knobsHost { --k-page-dim: 0.2 }
  header h1 { font-size: 15px; margin: 0 } .dim { color: var(--dim) } .dot { width: 8px; height: 8px; border-radius: 4px; display: inline-block; background: #8e8e93; margin-right: 4px }
  .dot.on { background: var(--green) } main { max-width: 1680px; margin: 0 auto }
  .legacy-host > section { background: transparent; padding: 0; margin: 0 }
  .legacy-host .ghead h2 { display: none }
  .ghead { display: flex; align-items: center; gap: 6px; min-height: 32px; flex-wrap: wrap } .ghead h2 { font-size: 13px; margin: 0; flex: 1 } .count { color: var(--hot); font-weight: 600; font-size: 12px }
  h3 { font-size: 11px; color: var(--dim); font-weight: 600; text-transform: uppercase; letter-spacing: .04em; margin: 10px 0 4px }
  .row { display: grid; grid-template-columns: 170px 1fr 52px; align-items: center; gap: 10px; min-height: 26px }
  .row .label { white-space: nowrap; overflow: hidden; text-overflow: ellipsis } .row:not(.changed) .label { color: var(--dim) }
  input[type=range] { width: 100%; accent-color: var(--tint) } .changed input[type=range] { accent-color: var(--hot) }
  .val { font: 12px ui-monospace, monospace; text-align: right; cursor: default } .changed .val { color: var(--hot); cursor: pointer }
  .legacy-host button { font: inherit; border: 0; background: none; color: var(--dim); cursor: pointer; border-radius: 6px; padding: 4px 8px }
  .legacy-host button:hover { background: var(--line); color: inherit } .legacy-host button:disabled { opacity: .35; cursor: default; background: none }
  button.primary { background: var(--tint); color: #fff; font-weight: 600 } button.primary:hover { opacity: .9 }
  button.dice { display: inline-flex; align-items: center; justify-content: center; padding: 4px 6px }
  .chips { display: flex; flex-wrap: wrap; gap: 5px; margin: 4px 0 } .chips button { background: var(--line); border-radius: 99px; font-size: 12px; font-weight: 600; padding: 4px 10px; color: inherit }
  .chips button b { color: var(--dim); font-weight: 600; margin-right: 3px } .chips button.sel { background: var(--tint); color: #fff } .chips button.sel b { color: #fffc }
  .chips button.slow-sel { background: var(--purple); color: #fff }
  .chips button.action { background: color-mix(in srgb, var(--tint) 15%, transparent); color: var(--tint) }
  .context { display: flex; align-items: center; gap: 8px; margin: 0 0 10px; font-size: 13px; flex-wrap: wrap } .context b { font-size: 15px }
  .toggle.on { background: var(--line); color: inherit; font-weight: 600 }
  .pair { text-align: center; padding: 24px } .pair img { width: 220px; background: #fff; border-radius: 10px; padding: 10px }
  .pair .code { font: 600 28px ui-monospace, monospace; letter-spacing: .12em; margin: 8px 0 }
  .pairmore { margin: 6px 12px } .pairmore summary { cursor: pointer; font-size: 12px } .pairmore img { margin-top: 8px }
  #aside img { width: 100%; max-width: 220px; background: #fff; border-radius: 8px; padding: 6px }
  pre { white-space: pre-wrap; word-break: break-all; font: 11px ui-monospace, monospace; background: var(--line); padding: 8px; border-radius: 8px; margin: 6px 0; max-height: 220px; overflow: auto }
  .hidden-groups { color: var(--dim); font-size: 12px }
  .jump-badge { display: inline-block; padding: 2px 7px; border-radius: 99px; font-size: 11px; font-weight: 700; background: var(--red); color: #fff }
  .jump-badge.ok { background: var(--line); color: var(--dim) }
  .jump-list { display: flex; flex-direction: column; gap: 6px; margin: 8px 0; max-height: 260px; overflow: auto }
  .jump-item { display: flex; align-items: flex-start; gap: 8px; padding: 7px 10px; border-radius: 8px; background: var(--line); font-size: 12px }
  .jump-item .jmeta { flex: 1; min-width: 0 }
  .jump-item .jtitle { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; font-weight: 600 }
  .jump-item .jrows { font: 11px ui-monospace, monospace; color: var(--dim); margin-top: 2px; word-break: break-all }
  .report-bar { display: flex; flex-direction: column; gap: 8px; margin-top: 10px; padding-top: 10px; border-top: 1px solid var(--line) }
  .report-inputs { display: flex; gap: 6px; flex-wrap: wrap }
  .report-inputs input[type=text], select { font: inherit; padding: 5px 8px; border-radius: 6px; border: 1px solid var(--line); background: var(--bg); color: inherit }
  .dropzone { border: 1px dashed var(--dim); border-radius: 8px; padding: 8px 10px; font-size: 12px; color: var(--dim); text-align: center; cursor: pointer }
  .dropzone.has-file { border-color: var(--tint); color: var(--tint); font-weight: 600 }
  .player-stage { display: flex; gap: 16px; align-items: flex-start; flex-wrap: wrap; margin: 10px 0 }
  .canvas-col { display: flex; flex-direction: column; align-items: center; gap: 6px; flex: 0 1 280px; width: 280px; max-width: 100%; min-width: 0 }
  canvas.viewport { border-radius: 18px; border: 1px solid var(--line); background: #111114; cursor: crosshair; width: min(280px, 100%); height: auto }
  .scrubber-bar { display: flex; flex-direction: column; gap: 6px; padding: 8px 10px; border-radius: 10px; background: var(--line) }
  .scrubber-controls { display: flex; align-items: center; gap: 6px; flex-wrap: wrap }
  .marker-track { position: relative; height: 14px; background: var(--bg); border-radius: 7px; overflow: hidden }
  .marker-tick { position: absolute; top: 0; bottom: 0; width: 4px; background: var(--red); cursor: pointer }
  .marker-tick.ann { background: var(--tint) }
  .hud-box { font: 11px ui-monospace, monospace; padding: 8px 10px; border-radius: 8px; background: var(--line); min-width: 240px; flex: 1 }
  .tune-jump-detail { white-space: pre-wrap; overflow: auto; max-height: 160px; font-size: 12px; padding: 8px 12px }
  .playground-shell { display: flex; align-items: flex-start; gap: 20px; max-width: 1760px; margin: 0 auto; padding: 14px 18px }
  .sim-stage { position: sticky; top: 14px; flex: 0 0 360px; width: 360px; display: flex; flex-direction: column; gap: 10px; background: var(--card); border: 1px solid var(--line); border-radius: 16px; padding: 12px }
  .sim-stage[hidden] { display: none !important }
  .sim-head { display: flex; align-items: center; justify-content: space-between; gap: 8px; font-size: 12px }
  .sim-frame-wrap { width: 100%; aspect-ratio: 440 / 956; border-radius: 24px; overflow: hidden; border: 1px solid var(--line); background: #000 }
  .sim-frame-wrap iframe { width: 100%; height: 100%; border: 0; display: block; background: #000 }
  .sim-quick { display: flex; flex-wrap: wrap; gap: 5px }
  .sim-quick button, .sim-head a { font: 600 11px -apple-system, system-ui, sans-serif; border: 1px solid var(--line); background: var(--bg); color: inherit; border-radius: 99px; padding: 5px 10px; cursor: pointer; text-decoration: none }
  .sim-quick button.primary { background: var(--tint); color: #fff; border-color: transparent }
  .sim-quick button.slow { background: color-mix(in srgb, var(--purple) 18%, transparent); color: var(--purple); border-color: transparent }
  .sim-bake-box { font: 11px ui-monospace, monospace; background: var(--bg); border: 1px solid var(--line); border-radius: 10px; padding: 8px 10px }
  .sim-bake-box pre { margin: 6px 0 0; max-height: 140px }
  #knobsHost { flex: 1; min-width: 0 }
  @media (max-width: 1020px) { .playground-shell { flex-direction: column } .sim-stage { position: static; width: 100%; max-width: 420px; margin: 0 auto } }
</style></head><body>
<header class="connection-header"><span id="status" class="dim">Connecting…</span><button id="copyAllSwift" hidden>Copy as Swift</button></header>
<div class="playground-shell">
  <aside id="simStage" class="sim-stage" hidden>
    <div class="sim-head">
      <b>Live Simulator</b>
      <a id="simOpenTab" href="#" target="_blank" rel="noopener">Open Stream ↗</a>
    </div>
    <div class="sim-frame-wrap"><iframe id="simIframe" title="iOS Simulator Stream" allow="clipboard-read; clipboard-write"></iframe></div>
    <div class="sim-quick">
      <button class="primary" data-moment-replay="launchBloom">▶ Bloom</button>
      <button class="primary" data-moment-replay="plusMenu">▶ + Menu</button>
      <button class="primary" data-moment-replay="plusPhotos">▶ + → Photos</button>
      <button data-moment-replay="modelList">▶ Model Picker</button>
      <button data-moment-replay="drawer">▶ Drawer</button>
      <button data-moment-replay="send">▶ Send</button>
    </div>
    <div class="sim-quick">
      <button data-moment-speed="1">1×</button>
      <button class="slow" data-moment-speed="0.5">0.5×</button>
      <button class="slow" data-moment-speed="0.25">0.25×</button>
      <button id="simLoopToggle" data-loop="0">Loop: Off</button>
      <button id="simResetAll">Native today</button>
      <button id="simCopyBake" class="primary">Export / Bake</button>
    </div>
    <div class="sim-bake-box">
      <div style="display:flex;justify-content:space-between;align-items:center">
        <b>bun scripts/tune.ts bake</b>
        <span id="simChangedCount" class="dim">0 changed</span>
      </div>
      <pre id="simBakePreview" class="dim">Native today (no overrides)</pre>
    </div>
  </aside>
  <main id="knobsHost"></main>
</div>
<div id="legacyHosts" hidden>
  <div id="pairCard" class="legacy-host pair"></div>
  <div id="scenariosCard" class="legacy-host"></div>
  <div id="playerCard" class="legacy-host"></div>
  <div id="jumpsCard" class="legacy-host"></div>
<div id="aside" class="legacy-host">
  <details class="pairmore"><summary class="dim">Changed Values</summary><pre id="swift" class="dim">Nothing changed</pre><div><button id="copyValues">Copy Values</button><button id="copy">Copy as Swift</button></div></details>
  <details class="pairmore"><summary class="dim">Pair Another iPhone</summary>
    <img id="qr" alt="Tune link QR code" onerror="this.style.display='none'">
    <p class="dim">Code <b id="code"></b></p><button id="copyLink">Copy Link</button>
  </details>
</div></div>
<script type="module">
const params = new URLSearchParams(location.search)
const q = params.get('code') ? '?code=' + encodeURIComponent(params.get('code')) : ''
const { createTuneUI } = await import('/tune-page.js' + q)
let state = null, ws
let unselectedJumpIds = new Set(), reportNote = '', reportFeature = 'OC-303', attachedVideo = null, reportStatus = '', reportSending = false
let activeCapture = null, activeAnnotations = [], compareCapture = null, compareData = null
let playerFrameIdx = 0, playerPlaying = false, playerRate = 0.25, playerTimer = null
let hoverInfo = null, pendingAnnotationRect = null, pendingAnnotationNote = '', playerSeekKey = null
let renderedCaptures = null
const $ = (id) => document.getElementById(id)

const PG_TRANSCRIPT_PRESETS = [
  ['allRows', 'Everything'], ['streaming', 'Streaming'], ['markdown', 'Markdown'],
  ['tools', 'Tools & Bands'], ['errors', 'Errors & History'], ['draft', 'Draft']
]
const PG_TRANSCRIPT_REPLAYS = [
  ['stream', 'Stream Reply'], ['title', 'Title Loading'], ['promote', 'Steer & Promote'], ['tools', 'Tool Burst'],
  ['send', 'Send'], ['disclosures', 'Disclosures'], ['jump', 'Jump'],
  ['new', 'New Divider'], ['permission', 'Permission'], ['question', 'Question']
]
const PG_DRAWER_PRESETS = [
  ['richMix', 'Rich Mix'], ['catchUp', 'Catch Up'], ['busyFleet', 'Busy Fleet'], ['dense', 'Dense (50)'],
  ['minimal', 'Minimal (3)'], ['empty', 'Empty'], ['offline', 'Offline']
]
const PG_DRAWER_SHORTCUTS = [
  ['both', 'Both Shortcuts'], ['catchUp', 'Catch Up Only'], ['whatsNew', 'What’s New Only'], ['none', 'No Shortcuts']
]
const PG_DRAWER_SECTIONS = [
  ['both', 'Pinned + Recents'], ['recentsOnly', 'Recents Only'], ['pinnedOnly', 'Pinned Only']
]
const PG_COMPOSER_CATEGORIES = {
  'Composer': [
    ['empty', 'Empty'], ['typingOneLine', '1 Line'], ['multiLine', 'Multi-Line'],
    ['attachments', 'Attachments'], ['withPills', 'With Pills'], ['runningStop', 'Running (Stop)'], ['keyboardUp', 'Keyboard Up']
  ],
  'Dictation': [
    ['dictationHold', 'Hold to Talk'], ['dictationLocked', 'Locked (Streaming)'],
    ['dictationCancelArmed', 'Cancel Armed'], ['dictationFinishing', 'Finishing']
  ],
  'Voice Call': [
    ['callConnecting', 'Connecting'], ['callIdle', 'Connected Idle'], ['callYouSpeaking', 'You Speaking'],
    ['callAgentSpeaking', 'Agent Speaking'], ['callBothSpeaking', 'Both Speaking'], ['callMuted', 'Muted'],
    ['callReconnecting', 'Reconnecting'], ['callCaptions', 'Streaming Captions'], ['callNeedsInput', 'Call Needs Input'],
    ['callEnded', 'Call Ended'], ['callFailed', 'Call Failed']
  ],
  'Panels & Docks': [
    ['permissionDock', 'Permission Dock'], ['questionDock', 'Question Dock'], ['modelList', 'Model List'],
    ['levelPickerBars', 'Level (Bars)'], ['levelPickerPill', 'Level (Pill)'], ['attachmentMenu', '+ Menu'], ['photoCard', 'Photo Card']
  ]
}

function connect() {
  ws = new WebSocket((location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + '/ui' + q)
  ws.onmessage = (e) => { const m = JSON.parse(e.data); if (m.type === 'state') { state = m.state; scheduleRender() } }
  ws.onclose = () => setTimeout(connect, 1000)
}
const send = (m) => ws && ws.readyState === 1 && ws.send(JSON.stringify(m))
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c])
const title = (s) => s.replace(/([a-z])([A-Z])/g, '$1 $2').replace(/^./, (c) => c.toUpperCase())
function copy(text) { navigator.clipboard.writeText(text) }

const tuneUI = createTuneUI({
  host: $('knobsHost'),
  elements: Object.fromEntries(['pairCard', 'aside', 'scenariosCard', 'playerCard', 'jumpsCard'].map(id => [id, $(id)])),
  send,
  inspect: jump => openJumpInPlayer(jump),
  included: id => !unselectedJumpIds.has(id),
  toggleIncluded: id => { if (unselectedJumpIds.has(id)) unselectedJumpIds.delete(id); else unselectedJumpIds.add(id) },
  clearJumps: () => { unselectedJumpIds.clear(); fetch('/api/jumps/clear' + q, { method: 'POST' }) },
  transcriptPresets: PG_TRANSCRIPT_PRESETS, transcriptReplays: PG_TRANSCRIPT_REPLAYS,
  drawerPresets: PG_DRAWER_PRESETS, drawerShortcuts: PG_DRAWER_SHORTCUTS, drawerSections: PG_DRAWER_SECTIONS,
  composerCategories: PG_COMPOSER_CATEGORIES,
})

async function openCaptureInPlayer(captureId, seekFrameNumber) {
  const res = await fetch('/api/captures/' + encodeURIComponent(captureId) + q)
  if (!res.ok) return
  const data = await res.json()
  activeCapture = data.capture
  activeAnnotations = data.annotations || []
  compareCapture = null
  compareData = null
  if (typeof seekFrameNumber === 'number') {
    const idx = (activeCapture.frames || []).findIndex((f) => Number(f.index ?? f.f) === seekFrameNumber)
    playerFrameIdx = idx >= 0 ? idx : 0
  } else {
    playerFrameIdx = 0
  }
  stopPlayerLoop()
  renderPlayerCard()
  tuneUI.showPlayer()
}

async function openJumpInPlayer(jump) {
  const phone = state?.phones?.[0]
  const res = await fetch('/api/jumps' + q)
  const data = await res.json()
  const fullJump = (data.jumps || []).find((j) => j.id === jump.id) || jump
  const frames = fullJump.frames || []
  if (!frames.length) return
  const capId = 'cap_jump_f' + fullJump.frame
  const createRes = await fetch('/api/captures' + q, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({
      id: capId,
      scenarioID: fullJump.replayContext?.action || 'live-jump',
      title: 'Jump at f' + fullJump.frame + ' (' + fullJump.kind + ')',
      playground: fullJump.replayContext?.playground || 'transcript',
      seed: 0,
      appBuild: phone?.app || '?',
      device: phone?.device || 'iPhone',
      timeScale: fullJump.replayContext?.timeScale || 1,
      values: phone?.values || {},
      frames,
      jumps: [fullJump],
    }),
  })
  if (createRes.ok) {
    await openCaptureInPlayer(capId, fullJump.frame)
  }
}

function stopPlayerLoop() {
  playerPlaying = false
  if (playerTimer) {
    clearTimeout(playerTimer)
    playerTimer = null
  }
}

function scheduleNextPlayerFrame() {
  if (!playerPlaying || !activeCapture?.frames?.length) {
    stopPlayerLoop()
    return
  }
  const frames = activeCapture.frames
  const curr = frames[playerFrameIdx]
  const nextIdx = (playerFrameIdx + 1) % frames.length
  const next = frames[nextIdx]
  const currW = Number(curr?.wall ?? curr?.w ?? 0)
  const nextW = Number(next?.wall ?? next?.w ?? 0)
  const rawDeltaMs = nextIdx > playerFrameIdx && nextW > currW ? Math.max(4, nextW - currW) : 16.67
  const delayMs = Math.max(8, Math.round(rawDeltaMs / Math.max(0.05, playerRate)))
  playerTimer = setTimeout(() => {
    if (!playerPlaying || !activeCapture?.frames?.length) return
    playerFrameIdx = (playerFrameIdx + 1) % activeCapture.frames.length
    renderPlayerCard()
    scheduleNextPlayerFrame()
  }, delayMs)
}

function togglePlayerLoop() {
  if (!activeCapture || !activeCapture.frames?.length) return
  if (playerPlaying) {
    stopPlayerLoop()
    renderPlayerCard()
    return
  }
  playerPlaying = true
  renderPlayerCard()
  scheduleNextPlayerFrame()
}

function extractBoxesFromFrame(frame, prevFrame) {
  if (!frame) return []
  const vw = Number(frame.width ?? frame.vw ?? 440)
  const vx = Number(frame.cardX ?? frame.vx ?? 0)
  const prevRows = new Map(((prevFrame?.rows ?? prevFrame?.r) || []).map((r) => Array.isArray(r) ? [String(r[0]), { y: +r[1], h: +r[2] }] : [String(r.id), { y: +r.y, h: +r.h }]))
  const out = []
  const asBox = (b) => Array.isArray(b) ? { id: String(b[0]), kind: b[1], x: +b[2], y: +b[3], w: +b[4], h: +b[5], alpha: +b[6] } : b?.id ? { ...b } : null
  const prevBoxes = new Map(((prevFrame?.boxes ?? prevFrame?.bx) || []).map(asBox).filter(Boolean).map((b) => [String(b.id), b]))
  const step = (a, b) => +(a - b).toFixed(2)
  for (const raw of (frame.boxes ?? frame.bx ?? [])) {
    const b = asBox(raw)
    if (!b) continue
    const prev = prevBoxes.get(String(b.id))
    out.push({
      ...b,
      dx: prev ? step(b.x, prev.x) : 0,
      dy: prev ? step(b.y, prev.y) : 0,
      dw: prev ? step(b.w, prev.w) : 0,
      dh: prev ? step(b.h, prev.h) : 0,
      animated: false,
    })
  }
  for (const r of (frame.rows ?? frame.r ?? [])) {
    const row = Array.isArray(r)
      ? { id: String(r[0]), y: +r[1], h: +r[2], alpha: +r[3], kind: String(r[4]), animated: +r[5] === 1 }
      : { id: String(r.id), y: +r.y, h: +r.h, alpha: +(r.alpha ?? 1), kind: String(r.kind || 'row'), animated: !!r.animated }
    const prev = prevRows.get(row.id)
    out.push({
      ...row,
      x: vx + 16,
      w: Math.max(40, vw - 32),
      dy: prev ? +(row.y - prev.y).toFixed(1) : 0,
      dh: prev ? +(row.h - prev.h).toFixed(1) : 0,
    })
  }
  return out
}

// Probe captures (a "glass" box per frame): the glass width over the capture
// as a line and its per-frame step as bars, red past 4 pt, with the cursor.
function drawGlassChart(canvas, frames, cursor, seek) {
  if (!canvas) return
  const glassOf = (f) => (f?.boxes ?? []).find((b) => b && b.id === 'glass')
  const widths = frames.map((f) => glassOf(f)?.w)
  if (!widths.some((w) => typeof w === 'number')) return
  canvas.style.display = 'block'
  const cssW = canvas.clientWidth || 600, cssH = 90, dpr = window.devicePixelRatio || 1
  canvas.width = cssW * dpr
  canvas.height = cssH * dpr
  const ctx = canvas.getContext('2d')
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
  ctx.fillStyle = '#0d0d11'
  ctx.fillRect(0, 0, cssW, cssH)
  const valid = widths.filter((w) => typeof w === 'number')
  const lo = Math.min(...valid) - 2, hi = Math.max(...valid) + 2
  const xAt = (i) => (i + 0.5) * cssW / frames.length
  const steps = widths.map((w, i) => (i > 0 && typeof w === 'number' && typeof widths[i - 1] === 'number' && frames[i].burst === frames[i - 1].burst) ? w - widths[i - 1] : 0)
  const maxStep = Math.max(4.5, ...steps.map(Math.abs))
  const mid = cssH - 22
  for (let i = 0; i < steps.length; i++) {
    const h = (Math.abs(steps[i]) / maxStep) * 20
    ctx.fillStyle = Math.abs(steps[i]) > 4 ? '#ff453a' : '#5e5ce6'
    ctx.fillRect(xAt(i) - Math.max(1, cssW / frames.length / 2.5), steps[i] >= 0 ? mid - h : mid, Math.max(1.5, cssW / frames.length / 1.25), h)
  }
  ctx.strokeStyle = '#64d2ff'
  ctx.lineWidth = 1.5
  ctx.beginPath()
  let started = false
  widths.forEach((w, i) => {
    if (typeof w !== 'number' || (i > 0 && frames[i].burst !== frames[i - 1].burst)) { started = false }
    if (typeof w !== 'number') return
    const y = 6 + (1 - (w - lo) / Math.max(1, hi - lo)) * (mid - 32)
    if (!started) { ctx.moveTo(xAt(i), y); started = true } else ctx.lineTo(xAt(i), y)
  })
  ctx.stroke()
  ctx.strokeStyle = '#ffffff'
  ctx.beginPath()
  ctx.moveTo(xAt(cursor), 0)
  ctx.lineTo(xAt(cursor), cssH)
  ctx.stroke()
  ctx.fillStyle = '#ffffffaa'
  ctx.font = '10px ui-monospace, monospace'
  const w = widths[cursor]
  ctx.fillText('glass w ' + (typeof w === 'number' ? w.toFixed(1) : '–') + ' pt · Δw ' + steps[cursor].toFixed(2) + ' pt/frame · max |Δw| ' + Math.max(...steps.map(Math.abs)).toFixed(2), 6, cssH - 6)
  canvas.onclick = (ev) => {
    const r = canvas.getBoundingClientRect()
    seek(Math.max(0, Math.min(frames.length - 1, Math.floor(((ev.clientX - r.left) / r.width) * frames.length))))
  }
}

function drawViewportCanvas(canvas, frame, prevFrame, jumpsAtFrame, annotationsAtFrame, diffIds) {
  if (!canvas || !frame) return
  const ctx = canvas.getContext('2d')
  const vw = Number(frame.width ?? frame.vw ?? 440)
  const vh = Number(frame.height ?? frame.vh ?? 956)
  // Crops (a probe capture's strip around one control) draw sharper and wider.
  const density = vw < 440 || vh < 440 ? 4 : 1
  canvas.width = vw * density
  canvas.height = vh * density
  canvas.style.width = vw > vh ? 'min(960px, 100%)' : ''
  ctx.setTransform(density, 0, 0, density, 0, 0)
  ctx.clearRect(0, 0, vw, vh)
  ctx.fillStyle = '#0d0d11'
  ctx.fillRect(0, 0, vw, vh)

  const implicated = new Set()
  for (const j of (jumpsAtFrame || [])) {
    for (const r of (j.rows || [])) implicated.add(r)
  }

  const boxes = extractBoxesFromFrame(frame, prevFrame)
  const palette = {
    user: '#0a84ff',
    markdown: '#8e8e93',
    tools: '#ff9500',
    working: '#af52de',
    pending: '#5ac8fa',
    header: '#636366',
    composer: '#636366',
    drawer: '#30d158',
    glass: '#64d2ff',
    'glass-layer': '#5e5ce6',
    tint: '#0a84ff',
    label: '#ffd60a',
    layout: '#8e8e93',
    layer: '#48484a',
  }

  for (const b of boxes) {
    const isJump = implicated.has(b.id)
    const isDiff = diffIds && diffIds.has(b.id)
    const color = isJump ? '#ff3b30' : isDiff ? '#ff9500' : (palette[b.kind] || '#64d2ff')
    ctx.save()
    ctx.globalAlpha = Math.max(0.18, Math.min(1, b.alpha ?? 1))
    ctx.fillStyle = color + (isJump ? '44' : '22')
    ctx.strokeStyle = color
    ctx.lineWidth = isJump || isDiff ? 3 : 1.5
    ctx.beginPath()
    ctx.roundRect(b.x, b.y, b.w, Math.max(2, b.h), Math.min(10, Math.max(2, b.h) / 2))
    ctx.fill()
    ctx.stroke()

    ctx.fillStyle = '#ffffff'
    ctx.font = '600 11px ui-monospace, monospace'
    const signed = (v) => (v > 0 ? '+' : '') + v
    const steps = [['Δx', b.dx], ['Δy', b.dy], ['Δw', b.dw], ['Δh', b.dh]].filter(([, v]) => Math.abs(v || 0) >= 0.05)
    const label = b.kind + ' · ' + String(b.id).slice(0, 18) + (steps.length ? ' (' + steps.map(([k, v]) => k + ' ' + signed(v)).join(', ') + ')' : '')
    if (density === 1) {
      ctx.font = '600 11px ui-monospace, monospace'
      ctx.fillText(label, b.x + 8, Math.min(vh - 6, Math.max(14, b.y + 15)))
    } else if (b.id === 'glass') {
      // Crops: only the glass is labelled, above it; the HUD lists the rest.
      ctx.font = '600 6px ui-monospace, monospace'
      ctx.fillText(label, b.x, Math.max(7, b.y - 3))
    }
    ctx.restore()
  }

  // Draw annotations on this frame
  for (const ann of (annotationsAtFrame || [])) {
    if (!ann.rect) continue
    ctx.save()
    ctx.strokeStyle = '#0a84ff'
    ctx.fillStyle = '#0a84ff33'
    ctx.lineWidth = 2.5
    ctx.setLineDash([5, 4])
    ctx.strokeRect(ann.rect.x, ann.rect.y, ann.rect.w, ann.rect.h)
    ctx.fillRect(ann.rect.x, ann.rect.y, ann.rect.w, ann.rect.h)
    ctx.setLineDash([])
    ctx.fillStyle = '#0a84ff'
    ctx.font = '700 12px -apple-system, sans-serif'
    ctx.fillText('✎ ' + ann.note, ann.rect.x + 6, Math.max(16, ann.rect.y - 6))
    ctx.restore()
  }

  if (pendingAnnotationRect) {
    ctx.save()
    ctx.strokeStyle = '#ff9500'
    ctx.lineWidth = 2
    ctx.setLineDash([4, 3])
    ctx.strokeRect(pendingAnnotationRect.x, pendingAnnotationRect.y, pendingAnnotationRect.w, pendingAnnotationRect.h)
    ctx.restore()
  }
}

function renderScenariosCard() {
  const container = $('scenariosCard')
  if (!container) return
  container.innerHTML = ''
  const scenarios = state?.scenarios || []
  const captures = state?.captures || []
  if (!scenarios.length && !captures.length) return

  const card = document.createElement('section')
  card.id = 'scenarios-captures-section'
  card.innerHTML = '<div class="ghead"><h2>Seeded Scenarios &amp; Captures</h2><span class="dim">' + scenarios.length + ' scenarios · ' + captures.length + ' captures</span></div>'

  if (scenarios.length) {
    card.insertAdjacentHTML('beforeend', '<h3>Run Deterministic Scenario</h3><div class="chips" id="scenarioChips"></div>')
    const sDiv = card.querySelector('#scenarioChips')
    for (const sc of scenarios) {
      const b = document.createElement('button')
      b.className = 'action'
      b.dataset.scenario = sc.id
      b.title = sc.description + ' (seed ' + sc.seed + ')'
      b.textContent = '▶ ' + sc.title
      b.disabled = !state?.phones?.length
      b.onclick = async () => {
        b.disabled = true
        b.textContent = 'Recording ' + sc.title + '…'
        try {
        const res = await fetch('/api/scenarios/run' + q, {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ id: sc.id, wait: true }),
        })
        const data = await res.json()
        if (data.capture?.id) {
          await openCaptureInPlayer(data.capture.id)
        }
        } finally {
          b.disabled = !state?.phones?.length
          b.textContent = '▶ ' + sc.title
        }
      }
      sDiv.append(b)
    }
  }

  if (captures.length) {
    card.insertAdjacentHTML('beforeend', '<h3>Saved Captures</h3><div class="chips" id="captureChips"></div>')
    const cDiv = card.querySelector('#captureChips')
    for (const cap of captures.slice(0, 12)) {
      const b = document.createElement('button')
      b.dataset.capture = cap.id
      if (activeCapture?.id === cap.id) b.className = 'sel'
      b.textContent = cap.title + ' (' + cap.frameCount + 'f · ' + cap.jumpCount + ' jumps' + (cap.annotationCount ? ' · ' + cap.annotationCount + ' ✎' : '') + ')'
      b.onclick = () => openCaptureInPlayer(cap.id)
      cDiv.append(b)
    }
  }

  container.append(card)
}

function renderPlayerCard() {
  const container = $('playerCard')
  if (!container) return
  container.innerHTML = ''
  if (!activeCapture || !Array.isArray(activeCapture.frames) || !activeCapture.frames.length) {
    container.innerHTML = '<p class="dim">Choose a capture or inspect a jump to review its frames.</p>'
    return
  }

  const frames = activeCapture.frames
  playerFrameIdx = Math.max(0, Math.min(frames.length - 1, playerFrameIdx))
  const frame = frames[playerFrameIdx]
  const prevFrame = playerFrameIdx > 0 ? frames[playerFrameIdx - 1] : null
  const frameNum = Number(frame.index ?? frame.f ?? playerFrameIdx + 1)
  const startWall = Number(frames[0]?.wall ?? frames[0]?.w ?? 0)
  const elapsedMs = Math.max(0, Number(frame.wall ?? frame.w ?? startWall) - startWall)
  const jumpsNear = (activeCapture.jumps || []).filter((j) => Math.abs(j.frame - frameNum) <= 1)
  const annsHere = (activeAnnotations || []).filter((a) => a.frame === frameNum)

  const card = document.createElement('section')
  card.id = 'review-player-section'
  const captures = state?.captures || []
  const otherCaptures = captures.filter((c) => c.id !== activeCapture.id)

  card.innerHTML =
    '<div class="ghead">' +
      '<h2>Review Player · ' + esc(activeCapture.title) + '</h2>' +
      '<span class="dim">seed ' + esc(activeCapture.seed) + ' · ' + esc(activeCapture.appBuild) + ' · ' + (activeCapture.timeScale || 1) + '×</span>' +
      '<select id="compareSelect"><option value="">Single View (pick capture to compare…)</option>' +
        otherCaptures.map((c) => '<option value="' + esc(c.id) + '"' + (compareCapture?.id === c.id ? ' selected' : '') + '>Compare with: ' + esc(c.title) + ' (' + esc(c.id.slice(-6)) + ')</option>').join('') +
      '</select>' +
      '<button id="closePlayerBtn">Close</button>' +
    '</div>' +
    '<div class="scrubber-bar">' +
      '<div class="scrubber-controls">' +
        '<button id="stepPrevBtn" title="Previous frame (←)">◀ Prev</button>' +
        '<button id="playPauseBtn" class="primary">' + (playerPlaying ? '⏸ Pause' : '▶ Play') + '</button>' +
        '<button id="stepNextBtn" title="Next frame (→)">Next ▶</button>' +
        ((activeCapture.jumps || []).length ? '<button id="prevKeyBtn" title="Previous key moment ([)">◀ Key</button><button id="nextKeyBtn" title="Next key moment (])">Key ▶</button>' : '') +
        '<button id="copyFrameLinkBtn" title="Copy a link to this capture and frame">Copy Frame Link</button>' +
        '<span style="font:600 12px ui-monospace,monospace">Frame ' + (playerFrameIdx + 1) + ' / ' + frames.length + ' (f' + frameNum + ' · +' + elapsedMs.toFixed(1) + ' ms)</span>' +
        '<span style="flex:1"></span>' +
        '<span class="dim">Speed:</span>' +
        '<div class="chips" id="playerRateChips"></div>' +
      '</div>' +
      '<input id="frameScrubber" type="range" min="0" max="' + Math.max(0, frames.length - 1) + '" step="1" value="' + playerFrameIdx + '">' +
      '<div class="marker-track" id="markerTrack"></div>' +
      '<canvas id="glassChart" style="width:100%;height:90px;display:none" title="Glass width (line) and its per-frame step (bars; red over 4 pt)"></canvas>' +
    '</div>' +
    '<div class="player-stage">' +
      '<div class="canvas-col">' +
        '<div class="dim" style="font-weight:600">' + (compareCapture ? 'Current (' + esc(activeCapture.jumps?.length || 0) + ' jumps)' : 'Viewport Bounding Boxes (click/drag to annotate)') + '</div>' +
        '<canvas id="primaryCanvas" class="viewport"></canvas>' +
      '</div>' +
      (compareCapture ? '<div class="canvas-col"><div class="dim" style="font-weight:600">Baseline (' + esc(compareCapture.jumps?.length || 0) + ' jumps)</div><canvas id="compareCanvas" class="viewport"></canvas></div>' : '') +
      '<div class="hud-box" id="playerHud"></div>' +
    '</div>'

  card.querySelector('#closePlayerBtn').onclick = () => {
    stopPlayerLoop()
    activeCapture = null
    compareCapture = null
    compareData = null
    renderPlayerCard()
  }

  card.querySelector('#compareSelect').onchange = async (e) => {
    const otherId = e.target.value
    if (!otherId) {
      compareCapture = null
      compareData = null
      renderPlayerCard()
      return
    }
    const res = await fetch('/api/compare?before=' + encodeURIComponent(otherId) + '&after=' + encodeURIComponent(activeCapture.id) + (q ? '&' + q.slice(1) : ''))
    if (res.ok) {
      const data = await res.json()
      compareCapture = data.before
      compareData = data.comparison
      renderPlayerCard()
    }
  }

  card.querySelector('#stepPrevBtn').onclick = () => { stopPlayerLoop(); playerFrameIdx = Math.max(0, playerFrameIdx - 1); renderPlayerCard() }
  card.querySelector('#stepNextBtn').onclick = () => { stopPlayerLoop(); playerFrameIdx = Math.min(frames.length - 1, playerFrameIdx + 1); renderPlayerCard() }
  card.querySelector('#playPauseBtn').onclick = () => togglePlayerLoop()
  const keyIndices = [...new Set((activeCapture.jumps || []).map((j) => frames.findIndex((f) => Number(f.index ?? f.f) >= j.frame)).filter((i) => i >= 0))].sort((a, b) => a - b)
  const seekKey = (dir) => {
    const next = dir > 0 ? keyIndices.find((i) => i > playerFrameIdx) : [...keyIndices].reverse().find((i) => i < playerFrameIdx)
    if (next === undefined) return
    stopPlayerLoop(); playerFrameIdx = next; renderPlayerCard()
  }
  if (card.querySelector('#prevKeyBtn')) {
    card.querySelector('#prevKeyBtn').onclick = () => seekKey(-1)
    card.querySelector('#nextKeyBtn').onclick = () => seekKey(1)
  }
  playerSeekKey = seekKey
  card.querySelector('#copyFrameLinkBtn').onclick = () => {
    const link = location.origin + location.pathname + '?capture=' + encodeURIComponent(activeCapture.id) + '&frame=' + frameNum
    copy(link)
    history.replaceState(null, '', link.slice(location.origin.length))
  }
  card.querySelector('#frameScrubber').oninput = (e) => { stopPlayerLoop(); playerFrameIdx = Number(e.target.value); renderPlayerCard() }

  const rateChips = card.querySelector('#playerRateChips')
  for (const r of [1, 0.5, 0.25, 0.1]) {
    const b = document.createElement('button')
    b.textContent = r + '×'
    if (Math.abs(playerRate - r) < 0.02) b.className = 'sel'
    b.onclick = () => { playerRate = r; if (playerPlaying) { stopPlayerLoop(); togglePlayerLoop() } else renderPlayerCard() }
    rateChips.append(b)
  }

  const track = card.querySelector('#markerTrack')
  for (const j of (activeCapture.jumps || [])) {
    const idx = frames.findIndex((f) => Number(f.index ?? f.f) >= j.frame)
    if (idx < 0) continue
    const tick = document.createElement('div')
    tick.className = 'marker-tick'
    tick.style.left = ((idx / Math.max(1, frames.length - 1)) * 100) + '%'
    tick.title = j.kind + ' at f' + j.frame + ' (' + j.detail + ')'
    tick.onclick = () => { stopPlayerLoop(); playerFrameIdx = idx; renderPlayerCard() }
    track.append(tick)
  }
  for (const a of (activeAnnotations || [])) {
    const idx = frames.findIndex((f) => Number(f.index ?? f.f) >= a.frame)
    if (idx < 0) continue
    const tick = document.createElement('div')
    tick.className = 'marker-tick ann'
    tick.style.left = ((idx / Math.max(1, frames.length - 1)) * 100) + '%'
    tick.title = '✎ ' + a.note + ' (f' + a.frame + ')'
    tick.onclick = () => { stopPlayerLoop(); playerFrameIdx = idx; renderPlayerCard() }
    track.append(tick)
  }

  container.append(card)
  drawGlassChart(card.querySelector('#glassChart'), frames, playerFrameIdx, (idx) => { stopPlayerLoop(); playerFrameIdx = idx; renderPlayerCard() })

  const pairInfo = compareData?.pairs?.[playerFrameIdx]
  const diffSet = new Set((pairInfo?.divergentElements || []).map((d) => d.id))
  const primaryCanvas = card.querySelector('#primaryCanvas')
  drawViewportCanvas(primaryCanvas, frame, prevFrame, jumpsNear, annsHere, diffSet)

  if (compareCapture) {
    const compareCanvas = card.querySelector('#compareCanvas')
    const bIdx = typeof pairInfo?.beforeFrameArrayIndex === 'number'
      ? pairInfo.beforeFrameArrayIndex
      : Math.min((compareCapture.frames || []).length - 1, playerFrameIdx)
    const bFrame = compareCapture.frames?.[bIdx]
    const bPrev = bIdx > 0 ? compareCapture.frames?.[bIdx - 1] : null
    drawViewportCanvas(compareCanvas, bFrame, bPrev, compareCapture.jumps || [], [], diffSet)
  }

  // Interactive hover & click-to-annotate on primaryCanvas
  const vw = Number(frame.width ?? frame.vw ?? 440)
  const vh = Number(frame.height ?? frame.vh ?? 956)
  const boxes = extractBoxesFromFrame(frame, prevFrame)
  const toViewportPt = (ev) => {
    const r = primaryCanvas.getBoundingClientRect()
    return {
      x: ((ev.clientX - r.left) / Math.max(1, r.width)) * vw,
      y: ((ev.clientY - r.top) / Math.max(1, r.height)) * vh,
    }
  }
  primaryCanvas.onmousemove = (ev) => {
    const pt = toViewportPt(ev)
    const hit = [...boxes].reverse().find((b) => pt.x >= b.x && pt.x <= b.x + b.w && pt.y >= b.y && pt.y <= b.y + b.h)
    if (hit !== hoverInfo) {
      hoverInfo = hit
      updatePlayerHud(card, frame, frameNum, jumpsNear, pairInfo)
    }
  }
  primaryCanvas.onclick = (ev) => {
    const pt = toViewportPt(ev)
    const hit = [...boxes].reverse().find((b) => pt.x >= b.x && pt.x <= b.x + b.w && pt.y >= b.y && pt.y <= b.y + b.h)
    pendingAnnotationRect = hit
      ? { x: Math.round(hit.x), y: Math.round(hit.y), w: Math.round(hit.w), h: Math.round(hit.h) }
      : { x: Math.max(0, Math.round(pt.x - 60)), y: Math.max(0, Math.round(pt.y - 30)), w: 120, h: 60 }
    drawViewportCanvas(primaryCanvas, frame, prevFrame, jumpsNear, annsHere, diffSet)
    updatePlayerHud(card, frame, frameNum, jumpsNear, pairInfo)
  }

  updatePlayerHud(card, frame, frameNum, jumpsNear, pairInfo)
}

function updatePlayerHud(card, frame, frameNum, jumpsNear, pairInfo) {
  const hud = card.querySelector('#playerHud')
  if (!hud) return
  const motions = Array.isArray(frame.motions) ? frame.motions.join(', ') : (frame.m || 'idle')
  let html = '<div><b>Frame f' + frameNum + '</b> · phase: ' + esc(frame.phase ?? frame.p ?? 'live') + ' · motions: ' + esc(motions || 'none') + '</div>'
  html += '<div class="dim">offset: ' + Number(frame.offset ?? frame.o ?? 0).toFixed(1) + ' pt · contentH: ' + Number(frame.contentHeight ?? frame.ch ?? 0).toFixed(1) + ' pt</div>'

  if (hoverInfo) {
    html += '<div style="margin-top:8px;padding:6px;border-radius:6px;background:var(--bg)">' +
      '<div><b>Hover Element:</b> ' + esc(hoverInfo.kind) + ' · <code>' + esc(hoverInfo.id) + '</code></div>' +
      '<div>x: ' + Number(hoverInfo.x).toFixed(1) + ' · y: ' + hoverInfo.y.toFixed(1) + ' · w: ' + Number(hoverInfo.w).toFixed(1) + ' · h: ' + hoverInfo.h.toFixed(1) + ' pt · α: ' + (hoverInfo.alpha ?? 1).toFixed(2) + '</div>' +
      '<div>velocity: ' + ['dx', 'dy', 'dw', 'dh'].map((k) => 'Δ' + k.slice(1) + ' ' + ((hoverInfo[k] || 0) >= 0 ? '+' : '') + (hoverInfo[k] || 0)).join(' · ') + ' pt/f</div>' +
    '</div>'
  }

  const keyBoxes = extractBoxesFromFrame(frame, activeCapture.frames[activeCapture.frames.indexOf(frame) - 1]).filter((b) => ['glass', 'tint', 'label', 'layout'].includes(b.kind))
  if (keyBoxes.length) {
    const sg = (v) => ((v || 0) >= 0 ? '+' : '') + (v || 0)
    html += '<div style="margin-top:8px;font:12px ui-monospace,monospace">' + keyBoxes.map((b) =>
      '<div>' + esc(b.id) + ' · x ' + Number(b.x).toFixed(1) + ' w ' + Number(b.w).toFixed(1) + ' α ' + Number(b.alpha ?? 1).toFixed(2) +
      ' · Δx ' + sg(b.dx) + ' Δw ' + sg(b.dw) + '</div>').join('') + '</div>'
  }

  if (jumpsNear.length) {
    html += '<div style="margin-top:8px;color:var(--red)"><b>Jump on this frame:</b> ' +
      jumpsNear.map((j) => esc(j.kind + ': ' + j.detail)).join('; ') + '</div>'
  }

  if (compareData) {
    html += '<div style="margin-top:8px;padding:6px;border-radius:6px;background:var(--bg)">' +
      '<div><b>Compare Summary:</b> Before ' + compareData.beforeJumpCount + ' jumps → After ' + compareData.afterJumpCount + ' jumps</div>' +
      '<div>Max Δy: ' + compareData.maxDeltaY.toFixed(1) + ' pt · Max Δh: ' + compareData.maxDeltaH.toFixed(1) + ' pt</div>' +
      (pairInfo?.divergentElements?.length
        ? '<div class="dim">Frame diffs: ' + pairInfo.divergentElements.map((d) => esc(d.id + ' (Δy ' + d.deltaY + ', Δh ' + d.deltaH + ')')).join(', ') + '</div>'
        : '<div class="dim">0 element position diffs on this frame</div>') +
    '</div>'
  }

  // Annotation box
  html += '<div style="margin-top:10px;padding-top:8px;border-top:1px solid var(--bg)">' +
    '<div><b>Annotate Frame f' + frameNum + '</b> ' +
    (pendingAnnotationRect ? '<span class="dim">(' + pendingAnnotationRect.x + ',' + pendingAnnotationRect.y + ' ' + pendingAnnotationRect.w + '×' + pendingAnnotationRect.h + ')</span>' : '<span class="dim">(click canvas or enter note)</span>') + '</div>' +
    '<div style="display:flex;gap:6px;margin-top:4px">' +
      '<input id="annNoteInput" type="text" placeholder="this jumps here" style="flex:1;padding:4px 6px;border-radius:5px;border:1px solid var(--bg);background:var(--card);color:inherit" value="' + esc(pendingAnnotationNote) + '">' +
      '<button id="saveAnnBtn" class="primary">Annotate</button>' +
    '</div>' +
  '</div>'

  if (activeAnnotations.length) {
    html += '<div style="margin-top:8px"><b>Saved Annotations (' + activeAnnotations.length + '):</b>' +
      activeAnnotations.map((a) => '<div class="dim">• f' + a.frame + ' [' + esc((a.elements || []).join(', ')) + ']: ' + esc(a.note) + '</div>').join('') +
    '</div>'
  }

  hud.innerHTML = html
  const annInput = hud.querySelector('#annNoteInput')
  annInput.oninput = () => { pendingAnnotationNote = annInput.value }
  hud.querySelector('#saveAnnBtn').onclick = async () => {
    const res = await fetch('/api/captures/' + encodeURIComponent(activeCapture.id) + '/annotations' + q, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        frame: frameNum,
        rect: pendingAnnotationRect || { x: 20, y: 120, w: 400, h: 80 },
        note: pendingAnnotationNote || 'this jumps here',
      }),
    })
    if (res.ok) {
      const data = await res.json()
      activeAnnotations = data.annotations || []
      pendingAnnotationNote = ''
      pendingAnnotationRect = null
      renderPlayerCard()
    }
  }
}

window.addEventListener('keydown', (e) => {
  if (!activeCapture || !$('playerCard').contains(document.activeElement) || ['INPUT', 'TEXTAREA', 'SELECT'].includes(document.activeElement?.tagName)) return
  if (e.key === 'ArrowLeft') { e.preventDefault(); stopPlayerLoop(); playerFrameIdx = Math.max(0, playerFrameIdx - (e.shiftKey ? 10 : 1)); renderPlayerCard() }
  else if (e.key === '[' || e.key === ']') { e.preventDefault(); playerSeekKey?.(e.key === ']' ? 1 : -1) }
  else if (e.key === 'ArrowRight') { e.preventDefault(); stopPlayerLoop(); playerFrameIdx = Math.min((activeCapture.frames?.length || 1) - 1, playerFrameIdx + (e.shiftKey ? 10 : 1)); renderPlayerCard() }
  else if (e.key === ' ') { e.preventDefault(); togglePlayerLoop() }
})

function renderReportCard(phone) {
  const container = $('jumpsCard')
  container.innerHTML = ''
  const card = document.createElement('section')
  const reportBar = document.createElement('div')
  reportBar.className = 'report-bar'
  reportBar.innerHTML =
    '<div class="report-inputs">' +
      '<input id="reportNote" type="text" placeholder="Note for Grizzlefoot (e.g. tools row snaps when stream ends)" style="flex:1;min-width:200px" value="' + esc(reportNote) + '">' +
      '<input id="reportFeature" type="text" placeholder="Feature (OC-303)" style="width:96px" value="' + esc(reportFeature) + '" title="Target Problems board feature">' +
      '<button id="sendReportBtn" class="primary"' + (reportSending ? ' disabled' : '') + '>Send Report</button>' +
    '</div>' +
    '<label id="videoDropzone" class="dropzone' + (attachedVideo ? ' has-file' : '') + '">' +
      '<input id="videoFileInput" type="file" accept="video/mp4,video/quicktime,.mp4,.mov" hidden>' +
      (attachedVideo ? '✓ Attached recording: ' + esc(attachedVideo.name) + ' (click to replace)' : 'Drop iPhone Screen Recording (.mov / .mp4 from AirDrop) or click to attach — runs find-jumps.py automatically') +
    '</label>' +
    (reportStatus ? '<div id="reportStatusText" class="dim">' + esc(reportStatus) + '</div>' : '')

  const noteInput = reportBar.querySelector('#reportNote')
  noteInput.oninput = () => { reportNote = noteInput.value }
  const featInput = reportBar.querySelector('#reportFeature')
  featInput.oninput = () => { reportFeature = featInput.value }

  const fileInput = reportBar.querySelector('#videoFileInput')
  const dropzone = reportBar.querySelector('#videoDropzone')
  const readVideoFile = (file) => {
    if (!file) return
    const reader = new FileReader()
    reader.onload = () => {
      attachedVideo = { name: file.name, base64: String(reader.result) }
      renderReportCard(state.phones[0])
    }
    reader.readAsDataURL(file)
  }
  fileInput.onchange = () => readVideoFile(fileInput.files[0])
  dropzone.ondragover = (e) => { e.preventDefault() }
  dropzone.ondrop = (e) => { e.preventDefault(); readVideoFile(e.dataTransfer.files[0]) }

  reportBar.querySelector('#sendReportBtn').onclick = async () => {
    if (reportSending) return
    reportSending = true
    reportStatus = 'Sending report & analyzing…'
    renderReportCard(state.phones[0])
    try {
    const sourceJumps = activeCapture ? (activeCapture.jumps || []) : (state.phones[0]?.jumps || [])
    const selectedIds = sourceJumps.filter((j) => !unselectedJumpIds.has(j.id)).map((j) => j.id)
    const res = await fetch('/api/report' + q, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        jumpIds: selectedIds,
        captureId: activeCapture?.id,
        note: reportNote,
        feature: reportFeature || 'OC-303',
        videoBase64: attachedVideo?.base64,
        videoName: attachedVideo?.name,
      }),
    })
    const data = await res.json()
    if (data.ok) {
      reportStatus = 'Sent report ' + data.reportId + ' to ' + data.feature + ' (' + data.jumpCount + ' jumps' +
        (data.annotationCount ? ', ' + data.annotationCount + ' annotations' : '') +
        (data.videoJumps?.length ? ', ' + data.videoJumps.length + ' video flags' : '') + ')'
      attachedVideo = null
    } else {
      reportStatus = 'Error: ' + (data.error || res.status)
    }
    } catch (error) {
      reportStatus = 'Couldn’t send report: ' + String(error.message || error)
    } finally {
      reportSending = false
      if (state.phones[0]) renderReportCard(state.phones[0])
    }
  }

  card.append(reportBar)
  container.append(card)
}

let renderFrame = 0
function scheduleRender() {
  if (renderFrame) return
  renderFrame = requestAnimationFrame(() => { renderFrame = 0; render() })
}
let swiftRequest = 0
function refreshSwift() {
  const request = ++swiftRequest
  if ($('swift').closest('details').open) {
    fetch('/api/swift' + q).then(r => r.text()).then(text => {
      if (request === swiftRequest) $('swift').textContent = text || 'Nothing changed'
    })
  }
  if (!$('simStage').hidden) {
    fetch('/api/values' + q).then(r => r.text()).then(text => {
      if (request !== swiftRequest) return
      const trimmed = (text || '').trim()
      $('simBakePreview').textContent = trimmed ? ('# bun scripts/tune.ts bake\\n' + trimmed) : 'Native today (no overrides)'
    })
  }
}
$('swift').closest('details').ontoggle = refreshSwift

let lastSimUrl = ''
let simLoopActive = false
let lastMomentAction = 'launchBloom'
for (const btn of document.querySelectorAll('[data-moment-replay]')) {
  btn.onclick = () => {
    const act = btn.getAttribute('data-moment-replay')
    lastMomentAction = act
    send({ type: 'playground', playground: 'composer' })
    if (act === 'modelList') {
      send({ type: 'playgroundCommand', command: { action: 'composerState', value: 'modelList' } })
    } else {
      send({ type: 'playgroundCommand', command: { action: 'replay', value: act } })
    }
    if (simLoopActive && act !== 'modelList') {
      send({ type: 'playgroundCommand', command: { action: 'loop', value: act, flag: true } })
    }
  }
}
for (const btn of document.querySelectorAll('[data-moment-speed]')) {
  btn.onclick = () => {
    const scale = Number(btn.getAttribute('data-moment-speed'))
    send({ type: 'slowmo', scale })
  }
}
$('simLoopToggle').onclick = () => {
  simLoopActive = !simLoopActive
  $('simLoopToggle').textContent = simLoopActive ? 'Loop: On (' + lastMomentAction + ')' : 'Loop: Off'
  $('simLoopToggle').classList.toggle('primary', simLoopActive)
  send({ type: 'playground', playground: 'composer' })
  send({ type: 'playgroundCommand', command: { action: 'loop', value: lastMomentAction, flag: simLoopActive } })
}
$('simResetAll').onclick = () => send({ type: 'resetAll', group: null })
$('simCopyBake').onclick = () => {
  fetch('/api/values' + q).then(r => r.text()).then(text => {
    const out = (text || '').trim() ? ('# bun scripts/tune.ts bake\\n' + text.trim()) : '# bun scripts/tune.ts bake (all values at Native today)'
    copy(out)
    $('simBakePreview').textContent = out
  })
}

function render() {
  const phone = state.phones[0]
  tuneUI.sync(phone)
  $('copyAllSwift').hidden = !phone
  const simPort = Number(params.get('simPort') || state.simPort || 0)
  if (simPort > 0) {
    const simUrl = location.protocol + '//' + location.hostname + ':' + simPort + '/'
    $('simStage').hidden = false
    if (lastSimUrl !== simUrl) {
      lastSimUrl = simUrl
      $('simIframe').src = simUrl
      $('simOpenTab').href = simUrl
    }
    const changedCount = phone ? Object.keys(phone.values || {}).length : 0
    $('simChangedCount').textContent = changedCount + ' changed'
  }
  const status = phone ? '<span class="dot on"></span>' + esc(phone.device) + ' · ' + esc(phone.app) + ' · connected' : '<span class="dot"></span>No iPhone connected'
  if ($('status').innerHTML !== status) $('status').innerHTML = status
  $('code').textContent = state.code
  if (!$('qr').getAttribute('src')) $('qr').src = '/qr.svg' + q
  const captureKey = JSON.stringify([state.captures, !!phone])
  if (captureKey !== renderedCaptures) {
    renderedCaptures = captureKey
    renderScenariosCard()
    // A deep link can load its capture before the first socket snapshot.
    // Refresh comparison choices when that snapshot (or a new capture) lands.
    if (activeCapture && !$('playerCard').contains(document.activeElement)) {
      renderPlayerCard()
      tuneUI.showPlayer()
    }
  }
  if (!$('playerCard').firstChild) renderPlayerCard()

  if (!phone) {
    $('jumpsCard').innerHTML = ''
    $('pairCard').innerHTML = '<img src="/qr.svg' + q + '" alt="Tune link QR code" onerror="this.remove()">' +
      '<p class="code">' + esc(state.code) + '</p><p class="dim">Scan with the iPhone’s Camera. In TestFlight builds, turn on Developer Mode first.</p>' +
      '<button id="pairCopyLink">Copy Link</button>'
    $('pairCopyLink').onclick = () => copy(state.links.phone || state.links.simulator)
    return
  }
  if (!$('jumpsCard').firstChild) renderReportCard(phone)
  refreshSwift()
}
$('copyValues').onclick = () => fetch('/api/values' + q).then((r) => r.text()).then((t) => t && copy(t))
$('copyAllSwift').onclick = () => fetch('/api/swift' + q).then(r => r.text()).then(copy)
$('copy').onclick = () => fetch('/api/swift' + q).then(r => r.text()).then(copy)
$('copyLink').onclick = () => copy(state.links.phone || state.links.simulator)
connect()
if (params.get('capture')) {
  const seekFrame = params.get('frame')
  openCaptureInPlayer(params.get('capture'), seekFrame ? Number(seekFrame) : undefined)
}
</script></body></html>`

if (import.meta.main) {
  const srv = createTuneServer()
  mkdirSync(stateDir, { recursive: true, mode: 0o700 })
  writeFileSync(
    serverFile,
    JSON.stringify(
      {
        pid: process.pid,
        loopbackPort: srv.loopback.port,
        phonePort: srv.phoneServer?.port,
        code: srv.code,
        links: srv.links(),
      },
      null,
      2,
    ),
    { mode: 0o600 },
  )
  chmodSync(serverFile, 0o600)
  console.log(`Tune page: http://127.0.0.1:${srv.loopback.port}/`)
  if (srv.phoneServer) console.log(`Phone link: ${srv.links().phone}`)
  else console.log('No Tailscale or private address: only the simulator can connect (pass --lan to listen on every interface)')
  console.log(`Simulator link: ${srv.links().simulator}`)
  console.log(`Pairing code: ${srv.code}`)
}

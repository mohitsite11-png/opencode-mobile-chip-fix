#!/usr/bin/env bun
/**
 * Motion X-Ray — App-side presentation layer & spring capture runner + 3D Isometric Web Viewer.
 *
 * Usage:
 *   bun scripts/xray.ts capture [action] [--scale 0.25] [--udid <sim-udid>] [--tune http://127.0.0.1:4881]
 *   bun scripts/xray.ts report [capture-id|latest] [--json]
 *   bun scripts/xray.ts diff <before-id> <after-id> [--json]
 *   bun scripts/xray.ts list [--json]
 *   bun scripts/xray.ts serve [--port 4895]
 */

import { spawn, spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync, copyFileSync } from 'node:fs'
import { hostname, tmpdir } from 'node:os'
import { join } from 'node:path'
import { stateDir } from './tune-shared'

const PREFERRED_TMP_ROOT = '/private/var/folders/4t/_jnrck017r5f_jttbc19b7s40000gn/T/opencode'
const TMP_ROOT = existsSync(PREFERRED_TMP_ROOT) ? PREFERRED_TMP_ROOT : join(tmpdir(), 'opencode')
const CAPTURES_DIR = join(TMP_ROOT, 'xray-captures')
const DEFAULT_VIEWER_PORT = 4895
const BUNDLE_ID = 'ai.opencode.mobilecode'

function resolveDefaultTuneUrl(): string {
  if (process.env.TUNE_URL) return process.env.TUNE_URL.replace(/\/$/, '')
  const serverJson = join(stateDir, 'server.json')
  if (existsSync(serverJson)) {
    try {
      const saved = JSON.parse(readFileSync(serverJson, 'utf8'))
      if (saved?.loopbackPort) return `http://127.0.0.1:${saved.loopbackPort}`
    } catch {}
  }
  return 'http://127.0.0.1:4792'
}

function resolveDefaultSimUdid(): string {
  if (process.env.SIM_UDID) return process.env.SIM_UDID
  const res = spawnSync('xcrun', ['simctl', 'list', 'devices', 'booted', '-j'], { encoding: 'utf8' })
  if (res.status === 0 && res.stdout) {
    try {
      const parsed = JSON.parse(res.stdout)
      const booted: Array<{ name: string; udid: string }> = []
      for (const list of Object.values<any[]>(parsed.devices ?? {})) {
        for (const d of list) {
          if (d?.state === 'Booted' && String(d?.name ?? '').includes('iPhone')) {
            booted.push({ name: d.name, udid: d.udid })
          }
        }
      }
      if (booted.length === 1) return booted[0].udid
      const preferred = booted.find((d) => d.name.includes('17 Pro Max')) ?? booted[0]
      if (preferred) return preferred.udid
    } catch {}
  }
  throw new Error('No booted iPhone simulator found; run inside `mac-sim-lease --` or pass `--udid <SIM_UDID>`.')
}

mkdirSync(CAPTURES_DIR, { recursive: true })

interface ParsedCapture {
  id: string
  header: any
  frames: any[]
  summary: any
  meta: any
}

export interface AgentProblemEntry {
  id: string
  kind: string
  severity: 'error' | 'warning' | 'info'
  frameIndex: number
  endFrameIndex: number | null
  wallMs: number
  virtualMs: number
  activePhase: string
  title: string
  detail: string
  layers: Array<{
    id: string
    label: string
    viewClass: string
    layerClass: string
    sourceLocation: string | null
    frame: number[]
    effectiveOpacity: number
    blurRadius: number
    cornerRadius: number
    tunables: string[]
  }>
  sourceLocation: string | null
  metrics: Record<string, number>
}

export interface AgentProblemsReport {
  schemaVersion: 2
  captureID: string
  title: string
  action: string
  timeScale: number
  createdAt: string
  totalFrames: number
  durationWallMs: number
  durationVirtualMs: number
  avgCaptureCostMs: number
  maxCaptureCostMs: number
  countsByKind: Record<string, number>
  countsBySeverity: Record<string, number>
  problems: AgentProblemEntry[]
}

const SOURCE_LOCATION_FALLBACKS: Record<string, string> = {
  'S:bottom-composer': 'OpenCode/Session/SessionView+Composer.swift:412 · OpenCode/Composer/ComposerMorph.swift:517',
  'S:plus-menu-surface': 'OpenCode/Composer/AttachmentMenu.swift:649 · OpenCode/Session/SessionView+Attachments.swift:12',
  'S:photo-sheet-glass': 'OpenCode/Session/SessionView+PhotoSheet.swift:57 · OpenCode/Composer/ComposerMorph.swift:662',
  'S:photo-sheet-outgoing': 'OpenCode/Session/SessionView+PhotoSheet.swift:59 · OpenCode/Composer/ComposerMorph.swift:697',
  'S:photo-sheet-content': 'OpenCode/Composer/PlusMenu/PlusPhotoSheet.swift:285 · OpenCode/Composer/ComposerMorph.swift:808',
  'S:photo-sheet-foot': 'OpenCode/Composer/PlusMenu/PlusPhotoSheet.swift:463',
  'S:model-sheet-glass': 'OpenCode/Session/SessionView+ModelPicker.swift:71 · OpenCode/Composer/ComposerMorph.swift:662',
  'S:model-sheet-outgoing': 'OpenCode/Session/SessionView+ModelPicker.swift:75 · OpenCode/Composer/ComposerMorph.swift:697',
  'S:model-sheet-content': 'OpenCode/Session/SessionView+ModelPicker.swift:91 · OpenCode/Composer/ModelPicker/FusedModelPickerPanel.swift:1',
}

function inferLayerSourceLocation(layer: any): string | null {
  if (!layer) return null
  if (layer.sourceLocation) return layer.sourceLocation
  if (SOURCE_LOCATION_FALLBACKS[layer.id]) return SOURCE_LOCATION_FALLBACKS[layer.id]
  if (String(layer.id || '').startsWith('S:photo-flight-')) return 'OpenCode/Composer/PlusMenu/PhotoFlight.swift:243, 696'
  const g = String(layer.group || '')
  if (g === 'Bottom Composer' || g === 'Composer') return 'OpenCode/Session/SessionView+Composer.swift:412'
  if (g === 'Plus Menu' || g === 'PlusMenu') return 'OpenCode/Composer/AttachmentMenu.swift:649'
  if (g === 'Photo Sheet' || g === 'Photo Sheet Stand-In' || g === 'PhotoSheet') return 'OpenCode/Session/SessionView+PhotoSheet.swift:57'
  if (g === 'Photo Flights' || g === 'PhotoFlight') return 'OpenCode/Composer/PlusMenu/PhotoFlight.swift:470'
  if (g === 'Model Picker' || g === 'ModelPicker') return 'OpenCode/Session/SessionView+ModelPicker.swift:71'
  if (g === 'Level Scrubber') return 'OpenCode/Composer/ModelPicker/FusedModelRow.swift:424'
  if (g === 'Drawer') return 'OpenCode/Drawer/SessionDrawerContainer.swift:1'
  if (g === 'Header') return 'OpenCode/Session/SessionView+Header.swift:1'
  if (g === 'Backdrop') return 'OpenCode/Composer/ComposerMorph.swift:542'
  if (g === 'Transcript') return 'OpenCode/Transcript/TranscriptListViewController.swift:1'
  return null
}

function normalizeSurfaceTitle(s: string): string {
  return s
    .replace(/\s*\(\d+(\.\d+)?pt\)/g, '')
    .replace(/\+\d+\s+Attachment Slots/g, '+N Attachment Slots')
    .trim()
}

function normalizeProblemKind(kind: string, title = ''): string {
  if (kind === 'sizeJump') return 'geometryJump'
  if (kind === 'glassSwitch') return 'glassOpacityFlip'
  if (kind === 'opacityPop' && (title.includes('Glass') || title.includes('Plus Menu Overlay') || title.includes('Foot Controls'))) {
    return 'glassOpacityFlip'
  }
  return kind
}

function filterCleanFindings(rawFindings: any[]): any[] {
  const seenKeys = new Set<string>()
  const clean: any[] = []
  for (const f of rawFindings) {
    const title = String(f.title || '')
    const normTitle = normalizeSurfaceTitle(title)
    if (f.kind === 'opacityHandoff') {
      if (
        title.includes('HostingScrollView') ||
        title.includes('_UIAlert') ||
        title.includes('CGDrawingLayer') ||
        title.includes('ColorShapeLayer') ||
        title.includes('ImageLayer') ||
        title.includes('_UIInheritedView') ||
        title.includes('SDFPortalLayer') ||
        title.includes('CASDFLayer') ||
        title.includes('UISDF') ||
        title.includes('GlassGroup') ||
        title.includes('Transcript · UIView') ||
        title.includes('Transcript · CALayer')
      ) {
        continue
      }
      const parts = normTitle.replace('Opacity Cross-Fade Handoff: ', '').split(' → ')
      if (parts.length === 2 && parts[0].trim() === parts[1].trim()) continue
    }
    const dedupKey = `${normalizeProblemKind(f.kind, title)}::${normTitle}`
    if (seenKeys.has(dedupKey)) continue
    seenKeys.add(dedupKey)
    clean.push({ ...f, kind: normalizeProblemKind(f.kind, title) })
  }
  return clean
}

function buildProblemsReport(parsed: ParsedCapture): AgentProblemsReport {
  const findings: any[] = filterCleanFindings(parsed.summary?.findings ?? [])
  const frames: any[] = parsed.frames ?? []
  const countsByKind: Record<string, number> = {}
  const countsBySeverity: Record<string, number> = { error: 0, warning: 0, info: 0 }

  const problems: AgentProblemEntry[] = findings.map((f) => {
    const kind = String(f.kind || 'anomaly')
    const severity = (f.severity || 'warning') as 'error' | 'warning' | 'info'
    countsByKind[kind] = (countsByKind[kind] ?? 0) + 1
    countsBySeverity[severity] = (countsBySeverity[severity] ?? 0) + 1

    const frameObj = frames[f.frameIndex] || frames.find((fr) => fr.index === f.frameIndex) || null
    const layerIds: string[] = f.layerIDs ?? []
    const layers = layerIds.map((lid) => {
      const l = frameObj?.layers?.find((x: any) => x.id === lid)
      return {
        id: lid,
        label: l?.label ?? lid,
        viewClass: l?.viewClass ?? 'Synthetic',
        layerClass: l?.layerClass ?? 'CALayer',
        sourceLocation: inferLayerSourceLocation(l) ?? f.codeLocation ?? null,
        frame: l?.frame ?? [0, 0, 0, 0],
        effectiveOpacity: l?.effectiveOpacity ?? 0,
        blurRadius: l?.blurRadius ?? 0,
        cornerRadius: l?.cornerRadius ?? 0,
        tunables: l?.tunableAttribution ?? [],
      }
    })

    return {
      id: f.id,
      kind,
      severity,
      frameIndex: f.frameIndex,
      endFrameIndex: f.endFrameIndex ?? null,
      wallMs: frameObj?.wallMs ?? 0,
      virtualMs: frameObj?.virtualMs ?? 0,
      activePhase: frameObj?.activeAction ?? '',
      title: f.title,
      detail: f.detail,
      layers,
      sourceLocation: f.codeLocation ?? layers[0]?.sourceLocation ?? null,
      metrics: f.metrics ?? {},
    }
  })

  return {
    schemaVersion: 2,
    captureID: parsed.id,
    title: parsed.header?.title ?? parsed.meta?.title ?? parsed.id,
    action: parsed.header?.action ?? parsed.meta?.action ?? 'unknown',
    timeScale: parsed.header?.timeScale ?? parsed.meta?.scale ?? 1,
    createdAt: parsed.meta?.createdAt ?? parsed.header?.startedAtISO ?? new Date().toISOString(),
    totalFrames: frames.length,
    durationWallMs: parsed.summary?.durationWallMs ?? parsed.meta?.durationWallMs ?? 0,
    durationVirtualMs: parsed.summary?.durationVirtualMs ?? parsed.meta?.durationVirtualMs ?? 0,
    avgCaptureCostMs: parsed.summary?.avgCaptureCostMs ?? parsed.meta?.avgCaptureCostMs ?? 0,
    maxCaptureCostMs: parsed.summary?.maxCaptureCostMs ?? parsed.meta?.maxCaptureCostMs ?? 0,
    countsByKind,
    countsBySeverity,
    problems,
  }
}

function formatProblemsMarkdown(report: AgentProblemsReport): string {
  const lines: string[] = []
  lines.push(`# Motion X-Ray Report: \`${report.captureID}\``)
  lines.push(
    `- **Action:** \`${report.action}\` (${report.timeScale}×) · **Frames:** ${report.totalFrames} (${report.durationWallMs.toFixed(0)}ms wall / ${report.durationVirtualMs.toFixed(0)}ms @ 1×)`
  )
  lines.push(
    `- **Overhead:** avg \`${report.avgCaptureCostMs.toFixed(2)}ms/frame\` (max \`${report.maxCaptureCostMs.toFixed(2)}ms/frame\`)`
  )
  const kindSummary = Object.entries(report.countsByKind)
    .map(([k, v]) => `${k}: ${v}`)
    .join(', ')
  lines.push(`- **Findings (${report.problems.length}):** ${kindSummary || 'none'}`)
  lines.push('')
  if (report.problems.length === 0) {
    lines.push('_No motion anomalies detected._')
    return lines.join('\n')
  }
  lines.push('| Frame | Kind | Severity | Layer(s) | Source `file:line` | Summary |')
  lines.push('| --- | --- | --- | --- | --- | --- |')
  for (const p of report.problems) {
    const fRange = p.endFrameIndex && p.endFrameIndex > p.frameIndex ? `f${p.frameIndex}–${p.endFrameIndex}` : `f${p.frameIndex}`
    const layerText = p.layers.map((l) => `\`${l.id}\``).join(', ') || '—'
    const src = p.sourceLocation ? `\`${p.sourceLocation}\`` : '—'
    lines.push(`| ${fRange} (${p.virtualMs.toFixed(0)}ms) | \`${p.kind}\` | **${p.severity}** | ${layerText} | ${src} | ${p.title}: ${p.detail} |`)
  }
  return lines.join('\n')
}

function problemSignature(p: AgentProblemEntry): string {
  const kind = normalizeProblemKind(p.kind, p.title)
  const layers = p.layers
    .map((l) => (l.id.startsWith('S:') ? l.id : normalizeSurfaceTitle(l.label)))
    .sort()
    .join('+')
  const normTitle = normalizeSurfaceTitle(p.title)
    .replace(/on Close\s*\(continuousGlass:/g, '(photo-sheet continuousGlass:')
  return `${kind}::${layers || normTitle}`
}

function buildCaptureDiff(beforeCap: ParsedCapture, afterCap: ParsedCapture) {
  const beforeReport = buildProblemsReport(beforeCap)
  const afterReport = buildProblemsReport(afterCap)

  const beforeBySig = new Map<string, AgentProblemEntry[]>()
  for (const p of beforeReport.problems) {
    const sig = problemSignature(p)
    beforeBySig.set(sig, [...(beforeBySig.get(sig) ?? []), p])
  }
  const afterBySig = new Map<string, AgentProblemEntry[]>()
  for (const p of afterReport.problems) {
    const sig = problemSignature(p)
    afterBySig.set(sig, [...(afterBySig.get(sig) ?? []), p])
  }

  const resolved: AgentProblemEntry[] = []
  const regressed: AgentProblemEntry[] = []
  const persistent: Array<{ before: AgentProblemEntry; after: AgentProblemEntry; metricDeltas: Record<string, number> }> = []

  const allSigs = new Set([...beforeBySig.keys(), ...afterBySig.keys()])
  for (const sig of allSigs) {
    const bList = beforeBySig.get(sig) ?? []
    const aList = afterBySig.get(sig) ?? []
    if (bList.length > 0 && aList.length === 0) {
      resolved.push(...bList)
    } else if (aList.length > 0 && bList.length === 0) {
      regressed.push(...aList)
    } else {
      const count = Math.min(bList.length, aList.length)
      for (let i = 0; i < count; i++) {
        const b = bList[i]
        const a = aList[i]
        const metricDeltas: Record<string, number> = {}
        const keys = new Set([...Object.keys(b.metrics || {}), ...Object.keys(a.metrics || {})])
        for (const k of keys) {
          metricDeltas[k] = Number(((a.metrics?.[k] ?? 0) - (b.metrics?.[k] ?? 0)).toFixed(3))
        }
        persistent.push({ before: b, after: a, metricDeltas })
      }
      if (bList.length > count) resolved.push(...bList.slice(count))
      if (aList.length > count) regressed.push(...aList.slice(count))
    }
  }

  // Compare key layer trajectories across normalized virtual time [0..1]
  const keyLayerIds = Array.from(
    new Set([
      ...beforeCap.frames.flatMap((f: any) => f.layers.filter((l: any) => l.isSyntheticSurface).map((l: any) => l.id)),
      ...afterCap.frames.flatMap((f: any) => f.layers.filter((l: any) => l.isSyntheticSurface).map((l: any) => l.id)),
    ])
  )

  const sampleCount = 60
  const layerTrajectoryDiffs: Record<string, any> = {}
  for (const lid of keyLayerIds) {
    let maxPosDiff = 0
    let maxSizeDiff = 0
    let maxOpacityDiff = 0
    let maxBlurDiff = 0
    for (let s = 0; s < sampleCount; s++) {
      const t = s / (sampleCount - 1)
      const bf = beforeCap.frames[Math.min(beforeCap.frames.length - 1, Math.round(t * (beforeCap.frames.length - 1)))]
      const af = afterCap.frames[Math.min(afterCap.frames.length - 1, Math.round(t * (afterCap.frames.length - 1)))]
      const bl = bf?.layers?.find((l: any) => l.id === lid)
      const al = af?.layers?.find((l: any) => l.id === lid)
      if (!bl || !al) continue
      const posDiff = Math.hypot((al.frame[0] ?? 0) - (bl.frame[0] ?? 0), (al.frame[1] ?? 0) - (bl.frame[1] ?? 0))
      const sizeDiff = Math.hypot((al.frame[2] ?? 0) - (bl.frame[2] ?? 0), (al.frame[3] ?? 0) - (bl.frame[3] ?? 0))
      const opDiff = Math.abs((al.effectiveOpacity ?? 0) - (bl.effectiveOpacity ?? 0))
      const blurDiff = Math.abs((al.blurRadius ?? 0) - (bl.blurRadius ?? 0))
      if (posDiff > maxPosDiff) maxPosDiff = posDiff
      if (sizeDiff > maxSizeDiff) maxSizeDiff = sizeDiff
      if (opDiff > maxOpacityDiff) maxOpacityDiff = opDiff
      if (blurDiff > maxBlurDiff) maxBlurDiff = blurDiff
    }
    layerTrajectoryDiffs[lid] = {
      maxPosDiffPt: Number(maxPosDiff.toFixed(2)),
      maxSizeDiffPt: Number(maxSizeDiff.toFixed(2)),
      maxOpacityDiff: Number(maxOpacityDiff.toFixed(3)),
      maxBlurDiffPt: Number(maxBlurDiff.toFixed(2)),
    }
  }

  return {
    schemaVersion: 2,
    before: {
      captureID: beforeReport.captureID,
      action: beforeReport.action,
      timeScale: beforeReport.timeScale,
      totalFrames: beforeReport.totalFrames,
      durationVirtualMs: beforeReport.durationVirtualMs,
      avgCaptureCostMs: beforeReport.avgCaptureCostMs,
      problemsCount: beforeReport.problems.length,
      countsByKind: beforeReport.countsByKind,
    },
    after: {
      captureID: afterReport.captureID,
      action: afterReport.action,
      timeScale: afterReport.timeScale,
      totalFrames: afterReport.totalFrames,
      durationVirtualMs: afterReport.durationVirtualMs,
      avgCaptureCostMs: afterReport.avgCaptureCostMs,
      problemsCount: afterReport.problems.length,
      countsByKind: afterReport.countsByKind,
    },
    deltaSummary: {
      problemsDelta: afterReport.problems.length - beforeReport.problems.length,
      resolvedCount: resolved.length,
      regressedCount: regressed.length,
      persistentCount: persistent.length,
      captureCostDeltaMs: Number((afterReport.avgCaptureCostMs - beforeReport.avgCaptureCostMs).toFixed(3)),
    },
    resolved,
    regressed,
    persistent,
    layerTrajectoryDiffs,
  }
}

function formatDiffMarkdown(diff: ReturnType<typeof buildCaptureDiff>): string {
  const lines: string[] = []
  lines.push(`# Motion X-Ray Diff: \`${diff.before.captureID}\` → \`${diff.after.captureID}\``)
  lines.push(
    `- **Before:** \`${diff.before.captureID}\` (${diff.before.action}, ${diff.before.totalFrames}f, ${diff.before.problemsCount} problems, avg ${diff.before.avgCaptureCostMs}ms/f)`
  )
  lines.push(
    `- **After:** \`${diff.after.captureID}\` (${diff.after.action}, ${diff.after.totalFrames}f, ${diff.after.problemsCount} problems, avg ${diff.after.avgCaptureCostMs}ms/f)`
  )
  lines.push(
    `- **Delta:** **${diff.deltaSummary.problemsDelta >= 0 ? '+' : ''}${diff.deltaSummary.problemsDelta} problems** (${diff.deltaSummary.resolvedCount} resolved, ${diff.deltaSummary.regressedCount} new/regressed, ${diff.deltaSummary.persistentCount} persistent)`
  )
  lines.push('')
  if (diff.resolved.length > 0) {
    lines.push(`## Resolved Problems (${diff.resolved.length})`)
    for (const p of diff.resolved) {
      lines.push(`- ✅ **[f${p.frameIndex}] \`${p.kind}\` ${p.title}** (${p.sourceLocation ?? '—'}) — ${p.detail}`)
    }
    lines.push('')
  }
  if (diff.regressed.length > 0) {
    lines.push(`## New / Regressed Problems (${diff.regressed.length})`)
    for (const p of diff.regressed) {
      lines.push(`- ❌ **[f${p.frameIndex}] \`${p.kind}\` ${p.title}** (${p.sourceLocation ?? '—'}) — ${p.detail}`)
    }
    lines.push('')
  }
  if (diff.persistent.length > 0) {
    lines.push(`## Persistent Problems (${diff.persistent.length})`)
    for (const item of diff.persistent) {
      const mText = Object.entries(item.metricDeltas)
        .filter(([, v]) => Math.abs(v) > 0.001)
        .map(([k, v]) => `Δ${k}=${v >= 0 ? '+' : ''}${v}`)
        .join(', ')
      lines.push(
        `- ⚠️ **\`${item.after.kind}\` ${item.after.title}** (before f${item.before.frameIndex} → after f${item.after.frameIndex}${mText ? ` · ${mText}` : ''}) — \`${item.after.sourceLocation ?? '—'}\``
      )
    }
    lines.push('')
  }
  lines.push(`## Surface Trajectory Deltas`)
  lines.push(`| Surface ID | Max Pos Δ (pt) | Max Size Δ (pt) | Max Opacity Δ | Max Blur Δ (pt) |`)
  lines.push(`| --- | --- | --- | --- | --- |`)
  for (const [lid, d] of Object.entries(diff.layerTrajectoryDiffs)) {
    lines.push(`| \`${lid}\` | ${d.maxPosDiffPt} | ${d.maxSizeDiffPt} | ${d.maxOpacityDiff} | ${d.maxBlurDiffPt} |`)
  }
  return lines.join('\n')
}

function parseArgs(argv: string[]) {
  const positional: string[] = []
  const flags: Record<string, string | boolean> = {}
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]
    if (a.startsWith('--')) {
      const key = a.slice(2)
      const next = argv[i + 1]
      if (next && !next.startsWith('--')) {
        flags[key] = next
        i++
      } else {
        flags[key] = true
      }
    } else {
      positional.push(a)
    }
  }
  return { positional, flags }
}

function getSimAppDataDir(udid: string): string {
  const res = spawnSync('xcrun', ['simctl', 'get_app_container', udid, BUNDLE_ID, 'data'], { encoding: 'utf8' })
  if (res.status !== 0) {
    throw new Error(`Could not resolve app container for ${BUNDLE_ID} on ${udid}: ${res.stderr}`)
  }
  return res.stdout.trim()
}

async function sendPlaygroundCommand(tuneUrl: string, command: Record<string, any>) {
  const res = await fetch(`${tuneUrl}/api/playground`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(command),
  })
  if (!res.ok) {
    throw new Error(`Failed POST ${tuneUrl}/api/playground: ${res.status} ${await res.text()}`)
  }
  return res.json()
}

function parseJsonlText(jsonlText: string, idFallback = 'latest'): ParsedCapture {
  const lines = jsonlText
    .split('\n')
    .map((l) => l.trim())
    .filter(Boolean)
  let header: any = null
  const frames: any[] = []
  let summary: any = null
  for (const line of lines) {
    try {
      const obj = JSON.parse(line)
      if (obj.type === 'header') header = obj
      else if (obj.type === 'frame') frames.push(obj)
      else if (obj.type === 'summary') summary = obj
    } catch {}
  }
  const id = header?.captureID ?? summary?.captureID ?? idFallback
  return { id, header, frames, summary, meta: {} }
}

function detectSyncFlashOffsetSec(videoPath: string): number {
  if (!existsSync(videoPath)) return 0
  // Sample top-left 20x20 region in the first 2 seconds for magenta (#FF00FF: R>200, G<60, B>200)
  const res = spawnSync(
    'ffmpeg',
    [
      '-v',
      'error',
      '-t',
      '2.5',
      '-i',
      videoPath,
      '-vf',
      'crop=16:16:4:4,scale=1:1',
      '-f',
      'rawvideo',
      '-pix_fmt',
      'rgb24',
      'pipe:1',
    ],
    { maxBuffer: 10 * 1024 * 1024 }
  )
  if (res.status !== 0 || !res.stdout || res.stdout.length < 3) return 0
  const buf = res.stdout
  const fps = 60
  for (let f = 0; f < Math.floor(buf.length / 3); f++) {
    const r = buf[f * 3]
    const g = buf[f * 3 + 1]
    const b = buf[f * 3 + 2]
    if (r > 180 && g < 90 && b > 180) {
      return Number((f / fps).toFixed(4))
    }
  }
  return 0
}

async function runCaptureCommand(positional: string[], flags: Record<string, string | boolean>) {
  if (hostname().split('.')[0] === 'Kits-Shiny-Computer' && !process.env.HIVEMIND_WORKER) {
    throw new Error("xray: refusing simulator capture on Kit's MacBook Pro; run on a leased simulator worker.")
  }
  const action = positional[0] || 'plusPhotos'
  const scale = Number(flags.scale ?? 0.25)
  const udid = String(flags.udid ?? resolveDefaultSimUdid())
  const tuneUrl = String(flags.tune ?? resolveDefaultTuneUrl())
  const title = String(flags.title ?? `Motion X-Ray: ${action} (${scale}×)`)

  const appDataDir = getSimAppDataDir(udid)
  const latestJsonlPath = join(appDataDir, 'tmp', 'motion-xray-latest.jsonl')
  const beforeMtime = existsSync(latestJsonlPath) ? statSync(latestJsonlPath).mtimeMs : 0

  console.log(`[xray] Preparing playground (${action} at ${scale}×) on simulator ${udid}...`)
  const playgroundByAction: Record<string, string> = {
    plusPhotos: 'composer',
    plusMenu: 'composer',
    picker: 'composer',
    level: 'composer',
    send: 'composer',
    dictation: 'composer',
    autocomplete: 'composer',
    drawer: 'drawer',
  }
  const pgId = playgroundByAction[action] ?? 'composer'
  await sendPlaygroundCommand(tuneUrl, { action: 'select', value: pgId })
  await sendPlaygroundCommand(tuneUrl, { action: 'controlsOnMac', flag: true })
  await sendPlaygroundCommand(tuneUrl, { action: 'timeScale', number: 1.0 })
  if (action === 'plusPhotos' || action === 'plusMenu' || action === 'send') {
    await sendPlaygroundCommand(tuneUrl, { action: 'replay', value: 'send' })
    await Bun.sleep(900)
    await sendPlaygroundCommand(tuneUrl, { action: 'composerState', value: 'typingOneLine' })
    await Bun.sleep(350)
  } else if (action === 'picker' || action === 'level' || action === 'dictation' || action === 'autocomplete') {
    await sendPlaygroundCommand(tuneUrl, { action: 'composerState', value: 'idle' })
    await Bun.sleep(350)
  } else {
    await Bun.sleep(350)
  }
  await sendPlaygroundCommand(tuneUrl, { action: 'timeScale', number: scale })
  await Bun.sleep(350)

  const skipVideo = Boolean(flags['no-video'])
  const tempVideoPath = join(TMP_ROOT, `xray-sim-raw-${Date.now()}.mp4`)
  let recProc: ReturnType<typeof spawn> | null = null
  if (!skipVideo) {
    console.log(`[xray] Starting xcrun simctl io ${udid} recordVideo...`)
    recProc = spawn('xcrun', ['simctl', 'io', udid, 'recordVideo', '--codec=h264', '--force', tempVideoPath], {
      stdio: ['ignore', 'pipe', 'pipe'],
    })
    await Bun.sleep(450)
  }

  console.log(`[xray] Triggering runXRay("${action}") on simulator...`)
  await sendPlaygroundCommand(tuneUrl, {
    action: 'runXRay',
    value: action,
    key: title,
    number: scale,
  })

  const deadline = Date.now() + 90_000
  let capturedPath: string | null = null
  while (Date.now() < deadline) {
    await Bun.sleep(250)
    if (existsSync(latestJsonlPath)) {
      const st = statSync(latestJsonlPath)
      if (st.mtimeMs > beforeMtime && st.size > 200) {
        const text = readFileSync(latestJsonlPath, 'utf8')
        if (text.includes('"type":"summary"') || text.includes('"type": "summary"')) {
          capturedPath = latestJsonlPath
          break
        }
      }
    }
  }

  if (recProc) {
    await Bun.sleep(300)
    recProc.kill('SIGINT')
    await new Promise<void>((resolveWait) => {
      const timer = setTimeout(() => resolveWait(), 4000)
      recProc!.on('exit', () => {
        clearTimeout(timer)
        resolveWait()
      })
    })
  }

  if (!capturedPath) {
    throw new Error(`Timed out waiting for ${latestJsonlPath} to finish writing summary line`)
  }

  const jsonlText = readFileSync(capturedPath, 'utf8')
  const { meta, report, bundleDir } = saveCaptureBundle(jsonlText, {
    action,
    scale,
    title,
    udid,
    videoPath: !skipVideo && existsSync(tempVideoPath) ? tempVideoPath : null,
    detectsSyncFlash: !skipVideo,
  })

  if (!flags['keep-scale']) {
    await sendPlaygroundCommand(tuneUrl, { action: 'timeScale', number: 1.0 })
  }

  if (flags.json) {
    console.log(JSON.stringify(report, null, 2))
    return
  }
  printCaptureSummary(meta, report, bundleDir)
}

function saveCaptureBundle(
  jsonlText: string,
  opts: { action: string; scale: number; title: string; udid: string | null; videoPath: string | null; detectsSyncFlash: boolean; id?: string }
) {
  const parsed = parseJsonlText(jsonlText)
  const capId = opts.id || parsed.id || `xray_${Date.now()}`
  parsed.id = capId
  const bundleDir = join(CAPTURES_DIR, capId)
  mkdirSync(bundleDir, { recursive: true })

  const savedJsonl = join(bundleDir, 'capture.jsonl')
  const savedVideo = join(bundleDir, 'video.mp4')
  writeFileSync(savedJsonl, jsonlText, 'utf8')
  if (opts.videoPath) {
    copyFileSync(opts.videoPath, savedVideo)
  }

  const syncOffsetSec = opts.detectsSyncFlash && opts.videoPath ? detectSyncFlashOffsetSec(savedVideo) : 0
  const meta = {
    id: capId,
    title: parsed.header?.title ?? opts.title,
    action: parsed.header?.action ?? opts.action,
    scale: parsed.header?.timeScale ?? opts.scale,
    udid: opts.udid,
    createdAt: new Date().toISOString(),
    totalFrames: parsed.frames.length,
    durationWallMs: parsed.summary?.durationWallMs ?? 0,
    durationVirtualMs: parsed.summary?.durationVirtualMs ?? 0,
    avgCaptureCostMs: parsed.summary?.avgCaptureCostMs ?? 0,
    maxCaptureCostMs: parsed.summary?.maxCaptureCostMs ?? 0,
    findingsCount: parsed.summary?.findings?.length ?? 0,
    videoSyncOffsetSec: syncOffsetSec,
    hasVideo: existsSync(savedVideo),
  }
  parsed.meta = meta
  const report = buildProblemsReport(parsed)
  writeFileSync(join(bundleDir, 'meta.json'), JSON.stringify(meta, null, 2), 'utf8')
  writeFileSync(join(bundleDir, 'problems.json'), JSON.stringify(report, null, 2), 'utf8')
  writeFileSync(join(bundleDir, 'problems.md'), formatProblemsMarkdown(report), 'utf8')
  writeFileSync(join(CAPTURES_DIR, 'latest.json'), JSON.stringify(meta, null, 2), 'utf8')
  return { meta, report, bundleDir }
}

function printCaptureSummary(meta: any, report: AgentProblemsReport, bundleDir: string) {
  console.log(`[xray] Capture complete: ${meta.id}`)
  console.log(`  Frames:         ${meta.totalFrames} (${meta.durationWallMs}ms wall / ${meta.durationVirtualMs}ms virtual at ${meta.scale}×)`)
  console.log(`  Capture Cost:   avg ${meta.avgCaptureCostMs}ms/frame (max ${meta.maxCaptureCostMs}ms/frame)`)
  console.log(`  Video Sync:     offset ${meta.videoSyncOffsetSec}s (${meta.hasVideo ? join(bundleDir, 'video.mp4') : 'no video'})`)
  console.log(`  Findings:       ${report.problems.length} automatic issue markers`)
  for (const p of report.problems) {
    console.log(`    • [Frame ${p.frameIndex} · ${p.kind}] ${p.title} (${p.sourceLocation ?? '—'})`)
  }
  console.log(`  Report JSON:    ${join(bundleDir, 'problems.json')}`)
  console.log(`  Bundle:         ${bundleDir}`)
}

// Bundles a capture the app wrote during a lab run (`OPENCODE_LAB_XRAY`, copied out by
// `scripts/lab-compare.sh` as `<side>.xray.jsonl`) so `report`, `diff` and `serve` can read it.
function runImportCommand(positional: string[], flags: Record<string, string | boolean>) {
  const jsonlPath = positional[0]
  if (!jsonlPath || !existsSync(jsonlPath)) {
    console.error('Usage: bun scripts/xray.ts import <capture.jsonl> [--id <capture-id>] [--video <file.mp4>] [--json]')
    process.exit(1)
  }
  const videoPath = typeof flags.video === 'string' && existsSync(flags.video) ? flags.video : null
  const { meta, report, bundleDir } = saveCaptureBundle(readFileSync(jsonlPath, 'utf8'), {
    action: 'import',
    scale: 1,
    title: `Motion X-Ray: ${jsonlPath}`,
    udid: null,
    videoPath,
    detectsSyncFlash: false,
    id: typeof flags.id === 'string' ? flags.id : undefined,
  })
  if (flags.json) {
    console.log(JSON.stringify(report, null, 2))
    return
  }
  printCaptureSummary(meta, report, bundleDir)
}

function listCaptures(): any[] {
  if (!existsSync(CAPTURES_DIR)) return []
  const entries = readdirSync(CAPTURES_DIR, { withFileTypes: true })
  const items: any[] = []
  for (const e of entries) {
    if (!e.isDirectory()) continue
    const metaPath = join(CAPTURES_DIR, e.name, 'meta.json')
    if (existsSync(metaPath)) {
      try {
        items.push(JSON.parse(readFileSync(metaPath, 'utf8')))
      } catch {}
    }
  }
  items.sort((a, b) => String(b.createdAt).localeCompare(String(a.createdAt)))
  return items
}

function resolveCaptureId(requestedId: string): string | null {
  if (requestedId === 'latest') {
    const latestMetaPath = join(CAPTURES_DIR, 'latest.json')
    if (existsSync(latestMetaPath)) {
      try {
        const m = JSON.parse(readFileSync(latestMetaPath, 'utf8'))
        if (m.id && existsSync(join(CAPTURES_DIR, m.id, 'capture.jsonl'))) return m.id
      } catch {}
    }
    const all = listCaptures()
    return all[0]?.id ?? null
  }
  if (existsSync(join(CAPTURES_DIR, requestedId, 'capture.jsonl'))) return requestedId
  return null
}

function loadCaptureBundle(idOrLatest: string): ParsedCapture | null {
  const id = resolveCaptureId(idOrLatest)
  if (!id) return null
  const dir = join(CAPTURES_DIR, id)
  const jsonlPath = join(dir, 'capture.jsonl')
  const metaPath = join(dir, 'meta.json')
  const parsed = parseJsonlText(readFileSync(jsonlPath, 'utf8'), id)
  parsed.id = id
  if (existsSync(metaPath)) {
    try {
      parsed.meta = JSON.parse(readFileSync(metaPath, 'utf8'))
    } catch {}
  }
  if (parsed.summary?.findings) {
    parsed.summary.findings = filterCleanFindings(parsed.summary.findings)
  }
  // Enrich layers with inferred sourceLocation when missing from older captures
  for (const frame of parsed.frames ?? []) {
    for (const layer of frame.layers ?? []) {
      if (!layer.sourceLocation) {
        const inferred = inferLayerSourceLocation(layer)
        if (inferred) layer.sourceLocation = inferred
      }
    }
  }
  return parsed
}

function runReportCommand(positional: string[], flags: Record<string, string | boolean>) {
  const idOrLatest = positional[0] || 'latest'
  const bundle = loadCaptureBundle(idOrLatest)
  if (!bundle) {
    console.error(`Capture not found: ${idOrLatest}`)
    process.exit(1)
  }
  const report = buildProblemsReport(bundle)
  const dir = join(CAPTURES_DIR, bundle.id)
  if (existsSync(dir)) {
    writeFileSync(join(dir, 'problems.json'), JSON.stringify(report, null, 2), 'utf8')
    writeFileSync(join(dir, 'problems.md'), formatProblemsMarkdown(report), 'utf8')
  }
  if (flags.json) {
    console.log(JSON.stringify(report, null, 2))
  } else {
    console.log(formatProblemsMarkdown(report))
  }
}

function runDiffCommand(positional: string[], flags: Record<string, string | boolean>) {
  const beforeId = positional[0]
  const afterId = positional[1] || 'latest'
  if (!beforeId) {
    console.error('Usage: bun scripts/xray.ts diff <before-id> [after-id] [--json]')
    process.exit(1)
  }
  const beforeCap = loadCaptureBundle(beforeId)
  const afterCap = loadCaptureBundle(afterId)
  if (!beforeCap) {
    console.error(`Before capture not found: ${beforeId}`)
    process.exit(1)
  }
  if (!afterCap) {
    console.error(`After capture not found: ${afterId}`)
    process.exit(1)
  }
  const diff = buildCaptureDiff(beforeCap, afterCap)
  if (flags.json) {
    console.log(JSON.stringify(diff, null, 2))
  } else {
    console.log(formatDiffMarkdown(diff))
  }
}

function serveViewer(port: number) {
  const server = Bun.serve({
    hostname: '127.0.0.1',
    port,
    async fetch(req) {
      const url = new URL(req.url)
      if (url.pathname === '/api/captures') {
        return Response.json({ captures: listCaptures() })
      }
      if (url.pathname.startsWith('/api/capture/')) {
        const id = decodeURIComponent(url.pathname.slice('/api/capture/'.length)) || 'latest'
        const bundle = loadCaptureBundle(id)
        if (!bundle) return Response.json({ error: 'Capture not found' }, { status: 404 })
        return Response.json(bundle)
      }
      if (url.pathname.startsWith('/api/report/')) {
        const id = decodeURIComponent(url.pathname.slice('/api/report/'.length)) || 'latest'
        const bundle = loadCaptureBundle(id)
        if (!bundle) return Response.json({ error: 'Capture not found' }, { status: 404 })
        return Response.json(buildProblemsReport(bundle))
      }
      if (url.pathname === '/api/diff') {
        const beforeId = url.searchParams.get('before') || ''
        const afterId = url.searchParams.get('after') || 'latest'
        const beforeCap = loadCaptureBundle(beforeId)
        const afterCap = loadCaptureBundle(afterId)
        if (!beforeCap || !afterCap) {
          return Response.json({ error: 'Capture not found for diff' }, { status: 404 })
        }
        return Response.json(buildCaptureDiff(beforeCap, afterCap))
      }
      if (url.pathname.startsWith('/api/video/')) {
        const id = resolveCaptureId(decodeURIComponent(url.pathname.slice('/api/video/'.length)) || 'latest')
        if (!id) return new Response('Not found', { status: 404 })
        const videoPath = join(CAPTURES_DIR, id, 'video.mp4')
        if (!existsSync(videoPath)) return new Response('No video', { status: 404 })
        const file = Bun.file(videoPath)
        const range = req.headers.get('range')
        if (range) {
          const size = file.size
          const match = /bytes=(\d+)-(\d*)/.exec(range)
          if (match) {
            const start = parseInt(match[1], 10)
            const end = match[2] ? parseInt(match[2], 10) : size - 1
            return new Response(file.slice(start, end + 1), {
              status: 206,
              headers: {
                'Content-Range': `bytes ${start}-${end}/${size}`,
                'Accept-Ranges': 'bytes',
                'Content-Length': String(end - start + 1),
                'Content-Type': 'video/mp4',
              },
            })
          }
        }
        return new Response(file, {
          headers: {
            'Content-Type': 'video/mp4',
            'Accept-Ranges': 'bytes',
          },
        })
      }
      if (url.pathname === '/api/trigger' && req.method === 'POST') {
        const body = (await req.json().catch(() => ({}))) as any
        const action = body.action || 'plusPhotos'
        const scale = Number(body.scale ?? 0.25)
        runCaptureCommand([action], { scale: String(scale) }).catch((e) => console.error('[xray trigger error]', e))
        return Response.json({ ok: true, status: 'started', action, scale })
      }
      return new Response(VIEWER_HTML, {
        headers: { 'content-type': 'text/html; charset=utf-8' },
      })
    },
  })
  console.log(`Motion X-Ray Viewer listening on http://127.0.0.1:${server.port}`)
}

const VIEWER_HTML = /* html */ `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>Motion X-Ray · Isometric Layer & Spring Debugger</title>
<style>
  :root {
    --bg: #0b0d12;
    --panel: #12151e;
    --panel-2: #181c28;
    --border: rgba(255, 255, 255, 0.09);
    --text: #eef2ff;
    --muted: #8b95b0;
    --cyan: #38bdf8;
    --violet: #c084fc;
    --amber: #fbbf24;
    --emerald: #34d399;
    --coral: #fb7185;
    --blue: #60a5fa;
  }
  * { box-sizing: border-box; }
  html, body {
    margin: 0; padding: 0; width: 100%; height: 100%;
    background: var(--bg); color: var(--text);
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Inter", sans-serif;
    font-size: 12px; overflow: hidden; user-select: none;
  }
  .app {
    display: grid;
    grid-template-rows: 48px 1fr 225px;
    width: 100vw; height: 100vh;
  }
  /* Top Header */
  .topbar {
    display: flex; align-items: center; justify-content: space-between;
    padding: 0 14px; background: var(--panel); border-bottom: 1px solid var(--border);
    gap: 12px;
  }
  .brand {
    display: flex; align-items: center; gap: 10px; font-weight: 700; font-size: 13px; letter-spacing: -0.01em;
  }
  .brand-badge {
    padding: 2px 7px; border-radius: 5px;
    background: linear-gradient(135deg, rgba(56,189,248,0.22), rgba(192,132,252,0.22));
    border: 1px solid rgba(56,189,248,0.4); color: var(--cyan); font-size: 11px; font-weight: 600;
  }
  .toolbar-group {
    display: flex; align-items: center; gap: 6px;
  }
  button, select {
    background: var(--panel-2); color: var(--text);
    border: 1px solid var(--border); border-radius: 6px;
    padding: 5px 9px; font-size: 11.5px; font-weight: 500;
    cursor: pointer; transition: background 0.12s, border-color 0.12s;
  }
  button:hover, select:hover { background: #22283a; border-color: rgba(255,255,255,0.2); }
  button.active {
    background: rgba(56, 189, 248, 0.18);
    border-color: var(--cyan); color: #fff;
  }
  button.danger {
    background: rgba(251, 113, 133, 0.16);
    border-color: rgba(251, 113, 133, 0.5); color: #fecdd3;
  }
  .slider-wrap {
    display: flex; align-items: center; gap: 6px; color: var(--muted); font-size: 11px;
    background: var(--panel-2); padding: 3px 8px; border-radius: 6px; border: 1px solid var(--border);
  }
  .slider-wrap input[type="range"] { width: 84px; accent-color: var(--cyan); }
  .legend {
    display: flex; align-items: center; gap: 10px; font-size: 11px; color: var(--muted);
  }
  .legend-item { display: flex; align-items: center; gap: 4px; }
  .dot { width: 8px; height: 8px; border-radius: 50%; display: inline-block; }

  /* Main Workspace */
  .workspace {
    display: grid;
    grid-template-columns: 270px 1fr 390px;
    min-height: 0; overflow: hidden;
  }
  /* Left Video & Phase Column */
  .video-col {
    background: var(--panel); border-right: 1px solid var(--border);
    display: flex; flex-direction: column; min-height: 0; padding: 10px; gap: 8px;
  }
  .col-title {
    font-size: 11px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.05em;
    color: var(--muted); display: flex; justify-content: space-between; align-items: center;
  }
  .phone-stage {
    position: relative; flex: 1; min-height: 0;
    display: flex; align-items: center; justify-content: center;
    background: #07080c; border-radius: 12px; border: 1px solid var(--border); overflow: hidden;
  }
  .phone-stage video {
    max-width: 100%; max-height: 100%; object-fit: contain; border-radius: 8px;
  }
  .phone-overlay-canvas {
    position: absolute; inset: 0; width: 100%; height: 100%; pointer-events: none;
  }
  .step-banner {
    background: var(--panel-2); border: 1px solid var(--border); border-radius: 8px;
    padding: 8px 10px; font-size: 11.5px; line-height: 1.4;
  }
  .step-banner .step-name { font-weight: 700; color: var(--cyan); margin-bottom: 2px; }
  .step-banner .step-detail { color: var(--muted); font-size: 11px; }

  /* Center Isometric 3D Stage */
  .iso-stage {
    position: relative; background: radial-gradient(circle at 50% 45%, #151926 0%, #090b10 100%);
    overflow: hidden; min-height: 0;
  }
  #isoCanvas {
    width: 100%; height: 100%; display: block; cursor: grab;
  }
  #isoCanvas:active { cursor: grabbing; }
  .stage-hud {
    position: absolute; top: 10px; left: 12px; right: 12px;
    display: flex; justify-content: space-between; align-items: flex-start; pointer-events: none;
  }
  .hud-pill {
    pointer-events: auto;
    background: rgba(18, 21, 30, 0.86); backdrop-filter: blur(10px);
    border: 1px solid var(--border); border-radius: 8px;
    padding: 7px 11px; font-size: 11.5px; max-width: 540px;
  }
  .finding-banner {
    background: rgba(136, 19, 55, 0.85);
    border: 1px solid var(--coral); color: #ffe4e6;
    border-radius: 8px; padding: 8px 12px; max-width: 460px; pointer-events: auto;
    box-shadow: 0 8px 24px rgba(0,0,0,0.45);
  }
  .finding-banner .f-title { font-weight: 700; color: #fda4af; margin-bottom: 3px; font-size: 12px; }
  .finding-banner .f-desc { font-size: 11px; line-height: 1.38; color: #fecdd3; }

  /* Right Inspector Column */
  .inspector-col {
    background: var(--panel); border-left: 1px solid var(--border);
    display: flex; flex-direction: column; min-height: 0;
  }
  .tabs {
    display: grid; grid-template-columns: repeat(3, 1fr);
    border-bottom: 1px solid var(--border); background: var(--panel-2);
  }
  .tab-btn {
    border: none; border-bottom: 2px solid transparent; border-radius: 0;
    padding: 9px 6px; font-size: 11.5px; font-weight: 600; color: var(--muted);
    background: transparent;
  }
  .tab-btn.active {
    color: var(--text); border-bottom-color: var(--cyan); background: rgba(56,189,248,0.06);
  }
  .tab-body {
    flex: 1; overflow-y: auto; padding: 10px; display: flex; flex-direction: column; gap: 8px;
  }
  .card {
    background: var(--panel-2); border: 1px solid var(--border); border-radius: 8px;
    padding: 9px 10px; cursor: pointer; transition: border-color 0.12s, background 0.12s;
  }
  .card:hover { border-color: rgba(255,255,255,0.24); }
  .card.selected { border-color: var(--cyan); background: rgba(56, 189, 248, 0.1); }
  .card.finding-card { border-left: 3px solid var(--coral); }
  .card-head {
    display: flex; align-items: center; justify-content: space-between; gap: 6px;
    font-weight: 600; font-size: 12px; margin-bottom: 4px;
  }
  .badge {
    font-size: 10px; padding: 1px 6px; border-radius: 4px; font-weight: 600;
    background: rgba(255,255,255,0.08); color: var(--muted); white-space: nowrap;
  }
  .badge.pos { background: rgba(56,189,248,0.18); color: var(--cyan); }
  .badge.size { background: rgba(192,132,252,0.18); color: var(--violet); }
  .badge.op { background: rgba(251,191,36,0.18); color: var(--amber); }
  .badge.blur { background: rgba(52,211,153,0.18); color: var(--emerald); }
  .badge.err { background: rgba(251,113,133,0.22); color: var(--coral); }

  .kv-grid {
    display: grid; grid-template-columns: 92px 1fr; gap: 4px 8px;
    font-size: 11px; margin-top: 6px;
  }
  .kv-k { color: var(--muted); }
  .kv-v { font-family: "SF Mono", Menlo, monospace; font-size: 10.5px; color: var(--text); word-break: break-all; }
  .lineage-chain {
    display: flex; flex-wrap: wrap; gap: 4px; margin-top: 6px;
  }
  .crumb {
    padding: 2px 6px; border-radius: 4px; background: rgba(255,255,255,0.06);
    border: 1px solid var(--border); font-family: "SF Mono", Menlo, monospace; font-size: 10px;
    cursor: pointer;
  }
  .crumb:hover { border-color: var(--cyan); color: var(--cyan); }
  .tunable-chip {
    display: inline-block; padding: 2px 6px; margin: 2px 4px 2px 0;
    border-radius: 4px; background: rgba(192,132,252,0.14); border: 1px solid rgba(192,132,252,0.35);
    color: #e9d5ff; font-family: "SF Mono", Menlo, monospace; font-size: 10px;
  }

  /* Bottom Timeline & Curves Deck */
  .timeline-deck {
    background: var(--panel); border-top: 1px solid var(--border);
    display: grid; grid-template-rows: 38px 1fr; min-height: 0;
  }
  .transport-bar {
    display: flex; align-items: center; justify-content: space-between;
    padding: 0 12px; border-bottom: 1px solid var(--border); background: var(--panel-2); gap: 10px;
  }
  .time-readout {
    font-family: "SF Mono", Menlo, monospace; font-size: 11.5px; color: var(--cyan);
    min-width: 250px;
  }
  .curves-wrap {
    position: relative; width: 100%; height: 100%; min-height: 0;
  }
  #timelineCanvas {
    width: 100%; height: 100%; display: block; cursor: ew-resize;
  }
</style>
</head>
<body>
<div class="app">
  <!-- TOP BAR -->
  <div class="topbar">
    <div class="brand">
      <span>MOTION X-RAY</span>
      <select id="captureSelect" title="Select Capture"></select>
      <select id="compareSelect" title="Compare Before Capture (Diff Mode)">
        <option value="">Diff: Off (Single Capture)</option>
      </select>
      <span class="brand-badge" id="captureBadge">Loading…</span>
    </div>

    <div class="toolbar-group">
      <button id="viewIsoBtn" class="active" title="Isometric 3D Exploded Stack">Isometric 3D</button>
      <button id="viewSideBtn" title="Side Z-Order Profile">Side Z-Profile</button>
      <button id="viewFlatBtn" title="Flat 2D Window Space">Flat 2D</button>
      <button id="soloBtn" title="Isolate/Solo Selected Layer (S)">Solo Layer</button>
      <div class="slider-wrap">
        <span>Explode Z</span>
        <input type="range" id="explodeSlider" min="0" max="56" step="1" value="26" />
        <span id="explodeVal">26pt</span>
      </div>
      <div class="slider-wrap">
        <span>Trails</span>
        <input type="range" id="trailSlider" min="0" max="24" step="2" value="14" />
        <span id="trailVal">14f</span>
      </div>
    </div>

    <div class="toolbar-group">
      <select id="layerFilterSelect" title="Filter layers in 3D stack">
        <option value="all">All Layers + Surfaces</option>
        <option value="surfaces">Key Morph Surfaces (S:*)</option>
        <option value="moving">Moving This Frame Only</option>
        <option value="glass">Glass & Blur Layers Only</option>
      </select>
      <select id="curveModeSelect" title="Property Curve Mode">
        <option value="selected">Curves: Selected Layer (opacity, frame, blur, cornerRadius)</option>
        <option value="handoff">Curves: Compare Composer vs Sheet Handoff</option>
      </select>
      <button id="shareBtn" title="Copy Shareable URL to this exact frame & layer">🔗 Share Frame</button>
    </div>

    <div class="legend">
      <span class="legend-item"><i class="dot" style="background:var(--cyan)"></i>Pos Δ</span>
      <span class="legend-item"><i class="dot" style="background:var(--violet)"></i>Size/Scale Δ</span>
      <span class="legend-item"><i class="dot" style="background:var(--amber)"></i>Opacity Δ</span>
      <span class="legend-item"><i class="dot" style="background:var(--emerald)"></i>Glass/Blur</span>
      <span class="legend-item"><i class="dot" style="background:var(--coral)"></i>Issue</span>
    </div>
  </div>

  <!-- WORKSPACE -->
  <div class="workspace">
    <!-- Left Simulator Video + Step Context -->
    <div class="video-col">
      <div class="col-title">
        <span>Synced Simulator Video</span>
        <span id="syncStatus" style="color:var(--emerald)">VSync Locked</span>
      </div>
      <div class="phone-stage">
        <video id="simVideo" muted playsinline preload="auto"></video>
        <canvas id="videoOverlay" class="phone-overlay-canvas"></canvas>
      </div>
      <div class="step-banner">
        <div class="step-name" id="stepName">Step —</div>
        <div class="step-detail" id="stepDetail">Scrub timeline or press Space to inspect each frame.</div>
      </div>
    </div>

    <!-- Center 3D Isometric Exploded View -->
    <div class="iso-stage">
      <canvas id="isoCanvas"></canvas>
      <div class="stage-hud">
        <div class="hud-pill" id="hudSummary">
          Drag to orbit 3D stack · Scroll to zoom · Click any layer card to inspect its view type, source file:line & spring
        </div>
        <div class="finding-banner" id="activeFindingBanner" style="display:none">
          <div class="f-title" id="activeFindingTitle"></div>
          <div class="f-desc" id="activeFindingDesc"></div>
        </div>
      </div>
    </div>

    <!-- Right Inspector -->
    <div class="inspector-col">
      <div class="tabs" style="grid-template-columns: repeat(4, 1fr)">
        <button class="tab-btn active" data-tab="moving">Moving (<span id="movingCount">0</span>)</button>
        <button class="tab-btn" data-tab="findings">Problems (<span id="findingsCount">0</span>)</button>
        <button class="tab-btn" data-tab="inspector">Inspector</button>
        <button class="tab-btn" data-tab="diff">Diff (<span id="diffCount">0</span>)</button>
      </div>
      <div class="tab-body" id="tabBody"></div>
    </div>
  </div>

  <!-- BOTTOM TIMELINE & PROPERTY CURVES -->
  <div class="timeline-deck">
    <div class="transport-bar">
      <div class="toolbar-group">
        <button id="playBtn">▶ Play</button>
        <button id="prevFrameBtn" title="Step back 1 frame (←)">⟨ -1f</button>
        <button id="nextFrameBtn" title="Step forward 1 frame (→)">+1f ⟩</button>
        <button id="prevIssueBtn" class="danger" title="Jump to previous issue ([)">⚠ Prev Issue</button>
        <button id="nextIssueBtn" class="danger" title="Jump to next issue (])">Next Issue ⚠</button>
        <select id="playSpeedSelect">
          <option value="0.25">Play 0.25×</option>
          <option value="0.5" selected>Play 0.5×</option>
          <option value="1">Play 1.0×</option>
          <option value="0.1">Play 0.1×</option>
        </select>
      </div>

      <div class="toolbar-group" id="phaseJumpGroup">
        <button data-jump-phase="1.">Phase 1</button>
        <button data-jump-phase="2.">Phase 2</button>
        <button data-jump-phase="3.">Phase 3</button>
        <button data-jump-phase="4.">Phase 4</button>
      </div>

      <div class="time-readout" id="timeReadout">Frame 0 / 0 · 0.0ms</div>
    </div>
    <div class="curves-wrap">
      <canvas id="timelineCanvas"></canvas>
    </div>
  </div>
</div>

<script>
const state = {
  capturesList: [],
  capture: null,
  compareCapture: null,
  diffReport: null,
  frameIdx: 0,
  playing: false,
  playSpeed: 0.5,
  lastPlayTick: 0,
  selectedLayerId: 'S:photo-sheet-outgoing',
  hoveredLayerId: null,
  soloLayer: false,
  activeTab: 'moving',
  layerFilter: 'all',
  curveMode: 'selected',
  // 3D camera state
  camPitch: 0.86,     // radians (~49 deg)
  camYaw: -0.58,      // radians (~-33 deg)
  camZoom: 0.62,
  camPanX: -55,
  camPanY: 10,
  explodeZ: 22,
  trailFrames: 16,
  hitPolys: [],
};

const isoCanvas = document.getElementById('isoCanvas');
const isoCtx = isoCanvas.getContext('2d');
const tlCanvas = document.getElementById('timelineCanvas');
const tlCtx = tlCanvas.getContext('2d');
const simVideo = document.getElementById('simVideo');
const videoOverlay = document.getElementById('videoOverlay');
const voCtx = videoOverlay.getContext('2d');

function syncUrlParams() {
  if (!state.capture) return;
  const params = new URLSearchParams(window.location.search);
  params.set('capture', state.capture.id);
  params.set('frame', String(state.frameIdx));
  if (state.selectedLayerId) params.set('layer', state.selectedLayerId);
  if (state.soloLayer) params.set('solo', '1'); else params.delete('solo');
  if (state.compareCapture?.id) params.set('compare', state.compareCapture.id); else params.delete('compare');
  params.set('curves', state.curveMode);
  const newUrl = window.location.pathname + '?' + params.toString();
  window.history.replaceState(null, '', newUrl);
}

async function initViewerFromUrl() {
  const params = new URLSearchParams(window.location.search);
  const requestedCapture = params.get('capture') || 'latest';
  const requestedCompare = params.get('compare') || '';
  const requestedFrame = params.get('frame');
  const requestedLayer = params.get('layer');
  const requestedSolo = params.get('solo') === '1';
  const requestedCurves = params.get('curves');

  if (requestedLayer) state.selectedLayerId = requestedLayer;
  if (requestedSolo) {
    state.soloLayer = true;
    document.getElementById('soloBtn').classList.add('active');
  }
  if (requestedCurves === 'handoff' || requestedCurves === 'selected') {
    state.curveMode = requestedCurves;
    document.getElementById('curveModeSelect').value = requestedCurves;
  }

  const listRes = await fetch('/api/captures');
  if (listRes.ok) {
    const listData = await listRes.json();
    state.capturesList = listData.captures || [];
    const capSel = document.getElementById('captureSelect');
    const cmpSel = document.getElementById('compareSelect');
    capSel.innerHTML = state.capturesList.map(c =>
      \`<option value="\${c.id}">\${c.action} (\${c.scale}×) · \${c.totalFrames}f · \${c.id.slice(-6)}</option>\`
    ).join('');
    cmpSel.innerHTML = '<option value="">Diff: Off (Single Capture)</option>' + state.capturesList.map(c =>
      \`<option value="\${c.id}">Before: \${c.action} (\${c.scale}×) · \${c.id.slice(-6)}</option>\`
    ).join('');
  }

  await loadCaptureById(requestedCapture, requestedFrame !== null ? Number(requestedFrame) : null);
  if (requestedCompare) {
    document.getElementById('compareSelect').value = requestedCompare;
    await loadCompareCaptureById(requestedCompare);
  }
}

async function loadCaptureById(idOrLatest, initialFrame = null) {
  const res = await fetch('/api/capture/' + encodeURIComponent(idOrLatest));
  if (!res.ok) return;
  const data = await res.json();
  state.capture = data;
  document.getElementById('captureSelect').value = data.id;

  const scale = data.header?.timeScale ?? 0.25;
  const action = data.header?.action ?? 'plusPhotos';
  document.getElementById('captureBadge').textContent =
    \`\${action} · \${scale}× · \${data.frames.length}f · avg \${data.summary?.avgCaptureCostMs ?? 0}ms/f\`;
  document.getElementById('findingsCount').textContent = String((data.summary?.findings ?? []).length);

  simVideo.src = '/api/video/' + encodeURIComponent(data.id);
  simVideo.load();

  // Pick a sensible default selectedLayerId if the current one isn't in this capture
  const firstFrameLayers = data.frames?.[0]?.layers ?? [];
  if (!firstFrameLayers.some(l => l.id === state.selectedLayerId)) {
    const firstSurface = firstFrameLayers.find(l => l.isSyntheticSurface) || firstFrameLayers[0];
    if (firstSurface) state.selectedLayerId = firstSurface.id;
  }

  if (initialFrame !== null && Number.isFinite(initialFrame)) {
    setFrame(initialFrame);
  } else {
    const fuseFinding = (data.summary?.findings ?? []).find(f => f.id.includes('fusing')) || (data.summary?.findings ?? [])[0];
    setFrame(fuseFinding ? fuseFinding.frameIndex : 0);
  }
}

async function loadCompareCaptureById(beforeId) {
  if (!beforeId || !state.capture) {
    state.compareCapture = null;
    state.diffReport = null;
    document.getElementById('diffCount').textContent = '0';
    syncUrlParams();
    renderIsoStage();
    renderTimeline();
    renderInspector();
    return;
  }
  const [capRes, diffRes] = await Promise.all([
    fetch('/api/capture/' + encodeURIComponent(beforeId)),
    fetch(\`/api/diff?before=\${encodeURIComponent(beforeId)}&after=\${encodeURIComponent(state.capture.id)}\`),
  ]);
  if (capRes.ok) state.compareCapture = await capRes.json();
  if (diffRes.ok) {
    state.diffReport = await diffRes.json();
    const totalDiffs = (state.diffReport.resolved?.length ?? 0) + (state.diffReport.regressed?.length ?? 0);
    document.getElementById('diffCount').textContent = String(totalDiffs);
  }
  syncUrlParams();
  renderIsoStage();
  renderTimeline();
  renderInspector();
}

function getFrameDelta(frameIdx, layer) {
  const frames = state.capture?.frames ?? [];
  if (frameIdx <= 0 || !frames[frameIdx - 1]) {
    return { dx: 0, dy: 0, dw: 0, dh: 0, dScale: 0, dOp: 0, dBlur: 0, dCorner: 0, totalScore: 0, changeKinds: [] };
  }
  const prev = frames[frameIdx - 1].layers.find(l => l.id === layer.id);
  if (!prev) {
    return { dx: 0, dy: 0, dw: 0, dh: 0, dScale: 0, dOp: layer.effectiveOpacity, dBlur: layer.blurRadius, dCorner: 0, totalScore: 15, changeKinds: ['popIn'] };
  }
  const dx = layer.frame[0] - prev.frame[0];
  const dy = layer.frame[1] - prev.frame[1];
  const dw = layer.frame[2] - prev.frame[2];
  const dh = layer.frame[3] - prev.frame[3];
  const dScale = Math.hypot(layer.scaleX - prev.scaleX, layer.scaleY - prev.scaleY);
  const dOp = layer.effectiveOpacity - prev.effectiveOpacity;
  const dBlur = layer.blurRadius - prev.blurRadius;
  const dCorner = layer.cornerRadius - prev.cornerRadius;

  const changeKinds = [];
  if (Math.hypot(dx, dy) > 0.35) changeKinds.push('pos');
  if (Math.hypot(dw, dh) > 0.35 || dScale > 0.003) changeKinds.push('size');
  if (Math.abs(dOp) > 0.008) changeKinds.push('op');
  if (Math.abs(dBlur) > 0.08) changeKinds.push('blur');
  if (Math.abs(dCorner) > 0.2) changeKinds.push('corner');

  const totalScore = Math.hypot(dx, dy) + Math.hypot(dw, dh) * 1.2 + Math.abs(dOp) * 45 + Math.abs(dBlur) * 3 + dScale * 80;
  return { dx, dy, dw, dh, dScale, dOp, dBlur, dCorner, totalScore, changeKinds };
}

function setFrame(idx) {
  if (!state.capture || !state.capture.frames.length) return;
  const maxIdx = state.capture.frames.length - 1;
  state.frameIdx = Math.max(0, Math.min(maxIdx, Math.round(idx)));
  const frame = state.capture.frames[state.frameIdx];

  // Sync video time
  const syncOffset = state.capture.meta?.videoSyncOffsetSec ?? 0;
  const targetVideoSec = syncOffset + (frame.wallMs / 1000);
  if (Number.isFinite(targetVideoSec) && simVideo.readyState >= 1) {
    if (Math.abs(simVideo.currentTime - targetVideoSec) > 0.008) {
      simVideo.currentTime = targetVideoSec;
    }
  }

  // Update time readout & step banner
  document.getElementById('timeReadout').textContent =
    \`Frame \${frame.index} / \${maxIdx} · \${frame.wallMs.toFixed(0)}ms wall (\${frame.virtualMs.toFixed(0)}ms @ 1×) · capture \${frame.captureCostMs.toFixed(2)}ms\`;
  document.getElementById('stepName').textContent = frame.activeAction || 'Idle';

  const evText = (frame.events ?? []).map(e => \`\${e.name}\${e.detail ? ': ' + e.detail : ''}\`).join(' | ');
  const morph = frame.morphState?.morphs?.['photo-sheet'];
  const comp = frame.morphState?.composerHandoff;
  let statusLine = evText;
  if (!statusLine && morph) {
    statusLine = \`photo-sheet: phase=\${morph.phase} progress=\${morph.progress.toFixed(2)} reveal=\${morph.reveal.toFixed(2)} continuousGlass=\${morph.continuousGlass} | composer: HandsGlassOver=\${comp?.handsGlassOverOpen ? 'HIDDEN (0)' : 'SHOWN (1)'} height=\${comp?.composerRect?.[3] ?? 56}pt\`;
  }
  document.getElementById('stepDetail').textContent = statusLine || 'Presentation tree sampled on CADisplayLink.';

  // Check active findings covering this frame
  const findings = state.capture.summary?.findings ?? [];
  const activeFinding = findings.find(f =>
    state.frameIdx >= f.frameIndex && state.frameIdx <= (f.endFrameIndex ?? (f.frameIndex + 18))
  );
  const banner = document.getElementById('activeFindingBanner');
  if (activeFinding) {
    banner.style.display = 'block';
    document.getElementById('activeFindingTitle').textContent = \`⚠ \${activeFinding.title} (f\${activeFinding.frameIndex})\`;
    document.getElementById('activeFindingDesc').textContent = activeFinding.detail;
  } else {
    banner.style.display = 'none';
  }

  renderIsoStage();
  renderVideoOverlay();
  renderTimeline();
  renderInspector();
}

function project3D(x, y, z, width, height) {
  // Center phone (440 x 956) around (0, 0, 0)
  const sw = state.capture?.header?.screenWidth || 440;
  const sh = state.capture?.header?.screenHeight || 956;
  const cx = x - sw / 2;
  const cy = y - sh / 2;

  const cosY = Math.cos(state.camYaw), sinY = Math.sin(state.camYaw);
  const cosP = Math.cos(state.camPitch), sinP = Math.sin(state.camPitch);

  // Rotate in XY plane by yaw, then tilt by pitch with Z up
  const rx = cx * cosY - cy * sinY;
  const ry = cx * sinY + cy * cosY;

  const sx = rx * state.camZoom + width / 2 + state.camPanX;
  const sy = (ry * cosP - z * sinP) * state.camZoom + height / 2 + state.camPanY;
  return { x: sx, y: sy };
}

function filteredLayersForFrame(frame) {
  if (state.soloLayer && state.selectedLayerId) {
    return frame.layers.filter(l => l.id === state.selectedLayerId);
  }
  const findings = state.capture?.summary?.findings ?? [];
  const activeIssueLayerIds = new Set();
  for (const f of findings) {
    if (state.frameIdx >= f.frameIndex && state.frameIdx <= (f.endFrameIndex ?? f.frameIndex + 15)) {
      for (const lid of f.layerIDs ?? []) activeIssueLayerIds.add(lid);
    }
  }

  return frame.layers.filter(l => {
    if (state.layerFilter === 'surfaces') return l.isSyntheticSurface;
    if (state.layerFilter === 'glass') return l.isGlass || l.blurRadius > 0.05 || l.isSyntheticSurface;
    if (state.layerFilter === 'moving') {
      const d = getFrameDelta(state.frameIdx, l);
      return d.totalScore > 0.4 || activeIssueLayerIds.has(l.id) || l.id === state.selectedLayerId;
    }
    // In 'all' mode, keep all synthetic surfaces + distinct visual/animated CALayers (up to ~35 clean layers)
    return l.isSyntheticSurface || l.isGlass || l.blurRadius > 0.05 || l.accessibilityID || l.windowLevel > 0 || l.animations?.length > 0;
  });
}

function colorForLayer(layer, delta, isIssue) {
  if (isIssue) return { stroke: '#fb7185', fill: 'rgba(251, 113, 133, 0.18)', tag: 'ISSUE' };
  if (delta.changeKinds.includes('size')) return { stroke: '#c084fc', fill: 'rgba(192, 132, 252, 0.16)', tag: 'SCALE/SIZE Δ' };
  if (delta.changeKinds.includes('pos')) return { stroke: '#38bdf8', fill: 'rgba(56, 189, 248, 0.16)', tag: 'POS Δ' };
  if (delta.changeKinds.includes('op')) return { stroke: '#fbbf24', fill: 'rgba(251, 191, 36, 0.16)', tag: 'OPACITY Δ' };
  if (layer.isGlass || layer.blurRadius > 0.1) return { stroke: '#34d399', fill: 'rgba(52, 211, 153, 0.13)', tag: 'GLASS/BLUR' };
  return { stroke: 'rgba(148, 163, 184, 0.55)', fill: 'rgba(30, 41, 59, 0.28)', tag: layer.group };
}

function renderIsoStage() {
  const dpr = window.devicePixelRatio || 1;
  const rect = isoCanvas.getBoundingClientRect();
  if (isoCanvas.width !== Math.round(rect.width * dpr) || isoCanvas.height !== Math.round(rect.height * dpr)) {
    isoCanvas.width = Math.round(rect.width * dpr);
    isoCanvas.height = Math.round(rect.height * dpr);
  }
  const ctx = isoCtx;
  ctx.save();
  ctx.scale(dpr, dpr);
  const W = rect.width, H = rect.height;
  ctx.clearRect(0, 0, W, H);

  if (!state.capture || !state.capture.frames[state.frameIdx]) {
    ctx.restore();
    return;
  }

  const frame = state.capture.frames[state.frameIdx];
  const sw = state.capture.header?.screenWidth || 440;
  const sh = state.capture.header?.screenHeight || 956;

  // 1. Draw Phone Baseplate at Z = 0
  const baseCorners = [
    project3D(0, 0, 0, W, H),
    project3D(sw, 0, 0, W, H),
    project3D(sw, sh, 0, W, H),
    project3D(0, sh, 0, W, H),
  ];
  ctx.beginPath();
  baseCorners.forEach((p, i) => (i === 0 ? ctx.moveTo(p.x, p.y) : ctx.lineTo(p.x, p.y)));
  ctx.closePath();
  ctx.fillStyle = 'rgba(15, 23, 42, 0.55)';
  ctx.fill();
  ctx.lineWidth = 1.5;
  ctx.strokeStyle = 'rgba(100, 116, 139, 0.45)';
  ctx.stroke();

  // Baseplate grid lines
  ctx.strokeStyle = 'rgba(148, 163, 184, 0.08)';
  ctx.lineWidth = 1;
  for (let gx = 88; gx < sw; gx += 88) {
    const p0 = project3D(gx, 0, 0, W, H), p1 = project3D(gx, sh, 0, W, H);
    ctx.beginPath(); ctx.moveTo(p0.x, p0.y); ctx.lineTo(p1.x, p1.y); ctx.stroke();
  }
  for (let gy = 160; gy < sh; gy += 160) {
    const p0 = project3D(0, gy, 0, W, H), p1 = project3D(sw, gy, 0, W, H);
    ctx.beginPath(); ctx.moveTo(p0.x, p0.y); ctx.lineTo(p1.x, p1.y); ctx.stroke();
  }

  const layers = filteredLayersForFrame(frame);
  state.hitPolys = [];

  // Active issue layer set
  const findings = state.capture.summary?.findings ?? [];
  const activeIssueLayers = new Set();
  for (const f of findings) {
    if (state.frameIdx >= f.frameIndex && state.frameIdx <= (f.endFrameIndex ?? f.frameIndex + 15)) {
      (f.layerIDs ?? []).forEach(id => activeIssueLayers.add(id));
    }
  }

  // 2. Render each layer in Z-order (centered around stack middle so top layers never clip off-canvas)
  const maxTotalZ = 340;
  const stepZ = layers.length > 1 ? Math.min(state.explodeZ, maxTotalZ / (layers.length - 1)) : 0;
  const midIdx = (layers.length - 1) * 0.5;
  const placedBoxes = [];

  layers.forEach((layer, stackIdx) => {
    const zHeight = (stackIdx - midIdx) * stepZ;
    const [lx, ly, lw, lh] = layer.frame;
    const delta = getFrameDelta(state.frameIdx, layer);
    const isSelected = layer.id === state.selectedLayerId;
    const isHovered = layer.id === state.hoveredLayerId;
    const isIssue = activeIssueLayers.has(layer.id);
    const style = colorForLayer(layer, delta, isIssue);

    // 2a. Draw N-frame motion trails / ghosts for selected layer or flying photos or morphing surfaces
    if (state.trailFrames > 0 && (isSelected || layer.id.startsWith('S:photo-flight') || (layer.id === 'S:photo-sheet-glass' && delta.totalScore > 0.5))) {
      const trailPoints = [];
      const half = Math.floor(state.trailFrames / 2);
      for (let offset = -half; offset <= half; offset += 2) {
        if (offset === 0) continue;
        const fIdx = state.frameIdx + offset;
        const tf = state.capture.frames[fIdx];
        if (!tf) continue;
        const tl = tf.layers.find(x => x.id === layer.id);
        if (!tl) continue;
        const [tx, ty, tw, th] = tl.frame;
        const gCorners = [
          project3D(tx, ty, zHeight, W, H),
          project3D(tx + tw, ty, zHeight, W, H),
          project3D(tx + tw, ty + th, zHeight, W, H),
          project3D(tx, ty + th, zHeight, W, H),
        ];
        ctx.beginPath();
        gCorners.forEach((p, i) => (i === 0 ? ctx.moveTo(p.x, p.y) : ctx.lineTo(p.x, p.y)));
        ctx.closePath();
        ctx.strokeStyle = offset < 0 ? 'rgba(56, 189, 248, 0.22)' : 'rgba(192, 132, 252, 0.22)';
        ctx.setLineDash([3, 3]);
        ctx.lineWidth = 1;
        ctx.stroke();
        ctx.setLineDash([]);
        trailPoints.push(project3D(tx + tw / 2, ty + th / 2, zHeight, W, H));
      }
      if (trailPoints.length > 1) {
        ctx.beginPath();
        trailPoints.forEach((p, i) => (i === 0 ? ctx.moveTo(p.x, p.y) : ctx.lineTo(p.x, p.y)));
        ctx.strokeStyle = '#38bdf8';
        ctx.lineWidth = 2;
        ctx.stroke();
      }
    }

    // 2b. Vertical drop pillar from selected/issue layer to baseplate
    if ((isSelected || isHovered) && zHeight > 0) {
      const b0 = project3D(lx, ly + lh, 0, W, H);
      const t0 = project3D(lx, ly + lh, zHeight, W, H);
      ctx.beginPath();
      ctx.moveTo(b0.x, b0.y);
      ctx.lineTo(t0.x, t0.y);
      ctx.strokeStyle = isSelected ? 'rgba(56, 189, 248, 0.5)' : 'rgba(255, 255, 255, 0.25)';
      ctx.setLineDash([2, 3]);
      ctx.lineWidth = 1;
      ctx.stroke();
      ctx.setLineDash([]);
    }

    // 2c. Layer quad at zHeight
    const quad = [
      project3D(lx, ly, zHeight, W, H),
      project3D(lx + lw, ly, zHeight, W, H),
      project3D(lx + lw, ly + lh, zHeight, W, H),
      project3D(lx, ly + lh, zHeight, W, H),
    ];

    ctx.beginPath();
    quad.forEach((p, i) => (i === 0 ? ctx.moveTo(p.x, p.y) : ctx.lineTo(p.x, p.y)));
    ctx.closePath();

    // Modulate fill alpha by effectiveOpacity so fading layers look translucent in 3D,
    // while keeping a dashed border when opacity == 0 so hidden handoff layers remain inspectable!
    ctx.fillStyle = style.fill;
    ctx.globalAlpha = Math.max(0.22, Math.min(1.0, layer.effectiveOpacity * 0.85 + 0.15));
    ctx.fill();
    ctx.globalAlpha = 1.0;

    if (layer.effectiveOpacity < 0.05) {
      ctx.setLineDash([4, 4]);
    }
    ctx.lineWidth = isSelected ? 2.8 : isHovered ? 2.2 : isIssue ? 2.0 : 1.2;
    ctx.strokeStyle = isSelected ? '#ffffff' : style.stroke;
    ctx.stroke();
    ctx.setLineDash([]);

    // 2d. If layer has a distinct maskFrame, draw mask outline in cyan/amber dashed
    if (layer.maskFrame && layer.maskFrame.length === 4) {
      const [mx, my, mw, mh] = layer.maskFrame;
      if (Math.abs(mx - lx) > 1 || Math.abs(my - ly) > 1 || Math.abs(mw - lw) > 1 || Math.abs(mh - lh) > 1) {
        const mQuad = [
          project3D(mx, my, zHeight + 1, W, H),
          project3D(mx + mw, my, zHeight + 1, W, H),
          project3D(mx + mw, my + mh, zHeight + 1, W, H),
          project3D(mx, my + mh, zHeight + 1, W, H),
        ];
        ctx.beginPath();
        mQuad.forEach((p, i) => (i === 0 ? ctx.moveTo(p.x, p.y) : ctx.lineTo(p.x, p.y)));
        ctx.closePath();
        ctx.setLineDash([2, 2]);
        ctx.strokeStyle = 'rgba(251, 191, 36, 0.75)';
        ctx.lineWidth = 1;
        ctx.stroke();
        ctx.setLineDash([]);
      }
    }

    // 2e. Callout label on key surfaces, selected layer, or moving layers (with vertical de-collision)
    if (layer.isSyntheticSurface || isSelected || isHovered || (delta.totalScore > 7.5 && !layer.id.startsWith('L:'))) {
      const anchor = quad[1]; // top-right corner of the 3D card
      const shortLabel = layer.label.length > 42 ? layer.label.slice(0, 40) + '…' : layer.label;
      const labelText = \`\${shortLabel}  [α=\${layer.effectiveOpacity.toFixed(2)}\${layer.blurRadius > 0.1 ? \` · blur=\${layer.blurRadius.toFixed(1)}pt\` : ''}\${Math.abs(layer.scaleX - 1) > 0.01 ? \` · \${layer.scaleX.toFixed(2)}×\` : ''}]\`;
      ctx.font = isSelected ? '600 11px -apple-system, sans-serif' : '500 10px -apple-system, sans-serif';
      const tw = ctx.measureText(labelText).width + 12;
      const lxBox = Math.min(W - tw - 8, Math.max(8, anchor.x + 12));
      let lyBox = Math.min(H - 24, Math.max(54, anchor.y - 9));

      for (let attempt = 0; attempt < 10; attempt++) {
        const hit = placedBoxes.find(b =>
          Math.abs(b.y - lyBox) < 20 &&
          lxBox < b.x + b.w + 6 &&
          lxBox + tw + 6 > b.x
        );
        if (!hit) break;
        lyBox = Math.min(H - 22, hit.y - 21 >= 54 ? hit.y - 21 : hit.y + 21);
      }
      placedBoxes.push({ x: lxBox, y: lyBox, w: tw, h: 18 });

      // Leader line from quad[1] to callout box
      ctx.beginPath();
      ctx.moveTo(anchor.x, anchor.y);
      ctx.lineTo(lxBox, lyBox + 9);
      ctx.strokeStyle = isSelected ? '#38bdf8' : style.stroke;
      ctx.lineWidth = 1;
      ctx.stroke();

      ctx.fillStyle = isSelected ? 'rgba(14, 116, 144, 0.95)' : isIssue ? 'rgba(136, 19, 55, 0.92)' : 'rgba(15, 23, 42, 0.90)';
      ctx.strokeStyle = isSelected ? '#38bdf8' : style.stroke;
      ctx.lineWidth = 1;
      ctx.beginPath();
      ctx.roundRect(lxBox, lyBox, tw, 18, 4);
      ctx.fill();
      ctx.stroke();

      ctx.fillStyle = '#f8fafc';
      ctx.fillText(labelText, lxBox + 6, lyBox + 12.5);
    }

    // 2f. If Before/After diff mode is active, draw the Before capture's corresponding layer quad as a dashed ghost
    if (state.compareCapture?.frames?.length) {
      const cmpFrames = state.compareCapture.frames;
      const ci = Math.min(cmpFrames.length - 1, Math.round((state.frameIdx / Math.max(1, state.capture.frames.length - 1)) * (cmpFrames.length - 1)));
      const beforeLayer = cmpFrames[ci]?.layers?.find(x => x.id === layer.id);
      if (beforeLayer && beforeLayer.frame?.length === 4) {
        const [bx, by, bw, bh] = beforeLayer.frame;
        if (Math.hypot(bx - lx, by - ly) > 0.5 || Math.hypot(bw - lw, bh - lh) > 0.5 || Math.abs(beforeLayer.effectiveOpacity - layer.effectiveOpacity) > 0.05) {
          const bQuad = [
            project3D(bx, by, zHeight - 1, W, H),
            project3D(bx + bw, by, zHeight - 1, W, H),
            project3D(bx + bw, by + bh, zHeight - 1, W, H),
            project3D(bx, by + bh, zHeight - 1, W, H),
          ];
          ctx.beginPath();
          bQuad.forEach((p, i) => (i === 0 ? ctx.moveTo(p.x, p.y) : ctx.lineTo(p.x, p.y)));
          ctx.closePath();
          ctx.setLineDash([5, 3]);
          ctx.strokeStyle = 'rgba(251, 146, 60, 0.85)';
          ctx.lineWidth = isSelected ? 2.0 : 1.2;
          ctx.stroke();
          ctx.setLineDash([]);
        }
      }
    }

    state.hitPolys.push({ id: layer.id, quad });
  });

  ctx.restore();
}

function renderVideoOverlay() {
  const rect = videoOverlay.getBoundingClientRect();
  const dpr = window.devicePixelRatio || 1;
  videoOverlay.width = Math.round(rect.width * dpr);
  videoOverlay.height = Math.round(rect.height * dpr);
  const ctx = voCtx;
  ctx.save();
  ctx.scale(dpr, dpr);
  ctx.clearRect(0, 0, rect.width, rect.height);

  if (!state.capture || !state.capture.frames[state.frameIdx]) {
    ctx.restore();
    return;
  }
  const frame = state.capture.frames[state.frameIdx];
  const sel = frame.layers.find(l => l.id === state.selectedLayerId);
  if (!sel) {
    ctx.restore();
    return;
  }

  const sw = state.capture.header?.screenWidth || 440;
  const sh = state.capture.header?.screenHeight || 956;
  const scale = Math.min(rect.width / sw, rect.height / sh);
  const ox = (rect.width - sw * scale) / 2;
  const oy = (rect.height - sh * scale) / 2;

  const [x, y, w, h] = sel.frame;
  ctx.strokeStyle = '#38bdf8';
  ctx.lineWidth = 2;
  ctx.setLineDash([4, 3]);
  ctx.strokeRect(ox + x * scale, oy + y * scale, w * scale, h * scale);
  ctx.restore();
}

function renderTimeline() {
  const dpr = window.devicePixelRatio || 1;
  const rect = tlCanvas.getBoundingClientRect();
  if (tlCanvas.width !== Math.round(rect.width * dpr) || tlCanvas.height !== Math.round(rect.height * dpr)) {
    tlCanvas.width = Math.round(rect.width * dpr);
    tlCanvas.height = Math.round(rect.height * dpr);
  }
  const ctx = tlCtx;
  ctx.save();
  ctx.scale(dpr, dpr);
  const W = rect.width, H = rect.height;
  ctx.clearRect(0, 0, W, H);

  const frames = state.capture?.frames ?? [];
  if (frames.length < 2) {
    ctx.restore();
    return;
  }

  const padL = 135, padR = 18, padT = 24, padB = 18;
  const plotW = Math.max(10, W - padL - padR);
  const plotH = Math.max(10, H - padT - padB);
  const xForIdx = (i) => padL + (i / (frames.length - 1)) * plotW;

  // 1. Draw step phase bands at top
  let segStart = 0;
  let segLabel = frames[0].activeAction || '';
  const phaseColors = ['rgba(56,189,248,0.12)', 'rgba(192,132,252,0.12)', 'rgba(52,211,153,0.12)', 'rgba(251,191,36,0.12)', 'rgba(251,113,133,0.12)'];
  let colorIdx = 0;
  for (let i = 1; i <= frames.length; i++) {
    const lbl = i < frames.length ? (frames[i].activeAction || '') : '__END__';
    if (lbl !== segLabel) {
      const x0 = xForIdx(segStart);
      const x1 = xForIdx(i - 1);
      ctx.fillStyle = phaseColors[colorIdx % phaseColors.length];
      ctx.fillRect(x0, 2, Math.max(2, x1 - x0), 18);
      ctx.fillStyle = '#cbd5e1';
      ctx.font = '600 10px -apple-system, sans-serif';
      if (x1 - x0 > 48) {
        ctx.fillText(segLabel.slice(0, 28), x0 + 5, 14);
      }
      segStart = i;
      segLabel = lbl;
      colorIdx++;
    }
  }

  // 2. Draw tracks
  if (state.curveMode === 'handoff') {
    // Compare key surfaces directly:
    // Track 1: Bottom Composer Opacity vs Fake Stand-In Composer Opacity vs Plus Menu Opacity
    // Track 2: Bottom Composer Height vs Photo Sheet Height
    // Track 3: Photo Sheet Outgoing Blur vs Content Blur
    // Track 4: Photo Flight #1 & #2 Y-trajectory
    const tracks = [
      {
        label: 'Opacity Handoff',
        series: [
          { name: 'Real Composer', color: '#38bdf8', fn: (f) => f.layers.find(l => l.id === 'S:bottom-composer')?.effectiveOpacity ?? 0 },
          { name: 'Plus Menu', color: '#fbbf24', fn: (f) => f.layers.find(l => l.id === 'S:plus-menu-surface')?.effectiveOpacity ?? 0 },
          { name: 'Sheet Stand-In (Outgoing)', color: '#fb7185', fn: (f) => f.layers.find(l => l.id === 'S:photo-sheet-outgoing')?.effectiveOpacity ?? 0 },
          { name: 'Sheet Grid Content', color: '#34d399', fn: (f) => f.layers.find(l => l.id === 'S:photo-sheet-content')?.effectiveOpacity ?? 0 },
        ],
      },
      {
        label: 'Surface Height (pt)',
        series: [
          { name: 'Real Composer H', color: '#38bdf8', fn: (f) => f.layers.find(l => l.id === 'S:bottom-composer')?.frame?.[3] ?? 56 },
          { name: 'Stand-In H', color: '#fb7185', fn: (f) => f.layers.find(l => l.id === 'S:photo-sheet-outgoing')?.frame?.[3] ?? 0 },
          { name: 'Photo Sheet Glass H', color: '#c084fc', fn: (f) => (f.layers.find(l => l.id === 'S:photo-sheet-glass')?.frame?.[3] ?? 0) * 0.35 },
        ],
      },
      {
        label: 'Blur & Flight Y',
        series: [
          { name: 'Stand-In Blur', color: '#fb7185', fn: (f) => f.layers.find(l => l.id === 'S:photo-sheet-outgoing')?.blurRadius ?? 0 },
          { name: 'Grid Blur', color: '#34d399', fn: (f) => f.layers.find(l => l.id === 'S:photo-sheet-content')?.blurRadius ?? 0 },
          { name: 'Photo Flight #1', color: '#fbbf24', fn: (f) => {
            const fl = f.layers.find(l => l.id === 'S:photo-flight-0');
            return fl ? (956 - fl.frame[1]) / 30 : 0;
          }},
        ],
      },
    ];
    drawMultiTracks(ctx, tracks, frames, padL, padT, plotW, plotH, xForIdx);
  } else {
    const selId = state.selectedLayerId;
    const cmpFrames = state.compareCapture?.frames ?? null;
    const cmpLayerAt = (i) => {
      if (!cmpFrames || !cmpFrames.length) return null;
      const ci = Math.min(cmpFrames.length - 1, Math.round((i / Math.max(1, frames.length - 1)) * (cmpFrames.length - 1)));
      return cmpFrames[ci]?.layers?.find(l => l.id === selId) || null;
    };
    const tracks = [
      {
        label: 'Frame (y, h, w pt)',
        series: [
          { name: 'y', color: '#38bdf8', fn: (f) => f.layers.find(l => l.id === selId)?.frame?.[1] ?? 0 },
          { name: 'height', color: '#c084fc', fn: (f) => f.layers.find(l => l.id === selId)?.frame?.[3] ?? 0 },
          { name: 'width', color: '#60a5fa', fn: (f) => f.layers.find(l => l.id === selId)?.frame?.[2] ?? 0 },
          ...(cmpFrames ? [
            { name: 'before y', color: 'rgba(56,189,248,0.45)', dashed: true, fn: (_f, i) => cmpLayerAt(i)?.frame?.[1] ?? 0 },
            { name: 'before h', color: 'rgba(192,132,252,0.45)', dashed: true, fn: (_f, i) => cmpLayerAt(i)?.frame?.[3] ?? 0 },
          ] : []),
        ],
      },
      {
        label: 'Opacity & Scale',
        series: [
          { name: 'opacity', color: '#fbbf24', fn: (f) => f.layers.find(l => l.id === selId)?.effectiveOpacity ?? 0 },
          { name: 'scaleX', color: '#34d399', fn: (f) => f.layers.find(l => l.id === selId)?.scaleX ?? 1 },
          ...(cmpFrames ? [
            { name: 'before α', color: 'rgba(251,191,36,0.45)', dashed: true, fn: (_f, i) => cmpLayerAt(i)?.effectiveOpacity ?? 0 },
          ] : []),
        ],
      },
      {
        label: 'Blur & Corner (pt)',
        series: [
          { name: 'blur', color: '#fb7185', fn: (f) => f.layers.find(l => l.id === selId)?.blurRadius ?? 0 },
          { name: 'cornerRadius', color: '#60a5fa', fn: (f) => f.layers.find(l => l.id === selId)?.cornerRadius ?? 0 },
          ...(cmpFrames ? [
            { name: 'before blur', color: 'rgba(251,113,133,0.45)', dashed: true, fn: (_f, i) => cmpLayerAt(i)?.blurRadius ?? 0 },
          ] : []),
        ],
      },
    ];
    drawMultiTracks(ctx, tracks, frames, padL, padT, plotW, plotH, xForIdx);
  }

  // 3. Draw Problem Markers
  const findings = state.capture.summary?.findings ?? [];
  for (const f of findings) {
    const fx = xForIdx(f.frameIndex);
    ctx.strokeStyle = 'rgba(251, 113, 133, 0.75)';
    ctx.lineWidth = 1.5;
    ctx.setLineDash([2, 2]);
    ctx.beginPath();
    ctx.moveTo(fx, padT);
    ctx.lineTo(fx, H - padB);
    ctx.stroke();
    ctx.setLineDash([]);

    ctx.fillStyle = '#fb7185';
    ctx.beginPath();
    ctx.arc(fx, padT + 4, 4, 0, Math.PI * 2);
    ctx.fill();
  }

  // 4. Draw Current Playhead
  const px = xForIdx(state.frameIdx);
  ctx.strokeStyle = '#ffffff';
  ctx.lineWidth = 2;
  ctx.beginPath();
  ctx.moveTo(px, 0);
  ctx.lineTo(px, H);
  ctx.stroke();

  ctx.fillStyle = '#38bdf8';
  ctx.beginPath();
  ctx.moveTo(px - 6, 0);
  ctx.lineTo(px + 6, 0);
  ctx.lineTo(px, 9);
  ctx.closePath();
  ctx.fill();

  ctx.restore();
}

function drawMultiTracks(ctx, tracks, frames, padL, padT, plotW, plotH, xForIdx) {
  const rowH = plotH / tracks.length;
  tracks.forEach((track, tIdx) => {
    const top = padT + tIdx * rowH;
    const bottom = top + rowH - 6;
    ctx.strokeStyle = 'rgba(255,255,255,0.06)';
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(padL, bottom);
    ctx.lineTo(padL + plotW, bottom);
    ctx.stroke();

    ctx.fillStyle = '#94a3b8';
    ctx.font = '600 10.5px -apple-system, sans-serif';
    ctx.fillText(track.label, 10, top + 14);

    // Legend sub-labels
    let ly = top + 26;
    track.series.forEach(s => {
      if (s.dashed) return;
      ctx.fillStyle = s.color;
      ctx.font = '500 9.5px -apple-system, sans-serif';
      ctx.fillText('● ' + s.name, 10, ly);
      ly += 11;
    });

    // Compute min/max across track series
    let minV = Infinity, maxV = -Infinity;
    const sampled = track.series.map(s => frames.map((f, idx) => s.fn(f, idx)));
    for (const arr of sampled) {
      for (const v of arr) {
        if (v < minV) minV = v;
        if (v > maxV) maxV = v;
      }
    }
    if (!Number.isFinite(minV) || Math.abs(maxV - minV) < 1e-4) {
      minV = 0; maxV = 1;
    }
    const span = maxV - minV;

    track.series.forEach((s, sIdx) => {
      const vals = sampled[sIdx];
      ctx.strokeStyle = s.color;
      ctx.lineWidth = s.dashed ? 1.2 : 1.6;
      if (s.dashed) ctx.setLineDash([4, 3]);
      ctx.beginPath();
      vals.forEach((v, i) => {
        const x = xForIdx(i);
        const y = bottom - 3 - ((v - minV) / span) * (rowH - 12);
        if (i === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      });
      ctx.stroke();
      if (s.dashed) ctx.setLineDash([]);
    });
  });
}

function renderInspector() {
  const container = document.getElementById('tabBody');
  if (!state.capture || !state.capture.frames[state.frameIdx]) return;
  const frame = state.capture.frames[state.frameIdx];

  // Count moving layers
  const moving = frame.layers
    .map(l => ({ layer: l, delta: getFrameDelta(state.frameIdx, l) }))
    .filter(x => x.delta.totalScore > 0.25 || x.layer.isSyntheticSurface)
    .sort((a, b) => b.delta.totalScore - a.delta.totalScore);
  document.getElementById('movingCount').textContent = String(moving.filter(x => x.delta.totalScore > 0.25).length);

  if (state.activeTab === 'moving') {
    container.innerHTML = moving.map(({ layer, delta }) => {
      const sel = layer.id === state.selectedLayerId ? 'selected' : '';
      const badges = [];
      if (delta.changeKinds.includes('pos')) badges.push(\`<span class="badge pos">Δpos \${Math.hypot(delta.dx, delta.dy).toFixed(1)}pt</span>\`);
      if (delta.changeKinds.includes('size')) badges.push(\`<span class="badge size">Δsize \${Math.hypot(delta.dw, delta.dh).toFixed(1)}pt · \${layer.scaleX.toFixed(2)}×</span>\`);
      if (delta.changeKinds.includes('op')) badges.push(\`<span class="badge op">α \${layer.effectiveOpacity.toFixed(2)} (\${delta.dOp >= 0 ? '+' : ''}\${delta.dOp.toFixed(2)})</span>\`);
      if (layer.blurRadius > 0.05 || delta.changeKinds.includes('blur')) badges.push(\`<span class="badge blur">blur \${layer.blurRadius.toFixed(1)}pt</span>\`);
      if (!badges.length) badges.push(\`<span class="badge">\${layer.group}</span>\`);

      const tunables = (layer.tunableAttribution ?? []).slice(0, 3).map(k => \`<span class="tunable-chip">\${k}</span>\`).join('');
      return \`
        <div class="card \${sel}" data-select-layer="\${layer.id}">
          <div class="card-head">
            <span>\${layer.label}</span>
            <div>\${badges.join(' ')}</div>
          </div>
          <div style="color:var(--muted);font-size:11px;margin-bottom:3px">
            <code>\${layer.viewClass}</code> · Frame: <code>[\${layer.frame.map(n => Math.round(n)).join(', ')}]</code> · α: <code>\${layer.effectiveOpacity.toFixed(2)}</code>
          </div>
          \${layer.sourceLocation ? \`<div style="font-family:'SF Mono',monospace;font-size:10px;color:var(--cyan);margin-bottom:3px">📄 \${layer.sourceLocation}</div>\` : ''}
          \${layer.solverAttribution ? \`<div style="font-size:10.5px;color:#cbd5e1;margin-bottom:3px">Solver: <code>\${layer.solverAttribution}</code></div>\` : ''}
          <div>\${tunables}</div>
        </div>
      \`;
    }).join('');
  } else if (state.activeTab === 'findings') {
    const findings = state.capture.summary?.findings ?? [];
    container.innerHTML = findings.map(f => \`
      <div class="card finding-card" data-jump-frame="\${f.frameIndex}" data-highlight-layer="\${(f.layerIDs ?? [])[0] || ''}">
        <div class="card-head">
          <span style="color:#fda4af">\${f.title}</span>
          <span class="badge err">\${f.kind || 'issue'} · f\${f.frameIndex}\${f.endFrameIndex ? '–' + f.endFrameIndex : ''}</span>
        </div>
        <div style="color:#e2e8f0;font-size:11.2px;line-height:1.42;margin-bottom:6px">\${f.detail}</div>
        \${f.codeLocation ? \`<div style="font-family:'SF Mono',monospace;font-size:10px;color:var(--cyan)">📄 \${f.codeLocation}</div>\` : ''}
      </div>
    \`).join('');
  } else if (state.activeTab === 'diff') {
    if (!state.diffReport) {
      container.innerHTML = '<div style="color:var(--muted);line-height:1.5">Choose a <b>Before</b> capture in the top bar (or pass <code>?compare=&lt;id&gt;</code>) to compare two builds or branches side by side.</div>';
      return;
    }
    const d = state.diffReport;
    const resolvedHtml = (d.resolved ?? []).map(p => \`
      <div class="card" style="border-left:3px solid var(--emerald)">
        <div class="card-head"><span style="color:var(--emerald)">✅ Resolved: \${p.title}</span><span class="badge">before f\${p.frameIndex}</span></div>
        <div style="color:var(--muted);font-size:11px">\${p.detail}</div>
        \${p.sourceLocation ? \`<div style="font-family:'SF Mono',monospace;font-size:10px;color:var(--cyan);margin-top:4px">📄 \${p.sourceLocation}</div>\` : ''}
      </div>
    \`).join('');
    const regressedHtml = (d.regressed ?? []).map(p => \`
      <div class="card finding-card" data-jump-frame="\${p.frameIndex}" data-highlight-layer="\${p.layers?.[0]?.id || ''}">
        <div class="card-head"><span style="color:var(--coral)">❌ New/Regressed: \${p.title}</span><span class="badge err">after f\${p.frameIndex}</span></div>
        <div style="color:#e2e8f0;font-size:11px">\${p.detail}</div>
        \${p.sourceLocation ? \`<div style="font-family:'SF Mono',monospace;font-size:10px;color:var(--cyan);margin-top:4px">📄 \${p.sourceLocation}</div>\` : ''}
      </div>
    \`).join('');
    const trajRows = Object.entries(d.layerTrajectoryDiffs || {}).map(([lid, td]) => \`
      <div class="card" data-select-layer="\${lid}">
        <div class="card-head"><span><code>\${lid}</code></span><span class="badge pos">Δpos \${td.maxPosDiffPt}pt</span></div>
        <div style="color:var(--muted);font-size:10.5px">max Δsize: <code>\${td.maxSizeDiffPt}pt</code> · max Δα: <code>\${td.maxOpacityDiff}</code> · max Δblur: <code>\${td.maxBlurDiffPt}pt</code></div>
      </div>
    \`).join('');
    container.innerHTML = \`
      <div class="card">
        <div class="card-head"><span>Before vs After Summary</span><span class="badge">\${d.deltaSummary.problemsDelta >= 0 ? '+' : ''}\${d.deltaSummary.problemsDelta} issues</span></div>
        <div style="color:var(--muted);font-size:11px">
          Before: <code>\${d.before.captureID}</code> (\${d.before.problemsCount} issues)<br/>
          After: <code>\${d.after.captureID}</code> (\${d.after.problemsCount} issues)<br/>
          Resolved: <b style="color:var(--emerald)">\${d.deltaSummary.resolvedCount}</b> · Regressed: <b style="color:var(--coral)">\${d.deltaSummary.regressedCount}</b> · Persistent: <b>\${d.deltaSummary.persistentCount}</b>
        </div>
      </div>
      \${resolvedHtml}
      \${regressedHtml}
      <div style="font-weight:700;font-size:10.5px;color:var(--muted);margin-top:4px">SURFACE TRAJECTORY DELTAS</div>
      \${trajRows}
    \`;
  } else {
    const sel = frame.layers.find(l => l.id === state.selectedLayerId) || frame.layers[0];
    if (!sel) {
      container.innerHTML = '<div style="color:var(--muted)">Click a layer to inspect its properties & ancestor lineage.</div>';
      return;
    }
    const delta = getFrameDelta(state.frameIdx, sel);
    const crumbs = (sel.lineage ?? []).map(c => \`<span class="crumb">\${c}</span>\`).join(' › ');
    const tunables = (sel.tunableAttribution ?? []).map(k => \`<span class="tunable-chip">\${k}</span>\`).join('');
    const anims = (sel.animations ?? []).map(a => \`<div><code>\${a.key}</code> (\${a.kind}, \${a.duration}s\${a.stiffness ? \`, k=\${a.stiffness}, d=\${a.damping}\` : ''})</div>\`).join('') || 'Driven by SwiftUI Animatable / DisplayLink solver';

    container.innerHTML = \`
      <div class="card selected">
        <div class="card-head">
          <span>\${sel.label}</span>
          <span class="badge pos">\${sel.id}</span>
        </div>
        <div class="kv-grid">
          <div class="kv-k">Source File</div><div class="kv-v" style="color:var(--cyan);font-weight:600">\${sel.sourceLocation || '—'}</div>
          <div class="kv-k">Group</div><div class="kv-v">\${sel.group}</div>
          <div class="kv-k">View / Layer</div><div class="kv-v">\${sel.viewClass} / \${sel.layerClass}</div>
          <div class="kv-k">SwiftUI Host</div><div class="kv-v">\${sel.swiftUIName || '—'}</div>
          <div class="kv-k">Access. ID</div><div class="kv-v">\${sel.accessibilityID || '—'}</div>
          <div class="kv-k">Window Frame</div><div class="kv-v">x=\${sel.frame[0]}, y=\${sel.frame[1]}, w=\${sel.frame[2]}, h=\${sel.frame[3]}</div>
          <div class="kv-k">Frame Delta</div><div class="kv-v">Δx=\${delta.dx.toFixed(1)}, Δy=\${delta.dy.toFixed(1)}, Δw=\${delta.dw.toFixed(1)}, Δh=\${delta.dh.toFixed(1)}</div>
          <div class="kv-k">Opacity</div><div class="kv-v">local=\${sel.opacity.toFixed(3)} · effective=\${sel.effectiveOpacity.toFixed(3)}</div>
          <div class="kv-k">Transform</div><div class="kv-v">scale=(\${sel.scaleX.toFixed(3)}, \${sel.scaleY.toFixed(3)}) · tx=\${sel.tx} ty=\${sel.ty}</div>
          <div class="kv-k">Corner / Mask</div><div class="kv-v">r=\${sel.cornerRadius}pt · clips=\${sel.clipsToBounds} · mask=\${sel.maskFrame ? JSON.stringify(sel.maskFrame) : 'none'}</div>
          <div class="kv-k">Glass / Blur</div><div class="kv-v">blur=\${sel.blurRadius}pt · glass=\${sel.glassMaterial || (sel.isGlass ? 'yes' : 'no')}</div>
          <div class="kv-k">Solver</div><div class="kv-v">\${sel.solverAttribution || '—'}</div>
          <div class="kv-k">CAAnimations</div><div class="kv-v">\${anims}</div>
        </div>
        <div style="margin-top:8px;font-weight:600;color:var(--muted);font-size:10.5px">TUNABLE SPRINGS & KEYS</div>
        <div style="margin-top:4px">\${tunables || '<span style="color:var(--muted)">—</span>'}</div>
        <div style="margin-top:8px;font-weight:600;color:var(--muted);font-size:10.5px">ANCESTOR LINEAGE (ROOT → LAYER)</div>
        <div class="lineage-chain">\${crumbs}</div>
      </div>
    \`;
  }

  // Bind click handlers
  container.querySelectorAll('[data-select-layer]').forEach(el => {
    el.addEventListener('click', () => {
      state.selectedLayerId = el.getAttribute('data-select-layer');
      syncUrlParams();
      renderIsoStage();
      renderVideoOverlay();
      renderTimeline();
      renderInspector();
    });
  });
  container.querySelectorAll('[data-jump-frame]').forEach(el => {
    el.addEventListener('click', () => {
      const fIdx = Number(el.getAttribute('data-jump-frame'));
      const hl = el.getAttribute('data-highlight-layer');
      if (hl) state.selectedLayerId = hl;
      setFrame(fIdx);
      syncUrlParams();
    });
  });
}

// Point-in-polygon hit test for clicking 3D isometric layer cards
function pointInQuad(px, py, quad) {
  let inside = false;
  for (let i = 0, j = quad.length - 1; i < quad.length; j = i++) {
    const xi = quad[i].x, yi = quad[i].y;
    const xj = quad[j].x, yj = quad[j].y;
    const intersect = ((yi > py) !== (yj > py)) && (px < ((xj - xi) * (py - yi)) / (yj - yi + 1e-7) + xi);
    if (intersect) inside = !inside;
  }
  return inside;
}

// 3D Orbit / Click interaction
let draggingIso = false, dragMoved = false, lastMouseX = 0, lastMouseY = 0;
isoCanvas.addEventListener('mousedown', (e) => {
  draggingIso = true;
  dragMoved = false;
  lastMouseX = e.clientX;
  lastMouseY = e.clientY;
});
window.addEventListener('mousemove', (e) => {
  if (draggingIso) {
    const dx = e.clientX - lastMouseX;
    const dy = e.clientY - lastMouseY;
    if (Math.hypot(dx, dy) > 3) dragMoved = true;
    lastMouseX = e.clientX;
    lastMouseY = e.clientY;
    if (e.shiftKey) {
      state.camPanX += dx;
      state.camPanY += dy;
    } else {
      state.camYaw += dx * 0.008;
      state.camPitch = Math.max(0, Math.min(1.48, state.camPitch - dy * 0.008));
    }
    renderIsoStage();
    return;
  }
  const rect = isoCanvas.getBoundingClientRect();
  const mx = e.clientX - rect.left, my = e.clientY - rect.top;
  if (mx >= 0 && my >= 0 && mx <= rect.width && my <= rect.height) {
    let hit = null;
    for (let i = state.hitPolys.length - 1; i >= 0; i--) {
      if (pointInQuad(mx, my, state.hitPolys[i].quad)) {
        hit = state.hitPolys[i].id;
        break;
      }
    }
    if (hit !== state.hoveredLayerId) {
      state.hoveredLayerId = hit;
      renderIsoStage();
    }
  }
});
window.addEventListener('mouseup', (e) => {
  if (draggingIso && !dragMoved && state.hoveredLayerId) {
    state.selectedLayerId = state.hoveredLayerId;
    state.activeTab = 'inspector';
    document.querySelectorAll('.tab-btn').forEach(b => b.classList.toggle('active', b.getAttribute('data-tab') === 'inspector'));
    syncUrlParams();
    renderIsoStage();
    renderVideoOverlay();
    renderTimeline();
    renderInspector();
  }
  draggingIso = false;
});
isoCanvas.addEventListener('wheel', (e) => {
  e.preventDefault();
  const factor = e.deltaY < 0 ? 1.08 : 0.92;
  state.camZoom = Math.max(0.28, Math.min(2.2, state.camZoom * factor));
  renderIsoStage();
}, { passive: false });

// Timeline scrubbing
let scrubbingTimeline = false;
function scrubFromMouse(e) {
  if (!state.capture || !state.capture.frames.length) return;
  const rect = tlCanvas.getBoundingClientRect();
  const padL = 135, padR = 18;
  const plotW = Math.max(10, rect.width - padL - padR);
  const t = Math.max(0, Math.min(1, (e.clientX - rect.left - padL) / plotW));
  setFrame(Math.round(t * (state.capture.frames.length - 1)));
}
tlCanvas.addEventListener('mousedown', (e) => {
  scrubbingTimeline = true;
  state.playing = false;
  document.getElementById('playBtn').textContent = '▶ Play';
  scrubFromMouse(e);
});
window.addEventListener('mousemove', (e) => {
  if (scrubbingTimeline) scrubFromMouse(e);
});
window.addEventListener('mouseup', () => {
  if (scrubbingTimeline) {
    scrubbingTimeline = false;
    syncUrlParams();
  }
});

// Controls
document.getElementById('captureSelect').addEventListener('change', (e) => {
  loadCaptureById(e.target.value).then(() => {
    if (state.compareCapture?.id) loadCompareCaptureById(state.compareCapture.id);
    else syncUrlParams();
  });
});
document.getElementById('compareSelect').addEventListener('change', (e) => {
  loadCompareCaptureById(e.target.value);
  if (e.target.value) {
    state.activeTab = 'diff';
    document.querySelectorAll('.tab-btn').forEach(b => b.classList.toggle('active', b.getAttribute('data-tab') === 'diff'));
    renderInspector();
  }
});
document.getElementById('soloBtn').addEventListener('click', () => {
  state.soloLayer = !state.soloLayer;
  document.getElementById('soloBtn').classList.toggle('active', state.soloLayer);
  syncUrlParams();
  renderIsoStage();
});
document.getElementById('shareBtn').addEventListener('click', () => {
  syncUrlParams();
  navigator.clipboard?.writeText(window.location.href);
  const btn = document.getElementById('shareBtn');
  const prev = btn.textContent;
  btn.textContent = '✓ Copied URL';
  setTimeout(() => { btn.textContent = prev; }, 1400);
});

document.getElementById('viewIsoBtn').addEventListener('click', () => {
  state.camPitch = 0.92; state.camYaw = -0.62; state.explodeZ = 26;
  document.getElementById('explodeSlider').value = '26';
  document.getElementById('explodeVal').textContent = '26pt';
  setActiveViewBtn('viewIsoBtn');
  renderIsoStage();
});
document.getElementById('viewSideBtn').addEventListener('click', () => {
  state.camPitch = 1.40; state.camYaw = -1.48; state.explodeZ = 34;
  document.getElementById('explodeSlider').value = '34';
  document.getElementById('explodeVal').textContent = '34pt';
  setActiveViewBtn('viewSideBtn');
  renderIsoStage();
});
document.getElementById('viewFlatBtn').addEventListener('click', () => {
  state.camPitch = 0; state.camYaw = 0; state.explodeZ = 0;
  document.getElementById('explodeSlider').value = '0';
  document.getElementById('explodeVal').textContent = '0pt';
  setActiveViewBtn('viewFlatBtn');
  renderIsoStage();
});
function setActiveViewBtn(id) {
  ['viewIsoBtn', 'viewSideBtn', 'viewFlatBtn'].forEach(b => document.getElementById(b).classList.toggle('active', b === id));
}

document.getElementById('explodeSlider').addEventListener('input', (e) => {
  state.explodeZ = Number(e.target.value);
  document.getElementById('explodeVal').textContent = state.explodeZ + 'pt';
  renderIsoStage();
});
document.getElementById('trailSlider').addEventListener('input', (e) => {
  state.trailFrames = Number(e.target.value);
  document.getElementById('trailVal').textContent = state.trailFrames + 'f';
  renderIsoStage();
});
document.getElementById('layerFilterSelect').addEventListener('change', (e) => {
  state.layerFilter = e.target.value;
  renderIsoStage();
});
document.getElementById('curveModeSelect').addEventListener('change', (e) => {
  state.curveMode = e.target.value;
  syncUrlParams();
  renderTimeline();
});
document.querySelectorAll('.tab-btn').forEach(btn => {
  btn.addEventListener('click', () => {
    document.querySelectorAll('.tab-btn').forEach(b => b.classList.remove('active'));
    btn.classList.add('active');
    state.activeTab = btn.getAttribute('data-tab');
    renderInspector();
  });
});

document.getElementById('playBtn').addEventListener('click', () => {
  state.playing = !state.playing;
  document.getElementById('playBtn').textContent = state.playing ? '⏸ Pause' : '▶ Play';
  state.lastPlayTick = performance.now();
  if (!state.playing) syncUrlParams();
});
document.getElementById('prevFrameBtn').addEventListener('click', () => { setFrame(state.frameIdx - 1); syncUrlParams(); });
document.getElementById('nextFrameBtn').addEventListener('click', () => { setFrame(state.frameIdx + 1); syncUrlParams(); });
document.getElementById('playSpeedSelect').addEventListener('change', (e) => {
  state.playSpeed = Number(e.target.value);
});
document.getElementById('prevIssueBtn').addEventListener('click', () => jumpIssue(-1));
document.getElementById('nextIssueBtn').addEventListener('click', () => jumpIssue(1));

function jumpIssue(dir) {
  const findings = (state.capture?.summary?.findings ?? []).slice().sort((a, b) => a.frameIndex - b.frameIndex);
  if (!findings.length) return;
  if (dir > 0) {
    const next = findings.find(f => f.frameIndex > state.frameIdx) || findings[0];
    if (next.layerIDs?.[0]) state.selectedLayerId = next.layerIDs[0];
    setFrame(next.frameIndex);
  } else {
    const prev = [...findings].reverse().find(f => f.frameIndex < state.frameIdx) || findings[findings.length - 1];
    if (prev.layerIDs?.[0]) state.selectedLayerId = prev.layerIDs[0];
    setFrame(prev.frameIndex);
  }
  syncUrlParams();
}

document.querySelectorAll('[data-jump-phase]').forEach(btn => {
  btn.addEventListener('click', () => {
    const prefix = btn.getAttribute('data-jump-phase');
    const frames = state.capture?.frames ?? [];
    const found = frames.find(f => (f.activeAction || '').startsWith(prefix));
    if (found) {
      setFrame(found.index);
      syncUrlParams();
    }
  });
});

window.addEventListener('keydown', (e) => {
  if (e.target.tagName === 'INPUT' || e.target.tagName === 'SELECT') return;
  if (e.key === 'ArrowRight') { e.preventDefault(); setFrame(state.frameIdx + (e.shiftKey ? 10 : 1)); syncUrlParams(); }
  else if (e.key === 'ArrowLeft') { e.preventDefault(); setFrame(state.frameIdx - (e.shiftKey ? 10 : 1)); syncUrlParams(); }
  else if (e.key === ' ') { e.preventDefault(); document.getElementById('playBtn').click(); }
  else if (e.key === 's' || e.key === 'S') { e.preventDefault(); document.getElementById('soloBtn').click(); }
  else if (e.key === ']') { e.preventDefault(); jumpIssue(1); }
  else if (e.key === '[') { e.preventDefault(); jumpIssue(-1); }
});

function animationLoop(now) {
  if (state.playing && state.capture?.frames?.length) {
    const dt = now - state.lastPlayTick;
    const stepMs = 16.6 / state.playSpeed;
    if (dt >= stepMs) {
      state.lastPlayTick = now;
      const next = (state.frameIdx + 1) % state.capture.frames.length;
      setFrame(next);
    }
  }
  requestAnimationFrame(animationLoop);
}

window.addEventListener('resize', () => {
  renderIsoStage();
  renderVideoOverlay();
  renderTimeline();
});

initViewerFromUrl().then(() => requestAnimationFrame(animationLoop));
</script>
</body>
</html>
`

// Entrypoint
const { positional, flags } = parseArgs(process.argv.slice(2))
const cmd = positional[0] || 'serve'
if (cmd === 'capture') {
  await runCaptureCommand(positional.slice(1), flags)
} else if (cmd === 'import') {
  runImportCommand(positional.slice(1), flags)
} else if (cmd === 'report') {
  runReportCommand(positional.slice(1), flags)
} else if (cmd === 'diff') {
  runDiffCommand(positional.slice(1), flags)
} else if (cmd === 'list') {
  const list = listCaptures()
  if (flags.json) console.log(JSON.stringify(list, null, 2))
  else {
    for (const c of list) {
      console.log(`${c.id}  action=${c.action}  scale=${c.scale}×  frames=${c.totalFrames}  findings=${c.findingsCount}  avg=${c.avgCaptureCostMs}ms/f  (${c.createdAt})`)
    }
  }
} else if (cmd === 'serve') {
  const port = Number(flags.port ?? DEFAULT_VIEWER_PORT)
  serveViewer(port)
} else {
  console.error(`Unknown subcommand: ${cmd}. Use "capture [action]", "import <jsonl>", "report [id]", "diff <before> <after>", "list", or "serve [--port 4895]".`)
  process.exit(1)
}

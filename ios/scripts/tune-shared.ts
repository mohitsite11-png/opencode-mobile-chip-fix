// Shared by the tune server and tune.ts: the wire's types, where the server keeps its
// state, and the Swift a tuned value bakes into.
import { homedir } from 'node:os'
import { join } from 'node:path'

export type Value = number | boolean | string
export type Descriptor = {
  key: string
  label: string
  kind: 'number' | 'bool' | 'choice'
  swiftType: string
  default: Value
  min?: number
  max?: number
  step?: number
  choices?: string[]
  group: string
}

export const stateDir = process.env.TUNE_STATE_DIR ?? join(homedir(), '.cache', 'opencode-tune')

// A Swift literal for a value of this tunable.
export function literal(d: Descriptor, v: Value): string {
  if (typeof v === 'boolean') return String(v)
  if (typeof v === 'string') return `.${v}`
  if (d.swiftType === 'Int') return String(Math.round(v))
  return decimal(v)
}

// The tuned values as Swift declarations, like the panel's Copy as Swift.
export function swift(schema: Descriptor[], values: Record<string, Value>, group?: string): string {
  const byKey = new Map(schema.map((d) => [d.key, d]))
  const done = new Set<string>()
  const lines: string[] = []
  for (const d of schema) {
    if (!(d.key in values) || done.has(d.key) || (group && d.group !== group)) continue
    const base = d.key.replace(/\.(duration|bounce)$/, '')
    const duration = byKey.get(`${base}.duration`)
    const bounce = byKey.get(`${base}.bounce`)
    if (base !== d.key && duration && bounce) {
      done.add(duration.key).add(bounce.key)
      const label = duration.label.replace(/ duration$/, '')
      const dv = values[duration.key] ?? duration.default
      const bv = values[bounce.key] ?? bounce.default
      lines.push(
        `TunableSpring(${JSON.stringify(base)}, ${JSON.stringify(label)}, duration: ${literal(duration, dv)}, bounce: ${literal(bounce, bv)})` +
          `  // was duration: ${literal(duration, duration.default)}, bounce: ${literal(bounce, bounce.default)}`,
      )
      continue
    }
    done.add(d.key)
    let call = `Tunable<${d.swiftType}>(${JSON.stringify(d.key)}, ${JSON.stringify(d.label)}, default: ${literal(d, values[d.key])}`
    if (d.min !== undefined && d.max !== undefined) call += `, in: ${decimal(d.min)}...${decimal(d.max)}`
    if (d.step !== undefined) call += `, step: ${decimal(d.step)}`
    lines.push(`${call})  // was ${literal(d, d.default)}`)
  }
  return lines.join('\n')
}

export function decimal(n: number): string {
  return String(Math.round(n * 10000) / 10000)
}

const groupTitle = (segment: string) => segment.replace(/([a-z])([A-Z])/g, '$1 $2').replace(/^./, (c) => c.toUpperCase())

export function valueText(d: Descriptor, v: Value): string {
  if (typeof v === 'boolean' || typeof v === 'string') return String(v)
  if (d.swiftType === 'Int') return String(Math.round(v))
  return decimal(v)
}

// The tuned values as a compact human+agent-readable block, like Copy Values on the phone.
export function valuesText(schema: Descriptor[], values: Record<string, Value>, group?: string, app = '?'): string {
  const lines: string[] = []
  const groups: string[] = []
  for (const d of schema) {
    if (!(d.key in values) || (group && d.group !== group)) continue
    if (!groups.includes(d.group)) groups.push(d.group)
    lines.push(`${d.key} = ${valueText(d, values[d.key])}`)
  }
  if (lines.length === 0) return ''
  const title = (group ? [group] : groups).map(groupTitle).join(', ')
  return [`# Tuning · ${title} (${app})`, ...lines].join('\n')
}


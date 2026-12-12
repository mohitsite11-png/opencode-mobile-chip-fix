#!/usr/bin/env bun
// Dial in the phone's tunables and drive its playgrounds from the terminal, through a running tune server
// (bun scripts/tune-server.ts, or nexus run opencode-ios-tune -- bun scripts/tune-server.ts).
//   bun scripts/tune.ts status                        the server, connected phones, and the links
//   bun scripts/tune.ts list [group|prefix]           every tunable: value (* changed), default, range
//   bun scripts/tune.ts get <key>
//   bun scripts/tune.ts set <key> <value> [<key> <value>…]   a number, true/false, a choice, or default
//   bun scripts/tune.ts nudge <key> <delta>           e.g. nudge drawer.edge.fade -4
//   bun scripts/tune.ts randomize <group>             roll random values for every tunable in <group>
//   bun scripts/tune.ts undo <group>                  undo the last dice roll in <group>
//   bun scripts/tune.ts reset <key> | --group <group> | --all
//   bun scripts/tune.ts sweep <key> <from> <to> [--steps 5] [--every 1.5]   step through values to compare
//   bun scripts/tune.ts values [group]                the changed values as a compact key = value block
//   bun scripts/tune.ts swift [group]                 the changed values as Swift declarations
//   bun scripts/tune.ts bake [--dry-run]              write them into the declarations' default: literals
//   bun scripts/tune.ts link [--simulator] [--qr]     the phone's opencode://tune link (--qr draws it here)
//   bun scripts/tune.ts panel show|hide               open or close the panel on the phone
//   bun scripts/tune.ts playground transcript|session-list|composer|off   open or close a playground on the phone
//   bun scripts/tune.ts preset <set> <n> | <pg-preset>   apply tunable preset n (1 is first) or playground preset
//   bun scripts/tune.ts state <state> [value]         jump to a composer/voice/dictation/panel state or drawer/env toggle
//   bun scripts/tune.ts replay <action> [--preset p]  trigger a playground replay (stream, title, promote, tools, send, disclosures, jump, new, permission, question, call, floatingCall, floatIdle, floatListening, floatAgent, floatBoth, floatTool, floatRequest, floatLive, floatExpand, dictation, picker, level)
//   bun scripts/tune.ts speed <0.25|0.5|1|2>          set playground event playback speed
//   bun scripts/tune.ts slowmo <1|0.5|0.25|0.1>       set real animation slow-motion time scale
//   bun scripts/tune.ts controls mac|phone            hide phone controls for clean screen recordings (mac) or restore (phone)
//   bun scripts/tune.ts jumps [--clear] [--json]      list or clear live Motion Watch jump detections
//   bun scripts/tune.ts report [--feature OC-303] [--note "…"] [--video <path>]   send jump report to the Problems board
//   bun scripts/tune.ts hide <group> | --show <group> settle a group out of the panel, or bring it back
//   bun scripts/tune.ts screen                        what's on the phone's screen, and its groups
//   bun scripts/tune.ts watch                         print changes as they happen
// TUNE_URL overrides the server address (default: the one the server saved in ~/.cache/opencode-tune).
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { type Descriptor, type Value, literal, stateDir, swift } from './tune-shared'

type Phone = {
  device: string
  app: string
  schema: Descriptor[]
  values: Record<string, Value>
  context?: { id: string; groups: string[] }
  hidden?: string[]
  presets?: { key: string; label: string; presets: { name: string }[] }[]
  playgroundStatus?: any
  jumps?: any[]
}
type State = { code: string; links: { phone?: string; simulator?: string }; phones: Phone[] }

const root = join(dirname(new URL(import.meta.url).pathname), '..')
const [command, ...rest] = Bun.argv.slice(2)
const flag = (name: string) => {
  const i = rest.indexOf(`--${name}`)
  return i >= 0 ? rest[i + 1] : undefined
}
const has = (name: string) => rest.includes(`--${name}`)
const valued = new Set(['--group', '--steps', '--every', '--preset', '--feature', '--note', '--video'])
const positional = rest.filter((a, i) => !a.startsWith('--') && !valued.has(rest[i - 1]))
const fail = (message: string): never => {
  console.error(message)
  process.exit(1)
}

function base(): string {
  if (process.env.TUNE_URL) return process.env.TUNE_URL.replace(/\/$/, '')
  const file = join(stateDir, 'server.json')
  if (!existsSync(file)) fail('No tune server. Start one: nexus run opencode-ios-tune -- bun scripts/tune-server.ts')
  const saved = JSON.parse(readFileSync(file, 'utf8'))
  return `http://127.0.0.1:${saved.loopbackPort}`
}

async function api<T>(path: string, body?: unknown): Promise<T> {
  let response: Response
  try {
    response = await fetch(base() + path, body === undefined ? {} : { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) })
  } catch {
    return fail('The tune server isn’t running. Start it: nexus run opencode-ios-tune -- bun scripts/tune-server.ts')
  }
  const text = await response.text()
  if (!response.ok) fail(JSON.parse(text || '{}').error ?? `${response.status} ${text}`)
  return (path.startsWith('/api/swift') || path.startsWith('/api/values') ? text : JSON.parse(text)) as T
}

async function phone(): Promise<Phone> {
  const state = await api<State>('/api/state')
  return state.phones[0] ?? fail('No phone connected. On the phone: Developer Mode › Tuning Panel, then open the link (bun scripts/tune.ts link --qr).')
}

const show = (d: Descriptor, v: Value) => (typeof v === 'number' && d.swiftType !== 'Int' ? String(Math.round(v * 1000) / 1000) : String(v))
const range = (d: Descriptor) => (d.kind === 'number' && d.min !== undefined ? `${d.min}…${d.max}` : d.kind === 'choice' ? d.choices!.join('|') : d.kind)

function printResults(results: { key: string; value: Value | null; stored: (Value | null)[] }[]) {
  for (const r of results) {
    const stored = r.stored.length ? r.stored.map((s) => (s === null ? 'default' : String(s))).join(', ') : String(r.value)
    console.log(`${r.key} = ${stored}`)
  }
}

const sleep = (seconds: number) => new Promise((resolve) => setTimeout(resolve, seconds * 1000))

const TRANSCRIPT_PRESETS = new Set(['allRows', 'streaming', 'markdown', 'tools', 'errors', 'draft'])
const DRAWER_PRESETS = new Set(['richMix', 'busyFleet', 'dense', 'minimal', 'empty', 'offline'])
const DRAWER_TOGGLES = new Set(['shortcuts', 'sections', 'longTitles', 'includesMuted', 'showsDeletionError'])
const ENV_KEYS = new Set(['appearance', 'textSize', 'reduceMotion'])

switch (command) {
  case 'status': {
    const state = await api<State>('/api/state')
    console.log(`Server ${base()}  code ${state.code}`)
    if (state.links.phone) console.log(`Phone link: ${state.links.phone}`)
    if (state.links.simulator) console.log(`Simulator link: ${state.links.simulator}`)
    if (state.phones.length === 0) console.log('No phone connected')
    for (const p of state.phones) {
      const pg = p.playgroundStatus?.active ? ` · pg:${p.playgroundStatus.active}` : ''
      const slow = p.playgroundStatus?.timeScale && p.playgroundStatus.timeScale !== 1 ? ` · slowmo:${p.playgroundStatus.timeScale}×` : ''
      const jumps = p.jumps?.length ? ` · ${p.jumps.length} jumps` : ''
      console.log(`${p.device} · ${p.app} · ${p.schema.length} tunables · ${Object.keys(p.values).length} changed${pg}${slow}${jumps}`)
    }
    break
  }
  case 'list': {
    const p = await phone()
    const filter = positional[0]
    const rows = p.schema.filter((d) => !filter || d.key === filter || d.key.startsWith(filter.endsWith('.') ? filter : filter + '.'))
    const width = Math.max(...rows.map((d) => d.key.length), 10)
    for (const d of rows) {
      const changed = d.key in p.values
      const value = changed ? p.values[d.key] : d.default
      console.log(`${changed ? '*' : ' '} ${d.key.padEnd(width)}  ${show(d, value).padStart(7)}  default ${show(d, d.default)}  ${range(d)}  ${d.label}`)
    }
    if (rows.length === 0) console.log(filter ? `Nothing matches ${filter}` : 'No tunables registered yet: open the screen that uses them')
    break
  }
  case 'get': {
    const key = positional[0] ?? fail('Usage: tune.ts get <key>')
    const p = await phone()
    const d = p.schema.find((x) => x.key === key) ?? fail(`No tunable ${key}`)
    console.log(show(d, key in p.values ? p.values[key] : d.default))
    break
  }
  case 'set': {
    if (positional.length < 2 || positional.length % 2) fail('Usage: tune.ts set <key> <value> [<key> <value>…]')
    const values: Record<string, string> = {}
    for (let i = 0; i < positional.length; i += 2) values[positional[i]] = positional[i + 1]
    const { results } = await api<{ results: any[] }>('/api/set', { values })
    printResults(results)
    break
  }
  case 'nudge': {
    const [key, delta] = positional
    if (!key || delta === undefined || !Number.isFinite(Number(delta))) fail('Usage: tune.ts nudge <key> <delta>')
    const p = await phone()
    const d = p.schema.find((x) => x.key === key) ?? fail(`No tunable ${key}`)
    if (d.kind !== 'number') fail(`${key} isn’t a number`)
    const current = (key in p.values ? p.values[key] : d.default) as number
    const { results } = await api<{ results: any[] }>('/api/set', { key, value: current + Number(delta) })
    printResults(results)
    break
  }
  case 'reset': {
    if (has('all')) await api('/api/reset', {})
    else if (flag('group')) await api('/api/reset', { group: flag('group') })
    else if (positional[0]) printResults((await api<{ results: any[] }>('/api/reset', { key: positional[0] })).results)
    else fail('Usage: tune.ts reset <key> | --group <group> | --all')
    if (!positional[0]) console.log('Reset')
    break
  }
  case 'randomize': {
    const group = positional[0] ?? fail('Usage: tune.ts randomize <group>')
    await api('/api/randomize', { group })
    console.log(`Randomized ${group}`)
    break
  }
  case 'undo': {
    const group = positional[0] ?? fail('Usage: tune.ts undo <group>')
    await api('/api/undo', { group })
    console.log(`Undid roll on ${group}`)
    break
  }
  case 'sweep': {
    const [key, from, to] = positional
    const steps = Number(flag('steps') ?? 5)
    const every = Number(flag('every') ?? 1.5)
    if (!key || !Number.isFinite(Number(from)) || !Number.isFinite(Number(to)) || steps < 2) fail('Usage: tune.ts sweep <key> <from> <to> [--steps 5] [--every 1.5]')
    for (let i = 0; i < steps; i++) {
      const value = Number(from) + ((Number(to) - Number(from)) * i) / (steps - 1)
      printResults((await api<{ results: any[] }>('/api/set', { key, value })).results)
      if (i < steps - 1) await sleep(every)
    }
    break
  }
  case 'values': {
    const text = await api<string>(`/api/values${positional[0] ? `?group=${encodeURIComponent(positional[0])}` : ''}`)
    console.log(text || 'Nothing changed')
    break
  }
  case 'swift': {
    const text = await api<string>(`/api/swift${positional[0] ? `?group=${encodeURIComponent(positional[0])}` : ''}`)
    console.log(text || 'Nothing changed')
    break
  }
  case 'bake': {
    const p = await phone()
    const byKey = new Map(p.schema.map((d) => [d.key, d]))
    const glob = new Bun.Glob('OpenCode/**/*.swift')
    let changed = 0
    for await (const path of glob.scan({ cwd: root })) {
      const file = join(root, path)
      const before = readFileSync(file, 'utf8')
      let after = before
      for (const [key, value] of Object.entries(p.values)) {
        const d = byKey.get(key)
        if (!d) continue
        const quoted = JSON.stringify(key).replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
        const label = `"(?:[^"\\\\]|\\\\.)*"`
        after = after.replace(new RegExp(`(Tunable(?:<[^>]+>)?\\(${quoted},\\s*${label},\\s*default:\\s*)([^,)]+)`), `$1${literal(d, value)}`)
        const spring = key.match(/^(.*)\.(duration|bounce)$/)
        if (spring) {
          const springQuoted = JSON.stringify(spring[1]).replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
          after = after.replace(
            new RegExp(`(TunableSpring\\(${springQuoted},\\s*${label},(?:\\s*duration:\\s*[^,)]+,)?\\s*${spring[2]}:\\s*)([^,)]+)`),
            `$1${literal(d, value)}`,
          )
        }
      }
      if (after !== before) {
        changed++
        console.log(`${has('dry-run') ? 'Would update' : 'Updated'} ${relative(root, file)}`)
        if (!has('dry-run')) writeFileSync(file, after)
      }
    }
    if (changed === 0) console.log(Object.keys(p.values).length ? 'No declarations matched the changed keys' : 'Nothing changed')
    else console.log(await api<string>('/api/swift'))
    break
  }
  case 'link': {
    const state = await api<State>('/api/state')
    const link = has('simulator') ? state.links.simulator : state.links.phone ?? state.links.simulator
    if (!link) fail('The server has no link')
    console.log(link)
    if (has('qr')) {
      const qr = Bun.spawnSync(['qrencode', '-t', 'ansiutf8', link!], { stderr: 'inherit' })
      if (qr.success) console.log(qr.stdout.toString())
      else console.error('brew install qrencode to draw it here')
    }
    break
  }
  case 'panel': {
    await api('/api/panel', { shown: positional[0] !== 'hide' })
    break
  }
  case 'playground': {
    const raw = positional[0] ?? fail('Usage: tune.ts playground transcript|session-list|composer|off')
    const playground = raw === 'off' || raw === 'none' || raw === 'close' ? null : raw === 'session-list' || raw === 'drawer' ? 'sessionList' : raw
    await api('/api/playground', { playground })
    console.log(playground ? `Opened ${playground} playground` : 'Closed playground')
    break
  }
  case 'preset':
  case 'pg-preset': {
    const [first, second] = positional
    if (!first) fail('Usage: tune.ts preset <set> <n> | <playground-preset>')
    if (second && Number.isFinite(Number(second))) {
      await api('/api/preset', { key: first, index: Number(second) - 1 })
      console.log(`Applied ${first} ${second}`)
    } else if (first === 'transcript' && second) {
      await api('/api/playground', { action: 'transcriptPreset', value: second })
      console.log(`Transcript preset: ${second}`)
    } else if ((first === 'drawer' || first === 'session-list' || first === 'sessionList') && second) {
      await api('/api/playground', { action: 'drawerPreset', value: second })
      console.log(`Session List preset: ${second}`)
    } else if (TRANSCRIPT_PRESETS.has(first)) {
      await api('/api/playground', { action: 'transcriptPreset', value: first })
      console.log(`Transcript preset: ${first}`)
    } else if (DRAWER_PRESETS.has(first)) {
      await api('/api/playground', { action: 'drawerPreset', value: first })
      console.log(`Session List preset: ${first}`)
    } else {
      fail(`Unknown preset "${first}". Transcript: ${[...TRANSCRIPT_PRESETS].join(', ')}; Session List: ${[...DRAWER_PRESETS].join(', ')}`)
    }
    break
  }
  case 'state': {
    const [name, val] = positional
    if (!name) fail('Usage: tune.ts state <composerState|drawerToggle|envKey> [value]')
    if (DRAWER_TOGGLES.has(name)) {
      const boolVal = val === 'true' || val === 'on' || val === '1' ? true : val === 'false' || val === 'off' || val === '0' ? false : undefined
      await api('/api/playground', { action: 'drawerToggle', key: name, value: val, flag: boolVal })
      console.log(`Drawer toggle ${name} = ${val ?? 'toggled'}`)
    } else if (ENV_KEYS.has(name)) {
      const boolVal = val === 'true' || val === 'on' || val === '1' ? true : val === 'false' || val === 'off' || val === '0' ? false : undefined
      await api('/api/playground', { action: 'environment', key: name, value: val, flag: boolVal })
      console.log(`Environment ${name} = ${val ?? 'toggled'}`)
    } else {
      await api('/api/playground', { action: 'composerState', value: name })
      console.log(`Composer state: ${name}`)
    }
    break
  }
  case 'replay': {
    const action = positional[0] ?? fail('Usage: tune.ts replay <stream|title|promote|tools|send|disclosures|jump|new|permission|question|call|floatingCall|floatIdle|floatAgent|floatBoth|floatTool|floatRequest|floatExpand|dictation|picker|level> [--preset <p>]')
    const preset = flag('preset')
    await api('/api/playground', { action: 'replay', value: action, key: preset })
    console.log(`Replaying ${action}${preset ? ` (from preset ${preset})` : ''}`)
    break
  }
  case 'speed': {
    const speed = Number(positional[0])
    if (!Number.isFinite(speed) || speed <= 0) fail('Usage: tune.ts speed <0.25|0.5|1|2>')
    await api('/api/playground', { action: 'eventSpeed', number: speed })
    console.log(`Event playback speed: ${speed}×`)
    break
  }
  case 'slowmo': {
    const scale = Number(positional[0] ?? 1)
    if (!Number.isFinite(scale) || scale <= 0) fail('Usage: tune.ts slowmo <1|0.5|0.25|0.1>')
    await api('/api/slowmo', { scale })
    console.log(`Slow-motion time scale: ${scale}×`)
    break
  }
  case 'controls': {
    const target = (positional[0] ?? 'mac').toLowerCase()
    const onMac = target === 'mac' || target === 'clean' || target === 'hide' || target === 'true'
    await api('/api/playground', { action: 'controlsOnMac', flag: onMac })
    console.log(onMac ? 'Controls on Mac (phone screen clean)' : 'Controls shown on phone')
    break
  }
  case 'jumps': {
    if (has('clear')) {
      await api('/api/jumps/clear', {})
      console.log('Cleared jumps')
      break
    }
    const data = await api<{ jumps: any[]; playgroundStatus: any }>('/api/jumps')
    if (has('json')) {
      console.log(JSON.stringify(data, null, 2))
      break
    }
    console.log(`Jumps: ${data.jumps.length} (${data.playgroundStatus?.frameCount ?? 0} frames sampled)`)
    for (const j of data.jumps) {
      const mag = typeof j.magnitudePt === 'number' ? ` · ${j.magnitudePt.toFixed(1)} pt` : ''
      const kinds = j.rowKinds?.length ? j.rowKinds.join(',') : 'transcript'
      const rows = j.rows?.length ? j.rows.join(',') : '—'
      const motions = j.runningMotions?.length ? ` [${j.runningMotions.join('+')}]` : ''
      const replay = j.replayContext ? ` (replay: ${j.replayContext.action} @ ${j.replayContext.preset})` : ''
      console.log(`  f${j.frame}  ${j.kind}${mag}${motions}  (${kinds}: ${rows}) — ${j.detail}${replay}`)
    }
    break
  }
  case 'report': {
    const res = await api<any>('/api/report', {
      feature: flag('feature') ?? 'OC-303',
      note: flag('note'),
      videoPath: flag('video'),
    })
    console.log(`Report ${res.reportId} saved to ${res.tracePath} (${res.jumpCount} jumps, ${res.videoJumps?.length ?? 0} video flags)`)
    if (res.boardPosted) console.log(`Posted to ${res.feature} (routed to @${res.routedTo})`)
    else if (res.boardError) console.log(`Board post skipped/failed: ${res.boardError}`)
    break
  }
  case 'hide': {
    const group = flag('show') ?? positional[0]
    if (!group) fail('Usage: tune.ts hide <group> | --show <group>')
    await api('/api/hide', { group, hidden: !flag('show') })
    console.log(flag('show') ? `Showing ${group}` : `Hid ${group}`)
    break
  }
  case 'screen': {
    const p = (await api<State>('/api/state')).phones[0]
    if (!p) fail('No phone connected')
    console.log(`${p.context?.id ?? '?'}: ${(p.context?.groups ?? []).join(', ')}`)
    if (p.playgroundStatus?.active) {
      console.log(`playground: ${p.playgroundStatus.active} · slowmo: ${p.playgroundStatus.timeScale ?? 1}× · speed: ${p.playgroundStatus.eventSpeed ?? 1}× · controlsOnMac: ${!!p.playgroundStatus.controlsOnMac}`)
    }
    if (p.hidden?.length) console.log(`hidden: ${p.hidden.join(', ')}`)
    for (const set of p.presets ?? []) console.log(`${set.key}: ${set.presets.map((x, i) => `${i + 1} ${x.name}`).join(' · ')}`)
    break
  }
  case 'watch': {
    const ws = new WebSocket(base().replace(/^http/, 'ws') + '/ui')
    let last: Record<string, Value> = {}
    let lastJumpCount = 0
    ws.onmessage = (event) => {
      const message = JSON.parse(String(event.data))
      if (message.type !== 'state') return
      const p: Phone | undefined = message.state.phones[0]
      const values = p?.values ?? {}
      for (const key of new Set([...Object.keys(last), ...Object.keys(values)])) {
        if (last[key] !== values[key]) console.log(`${new Date().toLocaleTimeString()}  ${key} = ${values[key] ?? 'default'}`)
      }
      last = { ...values }
      const jumps = p?.jumps ?? []
      if (jumps.length > lastJumpCount) {
        for (const j of jumps.slice(lastJumpCount)) {
          const mag = typeof j.magnitudePt === 'number' ? ` ${j.magnitudePt.toFixed(1)} pt` : ''
          console.log(`${new Date().toLocaleTimeString()}  [JUMP] f${j.frame} ${j.kind}${mag} (${(j.rows ?? []).join(',')}) — ${j.detail}`)
        }
      }
      lastJumpCount = jumps.length
    }
    ws.onclose = () => fail('The tune server closed')
    await new Promise(() => {})
    break
  }
  default:
    console.log(readFileSync(new URL(import.meta.url), 'utf8').split('\n').filter((l) => l.startsWith('//')).map((l) => l.slice(3)).join('\n'))
}

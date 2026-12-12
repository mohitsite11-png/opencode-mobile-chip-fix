import { afterEach, expect, test } from 'bun:test'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createTuneServer, formatJumpReportMarkdown, type MotionCapture, type MotionJump, type Phone } from './tune-server'
import { mapPhone } from './tune-page/mapping'

const servers: { stop: () => void }[] = []
const tempDirs: string[] = []

test('knobs cards retain independent same-name presets and context/hidden-group filtering', () => {
  const phone: Phone = {
    id: 'fixture', device: 'Fixture phone', app: 'Fixture build', connectedAt: '', values: {}, hidden: [], canUndo: [],
    context: { id: 'session', groups: ['transcript'] }, playgroundStatus: {}, jumps: [],
    schema: ['drawer', 'transcript'].map(group => ({
      key: `${group}.spacing.gap`, group, label: 'Gap', kind: 'number', swiftType: 'Double', default: 16, min: 4, max: 40, step: 2,
    })),
    presets: ['drawer', 'transcript'].map(group => ({
      key: `${group}.spacing`, group, label: 'Spacing', keys: [`${group}.spacing.gap`], presets: [{ name: 'Today', values: {} }],
    })),
  }
  const context = mapPhone(phone, false)
  expect(context.descriptors.map(d => d.key)).toEqual(['transcript.spacing.gap'])
  const all = mapPhone(phone, true)
  expect(new Set(all.descriptors.map(d => d.group)).size).toBe(2)
  for (const d of all.descriptors) {
    expect(all.setFor.get(d.group!)).toBe(d.key.replace('.gap', ''))
    expect(d).toMatchObject({ default: 16, min: 4, max: 40, step: 2 })
  }
  phone.hidden = ['drawer']
  expect(mapPhone(phone, true).descriptors.map(d => d.key)).toEqual(['transcript.spacing.gap'])
})

test('the knobs browser bundle shares the page authorization boundary', async () => {
  const srv = createTuneServer({ port: 0, code: 'TEST99', noTailnet: true, noLan: true })
  servers.push(srv)
  const base = `http://127.0.0.1:${srv.loopback.port}`
  const page = await (await fetch(base)).text()
  expect(page).toContain('createTuneUI')
  expect(page).not.toContain('function renderPlaygroundCard')
  const asset = await fetch(`${base}/tune-page.js`)
  expect(asset.status).toBe(200)
  expect(asset.headers.get('content-type')).toContain('text/javascript')
  expect((await asset.text()).length).toBeGreaterThan(1000)
  expect((await fetch(`${base}/tune-page.js`, { headers: { origin: 'https://example.com' } })).status).toBe(401)
})

test('card families supersede legacy layouts, flat controls merge, and global feels use advertised values', () => {
  const phone: Phone = {
    id: 'fixture', device: 'Fixture phone', app: 'Fixture build', connectedAt: '', values: {}, hidden: [], canUndo: [],
    context: { id: 'session', groups: ['composer'] }, playgroundStatus: {}, jumps: [],
    schema: ['composer.size.height', 'composer.spacing.gap', 'numbers.duration', 'numbers.blur'].map(key => ({
      key, group: key.split('.')[0]!, label: key, kind: 'number', swiftType: 'Double', default: 16, min: 4, max: 40, step: 2,
    })),
    presets: [
      { key: 'composer.layout', group: 'composer', label: 'Layout', keys: ['composer.size.height', 'composer.spacing.gap'], presets: [{ name: 'Today', values: {} }] },
      { key: 'composer.spacing.presets', group: 'composer', label: 'Spacing', keys: ['composer.spacing.gap'], presets: [{ name: 'Native', values: {} }, { name: 'Tight', values: { 'composer.spacing.gap': 8 } }, { name: 'Airy', values: { 'composer.spacing.gap': 24 } }] },
    ],
  }
  const m = mapPhone(phone, true)
  expect(m.setFor.has('composer.layout')).toBe(false)
  expect(m.descriptors.filter(d => d.key.startsWith('numbers.')).map(d => d.group)).toEqual(['numbers', 'numbers'])
  expect(m.groupLabels['composer.spacing.presets']).toBe('Spacing')
  expect(m.groupLabels.numbers).toBe('Numbers')
  expect(m.presets.Compact).toEqual({ 'composer.spacing.gap': 8 })
  expect(m.presets.Showcase).toEqual({ 'composer.spacing.gap': 24 })
  expect(m.presets.Calm).toEqual({})
  expect(m.descriptors.find(d => d.key === 'composer.size.height')?.default).toBe(16)
  expect(mapPhone(phone, false).descriptors.map(d => d.key)).toEqual(['composer.size.height', 'composer.spacing.gap'])
})

afterEach(() => {
  for (const s of servers.splice(0)) {
    try {
      s.stop()
    } catch {}
  }
  for (const d of tempDirs.splice(0)) {
    rmSync(d, { recursive: true, force: true })
  }
  delete process.env.TUNE_BOARD_URL
  delete process.env.TUNE_BOARD_TOKEN
})

async function connectMockPhone(port: number, code: string, capabilities: string[] = []) {
  const received: any[] = []
  const ws = new WebSocket(`ws://127.0.0.1:${port}/phone`)
  await new Promise<void>((resolve, reject) => {
    ws.onopen = () => {
      ws.send(
        JSON.stringify({
          type: 'hello',
          code,
          capabilities,
          device: 'iPhone 17 Pro Max',
          app: '0.2.0 (336) · ad924a6',
          schema: [
            {
              key: 'transcript.follow.arrivalOmega',
              label: 'Arrival ω',
              group: 'transcript',
              kind: 'number',
              swiftType: 'Double',
              default: 18,
              min: 6,
              max: 40,
              step: 0.5,
            },
          ],
          values: { 'transcript.follow.arrivalOmega': 22 },
          context: { id: 'transcript-playground', groups: ['transcript', 'session', 'composer'] },
          hidden: [],
          canUndo: [],
          presets: [],
          playgroundStatus: {
            active: 'transcript',
            controlsOnMac: false,
            timeScale: 1.0,
            eventSpeed: 1.0,
            transcriptPreset: 'allRows',
            frameCount: 120,
            jumpCount: 0,
          },
          jumps: [],
        }),
      )
    }
    ws.onmessage = (event) => {
      const msg = JSON.parse(String(event.data))
      received.push(msg)
      if (msg.type === 'welcome') resolve()
    }
    ws.onerror = reject
  })
  return { ws, received }
}

test('preset batches use one command and echo, preserving old phones and CLI reads', async () => {
  const srv = createTuneServer({ port: 0, code: 'TEST99', noTailnet: true, noLan: true })
  servers.push(srv)
  const port = srv.loopback.port
  const phone = await connectMockPhone(port, 'TEST99', ['setValues'])
  const old = await connectMockPhone(port, 'TEST99')
  const ui = new WebSocket(`ws://127.0.0.1:${port}/ui`)
  const key = 'transcript.follow.arrivalOmega'
  const received = new Promise<void>((resolve, reject) => {
    const timer = setTimeout(() => reject(Error('Batch echo timed out')), 2000)
    phone.ws.onmessage = event => {
      const command = JSON.parse(String(event.data))
      phone.received.push(command)
      expect(command).toEqual({ type: 'setValues', values: { [key]: null } })
      phone.ws.send(JSON.stringify({ type: 'values', values: command.values }))
    }
    ui.onopen = () => ui.send(JSON.stringify({ type: 'setValues', values: { [key]: null } }))
    ui.onmessage = event => {
      const state = JSON.parse(String(event.data)).state
      if (state?.phones[0] && !(key in state.phones[0].values)) { clearTimeout(timer); resolve() }
    }
  })
  try {
    await received
    expect(phone.received.filter(m => m.type === 'setValues')).toHaveLength(1)
    expect(old.received.filter(m => m.type === 'set')).toEqual([{ type: 'set', key, value: null }])
    const state = await (await fetch(`http://127.0.0.1:${port}/api/state`)).json()
    expect(state.phones[0].values).toEqual({})
  } finally { ui.close(); phone.ws.close(); old.ws.close() }
})

test('tune server relays playground commands, slow-mo scales, live jumps, and packages Send Report to the board', async () => {
  const srv = createTuneServer({ port: 0, code: 'TEST99', noTailnet: true, noLan: true })
  servers.push(srv)
  const port = srv.loopback.port
  const baseUrl = `http://127.0.0.1:${port}`

  const phone = await connectMockPhone(port, 'TEST99')

  // 1. Set slow motion via /api/slowmo
  const slowRes = await fetch(`${baseUrl}/api/slowmo`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ scale: 0.25 }),
  })
  expect(slowRes.status).toBe(200)
  await Bun.sleep(30)
  expect(phone.received.some((m) => m.type === 'slowmo' && m.scale === 0.25)).toBe(true)

  // 2. Drive playground preset, replay, and Controls on Mac via /api/playground
  await fetch(`${baseUrl}/api/playground`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ action: 'transcriptPreset', value: 'streaming' }),
  })
  await fetch(`${baseUrl}/api/playground`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ action: 'controlsOnMac', flag: true }),
  })
  await fetch(`${baseUrl}/api/playground`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ action: 'replay', value: 'promote', key: 'streaming' }),
  })
  await Bun.sleep(30)

  const cmds = phone.received.filter((m) => m.type === 'playgroundCommand').map((m) => m.command)
  expect(cmds).toContainEqual({ action: 'transcriptPreset', value: 'streaming' })
  expect(cmds).toContainEqual({ action: 'controlsOnMac', flag: true })
  expect(cmds).toContainEqual({ action: 'replay', value: 'promote', key: 'streaming' })

  // 3. Phone streams a MotionWatch jump event with 2s frame trace (no message text)
  const sampleJump: MotionJump = {
    id: 'jump-1',
    kind: 'snap',
    rowKinds: ['user', 'working'],
    rows: ['msg_pg_stream_steer_1', 'working'],
    detail: '2 rows moved up to 18.4 pt in one frame during promotion',
    frame: 142,
    magnitudePt: 18.4,
    runningMotions: ['promotion'],
    replayContext: {
      playground: 'transcript',
      preset: 'streaming',
      action: 'promote',
      timeScale: 0.25,
    },
    frames: [
      { f: 141, w: 1000, o: 240, r: [['msg_pg_stream_steer_1', 420, 56, 1, 'user', 0]] },
      { f: 142, w: 1016, o: 240, r: [['msg_pg_stream_steer_1', 401.6, 56, 1, 'user', 0]] },
    ],
  }
  phone.ws.send(JSON.stringify({ type: 'jumps', jumps: [sampleJump] }))
  await Bun.sleep(30)

  const jumpsRes = await (await fetch(`${baseUrl}/api/jumps`)).json()
  expect(jumpsRes.jumps).toHaveLength(1)
  expect(jumpsRes.jumps[0].magnitudePt).toBe(18.4)
  expect(jumpsRes.jumps[0].replayContext.action).toBe('promote')

  // 4. Mock board server to verify Send Report posts comment routed to grizzlefoot
  const boardCalls: any[] = []
  const mockBoard = Bun.serve({
    hostname: '127.0.0.1',
    port: 0,
    async fetch(req) {
      const url = new URL(req.url)
      if (url.pathname === '/mcp') {
        const body = await req.json()
        boardCalls.push(body)
        return Response.json({ jsonrpc: '2.0', id: 1, result: { content: [{ text: 'Posted comment' }] } })
      }
      return new Response('Not found', { status: 404 })
    },
  })
  servers.push({ stop: () => mockBoard.stop(true) })
  process.env.TUNE_BOARD_URL = `http://127.0.0.1:${mockBoard.port}`
  process.env.TUNE_BOARD_TOKEN = 'mock-secret-token'

  const reportRes = await (
    await fetch(`${baseUrl}/api/report`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        jumpIds: ['jump-1'],
        note: 'Steer promotion snapped on frame 142',
        feature: 'OC-303',
      }),
    })
  ).json()

  expect(reportRes.ok).toBe(true)
  expect(reportRes.boardPosted).toBe(true)
  expect(reportRes.feature).toBe('OC-303')
  expect(reportRes.routedTo).toBe('grizzlefoot')
  expect(boardCalls).toHaveLength(1)
  const callArgs = boardCalls[0].params.arguments
  expect(callArgs.feature).toBe('OC-303')
  expect(callArgs.to).toBe('grizzlefoot')
  expect(callArgs.text).toContain('Steer promotion snapped on frame 142')
  expect(callArgs.text).toContain('`f142`')
  expect(callArgs.text).toContain('`18.4 pt`')
  expect(callArgs.text).toContain('transcript.follow.arrivalOmega = 22')
  // Token must never leak into report markdown or state
  expect(callArgs.text).not.toContain('mock-secret-token')

  phone.ws.close()
})

test('formatJumpReportMarkdown includes video analysis table when find-jumps flags exist', () => {
  const md = formatJumpReportMarkdown({
    reportId: 'rpt_test',
    device: 'iPhone 17 Pro',
    appBuild: '0.2.0 (336)',
    playgroundStatus: { active: 'sessionList', timeScale: 0.5, drawer: { preset: 'busyFleet' } },
    jumps: [],
    videoJumps: [
      {
        rank: 1,
        timestamp_str: '00:01.42',
        prev_frame: 84,
        frame: 85,
        severity: 'high',
        kind: 'pop-in',
        score: 61.2,
        bbox_px: [20, 140, 380, 52],
        detail: 'pop-in over 14.2% area',
      },
    ],
    valuesSnippet: '# Tuning · Drawer\ndrawer.card.omega = 28.5',
    note: 'Check drawer row pop-in',
  })
  expect(md).toContain('Video Analysis (`find-jumps.py` Top 1)')
  expect(md).toContain('`00:01.42`')
  expect(md).toContain('`f84->f85`')
  expect(md).toContain('drawer.card.omega = 28.5')
})

test('scenarios, captures, click annotations, and frame-synced compare work end-to-end', async () => {
  const capturesDir = mkdtempSync(join(tmpdir(), 'tune-captures-'))
  tempDirs.push(capturesDir)
  const srv = createTuneServer({ port: 0, code: 'SCEN99', noTailnet: true, noLan: true, capturesDir, boardConfig: null })
  servers.push(srv)
  const port = srv.loopback.port
  const baseUrl = `http://127.0.0.1:${port}`

  // 1. List deterministic scenarios from scripts/scenarios/*.json
  const scenRes = await (await fetch(`${baseUrl}/api/scenarios`)).json()
  expect(scenRes.scenarios.length).toBeGreaterThanOrEqual(8)
  expect(scenRes.scenarios.some((s: any) => s.id === 'steer-promote' && s.seed === 1002)).toBe(true)

  const phone = await connectMockPhone(port, 'SCEN99')

  // 2. Run scenario with wait: true; phone responds with capture
  const runPromise = fetch(`${baseUrl}/api/scenarios/run`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ id: 'steer-promote', slowmo: 0.25, wait: true }),
  }).then((r) => r.json())

  await Bun.sleep(40)
  const runCmd = phone.received.find((m) => m.type === 'playgroundCommand' && m.command?.action === 'runScenario')
  expect(runCmd).toBeDefined()
  expect(runCmd.command.scenario.id).toBe('steer-promote')
  expect(runCmd.command.scenario.timeScale).toBe(0.25)

  const beforeCapture: MotionCapture = {
    id: 'cap_steer_before',
    scenarioID: 'steer-promote',
    title: 'Steer Enqueue & Promotion Past Working',
    playground: 'transcript',
    seed: 1002,
    appBuild: '0.2.0 (335) · base',
    device: 'iPhone 17 Pro Max',
    timeScale: 0.25,
    values: {},
    frames: [
      {
        f: 1,
        w: 1000,
        o: 100,
        vh: 956,
        vw: 440,
        vx: 0,
        r: [
          ['msg_1', 200, 60, 1, 'user', 0],
          ['msg_steer_1', 340, 52, 1, 'user', 0],
        ],
        bx: [['session-header', 'header', 0, 0, 440, 80, 1]],
      },
      {
        f: 2,
        w: 1064,
        o: 100,
        vh: 956,
        vw: 440,
        vx: 0,
        r: [
          ['msg_1', 200, 60, 1, 'user', 0],
          ['msg_steer_1', 280, 52, 1, 'user', 0],
        ],
        bx: [['session-header', 'header', 0, 0, 440, 80, 1]],
      },
    ],
    jumps: [
      {
        id: 'j_before',
        kind: 'snap',
        rowKinds: ['user'],
        rows: ['msg_steer_1'],
        detail: '1 row moved 60.0 pt in one frame',
        frame: 2,
        magnitudePt: 60.0,
        runningMotions: ['promotion'],
      },
    ],
  }
  phone.ws.send(JSON.stringify({ type: 'capture', capture: beforeCapture }))

  const runResult = await runPromise
  expect(runResult.ok).toBe(true)
  expect(runResult.capture.id).toBe('cap_steer_before')

  // 3. Annotate frame 2 by clicking on region (x=40, y=275, w=200, h=40) -> resolves `msg_steer_1`
  const annRes = await (
    await fetch(`${baseUrl}/api/captures/cap_steer_before/annotations`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        frame: 2,
        rect: { x: 40, y: 275, w: 200, h: 40 },
        note: 'this jumps here when promoting',
      }),
    })
  ).json()
  expect(annRes.ok).toBe(true)
  expect(annRes.annotations).toHaveLength(1)
  expect(annRes.annotations[0].elements).toContain('msg_steer_1')
  expect(annRes.annotations[0].note).toBe('this jumps here when promoting')

  // 4. Save an "after" capture where the jump is fixed and compare them
  const afterCapture: MotionCapture = {
    ...beforeCapture,
    id: 'cap_steer_after',
    appBuild: '0.2.0 (336) · fix',
    frames: [
      beforeCapture.frames[0],
      {
        f: 2,
        w: 1064,
        o: 100,
        vh: 956,
        vw: 440,
        vx: 0,
        r: [
          ['msg_1', 200, 60, 1, 'user', 0],
          ['msg_steer_1', 332, 52, 1, 'user', 1],
        ],
        bx: [['session-header', 'header', 0, 0, 440, 80, 1]],
      },
    ],
    jumps: [],
  }
  await fetch(`${baseUrl}/api/captures`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(afterCapture),
  })

  const cmpRes = await (await fetch(`${baseUrl}/api/compare?before=cap_steer_before&after=cap_steer_after`)).json()
  expect(cmpRes.ok).toBe(true)
  expect(cmpRes.comparison.beforeJumpCount).toBe(1)
  expect(cmpRes.comparison.afterJumpCount).toBe(0)
  expect(cmpRes.comparison.deltaJumps).toBe(-1)
  expect(cmpRes.comparison.fixedJumps).toHaveLength(1)
  expect(cmpRes.comparison.maxDeltaY).toBe(52.0)
  expect(cmpRes.comparison.divergentElementIds).toContain('msg_steer_1')

  // 5. Send Report for cap_steer_before includes the annotation table
  const reportRes = await (
    await fetch(`${baseUrl}/api/report`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        captureId: 'cap_steer_before',
        note: 'Annotated frame 2 jump',
      }),
    })
  ).json()
  expect(reportRes.ok).toBe(true)
  expect(reportRes.boardPosted).toBe(false)
  expect(reportRes.annotationCount).toBe(1)
  expect(reportRes.jumpCount).toBe(1)
  expect(reportRes.markdown).toContain('Frame Annotations (1)')
  expect(reportRes.markdown).toContain('this jumps here when promoting')
  expect(reportRes.markdown).toContain('msg_steer_1')

  // 6. Rejects non-video paths in /api/report and sanitizes traversal capture IDs
  const badVideoRes = await fetch(`${baseUrl}/api/report`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ videoPath: '/etc/passwd' }),
  })
  expect(badVideoRes.status).toBe(400)

  const traversalRes = await (
    await fetch(`${baseUrl}/api/captures`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ ...afterCapture, id: '../traversal_attempt' }),
    })
  ).json()
  expect(traversalRes.ok).toBe(true)
  expect(traversalRes.capture.id).toBe('.._traversal_attempt')

  phone.ws.close()
})

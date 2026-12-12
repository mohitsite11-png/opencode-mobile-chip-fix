// Run via hivemind run --kind browser. BENCH_URL points at an isolated tuning server.
import { createRequire } from 'node:module'
import { mkdirSync } from 'node:fs'
import { mapPhone } from './tune-page/mapping'
const { chromium } = createRequire(`${process.cwd()}/.lab-output/browser/package.json`)('playwright')
const base = process.env.BENCH_URL!
const out = process.env.BENCH_OUT ?? '.lab-output/tune-perf'
mkdirSync(out, { recursive: true })
const seed = await (await fetch(new URL('/api/state' + new URL(base).search, base))).json()
if (!seed.phones.length) throw new Error('Pair the isolated native peer first')
await Bun.write(`${out}/seed.json`, JSON.stringify(seed, null, 2))
const browser = await chromium.launch({ headless: true })
const results: any[] = []
const settlementFailures: string[] = []
try {
  for (const mode of ['no-peer', 'native']) {
    const page = await browser.newPage({ viewport: { width: 1440, height: 900 } })
    const errors: string[] = []
    page.on('pageerror', (error: Error) => errors.push(String(error)))
    const cdp = await page.context().newCDPSession(page)
    await cdp.send('Performance.enable')
    await page.addInitScript(() => {
      const stats = (window as any).bench = { messages: 0, swift: 0, sent: 0, messageMs: 0, commands: [] as unknown[] }
      const send0 = WebSocket.prototype.send
      WebSocket.prototype.send = function(...args) { stats.sent++; stats.commands.push(JSON.parse(String(args[0]))); return send0.apply(this, args) }
      const fetch0 = window.fetch
      window.fetch = (...args) => { if (String(args[0]).includes('/api/swift')) stats.swift++; return fetch0(...args) }
      const property = Object.getOwnPropertyDescriptor(WebSocket.prototype, 'onmessage')!
      Object.defineProperty(WebSocket.prototype, 'onmessage', { ...property, set(fn) {
        property.set!.call(this, fn && function(this: WebSocket, event: MessageEvent) {
          const start = performance.now(); stats.messages++
          try { return fn.call(this, event) } finally { stats.messageMs += performance.now() - start }
        })
      } })
    })
    let frozenSocket: any
    const frozenState = structuredClone(seed)
    frozenState.phones[0].values = {}
    if (mode === 'no-peer') await page.routeWebSocket('**/ui*', (ws: any) => {
      frozenSocket = ws
      ws.send(JSON.stringify({ type: 'state', state: frozenState }))
    })
    await page.goto(base)
    const card = page.locator('[data-group="transcript.arrivals.presets"]').first()
    await card.waitFor()
    await page.waitForTimeout(1200)
    await cdp.send('Tracing.start', { categories: 'toplevel,devtools.timeline,v8,blink.user_timing,disabled-by-default-v8.cpu_profiler', transferMode: 'ReturnAsStream' })
    const metric = async () => Object.fromEntries((await cdp.send('Performance.getMetrics')).metrics.map((m: any) => [m.name, m.value]))
    for (let round = 0; round < 9; round++) {
      for (const name of ['Native', 'Lively', 'Compact', 'Card Snappy']) {
        const before = await metric()
        await page.evaluate(() => { const s=(window as any).bench; s.messages=0;s.swift=0;s.sent=0;s.messageMs=0;s.commands=[] })
        await cdp.send('Runtime.evaluate', { expression: `performance.mark(${JSON.stringify(`${mode}-${round}-${name}`)})` })
        const target = name === 'Card Snappy' ? card.getByRole('radio', { name: '2 Snappy', exact: true }) : page.getByRole('radio', { name, exact: true })
        await target.click()
        await page.waitForTimeout(mode === 'native' ? 4500 : 1100)
        const after = await metric()
        const stats = await page.evaluate(() => (window as any).bench)
        results.push({ mode, round, name, ...stats, taskMs: (after.TaskDuration-before.TaskDuration)*1000, scriptMs: (after.ScriptDuration-before.ScriptDuration)*1000, layoutMs: (after.LayoutDuration-before.LayoutDuration)*1000, styleMs: (after.RecalcStyleDuration-before.RecalcStyleDuration)*1000 })
        if (mode === 'native') {
          const state = await (await fetch(new URL('/api/state' + new URL(base).search, base))).json()
          const phone = state.phones[0]
          const mapping = mapPhone(phone, true)
          const set = phone.presets.find((s: any) => s.key === 'transcript.arrivals.presets')
          const values = name === 'Card Snappy' ? set.presets.find((p: any) => p.name === 'Snappy').values : mapping.presets[name] ?? {}
          const keys = name === 'Card Snappy' ? set.keys : mapping.descriptors.map(d => d.key)
          for (const key of keys) {
            const d = phone.schema.find((d: any) => d.key === key)
            const expected = values[key] ?? d.default
            const actual = phone.values[key] ?? d.default
            if (typeof expected === 'number' ? Math.abs(Number(actual)-expected) > 1e-8 : actual !== expected) settlementFailures.push(`round ${round} ${name}: ${key} did not settle (${actual} != ${expected})`)
          }
        }
      }
    }
    const ended = new Promise<any>(resolve => cdp.once('Tracing.tracingComplete', resolve))
    await cdp.send('Tracing.end')
    const { stream } = await ended
    let trace=''
    while (true) { const chunk=await cdp.send('IO.read',{handle:stream}); trace+=chunk.data; if(chunk.eof)break }
    await cdp.send('IO.close',{handle:stream})
    await Bun.write(`${out}/${mode}.trace.json`, trace)
    if (errors.length) throw Error(errors.join('\n'))
    for (const colorScheme of ['light', 'dark'] as const) {
      await page.emulateMedia({ colorScheme })
      await page.screenshot({ path: `${out}/${mode}-${colorScheme}-1440.png` })
    }
    if (mode === 'no-peer' && process.env.BENCH_VERIFY_ECHO === '1') {
      // Coalesce a local round trip back to the last server snapshot. Its echo
      // must release the hold, so a subsequent CLI edit appears inside 1 s.
      await page.evaluate(() => {
        for (const name of ['Native', 'Lively', 'Native']) {
          const radio = [...document.querySelectorAll<HTMLElement>('[role="radio"]')].find(e => e.getAttribute('aria-label') === name)!
          radio.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0 }))
          radio.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, button: 0 }))
        }
      })
      frozenSocket.send(JSON.stringify({ type: 'state', state: frozenState }))
      await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
      const key = 'transcript.textReveal.duration'
      frozenState.phones[0].values[key] = 0.29
      frozenSocket.send(JSON.stringify({ type: 'state', state: frozenState }))
      const label = mapPhone(frozenState.phones[0], true).descriptors.find(d => d.key === key)!.label
      await page.waitForFunction(({ label }) => [...document.querySelectorAll('[role="slider"]')].some(e => e.getAttribute('aria-label') === label && e.getAttribute('aria-valuenow') === '0.29'), { label }, { timeout: 1000 })
      console.log('PASS: coalesced return-to-Native echo releases the hold before the next CLI edit')
    }
    await page.close()
  }
} finally { await browser.close() }
await Bun.write(`${out}/metrics.json`, JSON.stringify(results,null,2))
await Bun.write(`${out}/settlement-failures.json`, JSON.stringify(settlementFailures, null, 2))
if (settlementFailures.length) throw Error(settlementFailures.join('\n'))
const median=(xs:number[])=>{xs.sort((a,b)=>a-b);const i=Math.floor(xs.length/2);return xs.length%2?xs[i]!:(xs[i-1]!+xs[i]!)/2}
for(const mode of ['no-peer','native']) for(const name of ['Native','Lively','Compact','Card Snappy']) {
  const rows=results.filter(r=>r.mode===mode&&r.name===name&&r.round>0)
  console.log(JSON.stringify({mode,name,...Object.fromEntries(['sent','messages','swift','messageMs','taskMs','scriptMs','layoutMs','styleMs'].map(k=>[k,median(rows.map(r=>r[k]))]))}))
}

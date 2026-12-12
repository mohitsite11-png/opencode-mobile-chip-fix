// The board page's half of board-link.js, for a prototype served on Kit's Mac rather than hosted on the board
// (prototypes/picks/server.ts, port 4790 on the tailnet). The page is the top window there, so it holds the
// microphone itself (recorder.js), and it reaches the board through the server's relay at /__feedback, which signs
// requests in as its person; the page never sees a board credential. Picks, notes, recordings and drawings land on
// the decision the server mapped this page to, as if made on the board, with the page's URL; the relay adds the
// revision of the prototype's files (and publishes it as a round, so composites show what was on screen).
import { noteWithState, record, sketchAnnotation } from './recorder.js'

const STATE = { open: 'Waiting', decided: 'Decided', building: 'Building', shipped: 'Shipped', parked: 'Parked' }
const esc = (s) => String(s ?? '').replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]))
function ago(at) {
  const m = Math.round((Date.now() - at) / 60e3)
  if (m < 1) return 'now'
  if (m < 60) return `${m}m`
  if (m < 48 * 60) return `${Math.round(m / 60)}h`
  return `${Math.round(m / 1440)}d`
}
/** A note's text as the board shows it, plainly: paragraphs and line breaks. */
const noteHTML = (text) => text.split(/\n{2,}/).map((p) => `<p>${esc(p).replace(/\n/g, '<br>')}</p>`).join('')

export class LocalHost {
  constructor(link, relay) {
    this.link = link
    this.relay = relay
    this.id = relay.decision
    this.view = null
    this.strokes = []
    this.rec = null
    this.starting = false
    this.refresh()
    // Others' votes and feedback, and composites as they render: looked up again while the page is in view.
    setInterval(() => { if (document.visibilityState === 'visible' && !this.rec) this.refresh() }, 15000)
    addEventListener('visibilitychange', () => { if (document.visibilityState === 'visible') this.refresh() })
  }
  send(m) { this.link.receive(m) }
  toast(text) { this.send({ type: 'board:toast', text }) }

  async api(path, { method = 'GET', body, type = 'application/json' } = {}) {
    const res = await fetch(`/__feedback${path}`, {
      method,
      headers: { 'X-Board-Relay': '1', ...(body != null ? { 'Content-Type': type } : {}) },
      body: body == null ? undefined : type === 'application/json' ? JSON.stringify(body) : body,
    })
    const json = await res.json().catch(() => ({}))
    if (!res.ok) throw new Error(json.error || `The board said ${res.status}`)
    return json
  }

  async refresh() {
    try { this.view = await this.api(`/decision/${encodeURIComponent(this.id)}`) } catch (e) { if (!this.view) this.toast(`Couldn’t reach the board: ${e.message}`); return }
    this.post()
  }
  /** board:state, the way the board page builds it. */
  post() {
    const { decision: d, me, names, statuses, feedback, drafts = 0 } = this.view
    const name = (id) => names[id] ?? id
    // Options are stored by letter and shown by number (their place in the decision).
    const named = (id) => { const i = id ? d.options.findIndex((x) => x.id === id) : -1; return i >= 0 ? `${i + 1} · ${d.options[i].name}` : '' }
    const mine = d.votes.find((v) => v.person === me)?.option ?? null
    let label = ''
    if (d.status === 'open' && me !== d.decider && mine) label = `You voted ${named(mine)}`
    if (d.status === 'decided') label = `★ ${d.decidedBy === me ? 'You' : name(d.decidedBy) || 'Someone'} picked ${named(d.chosen)}`
    if (d.status === 'building' || d.status === 'shipped') label = `${STATE[d.status]} ${named(d.chosen)}`
    this.send({
      type: 'board:state', mine, isDecider: me === d.decider, chosen: d.chosen, suggested: d.suggested, options: d.options.map((o) => o.id),
      votes: d.votes.map((v) => ({ option: v.option, name: name(v.person), decider: v.person === d.decider })),
      decision: { id: d.id, feature: d.feature, round: d.round, title: d.title, question: d.question, status: d.status, label, statuses: statuses.map((s) => ({ id: s, label: STATE[s] })) },
      feedback: feedback.map((f) => ({ option: f.option, who: f.who, when: ago(f.at), kind: f.kind, html: f.kind === 'note' ? noteHTML(f.text) : '', url: f.url, title: f.title, annotation: f.annotation ?? null, draft: !!f.draft })),
      drafts,
      nav: this.navOf(),
    })
  }
  /** Where it was made: this page with its URL state. The relay adds the files' revision. */
  source() { return { url: location.href } }

  receive(m) {
    if (!m || typeof m !== 'object') return
    if (m.type === 'pv:ready') this.refresh()
    if (m.type === 'pv:pick') this.pick(m.option ?? null)
    if (m.type === 'pv:send') this.sendDrafts()
    if (m.type === 'pv:nav') this.go(m.dir > 0 ? 1 : -1)
    if (m.type === 'pv:status' && STATE[m.status]) this.act(() => this.api(`/decision/${encodeURIComponent(this.id)}`, { method: 'PATCH', body: { status: m.status } }))
    if (m.type === 'pv:note' && typeof m.text === 'string') this.note(noteWithState(m.text, m.state), m.option)
    if (m.type === 'pv:strokes' && Array.isArray(m.strokes)) this.strokes = m.strokes
    if (m.type === 'pv:sketch' && Array.isArray(m.strokes)) this.sketch(m.option, m.strokes, m.note, m.state)
    if (m.type === 'pv:record') { if (m.cmd === 'start') this.start(m.option); else this.stop(m.cmd === 'cancel', m.note, m.state) }
    if (m.type === 'pv:report' && typeof m.kind === 'string' && typeof m.summary === 'string') this.report(m)
  }
  /** The prototype's own state, as Kit's note on the decision (the relay forwards it; unchanged reports are no-ops). */
  async report(m) {
    try {
      const r = await this.api(`/decision/${encodeURIComponent(this.id)}/report`, { method: 'POST', body: { kind: m.kind, summary: m.summary, data: m.data ?? null, source: location.href } })
      if (r.changed) { this.toast(`Saved the prototype’s ${m.kind} as a note; Send to share`); this.refresh() }
    } catch (e) { this.toast(`Couldn’t save the prototype’s ${m.kind}: ${e.message}`) }
  }
  /** The open decisions around this one (the relay says where each lives on this server). */
  navOf() {
    const list = this.view?.nav ?? []
    const i = list.findIndex((x) => x.id === this.id)
    const brief = (x) => (x ? { id: x.id, title: x.title, question: x.question, local: x.local } : null)
    if (i < 0) return { pos: 0, count: list.length, prev: null, next: brief(list[0]) }
    return { pos: i + 1, count: list.length, prev: brief(list[i - 1]), next: brief(list[i + 1]) }
  }
  /** Its prototype on this server (keeping the theme), else its page on the board. */
  go(dir) {
    const n = this.navOf()
    const to = dir > 0 ? n.next : n.prev
    if (!to) return
    const theme = new URLSearchParams(location.search).get('theme')
    location.assign(to.local ? `${to.local}${theme ? `?theme=${encodeURIComponent(theme)}` : ''}` : `${this.relay.board}/decisions/${to.id}`)
  }
  /** Every draft of Kit's, in one delivery; the relay wakes the coordinator with it. */
  async sendDrafts() {
    try { const r = await this.api('/send', { method: 'POST', body: {} }); this.toast(`Sent ${r.items.length} to the coordinator`) } catch (e) { this.toast(`Couldn’t send: ${e.message}`) }
    this.refresh()
  }
  async act(fn) {
    try { await fn() } catch (e) { this.toast(`Couldn’t save that: ${e.message}`) }
    this.refresh()
  }
  pick(option) {
    // Shown at once; the board's answer confirms it.
    if (this.view) {
      const d = this.view.decision, me = this.view.me
      d.votes = d.votes.filter((v) => v.person !== me)
      if (option) d.votes.push({ person: me, option, at: Date.now() })
      if (me === d.decider) { d.chosen = option; d.decidedBy = option ? me : null; if (option && d.status === 'open') d.status = 'decided'; if (!option && d.status === 'decided') d.status = 'open' }
      this.post()
    }
    this.act(() => this.api(`/decision/${encodeURIComponent(this.id)}/pick`, { method: 'POST', body: { option } }))
  }
  async note(text, option) {
    try {
      await this.api(`/decision/${encodeURIComponent(this.id)}/note`, { method: 'POST', body: { option, text: text.trim(), source: this.source() } })
      this.send({ type: 'board:sent', ok: true })
    } catch (e) { this.send({ type: 'board:sent', ok: false, error: `Couldn’t send it: ${e.message}` }) }
    this.refresh()
  }
  async sketch(option, strokes, note, state) {
    if (!strokes.length) return
    try {
      await this.api(`/decision/${encodeURIComponent(this.id)}/feedback`, { method: 'POST', body: { option, annotation: { ...sketchAnnotation(strokes, note, state), source: this.source() } } })
      this.strokes = []
      this.send({ type: 'board:sent', what: 'sketch', ok: true })
    } catch (e) { this.send({ type: 'board:sent', what: 'sketch', ok: false, error: `Couldn’t send it: ${e.message}` }) }
    this.refresh()
  }

  async start(option) {
    if (this.rec || this.starting) return
    this.starting = true
    let rec
    try {
      rec = await record({
        words: (w) => { if (this.rec) this.send({ type: 'board:rec', on: true, seconds: Math.floor((Date.now() - this.rec.rec.started) / 1000), ...w }) },
        tick: (s, w) => { if (this.rec && s !== this.rec.shown) { this.rec.shown = s; this.send({ type: 'board:rec', on: true, seconds: s, ...w }) } },
        stillWanted: () => this.starting,
      })
    } catch (e) {
      this.starting = false
      this.send({ type: 'board:rec', on: false, error: e.message })
      return
    }
    this.starting = false
    if (!rec) return
    const r = this.rec = { rec, option, shown: 0, note: '', source: this.source() }
    this.send({ type: 'board:rec', on: true, seconds: 0 })
    rec.finished.then(async (done) => {
      // Taken before telling the viewer, whose reset clears them (it answers at once here, not by postMessage).
      const strokes = this.strokes
      this.strokes = []
      this.rec = null
      this.send({ type: 'board:rec', on: false })
      if (done.cancelled) return
      const d = this.view?.decision
      const i = d ? d.options.findIndex((x) => x.id === r.option) : -1
      const title = `Voice note on ${i >= 0 ? `${i + 1} · ${d.options[i].name}` : r.option}`
      this.toast('Sending…')
      try {
        const [up] = await Promise.all([this.api('/media', { method: 'POST', body: done.blob, type: done.blob.type || 'audio/mp4' }), done.listening])
        await this.api(`/decision/${encodeURIComponent(this.id)}/feedback`, { method: 'POST', body: { option: r.option, url: up.url, title, annotation: { ...done.annotation(strokes, r.note, r.state), source: r.source } } })
        this.toast('Sent')
      } catch (e) { this.toast(`Couldn’t send it: ${e.message}`) }
      this.refresh()
    })
  }
  stop(cancel, note, state) {
    if (!this.rec) { this.starting = false; return }
    this.rec.note = typeof note === 'string' ? note : ''
    this.rec.state = state
    this.rec.rec.stop(cancel)
  }
}

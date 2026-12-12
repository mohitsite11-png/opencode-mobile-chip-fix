// OC-513 · Server Details redesign (D-round 1).
// 1 Today: the native prototype as built. 2 Wallet: Family-style brand cards and trays.
// 3 Triage: a health summary, then what needs you, then what's fine. 4 Overview: three
// summary tiles that open into trays, problems as banners.
//
// Motion (kit-motion): re-renders are FLIP'd by data-k identity. Reflow .4/0 (calm),
// tray morph .42/.16 open and .38/.08 close, pills resize .25/0 with their words. Entering
// items fade from scale .96 and 3 px blur; leaving ones ghost out 20% faster. No load animation.

import { viewer } from './kit/viewer.js'
import './kit/kit.js'
import { BRAND } from './icons.js'

// ───────────── data ─────────────
const CUSTOM = {
  playwright: 'M3.5 6.2c3.6-2.3 13.4-2.3 17 0v5.3c0 5.2-3.9 8.6-8.5 8.6s-8.5-3.4-8.5-8.6Zm4.6 3.6a1.6 1.6 0 1 0 0 3.2 1.6 1.6 0 0 0 0-3.2Zm7.8 0a1.6 1.6 0 1 0 0 3.2 1.6 1.6 0 0 0 0-3.2ZM8.2 15.2c2.2 1.9 5.4 1.9 7.6 0',
  cursor: 'M5.2 2.8 19.6 11l-6.3 1.7-3.4 6.1Z',
  opencode: 'M4 2.5h16v19H4Zm4 4v11h8v-11Z',
}
const MARK = {
  github: { name: 'GitHub', d: BRAND.github, bg: 'linear-gradient(155deg,#454e59,#1f2328)', tile: '#2b3137' },
  linear: { name: 'Linear', d: BRAND.linear, bg: 'linear-gradient(155deg,#8a93ea,#4f58c8)', tile: '#5E6AD2' },
  sentry: { name: 'Sentry', d: BRAND.sentry, bg: 'linear-gradient(155deg,#7462b5,#33295a)', tile: '#40346b' },
  figma: { name: 'Figma', d: BRAND.figma, bg: 'linear-gradient(155deg,#ff8a65,#e0461f)', tile: '#F24E1E' },
  playwright: { name: 'Playwright', d: CUSTOM.playwright, bg: 'linear-gradient(155deg,#55c95b,#1f8a26)', tile: '#2EAD33', even: true },
  'browser-control': { name: 'browser-control', d: CUSTOM.cursor, bg: 'linear-gradient(155deg,#66768e,#2f3746)', tile: '#46526a' },
  opencode: { name: 'OpenCode Console', d: CUSTOM.opencode, tile: '#f4f4f5', fg: '#121212', even: true },
  openai: { name: 'OpenAI', d: BRAND.openai, tile: '#ffffff', fg: '#0d0d0d' },
  copilot: { name: 'GitHub Copilot', d: BRAND.githubcopilot, tile: '#1f2328' },
  anthropic: { name: 'Anthropic', d: BRAND.anthropic, tile: '#D97757', fg: '#1d1007' },
}

const SCENARIOS = {
  mixed: [
    ['github', 'connected'], ['linear', 'needs_auth'], ['sentry', 'failed'],
    ['figma', 'connected'], ['browser-control', 'connected'], ['playwright', 'disabled'],
  ],
  healthy: [
    ['github', 'connected'], ['linear', 'connected'], ['sentry', 'connected'],
    ['figma', 'connected'], ['browser-control', 'connected'], ['playwright', 'disabled'],
  ],
  connecting: [
    ['github', 'pending'], ['linear', 'pending'], ['sentry', 'pending'],
    ['figma', 'connected'], ['browser-control', 'connected'], ['playwright', 'disabled'],
  ],
}
const ERRORS = {
  linear: 'Sign in to Linear to use its tools',
  sentry: 'Connection closed: npx exited with code 1\nnpm ERR! 404 Not Found: @sentry/mcp-server@0.9.1',
}
const ACCOUNTS = [
  { id: 'opencode', label: 'Anomaly', method: 'oauth', role: 'Console workspace' },
  { id: 'openai', label: 'ChatGPT', method: 'oauth', role: 'ChatGPT sign-in' },
  { id: 'copilot', label: '', method: 'oauth', role: 'Signed in' },
  { id: 'anthropic', label: 'ANTHROPIC_API_KEY', method: 'env', role: 'Key from environment' },
]
const SKILLS = [
  ['kit-motion', 'Motion language, springs, tunables and motion verification'],
  ['puckett', 'Interface Craft principles for UI polish'],
  ['problems-board', 'Operate the Problems board: cards, decisions, reviews'],
  ['effect-cloudflare', 'Effect v4 on Cloudflare Workers and Durable Objects'],
  ['solidjs', 'SolidJS, Solid Router and SolidStart best practices'],
  ['fieldwork-prove', 'Scoped, repeatable evidence for a behaviour or regression'],
  ['ship-site', 'SEO, link previews, icons and launch checklist for a site'],
  ['mail-control', 'Read, triage and send mail from the terminal'],
  ['psychopomp', 'Narrated explainer reels with the Rust motion engine'],
  ['skulk', 'Wait for CI, deploys or sessions without polling'],
  ['knobs', 'Live tuning panels for any web page or app'],
  ['calendar-control', 'Read and edit calendars from the CLI'],
  ['blender', 'Blender production with proof before renders'],
  ['opentui', 'Build and debug terminal interfaces with OpenTUI'],
]
const SKILL_TOTAL = 157

const st = {
  v: 'today', theme: 'dark', scenario: 'mixed', speed: 1,
  servers: [], tray: null, query: '',
}
const timers = new Set()
const later = (fn, ms) => { const t = setTimeout(() => { timers.delete(t); fn() }, ms); timers.add(t) }
const resetServers = () => {
  for (const t of timers) clearTimeout(t)
  timers.clear()
  st.servers = SCENARIOS[st.scenario].map(([id, status]) => ({ id, status, error: ERRORS[id] }))
  if (st.scenario === 'connecting') {
    later(() => { setStatus('github', 'connected'); later(() => setStatus('sentry', 'failed'), 500 / st.speed); later(() => setStatus('linear', 'needs_auth'), 900 / st.speed) }, 1600 / st.speed)
  }
}
const server = (id) => st.servers.find((s) => s.id === id)
const isOn = (s) => s.status === 'connected' || s.status === 'pending'
const shortError = (s) => s.error.split('\n')[0].replace(/^Connection closed: /, '')
const connectedCount = () => st.servers.filter((s) => s.status === 'connected').length

// ───────────── helpers ─────────────
const esc = (s) => String(s ?? '').replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]))
const markOf = (id) => MARK[id] ?? { name: id, d: CUSTOM.cursor, tile: '#3a3a3c' }
const glyph = (id, size = 22, color) => {
  const m = markOf(id)
  return `<svg class="glyph" width="${size}" height="${size}" viewBox="0 0 24 24" aria-hidden="true"><path d="${m.d}" fill="${color ?? m.fg ?? '#fff'}" ${m.even ? 'fill-rule="evenodd"' : ''} ${id === 'playwright' ? `stroke="${color ?? m.fg ?? '#fff'}"` : ''}/></svg>`
}
const tile = (id, size = 40, cls = '') => {
  const m = markOf(id)
  return `<span class="tile ${cls}" style="--s:${size}px;background:${m.tile}">${glyph(id, Math.round(size * 0.52))}</span>`
}
const STATUS = {
  connected: { word: 'Connected', tone: 'green' },
  pending: { word: 'Connecting…', tone: 'blue' },
  needs_auth: { word: 'Needs sign-in', tone: 'orange' },
  failed: { word: 'Couldn’t connect', tone: 'red' },
  disabled: { word: 'Off', tone: 'gray' },
}
const ACTION = { needs_auth: 'Sign In', failed: 'Retry', disabled: 'Connect', connected: 'Disconnect' }
const spinner = (size = 12) => `<svg class="spin" width="${size}" height="${size}" viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="6.2" fill="none" stroke="currentColor" stroke-opacity=".25" stroke-width="2.2"/><path d="M8 1.8a6.2 6.2 0 0 1 6.2 6.2" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"/></svg>`
const CHEV = '<svg width="8" height="13" viewBox="0 0 8 13" aria-hidden="true"><path d="M1.5 1.5 6.5 6.5 1.5 11.5" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>'
const XMARK = '<svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true"><path d="M2 2l8 8M10 2 2 10" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>'
const BACK = '<svg width="12" height="20" viewBox="0 0 12 20" aria-hidden="true"><path d="M10 2 2 10l8 8" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/></svg>'
const SEARCH = '<svg width="15" height="15" viewBox="0 0 24 24" aria-hidden="true"><path d="M10.5 4.2a6.3 6.3 0 1 1 0 12.6 6.3 6.3 0 0 1 0-12.6ZM15.2 15.2l5 5" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"/></svg>'

// ───────────── springs ─────────────
/** A spring by visual duration and bounce (SwiftUI's), as CSS linear() plus its settle time. */
function spring(d, bounce = 0) {
  d = d / st.speed
  const w = (2 * Math.PI) / d, z = 1 - bounce
  const x = (t) => {
    if (z >= 1) return 1 - Math.exp(-w * t) * (1 + w * t)
    const wd = w * Math.sqrt(1 - z * z)
    return 1 - Math.exp(-z * w * t) * (Math.cos(wd * t) + (z * w / wd) * Math.sin(wd * t))
  }
  let T = d
  while (T < d * 4 && Math.abs(1 - x(T)) > 0.001) T += d / 20
  const n = 48, pts = []
  for (let i = 0; i <= n; i++) pts.push(+x((T * i) / n).toFixed(4))
  pts[n] = 1
  return { easing: `linear(${pts.join(',')})`, duration: T * 1000 }
}
const reduced = () => matchMedia('(prefers-reduced-motion: reduce)').matches

// ───────────── FLIP re-render ─────────────
const app = () => document.getElementById('app')
const scale = () => { const a = app(); return a.getBoundingClientRect().width / a.offsetWidth || 1 }

/** Replaces root's content, moving every [data-k] element from where it was. */
function flip(root, html, { animate = true } = {}) {
  const k = scale()
  const base = app().getBoundingClientRect()
  const old = new Map()
  if (animate) for (const el of root.querySelectorAll('[data-k]')) {
    const r = el.getBoundingClientRect()
    old.set(el.dataset.k, { r, el, w: el.offsetWidth, text: el.dataset.text })
  }
  const scrollers = [...root.querySelectorAll('[data-scroll]')].map((s) => [s.dataset.scroll, s.scrollTop])
  root.innerHTML = html
  for (const [id, top] of scrollers) { const s = root.querySelector(`[data-scroll="${id}"]`); if (s) s.scrollTop = top }
  if (!animate || reduced()) return
  const reflow = spring(0.4), pill = spring(0.25)
  const seen = new Set()
  const els = [...root.querySelectorAll('[data-k]')]
  const rects = new Map(els.map((el) => [el, el.getBoundingClientRect()]))
  for (const el of els) {
    const key = el.dataset.k
    seen.add(key)
    const was = old.get(key)
    const now = rects.get(el)
    if (!was) {
      if (!el.closest('[data-k-new]')) el.animate([{ opacity: 0, transform: 'scale(.96)', filter: 'blur(3px)' }, { opacity: 1, transform: 'none', filter: 'none' }], { duration: 300 / st.speed, easing: 'cubic-bezier(.2,.8,.2,1)', fill: 'backwards' })
      continue
    }
    let dx = was.r.left - now.left, dy = was.r.top - now.top
    const parent = el.parentElement?.closest('[data-k]')
    if (parent && old.has(parent.dataset.k)) {
      const pw = old.get(parent.dataset.k).r, pn = rects.get(parent)
      dx = (was.r.left - pw.left) - (now.left - pn.left)
      dy = (was.r.top - pw.top) - (now.top - pn.top)
    }
    if (Math.abs(dx) > 0.5 || Math.abs(dy) > 0.5) el.animate([{ transform: `translate(${dx / k}px,${dy / k}px)` }, { transform: 'none' }], { ...reflow, composite: 'add' })
    if (el.hasAttribute('data-morph')) {
      if (was.w !== el.offsetWidth) el.animate([{ width: was.w + 'px' }, { width: el.offsetWidth + 'px' }], pill)
      if (was.text !== el.dataset.text) el.querySelector('.words')?.animate([{ opacity: 0, filter: 'blur(3px)' }, { opacity: 1, filter: 'none' }], { duration: 220 / st.speed, easing: 'ease-out' })
    }
  }
  // Leavers ghost out where they were.
  for (const [key, was] of old) {
    if (seen.has(key)) continue
    const up = was.el.parentElement?.closest('[data-k]')
    if (up && !seen.has(up.dataset.k)) continue // its ancestor ghosts out with it
    const ghost = was.el.cloneNode(true)
    Object.assign(ghost.style, { position: 'absolute', left: (was.r.left - base.left) / k + 'px', top: (was.r.top - base.top) / k + 'px', width: was.r.width / k + 'px', height: was.r.height / k + 'px', margin: 0, pointerEvents: 'none', zIndex: 5 })
    ghost.classList.add('ghost')
    app().append(ghost)
    ghost.animate([{ opacity: 1 }, { opacity: 0, transform: 'scale(.96)', filter: 'blur(3px)' }], { duration: 240 / st.speed, easing: 'cubic-bezier(.4,0,1,1)', fill: 'forwards' }).finished.then(() => ghost.remove())
  }
}

// ───────────── actions ─────────────
function setStatus(id, status) {
  const s = server(id)
  if (!s || s.status === status) return
  s.status = status
  refresh()
}
function act(id) {
  const s = server(id)
  if (!s || s.status === 'pending') return
  if (s.status === 'connected') return setStatus(id, 'disabled')
  setStatus(id, 'pending')
  later(() => setStatus(id, 'connected'), 1400 / st.speed)
}

// ───────────── screens ─────────────
const nav = (title = 'Server Details') => `
  <div class="nav">
    <span class="nav-back" role="button" aria-label="Back">${BACK}</span>
    <div class="nav-title">${esc(title)}</div>
  </div>`

function screen() {
  switch (st.v) {
    case 'today': return today()
    case 'wallet': return wallet()
    case 'triage': return triage()
    case 'overview': return overview()
  }
}

// 1 · Today
function today() {
  const glyphFor = { connected: '●', pending: '◌', needs_auth: '◆', failed: '▲', disabled: '⊖' }
  const rows = st.servers.map((s) => `
    <div class="t-row" data-k="t-${s.id}">
      <div class="t-main">
        <div class="t-name">${esc(s.id)}</div>
        <div class="t-status tone-${STATUS[s.status].tone}">${s.status === 'pending' ? spinner(9) : `<span class="t-g">${glyphFor[s.status]}</span>`} ${s.status === 'failed' ? 'Failed' : s.status === 'disabled' ? 'Off' : STATUS[s.status].word}</div>
        ${s.status === 'failed' || s.status === 'needs_auth' ? `<div class="t-err">${esc(s.error.split('\n')[0])}</div>` : ''}
      </div>
      <span class="switch ${isOn(s) ? 'on' : ''}" data-act="${s.id}" role="switch" aria-checked="${isOn(s)}"><i></i></span>
    </div>`).join('')
  const acc = ACCOUNTS.map((a) => `
    <div class="t-row">
      <div class="t-name">${esc(markOf(a.id).name)}</div>
      <div class="t-val"><div>${a.method === 'env' ? 'Environment' : 'Signed In'}</div>${a.label ? `<small>${esc(a.label)}</small>` : ''}</div>
    </div>`).join('')
  return `${nav()}
    <div class="scroll" data-scroll="today">
      <div class="t-head">MCP Servers</div>
      <div class="t-group">${rows}</div>
      <div class="t-head">Accounts</div>
      <div class="t-group">${acc}</div>
      <div class="t-foot">Plan and usage aren’t available from the server yet.</div>
      <div class="t-group"><div class="t-row link" data-open="skills"><div class="t-name">Skills</div><div class="t-val one">${SKILL_TOTAL} ${CHEV}</div></div></div>
      <div class="t-foot">For ~, the server’s folder.</div>
    </div>`
}

// 2 · Wallet (Family's Wallets screen: brand cards, a "watching" row of accounts, trays)
function wallet() {
  const card = (s) => {
    const m = markOf(s.id), on = s.status !== 'disabled'
    const pill = s.status === 'needs_auth' || s.status === 'failed'
      ? `<span class="w-pill solid" data-k="wp-${s.id}" data-morph data-text="${esc(ACTION[s.status])}" data-act="${s.id}" role="button"><span class="words">${ACTION[s.status]}</span></span>`
      : `<span class="w-pill" data-k="wp-${s.id}" data-morph data-text="${esc(s.status)}">${s.status === 'pending' ? spinner(11) : `<i class="dot tone-${STATUS[s.status].tone}"></i>`}<span class="words">${s.status === 'connected' ? 'Connected' : s.status === 'pending' ? 'Connecting…' : 'Off'}</span></span>`
    return `
      <div class="w-card ${on ? '' : 'off'} st-${s.status}" data-k="w-${s.id}" data-open="server:${s.id}" style="--bg:${m.bg ?? m.tile}">
        <div class="w-top">${glyph(s.id, 26)}${s.status === 'failed' ? '<span class="w-badge" aria-label="Problem">!</span>' : s.status === 'needs_auth' ? '<span class="w-badge warn" aria-label="Needs sign-in">!</span>' : '<span class="w-more">•••</span>'}</div>
        <div class="w-bottom">
          <div class="w-name">${esc(m.name)}</div>
          ${pill}
        </div>
        ${s.status === 'pending' ? '<span class="w-sheen"></span>' : ''}
      </div>`
  }
  const people = ACCOUNTS.map((a) => `
    <div class="w-person">
      <span class="w-avatar" style="background:${markOf(a.id).tile}">${glyph(a.id, 26)}</span>
      <div class="w-pname">${esc(markOf(a.id).name.replace('GitHub ', ''))}</div>
      <div class="w-psub">${esc(a.method === 'env' ? 'API key' : a.label || 'Signed in')}</div>
    </div>`).join('')
  const chips = SKILLS.slice(0, 8).map(([n]) => `<span class="w-chip">${esc(n)}</span>`).join('')
  return `${nav()}
    <div class="scroll" data-scroll="wallet">
      <div class="w-section"><h3>MCP Servers</h3><span class="w-count" data-k="w-count" data-morph data-text="${esc(connectedCount())}"><span class="words">${connectedCount()} of ${st.servers.length} on</span></span></div>
      <div class="w-grid">${st.servers.map(card).join('')}</div>
      <div class="w-section"><h3>Accounts</h3></div>
      <div class="w-people">${people}</div>
      <div class="w-section"><h3>Skills</h3></div>
      <div class="w-skills" data-open="skills" role="button">
        <div class="w-skills-top"><span class="w-big">${SKILL_TOTAL}</span><span class="w-skills-label">skills on this server</span>${CHEV}</div>
        <div class="w-chips fade-x">${chips}</div>
      </div>
    </div>`
}

// 3 · Triage (Apple Settings, refined: health first, then what needs you)
function triage() {
  const needs = st.servers.filter((s) => s.status === 'needs_auth' || s.status === 'failed')
  const pending = st.servers.filter((s) => s.status === 'pending')
  const on = st.servers.filter((s) => s.status === 'connected')
  const off = st.servers.filter((s) => s.status === 'disabled')
  const seg = st.servers.map((s) => `<i class="seg tone-${STATUS[s.status].tone} ${s.status === 'pending' ? 'pulse' : ''}" data-k="seg-${s.id}"></i>`).join('')
  const summary = [needs.filter((s) => s.status === 'needs_auth').length && `<b class="tone-orange">${needs.filter((s) => s.status === 'needs_auth').length} needs sign-in</b>`, needs.filter((s) => s.status === 'failed').length && `<b class="tone-red">${needs.filter((s) => s.status === 'failed').length} couldn’t connect</b>`, pending.length && `<b class="tone-blue">${pending.length} connecting</b>`].filter(Boolean).join(' · ') || 'Everything’s connected'
  const row = (s, i, arr, trailing, sub) => `
    <div class="r-row ${i === 0 ? 'first' : ''} ${i === arr.length - 1 ? 'last' : ''} ${s.status === 'disabled' ? 'dim' : ''}" data-k="r-${s.id}" data-open="server:${s.id}">
      ${tile(s.id, 38)}
      <div class="r-main"><div class="r-name">${esc(markOf(s.id).name)}</div>${sub ? `<div class="r-sub fade-x">${sub}</div>` : ''}</div>
      ${trailing}
    </div>`
  const btn = (s, kind) => `<span class="cap ${kind}" data-act="${s.id}" role="button" data-k="cap-${s.id}" data-morph data-text="${esc(ACTION[s.status])}"><span class="words">${ACTION[s.status]}</span></span>`
  const group = (title, items, fn, key) => items.length ? `<div class="r-head" data-k="h-${key}">${title}</div>${items.map(fn).join('')}` : ''
  const acc = ACCOUNTS.map((a, i, arr) => `
    <div class="r-row ${i === 0 ? 'first' : ''} ${i === arr.length - 1 ? 'last' : ''}">
      <span class="tile round" style="--s:38px;background:${markOf(a.id).tile}">${glyph(a.id, 20)}</span>
      <div class="r-main"><div class="r-name">${esc(markOf(a.id).name)}</div><div class="r-sub">${esc(a.method === 'env' ? 'Key from ' + a.label : a.label ? a.label + ' · ' + (a.id === 'opencode' ? 'workspace' : 'subscription') : 'Signed in with GitHub')}</div></div>
      <span class="check" aria-label="Signed in">${a.method === 'env' ? '<span class="key">KEY</span>' : '<svg width="14" height="14" viewBox="0 0 14 14"><path d="M2.5 7.4 5.6 10.4 11.5 3.8" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/></svg>'}</span>
    </div>`).join('')
  const skills = SKILLS.slice(0, 3).map(([n, d], i, arr) => `
    <div class="r-row ${i === 0 ? 'first' : ''} ${i === arr.length - 1 ? 'last' : ''} compact" data-open="skills">
      <div class="r-main"><div class="r-name mono">${esc(n)}</div><div class="r-sub fade-x">${esc(d)}</div></div>
    </div>`).join('')
  return `${nav()}
    <div class="scroll" data-scroll="triage">
      <div class="hero">
        <div class="hero-num" data-k="hero-num" data-morph data-text="${esc(connectedCount())}"><span class="words"><b>${connectedCount()}</b> of ${st.servers.length}</span></div>
        <div class="hero-label">MCP servers connected</div>
        <div class="segs">${seg}</div>
        <div class="hero-sum" data-k="hero-sum" data-morph data-text="${esc(summary)}"><span class="words">${summary}</span></div>
      </div>
      ${group('Needs You', needs, (s, i, a) => row(s, i, a, btn(s, s.status === 'needs_auth' ? 'blue' : 'gray'), s.status === 'needs_auth' ? 'Sign in to use its tools' : `<span class="tone-red">Couldn’t connect</span> · ${esc(shortError(s))}`), 'needs')}
      ${group('Connected', [...pending, ...on], (s, i, a) => row(s, i, a, s.status === 'pending' ? `<span class="cap ghost-cap" data-k="cap-${s.id}" data-morph data-text="pending">${spinner(12)}<span class="words">Connecting</span></span>` : `<span class="r-on" data-k="cap-${s.id}" data-morph data-text="on"><i class="dot tone-green"></i><span class="words">On</span></span>`), 'on')}
      ${group('Off', off, (s, i, a) => row(s, i, a, btn(s, 'tint')), 'off')}
      <div class="r-head">Accounts</div>
      ${acc}
      <div class="r-head with-action">Skills <span class="r-badge">${SKILL_TOTAL}</span><span class="r-see" data-open="skills" role="button">See All</span></div>
      ${skills}
    </div>`
}

// 4 · Overview (Things / Arc Search: three tiles, problems as banners, lists in trays)
function overview() {
  const needs = st.servers.filter((s) => s.status === 'needs_auth' || s.status === 'failed')
  const ringed = st.servers.map((s) => `<span class="o-ring ring-${s.status}" data-k="ring-${s.id}">${tile(s.id, 34, s.status === 'disabled' ? 'mute' : '')}</span>`).join('')
  const banners = needs.map((s) => `
    <div class="o-banner tone-bg-${STATUS[s.status].tone}" data-k="b-${s.id}" data-open="server:${s.id}">
      ${tile(s.id, 34)}
      <div class="o-bmain"><div class="o-btitle">${esc(markOf(s.id).name)} ${s.status === 'needs_auth' ? 'needs you to sign in' : 'couldn’t connect'}</div>${s.status === 'failed' ? `<div class="o-bsub fade-x">${esc(shortError(s))}</div>` : ''}</div>
      <span class="cap ${s.status === 'needs_auth' ? 'blue' : 'white'}" data-act="${s.id}" role="button"><span class="words">${ACTION[s.status]}</span></span>
    </div>`).join('')
  return `${nav()}
    <div class="scroll" data-scroll="overview">
      ${banners ? `<div class="o-banners">${banners}</div>` : ''}
      <div class="o-tile o-mcp" data-open="mcp" role="button" data-k="o-mcp">
        <div class="o-label">MCP Servers ${CHEV}</div>
        <div class="o-big" data-k="o-big" data-morph data-text="${esc(connectedCount())}"><span class="words">${connectedCount()}<small>/${st.servers.length}</small></span></div>
        <div class="o-caption">connected</div>
        <div class="o-rings">${ringed}</div>
      </div>
      <div class="o-pair">
        <div class="o-tile" data-open="accounts" role="button" data-k="o-acc">
          <div class="o-label">Accounts ${CHEV}</div>
          <div class="o-big">${ACCOUNTS.length}</div>
          <div class="o-stack">${ACCOUNTS.map((a) => `<span class="tile round" style="--s:30px;background:${markOf(a.id).tile}">${glyph(a.id, 16)}</span>`).join('')}</div>
        </div>
        <div class="o-tile" data-open="skills" role="button" data-k="o-skills">
          <div class="o-label">Skills ${CHEV}</div>
          <div class="o-big">${SKILL_TOTAL}</div>
          <div class="o-lines fade-x">${SKILLS.slice(0, 3).map(([n]) => `<div>${esc(n)}</div>`).join('')}</div>
        </div>
      </div>
    </div>`
}

// ───────────── trays (Family: one job per tray, heights differ, morph from what you tapped) ─────────────
function trayBody() {
  const t = st.tray
  if (!t) return ''
  if (t.kind === 'server') {
    const s = server(t.id), m = markOf(s.id), S = STATUS[s.status]
    const primary = s.status === 'pending'
      ? `<span class="btn wide muted" data-k="tb-act" data-morph data-text="pending">${spinner(14)}<span class="words">Connecting…</span></span>`
      : `<span class="btn wide ${s.status === 'connected' ? 'muted' : s.status === 'needs_auth' ? 'blue' : 'white'}" data-act="${s.id}" role="button" data-k="tb-act" data-morph data-text="${esc(ACTION[s.status])}"><span class="words">${ACTION[s.status]}</span></span>`
    const detail = s.status === 'failed'
      ? `<pre class="tray-err" data-k="tb-err">${esc(s.error)}</pre>`
      : s.status === 'needs_auth'
        ? `<p class="tray-copy" data-k="tb-copy">Its tools work once you sign in. Sign In opens ${esc(m.name)} in Safari.</p>`
        : ''
    return `
      <div class="tray-head">
        ${tile(s.id, 52)}
        <div class="tray-title"><div class="tray-name">${esc(m.name)}</div>
          <div class="tray-status tone-${S.tone}" data-k="tb-st" data-morph data-text="${esc(s.status)}">${s.status === 'pending' ? spinner(11) : `<i class="dot tone-${S.tone}"></i>`}<span class="words">${S.word}</span></div></div>
        <span class="tray-x" data-close role="button" aria-label="Close">${XMARK}</span>
      </div>
      ${detail}
      <div class="tray-meta"><span>Config name</span><code>${esc(s.id)}</code></div>
      ${primary}`
  }
  if (t.kind === 'mcp') {
    return `
      <div class="tray-head"><div class="tray-title"><div class="tray-name">MCP Servers</div><div class="tray-status">${connectedCount()} of ${st.servers.length} connected</div></div><span class="tray-x" data-close role="button" aria-label="Close">${XMARK}</span></div>
      <div class="tray-list">${st.servers.map((s) => `
        <div class="tl-row" data-k="tl-${s.id}">
          <span class="o-ring ring-${s.status}">${tile(s.id, 34, s.status === 'disabled' ? 'mute' : '')}</span>
          <div class="r-main"><div class="r-name">${esc(markOf(s.id).name)}</div><div class="r-sub tone-${STATUS[s.status].tone}" data-k="tls-${s.id}" data-morph data-text="${esc(s.status)}"><span class="words">${STATUS[s.status].word}</span></div></div>
          ${s.status === 'pending' ? `<span class="cap ghost-cap">${spinner(12)}</span>` : `<span class="cap ${s.status === 'needs_auth' ? 'blue' : s.status === 'connected' ? 'gray' : 'tint'}" data-act="${s.id}" role="button" data-k="tlc-${s.id}" data-morph data-text="${esc(ACTION[s.status])}"><span class="words">${ACTION[s.status]}</span></span>`}
        </div>`).join('')}</div>`
  }
  if (t.kind === 'accounts') {
    return `
      <div class="tray-head"><div class="tray-title"><div class="tray-name">Accounts</div><div class="tray-status">Sign-ins this server holds</div></div><span class="tray-x" data-close role="button" aria-label="Close">${XMARK}</span></div>
      <div class="tray-list">${ACCOUNTS.map((a) => `
        <div class="tl-row"><span class="tile round" style="--s:36px;background:${markOf(a.id).tile}">${glyph(a.id, 19)}</span>
          <div class="r-main"><div class="r-name">${esc(markOf(a.id).name)}</div><div class="r-sub">${esc(a.method === 'env' ? 'Key from ' + a.label : a.label ? a.label : 'Signed in')}</div></div>
          <span class="method">${a.method === 'env' ? 'Key' : 'Sign-in'}</span></div>`).join('')}</div>`
  }
  if (t.kind === 'skills') {
    const q = st.query.toLowerCase()
    const list = SKILLS.filter(([n, d]) => !q || n.includes(q) || d.toLowerCase().includes(q))
    return `
      <div class="tray-head"><div class="tray-title"><div class="tray-name">Skills</div><div class="tray-status">${SKILL_TOTAL} on this server</div></div><span class="tray-x" data-close role="button" aria-label="Close">${XMARK}</span></div>
      <label class="search">${SEARCH}<input data-search placeholder="Search Skills" value="${esc(st.query)}" autocomplete="off"></label>
      <div class="tray-list skills fade-y" data-scroll="skills">${list.map(([n, d]) => `
        <div class="sk-row" data-k="sk-${n}"><div class="r-name mono">${esc(n)}</div><div class="r-sub">${esc(d)}</div></div>`).join('') || '<div class="empty">No Results</div>'}</div>`
  }
  return ''
}

let trayEl = null, scrimEl = null, trayFrom = null
function openTray(kind, id, from) {
  st.tray = { kind, id }
  st.query = ''
  trayFrom = from
  const a = app()
  scrimEl = Object.assign(document.createElement('div'), { className: 'scrim' })
  trayEl = Object.assign(document.createElement('div'), { className: 'tray' })
  trayEl.innerHTML = `<div class="tray-in">${trayBody()}</div>`
  a.append(scrimEl, trayEl)
  scrimEl.addEventListener('click', closeTray)
  if (reduced()) return
  const open = spring(0.42, 0.16)
  morph(trayEl, rectIn(from), rectIn(trayEl), open, false)
  trayEl.querySelector('.tray-in').animate([{ opacity: 0, filter: 'blur(4px)' }, { opacity: 0, offset: 0.2 }, { opacity: 1, filter: 'none' }], { duration: open.duration * 0.6, easing: 'ease-out' })
  scrimEl.animate([{ opacity: 0 }, { opacity: 1 }], { duration: 250 / st.speed })
  from.style.visibility = 'hidden'
}
function closeTray() {
  if (!trayEl) return
  const tray = trayEl, scrim = scrimEl, from = trayFrom && document.contains(trayFrom) ? trayFrom : null
  trayEl = scrimEl = null
  st.tray = null
  const done = () => { tray.remove(); scrim.remove(); if (from) from.style.visibility = ''; refresh() }
  if (reduced() || !from) { tray.animate([{ opacity: 1 }, { opacity: 0 }], 160).finished.then(done); return }
  const close = spring(0.38, 0.08)
  tray.querySelector('.tray-in').animate([{ opacity: 1 }, { opacity: 0, filter: 'blur(3px)' }], { duration: close.duration * 0.3, fill: 'forwards' })
  scrim.animate([{ opacity: 1 }, { opacity: 0 }], { duration: close.duration * 0.6, fill: 'forwards' })
  morph(tray, rectIn(tray), rectIn(from), close, true).finished.then(done)
}
/** A rect in #app's own (unscaled) coordinates. */
function rectIn(el) {
  const k = scale(), a = app().getBoundingClientRect(), r = el.getBoundingClientRect()
  return { left: (r.left - a.left) / k, top: (r.top - a.top) / k, width: r.width / k, height: r.height / k, radius: Math.max(16, parseFloat(getComputedStyle(el).borderTopLeftRadius) || 0) }
}
/** Grows one surface between two rects by its real geometry, so its content never stretches. */
function morph(el, a, b, sp, keep) {
  const inner = el.querySelector('.tray-in')
  inner.style.width = (keep ? a.width : b.width) + 'px'
  const kf = (r) => ({ left: r.left + 'px', top: r.top + 'px', width: r.width + 'px', height: r.height + 'px', borderRadius: r.radius + 'px', bottom: 'auto', right: 'auto' })
  return el.animate([kf(a), kf(b)], { ...sp, fill: keep ? 'forwards' : 'none' })
}
function refreshTray() {
  if (!trayEl) return
  const inner = trayEl.querySelector('.tray-in')
  const h0 = trayEl.offsetHeight
  const focused = document.activeElement?.matches?.('[data-search]')
  const caret = focused ? document.activeElement.selectionStart : 0
  flip(inner, trayBody())
  if (focused) { const i = inner.querySelector('[data-search]'); i.focus(); i.setSelectionRange(caret, caret) }
  const h1 = trayEl.offsetHeight
  if (h0 !== h1 && !reduced()) trayEl.animate([{ height: h0 + 'px' }, { height: h1 + 'px' }], spring(0.4))
}

// ───────────── render ─────────────
function refresh() {
  const host = app().querySelector('.screen')
  if (!host) return render()
  flip(host, screen())
  refreshTray()
  // Keep the tapped card hidden under its open tray.
  if (trayEl && st.tray?.kind === 'server') {
    const el = host.querySelector(`[data-open="server:${st.tray.id}"]`)
    if (el) { el.style.visibility = 'hidden'; trayFrom = el }
  }
}
function render() {
  const phone = document.querySelector('ios-phone')
  phone.setAttribute('theme', st.theme)
  trayEl?.remove(); scrimEl?.remove(); trayEl = scrimEl = null; st.tray = null
  app().innerHTML = `<div class="screen v-${st.v}">${screen()}</div>`
  app().className = `v-${st.v}`
}

app().addEventListener('click', (e) => {
  const actEl = e.target.closest('[data-act]')
  if (actEl) { e.stopPropagation(); act(actEl.dataset.act); return }
  if (e.target.closest('[data-close]')) { closeTray(); return }
  const open = e.target.closest('[data-open]')
  if (open && !trayEl) {
    const [kind, id] = open.dataset.open.split(':')
    if (st.v === 'today') return
    openTray(kind, id, open)
  }
})
app().addEventListener('input', (e) => {
  if (e.target.matches('[data-search]')) { st.query = e.target.value; refreshTray() }
})

// ───────────── viewer ─────────────
const NOTES = {
  today: 'The native prototype as built: a grouped list with a small coloured glyph and word under each name, errors wrapping under that, a switch per row, and accounts as a grey two-line value.',
  wallet: '<b>Family’s Wallets screen.</b> Each MCP server is a brand-coloured card: glyph top-left, name and a status pill bottom-left. Off servers lose their colour; connecting runs a sheen across the card; a problem swaps the pill for the action (Sign In, Retry) with a badge in the corner. Tap a card and a tray grows out of it with the full error and one button. Accounts sit in a row of round brand avatars like Family’s Watching list; skills are one card that opens a searchable tray.',
  triage: '<b>Apple Settings, refined.</b> A health summary leads: a big “4 of 6”, one segment per server coloured by status, and a plain sentence of what’s wrong. Then <i>Needs You</i> (sign-in and failures, each with its action as a capsule), <i>Connected</i> and <i>Off</i>. Fixing one moves its row into Connected. Brand tiles carry identity; no tiny glyphs or wrapped errors. Accounts read as name over a one-line subtitle, and Skills previews three with See All.',
  overview: '<b>Things and Arc Search.</b> Three summary tiles: MCP servers with a status ring around each brand tile, Accounts as stacked logos, Skills as a count with a few names. Problems surface on top as banners with their action. Each tile grows into a tray holding its full list, so the page itself never gets long.',
}
const pv = viewer({
  key: 'oc513-server-details-1',
  title: 'Server Details',
  feature: 'OC-513',
  stage: '#stage',
  fit: 'phone',
  theme: () => st.theme,
  current: () => st.v,
  select: (id) => { st.v = id; resetServers(); render() },
  options: [
    { id: 'today', letter: '1', name: 'Today', note: NOTES.today },
    { id: 'wallet', letter: '2', name: 'Wallet Cards', note: NOTES.wallet, recommended: true },
    { id: 'triage', letter: '3', name: 'Health Triage', note: NOTES.triage },
    { id: 'overview', letter: '4', name: 'Overview Tiles', note: NOTES.overview },
  ],
  quick: { icon: 'replay', label: 'Replay', run: () => { resetServers(); render() } },
  settings: [
    { title: 'Scenario', items: [
      { label: 'State', choices: [{ id: 'mixed', label: 'Mixed' }, { id: 'connecting', label: 'Connecting' }, { id: 'healthy', label: 'All Good' }], value: () => st.scenario, set: (id) => { st.scenario = id; resetServers(); render() } },
    ] },
    { title: 'View', items: [
      { label: 'Appearance', choices: [{ id: 'dark', label: 'Dark' }, { id: 'light', label: 'Light' }], value: () => st.theme, set: (id) => { st.theme = id; render() } },
      { label: 'Speed', choices: [{ id: '1', label: '1×' }, { id: '0.25', label: '¼×' }], value: () => String(st.speed), set: (id) => { st.speed = +id } },
    ] },
  ],
})

resetServers()
render()
window.__st = st

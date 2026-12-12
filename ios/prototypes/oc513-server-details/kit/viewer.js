// ios-kit viewer.js: the shared prototype viewer.
//
// On a phone the current option renders full-bleed as the app itself; a floating pill names
// it, swiping along the pill (or with two fingers anywhere) flips between options, and tapping
// the pill opens a sheet with every option, its notes, the page's settings and Kit's picks.
// On a wide screen the same pieces sit around a centred device frame: the options rail on the
// left, the option's note and the page's settings on the right. The page's own chrome hides in
// both. Options are numbered (1, 2, 3…) and the number keys select them; ←/→ step, P picks.
//
//   import { viewer } from '../ios-kit/viewer.js'
//   const pv = viewer({
//     key: 'requests', title: 'Requests', feature: 'OC-35',
//     options: [{ id: 'A', letter: 'A', name: 'Docked', note: '…html…', group?, pickable? }],
//     current: () => st.v, select: (id) => { st.v = id; refresh() },
//     stage: '#host', hide: ['header.bar', '#side'], fit: 'phone' | 'width' | 'none',
//     desktop: 'frame' | 'canvas',  // 'width' pages: framed like a phone, or a plain canvas (default)
//     keyGuard: () => bool,         // false while the option owns the arrow keys (a gallery, say)
//     card: (id) => element,        // grid pages: the option's card, scrolled into view on desktop (pv.reveal)
//     theme: () => st.theme,
//     quick: { icon: 'replay' | 'play', label: 'Replay', run },
//     settings: [{ title: 'Scenario', items: [
//       { label, choices: [{ id, label }], value: () => …, set: (id) => … },
//       { label, toggle: true, value: () => bool, set: (bool) => … },
//       { label, action: () => …, keepOpen? },
//       { el: element }  // custom content, moved into the sheet on a phone
//     ] }],
//     about: '…html…',  pick: { isPicked(id), toggle(id), summary() },  // optional
//   })
//   pv.update()  after the page changes option or settings itself
//   pv.fit()     after the page rebuilds its phone (a MutationObserver also catches it)
//   pv.isPhone, pv.toast(text), pv.open(), pv.close()
//
// Framed by the new board with ?embed=board (or board:state { chrome: false }), the viewer shows only the option: no
// rail, panel, pill, sheet, toasts or overlays. The board's own panel lists the options and the page's settings
// (pv:settings), and the board's keys get the keys pressed in the frame (pv:key).
//   pv.report({ kind: 'picks', summary: 'Solid: chat, pin · Cut: hourglass', data })
//                state the page keeps itself (per-item picks in its own localStorage, say), reported to its decision
//                on the team board when served from the board or the 4790 relay: the person's note, a draft until
//                Send, so agents read it. Debounced; unchanged reports aren't sent. False with no board to hear it.
//
// Picks live in localStorage['pv-picks'], one per page, and "Copy Picks" summarises every page.

import { SpringValue, springs, onFrame } from './spring.js'
import { boardLink } from './board-link.js'

const CSS_ID = 'pv-css'
const PICKS = 'pv-picks'
const COACH = 'pv-coach-1'
const BOARD = 'https://opencode-team-board.anomalyco.workers.dev'
const PILL_H = 40
const BAND = 58 // the kit's status band: the header sits at 62 pt with a 4 pt margin
const STRIP = 35 // the kit's home-indicator strip under the composer

const esc = (s) => String(s ?? '').replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]))
const clamp = (v, a, b) => Math.min(b, Math.max(a, v))
const $ = (sel, root = document) => (typeof sel === 'string' ? root.querySelector(sel) : sel)
const reduced = () => matchMedia('(prefers-reduced-motion: reduce)').matches
const SVG = (d, extra = '') => `<svg viewBox="0 0 24 24" aria-hidden="true" ${extra}>${d}</svg>`
const STROKE = (d, w = 2) => `<path d="${d}" fill="none" stroke="currentColor" stroke-width="${w}" stroke-linecap="round" stroke-linejoin="round"/>`
const ICON = {
  replay: SVG(STROKE('M4.6 12a7.4 7.4 0 1 0 2.2-5.3') + STROKE('M4.4 3.8v4.4h4.4')),
  play: SVG('<path d="M8 5.2v13.6c0 .8.9 1.3 1.6.9l10.6-6.8c.6-.4.6-1.3 0-1.7L9.6 4.3C8.9 3.9 8 4.4 8 5.2Z" fill="currentColor"/>'),
  star: SVG(STROKE('m12 3.6 2.5 5.2 5.7.8-4.1 4 1 5.6L12 16.5l-5.1 2.7 1-5.6-4.1-4 5.7-.8Z', 1.7)),
  starFill: SVG('<path d="m12 3.2 2.6 5.3 5.9.9a.6.6 0 0 1 .3 1l-4.3 4.2 1 5.8a.6.6 0 0 1-.9.6L12 17.8 6.7 20.6a.6.6 0 0 1-.9-.6l1-5.8-4.3-4.2a.6.6 0 0 1 .3-1l5.9-.9Z" fill="currentColor"/>'),
  xmark: SVG(STROKE('M6.5 6.5l11 11M17.5 6.5l-11 11', 2.2)),
  chevron: SVG(STROKE('M9 5.5 15.5 12 9 18.5', 2.2)),
  check: SVG(STROKE('M5.5 12.5l4.2 4.2 8.8-9.4', 2.4)),
  copy: SVG(STROKE('M8.5 8.5h9.5a1.5 1.5 0 0 1 1.5 1.5v9.5a1.5 1.5 0 0 1-1.5 1.5H8.5A1.5 1.5 0 0 1 7 19.5V10a1.5 1.5 0 0 1 1.5-1.5Z', 1.7) + STROKE('M4.5 15V5a1.5 1.5 0 0 1 1.5-1.5h10', 1.7)),
  board: SVG(STROKE('M4 5.5h4.5v13H4zM9.75 5.5h4.5v9h-4.5zM15.5 5.5H20v6h-4.5z', 1.7)),
}

function injectCSS() {
  if (document.getElementById(CSS_ID)) return
  const link = document.createElement('link')
  link.id = CSS_ID
  link.rel = 'stylesheet'
  link.href = new URL('./viewer.css', import.meta.url).href
  document.head.append(link)
}

function el(html) {
  const t = document.createElement('template')
  t.innerHTML = html.trim()
  return t.content.firstElementChild
}

function textOf(html) {
  const d = document.createElement('div')
  d.innerHTML = html
  return d.textContent.replace(/\s+/g, ' ').trim()
}
function firstSentence(text) {
  const m = text.match(/^(.+?[.!?])(\s|$)/)
  return (m ? m[1] : text).replace(/:$/, '')
}

const loadPicks = () => { try { return JSON.parse(localStorage.getItem(PICKS) || '{}') } catch { return {} } }
const savePicks = (p) => localStorage.setItem(PICKS, JSON.stringify(p))

/** Reads env(safe-area-inset-*) in CSS px. */
function insets() {
  let probe = document.getElementById('pv-probe')
  if (!probe) {
    probe = el('<div id="pv-probe" aria-hidden="true"></div>')
    document.body.append(probe)
  }
  const s = getComputedStyle(probe)
  return { top: parseFloat(s.paddingTop) || 0, bottom: parseFloat(s.paddingBottom) || 0 }
}

export function viewer(cfg) { return new Viewer(cfg) }

/** Keys the board handles when it frames the page without the viewer's chrome. */
const BOARD_KEYS = /^(?:[1-9jkJKrRvVnNdDhHsSfF?[\]]|ArrowUp|ArrowDown|Enter|Escape)$/
/** Framed by the new board, which shows its own options, settings and feedback around the option. */
export function embedded() {
  try { return window.parent !== window && new URLSearchParams(location.search).get('embed') === 'board' } catch { return false }
}

class Viewer {
  constructor(cfg) {
    injectCSS()
    this.cfg = { fit: 'phone', hide: [], settings: [], ...cfg }
    this.forced = new URLSearchParams(location.search).get('pv')
    this.embed = embedded()
    this.stage = $(this.cfg.stage)
    this.isPhone = null
    this.moved = [] // custom setting elements moved into the sheet: [el, parent, next]
    this._token = 0 // bumps whenever a page change starts or lands, so stale frames stand down
    this.build()
    window.__pv = this // for tests and the console
    // On the team board, ★, notes and recordings go to the board (./board-link.js); elsewhere, localStorage.
    this.board = boardLink(this)
    // A ★ made here before the board could hear it (localStorage only, on this origin) goes to the decision once.
    const local = this.board && loadPicks()[this.cfg.key]
    if (local?.label) this.report({ kind: 'local pick', summary: `★ ${local.label}, picked in this page before it reached the board${local.at ? ` (${new Date(local.at).toISOString().slice(0, 10)})` : ''}`, data: local })
    this.apply()
    let w = innerWidth, hgt = innerHeight
    addEventListener('resize', () => {
      // The keyboard changes the height only; don't refit under it.
      const typing = document.activeElement?.closest?.('[contenteditable],input,textarea')
      if (innerWidth === w && typing && Math.abs(innerHeight - hgt) > 120) return
      w = innerWidth; hgt = innerHeight
      cancelAnimationFrame(this._rz)
      this._rz = requestAnimationFrame(() => this.apply())
    })
    // Refit when the page swaps in a new phone; ignore everything else the option animates.
    const hasPhone = (n) => n.nodeType === 1 && (n.localName === 'ios-phone' || !!n.querySelector?.('ios-phone'))
    if (this.stage && this.cfg.fit === 'phone') new MutationObserver((recs) => { if (recs.some((r) => [...r.addedNodes].some(hasPhone))) this.fitSoon() }).observe(this.stage, { childList: true, subtree: true })
    // Captured first, so a page's own letter keys don't switch twice.
    addEventListener('keydown', (e) => this.onKey(e), true)
  }

  /** The page's own state, for its decision on the board (see the header). True when a board will hear it. */
  report(r) { return !!this.board?.report?.(r) }

  /** Options split into their groups (one group when the page has none). */
  groups() {
    const out = []
    for (const o of this.options) {
      const g = o.group ?? ''
      if (!out.length || out.at(-1).name !== g) out.push({ name: g, items: [] })
      out.at(-1).items.push(o)
    }
    return out
  }
  groupIndex() { return Math.max(0, this.groups().findIndex((g) => g.items.includes(this.option))) }
  /** A setting by label: T finds Appearance/Theme, M finds Reduce Motion. */
  findItem(re, kind) {
    for (const g of this.cfg.settings) for (const it of g.items ?? []) if (re.test(it.label ?? '') && it[kind] && !it.hidden?.()) return it
    return null
  }
  onKey(e) {
    if (e.metaKey || e.ctrlKey || e.altKey) return
    // Inputs, sliders and selects keep their keys.
    if (e.target.closest?.('[contenteditable],input,textarea,select')) return
    const key = e.key, k = key.length === 1 ? key.toUpperCase() : key
    const stop = () => { e.preventDefault(); e.stopImmediatePropagation() }
    if (this.embed) {
      // The board's keys are the board's; the page's own view keys stay here.
      if (this.cfg.keyGuard?.() === false || document.querySelector('dialog[open]')) return
      if (key === ' ' && (this.cfg.space || this.cfg.quick)) { this.cfg.space ? this.cfg.space() : this.cfg.quick.run(); stop(); return }
      if (k === 'T' || k === 'M') {
        const it = k === 'T' ? this.findItem(/appearance|theme/i, 'choices') : this.findItem(/reduce motion/i, 'toggle')
        if (!it) return
        if (it.toggle) it.set(!it.value())
        else { const cs = typeof it.choices === 'function' ? it.choices() : it.choices; it.set(cs[(cs.findIndex((c) => c.id === it.value()) + 1) % cs.length].id) }
        this.render(); stop(); return
      }
      if (key === 'ArrowLeft' || key === 'ArrowRight') { this.step(key === 'ArrowLeft' ? -1 : 1); stop(); return }
      if (!BOARD_KEYS.test(key)) return
      if (e.repeat && (key === 'Enter' || k === 'H')) { stop(); return }
      this.board?.post?.({ type: 'pv:key', key, shift: e.shiftKey })
      stop()
      return
    }
    if (this.keysEl?.classList.contains('on')) {
      if (key === 'Escape' || key === '?') { this.toggleKeys(false); stop() }
      return
    }
    if (this.isPhone && this.sheetOpen) { if (key === 'Escape') { this.close(); stop() } return }
    if (document.querySelector('dialog[open]') || this.cfg.keyGuard?.() === false) return
    // A focused button handles its own Enter and Space.
    if ((key === 'Enter' || key === ' ') && e.target.closest?.('button,a[href]')) return
    const groups = this.groups(), grouped = groups.length > 1
    const gi = this.groupIndex()
    const toGroup = (d) => {
      const g = groups[(gi + d + groups.length) % groups.length]
      const pos = Math.min(groups[gi].items.indexOf(this.option), g.items.length - 1)
      this.go(this.options.indexOf(g.items[Math.max(0, pos)]), { from: 'keyboard' })
    }
    if (key === 'ArrowLeft' || k === 'K') this.step(-1)
    else if (key === 'ArrowRight' || k === 'J') this.step(1)
    else if (grouped && (key === 'ArrowUp' || (key === 'Tab' && e.shiftKey))) toGroup(-1)
    else if (grouped && (key === 'ArrowDown' || key === 'Tab')) toGroup(1)
    else if (/^[1-9]$/.test(key)) {
      const o = this.byNumber(Number(key), groups[grouped ? gi : 0].items)
      if (!o) return
      this.go(this.options.indexOf(o), { from: 'keyboard' })
    } else if (k === 'P' || key === 'Enter') this.togglePick()
    else if (key === ' ') {
      if (this.cfg.space) this.cfg.space()
      else if (this.cfg.quick) { this.cfg.quick.run(); this.toast(this.cfg.quick.label ?? 'Replay') }
      else return
    }
    else if (k === 'T') {
      const it = this.findItem(/appearance|theme/i, 'choices')
      if (!it) return
      const cs = typeof it.choices === 'function' ? it.choices() : it.choices
      const next = cs[(cs.findIndex((c) => c.id === it.value()) + 1) % cs.length]
      it.set(next.id); this.render(); this.toast(next.label)
    } else if (k === 'M') {
      const it = this.findItem(/reduce motion/i, 'toggle')
      if (!it) return
      it.set(!it.value()); this.render(); this.toast(it.value() ? 'Reduce Motion on' : 'Reduce Motion off')
    } else if (k === 'S' || key === ',') this.showSettings()
    else if (key === '?') this.toggleKeys(true)
    else if (key === 'Escape') { if (!this.close()) return }
    else return
    stop()
  }
  /** S: the phone opens its sheet; the desktop panel scrolls to its settings. */
  showSettings() {
    if (this.isPhone) {
      this.open()
      const body = this.sheet.querySelector('.pv-body'), h = body.querySelector('.pv-list ~ h4, .pv-list ~ .pv-gap')
      if (h) body.scrollTop = h.offsetTop - 8
      return
    }
    const first = this.panel.querySelector('.pv-pacts ~ h4, .pv-pacts ~ .pv-gap')
    if (first) this.panel.scrollTop = first.offsetTop - 12
    this.panel.querySelectorAll('.pv-group').forEach((g) => g.animate?.([{ boxShadow: 'inset 0 0 0 1.5px rgba(255,255,255,.5)' }, { boxShadow: 'inset 0 0 0 1.5px rgba(255,255,255,0)' }], { duration: 700 }))
  }
  toggleKeys(on) {
    if (on && this.embed) return
    if (!this.keysEl) {
      this.keysEl = el('<div class="pv-keys" role="dialog" aria-label="Keyboard shortcuts"></div>')
      this.keysEl.addEventListener('click', () => this.toggleKeys(false))
      document.body.append(this.keysEl)
    }
    if (on) {
      const grouped = this.groups().length > 1
      const rows = [
        [grouped ? '1–9' : '1–9', grouped ? 'Option in this group' : 'Option by position'],
        ['← →  J K', 'Previous or next option'],
        ...(grouped ? [['↑ ↓  Tab', 'Previous or next group']] : []),
        ['P  ↩', 'Pick or unpick'],
        ...(this.cfg.quick || this.cfg.space ? [['Space', this.cfg.quick?.label ?? 'Play']] : []),
        ...(this.findItem(/appearance|theme/i, 'choices') ? [['T', 'Appearance']] : []),
        ...(this.findItem(/reduce motion/i, 'toggle') ? [['M', 'Reduce Motion']] : []),
        ['S  ,', 'Settings'],
        ['Esc', 'Close'],
      ]
      this.keysEl.innerHTML = `<div class="pv-keys-in">${rows.map(([kk, t]) => `<div><span>${kk.split('  ').map((x) => `<kbd>${esc(x)}</kbd>`).join('')}</span><b>${esc(t)}</b></div>`).join('')}</div>`
    }
    this.keysEl.classList.toggle('on', on)
  }

  // ───────── model ─────────
  get options() { return this.cfg.options }
  get index() { return Math.max(0, this.options.findIndex((o) => o.id === this.cfg.current())) }
  get option() { return this.options[this.index] }
  theme() {
    const t = this.cfg.theme?.()
    if (t === 'light' || t === 'dark') return t
    const p = this.stage?.querySelector('ios-phone')?.getAttribute('theme')
    if (p === 'light' || p === 'dark') return p
    return matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light'
  }
  label(o) { return this.options.length > 1 ? `${this.num(o)} · ${o.name}` : o.name }
  /** The option's number: the decision's on the team board, else its place in its group (what its number key selects). */
  num(o) {
    const b = this.board?.number?.(o)
    if (b) return b
    const g = this.groups().find((x) => x.items.includes(o))
    return (g ? g.items.indexOf(o) : this.options.indexOf(o)) + 1
  }
  /** The option a number key selects: the decision's numbering on the board, else a place in `items` (the group). */
  byNumber(n, items) {
    if (this.board?.number) { const o = this.options.find((x) => this.board.number(x) === n); if (o) return o }
    return items[n - 1]
  }
  /** "of 4" beside a badge that already says which; "5/12" when the badge counts within a group. */
  countText(o, i, gap = '') {
    const n = this.options.length
    return this.num(o) === i + 1 ? `of ${n}` : `${i + 1}${gap}/${gap}${n}`
  }
  /** The number badge, when there's more than one option to tell apart. */
  badgeHTML(o) { return this.options.length > 1 ? `<span class="pv-badge">${this.num(o)}</span>` : '' }
  note(o) { return typeof o.note === 'function' ? o.note() : o.note ?? '' }
  blurb(o) {
    if (o.blurb != null) return o.blurb
    o._blurb ??= firstSentence(textOf(typeof o.note === 'function' ? '' : o.note ?? ''))
    return o._blurb
  }
  pickable(o) { return o.pickable !== false }
  isPicked(o) {
    if (this.board) return this.board.isPicked(o)
    if (this.cfg.pick) return this.cfg.pick.isPicked(o.id)
    return loadPicks()[this.cfg.key]?.id === o.id
  }
  togglePick(o = this.option) {
    if (!this.pickable(o)) return
    if (this.board) { if (this.board.pick(o)) this.pop(this.pill.querySelector('.pv-pick')); return }
    let on
    if (this.cfg.pick) { this.cfg.pick.toggle(o.id); on = this.cfg.pick.isPicked(o.id) }
    else {
      const all = loadPicks()
      on = all[this.cfg.key]?.id !== o.id
      if (on) all[this.cfg.key] = { id: o.id, label: this.label(o), title: this.cfg.title, url: this.url(o), at: Date.now() }
      else delete all[this.cfg.key]
      savePicks(all)
    }
    if (this.cfg.pick) this.syncPickSummary()
    this.toast(on ? `Picked ${this.label(o)}` : 'Pick removed', on)
    this.render()
    if (on) this.pop(this.pill.querySelector('.pv-pick'))
  }
  url(o) {
    const u = new URL(location.href)
    u.searchParams.set('v', o.id)
    u.searchParams.delete('pv')
    return u.href
  }
  /** Mirrors a page's own pick model into the shared summary. */
  syncPickSummary() {
    if (!this.cfg.pick) return
    const all = loadPicks()
    const text = this.cfg.pick.summary?.()
    const before = JSON.stringify(all[this.cfg.key]?.groups ?? all[this.cfg.key]?.label ?? null)
    if (text) all[this.cfg.key] = { label: text, groups: this.cfg.pick.groups?.(), title: this.cfg.title, url: location.href.split('?')[0], at: Date.now() }
    else delete all[this.cfg.key]
    if (JSON.stringify(all[this.cfg.key]?.groups ?? all[this.cfg.key]?.label ?? null) === before) return
    savePicks(all)
  }

  // ───────── mode ─────────
  phoneMode() {
    if (this.forced === 'phone') return true
    if (this.forced === 'desktop') return false
    // In the board's stage the phone is framed unless the frame is too narrow for one.
    if (this.embed) return innerWidth < 360
    const coarse = matchMedia('(pointer: coarse)').matches
    return (coarse && innerWidth < 760) || innerWidth < 560
  }
  apply() {
    const phone = this.phoneMode()
    const changed = phone !== this.isPhone
    this.isPhone = phone
    const root = document.documentElement
    root.classList.toggle('pv-phone', phone)
    root.classList.toggle('pv-desktop', !phone)
    root.classList.toggle('pv-embed', this.embed)
    root.classList.toggle('pv-fill', phone && this.cfg.fit !== 'none')
    root.classList.toggle('pv-compact', !phone && innerWidth < 1100)
    for (const sel of this.cfg.hide) document.querySelectorAll(sel).forEach((n) => n.classList.add('pv-hide'))
    this.stage?.classList.add('pv-stage', `pv-fit-${this.cfg.fit === 'width' ? 'width' : this.cfg.fit === 'none' ? 'none' : 'phone'}`)
    this.stage?.classList.toggle('pv-canvas', !phone && this.deskMode() === 'canvas')
    if (changed) {
      this.moveCustom()
      if (phone) { this.unframe(); this.unfitDesk() } else this.unfit()
      this.cfg.onMode?.(phone)
    }
    this.fit()
    this.render()
    if (phone && !this.embed) this.coach()
  }
  /** The board's chrome replaces the viewer's: only the option shows, centred in the frame. */
  setEmbed(on) {
    if (this.embed === !!on) return
    this.embed = !!on
    if (on) { this.close(); this.toggleKeys(false); this.dismissCoach() }
    this.apply()
  }

  // ───────── fitting ─────────
  fitSoon() {
    cancelAnimationFrame(this._fs)
    this._fs = requestAnimationFrame(() => this.fit())
  }
  fit() {
    if (this.isPhone === false) { this.fitDesk(); return }
    if (!this.isPhone) return
    const root = document.documentElement
    const W = innerWidth, H = innerHeight
    const ins = insets()
    const pillBottom = Math.max(6, ins.bottom)
    root.style.setProperty('--pv-pill-bottom', `${pillBottom}px`)
    const pill = this.embed ? 0 : pillBottom + PILL_H
    let top = ins.top, dock = this.embed ? 0 : pill + 8
    if (this.cfg.fit === 'phone') {
      const Z = W / 440
      top = ins.top - BAND * Z
      dock = Math.max(0, this.embed ? -STRIP * Z : pill + 9 - STRIP * Z)
      const phone = this.stage?.querySelector('ios-phone')
      if (phone) {
        if (!phone.hasAttribute('bare')) phone.setAttribute('bare', '')
        phone.classList.add('pv-fit')
        phone.style.zoom = String(Z)
        phone.style.setProperty('--pv-screen-h', `${((H - top - dock) / Z).toFixed(2)}px`)
        const bg = phone.screen && getComputedStyle(phone.screen).backgroundColor
        if (bg) root.style.setProperty('--pv-bg', bg)
      }
    } else if (this.cfg.fit === 'width') {
      const Z = Math.min(1, (W - 0) / (this.cfg.width ?? 440))
      root.style.setProperty('--pv-zoom', String(Z))
      root.style.removeProperty('--pv-bg')
    } else {
      top = 0; dock = 0
    }
    root.style.setProperty('--pv-top', `${top}px`)
    root.style.setProperty('--pv-dock', `${dock}px`)
    if (this.cfg.fit !== 'phone') {
      const bg = this.cfg.background?.() ?? (this.theme() === 'dark' ? '#000' : '#fff')
      root.style.setProperty('--pv-bg', bg)
    }
    this.syncThemeColor()
    this.cfg.onFit?.()
  }
  unfit() {
    const phone = this.stage?.querySelector('ios-phone.pv-fit')
    if (phone) { phone.classList.remove('pv-fit'); phone.style.zoom = ''; phone.removeAttribute('bare') }
  }

  // ───────── desktop ─────────
  /** 'phone': the page's own ios-phone, framed; 'frame': a full-screen page put inside a kit frame; 'canvas'. */
  deskMode() {
    // On the board's stage a 'width' page (a capture, a canvas) fills the frame as it is; never a frame in a frame.
    if (this.embed && this.cfg.fit === 'width') return 'canvas'
    if (this.cfg.fit === 'none') return 'frame'
    if (this.cfg.fit === 'width') return this.cfg.desktop === 'frame' ? 'frame' : 'canvas'
    return 'phone'
  }
  fitDesk() {
    const root = document.documentElement
    const W = innerWidth, H = innerHeight
    const rail = this.embed || W < 1100 ? 0 : W >= 1700 ? 280 : 248
    const panel = this.embed ? 0 : W >= 1700 ? 380 : 340
    root.style.setProperty('--pv-rail-w', `${rail}px`)
    root.style.setProperty('--pv-panel-w', `${panel}px`)
    root.classList.toggle('pv-compact', !this.embed && W < 1100)
    const mode = this.deskMode()
    if (mode === 'canvas') {
      root.style.setProperty('--pv-canvas', this.cfg.background?.() ?? 'transparent')
      return
    }
    const phone = mode === 'frame' ? this.frame() : this.stage?.querySelector('ios-phone')
    if (!phone) return
    if (mode === 'frame') phone.setAttribute('theme', this.theme())
    phone.removeAttribute('bare')
    phone.classList.remove('pv-fit')
    phone.classList.add('pv-framed')
    phone.style.zoom = String(Math.min(this.embed ? 1.25 : 1, (H - (this.embed ? 32 : 40)) / 984, (W - rail - panel - (this.embed ? 32 : 48)) / 468).toFixed(4))
  }
  unfitDesk() {
    this.stage?.querySelectorAll('ios-phone.pv-framed').forEach((p) => { p.classList.remove('pv-framed'); p.style.zoom = '' })
  }
  /** Puts a full-screen page (no ios-phone of its own) into a kit device frame, centred between the rails. */
  frame() {
    if (this.device) return this.device
    if (![...document.styleSheets].some((x) => x.href?.endsWith('/ios-kit/kit.css'))) {
      document.head.append(el(`<link rel="stylesheet" href="${new URL('./kit.css', import.meta.url).href}">`))
    }
    if (!customElements.get('ios-phone')) {
      if (!this._kit) this._kit = import('./kit.js').then(() => customElements.whenDefined('ios-phone')).then(() => this.fit())
      return null
    }
    this.stageHome = { parent: this.stage.parentNode, next: this.stage.nextSibling }
    this.center = el('<div class="pv-center"></div>')
    const phone = document.createElement('ios-phone')
    phone.setAttribute('time', '9:41')
    phone.setAttribute('theme', this.theme())
    phone.classList.add('pv-device')
    this.center.append(phone)
    this.stage.before(this.center)
    phone.screen.append(this.stage)
    this.stage.classList.add('pv-in-frame')
    this.device = phone
    return phone
  }
  unframe() {
    if (!this.device) return
    const { parent, next } = this.stageHome
    parent.insertBefore(this.stage, next?.parentNode === parent ? next : null)
    this.stage.classList.remove('pv-in-frame')
    this.center.remove()
    this.device = this.center = null
  }
  syncThemeColor() {
    let m = document.querySelector('meta[name="theme-color"]')
    if (!m) { m = el('<meta name="theme-color">'); document.head.append(m) }
    m.content = getComputedStyle(document.documentElement).getPropertyValue('--pv-bg').trim() || (this.theme() === 'dark' ? '#000' : '#fff')
  }
  /** Custom setting elements live in the sheet (phone) or the panel (desktop); a hidden holder keeps them between renders. */
  moveCustom() {
    for (const g of this.cfg.settings) for (const it of g.items ?? []) if (it.el && !it._home) it._home = { parent: it.el.parentNode, next: it.el.nextSibling }
    this._deskHTML = null
    this.parkCustom(true)
  }

  // ───────── chrome ─────────
  build() {
    const quick = this.cfg.quick
    this.pill = el(`<div class="pv-pill" role="toolbar" aria-label="Options">
      <button class="pv-main" type="button"><span class="pv-label"><span class="pv-letter"></span><span class="pv-name"></span></span><span class="pv-count"></span><span class="pv-dots" aria-hidden="true"></span></button>
      <button class="pv-btn pv-pick" type="button" aria-label="Pick"></button>
      ${quick ? `<button class="pv-btn pv-quick" type="button" aria-label="${esc(quick.label ?? 'Replay')}">${ICON[quick.icon] ?? ICON.replay}</button>` : ''}
    </div>`)
    this.toastEl = el('<div class="pv-toast" role="status" aria-live="polite"></div>')
    this.scrim = el('<div class="pv-scrim"></div>')
    this.sheet = el(`<div class="pv-sheet" role="dialog" aria-modal="true" aria-label="${esc(this.cfg.title)}">
      <div class="pv-grip"><i></i></div>
      <div class="pv-head"><b>${esc(this.cfg.title)}</b><button class="pv-close" type="button" aria-label="Close">${ICON.xmark}</button></div>
      <div class="pv-body"></div></div>`)
    this.ghost = el('<div class="pv-ghost" aria-hidden="true"><div class="pv-ghost-in"><span class="pv-ghost-letter"></span><b class="pv-ghost-name"></b><span class="pv-ghost-count"></span></div></div>')
    this.dots = this.pill.querySelector('.pv-dots')
    this.rail = el('<aside class="pv-rail" aria-label="Options"></aside>')
    this.panel = el('<aside class="pv-panel" aria-label="Notes and settings"></aside>')
    document.body.append(this.ghost, this.toastEl, this.pill, this.scrim, this.sheet, this.rail, this.panel)
    for (const side of [this.rail, this.panel]) {
      side.addEventListener('click', (e) => this.onSheetClick(e))
      side.addEventListener('change', (e) => this.onSheetChange(e))
    }

    this.pill.querySelector('.pv-pick').addEventListener('click', (e) => { e.stopPropagation(); if (!this.dragged) this.togglePick() })
    this.pill.querySelector('.pv-quick')?.addEventListener('click', (e) => {
      e.stopPropagation()
      if (this.dragged) return
      this.spin(e.currentTarget)
      quick.run()
    })
    this.pill.querySelector('.pv-main').addEventListener('click', () => { if (!this.dragged) this.open() })
    this.scrim.addEventListener('click', () => this.close())
    this.sheet.querySelector('.pv-close').addEventListener('click', () => this.close())
    this.sheet.addEventListener('click', (e) => this.onSheetClick(e))
    this.sheet.addEventListener('change', (e) => this.onSheetChange(e))
    this.setupPillDrag()
    this.setupTwoFinger()
    this.setupSheetDrag()
    // While typing in the variant, the pill steps aside.
    document.addEventListener('focusin', (e) => {
      if (this.stage?.contains(e.target) && e.target.closest('[contenteditable],input,textarea')) document.documentElement.classList.add('pv-typing')
    })
    document.addEventListener('focusout', () => setTimeout(() => {
      if (!document.activeElement?.closest?.('[contenteditable],input,textarea') || !this.stage?.contains(document.activeElement)) document.documentElement.classList.remove('pv-typing')
    }, 60))
  }

  update() { this.render(); if (this.isPhone) this.fitSoon() }

  /** The page's settings as data for the board's panel (custom elements can't cross the frame). */
  settingsData() {
    const groups = []
    this.cfg.settings.forEach((g, gi) => {
      const items = []
      ;(g.items ?? []).forEach((it, ii) => {
        try {
          if (it.hidden?.() || (it.phoneOnly && !this.isPhone) || !it.label) return
          const id = `${gi}.${ii}`
          if (it.action) items.push({ id, label: String(it.label), kind: 'action', ...(it.active ? { value: !!it.active() } : {}) })
          else if (it.choices) {
            const cs = typeof it.choices === 'function' ? it.choices() : it.choices
            items.push({ id, label: String(it.label), kind: 'choice', choices: cs.map((c) => ({ id: String(c.id ?? c.value), label: String(c.label ?? c.id ?? c.value) })), value: it.value() == null ? null : String(it.value()) })
          } else if (it.toggle) items.push({ id, label: String(it.label), kind: 'toggle', value: !!it.value() })
        } catch {}
      })
      if (items.length) groups.push({ title: g.title ? String(g.title) : '', items })
    })
    const q = this.cfg.quick
    return { groups, quick: q ? { label: String(q.label ?? 'Replay'), icon: q.icon === 'play' ? 'play' : 'replay' } : null }
  }
  /** A setting changed in the board's panel. */
  applySetting(id, value) {
    const it = typeof id === 'string' && /^\d+\.\d+$/.test(id) ? this.item(id) : null
    if (!it || it.hidden?.()) return
    if (it.choices && typeof value === 'string') it.set(value)
    else if (it.toggle && typeof value === 'boolean') it.set(value)
    else if (it.action) it.action()
    else return
    this.render()
  }
  runQuick() {
    if (this.cfg.space) this.cfg.space()
    else this.cfg.quick?.run()
  }

  render() {
    if (!this.pill) return
    const root = document.documentElement
    root.dataset.pvTheme = this.theme()
    const o = this.option, n = this.options.length, i = this.index
    if (!o) return
    this.pill.querySelector('.pv-letter').textContent = n > 1 ? this.num(o) : ''
    this.pill.querySelector('.pv-letter').hidden = n < 2
    this.pill.querySelector('.pv-name').textContent = o.name
    this.pill.querySelector('.pv-count').textContent = n > 1 ? this.countText(o, i) : ''
    this.pill.querySelector('.pv-main').setAttribute('aria-label', `${this.label(o)}${n > 1 ? `, ${i + 1} of ${n}` : ''}. Options`)
    const pick = this.pill.querySelector('.pv-pick'), picked = this.isPicked(o)
    pick.hidden = !this.pickable(o)
    pick.classList.toggle('on', picked)
    pick.innerHTML = picked ? ICON.starFill : ICON.star
    pick.setAttribute('aria-label', picked ? 'Picked' : 'Pick')
    pick.setAttribute('aria-pressed', String(picked))
    this.board?.sync()
    const dots = n > 1 && n <= 12 ? n : 0
    if (this.dots.childElementCount !== (dots && dots + 1)) {
      this.dots.innerHTML = dots ? '<i></i>'.repeat(dots) + '<b></b>' : ''
      this._thumb = null
    }
    this.pill.classList.toggle('nodots', !dots)
    if (dots && !this.pill.classList.contains('scrubbing')) this.thumbTo(i, !this._thumb)
    if (this.sheetOpen) this.renderSheet()
    if (this.isPhone === false && !this.embed) this.renderDesk()
    if (!this.embed) this.fitClips()
    this.board?.syncSettings?.()
  }

  // ───────── sheet ─────────
  open() {
    if (!this.isPhone || this.embed) return
    this.dismissCoach()
    this.sheetOpen = true
    this.renderSheet(true)
    document.documentElement.classList.add('pv-sheet-open')
    this.sheet.style.transform = ''
    const cur = this.sheet.querySelector('.pv-opt.cur')
    const body = this.sheet.querySelector('.pv-body')
    body.scrollTop = 0
    if (cur && cur.offsetTop + cur.offsetHeight > body.clientHeight) body.scrollTop = Math.max(0, cur.offsetTop - 60)
  }
  close() {
    if (!this.sheetOpen) return false
    this.sheetOpen = false
    document.documentElement.classList.remove('pv-sheet-open')
    this.sheet.style.transform = ''
    this.parkCustom()
    return true
  }
  parkCustom(all = false) {
    // Custom controls stay alive in a hidden holder so the page can keep updating them.
    let park = document.getElementById('pv-park')
    if (!park) { park = el('<div id="pv-park" hidden></div>'); document.body.append(park) }
    for (const g of this.cfg.settings) for (const it of g.items ?? []) if (it.el && (all || it.el.closest('.pv-sheet, .pv-panel'))) park.append(it.el)
  }
  fillSlots(root) {
    root.querySelectorAll('[data-slot]').forEach((slot) => {
      const [gi, ii] = slot.dataset.slot.split('.').map(Number)
      slot.append(this.cfg.settings[gi].items[ii].el)
    })
  }
  settingsHTML() {
    let html = ''
    this.cfg.settings.forEach((g, gi) => {
      const items = (g.items ?? []).filter((it) => !it.hidden?.() && !(it.phoneOnly && !this.isPhone))
      if (!items.length) return
      html += `${g.title ? `<h4>${esc(g.title)}</h4>` : '<div class="pv-gap"></div>'}<div class="pv-group">`
      let actions = ''
      const flush = () => { if (actions) { html += `<div class="pv-actions">${actions}</div>`; actions = '' } }
      items.forEach((it) => {
        const ref = `${gi}.${(g.items ?? []).indexOf(it)}`
        if (it.action) { actions += `<button class="pv-act ${it.active?.() ? 'on' : ''}" type="button" data-set="${ref}">${esc(it.label)}</button>`; return }
        flush()
        if (it.choices) {
          const v = it.value()
          const choices = typeof it.choices === 'function' ? it.choices() : it.choices
          html += `<div class="pv-field">${it.label ? `<span class="pv-flabel">${esc(it.label)}</span>` : ''}<div class="pv-choices" role="radiogroup">${choices.map((c) => `<button type="button" role="radio" aria-checked="${c.id === v}" class="${c.id === v ? 'on' : ''}" data-set="${ref}" data-v="${esc(c.id)}">${esc(c.label)}</button>`).join('')}</div></div>`
        } else if (it.toggle) {
          html += `<label class="pv-toggle"><span>${esc(it.label)}</span><input type="checkbox" role="switch" data-set="${ref}" ${it.value() ? 'checked' : ''}><i></i></label>`
        } else if (it.el) {
          html += `<div class="pv-custom" data-slot="${ref}"></div>`
        } else if (it.html) {
          html += `<div class="pv-custom">${typeof it.html === 'function' ? it.html() : it.html}</div>`
        }
      })
      flush()
      html += '</div>'
    })
    return html
  }
  aboutHTML() {
    return this.cfg.about ? `<h4>Notes</h4><div class="pv-group pv-about">${typeof this.cfg.about === 'function' ? this.cfg.about() : this.cfg.about}</div>` : ''
  }
  picksHTML() {
    if (this.board) return this.board.sheetHTML()
    const rows = Object.entries(loadPicks()).sort(([a], [b]) => (a === this.cfg.key ? -1 : b === this.cfg.key ? 1 : 0))
    return `<h4>Picks</h4><div class="pv-group pv-picks">${rows.length ? rows.map(([k, p]) => `<div class="pv-pickrow ${k === this.cfg.key ? 'here' : ''}"><span>${esc(p.title ?? k)}</span><b>${esc(p.label)}</b></div>`).join('') : '<div class="pv-empty">None yet</div>'}
      <div class="pv-actions"><button class="pv-act" type="button" data-act="copy" ${rows.length ? '' : 'disabled'}>${ICON.copy}Copy Picks</button><button class="pv-act" type="button" data-act="board" ${rows.length ? '' : 'disabled'}>${ICON.board}Send to Board</button></div></div>`
  }
  pickButtonHTML(o) {
    if (!this.pickable(o)) return ''
    const picked = this.isPicked(o)
    return `<button class="pv-pickbtn ${picked ? 'on' : ''}" type="button" data-act="pick" aria-keyshortcuts="P">${picked ? ICON.starFill : ICON.star}${this.board ? this.board.pickLabel(o, picked) : picked ? 'Picked' : `Pick ${this.options.length > 1 ? this.num(o) : esc(o.name)}`}</button>`
  }
  /** The options rail: grouped rows with number, name, one-line note and the Picked state. */
  railHTML() {
    const cur = this.option, curGroup = cur.group ?? ''
    let html = '', group = null, pos = 0
    for (const o of this.options) {
      const g = o.group ?? ''
      if (g !== group) { html += `${group !== null ? '</div>' : ''}${g ? `<h4 class="${g === curGroup ? 'cur' : ''}">${esc(g)}</h4>` : ''}<div class="pv-rlist ${g === curGroup ? 'cur' : ''}">`; group = g; pos = 0 }
      pos += 1
      const on = o.id === cur.id, picked = this.isPicked(o)
      html += `<div class="pv-ropt ${on ? 'cur' : ''}" data-id="${esc(o.id)}"><div class="pv-opt-row" role="button" tabindex="0" data-act="jump" aria-current="${on}"${this.num(o) <= 9 ? ` aria-keyshortcuts="${this.num(o)}"` : ''}>
        ${this.badgeHTML(o)}
        <span class="pv-opt-t"><span class="pv-opt-n">${esc(o.name)}${o.recommended ? '<span class="pv-rec">Recommended</span>' : ''}</span>${this.blurb(o) ? `<span class="pv-opt-b">${esc(this.blurb(o))}</span>` : ''}${this.board?.tallyHTML(o) ?? ''}</span>
        ${picked ? `<span class="pv-rstar" aria-label="Picked">${ICON.starFill}</span>` : ''}
      </div></div>`
    }
    return html + (group !== null ? '</div>' : '')
  }
  /**
   * An option's description in a box three lines tall, so switching options never moves what's under it; More shows
   * the rest (and stays open across options until Less).
   */
  clipHTML(html) {
    if (!html) return ''
    return `<div class="pv-clip ${this.clipOpen ? 'open' : ''}"><div class="pv-clipin">${html}</div></div><button class="pv-clipmore" type="button" data-act="clip" hidden>${this.clipOpen ? 'Less' : 'More'}</button>`
  }
  /** More only where the description doesn't fit (images and fonts can arrive late, so it looks again). */
  fitClips() {
    const fit = () => {
      for (const clip of document.querySelectorAll('.pv-panel .pv-clip, .pv-sheet .pv-clip')) {
        const over = clip.firstElementChild.scrollHeight > clip.clientHeight + 1
        clip.classList.toggle('over', over && !clip.classList.contains('open'))
        const more = clip.nextElementSibling
        if (more?.matches('.pv-clipmore')) more.hidden = !(over || clip.classList.contains('open'))
      }
    }
    requestAnimationFrame(fit)
    clearTimeout(this._fitClips)
    this._fitClips = setTimeout(fit, 400)
  }
  renderDesk() {
    const o = this.option, n = this.options.length
    const rail = `<div class="pv-rhead"><b>${esc(this.cfg.title)}</b></div><div class="pv-rbody">${this.railHTML()}</div>`
    const panel = `${innerWidth < 1100 ? `<div class="pv-rhead"><b>${esc(this.cfg.title)}</b></div>${n > 1 ? `<div class="pv-pcompact">${this.railHTML()}</div>` : ''}` : ''}
      <div class="pv-phead">${this.badgeHTML(o)}<span class="pv-ptitle"><b>${esc(o.name)}</b>${n > 1 ? `<span>${o.group ? `${esc(o.group)} · ` : ''}${this.countText(o, this.index, ' ')}${o.recommended ? ' · <em>Recommended</em>' : ''}</span>` : ''}</span></div>
      <div class="pv-pnote">${this.clipHTML(this.note(o))}</div>
      <div class="pv-pacts">${this.pickButtonHTML(o)}${this.cfg.quick ? `<button class="pv-act" type="button" data-act="quick">${ICON[this.cfg.quick.icon] ?? ICON.replay}${esc(this.cfg.quick.label ?? 'Replay')}</button>` : ''}${this.board ? this.board.actionsHTML() : ''}</div>
      ${this.settingsHTML()}${this.aboutHTML()}${this.picksHTML()}`
    if (rail !== this._railHTML) {
      const top = this.rail.querySelector('.pv-rbody')?.scrollTop ?? 0
      this.rail.innerHTML = rail
      this._railHTML = rail
      const body = this.rail.querySelector('.pv-rbody')
      body.scrollTop = top
      const cur = body.querySelector('.pv-ropt.cur')
      if (cur && (cur.offsetTop < body.scrollTop || cur.offsetTop + cur.offsetHeight > body.scrollTop + body.clientHeight)) cur.scrollIntoView({ block: 'nearest' })
    }
    // A field being edited in the panel (a slider, the board's note composer) is never rebuilt under the cursor.
    const editing = this.panel.contains(document.activeElement) && document.activeElement.matches('input,textarea,select,[contenteditable]')
    if (panel !== this._deskHTML && editing) {
      if (!this._deferDesk) {
        this._deferDesk = true
        this.panel.addEventListener('focusout', () => setTimeout(() => { this._deferDesk = false; this.renderDesk() }, 0), { once: true })
      }
    } else if (panel !== this._deskHTML) {
      const top = this.panel.scrollTop
      this.parkCustom()
      this.panel.innerHTML = panel
      this.fillSlots(this.panel)
      this._deskHTML = panel
      this.panel.scrollTop = top
    }
  }
  renderSheet(force = false) {
    const body = this.sheet.querySelector('.pv-body')
    const scroll = body.scrollTop
    this.parkCustom()
    const cur = this.option
    const groups = []
    for (const o of this.options) {
      const g = o.group ?? ''
      if (!groups.length || groups.at(-1).name !== g) groups.push({ name: g, items: [] })
      groups.at(-1).items.push(o)
    }
    this.expanded ??= new Set()
    const optRow = (o) => {
      const on = o.id === cur.id, picked = this.isPicked(o)
      const open = on || this.expanded.has(o.id)
      const note = open ? this.note(o) : ''
      return `<div class="pv-opt ${on ? 'cur' : ''} ${open ? 'open' : ''}" data-id="${esc(o.id)}">
        <div class="pv-opt-row" role="button" tabindex="0" data-act="jump" aria-current="${on}">
          ${this.badgeHTML(o)}
          <span class="pv-opt-t"><span class="pv-opt-n">${esc(o.name)}${o.recommended ? '<span class="pv-rec">Recommended</span>' : ''}${picked ? '<span class="pv-tag">Picked</span>' : ''}</span>${!open && this.blurb(o) ? `<span class="pv-opt-b">${esc(this.blurb(o))}</span>` : ''}${this.board?.tallyHTML(o) ?? ''}</span>
          ${on ? `<span class="pv-cur">${ICON.check}</span>` : note || this.note(o) ? `<button class="pv-more" type="button" data-act="expand" aria-label="${open ? 'Hide note' : 'Show note'}" aria-expanded="${open}">${ICON.chevron}</button>` : ''}
        </div>
        ${open ? `<div class="pv-note">${this.clipHTML(note)}${on && this.pickable(o) ? `<button class="pv-pickbtn ${picked ? 'on' : ''}" type="button" data-act="pick">${picked ? ICON.starFill : ICON.star}${this.board ? this.board.pickLabel(o, picked) : picked ? 'Picked' : `Pick ${this.options.length > 1 ? this.num(o) : esc(o.name)}`}</button>` : ''}${on && this.board ? this.board.actionsHTML() : ''}</div>` : ''}
      </div>`
    }
    let html = groups.map((g) => `${g.name ? `<h4>${esc(g.name)}</h4>` : this.options.length > 1 ? '<h4>Options</h4>' : ''}<div class="pv-list">${g.items.map(optRow).join('')}</div>`).join('')
    html += this.settingsHTML() + this.aboutHTML() + this.picksHTML()
    body.innerHTML = html
    this.fillSlots(body)
    if (!force) body.scrollTop = scroll
  }
  item(ref) {
    const [gi, ii] = ref.split('.').map(Number)
    return this.cfg.settings[gi]?.items?.[ii]
  }
  onSheetClick(e) {
    const set = e.target.closest('[data-set]')
    if (set && set.tagName === 'BUTTON') {
      const it = this.item(set.dataset.set)
      if (it.choices) {
        it.set(set.dataset.v)
        if (it.keepOpen) this.render(); else { this.close(); this.render() }
      } else if (it.action) {
        if (!it.keepOpen) this.close()
        it.action()
        this.render()
      }
      return
    }
    const a = e.target.closest('[data-act]')
    if (!a) return
    const id = a.closest('.pv-opt, .pv-ropt')?.dataset.id
    switch (a.dataset.act) {
      case 'jump': {
        if (e.target.closest('.pv-more')) return
        const o = this.options.find((x) => x.id === id)
        if (o.id === this.option.id) { this.close(); return }
        this.close()
        this.go(this.options.indexOf(o), { from: e.detail === 0 ? 'keyboard' : 'sheet' })
        break
      }
      case 'clip':
        e.stopPropagation()
        this.clipOpen = !this.clipOpen
        this.render()
        break
      case 'expand':
        e.stopPropagation()
        this.expanded.has(id) ? this.expanded.delete(id) : this.expanded.add(id)
        this.renderSheet()
        break
      case 'pick': this.togglePick(); break
      case 'quick': this.cfg.quick?.run(); break
      case 'copy': this.copyPicks(); break
      case 'board': this.sendToBoard(); break
      default: this.board?.act(a.dataset.act, { animate: e.detail !== 0 })
    }
  }
  onSheetChange(e) {
    const t = e.target
    if (t.matches('input[data-set]')) {
      const it = this.item(t.dataset.set)
      it.set(t.checked)
      this.render()
    }
  }
  picksText() {
    const all = Object.values(loadPicks())
    return ['Kit’s picks', ...all.map((p) => `• ${p.title}: ${p.label}${p.url ? ` (${p.url})` : ''}`)].join('\n')
  }
  async copyPicks() {
    try { await navigator.clipboard.writeText(this.picksText()); this.toast('Copied') } catch { this.toast('Couldn’t copy') }
  }
  sendToBoard() {
    const text = this.picksText()
    navigator.clipboard?.writeText(text).catch(() => {})
    const url = this.cfg.feature ? `${BOARD}/?open=${encodeURIComponent(this.cfg.feature)}` : `${BOARD}/`
    this.toast('Copied · paste in the thread')
    window.open(url, '_blank', 'noopener')
  }
  setupSheetDrag() {
    const grip = [this.sheet.querySelector('.pv-grip'), this.sheet.querySelector('.pv-head')]
    let s = null
    const down = (e) => { if (e.target.closest('button')) return; s = { y: e.clientY, t: performance.now(), dy: 0 }; e.currentTarget.setPointerCapture?.(e.pointerId) }
    const move = (e) => {
      if (!s) return
      s.dy = Math.max(0, e.clientY - s.y)
      s.v = (e.clientY - (s.ly ?? s.y)) / Math.max(1, performance.now() - (s.lt ?? s.t)); s.ly = e.clientY; s.lt = performance.now()
      this.sheet.style.transition = 'none'
      this.sheet.style.transform = `translateY(${s.dy}px)`
    }
    const up = () => {
      if (!s) return
      this.sheet.style.transition = ''
      if (s.dy > 110 || (s.v ?? 0) > 0.6) this.close()
      else this.sheet.style.transform = ''
      s = null
    }
    for (const g of grip) { g.addEventListener('pointerdown', down); g.addEventListener('pointermove', move); g.addEventListener('pointerup', up); g.addEventListener('pointercancel', up) }
  }

  // ───────── paging ─────────
  step(d) {
    // From where a change in flight is going, so quick presses add up instead of repeating it.
    const to = (this.paging ? this._to : this.index) + d
    if (to < 0 || to >= this.options.length) { this.nudge(d); return }
    this.go(to, { dir: d, from: 'keyboard' })
  }
  /**
   * Scrolls `el` into view in its scroll container: a fixed 0.22 s ease-out whatever the distance, retargeted by the
   * next call, instant under Reduce Motion. Left alone when it's already fully in view; otherwise its top lands at
   * the card's scroll-margin-top (16 px by default).
   */
  reveal(el, { margin = parseFloat(getComputedStyle(el).scrollMarginTop) || 16 } = {}) {
    let box = el.parentElement
    while (box && !(box.scrollHeight > box.clientHeight && /auto|scroll/.test(getComputedStyle(box).overflowY))) box = box.parentElement
    box ??= document.scrollingElement
    const r = el.getBoundingClientRect(), b = box === document.scrollingElement ? { top: 0, bottom: innerHeight } : box.getBoundingClientRect()
    if (r.top >= b.top + margin / 2 && r.bottom <= b.bottom - 8) return
    const max = box.scrollHeight - box.clientHeight
    const to = Math.max(0, Math.min(max, box.scrollTop + r.top - b.top - margin))
    cancelAnimationFrame(this._reveal)
    box.style.scrollBehavior = 'auto'
    if (reduced()) { box.scrollTop = to; return }
    const from = box.scrollTop, t0 = performance.now(), D = 220
    const step = (now) => {
      const t = Math.min(1, (now - t0) / D)
      box.scrollTop = from + (to - from) * (1 - Math.pow(1 - t, 3))
      if (t < 1) this._reveal = requestAnimationFrame(step)
    }
    this._reveal = requestAnimationFrame(step)
  }
  /**
   * Commit before motion: the real option paints now, with a short directional arrival after a swipe.
   * The rail, panel and pill stay put. Keyboard comparisons are immediate; no outgoing-animation queue.
   */
  go(to, { dir = Math.sign(to - this.index) || 1, x = 0, v = 0, from } = {}) {
    this.settle()
    if (to === this.index) return
    if (this.isPhone === false) {
      this.cfg.select(this.options[to].id)
      this.render()
      this.fit()
      const card = this.cfg.card?.(this.options[to].id)
      if (card) this.reveal(card)
      else if (from !== 'keyboard') this.arrive(dir)
      return
    }
    this.swap(to)
    if (from !== 'keyboard' && from !== 'sheet') this.arrive(dir)
  }
  arrive(dir) {
    this._arrival?.cancel()
    if (!dir || reduced() || !this.stage) return
    this._arrival = this.stage.animate([{ transform: `translateX(${dir * 24}px)` }, { transform: 'none' }], { duration: 180, easing: 'cubic-bezier(.22,1,.36,1)' })
  }
  /** A new gesture takes over immediately, never waits for an arrival. */
  settle() {
    this._anim?.()
    this._anim = null
    this._arrival?.cancel()
    this._arrival = null
    ++this._token
    this.paging = false
    this._to = null
    this.setX(null)
    this.ghost.getAnimations().forEach((a) => a.cancel())
    this.ghost.classList.remove('on')
  }
  /** Change in place, no motion: for comparing, nothing moves but what differs. */
  swap(to) {
    this.settle()
    if (to === this.index) return
    this.cfg.select(this.options[to].id)
    this.render()
    this.fitSoon()
    this.flashDots()
  }
  showGhost(o, k) {
    this.ghost.querySelector('.pv-ghost-letter').textContent = this.options.length > 1 ? this.num(o) : ''
    this.ghost.querySelector('.pv-ghost-letter').hidden = this.options.length < 2
    this.ghost.querySelector('.pv-ghost-name').textContent = o.name
    this.ghost.querySelector('.pv-ghost-count').textContent = this.countText(o, k, ' ')
    this.ghost.getAnimations().forEach((a) => a.cancel())
    this.ghost.style.opacity = '1'
    this.ghost.classList.add('on')
  }
  /** x: the stage's offset; the ghost rides beside it on the side it's coming from. */
  setX(x, dir) {
    if (x == null) { this.stage.style.transform = ''; this.stage.style.willChange = ''; return }
    this.stage.style.willChange = 'transform'
    this.stage.style.transform = x ? `translate3d(${x}px,0,0)` : ''
    if (dir) {
      // The ghost's label stays centred in whatever part of it is on screen.
      const gx = x + dir * innerWidth
      this.ghost.style.transform = `translate3d(${gx}px,0,0)`
      this.ghost.firstElementChild.style.transform = `translate3d(${-gx / 2}px,0,0)`
    }
  }
  nudge(d) {
    if (this.paging || reduced()) return
    this.pill.animate([{ transform: 'translateX(0)' }, { transform: `translateX(${-d * 8}px)` }, { transform: 'translateX(0)' }], { duration: 260, easing: 'cubic-bezier(.3,.7,.4,1)' })
  }
  flashDots() {
    if (this.options.length < 2) return
    this.pill.classList.add('paging')
    clearTimeout(this._dots)
    this._dots = setTimeout(() => { if (!this.pill.classList.contains('scrubbing')) this.pill.classList.remove('paging') }, 1100)
  }
  /**
   * The page dots' thumb. Its leading edge springs tightly to where it's told (the finger's strain while scrubbing,
   * the option otherwise); its trailing edge chases on a softer spring, so it stretches into a capsule as it snaps to
   * the next dot and gathers back into a dot as it lands. Positions are in dots; `follow` jumps there.
   */
  thumbTo(pos, follow = false) {
    const b = this.dots.querySelector('b')
    if (!b) return
    const t = this._thumb ??= { b, lead: new SpringValue(pos, { config: springs.snappy(0.2, .05), precision: .004 }), tail: new SpringValue(pos, { config: springs.smooth(0.32), precision: .004 }), running: false }
    t.lead.to(pos, undefined, follow || reduced())
    t.tail.to(pos, undefined, reduced())
    const draw = () => {
      const a = Math.min(t.lead.value, t.tail.value), z = Math.max(t.lead.value, t.tail.value)
      t.b.style.translate = `${a * 11}px 0`
      t.b.style.width = `${6 + (z - a) * 11}px`
    }
    draw()
    if (t.running) return
    t.running = true
    onFrame((dt) => {
      const moving = t.lead.step(dt) | t.tail.step(dt)
      draw()
      if (!moving || this._thumb !== t) { t.running = false; return false }
    })
  }


  /**
   * Scrub along the pill: every notch of travel is the next option, swapped in place under the finger, so comparing is
   * as fast as the thumb moves and nothing on screen shifts but what differs. Like a slider: right is next. The
   * label just changes; the page dots' thumb follows the finger between them. Past either end the pill stretches and
   * springs back; a quick flick moves one option; swiping up opens the sheet.
   */
  setupPillDrag() {
    let s = null
    const notch = () => Math.min(56, Math.max(30, 240 / Math.max(1, this.options.length - 1)))
    const rubber = (px) => Math.sign(px) * 22 * (1 - 1 / (1 + Math.abs(px) / 90))
    this.pill.addEventListener('pointerdown', (e) => {
      if (e.button > 0) return
      this.settle()
      this._pillBack?.()
      s = { x: e.clientX, y: e.clientY, id: e.pointerId, samples: [[e.clientX, performance.now()]], axis: null, start: this.index, at: this.index, notch: notch() }
      this.dragged = false
    })
    this.pill.addEventListener('pointermove', (e) => {
      if (!s || e.pointerId !== s.id) return
      const dx = e.clientX - s.x, dy = e.clientY - s.y
      if (!s.axis && Math.hypot(dx, dy) > 6) {
        s.axis = Math.abs(dx) >= Math.abs(dy) ? 'x' : 'y'
        // The thumb leaves the 40px pill almost at once: keep its events either way.
        try { this.pill.setPointerCapture?.(e.pointerId) } catch {}
      }
      if (s.axis === 'y') {
        if (dy < -24 && !s.opened) { s.opened = true; this.dragged = true; this.dismissCoach(); this.open() }
        return
      }
      if (s.axis !== 'x') return
      if (!this.dragged) {
        this.dragged = true
        this.dismissCoach()
        this.pill.style.transition = 'opacity .2s, scale .18s cubic-bezier(.2, .9, .25, 1)'
        this.pill.classList.add('paging', 'scrubbing')
      }
      s.samples.push([e.clientX, performance.now()]); if (s.samples.length > 6) s.samples.shift()
      const n = this.options.length
      // A little hysteresis so a thumb resting on a notch doesn't flicker between two options.
      const pos = s.start + dx / s.notch
      let at = s.at
      while (pos > at + .6 && at < n - 1) at++
      while (pos < at - .6 && at > 0) at--
      if (at !== s.at) { const dir = Math.sign(at - s.at); s.at = at; this.scrubTo(at, dir) }
      const over = pos < -.5 ? (pos + .5) * s.notch : pos > n - .5 ? (pos - n + .5) * s.notch : 0
      this.pill.style.translate = over ? `${rubber(over)}px 0` : ''
      // The dots' thumb is rubber-banded to its dot: it strains after the finger, then snaps to the next dot at the
      // notch. Past either end it strains the same way and goes nowhere.
      const d = pos - at
      this.thumbTo(at + Math.sign(d) * .6 * (1 - 1 / (1 + Math.abs(d) / .35)))
    })
    const end = (e) => {
      if (!s || (e && e.pointerId !== s.id)) return
      if (this.dragged && s.axis === 'x') {
        const [a, b] = [s.samples[0], s.samples.at(-1)]
        const v = (b[0] - a[0]) / Math.max(1, b[1] - a[1]) * 1000
        if (s.at === s.start && Math.abs(v) > 400) {
          const to = s.start + (v > 0 ? 1 : -1)
          if (to >= 0 && to < this.options.length) this.scrubTo(to, Math.sign(to - s.start)); else this.nudge(v > 0 ? 1 : -1)
        }
        this.pillHome()
      }
      if (this.dragged) setTimeout(() => { this.dragged = false }, 0)
      s = null
    }
    this.pill.addEventListener('pointerup', end)
    this.pill.addEventListener('pointercancel', end)
  }
  /** At most one page change a frame however fast the thumb crosses notches; the pill's label changes at once. */
  scrubTo(i, dir) {
    navigator.vibrate?.(4)
    // The first notch in a while changes at once; a fast run of notches coalesces to one change a frame.
    if (!this._scrubFrame && performance.now() - (this._swapped ?? 0) > 32) { this._swapped = performance.now(); this.swap(i); return }
    this._scrub = { i, dir }
    if (!this._scrubFrame) this._scrubFrame = requestAnimationFrame(() => {
      this._scrubFrame = 0
      this._swapped = performance.now()
      this.swap(this._scrub.i)
    })
  }
  /** The pill returns from a stretch past either end; the dots' thumb settles on the current option. */
  pillHome() {
    const p = this.pill
    const from = parseFloat(p.style.translate) || 0
    p.classList.remove('scrubbing')
    this.thumbTo(this.index)
    const done = () => { p.style.translate = ''; p.style.transition = ''; this.flashDots() }
    if (!from || reduced()) { done(); return }
    const sp = new SpringValue(from, { config: springs.snappy(0.3), precision: .3 })
    sp.to(0)
    const stop = onFrame((dt) => { const moving = sp.step(dt); p.style.translate = `${sp.value}px 0`; if (!moving) { done(); return false } })
    this._pillBack = () => { stop(); done(); this._pillBack = null }
  }
  drag(dx) {
    const dir = dx < 0 ? 1 : -1
    const to = this.index + dir
    const has = to >= 0 && to < this.options.length
    const x = has ? dx : dx * 0.25 / (1 + Math.abs(dx) / 300)
    if (has) { if (this._ghostFor !== to) { this.showGhost(this.options[to], to); this._ghostFor = to } }
    else { this.ghost.classList.remove('on'); this._ghostFor = null }
    this._anim?.()
    this.setX(x, has ? dir : 0)
  }
  release(dx, v) {
    const dir = dx < 0 ? 1 : -1
    const to = this.index + dir
    const has = to >= 0 && to < this.options.length
    const W = innerWidth
    this._ghostFor = null
    if (has && (Math.abs(dx) > Math.min(72, W * 0.18) || (Math.abs(v) > 300 && Math.sign(v) === -dir))) {
      this.go(to, { dir, x: has ? dx : 0, v })
      return
    }
    // Spring back.
    const s = new SpringValue(has ? dx : dx * 0.25 / (1 + Math.abs(dx) / 300), { config: springs.snappy(0.32), precision: 0.5 })
    s.velocity = v
    s.to(0)
    this._anim?.()
    this._anim = onFrame((dt) => {
      const moving = s.step(dt)
      this.setX(s.value, has ? dir : 0)
      if (!moving) { this.setX(null); this.ghost.classList.remove('on'); this.pill.classList.remove('paging'); return false }
    })
  }

  /** Two fingers anywhere on the option swipe between options; one finger always belongs to the option. */
  setupTwoFinger() {
    if (!this.stage) return
    let s = null
    const mid = (t) => [(t[0].clientX + t[1].clientX) / 2, (t[0].clientY + t[1].clientY) / 2]
    // On the page, not the stage: mid-change the stage has slid away, and the next swipe lands on the background.
    const chrome = (t) => t?.closest?.('.pv-pill, .pv-sheet, .pv-scrim, .pv-toast, .pv-coach')
    addEventListener('touchstart', (e) => {
      if (!this.isPhone || this.sheetOpen || chrome(e.target)) return
      if (e.touches.length === 2) {
        this.settle(); const [x, y] = mid(e.touches); s = { x, y, lock: null, samples: [[x, performance.now()]] } }
      else if (e.touches.length > 2) s = null
    }, { passive: true })
    addEventListener('touchmove', (e) => {
      if (!s || e.touches.length !== 2) return
      const [x, y] = mid(e.touches)
      const dx = x - s.x, dy = y - s.y
      if (!s.lock && Math.hypot(dx, dy) > 14) s.lock = Math.abs(dx) > Math.abs(dy) * 1.4 ? 'x' : 'none'
      if (s.lock !== 'x') return
      e.preventDefault()
      if (!this.twoFinger) { this.twoFinger = true; this.dismissCoach(); this.pill.classList.add('paging') }
      s.samples.push([x, performance.now()]); if (s.samples.length > 6) s.samples.shift()
      s.dx = dx
      this.drag(dx)
    }, { passive: false })
    const end = (e) => {
      if (!s) return
      if (e.touches.length >= 2) return
      if (s.lock === 'x') {
        const [a, b] = [s.samples[0], s.samples.at(-1)]
        this.release(s.dx ?? 0, (b[0] - a[0]) / Math.max(1, b[1] - a[1]) * 1000)
      }
      s = null
      setTimeout(() => { this.twoFinger = false }, 0)
    }
    addEventListener('touchend', end)
    addEventListener('touchcancel', end)
    // While two fingers own the swipe, the option underneath doesn't see the first finger move.
    addEventListener('pointermove', (e) => { if (this.twoFinger && e.pointerType === 'touch' && !this.pill.contains(e.target)) e.stopImmediatePropagation() }, true)
    addEventListener('click', (e) => { if (this.twoFinger) { e.stopImmediatePropagation(); e.preventDefault() } }, true)
  }

  // ───────── feedback ─────────
  toast(text, star = false) {
    if (this.embed) return
    const t = this.toastEl
    t.innerHTML = `${star ? ICON.starFill : ''}<span>${esc(text)}</span>`
    t.classList.toggle('star', star)
    t.classList.add('on')
    clearTimeout(this._toast)
    this._toast = setTimeout(() => t.classList.remove('on'), 1500)
  }
  pop(n) {
    if (!n || reduced()) return
    n.animate([{ transform: 'scale(1)' }, { transform: 'scale(1.35)' }, { transform: 'scale(1)' }], { duration: 380, easing: 'cubic-bezier(.3,1.6,.5,1)' })
  }
  spin(n) {
    if (reduced()) return
    n.firstElementChild?.animate([{ transform: 'rotate(0)' }, { transform: 'rotate(-360deg)' }], { duration: 520, easing: 'cubic-bezier(.3,.7,.3,1)' })
  }
  coach() {
    // On the board the sandbox forgets storage on every load, so the hint would show each time: skip it there.
    if (this.board || localStorage.getItem(COACH) || this.coachEl || this.options.length < 2) return
    this.coachEl = el('<div class="pv-coach" role="status"><span>Swipe to compare · Tap for options</span></div>')
    document.body.append(this.coachEl)
    this.coachEl.addEventListener('click', () => this.dismissCoach())
    setTimeout(() => {
      if (!this.coachEl) return
      this.coachEl.classList.add('on')
      if (!reduced()) this.pill.animate([{ transform: 'translateX(0)' }, { transform: 'translateX(14px)' }, { transform: 'translateX(-10px)' }, { transform: 'translateX(0)' }], { duration: 1100, delay: 350, easing: 'cubic-bezier(.4,0,.2,1)' })
    }, 500)
    this._coachAway = (e) => { if (!this.pill.contains(e.target)) this.dismissCoach() }
    setTimeout(() => addEventListener('pointerdown', this._coachAway, true), 600)
  }
  dismissCoach() {
    if (!this.coachEl) return
    localStorage.setItem(COACH, '1')
    const c = this.coachEl
    this.coachEl = null
    removeEventListener('pointerdown', this._coachAway, true)
    c.classList.remove('on')
    setTimeout(() => c.remove(), 300)
  }
}

export default { viewer }

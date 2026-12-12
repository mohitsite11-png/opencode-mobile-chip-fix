// ios-kit board-link.js: the viewer on the team board.
//
// The board serves this file to every hosted prototype (whatever copy the bundle carries), so the bridge always
// matches the board. A copy lives in prototypes/ios-kit/ for the tailnet, where it does nothing.
//
// When a prototype is published (`bun scripts/board.ts publish <dir>`) and opened from the board's Decisions inbox,
// it runs sandboxed at /p/… in an opaque origin with no access to the board's sign-in. The board page that frames it
// holds the sign-in and the microphone, so the viewer talks to it with postMessage:
//   prototype → board  pv:ready { key, title, options, current, inline } · pv:option { option } · pv:pick { option|null }
//                      pv:note { option, text } · pv:record { cmd: 'start'|'stop'|'cancel', option, note }
//                      pv:status { status } · pv:back · pv:send (every draft of this person, to the coordinator)
//                      pv:nav { dir: -1 | 1 } (the previous or next open decision)
//                      pv:strokes { strokes } (everything drawn so far, times since the epoch) · pv:sketch { option, strokes, note }
//                      pv:report { kind, summary, data } (the prototype's own state, from viewer.report(): the person's note
//                      on the decision, rewritten while it's a draft)
//   board → prototype  board:state { mine, isDecider, chosen, suggested, votes, decision, feedback }
//                      board:select { option } · board:toast { text, star } · board:compose { mode }
//                      board:rec { on, seconds, said, hearing, error } · board:sent { ok, error, what }
// The new board frames the page with ?embed=board (or board:state { chrome: false }): the viewer hides its chrome and
//   prototype → board  pv:settings { groups: [{ title, items: [{ id, label, kind: 'choice'|'toggle'|'action', choices?, value? }] }], quick }
//                      (again whenever a value changes) · pv:key { key, shift } (the board's keys, pressed in the frame)
//   board → prototype  board:setting { id, value } (a choice's id, a toggle's boolean; an action runs) · board:quick
// On the board the viewer is the whole decision: its rail is the options list (with votes, Suggested and Chosen),
// and its panel (the phone's sheet) carries the decision's header, Pick or Vote, Feedback, and the feedback on the
// option on screen. The decider's ★ chooses; anyone else's is a vote.
//
// Feedback is one mode: it starts recording (the board holds the microphone and transcribes), the pencil is on over
// the option's screen, and one bar carries the time, the pencil, Undo, a note, Cancel and Send. Strokes are kept in
// fractions of the screen (so they survive any layout), with the option they were on and their times. Feedback plays
// back in a compact player whose ticks are the marks; the marks draw over the prototype as they were drawn. The
// transcript waits behind a disclosure. renderSketch is how the board renders a mark's composite (src/render.ts).

const SVG = (d) => `<svg viewBox="0 0 24 24" aria-hidden="true">${d}</svg>`
const STROKE = (d, w = 1.8) => `<path d="${d}" fill="none" stroke="currentColor" stroke-width="${w}" stroke-linecap="round" stroke-linejoin="round"/>`
const ICON = {
  bubble: SVG(STROKE('M5.5 5.5h13a2 2 0 0 1 2 2v7.5a2 2 0 0 1-2 2H11l-4.5 3.5V17h-1a2 2 0 0 1-2-2V7.5a2 2 0 0 1 2-2Z')),
  mic: SVG(STROKE('M12 3.8a2.7 2.7 0 0 1 2.7 2.7v5.3a2.7 2.7 0 0 1-5.4 0V6.5A2.7 2.7 0 0 1 12 3.8Z') + STROKE('M6.5 11.5a5.5 5.5 0 0 0 11 0M12 17v3.2')),
  back: SVG(STROKE('M14.5 5.5 8 12l6.5 6.5', 2.2)),
  x: SVG(STROKE('M7 7l10 10M17 7 7 17', 2)),
  prev: SVG(STROKE('M14.5 6 8.5 12l6 6', 2.2)),
  next: SVG(STROKE('M9.5 6l6 6-6 6', 2.2)),
  send: SVG(STROKE('M12 19V5.5M6.5 11 12 5.5l5.5 5.5', 2)),
  pencil: SVG(STROKE('M15.2 5.3l3.5 3.5M4.5 19.5l1-4.3L16 4.7a1.6 1.6 0 0 1 2.3 0l1 1a1.6 1.6 0 0 1 0 2.3L8.8 18.5z')),
  undo: SVG(STROKE('M9 14 4.5 9.5 9 5') + STROKE('M4.5 9.5h9.5a5.5 5.5 0 0 1 0 11H11')),
  text: SVG(STROKE('M5 7V5.5h14V7M12 5.5v13M9.5 18.5h5')),
  chev: SVG(STROKE('M9.5 6.5 15 12l-5.5 5.5', 2)),
  play: SVG('<path d="M8 5.6v12.8c0 .8.9 1.3 1.6.9l10-6.4c.6-.4.6-1.3 0-1.7l-10-6.4C8.9 4.3 8 4.8 8 5.6Z" fill="currentColor"/>'),
  pause: SVG('<rect x="6.5" y="5" width="4" height="14" rx="1.2" fill="currentColor"/><rect x="13.5" y="5" width="4" height="14" rx="1.2" fill="currentColor"/>'),
}
const esc = (s) => String(s ?? '').replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]))
const el = (html) => { const t = document.createElement('template'); t.innerHTML = html.trim(); return t.content.firstElementChild }
const clock = (s) => `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`
const msClock = (ms) => clock(Math.floor(ms / 1000))
const reducedMotion = () => matchMedia('(prefers-reduced-motion: reduce)').matches
const INK = '#ff3b30'
const SCALE = 10000
/** Hold this key to draw (release to use the prototype again); tap STICKY_KEY for a drawing mode that stays on. */
const DRAW_KEY = 'Shift'
const DRAW_GLYPH = '⇧'
const STICKY_KEY = 'd'
/** No keyboard to hold a key on: the pencil is a toggle instead. */
const TOUCH = () => matchMedia('(hover: none)').matches
/**
 * One keyboard map for decisions, on the board and on 4790. The viewer owns options and view keys; the board's keys
 * are caught first.
 */
const KEYMAP = (board) => [
  ['Options', [['← →  J K', 'Previous or next option'], ['↑ ↓', 'Previous or next group'], ['1–9', 'Option by number'], ['P  ↩', 'Pick or unpick']]],
  ['Decisions', [['[  ]', 'Previous or next open decision'], ...(board ? [['Esc', 'Back to Decisions']] : [])]],
  ['Feedback', [['F', 'Record feedback'], ['Hold ⇧', 'Point (a fading laser)'], ['D', 'Draw (ink) until D or Esc'], ['⌘Z', 'Undo the last mark'], ['S', 'Send drafts']]],
  ['View', [[',', 'Settings'], ['T', 'Appearance'], ['M', 'Reduce Motion'], ['Space', 'Replay'], ['?', 'Shortcuts']]],
]
const typing = (e) => !!e.target?.closest?.('input, textarea, select, [contenteditable]')
const FONT = 'system-ui, -apple-system, sans-serif'
const MONO = 'ui-monospace, SFMono-Regular, Menlo, monospace'

const CSS = `
html.pv-board .pv-rec { display: none; }
.pv-dhead { display: grid; gap: 8px; margin: 0 0 16px; padding: 0 0 16px; box-shadow: inset 0 -.5px 0 var(--pv-sep); }
.pv-dtop { display: flex; align-items: center; gap: 8px; min-height: 24px; }
.pv-did { flex: 1; font: 500 12.5px/18px ${FONT}; font-variant-numeric: tabular-nums; letter-spacing: -.01em; color: var(--pv-label2); }
.pv-panel .pv-dx { display: grid; place-items: center; width: 26px; height: 26px; margin-right: -4px; border-radius: 6px; background: transparent; color: var(--pv-label2); }
.pv-panel .pv-dx:hover { background: var(--pv-fill); color: var(--pv-label); }
.pv-dx svg { width: 14px; height: 14px; }
.pv-dq { font: 600 17px/22px ${FONT}; letter-spacing: -.015em; color: var(--pv-label); }
.pv-dd { font: 400 13px/18px ${FONT}; color: var(--pv-label2); margin-top: -2px; }
.pv-dstat { display: flex; align-items: center; gap: 6px; min-height: 24px; font: 500 12px/16px ${FONT}; color: var(--pv-label2); }
.pv-dstat-label { min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.pv-dsel { appearance: none; -webkit-appearance: none; border: 0; margin: 0; flex: none; height: 24px; padding: 0 21px 0 8px; border-radius: 6px; background: var(--pv-fill) url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 12 12'%3E%3Cpath d='M3 4.5 6 7.5l3-3' fill='none' stroke='gray' stroke-width='1.5' stroke-linecap='round' stroke-linejoin='round'/%3E%3C/svg%3E") no-repeat right 6px center/11px 11px; box-shadow: inset 0 0 0 1px var(--pv-sep); color: var(--pv-label); font: 500 12px/24px ${FONT}; cursor: pointer; }
.pv-dsel:focus-visible { outline: 2px solid var(--pv-blue); outline-offset: 1px; }
.pv-sheet .pv-dhead { margin: 4px 4px 14px; padding: 0 0 14px; }
.pv-btags { display: flex; flex-wrap: wrap; gap: 4px; margin-top: 3px; }
.pv-btag { font: 600 11px/16px ${FONT}; padding: 0 6px; border-radius: 6px; white-space: nowrap; }
.pv-btag.sugg { color: #34c759; background: rgba(52, 199, 89, .16); }
.pv-btag.chosen { color: var(--pv-star); background: color-mix(in srgb, var(--pv-star) 16%, transparent); }
.pv-fbacts { margin-left: 0 !important; display: contents; }
.pv-act.pv-on { background: var(--pv-blue); color: #fff; }
.pv-bbox { display: grid; gap: 10px; }
.pv-bbox:empty { display: none; }
.pv-panel > .pv-bbox { margin: 14px 0 0; }
.pv-bdot { width: 8px; height: 8px; border-radius: 50%; background: #ff453a; animation: pv-bdot 1s ease-in-out infinite alternate; }
@keyframes pv-bdot { to { opacity: .35; } }
@media (prefers-reduced-motion: reduce) { .pv-bdot { animation: none; } }
.pv-btime { font: 600 14px/20px ${MONO}; color: var(--pv-label); font-variant-numeric: tabular-nums; }

/* Feedback: who and when, a note, then the player */
.pv-bfb { display: grid; gap: 16px; }
.pv-bfi { display: grid; gap: 4px; font: 14px/20px ${FONT}; color: var(--pv-label); }
.pv-bfh { font-size: 12px; line-height: 16px; color: var(--pv-label2); }
.pv-bfh b { color: var(--pv-label); font-weight: 600; }
/* Previous and next open decision, under the question */
.pv-dnav { display: flex; align-items: stretch; gap: 0; margin-top: 2px; border-radius: 8px; background: color-mix(in srgb, var(--pv-label) 4%, transparent); box-shadow: inset 0 0 0 1px var(--pv-sep); overflow: hidden; font: 450 12.5px/18px ${FONT}; color: var(--pv-label2); }
:is(.pv-panel, .pv-sheet) .pv-dnb { all: unset; box-sizing: border-box; display: flex; align-items: center; gap: 5px; min-width: 0; min-height: 34px; padding: 0 10px 0 8px; cursor: pointer; color: var(--pv-label); -webkit-tap-highlight-color: transparent; }
:is(.pv-panel, .pv-sheet) .pv-dnb:not(.next) { flex: 0 0 auto; border-right: 1px solid var(--pv-sep); }
:is(.pv-panel, .pv-sheet) .pv-dnb.next { flex: 1 1 0%; padding: 0 8px 0 10px; justify-content: space-between; text-align: left; }
:is(.pv-panel, .pv-sheet) .pv-dnb:hover { background: var(--pv-fill); }
:is(.pv-panel, .pv-sheet) .pv-dnb:disabled { flex: 0 0 32px; padding: 0; justify-content: center; color: var(--pv-label3); cursor: default; background: none; }
.pv-dnb:focus-visible { outline: 2px solid var(--pv-blue); outline-offset: -2px; }
.pv-dnb svg { flex: none; width: 14px; height: 14px; color: var(--pv-label3); }
.pv-dnb span { display: flex; align-items: baseline; gap: 6px; min-width: 0; }
.pv-dnb-q { min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-style: normal; }
.pv-dnb:not(.next) .pv-dnb-q { display: none; }
.pv-dnav:has(.next:disabled) .pv-dnb:not(.next) { flex: 1 1 0%; }
.pv-dnav:has(.next:disabled) .pv-dnb:not(.next) .pv-dnb-q { display: inline; }
.pv-dnb b { flex: none; font-weight: 600; font-variant-numeric: tabular-nums; }
.pv-dnc { margin-left: auto; flex: none; color: var(--pv-label3); font-variant-numeric: tabular-nums; white-space: nowrap; }
/* The shortcut overlay */
.pv-bkeys { position: fixed; z-index: 2147483004; inset: 0; display: grid; place-items: center; background: rgba(0, 0, 0, .35); opacity: 0; pointer-events: none; transition: opacity .25s; }
.pv-bkeys.on { opacity: 1; pointer-events: auto; }
.pv-bkeys-in { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 18px 28px; max-width: min(640px, calc(100vw - 32px)); max-height: calc(100vh - 48px); overflow: auto; box-sizing: border-box; padding: 20px 22px; border-radius: 20px;
  background: var(--pv-pill, rgba(44, 44, 46, .92)); box-shadow: var(--pv-shadow), inset 0 0 0 .5px var(--pv-pill-edge); -webkit-backdrop-filter: blur(24px) saturate(1.8); backdrop-filter: blur(24px) saturate(1.8); color: var(--pv-label); font: 13.5px/20px ${FONT}; }
.pv-bkeys h5 { margin: 0 0 6px; font: 600 12px/16px ${FONT}; color: var(--pv-label2); }
.pv-bkr { display: flex; justify-content: space-between; align-items: baseline; gap: 14px; padding: 2px 0; }
.pv-bkeys kbd { font: 600 12px/18px ${MONO}; color: var(--pv-label); white-space: nowrap; }
@media (max-width: 560px) { .pv-bkeys-in { grid-template-columns: 1fr; } }
.pv-draft { margin-left: 6px; padding: 0 5px; border-radius: 4px; font: 600 10.5px/15px ${FONT}; color: var(--pv-label2); box-shadow: inset 0 0 0 1px var(--pv-sep); }
.pv-act.pv-sendall { background: var(--pv-blue); color: #fff; }
.pv-pill .pv-sendpill { display: inline-flex; align-items: center; gap: 3px; width: auto; min-width: 36px; padding: 0 10px 0 8px; background: var(--pv-blue); color: #fff; font: 600 14px/36px ${FONT}; }
.pv-pill .pv-sendpill svg { width: 15px; height: 15px; }
.pv-pill .pv-sendpill[hidden] { display: none; }
.pv-bfi p { margin: 0; }
.pv-bfi video { width: 100%; max-height: 220px; border-radius: 10px; }
.pv-bfi > a > img { max-width: 100%; border-radius: 10px; }

/* The player: play, a thin track with a tick per mark, the time */
.pv-pl { display: flex; align-items: center; gap: 10px; height: 36px; min-width: 0; }
:is(.pv-bfb, .pv-skbar) .pv-plb { all: unset; box-sizing: border-box; flex: none; display: grid; place-items: center; width: 32px; height: 32px; border-radius: 16px; background: var(--pv-fill); color: var(--pv-label); cursor: pointer; -webkit-tap-highlight-color: transparent; }
.pv-plb svg { width: 15px; height: 15px; }
.pv-plb:active { opacity: .6; }
.pv-plb:focus-visible { outline: 2px solid var(--pv-blue); outline-offset: 2px; }
.pv-pls { position: relative; flex: 1; min-width: 60px; height: 28px; cursor: pointer; touch-action: none; -webkit-tap-highlight-color: transparent; }
.pv-plr { position: absolute; left: 0; right: 0; top: 50%; height: 3px; margin-top: -1.5px; border-radius: 1.5px; background: var(--pv-fill2); overflow: hidden; }
.pv-plf { position: absolute; left: 0; top: 0; bottom: 0; width: 0; background: var(--pv-label); }
.pv-plk { position: absolute; top: 50%; width: 3px; height: 9px; margin: -4.5px 0 0 -1.5px; border-radius: 1.5px; background: ${INK}; pointer-events: none; }
.pv-plt { flex: none; min-width: 32px; text-align: right; font: 500 12px/16px ${MONO}; color: var(--pv-label2); font-variant-numeric: tabular-nums; }
.pv-plline { font: 13px/18px ${FONT}; color: var(--pv-label2); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.pv-plline:empty { display: none; }
.pv-bnote { white-space: pre-wrap; }
:is(.pv-bfb) .pv-pltx { all: unset; justify-self: start; display: inline-flex; align-items: center; gap: 2px; font: 500 12px/20px ${FONT}; color: var(--pv-label2); cursor: pointer; }
.pv-pltx svg { width: 12px; height: 12px; transition: transform .25s cubic-bezier(.32, .72, 0, 1); }
.pv-pltx[aria-expanded="true"] svg { transform: rotate(90deg); }
.pv-pltx:focus-visible { outline: 2px solid var(--pv-blue); outline-offset: 2px; border-radius: 4px; }
.pv-pltxt { font: 13.5px/20px ${FONT}; color: var(--pv-label2); }
.pv-pltxt[hidden] { display: none; }

/* The canvas over the option's screen, the floating bar and its one quiet line */
.pv-sk { position: fixed; z-index: 10; left: 0; top: 0; width: 0; height: 0; opacity: 0; pointer-events: none; touch-action: none; transition: opacity .25s; }
.pv-sk.on { opacity: 1; }
html.pv-drawing .pv-sk { pointer-events: auto; cursor: crosshair; }
html.pv-composing .pv-pill, html.pv-sk-play .pv-pill { opacity: 0 !important; pointer-events: none !important; }
.pv-skbar, .pv-skcap, .pv-sknote { position: fixed; z-index: 2147483000; left: 50%; transform: translateX(-50%); opacity: 0; pointer-events: none; transition: opacity .25s, translate .25s cubic-bezier(.32, .72, 0, 1); translate: 0 8px; }
.pv-skbar.on, .pv-sknote.on { opacity: 1; translate: 0 0; pointer-events: auto; }
.pv-skbar { display: flex; align-items: center; gap: 2px; height: 44px; padding: 0 4px; border-radius: 22px; box-sizing: border-box; white-space: nowrap;
  background: var(--pv-pill, rgba(44, 44, 46, .9)); box-shadow: var(--pv-shadow), inset 0 0 0 .5px var(--pv-pill-edge); color: var(--pv-label);
  -webkit-backdrop-filter: blur(24px) saturate(1.8); backdrop-filter: blur(24px) saturate(1.8); font: 600 15px/20px ${FONT}; user-select: none; -webkit-user-select: none; }
.pv-skbar > button { all: unset; box-sizing: border-box; display: grid; place-items: center; min-width: 36px; height: 36px; border-radius: 18px; color: var(--pv-label); cursor: pointer; -webkit-tap-highlight-color: transparent; }
.pv-skbar > button svg { width: 20px; height: 20px; }
.pv-skbar > button:active { background: var(--pv-fill); }
.pv-skbar > button:disabled { color: var(--pv-label3); cursor: default; background: none; }
.pv-skbar > button:focus-visible { outline: 2px solid var(--pv-blue); outline-offset: -2px; }
.pv-skbar > button[aria-pressed="true"] { color: var(--pv-blue); }
.pv-skbar > .pv-skgo { padding: 0 14px; background: var(--pv-blue); color: #fff; margin-left: 2px; }
.pv-skbar > .pv-skgo:disabled { background: var(--pv-fill); color: var(--pv-label3); }
.pv-skbar > .pv-skgo:active { background: var(--pv-blue); opacity: .8; }
.pv-skbar .pv-pl { width: min(300px, calc(100vw - 96px)); padding-left: 2px; }
.pv-tap { position: fixed; z-index: 2147482999; width: 34px; height: 34px; margin: -17px 0 0 -17px; border-radius: 50%; pointer-events: none;
  box-shadow: 0 0 0 2px rgba(255, 255, 255, .9), 0 0 0 4px rgba(0, 136, 255, .55); background: rgba(0, 136, 255, .25); animation: pv-tap .6s cubic-bezier(.2, .9, .25, 1) forwards; }
@keyframes pv-tap { from { transform: scale(.4); opacity: 1; } to { transform: scale(1.3); opacity: 0; } }
@media (prefers-reduced-motion: reduce) { .pv-tap { animation-duration: .01s; animation-delay: .5s; } }
.pv-skhint { padding: 0 8px; font: 500 12.5px/20px ${FONT}; color: var(--pv-label2); }
html.pv-drawing .pv-skhint { color: var(--pv-blue); }
.pv-skrec { display: flex; align-items: center; gap: 6px; padding: 0 6px 0 10px; }
.pv-skrec.wait { opacity: .45; }
.pv-skcap { max-width: min(480px, calc(100vw - 32px)); box-sizing: border-box; padding: 6px 12px; border-radius: 14px; text-align: center;
  background: rgba(0, 0, 0, .6); color: rgba(255, 255, 255, .85); font: 500 14px/20px ${FONT}; -webkit-backdrop-filter: blur(20px); backdrop-filter: blur(20px);
  white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.pv-skcap.on { opacity: 1; translate: 0 0; }
.pv-sknote { width: min(360px, calc(100vw - 24px)); height: 44px; border-radius: 22px; background: var(--pv-pill, rgba(44, 44, 46, .9)); box-shadow: var(--pv-shadow), inset 0 0 0 .5px var(--pv-pill-edge);
  -webkit-backdrop-filter: blur(24px) saturate(1.8); backdrop-filter: blur(24px) saturate(1.8); }
.pv-sknote input { all: unset; box-sizing: border-box; width: 100%; height: 44px; padding: 0 16px; color: var(--pv-label); font: 16px/20px ${FONT}; }
.pv-sknote input::placeholder { color: var(--pv-label3); }
html.pv-phone .pv-skbar { bottom: var(--pv-pill-bottom, 8px); }
html.pv-phone .pv-skcap { bottom: calc(var(--pv-pill-bottom, 8px) + 54px); }
html.pv-phone .pv-sknote { top: calc(env(safe-area-inset-top, 0px) + 10px); }
html.pv-desktop .pv-skbar { top: 14px; left: var(--pv-sk-x, 50%); }
html.pv-desktop .pv-sknote { top: 66px; left: var(--pv-sk-x, 50%); }
html.pv-desktop .pv-skcap { top: 66px; left: var(--pv-sk-x, 50%); }
html.pv-desktop .pv-sknote.on ~ .pv-skcap { top: 118px; }
@media (prefers-reduced-motion: reduce) { .pv-skbar, .pv-skcap, .pv-sknote { translate: none !important; } .pv-pltx svg { transition: none; } }
`

/** A link to the board when this page is hosted and framed by it; null on the tailnet. */
export function boardLink(viewer) {
  if (window.__boardHosted && window.parent !== window) return new BoardLink(viewer)
  // Served on Kit's Mac (prototypes/picks/server.ts) for a page with a board decision: the same viewer, with this
  // page in the board page's place (board-local.js) and the server's relay holding the sign-in.
  if (!window.__boardHosted && window.parent === window && window.__boardRelay?.decision) return new BoardLink(viewer, window.__boardRelay)
  return null
}

class BoardLink {
  constructor(viewer, relay = null) {
    this.v = viewer
    this.relay = relay
    if (relay) {
      // Messages for the board wait for the local host to load; it answers through receive().
      this.queue = []
      import('./board-local.js').then(({ LocalHost }) => {
        this.host = new LocalHost(this, relay)
        for (const m of this.queue.splice(0)) this.host.receive(m)
      }).catch(() => this.v.toast('Couldn’t reach the board'))
    }
    this.state = null
    this.sent = null
    this.rec = null // { seconds, said, hearing } while the board records
    this.items = []
    document.documentElement.classList.add('pv-board')
    document.head.append(el(`<style>${CSS}</style>`))
    this.head = el('<div class="pv-dhead"></div>')
    this.box = el('<div class="pv-bbox"><div class="pv-bfb"></div></div>')
    this.list = this.box.querySelector('.pv-bfb')
    this.sk = new Sketch(this)
    this.pb = new Playback(this)
    addEventListener('message', (e) => this.onMessage(e))
    addEventListener('keydown', (e) => this.onBoardKey(e), true)
    // Escape the viewer doesn't use closes the decision.
    addEventListener('keydown', (e) => this.onKey(e))
    this.head.addEventListener('change', (e) => { if (e.target.matches('.pv-dsel')) this.post({ type: 'pv:status', status: e.target.value }) })
    this.pb.attach(this.box)
    this.pb.attach(this.sk.bar)
    const watch = new MutationObserver(() => this.place())
    watch.observe(this.v.panel, { childList: true })
    watch.observe(this.v.sheet.querySelector('.pv-body'), { childList: true })
    // The pill gains Feedback beside ★: straight into recording and drawing on the option on screen.
    const btn = document.createElement('button')
    btn.className = 'pv-btn pv-fb'
    btn.type = 'button'
    btn.setAttribute('aria-label', 'Feedback')
    btn.innerHTML = ICON.bubble
    btn.addEventListener('click', (e) => { e.stopPropagation(); if (!this.v.dragged) this.sk.compose() })
    this.v.pill.querySelector('.pv-pick')?.after(btn)
    // …and, with drafts waiting, Send: one tap hands them to the coordinator.
    this.sendPill = document.createElement('button')
    this.sendPill.className = 'pv-btn pv-sendpill'
    this.sendPill.type = 'button'
    this.sendPill.hidden = true
    this.sendPill.addEventListener('click', (e) => { e.stopPropagation(); if (!this.v.dragged) this.post({ type: 'pv:send' }) })
    btn.after(this.sendPill)
    const o = this.v.options
    this.post({ type: 'pv:ready', inline: true, key: this.v.cfg.key, title: this.v.cfg.title, current: this.key(this.v.option), options: o.map((x) => ({ option: this.key(x), letter: x.letter ?? null, name: x.name, note: this.v.blurb(x) })) })
    this.place()
  }
  post(m) {
    if (!this.relay) { window.parent.postMessage(m, '*'); return }
    if (this.host) this.host.receive(m); else this.queue.push(m)
  }
  /** The local host's replies, as if from the board page. */
  receive(m) { this.onMessage({ source: window.parent, data: m }) }
  /**
   * The prototype's own state, for its decision (viewer.report): { kind: 'picks', summary: 'Solid: chat, pin · Cut: …',
   * data }. Debounced per kind; sent once the board has answered (a page made ready before it was opened waits), and
   * never twice unchanged. It lands as the person's note, a draft until they Send.
   */
  report(r) {
    if (!r || typeof r.kind !== 'string' || !r.kind || typeof r.summary !== 'string' || !r.summary.trim()) return false
    this.reports ??= new Map()
    this.reports.set(r.kind, { kind: r.kind, summary: r.summary.trim(), data: r.data ?? null })
    clearTimeout(this.reportTimer)
    this.reportTimer = setTimeout(() => this.flushReports(), r.now ? 0 : 1200)
    return true
  }
  flushReports() {
    if (!this.state || !this.reports) return
    this.reported ??= new Map()
    for (const [kind, r] of this.reports) {
      this.reports.delete(kind)
      const json = JSON.stringify(r)
      if (this.reported.get(kind) === json) continue
      this.reported.set(kind, json)
      this.post({ type: 'pv:report', ...r })
    }
  }
  /** Decision options are stored by letter; a viewer option matches by its letter, else its id. */
  key(o) { return o ? String(o.letter ?? o.id) : null }
  /** What people see: the option's place in the decision (1, 2, 3…), once the board has said; else null. */
  number(o) {
    const i = this.state?.options?.indexOf(this.key(o)) ?? -1
    return i >= 0 ? i + 1 : null
  }

  onMessage(e) {
    if (e.source !== window.parent) return
    const m = e.data
    if (!m || typeof m !== 'object') return
    if (m.type === 'board:state') {
      if (m.chrome === false) this.v.setEmbed?.(true)
      const was = JSON.stringify(this.state)
      this.state = m
      if (this.reports?.size) this.flushReports()
      const n = m.drafts ?? 0
      this.sendPill.hidden = !n
      this.sendPill.innerHTML = `${ICON.send}${n}`
      this.sendPill.setAttribute('aria-label', `Send ${n}`)
      if (JSON.stringify(m) !== was) { this.v.render(); this.place(true) }
    }
    if (m.type === 'board:select') {
      const i = this.v.options.findIndex((o) => this.key(o) === m.option)
      if (i >= 0 && i !== this.v.index) this.v.go(i, { from: 'sheet' })
    }
    if (m.type === 'board:arrive') this.v.arrive?.(Math.sign(m.direction) || 0)
    if (m.type === 'board:toast') this.v.toast(m.text, !!m.star)
    // Keys pressed while the board page has the focus.
    if (m.type === 'board:key') {
      if (m.key === 'Shift') this.sk.hold(!!m.down)
      else if (m.down && (m.key === 'd' || m.key === 'D') && this.sk.mode === 'compose') this.sk.togglePen()
      else if (m.down && (m.key === 'f' || m.key === 'F') && this.sk.mode !== 'compose') this.sk.compose()
      else if (m.down && m.key === '?') this.toggleKeys(!this.keysOpen)
    }
    // Recording is the one way in now (text notes went with the note field).
    if (m.type === 'board:compose') this.sk.compose()
    if (m.type === 'board:rec') {
      const was = !!this.rec
      this.rec = m.on ? { seconds: m.seconds ?? 0, said: m.said ?? '', hearing: m.hearing ?? '' } : null
      if (m.error) this.v.toast(m.error)
      this.sk.recChanged(was)
    }
    if (m.type === 'board:sent') this.sk.sent(m)
    if (m.type === 'board:setting') this.v.applySetting?.(m.id, m.value)
    if (m.type === 'board:quick') this.v.runQuick?.()
  }
  /** The page's settings for the board's panel, once per change. */
  syncSettings() {
    if (!this.v.embed || !this.v.settingsData) return
    const data = this.v.settingsData()
    const json = JSON.stringify(data)
    if (json === this.settingsSent) return
    this.settingsSent = json
    this.post({ type: 'pv:settings', ...data })
  }
  onKey(e) {
    if (this.sk.mode === 'compose' && !e.defaultPrevented) {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'z' && !e.target.closest?.('input')) { e.preventDefault(); this.sk.undo(); return }
      if (e.key === 'Escape' && !e.target.closest?.('input')) { e.preventDefault(); if (this.sk.empty) this.sk.cancel(); return }
    }
    if (e.defaultPrevented || e.metaKey || e.ctrlKey || e.altKey) return
    if (e.target.closest?.('[contenteditable],input,textarea,select')) return
    if (this.v.isPhone && this.v.sheetOpen) return
    if (this.sk.mode === 'compose') return
    if (e.key === 'Escape') { e.preventDefault(); if (!this.rec) this.post({ type: 'pv:back' }) }
  }

  // ───────── the viewer's hooks ─────────
  isPicked(o) { return !!this.state && this.state.mine === this.key(o) }
  pick(o) {
    const on = !this.isPicked(o)
    // Shown at once; the board's state confirms it.
    this.state = { ...(this.state ?? { votes: [] }), mine: on ? this.key(o) : null }
    this.post({ type: 'pv:pick', option: on ? this.key(o) : null })
    const verb = this.state.isDecider === false ? 'Voted for' : 'Picked'
    this.v.toast(on ? `${verb} ${this.v.label(o)}` : this.state.isDecider === false ? 'Vote removed' : 'Pick removed', on)
    this.v.render()
    return on
  }
  pickLabel(o, picked) {
    const name = esc(this.v.num?.(o) ?? o.letter ?? o.name)
    if (this.state?.isDecider === false) return picked ? 'Voted' : `Vote for ${name}`
    return picked ? 'Picked' : `Pick ${name}`
  }
  /** Tells the board which option is on screen, once per change. */
  sync() {
    const k = this.key(this.v.option)
    if (k === this.sent) return
    this.sent = k
    this.sk?.log?.add('option', { option: k })
    this.post({ type: 'pv:option', option: k })
    queueMicrotask(() => this.drawList())
  }
  /** Under an option in the rail and the sheet: Suggested, Chosen, and "Kit ★ · Ryan 👍". */
  tallyHTML(o) {
    const s = this.state
    if (!s) return ''
    const k = this.key(o)
    const tags = [
      s.suggested === k && !s.chosen ? '<span class="pv-btag sugg">Suggested</span>' : '',
      s.chosen === k && s.mine !== k ? '<span class="pv-btag chosen">Chosen</span>' : '',
    ].join('')
    const votes = (s.votes ?? []).filter((v) => v.option === k)
    return `${tags ? `<span class="pv-btags">${tags}</span>` : ''}${votes.length ? `<span class="pv-opt-b pv-tally">${votes.map((v) => `${esc(v.name)}${v.decider ? ' ★' : ' 👍'}`).join(' · ')}</span>` : ''}`
  }
  /** One Feedback button beside Pick: recording, the pencil and a note live in its mode. */
  actionsHTML() {
    const on = this.sk?.mode === 'compose'
    // Drafts (picks, notes, feedback) wait here until Send hands them to the coordinator.
    const n = this.state?.drafts ?? 0
    return `<span class="pv-fbacts"><button class="pv-act ${on ? 'pv-on' : ''}" type="button" data-act="board-feedback" aria-pressed="${on}" aria-keyshortcuts="F">${ICON.bubble}Feedback</button>${n ? `<button class="pv-act pv-sendall" type="button" data-act="board-send" title="Hand your drafts to the coordinator">${ICON.send}Send ${n}</button>` : ''}</span>`
  }
  sheetHTML() {
    if (this.relay) return `<div class="pv-gap"></div><div class="pv-group"><div class="pv-actions"><a class="pv-act" href="${esc(`${this.relay.board}/decisions/${this.relay.decision}`)}" target="_blank" rel="noopener">${ICON.back}Open on Board</a></div></div>`
    return `<div class="pv-gap"></div><div class="pv-group"><div class="pv-actions"><button class="pv-act" type="button" data-act="board-back">${ICON.back}Decisions</button></div></div>`
  }
  act(name, options) {
    if (name === 'board-send') this.post({ type: 'pv:send' })
    else if (name === 'board-prev' || name === 'board-next') this.nav(name === 'board-next' ? 1 : -1, options)
    else if (name === 'board-feedback') { if (this.sk.mode === 'compose') { if (this.sk.empty) this.sk.cancel() } else this.sk.compose() }
    else if (name === 'board-back') this.post({ type: 'pv:back' })
  }
  /** Old boards opened their own sheet; the viewer composes in place now. */
  feedback() { this.sk.compose() }

  // ───────── the panel: header and feedback ─────────
  /** The decision's header and the feedback on the option on screen. */
  /** ‹ D-21     3 of 9 open     D-23 · In-app browser › — the open decisions, newest first. */
  navHTML() {
    const n = this.state?.nav
    if (!n || n.count < 2) return ''
    const side = (to, dir) => `<button class="pv-dnb ${dir > 0 ? 'next' : ''}" type="button" data-act="${dir > 0 ? 'board-next' : 'board-prev'}" ${to ? `title="${esc(`${to.id} · ${to.title || to.question}`)}"` : 'disabled'} aria-label="${dir > 0 ? 'Next' : 'Previous'} decision${to ? `: ${esc(to.id)}` : ''}" aria-keyshortcuts="${dir > 0 ? ']' : '['}">${dir < 0 ? ICON.prev : ''}${to ? `<span><b>${esc(to.id)}</b><em class="pv-dnb-q">${esc(to.title || to.question)}</em></span>` : ''}${dir > 0 ? ICON.next : ''}</button>`
    return `<div class="pv-dnav">${side(n.prev, -1)}${side(n.next, 1)}</div>`
  }
  /** The previous or next open decision: on the board, its page; on 4790, its prototype here. */
  nav(dir, { animate = true } = {}) {
    const n = this.state?.nav
    const to = dir > 0 ? n?.next : n?.prev
    if (!to) { this.v.toast(dir > 0 ? 'No next decision' : 'No previous decision'); return }
    this.post({ type: 'pv:nav', dir, animate })
  }
  /** The keys, all of them, over the page. */
  toggleKeys(on) {
    if (!this.keysEl) {
      this.keysEl = el('<div class="pv-bkeys" role="dialog" aria-label="Keyboard shortcuts"></div>')
      this.keysEl.addEventListener('click', () => this.toggleKeys(false))
      document.body.append(this.keysEl)
    }
    if (on) this.keysEl.innerHTML = `<div class="pv-bkeys-in">${KEYMAP(!this.relay).map(([title, rows]) => `<div class="pv-bkg"><h5>${esc(title)}</h5>${rows.map(([k, t]) => `<div class="pv-bkr"><span>${esc(t)}</span><kbd>${esc(k)}</kbd></div>`).join('')}</div>`).join('')}</div>`
    this.keysOpen = on
    this.keysEl.classList.toggle('on', on)
  }
  /** The board's keys, ahead of the viewer's (so F, N and S aren't option letters here). Ignored while typing. */
  onBoardKey(e) {
    // Embedded, the board's page has these keys (the viewer forwards them).
    if (this.v.embed && this.sk.mode !== 'compose') return
    if (e.defaultPrevented || e.metaKey || e.ctrlKey || e.altKey || typing(e)) return
    const stop = () => { e.preventDefault(); e.stopImmediatePropagation() }
    if (this.keysOpen) { if (e.key === 'Escape' || e.key === '?') { stop(); this.toggleKeys(false) } return }
    if (this.sk.mode === 'compose') return
    const k = e.key
    if (k === '[' || k === ']') { stop(); this.nav(k === ']' ? 1 : -1, { animate: false }) }
    else if (k === 'f' || k === 'F') { stop(); this.sk.compose() }
    else if (k === 's' || k === 'S') { stop(); if (this.state?.drafts) this.post({ type: 'pv:send' }); else this.v.toast('Nothing to send') }
    else if (k === '?') { stop(); this.toggleKeys(true) }
  }
  drawHead() {
    const d = this.state?.decision
    if (!d) { this.head.innerHTML = ''; return }
    const html = `<div class="pv-dtop"><span class="pv-did">${esc([d.id, d.feature, d.round ? `Round ${d.round}` : ''].filter(Boolean).join(' · '))}</span>${this.v.isPhone || this.relay ? '' : `<button class="pv-dx" type="button" data-act="board-back" aria-label="Close" aria-keyshortcuts="Escape">${ICON.x}</button>`}</div>
      <div class="pv-dq">${esc(d.title || d.question)}</div>${d.title ? `<div class="pv-dd">${esc(d.question)}</div>` : ''}
      <div class="pv-dstat"><select class="pv-dsel" aria-label="Status">${(d.statuses ?? []).map((s) => `<option value="${esc(s.id)}" ${s.id === d.status ? 'selected' : ''}>${esc(s.label)}</option>`).join('')}</select>${d.label ? `<span class="pv-dstat-label">${esc(d.label)}</span>` : ''}${this.state.nav?.count > 1 ? `<span class="pv-dnc">${this.state.nav.pos} of ${this.state.nav.count} open</span>` : ''}</div>${this.navHTML()}`
    if (this.head._html !== html) { this.head.innerHTML = html; this.head._html = html }
  }
  drawList() {
    const k = this.key(this.v.option)
    // The option's feedback, and anything on the decision as a whole or on an option an earlier round had.
    const here = new Set(this.v.options.map((o) => this.key(o)))
    const items = (this.state?.feedback ?? []).filter((f) => f.option === k || f.option == null || !here.has(f.option))
    // The one playing stays in view while its replay moves between options.
    const playing = this.pb?.cur?.f
    if (playing && !items.some((f) => f.url === playing.url)) items.unshift((this.state?.feedback ?? []).find((f) => f.url === playing.url) ?? playing)
    this.items = items
    const html = items.map((f) => `<div class="pv-bfi"><span class="pv-bfh"><b>${esc(f.who)}</b> · ${esc(f.when)}${f.option && !here.has(f.option) ? ` · ${esc(f.option)}` : ''}${f.draft ? '<span class="pv-draft">Draft</span>' : ''}</span>${this.itemHTML(f)}</div>`).join('')
    if (this.list._html !== html) { this.list.innerHTML = html; this.list._html = html; this.pb.paint() }
  }
  itemHTML(f) {
    if (f.kind === 'note') return `<div>${f.html}</div>`
    if (f.annotation || f.kind === 'audio') {
      const an = f.annotation
      const said = an?.transcript?.map((s) => s.text).join(' ') ?? ''
      const open = this.pb.open.has(f.url)
      return `${an?.note ? `<div class="pv-bnote">${esc(an.note)}</div>` : ''}${this.pb.playerHTML(f)}<div class="pv-plline" data-line="${esc(f.url)}"></div>${said ? `<button class="pv-pltx" type="button" data-pl="tx" data-url="${esc(f.url)}" aria-expanded="${open}">Transcript${ICON.chev}</button><div class="pv-pltxt" ${open ? '' : 'hidden'}>${esc(said)}</div>` : ''}`
    }
    if (f.kind === 'video') return `<video controls playsinline preload="metadata" src="${esc(f.url)}"></video>`
    if (f.kind === 'image') return `<a href="${esc(f.url)}" target="_blank" rel="noopener"><img src="${esc(f.url)}" alt=""></a>`
    return `<a href="${esc(f.url)}" target="_blank" rel="noopener">${esc(f.title || 'Attachment')}</a>`
  }
  /** Puts the header at the top of the panel (or sheet) and the feedback under the option's actions. */
  place(redraw = false) {
    if (redraw) { this.drawHead(); this.drawList() }
    if (!this.head._html && this.state) this.drawHead()
    const root = this.v.isPhone ? this.v.sheet.querySelector('.pv-body') : this.v.panel
    if (!root) return
    if (this.head._html && root.firstElementChild !== this.head) root.prepend(this.head)
    const acts = root.querySelector('.pv-fbacts')
    const anchor = acts && (acts.parentElement.matches('.pv-pacts') ? acts.parentElement : acts)
    if (anchor && anchor.nextElementSibling !== this.box) anchor.after(this.box)
    this.pb?.paint()
  }
}

/** A drawing's clock, shaped like an <audio>: so a drawing replays in the same player. */
class Clock {
  constructor(ms) { this.duration = ms / 1000; this.t = 0; this.since = 0; this.paused = true; this.ended = false }
  get currentTime() {
    if (this.paused) return this.t
    const t = this.t + (performance.now() - this.since) / 1000
    if (t >= this.duration) { this.t = this.duration; this.paused = true; this.ended = true; return this.t }
    return t
  }
  set currentTime(v) { this.t = Math.max(0, Math.min(this.duration, v)); this.since = performance.now(); this.ended = false }
  play() { if (this.ended || this.t >= this.duration) this.t = 0; this.ended = false; this.paused = false; this.since = performance.now(); return Promise.resolve() }
  pause() { this.t = this.currentTime; this.paused = true }
}

/** A drawing on its own replays with its long pauses shortened to a second. */
function squeezed(an) {
  let shift = 0, last = 0
  const strokes = an.strokes.map((s) => {
    if (s.t0 - shift - last > 1000) shift = s.t0 - last - 1000
    last = s.t1 - shift
    return { ...s, t0: s.t0 - shift, t1: s.t1 - shift }
  })
  const at = (t) => { const i = an.strokes.findIndex((s) => s.t0 >= t); return i < 0 ? t : strokes[i].t0 + (t - an.strokes[i].t0) }
  return { ...an, strokes, marks: an.marks.map((m) => ({ ...m, t0: at(m.t0) })), duration: last + 600 }
}

/**
 * Feedback playback: one compact player per recording (or drawing). The sound lives here, not in the list's markup,
 * so the list can redraw under it. While a recording with strokes plays, its marks draw over the prototype; on a
 * phone the sheet steps aside and the floating bar becomes the player.
 */
class Playback {
  constructor(link) {
    this.link = link
    this.media = new Map() // url → <audio> or Clock
    this.ann = new Map() // url → the annotation it plays (a drawing's squeezed)
    this.cur = null // { f, src }
    this.open = new Set() // urls whose transcript is shown
  }
  annotation(f) {
    if (!f.annotation) return null
    let a = this.ann.get(f.url)
    if (!a || a.src !== f.annotation) { a = { src: f.annotation, an: f.kind === 'audio' ? f.annotation : squeezed(f.annotation) }; this.ann.set(f.url, a) }
    return a.an
  }
  source(f) {
    let s = this.media.get(f.url)
    if (!s) {
      if (f.kind === 'audio') {
        s = new Audio()
        s.preload = 'metadata'
        s.src = f.url
        s.addEventListener('loadedmetadata', () => this.paint())
      } else s = new Clock(this.annotation(f)?.duration ?? 0)
      this.media.set(f.url, s)
    }
    return s
  }
  /** Seconds: the recording's own length once known, else what the board measured. */
  length(f) {
    const s = this.media.get(f.url), an = this.annotation(f)
    return (s && Number.isFinite(s.duration) && s.duration > 0 ? s.duration : 0) || (an ? an.duration / 1000 : 0)
  }
  playerHTML(f) {
    const an = this.annotation(f), len = this.length(f) || 1
    const ticks = (an?.marks ?? []).map((m) => `<i class="pv-plk" style="left: ${Math.min(100, (m.t0 / 1000 / len) * 100).toFixed(2)}%"></i>`).join('')
    return `<div class="pv-pl" data-url="${esc(f.url)}"><button class="pv-plb" type="button" data-pl="toggle" aria-label="Play">${ICON.play}</button><div class="pv-pls" data-pl="scrub" role="slider" aria-label="Position" aria-valuemin="0"><span class="pv-plr"><span class="pv-plf"></span></span>${ticks}</div><span class="pv-plt"></span></div>`
  }
  item(url) { return this.cur?.f.url === url ? this.cur.f : this.link.items.find((f) => f.url === url) }

  /** Clicks, and drags on the track, wherever a player is (the panel, the sheet, the floating bar). */
  attach(root) {
    root.addEventListener('click', (e) => {
      const b = e.target.closest('[data-pl]')
      if (!b || b.dataset.pl === 'scrub') return
      e.stopPropagation()
      if (b.dataset.pl === 'toggle') this.toggle(b.closest('.pv-pl').dataset.url)
      if (b.dataset.pl === 'tx') {
        const open = !this.open.has(b.dataset.url)
        if (open) this.open.add(b.dataset.url); else this.open.delete(b.dataset.url)
        b.setAttribute('aria-expanded', String(open))
        b.nextElementSibling.hidden = !open
      }
    })
    // The sheet drags to dismiss: a drag on the track is the track's.
    for (const type of ['touchstart', 'mousedown']) root.addEventListener(type, (e) => { if (e.target.closest('.pv-pls')) e.stopPropagation() })
    root.addEventListener('pointerdown', (e) => {
      const track = e.target.closest('.pv-pls')
      if (!track) return
      e.stopPropagation()
      e.preventDefault()
      const url = track.closest('.pv-pl').dataset.url
      const to = (ev) => { const r = track.getBoundingClientRect(); this.seek(url, Math.min(1, Math.max(0, (ev.clientX - r.left) / r.width))) }
      try { track.setPointerCapture(e.pointerId) } catch {}
      to(e)
      const move = (ev) => to(ev)
      const up = () => { track.removeEventListener('pointermove', move); track.removeEventListener('pointerup', up); track.removeEventListener('pointercancel', up) }
      track.addEventListener('pointermove', move)
      track.addEventListener('pointerup', up)
      track.addEventListener('pointercancel', up)
    })
  }
  toggle(url) {
    const f = this.item(url)
    if (!f) return
    if (this.cur?.f.url === url && !this.cur.src.paused) { this.cur.src.pause(); this.paint(); return }
    this.play(f)
  }
  play(f) {
    if (this.cur && this.cur.f.url !== f.url) this.stop()
    if (this.link.sk.mode === 'compose') return
    const src = this.source(f)
    this.cur = { f, src }
    src.play()?.catch?.(() => {})
    const an = this.annotation(f)
    if (an && (an.strokes.length || an.transcript.length)) this.link.sk.play({ ...f, annotation: an }, src)
    this.loop()
  }
  seek(url, frac) {
    const f = this.item(url)
    if (!f) return
    const src = this.source(f)
    const len = this.length(f)
    if (len) src.currentTime = frac * len
    // Scrubbing another recording makes it the one playing (paused where it was put).
    if (this.cur?.f.url !== url) { this.stop(); this.cur = { f, src }; const an = this.annotation(f); if (an?.strokes.length) this.link.sk.play({ ...f, annotation: an }, src) }
    this.paint()
  }
  stop() {
    if (!this.cur) return
    this.cur.src.pause()
    this.cur = null
    this.link.sk.stopPlay()
    this.paint()
  }
  loop() {
    cancelAnimationFrame(this.raf)
    const tick = () => {
      this.paint()
      if (this.cur && !this.cur.src.paused) this.raf = requestAnimationFrame(tick)
    }
    tick()
  }
  /** Brings every player on screen up to date: position, time, play or pause, and the phrase being said. */
  paint() {
    const cur = this.cur
    // The panel's list may be between homes (the viewer redraws its sheet), so look in it as well as on the page.
    const all = (sel) => new Set([...document.querySelectorAll(sel), ...this.link.list.querySelectorAll(sel)])
    for (const pl of all('.pv-pl[data-url]')) {
      const url = pl.dataset.url
      const f = this.item(url)
      if (!f) continue
      const src = this.media.get(url)
      const len = this.length(f)
      const t = src ? src.currentTime : 0
      const playing = cur?.f.url === url && !src.paused
      const started = cur?.f.url === url && t > 0 && !src.ended
      pl.querySelector('.pv-plf').style.width = `${len ? Math.min(100, (t / len) * 100) : 0}%`
      const time = msClock((started ? t : len) * 1000)
      const label = pl.querySelector('.pv-plt')
      if (label.textContent !== time) label.textContent = time
      const b = pl.querySelector('.pv-plb')
      if (b.dataset.on !== String(playing)) { b.dataset.on = String(playing); b.innerHTML = playing ? ICON.pause : ICON.play; b.setAttribute('aria-label', playing ? 'Pause' : 'Play') }
      const s = pl.querySelector('.pv-pls')
      s.setAttribute('aria-valuemax', String(Math.round(len)))
      s.setAttribute('aria-valuenow', String(Math.round(t)))
    }
    for (const line of all('.pv-plline[data-line]')) {
      const text = cur && cur.f.url === line.dataset.line ? this.phrase(cur) : ''
      if (line.textContent !== text) line.textContent = text
    }
  }
  /** The phrase being said now, a moment past its end. */
  phrase(cur) {
    const an = this.annotation(cur.f)
    if (!an || cur.src.ended) return ''
    const t = cur.src.currentTime * 1000
    const seg = [...an.transcript].reverse().find((s) => s.t0 <= t)
    return seg && t <= Math.max(seg.t1, seg.t0) + 1500 ? seg.text : ''
  }
}

// ───────── the pencil: strokes over the option's screen ─────────

/** The option's screen (the device's, framed or full-bleed), else the stage. Strokes are fractions of its box. */
export function frameOf(v) {
  const phone = v?.device ?? v?.stage?.querySelector?.('ios-phone')
  return phone?.screen ?? phone?.querySelector?.('.ios-screen') ?? phone ?? v?.stage ?? document.documentElement
}
function boxOf(v) {
  const r = frameOf(v).getBoundingClientRect()
  return { left: r.left, top: r.top, width: Math.max(1, r.width), height: Math.max(1, r.height) }
}
/** The part of the screen inside the viewport (a full-bleed phone's status band sits above it). */
function inView(r) {
  const x0 = Math.max(0, r.left), y0 = Math.max(0, r.top), x1 = Math.min(innerWidth, r.left + r.width), y1 = Math.min(innerHeight, r.top + r.height)
  return { left: x0, top: y0, width: Math.max(1, x1 - x0), height: Math.max(1, y1 - y0) }
}
/** Draws strokes (points in 1/10000 of the screen, ms since each stroke's t0) up to `until` on the strokes' clock. */
/** A numbered pin: what was pointed at, rather than drawn around. */
function pinAt(ctx, x, y, n) {
  ctx.beginPath()
  ctx.arc(x, y, 11, 0, 2 * Math.PI)
  ctx.fillStyle = INK
  ctx.fill()
  ctx.strokeStyle = 'rgba(255, 255, 255, .9)'
  ctx.lineWidth = 2
  ctx.stroke()
  ctx.fillStyle = '#fff'
  ctx.font = `700 12px ${FONT}`
  ctx.textAlign = 'center'
  ctx.textBaseline = 'middle'
  ctx.fillText(String(n), x, y + 0.5)
}
/*
 * perfect-freehand 1.2.2 (https://github.com/steveruiz/perfect-freehand), MIT License, Copyright (c) 2021 Stephen Ruiz
 * Ltd. The outline tldraw draws its freehand and laser lines with: pressure, smoothing and streamline over the points.
 */
const getStroke = (() => { function $(e,t,u,x=h=>h){return e*x(.5-t*(.5-u))}function se(e){return[-e[0],-e[1]]}function l(e,t){return[e[0]+t[0],e[1]+t[1]]}function a(e,t){return[e[0]-t[0],e[1]-t[1]]}function b(e,t){return[e[0]*t,e[1]*t]}function he(e,t){return[e[0]/t,e[1]/t]}function R(e){return[e[1],-e[0]]}function B(e,t){return e[0]*t[0]+e[1]*t[1]}function ue(e,t){return e[0]===t[0]&&e[1]===t[1]}function ge(e){return Math.hypot(e[0],e[1])}function de(e){return e[0]*e[0]+e[1]*e[1]}function A(e,t){return de(a(e,t))}function G(e){return he(e,ge(e))}function ie(e,t){return Math.hypot(e[1]-t[1],e[0]-t[0])}function L(e,t,u){let x=Math.sin(u),h=Math.cos(u),y=e[0]-t[0],n=e[1]-t[1],f=y*h-n*x,d=y*x+n*h;return[f+t[0],d+t[1]]}function K(e,t,u){return l(e,b(a(t,e),u))}function ee(e,t,u){return l(e,b(t,u))}var{min:C,PI:xe}=Math,pe=.275,V=xe+1e-4;function ce(e,t={}){let{size:u=16,smoothing:x=.5,thinning:h=.5,simulatePressure:y=!0,easing:n=r=>r,start:f={},end:d={},last:D=!1}=t,{cap:S=!0,easing:j=r=>r*(2-r)}=f,{cap:q=!0,easing:c=r=>--r*r*r+1}=d;if(e.length===0||u<=0)return[];let p=e[e.length-1].runningLength,g=f.taper===!1?0:f.taper===!0?Math.max(u,p):f.taper,T=d.taper===!1?0:d.taper===!0?Math.max(u,p):d.taper,te=Math.pow(u*x,2),_=[],M=[],H=e.slice(0,10).reduce((r,i)=>{let o=i.pressure;if(y){let s=C(1,i.distance/u),W=C(1,1-s);o=C(1,r+(W-r)*(s*pe))}return(r+o)/2},e[0].pressure),m=$(u,h,e[e.length-1].pressure,n),U,X=e[0].vector,z=e[0].point,F=z,O=z,E=F,J=!1;for(let r=0;r<e.length;r++){let{pressure:i}=e[r],{point:o,vector:s,distance:W,runningLength:I}=e[r];if(r<e.length-1&&p-I<3)continue;if(h){if(y){let v=C(1,W/u),Z=C(1,1-v);i=C(1,H+(Z-H)*(v*pe))}m=$(u,h,i,n)}else m=u/2;U===void 0&&(U=m);let le=I<g?j(I/g):1,fe=p-I<T?c((p-I)/T):1;m=Math.max(.01,m*Math.min(le,fe));let re=(r<e.length-1?e[r+1]:e[r]).vector,Y=r<e.length-1?B(s,re):1,be=B(s,X)<0&&!J,ne=Y!==null&&Y<0;if(be||ne){let v=b(R(X),m);for(let Z=1/13,w=0;w<=1;w+=Z)O=L(a(o,v),o,V*w),_.push(O),E=L(l(o,v),o,V*-w),M.push(E);z=O,F=E,ne&&(J=!0);continue}if(J=!1,r===e.length-1){let v=b(R(s),m);_.push(a(o,v)),M.push(l(o,v));continue}let oe=b(R(K(re,s,Y)),m);O=a(o,oe),(r<=1||A(z,O)>te)&&(_.push(O),z=O),E=l(o,oe),(r<=1||A(F,E)>te)&&(M.push(E),F=E),H=i,X=s}let P=e[0].point.slice(0,2),k=e.length>1?e[e.length-1].point.slice(0,2):l(e[0].point,[1,1]),Q=[],N=[];if(e.length===1){if(!(g||T)||D){let r=ee(P,G(R(a(P,k))),-(U||m)),i=[];for(let o=1/13,s=o;s<=1;s+=o)i.push(L(r,P,V*2*s));return i}}else{if(!(g||T&&e.length===1))if(S)for(let i=1/13,o=i;o<=1;o+=i){let s=L(M[0],P,V*o);Q.push(s)}else{let i=a(_[0],M[0]),o=b(i,.5),s=b(i,.51);Q.push(a(P,o),a(P,s),l(P,s),l(P,o))}let r=R(se(e[e.length-1].vector));if(T||g&&e.length===1)N.push(k);else if(q){let i=ee(k,r,m);for(let o=1/29,s=o;s<1;s+=o)N.push(L(i,k,V*3*s))}else N.push(l(k,b(r,m)),l(k,b(r,m*.99)),a(k,b(r,m*.99)),a(k,b(r,m)))}return _.concat(N,M.reverse(),Q)}function me(e,t={}){var q;let{streamline:u=.5,size:x=16,last:h=!1}=t;if(e.length===0)return[];let y=.15+(1-u)*.85,n=Array.isArray(e[0])?e:e.map(({x:c,y:p,pressure:g=.5})=>[c,p,g]);if(n.length===2){let c=n[1];n=n.slice(0,-1);for(let p=1;p<5;p++)n.push(K(n[0],c,p/4))}n.length===1&&(n=[...n,[...l(n[0],[1,1]),...n[0].slice(2)]]);let f=[{point:[n[0][0],n[0][1]],pressure:n[0][2]>=0?n[0][2]:.25,vector:[1,1],distance:0,runningLength:0}],d=!1,D=0,S=f[0],j=n.length-1;for(let c=1;c<n.length;c++){let p=h&&c===j?n[c].slice(0,2):K(S.point,n[c],y);if(ue(S.point,p))continue;let g=ie(p,S.point);if(D+=g,c<j&&!d){if(D<x)continue;d=!0}S={point:p,pressure:n[c][2]>=0?n[c][2]:.5,vector:G(a(S.point,p)),distance:g,runningLength:D},f.push(S)}return f[0].vector=((q=f[1])==null?void 0:q.vector)||[0,0],f}function ae(e,t={}){return ce(me(e,t),t)}var _e=ae; return ae })()

/** How long a laser point stays on screen: the trail shrinks from its tail and is gone a second after you stop. */
export const LASER_MS = 1000
const LASER = '#ff3b30'

/** A filled perfect-freehand outline through [x, y] screen points. */
function outline(ctx, pts, options) {
  const poly = getStroke(pts, options)
  if (poly.length < 3) return
  ctx.beginPath()
  ctx.moveTo(poly[0][0], poly[0][1])
  for (let i = 1; i < poly.length - 1; i++) ctx.quadraticCurveTo(poly[i][0], poly[i][1], (poly[i][0] + poly[i + 1][0]) / 2, (poly[i][1] + poly[i + 1][1]) / 2)
  ctx.closePath()
  ctx.fill()
}

/**
 * Draws strokes (points in 1/10000 of the screen, ms since each stroke's t0) as of `until` on the strokes' clock:
 * ink as smoothed freehand outlines, pins as numbered dots, and laser paths as a trail of the last second only.
 */
export function paint(canvas, strokes, r, vis, until = Infinity) {
  const dpr = devicePixelRatio || 1
  const w = Math.round(vis.width * dpr), h = Math.round(vis.height * dpr)
  if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h }
  const ctx = canvas.getContext('2d')
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
  ctx.clearRect(0, 0, vis.width, vis.height)
  const size = Math.max(4, Math.min(r.width, r.height) * 0.014)
  const ox = r.left - vis.left, oy = r.top - vis.top
  for (const s of strokes) {
    const p = s.pts, xy = []
    const from = s.laser ? until - LASER_MS : -Infinity
    for (let i = 0; i < p.length; i += 3) {
      const t = (s.t0 ?? 0) + p[i + 2]
      if (t > until) break
      if (t < from) continue
      xy.push([ox + (p[i] / SCALE) * r.width, oy + (p[i + 1] / SCALE) * r.height])
    }
    if (!xy.length) continue
    ctx.globalAlpha = s.alpha ?? 1
    if (s.pin) { pinAt(ctx, xy[0][0], xy[0][1], s.pin); continue }
    if (s.laser) {
      // tldraw's laser: a glowing line that tapers to its tail, which runs out as the points age.
      ctx.save()
      ctx.shadowColor = LASER
      ctx.shadowBlur = reducedMotion() ? 0 : 10
      ctx.fillStyle = LASER
      outline(ctx, xy, { size: size * 0.9, thinning: 0.5, smoothing: 0.5, streamline: 0.4, simulatePressure: false, start: { taper: true }, last: until === Infinity })
      ctx.fillStyle = '#fff'
      ctx.shadowBlur = 0
      outline(ctx, xy, { size: size * 0.32, thinning: 0.5, smoothing: 0.5, streamline: 0.4, simulatePressure: false, start: { taper: true } })
      ctx.restore()
      continue
    }
    // Ink: a white halo under the red, both smoothed outlines with simulated pressure, as tldraw's draw tool.
    const ink = { thinning: 0.55, smoothing: 0.6, streamline: 0.45, simulatePressure: true, last: true }
    ctx.fillStyle = 'rgba(255, 255, 255, .75)'
    outline(ctx, xy, { ...ink, size: size + 4 })
    ctx.fillStyle = INK
    outline(ctx, xy, { ...ink, size })
  }
  ctx.globalAlpha = 1
}

/**
 * The Feedback mode (recording, with the canvas taking the pointer over the option's screen) and playback (the canvas
 * shows a recording's strokes as they were drawn). Pointer events, so a finger, an Apple Pencil (a pen turns touch
 * into palm) and a mouse all draw; two fingers swipe between options. Strokes go to the board as they're finished.
 */
class Sketch {
  constructor(link) {
    this.link = link
    this.v = link.v
    this.strokes = []
    this.mode = null // 'compose' | 'play'
    this.pen = true
    this.cur = null
    this.touches = new Map()
    this.penSeen = false
    this.canvas = el('<canvas class="pv-sk" aria-hidden="true"></canvas>')
    this.noteEl = el('<div class="pv-sknote"><input type="text" placeholder="Note" aria-label="Note" enterkeyhint="done" maxlength="4000" autocomplete="off"></div>')
    this.input = this.noteEl.querySelector('input')
    this.cap = el('<div class="pv-skcap" aria-hidden="true"></div>')
    this.bar = el('<div class="pv-skbar" role="toolbar" aria-label="Feedback"></div>')
    document.body.append(this.canvas, this.noteEl, this.cap, this.bar)
    const c = this.canvas
    c.addEventListener('pointerdown', (e) => this.down(e))
    c.addEventListener('pointermove', (e) => this.move(e))
    c.addEventListener('pointerup', (e) => this.up(e))
    c.addEventListener('pointercancel', (e) => this.up(e, true))
    c.addEventListener('contextmenu', (e) => e.preventDefault())
    this.bar.addEventListener('click', (e) => this.onBar(e))
    this.input.addEventListener('input', () => this.drawBar())
    this.input.addEventListener('keydown', (e) => { e.stopPropagation(); if (e.key === 'Enter' || e.key === 'Escape') { e.preventDefault(); this.input.blur() } })
    addEventListener('resize', () => { this.dirty = true })
    // First in line (the viewer's own keys listen after these), so D draws rather than picking an option D.
    addEventListener('keydown', (e) => {
      if (this.mode !== 'compose' || typing(e)) return
      if (e.key === DRAW_KEY) this.hold(true)
      else if (e.key.toLowerCase() === STICKY_KEY && !e.metaKey && !e.ctrlKey && !e.altKey && !e.repeat) { e.preventDefault(); e.stopImmediatePropagation(); this.togglePen() }
      else if (e.key === 'Escape' && this.pen) { e.preventDefault(); e.stopImmediatePropagation(); this.togglePen() }
    }, true)
    addEventListener('keyup', (e) => { if (e.key === DRAW_KEY) this.hold(false) }, true)
    // While recording, right-drag draws without a key and ⇧-click pins what it lands on. Both take the press before the prototype does.
    addEventListener('pointerdown', (e) => {
      if (this.mode !== 'compose' || e.target.closest?.('.pv-skbar, .pv-sknote, .pv-panel, .pv-sheet, .pv-rail, .pv-pill')) return
      if (e.button === 2) { e.preventDefault(); e.stopPropagation(); this.begin(e) }
      else if (e.button === 0 && e.shiftKey && !this.pen) { e.preventDefault(); e.stopPropagation(); this.swallow = true; this.pin(e) }
    }, true)
    addEventListener('click', (e) => { if (this.swallow) { this.swallow = false; e.preventDefault(); e.stopPropagation() } }, true)
    addEventListener('contextmenu', (e) => { if (this.mode === 'compose') e.preventDefault() }, true)
    addEventListener('blur', () => this.hold(false))
    // The laser follows the pointer wherever it goes (it never takes the press: the prototype stays in play).
    addEventListener('pointermove', (e) => this.point(e), true)
  }
  get key() { return this.link.key(this.v.option) }
  get note() { return this.input.value.trim() }
  /** Nothing to lose: no recording, strokes or note. */
  get empty() { return !this.link.rec && !this.starting && !this.strokes.length && !this.note }

  // ───────── Feedback mode ─────────
  /**
   * Recording starts (unless `record` is false) with the prototype still in play: drawing is on only while ⇧ is held,
   * or after tapping D (until D or Esc), or with the pencil toggled on (touch). What's on screen, and how it changes, is logged as it goes.
   */
  compose({ record = true, note = false } = {}) {
    if (this.mode === 'compose') { if (record && !this.link.rec && !this.starting) this.record(); if (note) this.showNote(true); return }
    this.link.pb.stop()
    this.mode = 'compose'
    this.pen = false
    this.held = false
    this.log = new StateLog(this.link)
    document.documentElement.classList.add('pv-composing')
    this.drawing()
    if (this.v.isPhone && this.v.sheetOpen) this.v.close()
    if (record) this.record()
    this.showNote(note)
    this.show()
    this.v.render()
  }
  record() {
    this.starting = true
    this.link.post({ type: 'pv:record', cmd: 'start', option: this.key })
    this.drawBar()
  }
  /** The board started recording, couldn't, or the recording ended (sent or cancelled: the mode is done). */
  recChanged(was) {
    this.starting = false
    if (was && !this.link.rec) { this.finish(); return }
    this.drawBar()
    this.dirty = true
  }
  showNote(on) {
    this.noteOpen = on
    this.noteEl.classList.toggle('on', on && this.mode === 'compose')
    if (on) setTimeout(() => this.input.focus({ preventScroll: true }), 30)
    else this.input.blur()
    this.drawBar()
  }
  togglePen() {
    this.pen = !this.pen
    this.drawing()
    this.drawBar()
  }
  /**
   * Holding ⇧ is the laser: a trail that follows the pointer and fades a second after it stops, recorded as a path
   * (with what it pointed at). Letting go keeps the path in the recording; ink is D (or the pencil, or right-drag).
   */
  hold(on) {
    if (this.mode !== 'compose' || this.held === on) return
    this.held = on
    if (on) { this.laser = null; return }
    const l = this.laser
    this.laser = null
    if (!l || !l.s.pts.length) return
    l.s.t1 = l.s.t0 + l.s.pts[l.s.pts.length - 1]
    l.s.on = l.last ? labelOf(l.last) : ''
    this.strokes.push(l.s)
    const n = l.s.pts.length
    this.log?.add('point', { option: l.s.option, target: 'interaction', label: l.s.on, x: l.s.pts[n - 3] / SCALE, y: l.s.pts[n - 2] / SCALE })
    this.changed()
  }
  /** One laser sample: coalesced, so the trail is as smooth as the pointer. */
  point(e) {
    if (this.mode !== 'compose' || !this.held || e.target.closest?.('.pv-skbar, .pv-sknote, .pv-panel, .pv-sheet, .pv-rail, .pv-pill')) return
    const r = boxOf(this.v)
    if (!this.laser) this.laser = { r, ts: e.timeStamp, s: { option: this.key, laser: true, t0: Date.now(), t1: 0, mode: this.v.isPhone ? 'phone' : 'desktop', vw: innerWidth, vh: innerHeight, fw: Math.round(r.width), fh: Math.round(r.height), q: location.search.slice(0, 400), pts: [] } }
    const l = this.laser
    for (const ev of e.getCoalescedEvents?.() ?? [e]) {
      const x = Math.round(Math.min(1.2, Math.max(-0.2, (ev.clientX - l.r.left) / l.r.width)) * SCALE), y = Math.round(Math.min(1.2, Math.max(-0.2, (ev.clientY - l.r.top) / l.r.height)) * SCALE)
      const p = l.s.pts, n = p.length
      if (n && Math.hypot(((x - p[n - 3]) / SCALE) * l.r.width, ((y - p[n - 2]) / SCALE) * l.r.height) < 1) continue
      if (n / 3 >= 1800) break
      p.push(Math.max(0, Math.min(SCALE, x)), Math.max(0, Math.min(SCALE, y)), Math.max(0, Math.round(ev.timeStamp - l.ts)))
    }
    l.last = e.target
    this.dirty = true
  }
  drawing() { document.documentElement.classList.toggle('pv-drawing', this.mode === 'compose' && this.pen) }
  undo() { if (this.strokes.length) { this.strokes.pop(); this.changed() } }
  changed() { this.dirty = true; this.link.post({ type: 'pv:strokes', strokes: this.strokes }); this.drawBar() }
  /** The recording with what was drawn and typed; else the drawing; else the note on its own. */
  send() {
    if (this.sending) return
    const note = this.note
    const state = this.log?.toJSON()
    const m = this.link.rec ? { type: 'pv:record', cmd: 'stop', option: this.key, note, state }
      : this.strokes.length ? { type: 'pv:sketch', option: this.key, strokes: this.strokes, note, state }
      : note ? { type: 'pv:note', option: this.key, text: note, state } : null
    if (!m) return
    this.sending = true
    this.link.post(m)
    this.drawBar()
  }
  sent(m) {
    this.sending = false
    if (m.ok) { this.finish(); this.v.toast('Sent') } else { this.v.toast(m.error || 'Couldn’t send it'); this.drawBar() }
  }
  cancel() {
    if (this.link.rec || this.starting) this.link.post({ type: 'pv:record', cmd: 'cancel', option: this.key })
    this.link.rec = null
    this.finish()
  }
  finish() {
    this.strokes = []
    this.cur = null
    this.input.value = ''
    this.sending = this.starting = false
    if (this.mode !== 'compose') return
    this.link.post({ type: 'pv:strokes', strokes: [] })
    this.log?.stop()
    this.log = null
    this.mode = null
    document.documentElement.classList.remove('pv-composing', 'pv-drawing')
    this.noteEl.classList.remove('on')
    this.input.blur()
    this.hide()
    this.v.render()
  }

  down(e) {
    if (this.mode !== 'compose' || !this.pen) return
    e.preventDefault()
    if (e.pointerType === 'pen') this.penSeen = true
    if (e.pointerType === 'touch') {
      this.touches.set(e.pointerId, { x0: e.clientX, x: e.clientX, y0: e.clientY, y: e.clientY })
      // Two fingers swipe between options; the stroke one of them began is dropped.
      if (this.touches.size > 1) { this.cur = null; this.dirty = true; return }
      if (this.penSeen) return
    }
    this.begin(e)
  }
  begin(e) {
    if (this.cur) return
    if (document.activeElement === this.input) this.input.blur()
    try { this.canvas.setPointerCapture(e.pointerId) } catch {}
    const r = boxOf(this.v)
    this.cur = { id: e.pointerId, r, ts: e.timeStamp, s: { option: this.key, t0: Date.now(), t1: 0, mode: this.v.isPhone ? 'phone' : 'desktop', vw: innerWidth, vh: innerHeight, fw: Math.round(r.width), fh: Math.round(r.height), q: location.search.slice(0, 400), pts: [] } }
    this.add(e)
  }
  move(e) {
    const t = this.touches.get(e.pointerId)
    if (t) { t.x = e.clientX; t.y = e.clientY }
    if (!this.cur || e.pointerId !== this.cur.id) return
    for (const ev of e.getCoalescedEvents?.() ?? [e]) this.add(ev)
  }
  add(e) {
    const { r, s, ts } = this.cur
    const x = Math.round(Math.min(1, Math.max(0, (e.clientX - r.left) / r.width)) * SCALE)
    const y = Math.round(Math.min(1, Math.max(0, (e.clientY - r.top) / r.height)) * SCALE)
    const p = s.pts, n = p.length
    // Skip what moved less than a point and a half.
    if (n && Math.hypot(((x - p[n - 3]) / SCALE) * r.width, ((y - p[n - 2]) / SCALE) * r.height) < 1.5) return
    p.push(x, y, Math.max(0, Math.round(e.timeStamp - ts)))
    this.dirty = true
  }
  up(e, cancelled = false) {
    const t = this.touches.get(e.pointerId)
    this.touches.delete(e.pointerId)
    if (t && this.touches.size === 0 && this.swipe(t)) return
    if (!this.cur || e.pointerId !== this.cur.id) return
    const { s } = this.cur
    this.cur = null
    if (cancelled || !s.pts.length) { this.dirty = true; return }
    s.t1 = s.t0 + s.pts[s.pts.length - 1]
    s.on = this.under(s)
    this.strokes.push(s)
    this.changed()
  }
  /** A numbered pin on the element under the click: its name, where it sits, and the point. */
  pin(e) {
    const r = boxOf(this.v)
    this.canvas.style.visibility = 'hidden'
    const el = document.elementFromPoint(e.clientX, e.clientY)
    this.canvas.style.visibility = ''
    const x = Math.round(Math.min(1, Math.max(0, (e.clientX - r.left) / r.width)) * SCALE), y = Math.round(Math.min(1, Math.max(0, (e.clientY - r.top) / r.height)) * SCALE)
    const n = this.strokes.filter((s) => s.pin).length + 1
    const t = Date.now()
    this.strokes.push({ option: this.key, t0: t, t1: t, mode: this.v.isPhone ? 'phone' : 'desktop', vw: innerWidth, vh: innerHeight, fw: Math.round(r.width), fh: Math.round(r.height), q: location.search.slice(0, 400), pin: n, on: el ? nameOf(el) : '', pts: [x, y, 0] })
    this.changed()
  }
  /** What the stroke was drawn over: the element under its middle, by name. */
  under(s) {
    const r = boxOf(this.v)
    let x0 = 1, y0 = 1, x1 = 0, y1 = 0
    for (let i = 0; i < s.pts.length; i += 3) { const x = s.pts[i] / SCALE, y = s.pts[i + 1] / SCALE; x0 = Math.min(x0, x); x1 = Math.max(x1, x); y0 = Math.min(y0, y); y1 = Math.max(y1, y) }
    this.canvas.style.visibility = 'hidden'
    const el = document.elementFromPoint(r.left + ((x0 + x1) / 2) * r.width, r.top + ((y0 + y1) / 2) * r.height)
    this.canvas.style.visibility = ''
    return el ? nameOf(el) : ''
  }
  swipe(t) {
    if (!this.two) return false
    const dx = t.x - t.x0, dy = t.y - t.y0
    this.two = false
    if (Math.abs(dx) > 50 && Math.abs(dx) > Math.abs(dy) * 1.4) this.v.step(dx < 0 ? 1 : -1)
    return true
  }

  // ───────── playback (driven by the player) ─────────
  /** Draws a recording's strokes with its clock. On a phone the sheet steps aside and the bar is the player. */
  play(f, src) {
    if (this.mode === 'compose') return
    this.stopPlay(true)
    const an = f.annotation
    this.mode = 'play'
    // Strokes from an earlier round's options have nothing to draw on here.
    const here = new Set(this.v.options.map((o) => this.link.key(o)))
    this.floating = this.v.isPhone && an.strokes.some((s) => here.has(s.option))
    if (this.floating) {
      document.documentElement.classList.add('pv-sk-play')
      if (this.v.sheetOpen) this.v.close()
    }
    // Playback follows the strokes to their option as each starts, and the option switches made while recording.
    const follow = [...an.strokes.map((s) => ({ t: s.t0, option: s.option })), ...(an.state?.log ?? []).filter((e) => e.kind === 'option' && e.option).map((e) => ({ t: e.t, option: e.option }))].sort((a, b) => a.t - b.t)
    this.p = { f, an, src, follow, followed: -1, ending: 0, applied: 0, last: 0 }
    this.show()
  }
  stopPlay(now = false) {
    if (this.mode !== 'play') return
    this.p = null
    this.mode = null
    document.documentElement.classList.remove('pv-sk-play')
    this.hide(now)
  }

  // ───────── the canvas, the bar and its line ─────────
  show() {
    this.dirty = true
    this.bar._html = null
    this.drawBar()
    this.bar.classList.toggle('on', this.mode === 'compose' || !!this.floating)
    this.canvas.classList.add('on')
    cancelAnimationFrame(this._raf)
    const tick = () => { if (!this.mode) return; this.frame(); this._raf = requestAnimationFrame(tick) }
    tick()
  }
  hide(now = false) {
    this.bar.classList.remove('on')
    this.cap.classList.remove('on')
    this.cap._html = ''
    this.canvas.classList.remove('on')
    if (now || reducedMotion()) this.paintNothing()
    else setTimeout(() => { if (!this.mode) this.paintNothing() }, 260)
    if (!this.mode) cancelAnimationFrame(this._raf)
  }
  paintNothing() { this.canvas.getContext('2d').clearRect(0, 0, this.canvas.width, this.canvas.height) }
  frame() {
    const r = boxOf(this.v), vis = inView(r)
    const key = `${vis.left},${vis.top},${vis.width},${vis.height},${r.left},${r.top},${r.width},${r.height}`
    if (key !== this._box) {
      this._box = key
      Object.assign(this.canvas.style, { left: `${vis.left}px`, top: `${vis.top}px`, width: `${vis.width}px`, height: `${vis.height}px` })
      document.documentElement.style.setProperty('--pv-sk-x', `${vis.left + vis.width / 2}px`)
      this.dirty = true
    }
    if (this.touches.size > 1) this.two = true
    const opt = this.key
    if (this.mode === 'compose') {
      this.log?.poll()
      if (this.link.rec && this.bar.querySelector('.pv-btime')?.textContent !== clock(this.link.rec.seconds)) this.drawBar()
      this.caption(this.link.rec ? lastWords(this.link.rec) : '')
      // The laser's trail keeps fading for a second after the pointer stops, so it repaints until it's gone.
      const now = Date.now()
      const fading = this.held || this.strokes.some((s) => s.laser && s.t1 > now - LASER_MS)
      if (!this.dirty && !fading) return
      this.dirty = false
      const live = [...(this.cur ? [this.cur.s] : []), ...(this.laser ? [this.laser.s] : [])]
      paint(this.canvas, [...this.strokes.filter((s) => s.option === opt), ...live], r, vis, now)
      return
    }
    const p = this.p
    if (!p) return
    const t = p.src.currentTime * 1000
    const an = p.an
    // Follow the strokes and the recorded option switches; between them the viewer stays where it's put.
    let k = -1
    for (let i = 0; i < p.follow.length; i++) if (p.follow[i].t <= t) k = i
    if (k > p.followed) {
      p.followed = k
      const want = p.follow[k].option
      if (want !== opt) { const i = this.v.options.findIndex((o) => this.link.key(o) === want); if (i >= 0) this.v.go(i, { from: 'sheet' }) }
    } else if (k < p.followed) p.followed = k
    paint(this.canvas, an.strokes.filter((s) => s.option === opt), r, vis, t)
    // What was done in the prototype happens again at its moment: taps (with a ripple), scrolls, setting changes.
    const log = an.state?.log ?? []
    if (t < p.last - 400) { p.applied = log.findIndex((e) => e.t > t); if (p.applied < 0) p.applied = log.length }
    if (!p.src.paused) while (p.applied < log.length && log[p.applied].t <= t) this.replay(log[p.applied++], r)
    p.last = t
    // On a phone the phrase sits over the bar; on a desktop it's under the player in the panel.
    this.caption(this.floating ? esc(this.link.pb.phrase({ f: p.f, src: p.src })) : '')
    // At the end the marks stay a moment, then fade.
    if (p.src.ended) { p.ending ||= performance.now(); if (performance.now() - p.ending > 1200) this.stopPlay() }
    else p.ending = 0
  }
  replay(e, r) {
    const find = () => { try { return e.path ? document.querySelector(e.path) : null } catch { return null } }
    if (e.kind === 'tap' || e.kind === 'drag') {
      // The press happens again where it happened: pointer down, the moves of a drag at their pace, up, and a tap's
      // click. Opening, closing and swiping replay; following a link would leave the page, so it doesn't.
      const at = (x, y) => [r.left + x * r.width, r.top + y * r.height]
      const [x, y] = at(e.x, e.y)
      ripple(x, y)
      // The element it landed on (the same prototype, so the same place in it), else whatever is at that point now.
      let target = find()
      if (!target) { this.canvas.style.visibility = 'hidden'; target = document.elementFromPoint(x, y); this.canvas.style.visibility = '' }
      if (!target || ours(target) || target.closest('a[href]')) return
      quietCapture()
      const fire = (type, cx, cy, buttons) => target.dispatchEvent(new PointerEvent(type, { bubbles: true, cancelable: true, composed: true, clientX: cx, clientY: cy, pointerId: 41, pointerType: 'mouse', isPrimary: true, button: 0, buttons, view: window }))
      fire('pointerdown', x, y, 1)
      if (e.kind === 'tap') {
        fire('pointerup', x, y, 0)
        target.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view: window }))
        return
      }
      const pts = e.pts ?? [e.x, e.y, 0, e.x1, e.y1, 200]
      for (let i = 3; i < pts.length; i += 3) {
        const [cx, cy] = at(pts[i], pts[i + 1]), last = i + 3 >= pts.length
        setTimeout(() => { fire('pointermove', cx, cy, 1); if (last) { fire('pointerup', cx, cy, 0); ripple(cx, cy) } }, pts[i + 2])
      }
    } else if (e.kind === 'scroll') {
      const target = find()
      target?.scrollTo?.({ top: e.top, behavior: reducedMotion() ? 'auto' : 'smooth' })
    } else if (e.kind === 'setting') {
      for (const g of this.v.cfg?.settings ?? []) for (const it of g.items ?? []) {
        if (it.label !== e.key || typeof it.set !== 'function') continue
        if (it.toggle) it.set(e.value === 'on')
        else if (it.choices) { const cs = typeof it.choices === 'function' ? it.choices() : it.choices; const c = cs.find((x) => String(x.label) === e.value || x.id === e.value); if (c) it.set(c.id) }
        this.v.render()
      }
    }
  }
  caption(html) {
    if (this.cap._html === html) return
    this.cap._html = html
    if (html) this.cap.innerHTML = html
    this.cap.classList.toggle('on', !!html)
  }
  drawBar() {
    let html
    if (this.mode === 'play') {
      if (!this.p || !this.floating) return
      html = `${this.link.pb.playerHTML(this.p.f)}<button type="button" data-sk="stop" aria-label="Close">${ICON.x}</button>`
    } else if (this.mode === 'compose') {
      const rec = this.link.rec
      const n = this.strokes.length
      const left = rec ? `<span class="pv-skrec"><span class="pv-bdot"></span><span class="pv-btime">${clock(rec.seconds)}</span></span>`
        : this.starting ? '<span class="pv-skrec wait"><span class="pv-bdot"></span><span class="pv-btime">0:00</span></span>'
        : `<button type="button" data-sk="record" aria-label="Record">${ICON.mic}</button>`
      const can = !this.sending && (rec || n || this.note)
      html = left
        + (TOUCH() ? `<button type="button" data-sk="pen" aria-label="Draw" aria-pressed="${this.pen}">${ICON.pencil}</button>` : `<span class="pv-skhint">Hold ${DRAW_GLYPH} to point · D to draw</span>`)
        + `<button type="button" data-sk="undo" aria-label="Undo" ${n ? '' : 'disabled'}>${ICON.undo}</button>`
        + `<button type="button" data-sk="cancel" aria-label="Cancel">${ICON.x}</button>`
        + `<button type="button" class="pv-skgo" data-sk="send" ${can ? '' : 'disabled'}>Send</button>`
    } else return
    if (this.bar._html !== html) { this.bar.innerHTML = html; this.bar._html = html }
    if (this.mode === 'play') this.link.pb.paint()
  }
  onBar(e) {
    const b = e.target.closest('[data-sk]')
    if (!b || b.disabled) return
    e.stopPropagation()
    const a = b.dataset.sk
    if (a === 'record') this.record()
    else if (a === 'pen') this.togglePen()
    else if (a === 'undo') this.undo()
    else if (a === 'note') this.showNote(!this.noteOpen)
    else if (a === 'cancel') this.cancel()
    else if (a === 'send') this.send()
    else if (a === 'stop') this.link.pb.stop()
  }
}

/** A tap's ripple, over the page. */
function ripple(x, y) {
  const dot = el(`<div class="pv-tap" style="left: ${x}px; top: ${y}px"></div>`)
  document.body.append(dot)
  setTimeout(() => dot.remove(), 700)
}
/** A replayed press has no real pointer to capture: let a prototype's setPointerCapture on it pass quietly. */
function quietCapture() {
  if (Element.prototype.setPointerCapture.__quiet) return
  for (const name of ['setPointerCapture', 'releasePointerCapture']) {
    const real = Element.prototype[name]
    const quiet = function (id) { try { return real.call(this, id) } catch {} }
    quiet.__quiet = true
    Element.prototype[name] = quiet
  }
}

/** The viewer's settings as they read: "Appearance": "Dark", "Reduce Motion": "off". */
function settingsOf(v) {
  const out = {}
  for (const g of v?.cfg?.settings ?? []) for (const it of g.items ?? []) {
    if (!it.label || typeof it.value !== 'function' || it.hidden?.()) continue
    try {
      const val = it.value()
      if (it.toggle) out[it.label] = val ? 'on' : 'off'
      else if (it.choices) { const cs = typeof it.choices === 'function' ? it.choices() : it.choices; out[it.label] = String(cs.find((c) => c.id === val)?.label ?? val) }
      else if (val != null && typeof val !== 'object') out[it.label] = String(val)
    } catch {}
  }
  return out
}
/** Where an element sits in the page (ids where there are some, else child positions), to find it again in a replay. */
function pathOf(el) {
  const parts = []
  for (let n = el; n && n.nodeType === 1 && n !== document.documentElement && parts.length < 14; n = n.parentElement) {
    if (n.id) { parts.unshift(`#${window.CSS.escape(n.id)}`); break }
    const i = [...(n.parentElement?.children ?? [])].indexOf(n) + 1
    parts.unshift(`${n.localName}:nth-child(${i})`)
  }
  return parts.join(' > ').slice(0, 400)
}
/** The viewer's own chrome and the Feedback bar: never part of what was done in the prototype. */
const ours = (t) => !!t?.closest?.('.pv-skbar, .pv-sknote, .pv-sk, .pv-pill, .pv-sheet, .pv-panel, .pv-rail, .pv-bkeys, .pv-tap')
/** A scrolled area by what it is (its label, id or class), not by all the text inside it. */
function scrollName(el) {
  if (el === document.scrollingElement || el === document.body) return 'the page'
  const named = el.getAttribute?.('aria-label') || el.id || [...(el.classList ?? [])].find((c) => !/^pv-/.test(c))
  return String(named || el.localName).replace(/[-_]+/g, ' ').slice(0, 48)
}
/** A short name for what was tapped or scrolled: its label, else its text, else its tag. */
const MEANINGFUL = 'button, a[href], [role=button], [role=link], [role=menuitem], [role=menuitemradio], [role=menuitemcheckbox], [role=tab], [role=option], [role=switch], [role=checkbox], [role=radio], [role=slider], summary, label, input, select, textarea, [aria-label], [data-act], li'
const short = (t, n = 40) => (t.length > n ? `${t.slice(0, n - 1).trimEnd()}…` : t)
const lines = (n) => (n?.innerText ?? n?.textContent ?? '').split('\n').map((x) => x.replace(/\s+/g, ' ').trim()).filter(Boolean)
/**
 * What was tapped, as a person would say it: the nearest control's accessible name or its own short text, else the
 * element's own text, else a small labelled block nearby; never a container's whole text (that reads as gibberish).
 */
export function labelOf(el) {
  if (!el || el.nodeType !== 1) return ''
  const hit = el.closest?.(MEANINGFUL)
  if (hit) {
    const named = hit.getAttribute('aria-label') || hit.getAttribute('title') || (hit.matches('input, select, textarea') ? hit.getAttribute('placeholder') || hit.getAttribute('name') || '' : '')
    if (named.trim()) return short(named.trim())
    const text = lines(hit)[0]
    if (text) return short(text)
    return hit.getAttribute('role') || hit.localName
  }
  const own = [...el.childNodes].filter((n) => n.nodeType === 3).map((n) => n.textContent).join(' ').replace(/\s+/g, ' ').trim()
  if (own) return short(own)
  // A row or a card: its first line, if it's small enough to be one thing.
  for (let n = el, i = 0; n && i < 4; n = n.parentElement, i++) {
    const ls = lines(n)
    if (ls.length > 3) break
    if (ls.length) return short(ls[0])
  }
  const cls = [...(el.classList ?? [])].find((c) => !/^pv-|^ios-?$/.test(c))
  return el.getAttribute('role') || (cls ? cls.replace(/^ios-/, '').replace(/[-_]+/g, ' ') : el.localName)
}
const nameOf = labelOf

/**
 * What was on screen and how it changed while giving feedback: the URL (every query parameter), the option and the
 * viewer's settings at the start, then option switches, URL and setting changes, taps on the prototype and scrolls,
 * each with its time, so a moment or a mark can be read against the state it was made in.
 */
class StateLog {
  constructor(link) {
    this.link = link
    this.v = link.v
    this.events = []
    this.start = { url: location.href, option: link.key(this.v.option), settings: settingsOf(this.v) }
    this.url = location.href
    this.settings = this.start.settings
    this.polled = 0
    this.scrolled = new Map()
    // A press is a tap if it barely moved, else a drag (a swipe, a slider) with its path, so a replay can do it again.
    this.onTap = (e) => {
      if (!e.isPrimary || ours(e.target) || document.documentElement.classList.contains('pv-drawing')) return
      this.press = { t: Date.now(), ts: e.timeStamp, r: boxOf(this.v), label: labelOf(e.target), path: pathOf(e.target), x0: e.clientX, y0: e.clientY, pts: [[e.clientX, e.clientY, 0]], far: 0 }
    }
    this.onPress = (e) => {
      const p = this.press
      if (!p || !e.isPrimary) return
      const dt = Math.round(e.timeStamp - p.ts)
      p.far = Math.max(p.far, Math.hypot(e.clientX - p.x0, e.clientY - p.y0))
      if (dt - p.pts[p.pts.length - 1][2] < 16) return
      p.pts.push([e.clientX, e.clientY, dt])
      if (p.pts.length > 120) p.pts.splice(1, 1)
    }
    this.onRelease = (e) => {
      const p = this.press
      this.press = null
      if (!p || e.type === 'pointercancel' && p.far < 10) return
      const nx = (x) => +((x - p.r.left) / p.r.width).toFixed(3), ny = (y) => +((y - p.r.top) / p.r.height).toFixed(3)
      if (this.events.length >= 500) return
      if (p.far < 10) this.events.push({ t: p.t, kind: 'tap', label: p.label, path: p.path, x: nx(p.x0), y: ny(p.y0) })
      else {
        // A lifted finger can report no position; the last move is where it ended.
        const end = e.clientX || e.clientY ? [e.clientX, e.clientY, Math.round(e.timeStamp - p.ts)] : p.pts[p.pts.length - 1]
        const pts = end === p.pts[p.pts.length - 1] ? p.pts : [...p.pts, end]
        this.events.push({ t: p.t, kind: 'drag', label: p.label, path: p.path, x: nx(p.x0), y: ny(p.y0), x1: nx(end[0]), y1: ny(end[1]), pts: pts.flatMap(([x, y, dt]) => [nx(x), ny(y), dt]) })
      }
    }
    this.onScroll = (e) => {
      const el = e.target === document ? document.scrollingElement : e.target
      if (!el?.scrollTop && el?.scrollTop !== 0) return
      const last = this.scrolled.get(el) ?? 0
      if (Date.now() - last < 400) return
      this.scrolled.set(el, Date.now())
      this.add('scroll', { label: scrollName(el), path: pathOf(el), top: Math.round(el.scrollTop) })
    }
    addEventListener('pointerdown', this.onTap, true)
    addEventListener('pointermove', this.onPress, true)
    addEventListener('pointerup', this.onRelease, true)
    addEventListener('pointercancel', this.onRelease, true)
    addEventListener('scroll', this.onScroll, true)
  }
  add(kind, data) { if (this.events.length < 500) this.events.push({ t: Date.now(), kind, ...data }) }
  /** URL and setting changes, looked for a few times a second. */
  poll() {
    if (Date.now() - this.polled < 250) return
    this.polled = Date.now()
    if (location.href !== this.url) { this.url = location.href; this.add('url', { url: location.href }) }
    const now = settingsOf(this.v)
    for (const [key, value] of Object.entries(now)) if (this.settings[key] !== value) this.add('setting', { key, value })
    this.settings = now
  }
  stop() { removeEventListener('pointermove', this.onPress, true); removeEventListener('pointerup', this.onRelease, true); removeEventListener('pointercancel', this.onRelease, true); removeEventListener('pointerdown', this.onTap, true); removeEventListener('scroll', this.onScroll, true) }
  /** Times since the epoch; the board's side puts them on the recording's clock. */
  toJSON() { this.poll(); return { start: this.start, log: this.events } }
}

/** The last of what's been heard: one quiet line. */
function lastWords(rec) {
  const text = `${rec.said} ${rec.hearing}`.trim()
  return text ? esc(text.length > 90 ? `…${text.slice(-90)}` : text) : ''
}

/**
 * Run by the board's renderer (src/render.ts) in a prototype opened on its own: selects the option, hides the
 * viewer's chrome and lays `#board-sketch` over the option's screen with the strokes on it, ready to screenshot.
 */
export async function renderSketch(d) {
  const wait = (ms) => new Promise((r) => setTimeout(r, ms))
  for (let i = 0; i < 150 && !window.__pv; i++) await wait(100)
  const v = window.__pv
  const i = v ? v.options.findIndex((o) => String(o.letter ?? o.id) === d.option) : -1
  if (v && i >= 0 && i !== v.index) v.go(i, { from: 'sheet' })
  document.head.append(el('<style>.pv-pill, .pv-toast, .pv-coach, .pv-ghost, .pv-scrim, .pv-keys { visibility: hidden !important; } *, *::before, *::after { caret-color: transparent !important; }</style>'))
  await document.fonts?.ready
  await wait(1500)
  const r = boxOf(v), vis = inView(r)
  const box = el(`<div id="board-sketch" style="position: fixed; z-index: 2147483647; pointer-events: none; left: ${vis.left}px; top: ${vis.top}px; width: ${vis.width}px; height: ${vis.height}px"></div>`)
  const canvas = document.createElement('canvas')
  canvas.style.cssText = 'display: block; width: 100%; height: 100%'
  box.append(canvas)
  document.body.append(box)
  paint(canvas, d.strokes.filter((s) => !s.laser).map((s) => ({ ...s, t0: 0 })), r, vis)
  await new Promise((res) => requestAnimationFrame(() => requestAnimationFrame(res)))
  box.dataset.ready = '1'
}

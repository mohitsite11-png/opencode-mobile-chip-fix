// The Feedback mode's recorder, shared by the board's Decisions page (which holds the microphone for hosted
// prototypes) and board-local.js (a prototype served on Kit's Mac, which holds its own): the microphone through
// MediaRecorder, the browser's speech recognition beside it, and the annotation the board stores with the recording.

export const Recognition = typeof window !== 'undefined' ? window.SpeechRecognition || window.webkitSpeechRecognition : null
export const MAX_RECORDING = 5 * 60e3

/**
 * Phrases with the time they were first heard and last updated, on the recording's clock. Chrome sends audio to
 * its speech service; Safari recognises on the device. Recognition ends itself after a pause or a minute, so it
 * restarts until the recording stops; without it (or when it's refused) the recording carries on alone.
 */
export function listen(started, changed) {
  const s = { segs: [], status: Recognition ? 'browser' : 'unsupported', lang: navigator.language || 'en-US', on: !!Recognition, fails: 0, rec: null, ended: null }
  const begin = () => {
    const r = new Recognition()
    r.continuous = true
    r.interimResults = true
    r.lang = s.lang
    const live = new Map() // this session's result index → phrase
    r.onresult = (e) => {
      const now = Date.now() - started
      for (let i = e.resultIndex; i < e.results.length; i++) {
        const res = e.results[i]
        const text = (res[0]?.transcript ?? '').trim()
        let seg = live.get(i)
        if (!seg) { if (!text) continue; seg = { t0: now, t1: now, text, final: false }; live.set(i, seg); s.segs.push(seg) }
        seg.text = text
        seg.t1 = now
        seg.final = res.isFinal
      }
      s.fails = 0
      changed()
    }
    r.onerror = (e) => {
      if (e.error === 'not-allowed' || e.error === 'service-not-allowed') { s.status = 'denied'; s.on = false }
      else if (e.error === 'language-not-supported') { s.status = 'error:language'; s.on = false }
      else if (e.error !== 'no-speech' && e.error !== 'aborted' && ++s.fails > 3) { s.status = `error:${e.error}`; s.on = false }
    }
    r.onend = () => {
      if (s.on && s.rec === r) setTimeout(() => { if (s.on && s.rec === r) { try { begin() } catch { s.on = false; s.ended?.() } } }, 120)
      else s.ended?.()
    }
    s.rec = r
    r.start()
  }
  if (s.on) { try { begin() } catch { s.status = 'error:start'; s.on = false } }
  return s
}

/** Stops listening; resolves once the last words are in (or after a moment). */
export function stopListening(s, wait = true) {
  if (!s) return Promise.resolve()
  const was = s.on || !!s.rec
  s.on = false
  const done = new Promise((res) => { s.ended = res; setTimeout(res, wait ? 1500 : 0) })
  try { if (was) (wait ? s.rec?.stop() : s.rec?.abort()) } catch {}
  return was ? done : Promise.resolve()
}

/** The settled words and the ones still forming. */
export const said = (s) => ({ said: s ? s.segs.filter((g) => g.final).map((g) => g.text).join(' ') : '', hearing: s ? s.segs.filter((g) => !g.final).map((g) => g.text).join(' ') : '' })

/** Strokes drawn in the viewer (times since the epoch) on the recording's clock (ms since `base`). */
export const relative = (strokes, base, end = Infinity) => strokes
  .filter((s) => s && Array.isArray(s.pts) && s.t0 <= end)
  .map((s) => ({ ...s, t0: Math.max(0, Math.round(s.t0 - base)), t1: Math.max(0, Math.round(Math.min(s.t1, end) - base)) }))

/** The viewer's state log (times since the epoch) on the recording's clock; what came before is at 0:00. */
export function stateRelative(state, base, end = Infinity) {
  if (!state?.start) return undefined
  const log = (state.log ?? []).filter((e) => e && e.t <= end).slice(0, 500).map((e) => ({ ...e, t: Math.max(0, Math.round(e.t - base)) }))
  return { start: state.start, log }
}

/** A drawing on its own, on its own clock (from its first stroke, or the start of Feedback). */
export function sketchAnnotation(strokes, note, state) {
  const base = Math.min(...strokes.map((s) => s.t0), ...(state?.log ?? []).map((e) => e.t))
  const st = stateRelative(state, base)
  return { duration: Math.max(...strokes.map((s) => s.t1)) - base, speech: 'off', strokes: relative(strokes, base), ...(typeof note === 'string' && note.trim() ? { note: note.trim() } : {}), ...(st ? { state: st } : {}) }
}

/** A note on its own carries where it was made: "on /inline-views/?v=E&theme=dark · option E · Appearance Dark". */
export function noteWithState(text, state) {
  const s = state?.start
  if (!s) return text
  let where = ''
  try { const u = new URL(s.url); where = `${u.pathname}${u.search}` } catch {}
  const settings = Object.entries(s.settings ?? {}).map(([k, v]) => `${k} ${v}`).join(', ')
  return `${text}\n\n— on ${[where, s.option ? `option ${s.option}` : '', settings].filter(Boolean).join(' · ')}`
}

/**
 * Starts recording. `words(said)` hears the live words; `tick(seconds, said)` comes four times a second. Throws a
 * sentence for the person when the browser can't record or the microphone is off. `stop(cancel)` resolves with
 * { cancelled, blob, annotation(strokes, note) } once the recording (and the last words) are in.
 */
export async function record({ words = () => {}, tick = () => {}, max = MAX_RECORDING, stillWanted = () => true } = {}) {
  if (!navigator.mediaDevices?.getUserMedia || typeof MediaRecorder === 'undefined') throw new Error('This browser can’t record')
  let stream
  try { stream = await navigator.mediaDevices.getUserMedia({ audio: true }) } catch { throw new Error('Microphone access is off') }
  // Cancelled while the microphone was coming up.
  if (!stillWanted()) { stream.getTracks().forEach((t) => t.stop()); return null }
  // iOS Safari records audio/mp4, Chrome audio/webm.
  const type = ['audio/mp4', 'audio/webm;codecs=opus', 'audio/webm'].find((t) => MediaRecorder.isTypeSupported?.(t))
  const rec = new MediaRecorder(stream, type ? { mimeType: type } : undefined)
  const chunks = []
  rec.ondataavailable = (e) => { if (e.data.size) chunks.push(e.data) }
  const started = Date.now()
  let stopped = 0, cancelled = false, raf = 0, timer = 0, speech = null
  const finished = new Promise((resolve) => {
    rec.onstop = () => {
      stream.getTracks().forEach((t) => t.stop())
      clearInterval(timer)
      cancelAnimationFrame(raf)
      const ended = stopped || Date.now()
      const listening = stopListening(speech, !cancelled)
      if (cancelled || !chunks.length) { resolve({ cancelled: true }); return }
      const mime = (rec.mimeType || chunks[0].type || 'audio/mp4').split(';')[0]
      resolve({
        cancelled: false, blob: new Blob(chunks, { type: mime }), listening,
        /** Call after `listening`: what was said, drawn (strokes since the epoch) and typed, on the recording's clock. */
        annotation: (strokes = [], note = '', state = null) => ({
          duration: ended - started, speech: speech?.status ?? 'unsupported', lang: speech?.lang ?? null,
          transcript: (speech?.segs ?? []).map((g) => ({ t0: g.t0, t1: Math.min(g.t1, ended - started), text: g.text })),
          strokes: relative(strokes, started, ended),
          ...(note && note.trim() ? { note: note.trim().slice(0, 4000) } : {}),
          ...(stateRelative(state, started, ended) ? { state: stateRelative(state, started, ended) } : {}),
        }),
      })
    }
  })
  rec.start(1000)
  // Live words, beside the recorder; the recording goes on without them.
  try { speech = listen(started, () => { cancelAnimationFrame(raf); raf = requestAnimationFrame(() => words(said(speech))) }) } catch { speech = null }
  // If the microphone drops out (iOS can hand it to recognition), stop listening so the recording keeps its sound.
  stream.getAudioTracks()[0]?.addEventListener('mute', () => { if (speech?.on) { speech.status = 'error:mic'; stopListening(speech, false) } })
  const r = {
    started,
    get speech() { return speech },
    stop(cancel = false) {
      if (!stopped) { stopped = Date.now(); cancelled = cancel; rec.stop() }
      return finished
    },
    finished,
  }
  timer = setInterval(() => {
    tick(Math.floor((Date.now() - started) / 1000), said(speech))
    if (Date.now() - started > max) r.stop()
  }, 250)
  return r
}

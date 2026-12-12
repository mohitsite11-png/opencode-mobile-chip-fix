// Shift points without intercepting clicks. Timed samples retain the target and its coordinates.
export function laser({ active, target, point }) {
  const canvas = document.createElement('canvas')
  canvas.setAttribute('aria-hidden', 'true')
  Object.assign(canvas.style, { position: 'fixed', inset: '0', width: '100%', height: '100%', pointerEvents: 'none', zIndex: '2147483001' })
  document.body.append(canvas)
  let held = false, trail = [], raf = 0, sampled = 0, latest = null
  const reduced = matchMedia('(prefers-reduced-motion: reduce)')
  const paint = () => {
    raf = 0
    const now = performance.now(), ctx = canvas.getContext('2d'), dpr = devicePixelRatio || 1
    if (canvas.width !== innerWidth * dpr || canvas.height !== innerHeight * dpr) { canvas.width = innerWidth * dpr; canvas.height = innerHeight * dpr }
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
    ctx.clearRect(0, 0, innerWidth, innerHeight)
    trail = trail.filter((p) => now - p.t < 500)
    if (!active() || document.hidden) trail = []
    for (const p of reduced.matches ? trail.slice(-1) : trail) {
      ctx.globalAlpha = Math.max(0, 1 - (now - p.t) / 500)
      ctx.fillStyle = '#ff6357'; ctx.shadowColor = '#ff6357'; ctx.shadowBlur = reduced.matches ? 0 : 8
      ctx.beginPath(); ctx.arc(p.x, p.y, 4, 0, Math.PI * 2); ctx.fill()
    }
    ctx.globalAlpha = 1
    if (trail.length) raf = requestAnimationFrame(paint)
  }
  document.addEventListener('pointermove', (e) => {
    if (!held || !active() || e.target.closest?.('input, textarea, [contenteditable="true"]')) return
    const hit = target(e)
    if (!hit || hit.rect.width <= 0 || hit.rect.height <= 0) return
    const x = (e.clientX - hit.rect.left) / hit.rect.width, y = (e.clientY - hit.rect.top) / hit.rect.height
    if (x < 0 || x > 1 || y < 0 || y > 1) return
    latest = { kind: 'point', option: hit.option, target: hit.target, label: hit.label, x, y }
    trail.push({ x: e.clientX, y: e.clientY, t: performance.now() }); trail = trail.slice(-50)
    if (!raf) raf = requestAnimationFrame(paint)
    if (Date.now() - sampled >= 250) {
      sampled = Date.now()
      point({ t: sampled, kind: 'point', option: hit.option, target: hit.target, label: hit.label, x, y })
    }
  }, true)
  addEventListener('keydown', (e) => { if (e.key === 'Shift') held = true }, true)
  addEventListener('keyup', (e) => { if (e.key === 'Shift') { if (held && active() && latest) point({ ...latest, t: Date.now() }); held = false; latest = null } }, true)
  addEventListener('blur', () => { held = false; trail = []; latest = null })
}

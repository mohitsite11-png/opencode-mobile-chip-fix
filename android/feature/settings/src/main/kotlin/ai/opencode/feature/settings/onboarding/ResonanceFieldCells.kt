package ai.opencode.feature.settings.onboarding

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cbrt
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sqrt

/**
 * Lights the field's lattice on the CPU: one needle per cell, from the frame's uniforms. Writes
 * the lit needles, packed, into [needles] ([STRIDE] floats each: centre x, y, direction x, y, half
 * length, radius, alpha, energy, warmth; all in dp). Cells whose needle can't show are skipped.
 * Allocates only when the lattice grows.
 */
internal class ResonanceFieldCells {
    // Uniforms, set by the renderer before [compute].
    var time = 0f
    var markX = 195f
    var markY = 262f
    var wi = 1f
    var wp = 0f
    var wc = 0f
    var we = 0f
    var sincePairing = 1000f
    var sinceConnected = 1000f
    var sinceError = 1000f
    var markPhase = 0f
    var computerPhase = 0f
    var breathPhase = 0f
    var lock = 0f
    var halfX = 2 * MU
    var halfY = 2.5f * MU
    var computerX = 0f
    var computerY = 0f
    var computer = 0f
    var radius = 262f
    var top = 58f
    var bottom = 492f
    var fingerX = 195f
    var fingerY = 400f
    var press = 0f
    var viewfinder = 0f
    var highContrast = 0f

    val rippleX = FloatArray(MAX_RIPPLES)
    val rippleY = FloatArray(MAX_RIPPLES)
    val rippleAge = FloatArray(MAX_RIPPLES)
    val rippleAmplitude = FloatArray(MAX_RIPPLES)
    var rippleCount = 0

    val wakeX = FloatArray(MAX_WAKE)
    val wakeY = FloatArray(MAX_WAKE)
    /** The sample's weight times cos and sin of twice its heading. */
    val wakeC = FloatArray(MAX_WAKE)
    val wakeS = FloatArray(MAX_WAKE)
    var wakeCount = 0

    var columns = 0
        private set
    var rows = 0
        private set
    var needles = FloatArray(0)
        private set
    var count = 0
        private set

    // Per-cell geometry relative to the mark, valid while the source and lattice hold.
    private var geoShell = FloatArray(0)
    private var geoGradX = FloatArray(0)
    private var geoGradY = FloatArray(0)
    private var geoUnitX = FloatArray(0)
    private var geoUnitY = FloatArray(0)
    private var geoMaskR = FloatArray(0)
    private var geoMoat = FloatArray(0)
    private var geoCosHalf = FloatArray(0)
    private var geoHalfX = Float.NaN
    private var geoHalfY = Float.NaN
    // The cache is indexed by a cell's place around the mark, so a gliding mark reuses it.
    private var geoWidth = 0
    private var geoHeight = 0
    private var geoCidX0 = 0
    private var geoCidY0 = 0
    private var validX0 = 0
    private var validX1 = -1
    private var validY0 = 0
    private var validY1 = -1

    private val pnoiseLayer = NoiseLayer()
    private val breathLayer = NoiseLayer()
    private val angleLayer = NoiseLayer()
    private val errorAngleLayer = NoiseLayer()
    private val errorLowLayer = NoiseLayer()

    private val rippleFront = FloatArray(MAX_RIPPLES)
    private val rippleOuter2 = FloatArray(MAX_RIPPLES)
    private val rippleInner2 = FloatArray(MAX_RIPPLES)
    private val rippleGain = FloatArray(MAX_RIPPLES)
    private val cellRippleA = FloatArray(MAX_RIPPLES)
    private val cellRippleBehind = FloatArray(MAX_RIPPLES)
    private val cellRippleX = FloatArray(MAX_RIPPLES)
    private val cellRippleY = FloatArray(MAX_RIPPLES)
    private val cellRippleD2 = FloatArray(MAX_RIPPLES)
    private val wakeWeight = FloatArray(MAX_WAKE)

    /** Lights the lattice that covers a [width] × [height] dp field. */
    fun compute(width: Float, height: Float) {
        val s = PITCH
        val cols = (width / s).toDouble().let { kotlin.math.ceil(it).toInt() } + 2
        val rowCount = (height / s).toDouble().let { kotlin.math.ceil(it).toInt() } + 2
        ensure(cols, rowCount)
        val originX = floorInt(markX / s) + 1
        val originY = floorInt(markY / s) + 1
        prepareGeometry(originX, originY)

        val kap = (TAU / (10.0 * s)).toFloat()
        val t = time
        val wi = max(wi, 0f)
        val wp = max(wp, 0f)
        val wc = max(wc, 0f)
        val we = max(we, 0f)
        val tc = sinceConnected
        val te = sinceError
        val lock = lock
        val mx = markX
        val my = markY
        val r = radius
        val r04 = r * 0.4f
        val fin = viewfinder
        val finMix = sat(fin / 100f)
        val finBox = max(fin - 30f, 0f)
        val finPad = min(fin, 30f)
        val press = press
        val fx = fingerX
        val fy = fingerY
        val computerOn = wp * computer
        val idleSecond = 0.30f + (0.42f - 0.30f) * wi
        val pairingLight = wp * (0.66f + 0.30f * lock)
        val connectedFade = sat(wc * 1.6f) * FieldMath.expNeg(tc * 0.9f) * 1.2f
        val rc = 460f * tc - 10f
        val calmBreath = 0.10f * FieldMath.cos(breathPhase)
        val swellFade = FieldMath.expNeg(te * 1.5f)
        val errorTwist = 0.55f * FieldMath.expNeg(te * 1.9f)
        val angleNoise = 0.78f * wi + 0.25f * wp
        val lookLift = 1f + 0.35f * highContrast
        // sin(2az − 0.26t), cos(3az + 0.19t): rotations of the cell's own angle by these.
        val lobeSinA = FieldMath.sin(t * 0.26f)
        val lobeCosA = FieldMath.cos(t * 0.26f)
        val lobeSinB = FieldMath.sin(t * 0.19f)
        val lobeCosB = FieldMath.cos(t * 0.19f)
        val pnoiseX = t * 0.045f
        val pnoiseY = -t * 0.032f
        val breathX = t * 0.055f
        val breathY = -t * 0.04f
        val angleX = -t * 0.07f
        val angleY = t * 0.05f
        val fingerPhase = t * 5f
        if (wi > 0f) {
            pnoiseLayer.prepare(138f, pnoiseX, pnoiseY, cols, rowCount, originX, originY, mx, my)
            breathLayer.prepare(132f, breathX, breathY, cols, rowCount, originX, originY, mx, my)
        }
        if (angleNoise > 0f) angleLayer.prepare(96f, angleX, angleY, cols, rowCount, originX, originY, mx, my)
        if (we > 0f) {
            errorAngleLayer.prepare(70f, 11.3f, 4.2f, cols, rowCount, originX, originY, mx, my)
            errorLowLayer.prepare(64f, 3.7f, 9.1f, cols, rowCount, originX, originY, mx, my)
        }
        for (k in 0 until rippleCount) {
            val base = 14f + 190f * rippleAge[k]
            val gain = 1.5f * rippleAmplitude[k] * FieldMath.expNeg(1.05f * rippleAge[k])
            rippleFront[k] = base
            rippleGain[k] = gain
            if (gain < RIPPLE_FLOOR) {
                rippleOuter2[k] = 0f
                rippleInner2[k] = 0f
                continue
            }
            val outer = base + 22f
            rippleOuter2[k] = outer * outer
            val reach = min(1400f, 84f * kotlin.math.ln(gain / RIPPLE_FLOOR))
            val inner = max(base - reach, 0f)
            rippleInner2[k] = inner * inner
        }
        for (k in 0 until wakeCount) {
            wakeWeight[k] = sqrt(wakeC[k] * wakeC[k] + wakeS[k] * wakeS[k])
        }

        var wakeMinX = Float.MAX_VALUE
        var wakeMinY = Float.MAX_VALUE
        var wakeMaxX = -Float.MAX_VALUE
        var wakeMaxY = -Float.MAX_VALUE
        for (k in 0 until wakeCount) {
            wakeMinX = min(wakeMinX, wakeX[k])
            wakeMaxX = max(wakeMaxX, wakeX[k])
            wakeMinY = min(wakeMinY, wakeY[k])
            wakeMaxY = max(wakeMaxY, wakeY[k])
        }
        wakeMinX -= WAKE_REACH
        wakeMinY -= WAKE_REACH
        wakeMaxX += WAKE_REACH
        wakeMaxY += WAKE_REACH

        val out = needles
        var n = 0
        for (j in 0 until rowCount) {
            val qy = (j - originY + 0.5f) * s
            val cy = qy + my
            val mtop = smoothstep(top, top + 84f, cy)
            val mbot = 1f - smoothstep(bottom - 120f, bottom, cy)
            val band = mtop * mtop * mbot * mbot
            if (band < 0.004f) continue
            val rowWake = wakeCount > 0 && cy >= wakeMinY && cy <= wakeMaxY
            val rowBase = (j - originY - geoCidY0) * geoWidth - originX - geoCidX0
            for (i in 0 until cols) {
                val idx = rowBase + i
                val qx = (i - originX + 0.5f) * s
                val cx = qx + mx

                var moat = geoMoat[idx]
                if (finMix > 0f) {
                    val keep = smoothstep(5f, 22f, sdBox(qx, qy, finBox, finBox) - finPad)
                    moat *= 1f + (keep - 1f) * finMix
                }
                if (moat <= 0f) continue

                // Touch first: it decides whether a cell outside the field can light at all.
                var lift = 0f
                var ring = 0f
                var aC = 0f
                var dCx = 0f
                var dCy = 0f
                var dC = 0f
                if (press > 0.001f) {
                    dCx = cx - fx
                    dCy = cy - fy
                    val d2 = dCx * dCx + dCy * dCy
                    if (d2 < FINGER_REACH2) {
                        aC = press * 1.1f * FieldMath.expNeg(d2 / 3600f)
                        dC = sqrt(d2)
                        lift = aC
                    }
                }
                for (k in 0 until rippleCount) {
                    cellRippleA[k] = 0f
                    val vx = cx - rippleX[k]
                    val vy = cy - rippleY[k]
                    val d2 = vx * vx + vy * vy
                    if (d2 >= rippleOuter2[k] || d2 < rippleInner2[k]) continue
                    val behind = rippleFront[k] - sqrt(d2)
                    val a = rippleGain[k] * smoothstep(-22f, 8f, behind) * FieldMath.expNeg(max(behind, 0f) / 84f)
                    cellRippleA[k] = a
                    cellRippleBehind[k] = behind
                    cellRippleX[k] = vx
                    cellRippleY[k] = vy
                    cellRippleD2[k] = d2
                    lift += a
                }
                var wk = 0f
                var twx = 0f
                var twy = 0f
                if (rowWake && cx >= wakeMinX && cx <= wakeMaxX) {
                    for (k in 0 until wakeCount) {
                        val w = wakeWeight[k]
                        if (w < 0.002f) continue
                        val c2 = wakeC[k]
                        val s2 = wakeS[k]
                        val vx = cx - wakeX[k]
                        val vy = cy - wakeY[k]
                        val d2 = vx * vx + vy * vy
                        if (d2 >= WAKE_REACH2) continue
                        val f = FieldMath.expNeg(d2 / (38f * 38f))
                        twx += c2 * f
                        twy += s2 * f
                        wk += w * f
                    }
                    wk = 1f - FieldMath.expNeg(wk * 0.5f)
                }
                val mr = geoMaskR[idx]
                val mrad = 1f - smoothstep(r04, r, mr)
                val m = band * max(mrad, sat(lift + wk) * 0.92f)
                if (m * moat * lookLift < MIN_ALPHA) continue

                val shell = geoShell[idx]
                val gx = geoGradX[idx]
                val gy = geoGradY[idx]
                val dp = max(shell, 0f)
                val fall = 1f / (1f + dp / 230f)

                var zx: Float
                var zy: Float
                var tx: Float
                var ty: Float
                var weight: Float
                var pnoise = 0f
                if (wi > 0f) {
                    pnoise = pnoiseLayer.value(i, j) - 0.5f
                    val ux = geoUnitX[idx]
                    val uy = geoUnitY[idx]
                    val sin2 = 2f * ux * uy
                    val cos2 = ux * ux - uy * uy
                    val cos3 = (4f * ux * ux - 3f) * ux
                    val sin3 = (3f - 4f * uy * uy) * uy
                    val lobe = 0.55f * (sin2 * lobeCosA - cos2 * lobeSinA) + 0.32f * (cos3 * lobeCosB - sin3 * lobeSinB)
                    val dI = shell * 0.62f + wi * (pnoise * 28f + lobe * 11f * smoothstep(14f, 90f, dp))
                    val dUse = shell + (dI - shell) * wi
                    val breath = 0.42f + 0.92f * breathLayer.value(i, j)
                    val v = -t * 0.22f + pnoise * 2.4f
                    val sinAz = uy * FieldMath.cos(v) + ux * FieldMath.sin(v)
                    val asym = 1f + (0.62f + 0.52f * (0.5f + 0.5f * sinAz) - 1f) * (wi * smoothstep(12f, 85f, dp))
                    val aA = (0.88f * wi * breath * asym + pairingLight) * fall
                    val p1 = kap * dUse - markPhase
                    val p2 = kap * 1.48f * dUse - markPhase * 1.29f + 1.9f + pnoise * 1.8f * wi
                    zx = aA * (FieldMath.cos(p1) + idleSecond * FieldMath.cos(p2))
                    zy = aA * (FieldMath.sin(p1) + idleSecond * FieldMath.sin(p2))
                    tx = -aA * aA * gx
                    ty = -aA * aA * gy
                    weight = aA * aA
                } else {
                    val aA = pairingLight * fall
                    val p1 = kap * shell - markPhase
                    val p2 = kap * 1.48f * shell - markPhase * 1.29f + 1.9f
                    zx = aA * (FieldMath.cos(p1) + idleSecond * FieldMath.cos(p2))
                    zy = aA * (FieldMath.sin(p1) + idleSecond * FieldMath.sin(p2))
                    tx = -aA * aA * gx
                    ty = -aA * aA * gy
                    weight = aA * aA
                }

                if (computerOn > 0f) {
                    val rbx = cx - computerX
                    val rby = cy - computerY
                    val db = sqrt(rbx * rbx + rby * rby)
                    val enter = smoothstep(0f, 110f, 60f + 520f * sincePairing - db)
                    val aB = computerOn * enter * (1f - 0.45f * lock) * 0.95f / (1f + db / 460f)
                    if (aB > 0f) {
                        val pb = kap * db - computerPhase
                        zx += aB * FieldMath.cos(pb)
                        zy += aB * FieldMath.sin(pb)
                        val inv = 1f / max(db * db, 1f)
                        tx -= aB * aB * (rbx * rbx - rby * rby) * inv
                        ty -= aB * aB * (2f * rbx * rby) * inv
                        weight += aB * aB
                    }
                }

                if (aC > 0f) {
                    val pc = kap * 1.5f * dC - fingerPhase
                    zx += aC * FieldMath.cos(pc)
                    zy += aC * FieldMath.sin(pc)
                    val inv = 1f / max(dC * dC, 1f)
                    tx -= aC * aC * (dCx * dCx - dCy * dCy) * inv
                    ty -= aC * aC * (2f * dCx * dCy) * inv
                    weight += aC * aC
                }

                for (k in 0 until rippleCount) {
                    val a = cellRippleA[k]
                    if (a <= 0f) continue
                    val behind = cellRippleBehind[k]
                    val vx = cellRippleX[k]
                    val vy = cellRippleY[k]
                    val d2 = cellRippleD2[k]
                    val lead = (behind - 5f) / 12f
                    ring += a * FieldMath.expNeg(lead * lead)
                    val pr = kap * 1.25f * behind
                    zx += a * FieldMath.cos(pr)
                    zy += a * FieldMath.sin(pr)
                    val inv = 1f / max(d2, 1f)
                    tx -= a * a * (vx * vx - vy * vy) * inv
                    ty -= a * a * (2f * vx * vy) * inv
                    weight += a * a
                }

                if (wk > 0f) {
                    val tw = max(sqrt(twx * twx + twy * twy), 0.0001f)
                    tx += 2.4f * wk * twx / tw
                    ty += 2.4f * wk * twy / tw
                    weight += 2.4f * wk
                }

                val env = sqrt(zx * zx + zy * zy)
                val crestX = sat(0.5f + 0.5f * zx / (env + 0.0001f))
                val crestRest = FieldMath.pow150(crestX)
                val crest = crestRest + (0.18f + 0.82f * FieldMath.pow135(crestX) - crestRest) * wi
                var e = env * crest * 1.06f + wk * 0.78f + ring * 0.8f

                var settled = 0f
                var front = 0f
                if (wc > 0f) {
                    settled = wc * smoothstep(24f, 170f, rc - dp)
                    val fr = (dp - rc) / 15f
                    front = connectedFade * FieldMath.expNeg(fr * fr)
                    val calm = (0.56f + calmBreath * geoCosHalf[idx]) / (1f + dp / 190f)
                    e += settled * calm + front
                }

                var swell = 0f
                if (we > 0f) {
                    val wave = 0.5f + 0.5f * FieldMath.cos(kap * 0.8f * shell - 6f * te)
                    swell = swellFade * wave * wave
                    val low = 0.25f + 0.11f * errorLowLayer.value(i, j)
                    e += we * fall * (low + 0.8f * swell)
                }

                val ws = settled + front + we * 0.4f + 0.02f
                tx -= ws * gx
                ty -= ws * gy
                weight += ws

                val tLen = sqrt(tx * tx + ty * ty)
                val coh = sat(tLen / weight)
                // Half the angle of T, without atan2: the direction is a line, not an arrow.
                var hx = 1f
                var hy = 0f
                if (tLen > 1e-12f) {
                    val c = tx / tLen
                    hx = sqrt(max(0.5f + 0.5f * c, 0f))
                    hy = sqrt(max(0.5f - 0.5f * c, 0f))
                    if (ty < 0f) hy = -hy
                }
                var turn = 0f
                if (angleNoise > 0f) {
                    turn += (angleLayer.value(i, j) - 0.5f) * angleNoise
                }
                if (we > 0f) {
                    turn += we * ((errorAngleLayer.value(i, j) - 0.5f) * 1.5f +
                        errorTwist * FieldMath.sin(7f * te - dp / 36f))
                }
                var dx = hx
                var dy = hy
                if (turn != 0f) {
                    val ct = FieldMath.cos(turn)
                    val st = FieldMath.sin(turn)
                    dx = hx * ct - hy * st
                    dy = hy * ct + hx * st
                }

                e = sat(e)
                val alpha = min(1f, (0.2f + 0.8f * FieldMath.pow060(e)) * m * moat * lookLift)
                if (alpha < MIN_ALPHA) continue
                val hl = s * (0.01f + 0.42f * FieldMath.pow078(e)) * (0.42f + 0.58f * coh)
                val rad = 0.43f + (0.27f + 0.1f * e + 0.12f * front - 0.43f) * smoothstep(0f, 0.22f, e)
                val warm = sat(we * (FieldMath.expNeg(dp / 120f) * 1.1f + 0.5f * swell))

                val o = n * STRIDE
                out[o] = cx
                out[o + 1] = cy
                out[o + 2] = dx
                out[o + 3] = dy
                out[o + 4] = hl
                out[o + 5] = rad
                out[o + 6] = alpha
                out[o + 7] = e
                out[o + 8] = warm
                n++
            }
        }
        count = n
    }

    private fun ensure(cols: Int, rowCount: Int) {
        if (cols == columns && rowCount == rows) return
        columns = cols
        rows = rowCount
        geoWidth = 2 * cols
        geoHeight = 2 * rowCount
        val window = geoWidth * geoHeight
        if (geoShell.size < window) {
            geoShell = FloatArray(window)
            geoGradX = FloatArray(window)
            geoGradY = FloatArray(window)
            geoUnitX = FloatArray(window)
            geoUnitY = FloatArray(window)
            geoMaskR = FloatArray(window)
            geoMoat = FloatArray(window)
            geoCosHalf = FloatArray(window)
        }
        if (needles.size < cols * rowCount * STRIDE) needles = FloatArray(cols * rowCount * STRIDE)
        geoHalfX = Float.NaN
    }

    /**
     * Keeps the cached geometry covering the cells on screen. A source changing shape rebuilds
     * only those; a mark that glides past the cache rebuilds the whole window around it once.
     */
    private fun prepareGeometry(originX: Int, originY: Int) {
        val needX0 = -originX
        val needX1 = columns - 1 - originX
        val needY0 = -originY
        val needY1 = rows - 1 - originY
        val sameSource = halfX == geoHalfX && halfY == geoHalfY
        if (sameSource && needX0 >= validX0 && needX1 <= validX1 && needY0 >= validY0 && needY1 <= validY1) return
        geoHalfX = halfX
        geoHalfY = halfY
        geoCidX0 = needX0 - columns / 2
        geoCidY0 = needY0 - rows / 2
        if (sameSource) {
            buildGeometry(geoCidX0, geoCidX0 + geoWidth - 1, geoCidY0, geoCidY0 + geoHeight - 1)
        } else {
            buildGeometry(needX0, needX1, needY0, needY1)
        }
    }

    /** The shells, their direction and what else depends only on a cell's place around the source. */
    private fun buildGeometry(x0: Int, x1: Int, y0: Int, y1: Int) {
        validX0 = x0
        validX1 = x1
        validY0 = y0
        validY1 = y1
        val s = PITCH
        val bx = halfX.toDouble()
        val by = halfY.toDouble()
        val kapHalf = (TAU / (10.0 * s) * 0.5).toFloat()
        for (cidY in y0..y1) {
            val qy = ((cidY + 0.5) * s)
            val rowBase = (cidY - geoCidY0) * geoWidth - geoCidX0
            for (cidX in x0..x1) {
                val idx = rowBase + cidX
                val qx = ((cidX + 0.5) * s)
                val length = sqrt(qx * qx + qy * qy)
                var shell: Double
                var gx: Double
                var gy: Double
                if (bx > 0 && by > 0) {
                    val ax = abs(qx) / bx
                    val ay = abs(qy) / by
                    val sum = ax * ax * ax + ay * ay * ay
                    val root = cbrt(sum)
                    val m = min(bx, by)
                    val dS = (root - 1) * m
                    var gSx = 0.0
                    var gSy = 0.0
                    if (sum > 1e-12) {
                        val k = m / (root * root)
                        gSx = k * ax * ax * Math.signum(qx) / bx
                        gSy = k * ay * ay * Math.signum(qy) / by
                    }
                    val dC = length - 0.54 * (bx + by)
                    val gCx = if (length > 0) qx / length else 0.0
                    val gCy = if (length > 0) qy / length else 0.0
                    val u = ((dC + 14) / 54).coerceIn(0.0, 1.0)
                    val mixT = u * u * (3 - 2 * u)
                    val slope = 6 * u * (1 - u) / 54
                    shell = dS + (dC - dS) * mixT
                    gx = gSx * (1 - mixT) + gCx * mixT + (dC - dS) * slope * gCx
                    gy = gSy * (1 - mixT) + gCy * mixT + (dC - dS) * slope * gCy
                } else {
                    shell = length
                    gx = if (length > 0) qx / length else 0.0
                    gy = if (length > 0) qy / length else 0.0
                }
                val g2 = gx * gx + gy * gy
                if (g2 > 1e-16) {
                    geoGradX[idx] = ((gx * gx - gy * gy) / g2).toFloat()
                    geoGradY[idx] = ((2 * gx * gy) / g2).toFloat()
                } else {
                    geoGradX[idx] = 0f
                    geoGradY[idx] = 0f
                }
                geoShell[idx] = shell.toFloat()
                geoUnitX[idx] = if (length > 0) (qx / length).toFloat() else 1f
                geoUnitY[idx] = if (length > 0) (qy / length).toFloat() else 0f
                geoMaskR[idx] = sqrt(qx * qx + qy * 0.96 * (qy * 0.96)).toFloat()
                geoMoat[idx] = smoothstep(7f, 22f, shell.toFloat())
                geoCosHalf[idx] = FieldMath.cos(kapHalf * shell.toFloat())
            }
        }
    }

    companion object {
        const val STRIDE = 9
        const val MAX_RIPPLES = 4
        const val MAX_WAKE = 24
        const val MU = ResonanceGeometry.MARK_UNIT
        const val PITCH = MU / 3f
        private const val TAU = 2 * PI
        private const val MIN_ALPHA = 0.5f / 255f
        private const val FINGER_REACH2 = 260f * 260f
        private const val WAKE_REACH = 38f * 3.2f
        private const val RIPPLE_FLOOR = 0.003f
        private const val WAKE_REACH2 = WAKE_REACH * WAKE_REACH

        fun sat(x: Float): Float = if (x < 0f) 0f else if (x > 1f) 1f else x

        fun smoothstep(edge0: Float, edge1: Float, x: Float): Float {
            val t = sat((x - edge0) / (edge1 - edge0))
            return t * t * (3f - 2f * t)
        }

        fun sdBox(px: Float, py: Float, bx: Float, by: Float): Float {
            val dx = abs(px) - bx
            val dy = abs(py) - by
            val ox = max(dx, 0f)
            val oy = max(dy, 0f)
            return sqrt(ox * ox + oy * oy) + min(max(dx, dy), 0f)
        }

        fun floorInt(x: Float): Int {
            val i = x.toInt()
            return if (x < i) i - 1 else i
        }
    }
}

/** Table-driven maths for the cell pass: no allocation, no libm calls in the loop. */
internal object FieldMath {
    private const val SIN_BITS = 12
    private const val SIN_SIZE = 1 shl SIN_BITS
    private const val SIN_MASK = SIN_SIZE - 1
    private const val SIN_SCALE = (SIN_SIZE / (2 * PI)).toFloat()
    private const val HALF_PI = (PI / 2).toFloat()
    private val sinTable = FloatArray(SIN_SIZE + 1) { kotlin.math.sin(it * 2 * PI / SIN_SIZE).toFloat() }

    private const val EXP_RANGE = 20f
    private const val EXP_SIZE = 4096
    private const val EXP_SCALE = EXP_SIZE / EXP_RANGE
    private val expTable = FloatArray(EXP_SIZE + 1) { kotlin.math.exp(-(it / EXP_SCALE).toDouble()).toFloat() }

    private const val POW_SIZE = 1024
    private val pow078Table = powTable(0.78)
    private val pow060Table = powTable(0.6)
    private val pow150Table = powTable(1.5)
    private val pow135Table = powTable(1.35)

    private fun powTable(exponent: Double) = FloatArray(POW_SIZE + 1) { (it.toDouble() / POW_SIZE).pow(exponent).toFloat() }

    fun sin(x: Float): Float {
        val t = x * SIN_SCALE
        var i = t.toInt()
        if (t < i) i--
        val f = t - i
        val k = i and SIN_MASK
        val a = sinTable[k]
        return a + (sinTable[k + 1] - a) * f
    }

    fun cos(x: Float): Float = sin(x + HALF_PI)

    /** e^−x for x ≥ 0. */
    fun expNeg(x: Float): Float {
        if (x <= 0f) return if (x == 0f) 1f else kotlin.math.exp(-x)
        if (x >= EXP_RANGE) return 0f
        val t = x * EXP_SCALE
        val i = t.toInt()
        val a = expTable[i]
        return a + (expTable[i + 1] - a) * (t - i)
    }

    fun pow078(x: Float): Float = lookup(pow078Table, x)
    fun pow060(x: Float): Float = lookup(pow060Table, x)
    fun pow150(x: Float): Float = lookup(pow150Table, x)
    fun pow135(x: Float): Float = lookup(pow135Table, x)

    private fun lookup(table: FloatArray, x: Float): Float {
        if (x <= 0f) return 0f
        if (x >= 1f) return 1f
        val t = x * POW_SIZE
        val i = t.toInt()
        val a = table[i]
        return a + (table[i + 1] - a) * (t - i)
    }

    fun pcg(v: Int): Int {
        val s = v * 747796405 + -1403630843
        val w = ((s ushr ((s ushr 28) + 4)) xor s) * 277803737
        return (w ushr 22) xor w
    }

    fun hash(x: Int, y: Int): Float = (pcg(x + pcg(y)).toLong() and 0xFFFFFFFFL).toFloat() / 4294967295f

    /** Value noise on the integer lattice, quintic-smoothed. */
    fun vnoise(px: Float, py: Float): Float {
        var ix = px.toInt()
        if (px < ix) ix--
        var iy = py.toInt()
        if (py < iy) iy--
        val fx = px - ix
        val fy = py - iy
        val wx = fx * fx * fx * (fx * (fx * 6f - 15f) + 10f)
        val wy = fy * fy * fy * (fy * (fy * 6f - 15f) + 10f)
        val a = hash(ix, iy)
        val b = hash(ix + 1, iy)
        val c = hash(ix, iy + 1)
        val d = hash(ix + 1, iy + 1)
        val ab = a + (b - a) * wx
        val cd = c + (d - c) * wx
        return ab + (cd - ab) * wy
    }
}

/**
 * One layer of value noise sampled at the lattice's cells for a frame: the corner hashes and the
 * smoothing weights depend only on a cell's column or row, so they're found once per frame.
 */
internal class NoiseLayer {
    private var columnCorner = IntArray(0)
    private var columnWeight = FloatArray(0)
    private var rowCorner = IntArray(0)
    private var rowWeight = FloatArray(0)
    private var corners = FloatArray(0)
    private var cornerWidth = 0

    fun prepare(scale: Float, offsetX: Float, offsetY: Float, cols: Int, rows: Int, originX: Int, originY: Int, markX: Float, markY: Float) {
        if (columnCorner.size < cols) {
            columnCorner = IntArray(cols)
            columnWeight = FloatArray(cols)
        }
        if (rowCorner.size < rows) {
            rowCorner = IntArray(rows)
            rowWeight = FloatArray(rows)
        }
        val s = ResonanceFieldCells.PITCH
        var minX = Int.MAX_VALUE
        var maxX = Int.MIN_VALUE
        for (i in 0 until cols) {
            val p = ((i - originX + 0.5f) * s + markX) / scale + offsetX
            val corner = ResonanceFieldCells.floorInt(p)
            val f = p - corner
            columnCorner[i] = corner
            columnWeight[i] = f * f * f * (f * (f * 6f - 15f) + 10f)
            if (corner < minX) minX = corner
            if (corner > maxX) maxX = corner
        }
        var minY = Int.MAX_VALUE
        var maxY = Int.MIN_VALUE
        for (j in 0 until rows) {
            val p = ((j - originY + 0.5f) * s + markY) / scale + offsetY
            val corner = ResonanceFieldCells.floorInt(p)
            val f = p - corner
            rowCorner[j] = corner
            rowWeight[j] = f * f * f * (f * (f * 6f - 15f) + 10f)
            if (corner < minY) minY = corner
            if (corner > maxY) maxY = corner
        }
        val width = maxX - minX + 2
        val height = maxY - minY + 2
        if (corners.size < width * height) corners = FloatArray(width * height * 2)
        cornerWidth = width
        for (y in 0 until height) {
            for (x in 0 until width) corners[y * width + x] = FieldMath.hash(minX + x, minY + y)
        }
        for (i in 0 until cols) columnCorner[i] -= minX
        for (j in 0 until rows) rowCorner[j] = (rowCorner[j] - minY) * width
    }

    fun value(column: Int, row: Int): Float {
        val base = rowCorner[row] + columnCorner[column]
        val wx = columnWeight[column]
        val a = corners[base]
        val b = corners[base + 1]
        val c = corners[base + cornerWidth]
        val d = corners[base + cornerWidth + 1]
        val ab = a + (b - a) * wx
        val cd = c + (d - c) * wx
        return ab + (cd - ab) * rowWeight[row]
    }
}

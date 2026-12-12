package ai.opencode.feature.settings.onboarding

import androidx.compose.ui.graphics.toArgb
import java.util.concurrent.locks.LockSupport
import kotlin.math.max
import kotlin.math.min

/**
 * One frame of the field, ready to draw: the lit lattice, its needles as a mesh of coloured
 * vertices, and the few values the ground and mark shaders read, all from the same moment.
 */
internal class ResonanceFieldFrame {
    val cells = ResonanceFieldCells()

    /** The field's size in dp and its density (px per dp). */
    var width = 0f
    var height = 0f
    var density = 1f
    var dark = 1f
    var over = 0f
    var visible = 0f

    /** Every needle in one triangle strip, [vertexCount] vertices long. */
    var verts = FloatArray(0)
        private set
    var colors = IntArray(0)
        private set
    var vertexCount = 0
        private set
    private val across = FloatArray(6)
    private val shades = IntArray(6)
    var hasContent = false

    val emberR: Float get() = mix(EMBER_LIGHT_R, EMBER_DARK_R, dark)
    val emberG: Float get() = mix(EMBER_LIGHT_G, EMBER_DARK_G, dark)
    val emberB: Float get() = mix(EMBER_LIGHT_B, EMBER_DARK_B, dark)
    val paperR: Float get() = mix(PAPER_LIGHT[0], PAPER_DARK[0], dark)
    val paperG: Float get() = mix(PAPER_LIGHT[1], PAPER_DARK[1], dark)
    val paperB: Float get() = mix(PAPER_LIGHT[2], PAPER_DARK[2], dark)
    val isGlowing: Boolean get() = dark > 0.01f

    /** Lights the lattice and lays out its needles. Safe on any one thread at a time. */
    fun build() {
        cells.compute(width, height)
        fillMesh()
        hasContent = true
    }

    /**
     * Each needle is a capsule's body as two rows of six vertices across it: the glow's edge, the
     * antialiased edge, and the solid core. Light themes leave the glow's quads out. The strip
     * zigzags between the rows and repeats its first and last vertex, so the triangles joining one
     * needle to the next have no area.
     */
    private fun fillMesh() {
        val count = cells.count
        val glowing = isGlowing
        val first = if (glowing) 0 else 1
        val last = if (glowing) 5 else 4
        val perNeedle = 2 * (last - first + 1) + 2
        vertexCount = count * perNeedle
        val capacity = max(count, cells.columns * cells.rows) * MAX_VERTS_PER_NEEDLE
        if (verts.size < capacity * 2) {
            verts = FloatArray(capacity * 2)
            // The canvas reads as many colours as vertex floats.
            colors = IntArray(capacity * 2)
        }
        val k = density
        val emberR = emberR
        val emberG = emberG
        val emberB = emberB
        val inkR = mix(INK_LIGHT[0], INK_DARK[0], dark)
        val inkG = mix(INK_LIGHT[1], INK_DARK[1], dark)
        val inkB = mix(INK_LIGHT[2], INK_DARK[2], dark)
        val glowScale = 0.16f * dark
        val overAmount = over
        val hw = 0.5f / k
        val needles = cells.needles
        val across = across
        val shades = shades
        for (n in 0 until count) {
            val o = n * ResonanceFieldCells.STRIDE
            val cx = needles[o]
            val cy = needles[o + 1]
            val dx = needles[o + 2]
            val dy = needles[o + 3]
            val hl = needles[o + 4]
            val rad = needles[o + 5]
            val al = needles[o + 6]
            val e = needles[o + 7]
            val warm = needles[o + 8]

            var r = inkR + (emberR - inkR) * warm
            var g = inkG + (emberG - inkG) * warm
            var b = inkB + (emberB - inkB) * warm
            r += (1f - r) * overAmount
            g += (1f - g) * overAmount
            b += (1f - b) * overAmount
            val rgb = (channel(r) shl 16) or (channel(g) shl 8) or channel(b)

            val inner = max(rad - hw, 0f)
            val edge = rad + hw
            val outer = rad + GLOW_REACH
            val glow = al * e * glowScale
            val coreAlpha = ResonanceFieldCells.sat(min(1f, 2f * rad * k) * al + glow * FieldMath.expNeg(inner * inner / 1.5f))
            val edgeAlpha = if (glowing) ResonanceFieldCells.sat(glow * FieldMath.expNeg(edge * edge / 1.5f)) else 0f
            val coreColor = (channel(coreAlpha) shl 24) or rgb
            val edgeColor = (channel(edgeAlpha) shl 24) or rgb

            val length = hl + rad
            val nx = -dy
            val ny = dx
            across[0] = -outer
            across[1] = -edge
            across[2] = -inner
            across[3] = inner
            across[4] = edge
            across[5] = outer
            shades[0] = rgb
            shades[1] = edgeColor
            shades[2] = coreColor
            shades[3] = coreColor
            shades[4] = edgeColor
            shades[5] = rgb
            val startX = cx - dx * length
            val startY = cy - dy * length
            val endX = cx + dx * length
            val endY = cy + dy * length
            var i = n * perNeedle
            putVertex(i, startX + nx * across[first], startY + ny * across[first], shades[first])
            i++
            for (col in first..last) {
                putVertex(i, startX + nx * across[col], startY + ny * across[col], shades[col])
                putVertex(i + 1, endX + nx * across[col], endY + ny * across[col], shades[col])
                i += 2
            }
            putVertex(i, endX + nx * across[last], endY + ny * across[last], shades[last])
        }
    }

    private fun putVertex(index: Int, x: Float, y: Float, color: Int) {
        verts[2 * index] = x * density
        verts[2 * index + 1] = y * density
        colors[index] = color
    }

    companion object {
        private const val MAX_VERTS_PER_NEEDLE = 14
        private const val GLOW_REACH = 2.2f

        private const val EMBER_LIGHT_R = 0.72f
        private const val EMBER_LIGHT_G = 0.24f
        private const val EMBER_LIGHT_B = 0.14f
        private const val EMBER_DARK_R = 0.87f
        private const val EMBER_DARK_G = 0.35f
        private const val EMBER_DARK_B = 0.23f

        private val PAPER_LIGHT = rgb(ResonancePalette.make(dark = false).canvas.toArgb())
        private val PAPER_DARK = rgb(ResonancePalette.make(dark = true).canvas.toArgb())
        private val INK_LIGHT = rgb(ResonancePalette.make(dark = false).fg.toArgb())
        private val INK_DARK = rgb(ResonancePalette.make(dark = true).fg.toArgb())

        private fun rgb(argb: Int) = floatArrayOf(
            ((argb shr 16) and 0xFF) / 255f,
            ((argb shr 8) and 0xFF) / 255f,
            (argb and 0xFF) / 255f,
        )

        private fun mix(a: Float, b: Float, t: Float) = a + (b - a) * t

        private fun channel(x: Float): Int = (ResonanceFieldCells.sat(x) * 255f + 0.5f).toInt()
    }
}

/**
 * Builds frames off the main thread, one at a time: [submit] hands it a frame, [take] returns it
 * once built. Parks while idle; allocates nothing per frame.
 */
internal class ResonanceFieldWorker : Thread("ResonanceField") {
    @Volatile private var job: ResonanceFieldFrame? = null
    @Volatile private var finished: ResonanceFieldFrame? = null
    @Volatile private var quit = false

    init {
        isDaemon = true
        priority = MAX_PRIORITY - 1
    }

    /** No frame is being built. */
    val isIdle: Boolean get() = job == null

    fun submit(frame: ResonanceFieldFrame) {
        finished = null
        job = frame
        LockSupport.unpark(this)
    }

    /** The frame built since the last call, or null. */
    fun take(): ResonanceFieldFrame? {
        if (job != null) return null
        val frame = finished
        finished = null
        return frame
    }

    fun shutdown() {
        quit = true
        LockSupport.unpark(this)
    }

    override fun run() {
        while (!quit) {
            val frame = job
            if (frame == null) {
                LockSupport.park(this)
                continue
            }
            frame.build()
            finished = frame
            job = null
        }
    }
}

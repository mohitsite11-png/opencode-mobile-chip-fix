package ai.opencode.feature.transcript.list

import ai.opencode.core.motion.Motion
import ai.opencode.feature.transcript.selection.TranscriptReplySelection
import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.foundation.MutatePriority
import androidx.compose.foundation.gestures.FlingBehavior
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.lazy.LazyListItemInfo
import androidx.compose.foundation.lazy.LazyListLayoutInfo
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameMillis
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

/** The scrolls the transcript list makes itself. The list is reversed: index 0 is the newest row. */
internal class TranscriptListScroller(
    val state: LazyListState,
    private val scope: CoroutineScope,
    val selection: TranscriptReplySelection,
) {
    var flingBehavior: FlingBehavior? = null

    var glidingToEnd by mutableStateOf(false)
        private set

    var reduceMotion = false

    var selectionHoldsEnd by mutableStateOf(false)
        private set

    var holdsEarlierHistory by mutableStateOf(false)
        private set

    /** True once the reader drags up away from the end until they return to it. */
    private var userDetached by mutableStateOf(false)

    private var glide: Job? = null

    val isAtEnd: Boolean get() = !state.canScrollBackward

    val isFollowing: Boolean get() = isAtEnd && !selectionHoldsEnd && !userDetached && !state.isScrollInProgress && borrowed == null

    val isCoasting: Boolean get() = state.isScrollInProgress || glidingToEnd || borrowed != null

    fun followEnd() {
        userDetached = false
        resizeHold?.cancel()
        resizeHold = null
        state.requestScrollToItem(0)
    }

    fun scrollToEnd() {
        if (selection.isSelected) selection.clear()
        selectionHoldsEnd = false
        userDetached = false
        cancelBorrowedDrag()
        resizeHold?.cancel()
        resizeHold = null
        glide?.cancel()
        glidingToEnd = true
        val job = scope.launch {
            if (reduceMotion) {
                state.scrollToItem(0)
                return@launch
            }
            val screen = visibleHeight()
            val cutTo = (screen * GLIDE_SCREENS).toInt()
            val measured = distanceToEnd()
            val far = if (measured != null) measured > screen * CUT_SCREENS else estimatedDistanceToEnd() > screen * ESTIMATE_CUT_SCREENS
            if (far) {
                state.scrollToItem(0, cutTo)
            }
            glideToEnd(if (far) cutTo else measured ?: estimatedDistanceToEnd(), exact = far || measured != null)
        }
        glide = job
        job.invokeOnCompletion { if (glide === job) glidingToEnd = false }
    }

    private fun visibleHeight(): Int {
        val info = state.layoutInfo
        return info.viewportSize.height - info.beforeContentPadding - info.afterContentPadding
    }

    private fun distanceToEnd(): Int? {
        val newest = state.layoutInfo.visibleItemsInfo.firstOrNull { it.index == 0 } ?: return null
        return maxOf(0, -newest.offset)
    }

    private fun estimatedDistanceToEnd(): Int {
        val rows = state.layoutInfo.visibleItemsInfo
        val newestShown = rows.minByOrNull { it.index } ?: return Int.MAX_VALUE
        val averageHeight = rows.sumOf { it.size } / rows.size
        return maxOf(0, -newestShown.offset) + newestShown.index * averageHeight
    }

    private suspend fun glideToEnd(start: Int, exact: Boolean) {
        val screen = visibleHeight().coerceAtLeast(1)
        val share = (start.toFloat() / screen).coerceIn(0f, 1f)
        val seconds = JUMP_MIN_SECONDS + (JUMP_MAX_SECONDS - JUMP_MIN_SECONDS) * share
        val duration = Motion.millis(seconds) * 1_000_000L
        val limit = Motion.millis(JUMP_LIMIT_SECONDS) * 1_000_000L
        state.scroll {
            val begin = withFrameNanos { it }
            var travelled = 0f
            while (true) {
                val now = withFrameNanos { it }
                val target = distanceToEnd()?.let { travelled + it } ?: if (exact) start.toFloat() else travelled + estimatedDistanceToEnd()
                val fraction = ((now - begin).toFloat() / duration).coerceIn(0f, 1f)
                val position = target * JUMP_EASING.transform(fraction)
                travelled -= scrollBy(-(position - travelled))
                if (fraction >= 1f || distanceToEnd() == 0 || now - begin > limit) break
            }
            distanceToEnd()?.let { if (it > 0) scrollBy(-it.toFloat()) }
        }
    }

    private var resizeHold: Job? = null

    /** [room] is how far the row may move up before what the reader pressed leaves the screen. */
    private class Toggle(val key: Any, val top: Int, val height: Int, val atEnd: Boolean, val room: Int) {
        var target = height
    }

    private var toggle: Toggle? = null

    /** Where the reader last put a finger down, from the top of the list. */
    var pressY: Int? = null

    fun rowToggled(key: Any) {
        val row = state.layoutInfo.visibleItemsInfo.firstOrNull { it.key == key }
        if (row == null || state.isScrollInProgress) {
            toggle = null
            return
        }
        val top = rowTop(row.offset, row.size)
        val pressed = pressY
        pressY = null
        var room = top
        if (pressed != null) room = pressed - state.layoutInfo.afterContentPadding
        val toggled = Toggle(key, top, row.size, isAtEnd, maxOf(room, 0))
        toggle = toggled
        resizeHold?.cancel()
        if (!toggled.atEnd) hold { holdToggledRow(toggled) }
    }

    /** The toggled row has stopped moving: its later growth is the reply's, not the reader's. */
    fun toggleEnded() {
        toggle = null
    }

    fun rowResizing(key: Any, target: Int) {
        if (state.isScrollInProgress) return
        val toggled = toggle ?: return
        if (toggled.key != key) return
        toggled.target = target
        if (toggled.atEnd && target - toggled.height > toggled.room && resizeHold?.isActive != true) {
            hold { holdToggledRow(toggled) }
        }
    }

    private fun hold(step: () -> Unit) {
        resizeHold?.cancel()
        if (!state.isScrollInProgress) step()
        resizeHold = scope.launch {
            val start = withFrameMillis { it }
            var sizes = visibleSizes()
            var still = 0
            while (!state.isScrollInProgress) {
                step()
                val now = withFrameMillis { it }
                // A reader's scroll may have started while the frame was awaited; don't count it.
                if (state.isScrollInProgress) break
                val next = visibleSizes()
                still = if (next == sizes) still + 1 else 0
                sizes = next
                if (still >= SETTLED_FRAMES && now - start > RESIZE_START_MILLIS) break
                if (now - start > RESIZE_HOLD_LIMIT_MILLIS) break
            }
        }
    }

    private fun visibleSizes(): List<Int> = state.layoutInfo.visibleItemsInfo.map { it.size }

    private fun holdToggledRow(toggled: Toggle) {
        if (state.isScrollInProgress) return
        val row = state.layoutInfo.visibleItemsInfo.firstOrNull { it.key == toggled.key } ?: return
        val index = keys().indexOf(toggled.key)
        if (index < 0) return
        val height = visibleHeight()
        var top = toggled.top
        if (toggled.atEnd) {
            // Decided from the target height: the current one is a frame old.
            val growth = toggled.target - toggled.height
            if (growth <= toggled.room) {
                state.requestScrollToItem(0)
                return
            }
            val grown = (row.size - toggled.height).coerceIn(0, growth)
            top = toggled.top - toggled.room * grown / growth
        }
        if (index + 1 < keys().size) {
            // Pinned by the row above: pinning its own bottom trails the growth by a frame.
            state.requestScrollToItem(index + 1, -(height - top))
        } else {
            state.requestScrollToItem(index, -(height - top - row.size))
        }
    }

    private fun rowTop(offset: Int, size: Int): Int = visibleHeight() - offset - size

    var keys: () -> List<Any> = { emptyList() }

    fun scrollToTop(): Boolean {
        cancelBorrowedDrag()
        userDetached = true
        val last = state.layoutInfo.totalItemsCount - 1
        if (last < 0) return false
        scope.launch { state.animateScrollToItem(last) }
        return true
    }

    private var anchorKey: Any? = null
    private var anchorVisualTop = 0
    private val previousOffsets = HashMap<Any, Int>()
    private val previousHeights = HashMap<Any, Int>()
    private var previousViewportHeight = 0
    private var previousBeforePadding = 0
    private var correcting = false

    /**
     * Keeps a browsing reader's viewport stationary when content streams, grows, or arrives at the
     * bottom of the reversed list. Runs in [onGloballyPositioned] right after layout and before
     * draw, doing nothing when visible rows haven't moved so off-screen streaming never touches the
     * scroll state or resets the cache window.
     */
    fun onListPositioned(restoring: Boolean) {
        val info = state.layoutInfo
        val visible = info.visibleItemsInfo
        val viewportHeight = info.viewportSize.height
        if (visible.isEmpty() || viewportHeight <= 0) {
            anchorKey = null
            previousOffsets.clear()
            previousHeights.clear()
            previousViewportHeight = 0
            previousBeforePadding = 0
            return
        }
        val viewportSame = viewportHeight == previousViewportHeight && info.beforeContentPadding == previousBeforePadding
        val browsing = !isAtEnd || userDetached || selectionHoldsEnd
        val shouldHold = browsing && !glidingToEnd && !restoring && resizeHold?.isActive != true && toggle == null && viewportSame

        if (shouldHold && !correcting) {
            if (!state.isScrollInProgress) {
                val savedKey = anchorKey
                if (savedKey != null) {
                    val currentAnchor = visible.firstOrNull { it.key == savedKey }
                    if (currentAnchor != null) {
                        val moved = visualTop(info, currentAnchor) - anchorVisualTop
                        if (moved != 0) {
                            // Negative moved means rows shifted up; scroll forward (by > 0) to put them back.
                            scrollByPreDraw(info, visible, -moved)
                            return
                        }
                    } else {
                        // A large insertion pushed the saved anchor off the top in one layout; put it back.
                        val index = keys().indexOf(savedKey)
                        if (index >= 0) {
                            val fromBottom = viewportHeight - info.beforeContentPadding - anchorVisualTop
                            val targetIndex = if (index + 1 < info.totalItemsCount) index + 1 else index
                            val targetOffset = if (index + 1 < info.totalItemsCount) -fromBottom else 0
                            applyScrollToItemPreDraw(info, targetIndex, targetOffset)
                            return
                        }
                    }
                }
            } else {
                // While actively dragging or flinging, the reader's own scroll moves visualTop, so
                // compare the span between the lowest still-visible item and the reading anchor:
                // user travel cancels out, leaving only content growth/insertions below the anchor.
                val anchor = anchorKey?.let { key -> visible.firstOrNull { it.key == key && key in previousOffsets && key in previousHeights } }
                    ?: pickAnchor(info)?.takeIf { it.key in previousOffsets && it.key in previousHeights }
                val deltaHeight = if (anchor != null) {
                    val refBottom = visible.firstOrNull { it.index <= anchor.index && it.key in previousOffsets }
                    if (refBottom != null) {
                        val oldSpan = (previousOffsets[anchor.key]!! + previousHeights[anchor.key]!!) - previousOffsets[refBottom.key]!!
                        val newSpan = (anchor.offset + anchor.size) - refBottom.offset
                        newSpan - oldSpan
                    } else {
                        visibleHeightDelta(visible, anchor.index)
                    }
                } else {
                    pickAnchor(info)?.let { visibleHeightDelta(visible, it.index) } ?: 0
                }
                if (deltaHeight != 0) {
                    recordViewportAndMetrics(info)
                    correcting = true
                    try {
                        // Adjusts synchronously without touching MutatorMutex, so the active drag/fling continues.
                        state.dispatchRawDelta(deltaHeight.toFloat())
                    } finally {
                        correcting = false
                    }
                    recordAnchor(state.layoutInfo)
                    return
                }
            }
        }

        recordAnchor(info)
    }

    private fun visibleHeightDelta(visible: List<LazyListItemInfo>, maxIndex: Int): Int {
        var delta = 0
        for (item in visible) {
            if (item.index <= maxIndex) {
                val old = previousHeights[item.key]
                if (old != null && old != item.size) delta += item.size - old
            }
        }
        return delta
    }

    private fun scrollByPreDraw(info: LazyListLayoutInfo, visible: List<LazyListItemInfo>, by: Int) {
        var targetIndex = state.firstVisibleItemIndex
        var targetOffset = state.firstVisibleItemScrollOffset + by
        if (by > 0) {
            for (item in visible) {
                if (item.index < targetIndex) continue
                if (item.index != targetIndex) break
                if (targetOffset < item.size || targetIndex + 1 >= info.totalItemsCount) break
                targetOffset -= item.size
                targetIndex += 1
            }
        } else if (targetIndex == 0) {
            targetOffset = targetOffset.coerceAtLeast(0)
        }
        if (targetIndex == state.firstVisibleItemIndex && targetOffset == state.firstVisibleItemScrollOffset) {
            recordAnchor(info)
            return
        }
        applyScrollToItemPreDraw(info, targetIndex, targetOffset)
    }

    private fun applyScrollToItemPreDraw(info: LazyListLayoutInfo, index: Int, offset: Int) {
        recordViewportAndMetrics(info)
        correcting = true
        try {
            // UNDISPATCHED forces remeasure synchronously before Android draws this frame.
            scope.launch(start = CoroutineStart.UNDISPATCHED) {
                state.scrollToItem(index, offset)
            }
        } finally {
            correcting = false
        }
        recordAnchor(state.layoutInfo)
    }

    private fun recordViewportAndMetrics(info: LazyListLayoutInfo) {
        previousViewportHeight = info.viewportSize.height
        previousBeforePadding = info.beforeContentPadding
        previousOffsets.clear()
        previousHeights.clear()
        for (item in info.visibleItemsInfo) {
            previousOffsets[item.key] = item.offset
            previousHeights[item.key] = item.size
        }
    }

    private fun recordAnchor(info: LazyListLayoutInfo) {
        recordViewportAndMetrics(info)
        val anchor = pickAnchor(info)
        anchorKey = anchor?.key
        anchorVisualTop = anchor?.let { visualTop(info, it) } ?: 0
    }

    /**
     * The topmost visible transcript row whose top starts on screen (below the header), or else the
     * topmost visible row when one tall row fills the viewport. Matches iOS's reading anchor and
     * lets a row straddling the top edge grow upward off-screen without pushing rows below it down.
     */
    private fun pickAnchor(info: LazyListLayoutInfo): LazyListItemInfo? {
        val visibleTop = info.afterContentPadding
        val visibleBottom = info.viewportSize.height - info.beforeContentPadding
        val rows = info.visibleItemsInfo.filter { item ->
            item.key != TranscriptItemID.History.key &&
                visualTop(info, item) + item.size > visibleTop
        }
        return rows
            .filter { visualTop(info, it) in visibleTop until visibleBottom }
            .minByOrNull { visualTop(info, it) }
            ?: rows.minByOrNull { visualTop(info, it) }
    }

    private fun visualTop(info: LazyListLayoutInfo, item: LazyListItemInfo): Int =
        info.viewportSize.height - info.beforeContentPadding - item.offset - item.size

    fun showRowTop(index: Int): Job = scope.launch {
        holdsEarlierHistory = true
        userDetached = true
        snapshotFlow { state.layoutInfo }.drop(1).first()
        if (state.layoutInfo.visibleItemsInfo.none { it.index == index }) {
            if (index >= state.layoutInfo.totalItemsCount) return@launch
            state.scrollToItem(index)
        }
        val info = state.layoutInfo
        val row = info.visibleItemsInfo.firstOrNull { it.index == index } ?: return@launch
        val visibleHeight = info.viewportSize.height - info.beforeContentPadding - info.afterContentPadding
        // Offsets count up from the bottom.
        val distance = (row.offset + row.size - visibleHeight).toFloat()
        if (reduceMotion) state.scrollBy(distance) else state.animateScrollBy(distance)
    }

    fun selectionActiveChanged(active: Boolean, byReader: Boolean) {
        if (active) {
            if (isAtEnd) selectionHoldsEnd = true
            return
        }
        if (!byReader) selectionHoldsEnd = false
        if (selectionHoldsEnd) {
            selectionHoldsEnd = false
            scrollToEnd()
        }
    }

    fun selectionScrolled() {
        selectionHoldsEnd = false
    }

    fun scrollInProgressChanged(scrolling: Boolean) {
        if (!scrolling) {
            if (isAtEnd) userDetached = false
            if (selection.isSelected && !selection.isDragging && !selection.menuWanted) selection.presentMenu()
        }
    }

    val nestedScrollConnection = object : NestedScrollConnection {
        override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
            if (source == NestedScrollSource.UserInput) {
                selectionHoldsEnd = false
                holdsEarlierHistory = false
                pressY = null
                glide?.cancel()
                // A reader's scroll wins over any in-flight hold: stop re-pinning rows under their finger.
                resizeHold?.cancel()
                resizeHold = null
                if (available.y > 0f) userDetached = true
            }
            return Offset.Zero
        }

        override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
            if ((consumed.y < 0f || available.y < 0f) && isAtEnd) userDetached = false
            return Offset.Zero
        }
    }

    private sealed interface BorrowedStep {
        data class Move(val by: Float) : BorrowedStep
        data class Fling(val velocity: Float) : BorrowedStep
    }

    private class BorrowedDragRun {
        val steps = Channel<BorrowedStep>(Channel.UNLIMITED)
        var released = false
        var job: Job? = null
    }

    private var borrowed: BorrowedDragRun? = null

    private var borrowedHeld = false

    fun handleBorrowedDrag(event: TranscriptBorrowedDrag.Event) {
        when (event) {
            is TranscriptBorrowedDrag.Event.Moved -> {
                if (borrowedHeld) return
                if (event.dy > 0f) userDetached = true
                var run = borrowed
                if (run == null) {
                    run = startBorrowedDrag()
                    if (run == null) return
                }
                // Reversed list: a finger moving down scrolls forward.
                run.steps.trySend(BorrowedStep.Move(event.dy))
            }
            is TranscriptBorrowedDrag.Event.Ended -> {
                borrowedHeld = false
                val run = borrowed ?: return
                run.released = true
                run.steps.trySend(BorrowedStep.Fling(event.velocity))
                run.steps.close()
            }
        }
    }

    private fun startBorrowedDrag(): BorrowedDragRun? {
        if (state.isScrollInProgress && borrowed == null && !glidingToEnd) {
            borrowedHeld = true
            return null
        }
        glide?.cancel()
        resizeHold?.cancel()
        resizeHold = null
        selectionHoldsEnd = false
        holdsEarlierHistory = false
        val run = BorrowedDragRun()
        borrowed = run
        run.job = scope.launch {
            var finished = false
            try {
                state.scroll(MutatePriority.UserInput) {
                    for (step in run.steps) {
                        when (step) {
                            is BorrowedStep.Move -> scrollBy(step.by)
                            is BorrowedStep.Fling -> {
                                val fling = flingBehavior
                                if (fling != null && step.velocity != 0f) {
                                    with(fling) { performFling(step.velocity) }
                                }
                            }
                        }
                        if (isAtEnd) userDetached = false
                    }
                }
                finished = true
            } finally {
                if (borrowed === run) borrowed = null
                if (!finished && !run.released) borrowedHeld = true
            }
        }
        return run
    }

    fun cancelBorrowedDrag() {
        val run = borrowed ?: return
        borrowed = null
        if (!run.released) borrowedHeld = true
        run.steps.close()
        run.job?.cancel()
    }

    private companion object {
        const val GLIDE_SCREENS = 1f
        const val CUT_SCREENS = 1.25f

        const val ESTIMATE_CUT_SCREENS = 2f

        const val JUMP_MIN_SECONDS = 0.35
        const val JUMP_MAX_SECONDS = 0.55

        val JUMP_EASING = CubicBezierEasing(0.2f, 0f, 0f, 1f)

        const val JUMP_LIMIT_SECONDS = 1.5

        const val RESIZE_START_MILLIS = 100L
        const val SETTLED_FRAMES = 3
        const val RESIZE_HOLD_LIMIT_MILLIS = 5_000L
    }
}

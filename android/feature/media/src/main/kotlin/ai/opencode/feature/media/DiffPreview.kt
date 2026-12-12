package ai.opencode.feature.media

import ai.opencode.core.ui.OpenCodeFonts
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

/** A unified diff's changed lines, tinted, without the file headers. A line that doesn't fit is cut unless [wraps]. */
@Composable
fun DiffPreview(lines: List<DiffPreviewLines.Line>, modifier: Modifier = Modifier, wraps: Boolean = false) {
    val colors = OpenCodeTheme.colors
    Column(modifier) {
        for (line in lines) {
            val (foreground, fill) = when (line.kind) {
                DiffPreviewLines.Kind.Added -> colors.diffAddedText to colors.diffAddedFill
                DiffPreviewLines.Kind.Removed -> colors.diffRemovedText to colors.diffRemovedFill
                DiffPreviewLines.Kind.Context -> colors.text to Color.Transparent
                DiffPreviewLines.Kind.Hunk -> colors.secondaryText to Color.Transparent
            }
            val body = line.text.drop(1)
            val spoken = when (line.kind) {
                DiffPreviewLines.Kind.Added -> stringResource(R.string.media_diff_added_description, body)
                DiffPreviewLines.Kind.Removed -> stringResource(R.string.media_diff_removed_description, body)
                DiffPreviewLines.Kind.Context, DiffPreviewLines.Kind.Hunk -> body
            }
            Text(
                line.text.ifEmpty { " " },
                style = OpenCodeTextStyles.footnote.copy(fontFamily = OpenCodeFonts.monospace),
                color = foreground,
                maxLines = if (wraps) Int.MAX_VALUE else 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier
                    .fillMaxWidth()
                    .background(fill)
                    .padding(horizontal = 6.dp)
                    .semantics { contentDescription = spoken },
            )
        }
    }
}

object DiffPreviewLines {
    enum class Kind { Added, Removed, Context, Hunk }

    data class Line(val kind: Kind, val text: String)

    fun lines(patch: String, limit: Int = 60): List<Line> {
        val result = mutableListOf<Line>()
        for (line in patch.split("\n")) {
            if (line.startsWith("Index:") || line.startsWith("===") || line.startsWith("---") || line.startsWith("+++") || line.startsWith("\\")) continue
            val kind = when {
                line.startsWith("@@") -> Kind.Hunk
                line.startsWith("+") -> Kind.Added
                line.startsWith("-") -> Kind.Removed
                else -> Kind.Context
            }
            if (kind == Kind.Context && line.isEmpty() && result.isEmpty()) continue
            result += Line(kind, line)
            if (result.size == limit) break
        }
        while (result.lastOrNull()?.let { it.kind == Kind.Context && it.text.isEmpty() } == true) result.removeAt(result.lastIndex)
        return result
    }

    /** A diff of one replaced passage, with the lines both versions share at either end as context. */
    fun replacement(old: String, new: String): List<Line> {
        val oldLines = if (old.isEmpty()) emptyList() else old.split("\n")
        val newLines = if (new.isEmpty()) emptyList() else new.split("\n")
        var start = 0
        while (start < oldLines.size && start < newLines.size && oldLines[start] == newLines[start]) start += 1
        var end = 0
        while (end < oldLines.size - start && end < newLines.size - start && oldLines[oldLines.size - 1 - end] == newLines[newLines.size - 1 - end]) end += 1
        val result = mutableListOf<Line>()
        for (line in oldLines.subList(0, start)) result += Line(Kind.Context, " $line")
        for (line in oldLines.subList(start, oldLines.size - end)) result += Line(Kind.Removed, "-$line")
        for (line in newLines.subList(start, newLines.size - end)) result += Line(Kind.Added, "+$line")
        for (line in oldLines.subList(oldLines.size - end, oldLines.size)) result += Line(Kind.Context, " $line")
        return result
    }
}

package com.example.argus.mobile.ui.components

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/**
 * Rolling line chart of percentage samples (0...100) on a fixed vertical scale, newest on the
 * right. The horizontal axis always spans [capacity] samples, so the line grows in from the
 * right instead of rescaling while the first minute fills up.
 *
 * Deliberately not animated: the data itself moves once per second (DESIGN.md §4.2).
 */
@Composable
fun Sparkline(
    samples: List<Float>,
    lineColor: Color,
    contentDescription: String,
    modifier: Modifier = Modifier,
    capacity: Int = 60,
    height: Dp = 56.dp,
) {
    val gridColor = MaterialTheme.colorScheme.outlineVariant
    val fillColor = lineColor.copy(alpha = FILL_ALPHA)

    Canvas(
        modifier = modifier
            .fillMaxWidth()
            .height(height)
            .clearAndSetSemantics { this.contentDescription = contentDescription },
    ) {
        val strokeWidth = 2.dp.toPx()
        val inset = strokeWidth / 2f
        val chartHeight = size.height - strokeWidth
        val slots = (capacity - 1).coerceAtLeast(1)
        val step = size.width / slots

        fun y(value: Float): Float = inset + chartHeight * (1f - value.coerceIn(0f, 100f) / 100f)

        // Baseline and midline: enough reference to read "about half" without numbers.
        val gridStroke = 1.dp.toPx()
        drawLine(gridColor, Offset(0f, y(0f)), Offset(size.width, y(0f)), gridStroke)
        drawLine(gridColor, Offset(0f, y(50f)), Offset(size.width, y(50f)), gridStroke)

        val visible = samples.takeLast(capacity)
        if (visible.isEmpty()) return@Canvas
        val firstX = size.width - step * (visible.size - 1)

        if (visible.size == 1) {
            drawCircle(lineColor, radius = strokeWidth, center = Offset(size.width - strokeWidth, y(visible[0])))
            return@Canvas
        }

        val line = Path()
        visible.forEachIndexed { index, value ->
            val x = firstX + step * index
            if (index == 0) line.moveTo(x, y(value)) else line.lineTo(x, y(value))
        }
        val area = Path().apply {
            addPath(line)
            lineTo(size.width, y(0f))
            lineTo(firstX, y(0f))
            close()
        }
        drawPath(area, fillColor)
        drawPath(line, lineColor, style = Stroke(width = strokeWidth, cap = StrokeCap.Round, join = StrokeJoin.Round))
    }
}

private const val FILL_ALPHA = 0.14f

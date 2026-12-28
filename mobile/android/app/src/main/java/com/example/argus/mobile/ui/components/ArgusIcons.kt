package com.example.argus.mobile.ui.components

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.unit.dp

/**
 * The few telemetry glyphs the app needs, drawn on a 24 dp grid. They are defined here instead
 * of pulling in the multi-megabyte extended Material icon set. The fill is a mask only: every
 * use site tints the icon with a semantic role.
 */
object ArgusIcons {
    /** Processor: a chip with pins. */
    val Cpu: ImageVector by lazy {
        icon(
            "Cpu",
            "M7 5h10a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2z M7 7v10h10V7z " +
                "M10 10h4v4h-4z M9 2h2v3H9z M13 2h2v3h-2z M9 19h2v3H9z M13 19h2v3h-2z " +
                "M2 9h3v2H2z M2 13h3v2H2z M19 9h3v2h-3z M19 13h3v2h-3z",
        )
    }

    /** Memory: a RAM module. */
    val Memory: ImageVector by lazy {
        icon(
            "Memory",
            "M3 6h18a1 1 0 0 1 1 1v9a1 1 0 0 1-1 1h-1v2h-2v-2h-2v2h-2v-2h-2v2H10v-2H8v2H6v-2H3" +
                "a1 1 0 0 1-1-1V7a1 1 0 0 1 1-1z M4 8v7h16V8z M6 10h3v3H6z M10.5 10h3v3h-3z M15 10h3v3h-3z",
        )
    }

    /** Network: one arrow up, one arrow down. */
    val Network: ImageVector by lazy {
        icon("Network", "M7 3l4 4.5H8V14H6V7.5H3z M17 21l-4-4.5h3V10h2v6.5h3z")
    }

    /** Sensors: a gauge. */
    val Gauge: ImageVector by lazy {
        icon(
            "Gauge",
            "M12 5a9 9 0 0 0-9 9c0 1.8.5 3.5 1.5 5h15a9 9 0 0 0 1.5-5 9 9 0 0 0-9-9z " +
                "M12 7a7 7 0 0 1 7 7c0 1-.2 2-.6 3H5.6A7 7 0 0 1 12 7z " +
                "M11 14.6l4.2-4.4 1.2 1-3.3 5.1a1.6 1.6 0 1 1-2.1-1.7z",
        )
    }

    /** A desktop host. */
    val Host: ImageVector by lazy {
        icon(
            "Host",
            "M4 4h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2h-6v2h3v2H7v-2h3v-2H4a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2z M4 6v10h16V6z",
        )
    }

    private fun icon(name: String, pathData: String): ImageVector =
        ImageVector.Builder(
            name = "Argus.$name",
            defaultWidth = 24.dp,
            defaultHeight = 24.dp,
            viewportWidth = 24f,
            viewportHeight = 24f,
        ).addPath(
            pathData = addPathNodes(pathData),
            fill = SolidColor(Color.Black),
            pathFillType = PathFillType.EvenOdd,
        ).build()
}

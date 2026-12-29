package com.example.argus.mobile.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Notifications
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteScaffold
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteType
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.navigation.NavDestination.Companion.hasRoute
import androidx.navigation.NavGraph.Companion.findStartDestination
import androidx.navigation.NavHostController
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.rememberNavController
import com.example.argus.mobile.ui.components.ArgusIcons
import com.example.argus.mobile.ui.theme.ArgusSpacing
import kotlin.reflect.KClass
import kotlinx.serialization.Serializable

@Serializable
data object FleetRoute

@Serializable
data object AiRoute

@Serializable
data object AlertsRoute

@Serializable
data object SettingsRoute

@Serializable
data class HostDetailRoute(val hostId: String)

private enum class TopLevelDestination(
    val label: String,
    val icon: ImageVector,
    val route: Any,
    val routeClass: KClass<*>,
) {
    FLEET("Fleet", ArgusIcons.Host, FleetRoute, FleetRoute::class),
    AI("AI", ArgusIcons.Cpu, AiRoute, AiRoute::class),
    ALERTS("Alerts", Icons.Outlined.Notifications, AlertsRoute, AlertsRoute::class),
    SETTINGS("Settings", Icons.Outlined.Settings, SettingsRoute, SettingsRoute::class),
}

/** Window width from which the navigation rail replaces the bottom navigation bar. */
private val MediumWidthLowerBound = 600.dp

/**
 * App shell with adaptive navigation (SYSTEM.md §3.3): four tabs — Fleet, AI, Alerts, Settings —
 * as a navigation bar in compact-width windows and a navigation rail from medium width up
 * (tablets, foldables, phones in landscape), where vertical space is the scarcer dimension.
 * The host detail screen is a pushed drill-down, so navigation chrome is hidden there to give
 * telemetry the whole window.
 */
@Composable
fun ArgusApp() {
    val navController = rememberNavController()
    val backStackEntry by navController.currentBackStackEntryAsState()
    val destination = backStackEntry?.destination
    val current = TopLevelDestination.entries.firstOrNull { destination?.hasRoute(it.routeClass) == true }
    val onTopLevel = destination == null || current != null

    BoxWithConstraints(modifier = Modifier.fillMaxSize()) {
        val layoutType = when {
            !onTopLevel -> NavigationSuiteType.None
            maxWidth >= MediumWidthLowerBound -> NavigationSuiteType.NavigationRail
            else -> NavigationSuiteType.NavigationBar
        }
        ArgusNavigation(navController, current, layoutType)
    }
}

@Composable
private fun ArgusNavigation(
    navController: NavHostController,
    current: TopLevelDestination?,
    layoutType: NavigationSuiteType,
) {
    NavigationSuiteScaffold(
        layoutType = layoutType,
        navigationSuiteItems = {
            TopLevelDestination.entries.forEach { item ->
                item(
                    selected = item == current,
                    onClick = {
                        navController.navigate(item.route) {
                            popUpTo(navController.graph.findStartDestination().id) { saveState = true }
                            launchSingleTop = true
                            restoreState = true
                        }
                    },
                    icon = { Icon(item.icon, contentDescription = null) },
                    label = { Text(item.label) },
                )
            }
        },
    ) {
        NavHost(navController = navController, startDestination = FleetRoute) {
            composable<FleetRoute> {
                FleetScreen(onOpenHost = { hostId -> navController.navigate(HostDetailRoute(hostId)) })
            }
            composable<AiRoute> {
                EmptyTabScreen(
                    topBarTitle = "AI",
                    heading = "Local AI",
                    icon = ArgusIcons.Cpu,
                    message = "Local AI engine metrics appear here when streamed by a paired host.",
                )
            }
            composable<AlertsRoute> {
                EmptyTabScreen(
                    topBarTitle = "Alerts",
                    heading = "Alerts",
                    icon = Icons.Outlined.Notifications,
                    message = "No active alerts.",
                )
            }
            composable<SettingsRoute> { SettingsScreen() }
            composable<HostDetailRoute> {
                HostDetailScreen(onBack = { navController.popBackStack() })
            }
        }
    }
}

/**
 * A factual empty state for a tab with nothing to show yet (SYSTEM.md §4, Empty state: one
 * sentence what this is; no illustration beyond the tab's own glyph, no emoji).
 */
@OptIn(ExperimentalMaterial3Api::class) // TopAppBar
@Composable
private fun EmptyTabScreen(
    topBarTitle: String,
    heading: String,
    icon: ImageVector,
    message: String,
) {
    Scaffold(
        topBar = { TopAppBar(title = { Text(topBarTitle) }) },
        contentWindowInsets = WindowInsets.safeDrawing,
    ) { innerPadding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
            contentAlignment = Alignment.Center,
        ) {
            Column(
                modifier = Modifier.padding(ArgusSpacing.xl),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(ArgusSpacing.sm),
            ) {
                Icon(
                    icon,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.size(ArgusSpacing.xxxl),
                )
                Text(heading, style = MaterialTheme.typography.titleMedium)
                Text(
                    message,
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.Center,
                )
            }
        }
    }
}

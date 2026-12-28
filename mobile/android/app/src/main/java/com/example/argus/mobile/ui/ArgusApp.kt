package com.example.argus.mobile.ui

import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteScaffold
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteType
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.unit.dp
import androidx.navigation.NavDestination.Companion.hasRoute
import androidx.navigation.NavGraph.Companion.findStartDestination
import androidx.navigation.NavHostController
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.rememberNavController
import com.example.argus.mobile.ui.components.ArgusIcons
import kotlin.reflect.KClass
import kotlinx.serialization.Serializable

@Serializable
data object FleetRoute

@Serializable
data object AboutRoute

@Serializable
data class HostDetailRoute(val hostId: String)

private enum class TopLevelDestination(
    val label: String,
    val icon: ImageVector,
    val route: Any,
    val routeClass: KClass<*>,
) {
    FLEET("Fleet", ArgusIcons.Host, FleetRoute, FleetRoute::class),
    ABOUT("About", Icons.Outlined.Info, AboutRoute, AboutRoute::class),
}

/** Window width from which the navigation rail replaces the bottom navigation bar. */
private val MediumWidthLowerBound = 600.dp

/**
 * App shell with adaptive navigation: a navigation bar in compact-width windows and a navigation
 * rail from medium width up (tablets, foldables, phones in landscape), where vertical space is
 * the scarcer dimension. The host detail screen is a focused drill-down, so navigation chrome is
 * hidden there to give telemetry the whole window.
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
            composable<AboutRoute> { AboutScreen() }
            composable<HostDetailRoute> {
                HostDetailScreen(onBack = { navController.popBackStack() })
            }
        }
    }
}

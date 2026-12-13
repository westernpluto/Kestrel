package app.kestrel.desktop.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Explore
import androidx.compose.material.icons.filled.Favorite
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.outlined.Explore
import androidx.compose.material.icons.outlined.FavoriteBorder
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationRail
import androidx.compose.material3.NavigationRailItem
import androidx.compose.material3.NavigationRailItemDefaults
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.kestrel.data.FollowingStore

@Composable
fun App() {
    val snackbar = remember { SnackbarHostState() }
    LaunchedEffect(FollowingStore.notice) {
        val notice = FollowingStore.notice ?: return@LaunchedEffect
        snackbar.showSnackbar(notice)
        FollowingStore.notice = null
    }
    androidx.compose.material3.Surface(color = Color.Black, contentColor = Color.White, modifier = Modifier.fillMaxSize()) {
    Box(Modifier.fillMaxSize()) {
        val player = Nav.player
        if (player != null && Nav.fullscreen) {
            PlayerScreen(player)
        } else {
            Row(Modifier.fillMaxSize()) {
                Rail()
                Box(Modifier.weight(1f).fillMaxHeight()) {
                    if (player != null) {
                        PlayerScreen(player)
                    } else {
                        when (val route = Nav.current) {
                            is Route.TabRoot -> when (route.tab) {
                                Tab.Following -> FollowingScreen()
                                Tab.Browse -> BrowseScreen()
                                Tab.Search -> SearchScreen()
                                Tab.Settings -> SettingsScreen()
                            }
                            is Route.CategoryPage -> CategoryScreen(route.category)
                            is Route.ChannelPage -> ChannelScreen(route.channel)
                        }
                    }
                }
            }
        }
        SnackbarHost(snackbar, Modifier.align(Alignment.BottomCenter).padding(16.dp))
        SignInDialog()
    }
    }
}

@Composable
private fun Rail() {
    NavigationRail(containerColor = Surface1, modifier = Modifier.fillMaxHeight()) {
        Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.padding(vertical = 14.dp)) {
            androidx.compose.foundation.Image(painterResource("icon.png"), "Kestrel", Modifier.size(36.dp))
        }
        Spacer(Modifier.height(8.dp))
        RailItem(Tab.Following, Icons.Default.Favorite, Icons.Outlined.FavoriteBorder)
        RailItem(Tab.Browse, Icons.Default.Explore, Icons.Outlined.Explore)
        RailItem(Tab.Search, Icons.Default.Search, Icons.Default.Search)
        Spacer(Modifier.weight(1f))
        RailItem(Tab.Settings, Icons.Default.Settings, Icons.Outlined.Settings)
        Spacer(Modifier.height(12.dp))
    }
}

@Composable
private fun RailItem(tab: Tab, selectedIcon: androidx.compose.ui.graphics.vector.ImageVector, icon: androidx.compose.ui.graphics.vector.ImageVector) {
    val selected = Nav.tab == tab && Nav.player == null
    NavigationRailItem(
        selected = selected,
        onClick = {
            Nav.closePlayer()
            Nav.select(tab)
        },
        icon = { Icon(if (selected) selectedIcon else icon, tab.title) },
        label = { Text(tab.title, fontSize = 12.sp) },
        colors = NavigationRailItemDefaults.colors(
            selectedIconColor = Color.Black,
            indicatorColor = AccentTeal,
            selectedTextColor = AccentTeal,
            unselectedIconColor = Secondary,
            unselectedTextColor = Secondary,
        ),
    )
}

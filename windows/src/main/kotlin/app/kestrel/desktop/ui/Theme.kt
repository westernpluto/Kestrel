package app.kestrel.desktop.ui

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

// The same colors as the phone apps.
val AccentTeal = Color(0xFF29C7B8)
val LiveRed = Color(0xFFEB3345)
val Surface1 = Color(0xFF111114)
val Surface2 = Color(0xFF1C1C20)
val Surface3 = Color(0xFF26262B)
val Secondary = Color(0xFFA6A6AD)
val Tertiary = Color(0xFF6E6E75)

private val colors = darkColorScheme(
    primary = AccentTeal,
    onPrimary = Color.Black,
    secondary = AccentTeal,
    onSecondary = Color.Black,
    background = Color.Black,
    onBackground = Color.White,
    surface = Surface1,
    onSurface = Color.White,
    surfaceVariant = Surface2,
    onSurfaceVariant = Secondary,
    surfaceContainer = Surface2,
    surfaceContainerHigh = Surface3,
    outline = Color(0xFF3A3A40),
    error = Color(0xFFFF8A3D),
)

@Composable
fun KestrelTheme(content: @Composable () -> Unit) {
    MaterialTheme(colorScheme = colors, typography = Typography(), content = content)
}

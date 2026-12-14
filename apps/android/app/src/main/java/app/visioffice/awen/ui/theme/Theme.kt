package app.visioffice.awen.ui.theme

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

val AwenBgRoot = Color(0xFF0C0D11)
val AwenBgSidebar = Color(0xFF12141B)
val AwenBgSurface = Color(0xFF181B24)
val AwenAccent = Color(0xFF6366F1)
val AwenAgentCyan = Color(0xFF38BDF8)
val AwenGreen = Color(0xFF22C55E)

private val DarkPalette = darkColorScheme(
    primary = AwenAccent,
    secondary = AwenAgentCyan,
    tertiary = AwenGreen,
    background = AwenBgRoot,
    surface = AwenBgSidebar,
    surfaceVariant = AwenBgSurface,
    onPrimary = Color.White,
    onBackground = Color(0xFFF3F4F6),
    onSurface = Color(0xFFF3F4F6),
)

@Composable
fun AwenTheme(content: @Composable () -> Unit) {
    MaterialTheme(
        colorScheme = DarkPalette,
        content = content,
    )
}

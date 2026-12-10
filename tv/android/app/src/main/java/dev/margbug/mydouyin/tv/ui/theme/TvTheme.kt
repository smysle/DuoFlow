package dev.margbug.mydouyin.tv.ui.theme

import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.tv.material3.MaterialTheme
import androidx.tv.material3.Typography
import androidx.tv.material3.darkColorScheme
import dev.margbug.mydouyin.tv.core.Mode
import dev.margbug.mydouyin.tv.core.ModeInfo

/** 10-foot layout constants: a 960x540dp canvas (1920x1080) with a 5% overscan safe area. */
object TvDims {
    val overscanH = 48.dp
    val overscanV = 27.dp
    val railCollapsed = 64.dp
    val railExpanded = 210.dp
    val focusBorder = 3.dp
    const val FOCUS_SCALE = 1.06f
    const val FOCUS_ANIM_MS = 160
    const val MARQUEE_DELAY_MS = 600
    const val HERO_DEBOUNCE_MS = 400L
    val gap = 16.dp
}

object TvColors {
    val ground = Color.Black
    val surface = Color(0xFF111114)
    val surfaceHigh = Color(0xFF1C1C21)
    val text = Color(0xFFF5F5F7)
    val textDim = Color(0xFFA1A1AA)
    val textFaint = Color(0xFF71717A)
    val danger = Color(0xFFFF453A)
    val ok = Color(0xFF30D158)

    /**
     * The focused item, told apart from across the room on a dark screen (#311): a white ring, as the mode's
     * accent (红果's red, MyTV's violet) is too dark on black, and a fill well above every resting surface.
     * Selected (a tab, the current episode) keeps the accent tint and never gets the ring.
     */
    val focusRing = Color.White
    val focusFill = Color(0xFF4E4E5E)
    val focusPillFill = Color(0xFFF5F5F7)
    val focusPillText = Color(0xFF0B0B0E)
    val focusInnerScrim = Color(0xCC000000)
}

val LocalAccent = staticCompositionLocalOf { Color(Mode.TVBOX.fallbackAccent) }

fun accentOf(mode: Mode, info: ModeInfo?): Color =
    info?.accentColor?.let(::parseHex) ?: Color(mode.fallbackAccent)

fun parseHex(hex: String): Color? {
    val h = hex.trim().removePrefix("#")
    val v = h.toLongOrNull(16) ?: return null
    return when (h.length) {
        6 -> Color(0xFF000000 or v)
        8 -> Color(v)
        else -> null
    }
}

/** Large-screen type scale: titles 24–28sp, sections 18–20sp, cards 15–16sp, meta never under 12sp. */
private val TvType = Typography(
    displaySmall = TextStyle(fontSize = 34.sp, fontWeight = FontWeight.Bold),
    headlineMedium = TextStyle(fontSize = 28.sp, fontWeight = FontWeight.Bold),
    headlineSmall = TextStyle(fontSize = 24.sp, fontWeight = FontWeight.SemiBold),
    titleLarge = TextStyle(fontSize = 20.sp, fontWeight = FontWeight.SemiBold),
    titleMedium = TextStyle(fontSize = 18.sp, fontWeight = FontWeight.SemiBold),
    titleSmall = TextStyle(fontSize = 16.sp, fontWeight = FontWeight.Medium),
    bodyLarge = TextStyle(fontSize = 16.sp),
    bodyMedium = TextStyle(fontSize = 15.sp),
    bodySmall = TextStyle(fontSize = 13.sp),
    labelLarge = TextStyle(fontSize = 15.sp, fontWeight = FontWeight.Medium),
    labelMedium = TextStyle(fontSize = 13.sp, fontWeight = FontWeight.Medium),
    labelSmall = TextStyle(fontSize = 12.sp),
)

@Composable
fun MyDouyinTvTheme(accent: Color, content: @Composable () -> Unit) {
    MaterialTheme(
        colorScheme = darkColorScheme(
            primary = accent,
            onPrimary = Color.White,
            background = TvColors.ground,
            onBackground = TvColors.text,
            surface = TvColors.surface,
            onSurface = TvColors.text,
            surfaceVariant = TvColors.surfaceHigh,
            onSurfaceVariant = TvColors.textDim,
            border = Color(0x33FFFFFF),
        ),
        typography = TvType,
    ) {
        CompositionLocalProvider(LocalAccent provides accent, content = content)
    }
}

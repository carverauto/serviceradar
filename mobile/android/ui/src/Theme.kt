package com.serviceradar.mobile.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.staticCompositionLocalOf
import com.serviceradar.mobile.design.DarkColorScheme
import com.serviceradar.mobile.design.DarkPalette
import com.serviceradar.mobile.design.LightColorScheme
import com.serviceradar.mobile.design.LightPalette
import com.serviceradar.mobile.design.TypeScale

/** The colours that have no place in a Material scheme, such as those of a status or a chart. */
val LocalPalette = staticCompositionLocalOf { LightPalette }

private val AppTypography =
    Typography(
        displaySmall = TypeScale.metric,
        headlineSmall = TypeScale.title,
        titleLarge = TypeScale.title,
        titleMedium = TypeScale.heading,
        titleSmall = TypeScale.heading,
        bodyLarge = TypeScale.body,
        bodyMedium = TypeScale.detail,
        bodySmall = TypeScale.caption,
        labelLarge = TypeScale.button,
        labelMedium = TypeScale.label,
        labelSmall = TypeScale.caption,
    )

/** Follows the light or dark setting of the phone. */
@Composable
fun ServiceRadarTheme(content: @Composable () -> Unit) {
    val isDark = isSystemInDarkTheme()
    val palette = if (isDark) DarkPalette else LightPalette
    CompositionLocalProvider(LocalPalette provides palette, LocalTone provides canvasTone(palette)) {
        MaterialTheme(if (isDark) DarkColorScheme else LightColorScheme, typography = AppTypography, content = content)
    }
}

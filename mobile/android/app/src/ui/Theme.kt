package com.serviceradar.mobile.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.runtime.Composable
import com.serviceradar.mobile.design.DarkColorScheme
import com.serviceradar.mobile.design.LightColorScheme
import com.serviceradar.mobile.design.TypeScale

private val AppTypography =
    Typography(
        displaySmall = TypeScale.metric,
        headlineSmall = TypeScale.title,
        titleLarge = TypeScale.title,
        titleMedium = TypeScale.heading,
        titleSmall = TypeScale.heading,
        bodyLarge = TypeScale.body,
        bodyMedium = TypeScale.body,
        bodySmall = TypeScale.caption,
        labelLarge = TypeScale.label,
        labelMedium = TypeScale.label,
        labelSmall = TypeScale.caption,
    )

/** Follows the light or dark setting of the phone. */
@Composable
fun ServiceRadarTheme(content: @Composable () -> Unit) {
    val colors = if (isSystemInDarkTheme()) DarkColorScheme else LightColorScheme
    MaterialTheme(colors, typography = AppTypography, content = content)
}

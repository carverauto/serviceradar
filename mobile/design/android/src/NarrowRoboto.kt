package com.serviceradar.mobile.design

import androidx.compose.ui.text.ExperimentalTextApi
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight

/**
 * Roboto in bold at [width] percent of its usual width, for headings and large figures. The app contains the font:
 * the one of the phone has no width before Android 12, and some makers replace it.
 */
@OptIn(ExperimentalTextApi::class)
internal fun narrowRoboto(width: Float): FontFamily {
    val settings = FontVariation.Settings(FontVariation.weight(FontWeight.Bold.weight), FontVariation.width(width))
    return FontFamily(Font(R.font.roboto, FontWeight.Bold, variationSettings = settings))
}

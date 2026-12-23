package com.serviceradar.mobile.ui

import android.text.format.DateFormat
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import java.time.ZoneId

/** A sentence in place of the content of a tab. */
@Composable
fun TabText(text: String, modifier: Modifier = Modifier) {
    Text(
        text,
        modifier.fillMaxWidth().padding(horizontal = LocalPageSide.current, vertical = Spacing.medium),
        color = LocalPalette.current.muted,
        style = TypeScale.body,
    )
}

/** What went wrong with what is shown below. */
@Composable
fun Notice(text: String, onRetry: (() -> Unit)?, modifier: Modifier = Modifier) = Column(modifier) {
    Text(text, Modifier.padding(horizontal = LocalPageSide.current), color = LocalPalette.current.muted)
    onRetry?.let { RetryButton(it) }
}

@Composable
fun RetryButton(onRetry: () -> Unit) =
    TextButton(onRetry, Modifier.padding(horizontal = LocalPageSide.current - 12.dp)) {
        Text(stringResource(R.string.try_again))
    }

/** Times and numbers as the phone writes them. */
@Composable
fun rememberFormats(): Formats {
    val locale = LocalConfiguration.current.locales[0]
    val is24Hour = DateFormat.is24HourFormat(LocalContext.current)
    return remember(locale, is24Hour) { Formats(ZoneId.systemDefault(), locale, is24Hour) }
}

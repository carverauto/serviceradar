package com.serviceradar.mobile.ui

import androidx.annotation.StringRes
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.Availability
import com.serviceradar.mobile.design.Spacing

/** A sentence in place of the content of a tab. */
@Composable
fun TabText(text: String, modifier: Modifier = Modifier) {
    Text(text, modifier.fillMaxWidth().padding(Spacing.medium))
}

/** Why the installation does not offer the area called [name]. */
@Composable
fun unavailableText(@StringRes name: Int, availability: Availability): String {
    val sentence =
        if (availability == Availability.STARROCKS_REQUIRED) R.string.starrocks_required else R.string.unavailable
    return stringResource(sentence, stringResource(name))
}

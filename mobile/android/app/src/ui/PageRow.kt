package com.serviceradar.mobile.ui

import androidx.annotation.DrawableRes
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale

/**
 * A row that opens another page. [onOpen] is null when it leads nowhere. [trailing] stands in place of the arrow at its
 * end, and [iconLabel] says what the symbol tells beyond the title. A screen reader says [openLabel] when a tap does more
 * than that.
 */
@Composable
fun PageRow(
    title: String,
    onOpen: (() -> Unit)?,
    modifier: Modifier = Modifier,
    detail: String? = null,
    @DrawableRes icon: Int? = null,
    iconLabel: String? = null,
    isFault: Boolean = false,
    openLabel: String? = null,
    trailing: (@Composable () -> Unit)? = null,
) {
    val palette = LocalPalette.current
    val side = LocalPageSide.current
    val press = if (onOpen == null) {
        Modifier.semantics { disabled() }
    } else {
        Modifier.clickable(onClickLabel = openLabel, onClick = onOpen)
    }
    val hasIcon = icon != null && !isLargeText()
    val ink = if (onOpen == null) palette.muted else palette.ink
    Column(modifier.fillMaxWidth().background(palette.canvas)) {
        Row(
            Modifier.fillMaxWidth().then(press).semantics(mergeDescendants = true) {}.heightIn(min = 58.dp)
                .padding(start = side, end = if (trailing == null) side else side - 12.dp, top = 10.dp, bottom = 10.dp),
            Arrangement.spacedBy(14.dp),
            Alignment.CenterVertically,
        ) {
            if (icon != null && hasIcon) {
                val color = if (isFault) palette.status(Status.CRITICAL).foreground else ink
                Icon(painterResource(icon), iconLabel, Modifier.size(24.dp), color)
            }
            Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                Text(title, color = ink, style = TypeScale.heading)
                if (!detail.isNullOrEmpty()) Text(detail, color = palette.muted, style = TypeScale.detail)
            }
            when {
                trailing != null -> trailing()

                onOpen != null ->
                    Icon(painterResource(R.drawable.ic_forward), contentDescription = null, tint = palette.muted)
            }
        }
        HorizontalDivider(
            Modifier.padding(start = if (hasIcon) side + 38.dp else side, end = side),
            color = palette.line,
        )
    }
}

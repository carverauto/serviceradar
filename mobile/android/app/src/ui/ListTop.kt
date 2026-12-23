package com.serviceradar.mobile.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.state.PageTitle

/** The top of a tab that begins with a list: its [title], buttons, and the account at the end. */
@Composable
internal fun ListTop(title: String, account: @Composable () -> Unit, buttons: @Composable RowScope.() -> Unit) = Row(
    Modifier.fillMaxWidth().heightIn(min = 64.dp).padding(
        start = LocalPageSide.current,
        end =
            LocalPageSide.current - 12.dp,
    ),
    verticalAlignment = Alignment.CenterVertically,
) {
    PageTitle(title, Modifier.weight(1f))
    buttons()
    account()
}

/** Shows the search field and the filters. Pressed again, it takes them away. */
@Composable
internal fun SearchToggle(isOpen: Boolean, onChange: (Boolean) -> Unit) = IconButton({ onChange(!isOpen) }) {
    val (icon, label) = if (isOpen) {
        R.drawable.ic_close to R.string.end_search
    } else {
        R.drawable.ic_search to R.string.search
    }
    Icon(painterResource(icon), stringResource(label))
}

/** The ground of a row whose page stands next to the list. */
@Composable
internal fun chosenGround(isChosen: Boolean): Modifier =
    if (isChosen) Modifier.background(LocalPalette.current.selected).semantics { selected = true } else Modifier

/** Opens the first page next to a list, because an empty place says nothing. [first] is null until it is known. */
@Composable
internal fun OpenFirst(frame: Frame, opened: Screen?, first: (() -> Unit)?) {
    val open by rememberUpdatedState(first)
    val isWaiting = frame.hasPlaceBeside && !frame.isCovered && opened == null && first != null
    LaunchedEffect(isWaiting) { if (isWaiting) open?.invoke() }
}

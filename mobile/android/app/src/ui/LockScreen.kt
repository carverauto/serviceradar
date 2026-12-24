package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.withResumed
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppLock
import com.serviceradar.mobile.appmodel.message

/**
 * Shows [content] unless the app is locked. Then nothing of it exists, so nothing can be read and
 * nothing loads. That includes its dialogs, sheets and menus: each is a window of its own, which goes with
 * what opened it. The user comes back to the same tab, the same place in a list and the same dialog or
 * sheet, with what they typed. For that, keep what is open in `rememberSaveable` or in the model of the
 * screen, never in `remember`. Only a menu stays closed.
 */
@Composable
fun Locked(lock: AppLock, content: @Composable () -> Unit) {
    val state by lock.state.collectAsState()
    val saved = rememberSaveableStateHolder()
    if (state == AppLock.State.LOCKED) LockScreen(lock) else saved.SaveableStateProvider("content") { content() }
}

@Composable
private fun LockScreen(lock: AppLock) {
    val problem by lock.problem.collectAsState()
    val owner = LocalLifecycleOwner.current
    // Android asks only for an app in front.
    LaunchedEffect(owner) { owner.lifecycle.withResumed { lock.shown() } }
    MessageScreen(stringResource(R.string.locked_title)) {
        Text(
            problem?.message ?: stringResource(R.string.locked_hint),
            Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        )
        Button(lock::unlock, Modifier.fillMaxWidth()) { Text(stringResource(R.string.unlock)) }
    }
}

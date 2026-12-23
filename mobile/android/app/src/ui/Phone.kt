package com.serviceradar.mobile.ui

import android.graphics.Color
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.LocalActivity
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay

/** Runs [block] while the app is on the screen, and starts it anew with another [key]. */
@Composable
fun WhileStarted(vararg key: Any?, block: suspend CoroutineScope.() -> Unit) {
    val owner = LocalLifecycleOwner.current
    LaunchedEffect(owner, *key) { owner.repeatOnLifecycle(Lifecycle.State.STARTED, block) }
}

private const val STEP_MILLIS = 30_000L

/** The time for all that is counted up to now. It moves on by itself, and with each new [state]. */
@Composable
fun rememberNow(state: Any?): Instant {
    var step by remember { mutableIntStateOf(0) }
    WhileStarted {
        step++
        while (true) {
            delay(STEP_MILLIS)
            step++
        }
    }
    return remember(state, step) { Instant.now() }
}

/** White signs in the status bar while the page has a red or green field there. */
@Composable
fun StatusBarOnField(isOnField: Boolean) {
    val activity = LocalActivity.current as? ComponentActivity ?: return
    if (!isOnField) return
    DisposableEffect(activity) {
        activity.enableEdgeToEdge(statusBarStyle = SystemBarStyle.dark(Color.TRANSPARENT))
        onDispose { activity.enableEdgeToEdge() }
    }
}

/** From here on the tabs stand at the side, and a page stands next to its list. */
private val WIDE = 840.dp

/** In the largest text sizes one page needs the whole width. */
@Composable
fun isWide(): Boolean =
    LocalConfiguration.current.screenWidthDp >= WIDE.value && LocalDensity.current.fontScale <= LARGEST_SCALE

/** A phone on its side. */
@Composable
fun isLowScreen(): Boolean = LocalConfiguration.current.screenHeightDp < LOW_SCREEN_DP

private const val LOW_SCREEN_DP = 480
private const val LARGEST_SCALE = 1.5f

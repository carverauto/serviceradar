package com.serviceradar.mobile.ui

import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.tween
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale

/** The mark and the name of the app on green. While it is large, the mark runs off the screen. */
@Composable
internal fun StartField(isSmall: Boolean, height: Dp) =
    StateField(FieldState.CALM, Modifier.clipToBounds().animateContentSize()) {
        val name = stringResource(R.string.app_name)
        if (isSmall) {
            Row(
                Modifier.statusBarsPadding().padding(horizontal = LocalPageSide.current).padding(top = Spacing.medium),
                Arrangement.spacedBy(Spacing.medium),
                Alignment.CenterVertically,
            ) {
                BrandMark(isOnField = true, size = 56.dp)
                Text(name, Modifier.semantics { heading() }, style = TypeScale.smallFault)
            }
        } else {
            BoxWithConstraints(Modifier.fillMaxWidth().height(height)) {
                val size = minOf(maxWidth * MARK_WIDTH, height - WORDS_HEIGHT)
                LargeMark(size, Modifier.offset(x = maxWidth * MARK_CENTER - size / 2))
                Column(
                    Modifier.align(Alignment.BottomStart).padding(horizontal = LocalPageSide.current),
                    Arrangement.spacedBy(6.dp),
                ) {
                    Text(name, Modifier.semantics { heading() }, style = TypeScale.verdict)
                    Text(stringResource(R.string.start_line), color = LocalTone.current.muted, style = TypeScale.body)
                }
            }
        }
    }

/** Parts of the width of the screen. */
private const val MARK_WIDTH = 1.095f
private const val MARK_CENTER = 0.418f
private val WORDS_HEIGHT = 90.dp

/** The wedge turns once around. Android leaves the movement out when the user has switched movements off. */
@Composable
private fun LargeMark(size: Dp, modifier: Modifier) {
    val turn = remember { Animatable(-360f) }
    LaunchedEffect(turn) { turn.animateTo(0f, tween(TURN_MILLIS, easing = FastOutSlowInEasing)) }
    BrandMark(modifier.requiredSize(size), isOnField = true, size, turn.value)
}

private const val TURN_MILLIS = 1_400

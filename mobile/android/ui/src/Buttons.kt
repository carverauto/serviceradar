package com.serviceradar.mobile.ui

import androidx.annotation.DrawableRes
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.scale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale

/** ANSWER is for Acknowledge and is never green: green is for Connect, Run and Try again. */
enum class PillKind { MAIN, ANSWER, SECOND }

/** A busy button has a ring and cannot be pressed. */
@Composable
fun PillButton(
    text: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    kind: PillKind = PillKind.SECOND,
    @DrawableRes icon: Int? = null,
    isEnabled: Boolean = true,
    isBusy: Boolean = false,
    height: Dp = 56.dp,
) {
    val tone = LocalTone.current
    val isOff = !isEnabled && !isBusy
    val (container, content) = when (kind) {
        // Pale green looks like another button, not like one that is off.
        PillKind.MAIN -> if (isOff) tone.selected to tone.muted else tone.main to tone.onMain

        PillKind.ANSWER -> tone.answer to tone.onAnswer

        PillKind.SECOND -> tone.selected to tone.ink
    }
    val touch = remember { MutableInteractionSource() }
    Button(
        onClick,
        modifier.defaultMinSize(minHeight = height).pressed(touch).alpha(
            if (isOff &&
                kind != PillKind.MAIN
            ) {
                0.4f
            } else {
                1f
            },
        ),
        enabled = isEnabled && !isBusy,
        shape = CircleShape,
        colors = ButtonDefaults.buttonColors(container, content, container, content),
        contentPadding = PaddingValues(horizontal = Spacing.medium, vertical = Spacing.small),
        interactionSource = touch,
    ) {
        if (isBusy) {
            CircularProgressIndicator(Modifier.size(20.dp), content, strokeWidth = 2.dp)
            Spacer(Modifier.width(Spacing.small))
        } else if (icon != null) {
            Icon(painterResource(icon), contentDescription = null, Modifier.size(20.dp))
            Spacer(Modifier.width(Spacing.small))
        }
        Text(text, textAlign = TextAlign.Center, style = if (height < 50.dp) TypeScale.label else TypeScale.button)
    }
}

/** A round button with a symbol. TalkBack reads [label]. */
@Composable
fun RoundButton(
    @DrawableRes icon: Int,
    label: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    size: Dp = 48.dp,
    isEnabled: Boolean = true,
) {
    val tone = LocalTone.current
    val touch = remember { MutableInteractionSource() }
    FilledIconButton(
        onClick,
        modifier.size(size).pressed(touch).alpha(if (isEnabled) 1f else 0.4f),
        enabled = isEnabled,
        shape = CircleShape,
        colors = IconButtonDefaults.filledIconButtonColors(tone.selected, tone.ink, tone.selected, tone.ink),
        interactionSource = touch,
    ) { Icon(painterResource(icon), label, Modifier.size(24.dp)) }
}

/** The button gives way a little. Android stops this movement itself when the user has switched movements off. */
@Composable
private fun Modifier.pressed(touch: MutableInteractionSource): Modifier {
    val isPressed by touch.collectIsPressedAsState()
    val scale by animateFloatAsState(if (isPressed) 0.97f else 1f, label = "button")
    return scale(scale)
}

/** How the buttons of a row take their room. In the largest text sizes all take the whole width. */
class ButtonRowScope internal constructor(val fills: Modifier, val fits: Modifier)

/** Buttons beside each other, no wider than a hand needs, and below each other in the largest text sizes. */
@Composable
fun ButtonRow(modifier: Modifier = Modifier, content: @Composable ButtonRowScope.() -> Unit) {
    val space = Arrangement.spacedBy(Spacing.betweenButtons)
    if (isLargeText()) {
        Column(modifier.fillMaxWidth(), verticalArrangement = space) {
            ButtonRowScope(Modifier.fillMaxWidth(), Modifier.fillMaxWidth()).content()
        }
    } else {
        Row(modifier.widthIn(max = 520.dp).fillMaxWidth(), space, Alignment.CenterVertically) {
            ButtonRowScope(Modifier.weight(1f), Modifier).content()
        }
    }
}

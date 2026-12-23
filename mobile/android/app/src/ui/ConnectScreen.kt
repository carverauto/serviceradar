package com.serviceradar.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.ConnectProblem
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale

/**
 * The user enters the address of an installation, and sees here what became of the [sent] one.
 * [onCancel] is null when there is nothing to stop or to go back to.
 */
@Composable
fun ConnectScreen(
    sent: String,
    problem: ConnectProblem?,
    isChecking: Boolean,
    isFirst: Boolean,
    onConnect: (String) -> Unit,
    onCancel: (() -> Unit)?,
) {
    var input by rememberSaveable(sent) { mutableStateOf(sent) }
    var isTyping by remember { mutableStateOf(false) }
    // It is about the text that was sent.
    val message = problem?.takeIf { input == sent }?.message
    val screen = LocalConfiguration.current
    // The large mark needs the room that the keyboard, a problem or large text takes.
    val isSmall = isTyping || isChecking || message != null || !isFirst || isLargeText() ||
        screen.screenHeightDp < LOW_SCREEN_DP

    BackHandler(enabled = onCancel != null) { onCancel?.invoke() }
    StatusBarOnField(isOnField = true)
    Surface(Modifier.fillMaxSize(), color = LocalPalette.current.canvas) {
        Column(Modifier.verticalScroll(rememberScrollState()).imePadding().navigationBarsPadding()) {
            StartField(isSmall, height = (screen.screenHeightDp * LARGE_FIELD).dp)
            Column(
                Modifier.widthIn(max = 520.dp).padding(horizontal = LocalPageSide.current)
                    .padding(top = 28.dp, bottom = Spacing.large),
                Arrangement.spacedBy(Spacing.medium),
            ) {
                if (!isFirst) {
                    Text(
                        stringResource(R.string.add_installation),
                        Modifier.semantics { heading() },
                        style = TypeScale.pageTitle,
                    )
                }
                AddressField(input, message, !isChecking, { input = it }, { isTyping = it }) { onConnect(input) }
                PillButton(
                    stringResource(if (isChecking) R.string.checking_address else R.string.connect),
                    { onConnect(input) },
                    Modifier.fillMaxWidth(),
                    PillKind.MAIN,
                    isEnabled = input.isNotEmpty(),
                    isBusy = isChecking,
                )
                onCancel?.let { PillButton(stringResource(R.string.cancel), it, Modifier.fillMaxWidth()) }
            }
        }
    }
}

private const val LOW_SCREEN_DP = 560

/** The part of the screen that the green field takes. */
private const val LARGE_FIELD = 0.62f

@Composable
private fun AddressField(
    input: String,
    problem: String?,
    isEnabled: Boolean,
    onChange: (String) -> Unit,
    onFocus: (Boolean) -> Unit,
    onGo: () -> Unit,
) {
    val palette = LocalPalette.current
    val label = stringResource(R.string.installation_address)
    Column(verticalArrangement = Arrangement.spacedBy(Spacing.small)) {
        // The field says it itself for a screen reader.
        Text(
            label,
            Modifier.clearAndSetSemantics {},
            color = palette.ink,
            fontWeight = FontWeight.SemiBold,
            style = TypeScale.label,
        )
        OutlinedTextField(
            value = input,
            onValueChange = onChange,
            modifier = Modifier.fillMaxWidth().onFocusChanged { onFocus(it.isFocused) }
                .semantics { contentDescription = label },
            enabled = isEnabled,
            textStyle = TypeScale.body,
            placeholder = { Text(stringResource(R.string.address_example), style = TypeScale.body) },
            supportingText = {
                Text(
                    problem ?: stringResource(R.string.address_hint),
                    Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    style = TypeScale.detail,
                )
            },
            isError = problem != null,
            keyboardOptions =
                KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go),
            keyboardActions = KeyboardActions(onGo = { onGo() }),
            singleLine = true,
            shape = RoundedCornerShape(Radius.control),
            colors = OutlinedTextFieldDefaults.colors(
                focusedContainerColor = palette.surface,
                unfocusedContainerColor = palette.surface,
                disabledContainerColor = palette.surface,
                errorContainerColor = palette.surface,
            ),
        )
    }
}

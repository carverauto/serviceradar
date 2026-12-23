package com.serviceradar.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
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
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.onClick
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
    val needsRoom = isTyping || isChecking || message != null || !isFirst || isLargeText()

    BackHandler(enabled = onCancel != null) { onCancel?.invoke() }
    StatusBarOnField(isOnField = true)
    Surface(Modifier.fillMaxSize(), color = LocalPalette.current.canvas) {
        BoxWithConstraints(Modifier.imePadding().navigationBarsPadding()) {
            val room = maxHeight
            // The large mark takes only what is left, so that all below it is on the screen too.
            val field = minOf(room * LARGE_FIELD, room - BELOW_FIELD * LocalDensity.current.fontScale)
            // The links stand at the bottom, or after everything else when that needs more than the screen.
            Column(Modifier.verticalScroll(rememberScrollState()).heightIn(min = room), Arrangement.SpaceBetween) {
                Column {
                    StartField(isSmall = needsRoom || field < LEAST_FIELD, height = field)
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
                        AddressField(input, message, !isChecking, { input = it }, { isTyping = it }) {
                            onConnect(input)
                        }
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
                MakerLinks()
            }
        }
    }
}

/** The part of the screen that the green field takes at most. */
private const val LARGE_FIELD = 0.62f

/** What the address, the button and the links need below the large field, and the space at its end. */
private val BELOW_FIELD = 330.dp

/** The large mark does not fit into less. */
private val LEAST_FIELD = 240.dp

/** For those who want to read them before they sign in. */
@Composable
private fun MakerLinks() = WithMakerPages { open ->
    val openLabel = stringResource(R.string.open_in_browser)
    // Each button has 12 dp around its text.
    FlowRow(
        Modifier.padding(horizontal = LocalPageSide.current - 12.dp).padding(bottom = Spacing.small),
        Arrangement.spacedBy(Spacing.small),
    ) {
        for (page in listOf(MakerPage.PRIVACY, MakerPage.SUPPORT)) {
            TextButton({ open(page) }, Modifier.semantics { onClick(openLabel, action = null) }) {
                Text(stringResource(page.title), style = TypeScale.label)
            }
        }
    }
}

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

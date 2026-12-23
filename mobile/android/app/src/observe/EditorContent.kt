package com.serviceradar.mobile.observe

import android.content.ClipData
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SuggestionChip
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.TextFieldValue
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.ObserveItem
import com.serviceradar.mobile.appmodel.screens.EditorScreen
import com.serviceradar.mobile.design.Spacing
import kotlinx.coroutines.launch

/** A query as text, with words that fit above the keyboard. */
@Composable
fun EditorContent(screen: EditorScreen, place: Place, modifier: Modifier = Modifier) {
    val state by screen.state.collectAsState()
    var field by rememberSaveable(stateSaver = TextFieldValue.Saver) {
        mutableStateOf(TextFieldValue(state.text, TextRange(state.cursor)))
    }
    var isSaving by rememberSaveable { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(screen) { focus.requestFocus() }
    Column(
        modifier.fillMaxSize().imePadding().padding(Spacing.medium),
        verticalArrangement = Arrangement.spacedBy(Spacing.small),
    ) {
        OutlinedTextField(
            value = field,
            onValueChange = {
                field = it
                screen.edit(it.text, it.selection.end)
            },
            modifier = Modifier.fillMaxWidth().weight(1f).focusRequester(focus),
            textStyle = LocalTextStyle.current.copy(fontFamily = FontFamily.Monospace),
            label = { Text(stringResource(R.string.query)) },
            supportingText = state.problem?.let { { Text(it) } },
            isError = state.problem != null,
            // Without corrections the keyboard also leaves the quotes as they are typed.
            keyboardOptions =
                KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false),
        )
        Row(
            Modifier.horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(Spacing.small),
        ) {
            for (suggestion in state.suggestions) {
                SuggestionChip(
                    onClick = {
                        screen.complete(suggestion)
                        val changed = screen.state.value
                        field = TextFieldValue(changed.text, TextRange(changed.cursor))
                    },
                    label = { Text(suggestion.word) },
                )
            }
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(Spacing.small)) {
            Button({ place.screens.run(place.tab) }) { Text(stringResource(R.string.run)) }
            CopyButton(field.text)
            OutlinedButton({ isSaving = true }, enabled = field.text.isNotBlank()) {
                Text(stringResource(R.string.save))
            }
        }
    }
    if (isSaving) SaveDialog(screen.savedQueries, field.text, onClose = { isSaving = false })
    NotSaved(screen.savedQueries)
}

@Composable
private fun CopyButton(text: String) {
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    val label = ObserveItem.Query.title
    OutlinedButton(
        { scope.launch { clipboard.setClipEntry(ClipEntry(ClipData.newPlainText(label, text))) } },
    ) { Text(stringResource(R.string.copy)) }
}

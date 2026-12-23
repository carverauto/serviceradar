package com.serviceradar.mobile.panels

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import com.serviceradar.mobile.R
import com.serviceradar.mobile.dashboards.DashboardVariable
import com.serviceradar.mobile.dashboards.OpenDashboard
import com.serviceradar.mobile.dashboards.PanelInputs
import com.serviceradar.mobile.dashboards.VariableType
import com.serviceradar.mobile.dashboards.view.TIME_RANGES
import com.serviceradar.mobile.dashboards.view.choiceLabel
import com.serviceradar.mobile.dashboards.view.choices
import com.serviceradar.mobile.dashboards.view.label
import com.serviceradar.mobile.design.Spacing

/** The time range and the variables of a dashboard. */
@Composable
fun DashboardInputs(open: OpenDashboard, inputs: PanelInputs, modifier: Modifier = Modifier) = FlowRow(
    modifier.fillMaxWidth(),
    horizontalArrangement = Arrangement.spacedBy(Spacing.small),
    verticalArrangement = Arrangement.spacedBy(Spacing.xsmall),
) {
    Choice(stringResource(R.string.time_range), inputs.time, TIME_RANGES, { it.label }, onChoose = open::setTimeRange)
    for (variable in open.dashboard.variables) {
        key(variable.name) {
            val value = inputs.variables.getValue(variable.name)
            if (variable.choices.isEmpty()) {
                TextValue(variable, value) { open.setVariable(variable.name, it) }
            } else {
                Choice(variable.label, value, variable.choices, ::choiceLabel) { open.setVariable(variable.name, it) }
            }
        }
    }
}

@Composable
internal fun <T> Choice(
    name: String,
    chosen: T,
    choices: List<T>,
    text: (T) -> String,
    label: String = stringResource(R.string.choice, name, text(chosen)),
    onChoose: (T) -> Unit,
) {
    var isOpen by remember { mutableStateOf(false) }
    Box {
        OutlinedButton({ isOpen = true }) { Text(label) }
        DropdownMenu(isOpen, onDismissRequest = { isOpen = false }) {
            for (choice in choices) {
                DropdownMenuItem(
                    text = { Text(text(choice)) },
                    onClick = {
                        isOpen = false
                        onChoose(choice)
                    },
                    modifier = Modifier.semantics { selected = choice == chosen },
                )
            }
        }
    }
}

@Composable
private fun TextValue(variable: DashboardVariable, value: String, onChange: (String) -> Unit) {
    var isOpen by rememberSaveable { mutableStateOf(false) }
    OutlinedButton({ isOpen = true }) { Text(stringResource(R.string.choice, variable.label, choiceLabel(value))) }
    if (!isOpen) return

    var text by rememberSaveable { mutableStateOf(value) }

    fun apply() {
        isOpen = false
        onChange(text)
    }

    val isNumber = variable.type == VariableType.INTEGER || variable.type == VariableType.NUMBER
    AlertDialog(
        onDismissRequest = { isOpen = false },
        confirmButton = { TextButton(::apply) { Text(stringResource(R.string.apply)) } },
        dismissButton = { TextButton({ isOpen = false }) { Text(stringResource(R.string.cancel)) } },
        text = {
            OutlinedTextField(
                value = text,
                onValueChange = { text = it },
                label = { Text(variable.label) },
                keyboardOptions =
                    KeyboardOptions(
                        keyboardType = if (isNumber) KeyboardType.Decimal else KeyboardType.Text,
                        imeAction = ImeAction.Done,
                    ),
                keyboardActions = KeyboardActions(onDone = { apply() }),
                singleLine = true,
            )
        },
    )
}

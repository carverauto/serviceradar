package com.serviceradar.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppModel
import com.serviceradar.mobile.appmodel.Installation
import com.serviceradar.mobile.appmodel.Registry
import java.util.UUID

/** Lets the user open, add and remove installations. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun InstallationsScreen(registry: Registry, model: AppModel, onClose: () -> Unit) {
    val state by model.state.collectAsState()
    val removing by model.removing.collectAsState()
    var toRemove by rememberSaveable { mutableStateOf<UUID?>(null) }
    val shownId = state.installation?.id

    BackHandler(onBack = onClose)
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.installations)) },
                navigationIcon = {
                    IconButton(onClose) { Icon(painterResource(R.drawable.ic_back), stringResource(R.string.back)) }
                },
            )
        },
    ) { padding ->
        LazyColumn(Modifier.padding(padding)) {
            items(registry.installations, key = { it.id.toString() }) { installation ->
                InstallationRow(
                    installation,
                    isActive = installation.id == registry.activeId,
                    isBeingRemoved = installation.id in removing,
                    onOpen = {
                        if (installation.id != shownId) model.open(installation.id)
                        onClose()
                    },
                    onRemove = { toRemove = installation.id },
                )
            }
            item {
                TextButton(
                    {
                        model.addInstallation()
                        onClose()
                    },
                ) { Text(stringResource(R.string.add_installation)) }
            }
            item { LockSetting(model.lock) }
        }
    }

    registry.installations.find { it.id == toRemove }?.let { installation ->
        ConfirmDialog(
            title = stringResource(R.string.remove_title),
            text = stringResource(R.string.remove_message, installation.displayName),
            confirm = stringResource(R.string.remove),
            onConfirm = { model.remove(installation.id) },
            onClose = { toRemove = null },
        )
    }
}

@Composable
private fun InstallationRow(
    installation: Installation,
    isActive: Boolean,
    isBeingRemoved: Boolean,
    onOpen: () -> Unit,
    onRemove: () -> Unit,
) {
    val name = installation.displayName
    val status =
        when {
            isBeingRemoved -> R.string.removing
            isActive -> R.string.active
            else -> null
        }
    val label = stringResource(R.string.remove_label, name)
    ListItem(
        modifier =
            Modifier.clickable(
                enabled = !isBeingRemoved,
                onClickLabel = stringResource(R.string.open_installation),
                onClick = onOpen,
            ),
        supportingContent = status?.let { { Text(stringResource(it)) } },
        trailingContent = {
            TextButton(onRemove, Modifier.semantics { contentDescription = label }, enabled = !isBeingRemoved) {
                Text(stringResource(R.string.remove))
            }
        },
    ) { Text(name) }
}

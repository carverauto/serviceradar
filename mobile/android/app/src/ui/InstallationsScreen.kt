package com.serviceradar.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppModel
import com.serviceradar.mobile.appmodel.Installation
import com.serviceradar.mobile.appmodel.Registry
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import java.util.UUID

/** Lets the user open, add and remove installations. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun InstallationsScreen(registry: Registry, model: AppModel, onClose: () -> Unit) {
    val removing by model.removing.collectAsState()
    var toRemove by rememberSaveable { mutableStateOf<UUID?>(null) }

    BackHandler(onBack = onClose)
    val canvas = LocalPalette.current.canvas
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.installations), style = TypeScale.title) },
                navigationIcon = { BackButton(onClose) },
                colors = TopAppBarDefaults.topAppBarColors(canvas, canvas),
            )
        },
        containerColor = canvas,
    ) { padding ->
        LazyColumn(Modifier.padding(padding)) {
            items(registry.installations, key = { it.id.toString() }) { installation ->
                InstallationRow(
                    installation,
                    isActive = installation.id == registry.activeId,
                    isBeingRemoved = installation.id in removing,
                    onOpen = {
                        if (installation.id != registry.activeId) model.open(installation.id)
                        onClose()
                    },
                    onRemove = { toRemove = installation.id },
                )
            }
            item {
                PillButton(
                    stringResource(R.string.add_installation),
                    {
                        model.addInstallation()
                        onClose()
                    },
                    Modifier.fillMaxWidth().padding(horizontal = LocalPageSide.current, vertical = Spacing.medium),
                )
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
    val palette = LocalPalette.current
    val side = LocalPageSide.current
    val isLarge = isLargeText()
    val remove = @Composable { modifier: Modifier ->
        TextButton(onRemove, modifier.semantics { contentDescription = label }, enabled = !isBeingRemoved) {
            Text(stringResource(R.string.remove), style = TypeScale.label)
        }
    }
    Column {
        Row(
            Modifier.fillMaxWidth()
                .clickable(!isBeingRemoved, stringResource(R.string.open_installation), onClick = onOpen)
                .heightIn(min = 64.dp).padding(start = side, end = side - 12.dp, top = 10.dp, bottom = 10.dp),
            Arrangement.spacedBy(14.dp),
            Alignment.CenterVertically,
        ) {
            BrandMark(size = 32.dp)
            Column(Modifier.weight(1f)) {
                Text(name, color = palette.ink, style = TypeScale.heading)
                status?.let { Text(stringResource(it), color = palette.muted, style = TypeScale.detail) }
            }
            if (!isLarge) remove(Modifier)
        }
        if (isLarge) remove(Modifier.padding(horizontal = side - 12.dp))
        HorizontalDivider(Modifier.padding(horizontal = side), color = palette.line)
    }
}

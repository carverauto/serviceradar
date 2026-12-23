package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppLock
import com.serviceradar.mobile.appmodel.LockDelay
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.title
import com.serviceradar.mobile.design.TypeScale

/** Switches the lock on and off, and says when the app locks. */
@Composable
fun LockSetting(lock: AppLock) {
    val delay by lock.delay.collectAsState()
    val problem by lock.problem.collectAsState()
    var isOpen by remember { mutableStateOf(false) }

    Box {
        PageRow(
            stringResource(R.string.app_lock),
            { isOpen = true },
            detail = stringResource(R.string.app_lock_hint),
            icon = R.drawable.ic_lock,
            trailing = {
                Text(
                    delay.title,
                    Modifier.padding(end = 12.dp),
                    color = LocalPalette.current.muted,
                    style = TypeScale.detail,
                )
            },
        )
        DropdownMenu(isOpen, onDismissRequest = { isOpen = false }) {
            for (choice in listOf(null) + LockDelay.entries) {
                DropdownMenuItem(
                    text = { Text(choice.title) },
                    onClick = {
                        isOpen = false
                        lock.change(choice)
                    },
                )
            }
        }
    }
    problem?.let { MessageDialog(it.title, it.message, lock::dismissProblem) }
}

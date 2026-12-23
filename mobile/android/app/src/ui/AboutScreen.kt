package com.serviceradar.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale

/** The version of the app, and the pages of its maker. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AboutScreen(onClose: () -> Unit) {
    BackHandler(onBack = onClose)
    val canvas = LocalPalette.current.canvas
    Scaffold(
        topBar = {
            TopAppBar(
                title = {},
                navigationIcon = { BackButton(onClose) },
                colors = TopAppBarDefaults.topAppBarColors(canvas, canvas),
            )
        },
        containerColor = canvas,
    ) { padding ->
        Column(Modifier.verticalScroll(rememberScrollState()).padding(padding)) {
            NameAndVersion()
            WithMakerPages { open ->
                for (page in MakerPage.entries) {
                    PageRow(
                        stringResource(page.title),
                        { open(page) },
                        detail = page.address,
                        icon = page.icon,
                        openLabel = stringResource(R.string.open_in_browser),
                    )
                }
            }
        }
    }
}

@Composable
private fun NameAndVersion() {
    val context = LocalContext.current
    val app = remember(context) { context.packageManager.getPackageInfo(context.packageName, 0) }
    val palette = LocalPalette.current
    val place = Modifier.padding(
        horizontal = LocalPageSide.current,
    ).padding(top = Spacing.small, bottom = Spacing.large)
    val words = @Composable {
        Column(verticalArrangement = Arrangement.spacedBy(Spacing.xsmall)) {
            Text(
                stringResource(R.string.app_name),
                Modifier.semantics { heading() },
                color = palette.ink,
                style = TypeScale.pageTitle,
            )
            Text(
                stringResource(R.string.app_version, app.versionName.orEmpty(), app.longVersionCode),
                color = palette.muted,
                style = TypeScale.detail,
            )
        }
    }
    if (isLargeText()) {
        Column(place, Arrangement.spacedBy(Spacing.medium)) {
            BrandMark(size = MARK_SIZE)
            words()
        }
    } else {
        Row(place, Arrangement.spacedBy(18.dp), Alignment.CenterVertically) {
            BrandMark(size = MARK_SIZE)
            words()
        }
    }
}

private val MARK_SIZE = 88.dp

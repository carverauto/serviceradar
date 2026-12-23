package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.Installation
import com.serviceradar.mobile.appmodel.SignInNotice
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.appmodel.message

/** While the user is in the browser, the screen [isBusy]. */
@Composable
fun SignInScreen(
    installation: Installation,
    notice: SignInNotice?,
    isBusy: Boolean,
    onSignIn: () -> Unit,
    onInstallations: () -> Unit,
) {
    MessageScreen(stringResource(R.string.sign_in_title, installation.displayName)) {
        MessageText(notice?.message ?: stringResource(R.string.sign_in_hint))
        PillButton(stringResource(R.string.sign_in), onSignIn, Modifier.fillMaxWidth(), PillKind.MAIN, isBusy = isBusy)
        PillButton(stringResource(R.string.installations), onInstallations, Modifier.fillMaxWidth())
    }
}

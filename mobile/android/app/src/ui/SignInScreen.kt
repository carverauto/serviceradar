package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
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
        Text(notice?.message ?: stringResource(R.string.sign_in_hint))
        Button(onSignIn, Modifier.fillMaxWidth(), enabled = !isBusy) { Text(stringResource(R.string.sign_in)) }
        if (isBusy) CenteredProgress()
        TextButton(onInstallations, Modifier.fillMaxWidth()) { Text(stringResource(R.string.installations)) }
    }
}

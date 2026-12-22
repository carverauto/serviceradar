package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.SignInNotice

@Composable
fun SignInScreen(state: AppState.SignIn, onSignIn: () -> Unit, onInstallations: () -> Unit) {
    MessageScreen(stringResource(R.string.sign_in_title, state.installation.displayName)) {
        Text(stringResource(state.notice?.message ?: R.string.sign_in_hint))
        Button(onSignIn, Modifier.fillMaxWidth()) { Text(stringResource(R.string.sign_in)) }
        TextButton(onInstallations, Modifier.fillMaxWidth()) { Text(stringResource(R.string.installations)) }
    }
}

private val SignInNotice.message: Int
    get() = when (this) {
        SignInNotice.SESSION_ENDED -> R.string.session_ended
        SignInNotice.NOT_ACCEPTED -> R.string.sign_in_not_accepted
        SignInNotice.NO_BROWSER -> R.string.no_browser
    }

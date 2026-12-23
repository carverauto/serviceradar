package com.serviceradar.mobile.ui

import androidx.activity.compose.LocalActivity
import androidx.annotation.DrawableRes
import androidx.annotation.StringRes
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import com.serviceradar.mobile.R
import com.serviceradar.mobile.platform.openInBrowser

/** The pages of the maker of the app. They are the same for every installation, also for one that others run. */
enum class MakerPage(@param:StringRes val title: Int, @param:DrawableRes val icon: Int, val address: String) {
    PRIVACY(R.string.privacy_policy, R.drawable.ic_privacy, "serviceradar.cloud/privacy"),
    TERMS(R.string.terms, R.drawable.ic_terms, "serviceradar.cloud/tos"),
    SUPPORT(R.string.support, R.drawable.ic_support, "serviceradar.cloud/company/support"),
}

/** Gives [content] the way to these pages in the browser, and says when it did not open. */
@Composable
fun WithMakerPages(content: @Composable (open: (MakerPage) -> Unit) -> Unit) {
    val activity = LocalActivity.current
    var isPageMissing by rememberSaveable { mutableStateOf(false) }
    if (isPageMissing) PageNotOpened { isPageMissing = false }
    content { isPageMissing = activity?.openInBrowser("https://${it.address}") != true }
}

package com.serviceradar.mobile.platform

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.IBinder

/** Opens [page] as a Custom Tab, or in the default browser when it has none. Returns false without a browser. */
fun Activity.openInBrowser(page: String): Boolean {
    // This extra alone, even without a session, asks for a Custom Tab.
    val customTab = Bundle().apply { putBinder("android.support.customtabs.extra.SESSION", null as IBinder?) }
    val intent = Intent(Intent.ACTION_VIEW, Uri.parse(page)).addCategory(Intent.CATEGORY_BROWSABLE).putExtras(customTab)
    return try {
        startActivity(intent)
        true
    } catch (_: ActivityNotFoundException) {
        false
    }
}

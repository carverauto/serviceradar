package com.serviceradar.mobile.platform

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import com.serviceradar.mobile.MainActivity
import com.serviceradar.mobile.ServiceRadarApplication

/** Takes the browser's answer and brings the app back to the front, which closes a Custom Tab. */
class RedirectActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        intent.data?.let { (application as ServiceRadarApplication).model.browserAnswered(it.toString()) }
        startActivity(
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
        )
        finish()
    }
}

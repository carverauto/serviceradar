package com.serviceradar.mobile.platform

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.hardware.biometrics.BiometricManager.Authenticators
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.os.SystemClock
import android.provider.Settings
import android.view.WindowManager
import com.serviceradar.mobile.appmodel.DeviceAuthentication
import com.serviceradar.mobile.appmodel.DeviceAuthentication.Answer
import com.serviceradar.mobile.appmodel.DeviceTime
import com.serviceradar.mobile.appmodel.LockQuestion
import com.serviceradar.mobile.appmodel.text
import java.util.UUID
import kotlin.coroutines.resume
import kotlinx.coroutines.suspendCancellableCoroutine

/** Without a number from Android, each start of the app counts as one of the phone, and locks. */
private val unknownBoot = UUID.randomUUID().toString()

fun Context.deviceTime(): DeviceTime {
    val boot = Settings.Global.getString(contentResolver, Settings.Global.BOOT_COUNT) ?: unknownBoot
    return DeviceTime(boot, SystemClock.elapsedRealtime())
}

/** Asks for a face or a fingerprint, or for the PIN, pattern or password of the phone. */
class PhoneAuthentication(private val context: Context) : DeviceAuthentication {
    override suspend fun ask(question: LockQuestion): Answer {
        if (!context.getSystemService(KeyguardManager::class.java).isDeviceSecure) return Answer.NO_PASSCODE
        return suspendCancellableCoroutine { waiting ->
            val cancellation = CancellationSignal()
            waiting.invokeOnCancellation { cancellation.cancel() }
            val prompt = BiometricPrompt.Builder(context).setTitle(question.text).allowPasscode().build()
            val callback =
                object : BiometricPrompt.AuthenticationCallback() {
                    override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) =
                        waiting.resume(Answer.PASSED)

                    // The end of the question. A finger that is not known does not end it.
                    override fun onAuthenticationError(errorCode: Int, message: CharSequence) =
                        waiting.resume(Answer.REFUSED)
                }
            prompt.authenticate(cancellation, context.mainExecutor, callback)
        }
    }

    private fun BiometricPrompt.Builder.allowPasscode(): BiometricPrompt.Builder =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            setAllowedAuthenticators(Authenticators.BIOMETRIC_WEAK or Authenticators.DEVICE_CREDENTIAL)
        } else {
            setDeviceCredentialAllowed(true)
        }
}

/** Keeps the app out of the list of recent apps. Before Android 13 this also forbids screenshots. */
fun Activity.hideFromRecents(isHidden: Boolean) {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        setRecentsScreenshotEnabled(!isHidden)
    } else {
        window.setFlags(
            if (isHidden) WindowManager.LayoutParams.FLAG_SECURE else 0,
            WindowManager.LayoutParams.FLAG_SECURE,
        )
    }
}

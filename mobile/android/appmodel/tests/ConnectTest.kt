package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.InstallationAddress
import java.security.cert.CertificateException
import javax.net.ssl.SSLHandshakeException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** How the app finds an installation, first and after each start. */
@OptIn(ExperimentalCoroutinesApi::class)
class ConnectTest {
    private val host = FakeInstallation("host01.example.com")
    private val internet = FakeInternet(host)

    private fun Phone.failure(): AppState.Failed = settle() as? AppState.Failed ?: throw AssertionError("$state")

    @Test
    fun theFirstLaunchAsksForAnAddressAndLaterOnesDoNot() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        assertEquals(AppState.Connect(), phone.settle())

        phone.app.connect(" Host01.example.com/login ")
        assertEquals(AppState.Checking(InstallationAddress.parse("host01.example.com")), phone.state)
        val added = (phone.settle() as AppState.SignIn).installation
        assertEquals("host01.example.com", added.displayName)

        phone.restart()
        phone.app.start()
        assertEquals(added, (phone.settle() as AppState.SignIn).installation)
    }

    @Test
    fun aTextThatIsNoAddressStaysToBeCorrected() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        phone.settle()
        phone.app.connect("http://host01.example.com")
        val expected = AppState.Connect("http://host01.example.com", InstallationAddress.Problem.INSECURE_SCHEME)
        assertEquals(expected, phone.settle())
        assertEquals(emptyList<String>(), host.paths)
    }

    @Test
    fun nothingIsSavedForAnAddressTheAppCannotUse() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        phone.settle()
        val cases =
            mapOf(
                "<html>" to Problem.NOT_SERVICERADAR,
                FakeInstallation.discovery(apiLevel = 99) to Problem.APP_TOO_OLD,
                FakeInstallation.discovery(apiLevel = 0) to Problem.SERVER_TOO_OLD,
                FakeInstallation.discovery(available = false, reason = "passive_proxy") to Problem.PASSIVE_PROXY,
                FakeInstallation.discovery(available = false, reason = "new_reason") to Problem.SIGN_IN_UNAVAILABLE,
            )
        for ((document, problem) in cases) {
            host.discovery = document
            phone.app.connect(host.host)
            assertEquals(problem, phone.failure().problem)
            assertEquals(emptyMap<String, String>(), phone.storage.texts)
        }

        // The user corrects the address that failed.
        phone.app.addInstallation()
        assertEquals(AppState.Connect("https://host01.example.com"), phone.state)
    }

    @Test
    fun anUntrustedCertificateIsNamed() = runTest {
        val refusing = HttpTransport { throw SSLHandshakeException("").apply { initCause(CertificateException()) } }
        val phone = Phone(this, refusing)
        phone.app.start()
        phone.settle()
        phone.app.connect(host.host)
        assertEquals(Problem.UNTRUSTED_CERTIFICATE, phone.failure().problem)
    }

    @Test
    fun aRetryRepeatsTheCheck() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        phone.settle()
        host.isReachable = false
        phone.app.connect(host.host)
        assertEquals(Problem.OFFLINE, phone.failure().problem)
        host.isReachable = true
        phone.app.retry()
        assertTrue(phone.settle() is AppState.SignIn)
    }

    @Test
    fun goingBackWhileTheListIsStoredStaysOnTheConnectScreen() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        phone.settle()
        phone.app.connect(host.host)
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS * 2 + MemoryStorage.CALL_MILLIS / 2)
        assertTrue(phone.state is AppState.Checking)
        phone.app.addInstallation()
        assertEquals(AppState.Connect("https://host01.example.com"), phone.settle())
    }

    @Test
    fun aSignedInInstallationOpensAtLaunch() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        phone.settle()
        val id = phone.signInTo(host)

        phone.restart()
        host.isReachable = false
        phone.app.start()
        assertEquals(Problem.OFFLINE, phone.failure().problem)
        assertEquals(id, phone.state.installation?.id)

        host.isReachable = true
        phone.app.retry()
        assertEquals("operator@host01.example.com", (phone.settle() as AppState.Ready).account.email)
    }

    @Test
    fun anUnavailableInstallationSaysHowLongToWait() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        phone.settle()
        phone.signInTo(host)
        host.apiStatus = 503
        host.retryAfterSeconds = 61
        phone.restart()
        phone.app.start()
        assertEquals(Problem.SERVER_UNAVAILABLE, phone.failure().problem)
        assertEquals(2, phone.failure().waitMinutes)

        host.apiStatus = 403
        phone.app.retry()
        assertEquals(Problem.NOT_ALLOWED, phone.failure().problem)
        assertNull(phone.failure().waitMinutes)
    }

    @Test
    fun anUnreadableListIsReportedAndKeptUntilTheUserGivesItUp() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        phone.settle()
        phone.signInTo(host)
        phone.storage.registry.write("{\"version\":2}".toByteArray())
        val before = phone.storage.texts

        phone.restart()
        phone.app.start()
        assertEquals(Problem.SAVED_LIST_UNREADABLE, phone.failure().problem)
        phone.app.retry()
        assertEquals(Problem.SAVED_LIST_UNREADABLE, phone.failure().problem)
        assertEquals(before, phone.storage.texts)

        phone.app.startOver()
        assertEquals(AppState.Connect(), phone.settle())
        assertEquals(emptyMap<String, String>(), phone.storage.texts)
    }
}

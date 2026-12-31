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

    private fun Phone.failure(): Failure = (settle() as? AppState.Failed)?.failure ?: throw AssertionError("$state")

    /** Why the check of [input] failed. The user can correct the address in its field. */
    private fun Phone.failedCheck(input: String): Failure {
        val screen = settle() as? AppState.Connect ?: throw AssertionError("$state")
        assertEquals(input, screen.input)
        return (screen.problem as ConnectProblem.CheckFailed).failure
    }

    @Test
    fun anUnconfirmedAddressIsNotRestoredAtLaunch() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        assertEquals(AppState.Connect(), phone.settle())

        phone.app.connect(" Host01.example.com/login ")
        assertEquals(
            AppState.Checking(" Host01.example.com/login ", InstallationAddress.parse("host01.example.com")),
            phone.state,
        )
        val added = (phone.settle() as AppState.SignIn).installation
        assertEquals("host01.example.com", added.displayName)

        phone.restart()
        phone.app.start()
        assertEquals(AppState.Connect(), phone.settle())
        assertTrue(phone.app.registry.value?.installations?.isEmpty() == true)
    }

    @Test
    fun aProvisionalInstallationReturnsToEditableConnect() = runTest {
        val other = FakeInstallation("host02.example.com")
        val phone = Phone(this, FakeInternet(host, other))
        phone.app.start()
        phone.settle()
        phone.app.connect(host.host)
        assertTrue(phone.settle() is AppState.SignIn)

        phone.app.signIn()
        phone.settle()
        phone.openBrowser()
        phone.app.browserClosed()
        assertTrue(phone.settle() is AppState.SignIn)

        phone.app.cancelAdding()
        assertEquals(AppState.Connect(host.host), phone.settle())
        assertTrue(phone.app.registry.value?.installations?.isEmpty() == true)

        phone.app.connect(host.host)
        phone.settle()
        phone.app.signIn()
        phone.settle()
        val answer = host.approve(phone.openBrowser())
        host.isReachable = false
        phone.app.browserAnswered(answer)
        assertEquals(Problem.OFFLINE, phone.failure().problem)

        phone.app.cancelAdding()
        assertEquals(AppState.Connect(host.host), phone.settle())
        assertTrue(phone.app.registry.value?.installations?.isEmpty() == true)

        phone.app.connect(other.host)
        assertEquals(other.host, (phone.settle() as AppState.SignIn).installation.displayName)
    }

    @Test
    fun aTextThatIsNoAddressStaysToBeCorrected() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        phone.settle()
        phone.app.connect("http://host01.example.com")
        val problem = ConnectProblem.NotAnAddress(InstallationAddress.Problem.INSECURE_SCHEME)
        assertEquals(AppState.Connect("http://host01.example.com", problem), phone.settle())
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
            assertEquals(problem, phone.failedCheck(host.host).problem)
            assertEquals(emptyMap<String, String>(), phone.storage.texts)
        }
    }

    @Test
    fun anUntrustedCertificateIsNamed() = runTest {
        val refusing = HttpTransport { throw SSLHandshakeException("").apply { initCause(CertificateException()) } }
        val phone = Phone(this, refusing)
        phone.app.start()
        phone.settle()
        phone.app.connect(host.host)
        assertEquals(Problem.UNTRUSTED_CERTIFICATE, phone.failedCheck(host.host).problem)
    }

    @Test
    fun aFailedCheckCanBeRepeated() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        phone.settle()
        host.isReachable = false
        phone.app.connect(host.host)
        assertEquals(Problem.OFFLINE, phone.failedCheck(host.host).problem)
        host.isReachable = true
        phone.app.connect(host.host)
        assertTrue(phone.settle() is AppState.SignIn)
    }

    @Test
    fun aCancelledDiscoveryKeepsTheTextWithoutSavingIt() = runTest {
        val phone = Phone(this, internet)
        phone.app.start()
        phone.settle()
        phone.app.connect(host.host)
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS)
        assertTrue(phone.state is AppState.Checking)
        phone.app.cancelAdding()
        assertEquals(AppState.Connect(host.host), phone.settle())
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

    @Test
    fun anUnreadableListStaysUntilTheMapTilesAreGone() = runTest {
        val phone = Phone(this, internet)
        phone.storage.registry.write("{\"version\":2}".toByteArray())
        val before = phone.storage.texts
        phone.areTilesStuck = true
        phone.app.start()
        assertEquals(Problem.SAVED_LIST_UNREADABLE, phone.failure().problem)
        phone.app.startOver()
        assertEquals(Problem.STORAGE_UNAVAILABLE, phone.failure().problem)
        phone.app.retry()
        assertEquals(Problem.SAVED_LIST_UNREADABLE, phone.failure().problem)
        assertEquals(before, phone.storage.texts)

        phone.areTilesStuck = false
        phone.app.startOver()
        assertEquals(AppState.Connect(), phone.settle())
        assertEquals(emptyMap<String, String>(), phone.storage.texts)
    }
}

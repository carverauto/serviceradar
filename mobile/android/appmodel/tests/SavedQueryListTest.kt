package com.serviceradar.mobile.appmodel

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Saved queries belong to an installation, for as long as the user has it. */
@OptIn(ExperimentalCoroutinesApi::class)
class SavedQueryListTest {
    private val host = FakeInstallation("host01.example.com")
    private val other = FakeInstallation("host02.example.com")

    private fun TestScope.phone(): Phone {
        val phone = Phone(this, FakeInternet(host, other))
        phone.app.start()
        phone.settle()
        return phone
    }

    private val Phone.queries: SavedQueryList
        get() = (state as AppState.Ready).screens.savedQueries

    private fun Phone.save(name: String) {
        queries.save(name, "in:logs")
        settle()
    }

    private fun Phone.names(): List<String>? {
        queries.load()
        settle()
        return queries.state.value.queries?.map { it.name }
    }

    private fun Phone.files() = storage.texts.keys.filter { it.startsWith("queries/") }

    @Test
    fun eachInstallationHasItsOwnAfterARestart() = runTest {
        val phone = phone()
        val first = phone.signInTo(host)
        phone.save("Errors")
        phone.signInTo(other)
        assertEquals(emptyList<String>(), phone.names())
        phone.save("Slow")
        phone.restart()
        phone.app.start()
        phone.settle()
        assertEquals(listOf("Slow"), phone.names())
        phone.app.open(first)
        phone.settle()
        assertEquals(listOf("Errors"), phone.names())
    }

    @Test
    fun onlyTheUserEndsThem() = runTest {
        val phone = phone()
        val id = phone.signInTo(host)
        phone.save("Errors")
        // The session ends by itself, and the user signs in again.
        host.endSessions()
        phone.app.refresh()
        assertTrue("${phone.settle()}", phone.state is AppState.SignIn)
        phone.signInTo(host)
        assertEquals(listOf("Errors"), phone.names())

        // One more is on its way to the file while the user signs out.
        phone.queries.save("Late", "in:logs")
        phone.app.signOut()
        phone.settle()
        assertEquals(emptyList<String>(), phone.files())
        phone.signInTo(host)
        phone.save("Slow")
        phone.app.remove(id)
        phone.settle()
        assertEquals(emptyList<String>(), phone.files())
    }

    /** Signing out takes a while, because the server is told. */
    @Test
    fun theyAreGoneFirstWhenTheUserSignsOut() = runTest {
        val phone = phone()
        phone.signInTo(host)
        phone.save("Errors")
        phone.app.signOut()
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS / 2)
        phone.restart()
        assertEquals(emptyList<String>(), phone.files())
    }

    @Test
    fun aSignOutThatCannotDeleteThemDeletesTheRestAndSaysSo() = runTest {
        val phone = phone()
        val id = phone.signInTo(host)
        phone.save("Errors")
        phone.storage.cached += id
        phone.storage.areQueriesStuck = true
        phone.app.signOut()
        phone.settle()
        assertEquals(Problem.STORAGE_UNAVAILABLE, (phone.state as? AppState.Failed)?.failure?.problem)
        assertEquals(listOf("queries/$id"), phone.files())
        assertTrue(phone.storage.texts.keys.none { it.startsWith("tokens/") } && phone.storage.cached.isEmpty())
        assertEquals(0, host.sessions)

        phone.storage.areQueriesStuck = false
        phone.app.retry()
        assertTrue("${phone.settle()}", phone.state is AppState.SignIn)
        assertEquals(emptyList<String>(), phone.files())
    }

    @Test
    fun aFileThatCannotBeReadIsNotOverwritten() = runTest {
        val phone = phone()
        val file = phone.storage.savedQueries(phone.signInTo(host))
        file.write("damaged".toByteArray())
        assertNull(phone.names())
        assertTrue(phone.queries.state.value.isUnreadable)
        phone.save("Errors")
        assertEquals(SavedQueryList.NotSaved.UNREADABLE, phone.queries.state.value.notSaved)
        assertEquals("damaged", file.read()?.decodeToString())
        phone.queries.deleteAll()
        phone.save("Errors")
        assertEquals(listOf("Errors"), phone.names())
    }

    @Test
    fun aQueryThatWasNotStoredIsNotShown() = runTest {
        val phone = phone()
        phone.signInTo(host)
        phone.save("Errors")
        phone.storage.isReadOnly = true
        phone.save("Slow")
        assertEquals(listOf("Errors"), phone.names())
        assertEquals(SavedQueryList.NotSaved.STORAGE, phone.queries.state.value.notSaved)
    }
}

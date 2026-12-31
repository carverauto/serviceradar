package com.serviceradar.mobile.appmodel

import io.kotest.property.Arb
import io.kotest.property.arbitrary.choice
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.arbitrary.map
import io.kotest.property.arbitrary.of
import io.kotest.property.checkAll
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** A user who taps anything at any time, on a bad network and with storage that fails. */
@OptIn(ExperimentalCoroutinesApi::class)
class AppModelPropertyTest {
    private sealed interface Step {
        data class Wait(val millis: Int) : Step

        data class Connect(val host: Int) : Step

        data class Open(val index: Int) : Step

        data class Remove(val index: Int) : Step

        data class Reach(val host: Int, val reachable: Boolean) : Step

        data class EndSessions(val host: Int) : Step

        data class Storage(val works: Boolean) : Step

        data class Tap(val button: Button) : Step
    }

    private enum class Button { SIGN_IN, APPROVE, APPROVE_LATE, CANCEL, SIGN_OUT, RETRY, REFRESH, ADD, BACK, RESTART }

    // Most waits end while something is still on its way.
    private val steps =
        Arb.list(
            Arb.choice(
                Arb.int(1..2_500).map { Step.Wait(it) },
                Arb.int(1..2_500).map { Step.Wait(it) },
                Arb.of(20_000).map { Step.Wait(it) },
                Arb.int(0..2).map { Step.Connect(it) },
                Arb.int(0..2).map { Step.Open(it) },
                Arb.int(0..2).map { Step.Remove(it) },
                Arb.of(listOf(true, true, false)).map { Step.Reach(0, it) },
                Arb.int(0..2).map { Step.EndSessions(it) },
                Arb.of(listOf(true, true, true, false)).map { Step.Storage(it) },
                Arb.of(Button.entries + listOf(Button.SIGN_IN, Button.APPROVE, Button.APPROVE)).map { Step.Tap(it) },
            ),
            1..60,
        )

    /** How often the runs reached the cases this test is about. */
    private val reached = mutableMapOf<String, Int>()

    @Test
    fun theScreenAlwaysBelongsToTheInstallationTheUserChose() {
        runBlocking {
            checkAll(1_000, Arb.int(0..2), steps) { saved, steps -> runTest { Life(this).live(saved, steps) } }
        }
        val cases = listOf("Ready", "SignIn", "Failed", "Connect", "removed", "not removed")
        assertEquals("$reached", emptyList<String>(), cases.filter { it !in reached })
    }

    private inner class Life(private val test: TestScope) {
        private val hosts = List(3) { FakeInstallation("host0$it.example.com") }
        private val phone = Phone(test, FakeInternet(*hosts.toTypedArray()))
        private var page: String? = null
        private var pageAtRestart: String? = null
        private val list get() = phone.app.registry.value?.installations.orEmpty()

        suspend fun live(savedCount: Int, steps: List<Step>) {
            // So slow that many steps are taken in the middle of a call.
            phone.storage.callMillis = 300
            phone.app.start()
            phone.settle()
            // Discovery alone no longer sets up an installation the user can remove.
            hosts.take(savedCount).forEach { phone.signInTo(it) }
            for (step in steps) {
                take(step)
                check()
            }

            // With a good network and storage, one retry leads somewhere.
            hosts.forEach { it.isReachable = true }
            phone.storage.isReadOnly = false
            phone.settle()
            phone.app.retry()
            val last = phone.settle()
            assertTrue(
                "$last",
                last is AppState.Ready || last is AppState.SignIn || last is AppState.SigningIn ||
                    last is AppState.Connect,
            )
            check()
            last.installation?.let { shown ->
                if (last is AppState.Ready || list.any { it.id == shown.id }) {
                    assertEquals(phone.app.registry.value?.activeId, shown.id)
                } else {
                    assertTrue(list.none { it.address == shown.address })
                }
            }

            val stored = Registry.decode(checkNotNull(phone.storage.registry.read() ?: Registry().encode()))
            assertEquals(phone.app.registry.value, stored)
            val saved = stored.installations.map { "tokens/${it.id}" }.toSet()
            val tokens = phone.storage.texts.keys.filter { it.startsWith("tokens/") }.toSet()
            assertEquals("tokens of removed installations", emptySet<String>(), tokens - saved)
            assertEquals(emptyList<String>(), hosts.flatMap { it.violations })
        }

        private suspend fun take(step: Step) {
            val app = phone.app
            val before = phone.state
            when (step) {
                is Step.Wait -> test.advanceTimeBy(step.millis.toLong())

                is Step.Connect -> app.connect(hosts[step.host].host)

                is Step.Open -> list.getOrNull(step.index)?.let { chosen ->
                    val isStarting =
                        phone.state == AppState.Starting ||
                            (phone.state as? AppState.Failed)?.during == AppState.Step.Start
                    val isOnItsWayOut = chosen.id in app.removing.value
                    app.open(chosen.id)
                    if (!isStarting && !isOnItsWayOut) {
                        // A deliberate choice can leave the same loading screen visible.
                        pageAtRestart = null
                        assertEquals(AppState.Loading(chosen), phone.state)
                    }
                }

                is Step.Remove -> list.getOrNull(step.index)?.let { app.remove(it.id) }

                is Step.Reach -> hosts[step.host].isReachable = step.reachable

                is Step.EndSessions -> hosts[step.host].endSessions()

                is Step.Storage -> phone.storage.isReadOnly = !step.works

                is Step.Tap -> tap(step.button)
            }
            val navigation = step is Step.Connect || step is Step.Remove ||
                (step is Step.Tap && step.button in listOf(Button.ADD, Button.BACK, Button.SIGN_OUT))
            if (navigation && before != phone.state) pageAtRestart = null
        }

        private suspend fun tap(button: Button) {
            val app = phone.app
            when (button) {
                Button.SIGN_IN -> {
                    app.signIn()
                    test.advanceTimeBy(phone.storage.callMillis * 2)
                    if (app.browserPage.value != null) page = phone.openBrowser()
                }

                Button.APPROVE -> answer(page)

                Button.APPROVE_LATE -> {
                    val late = page
                    app.browserClosed()
                    test.advanceTimeBy(3_000)
                    answer(late)
                }

                Button.CANCEL -> app.browserClosed()

                Button.SIGN_OUT -> app.signOut()

                Button.RETRY -> app.retry()

                Button.REFRESH -> app.refresh()

                Button.ADD -> app.addInstallation()

                Button.BACK -> app.cancelAdding()

                Button.RESTART -> {
                    pageAtRestart = page
                    phone.restart()
                    phone.app.start()
                }
            }
        }

        private fun answer(page: String?) {
            val host = hosts.find { page?.startsWith("https://${it.host}/") == true } ?: return
            val before = phone.state
            phone.app.browserAnswered(host.approve(checkNotNull(page)))
            // Only a provisional sign-in interrupted by a restart can replace the restored screen.
            if (before.installation?.id != phone.state.installation?.id) {
                assertEquals(pageAtRestart, page)
                val resumed = (phone.state as AppState.SigningIn).installation
                assertEquals(host.host, resumed.displayName)
                assertTrue("installation_id=${resumed.id}" in page.substringAfter('?').split('&'))
                assertTrue(list.none { it.address == resumed.address })
            }
        }

        /** Holds at any moment. */
        private fun check() {
            val state = phone.state
            count(state::class.simpleName ?: "")
            if (phone.app.notRemoved.value != null) count("not removed")
            if (phone.app.removing.value.isNotEmpty()) count("removed")
            if (state is AppState.Ready) {
                assertEquals("operator@${state.installation.displayName}", state.account.email)
            }
            if (state is AppState.SignIn) {
                val id = state.installation.id
                assertTrue("tokens behind the sign-in screen", "tokens/$id" !in phone.storage.texts)
            }
        }

        private fun count(case: String) {
            reached[case] = (reached[case] ?: 0) + 1
        }
    }
}

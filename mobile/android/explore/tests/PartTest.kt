package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.VirtualClock
import java.io.IOException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class PartTest {
    private val answers = mutableListOf<CompletableDeferred<String?>>()

    private fun TestScope.part() = Part(backgroundScope, VirtualClock(testScheduler)) {
        CompletableDeferred<String?>().also { answers += it }.await()
    }

    private fun TestScope.answer(value: String?) {
        answers.last().complete(value)
        testScheduler.runCurrent()
    }

    private fun TestScope.fail(error: ApiException) {
        answers.last().completeExceptionally(error)
        testScheduler.runCurrent()
    }

    private fun Part<String>.shown() = state.value as PartState.Shown

    @Test
    fun oldDataStaysUntilItIsWrong() = runTest {
        val part = part()
        part.show()
        testScheduler.runCurrent()
        answer("old")
        part.refresh()
        testScheduler.runCurrent()
        assertEquals("old", part.shown().value)
        fail(ApiException.Offline(IOException()))
        assertEquals("old", part.shown().value)
        assertTrue(part.shown().failure is ApiException.Offline)
        part.refresh()
        testScheduler.runCurrent()
        // Without its store the installation has nothing newer, ever.
        fail(ApiException.Rejected("starrocks_required"))
        assertTrue("${part.state.value}", part.state.value is PartState.Failed)
        part.refresh()
        testScheduler.runCurrent()
        answer(null)
        assertEquals(PartState.Empty, part.state.value)
    }

    @Test
    fun anAnswerToTheQuestionBeforeIsNotShown() = runTest {
        val part = part()
        part.show()
        testScheduler.runCurrent()
        val late = answers.last()
        part.restart()
        testScheduler.runCurrent()
        assertEquals("asked again", 2, answers.size)
        late.complete("last hour")
        testScheduler.runCurrent()
        assertEquals(PartState.Loading, part.state.value)
        answer("last week")
        assertEquals("last week", part.shown().value)
    }

    @Test
    fun aChangeIsNotUndoneByARefreshFromBefore() = runTest {
        val part = part()
        part.show()
        testScheduler.runCurrent()
        answer("pending")
        part.refresh()
        testScheduler.runCurrent()
        part.replace("acknowledged")
        answer("pending")
        assertEquals("acknowledged", part.shown().value)
    }

    @Test
    fun asksNothingBeforeItIsSeen() = runTest {
        val part = part()
        testScheduler.advanceTimeBy(600_000)
        part.refreshIfDue()
        part.refreshIfShown()
        part.restart()
        testScheduler.runCurrent()
        assertEquals(0, answers.size)
    }
}

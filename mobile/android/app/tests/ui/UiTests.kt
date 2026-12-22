package com.serviceradar.mobile.uitests

import android.app.Activity
import android.app.Instrumentation
import android.os.Bundle
import org.junit.runner.Description
import org.junit.runner.JUnitCore
import org.junit.runner.Request
import org.junit.runner.notification.Failure
import org.junit.runner.notification.RunListener

/** Runs every test, or the one that the argument `test` names, as in `RestartTest#signsIn`. */
class UiTests : Instrumentation() {
    override fun onCreate(arguments: Bundle?) {
        super.onCreate(arguments)
        running = this
        chosen = arguments?.getString("test")
        start()
    }

    override fun onStart() {
        super.onStart()
        val junit = JUnitCore().apply { addListener(Progress()) }
        val result = junit.run(chosen?.let(::request) ?: Request.classes(*ALL))
        val isGood = result.wasSuccessful() && result.runCount > 0
        val summary = "${result.runCount} tests, ${result.failureCount} failed"
        finish(if (isGood) Activity.RESULT_OK else Activity.RESULT_CANCELED, text(summary))
    }

    private fun request(name: String): Request {
        val (type, method) = name.split("#")
        return Request.method(Class.forName("${UiTests::class.java.packageName}.$type"), method)
    }

    private fun text(content: String) = Bundle().apply { putString(REPORT_KEY_STREAMRESULT, "\n$content\n") }

    private inner class Progress : RunListener() {
        override fun testStarted(description: Description) = sendStatus(0, text("$description started"))

        override fun testFailure(failure: Failure) {
            val screen = Screen(uiAutomation)
            screen.save("failed-${failure.description.testClass.simpleName}-${failure.description.methodName}")
            sendStatus(0, text("${failure.description} FAILED\n${failure.trace}\nOn the screen:\n${screen.describe()}"))
        }
    }

    companion object {
        private val ALL =
            arrayOf(
                MapTest::class.java,
                MeasureTest::class.java,
                LooksTest::class.java,
                SessionTest::class.java,
                InstallationsTest::class.java,
                CatalogTest::class.java,
                DashboardTest::class.java,
            )

        private var chosen: String? = null

        lateinit var running: UiTests
            private set
    }
}

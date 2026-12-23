package com.serviceradar.mobile.uitests

import android.app.Activity
import android.app.Instrumentation
import android.content.res.Configuration
import android.os.Bundle
import android.view.WindowInsets
import java.util.concurrent.ConcurrentHashMap
import org.junit.runner.Description
import org.junit.runner.JUnitCore
import org.junit.runner.Request
import org.junit.runner.notification.Failure
import org.junit.runner.notification.RunListener

/**
 * Runs the tests that can share a start of the app, or the one that the argument `test` names, as in
 * `RestartTest#signsIn`.
 */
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

    // Android calls the activities of the app through these two.

    override fun callActivityOnStart(activity: Activity) {
        started += activity
        super.callActivityOnStart(activity)
    }

    override fun callActivityOnStop(activity: Activity) {
        super.callActivityOnStop(activity)
        started -= activity
    }

    private val started = ConcurrentHashMap.newKeySet<Activity>()

    /** False after the app has done all that it does when it leaves the screen. */
    val isAppStarted: Boolean
        get() = started.isNotEmpty()

    /** What each activity on the screen is drawn for. */
    fun startedLooks(): List<Configuration> = started.map { it.resources.configuration }

    /** Where the keyboard begins on the screen once it is there. The app fills the screen. */
    fun keyboardTop(): Int? {
        val app = started.singleOrNull()?.window?.decorView ?: return null
        val insets = app.rootWindowInsets?.takeIf { it.isVisible(WindowInsets.Type.ime()) } ?: return null
        return app.height - insets.getInsets(WindowInsets.Type.ime()).bottom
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
                LooksTest::class.java,
                StateLooksTest::class.java,
                SessionTest::class.java,
                InstallationsTest::class.java,
                AboutTest::class.java,
                CatalogTest::class.java,
                DashboardTest::class.java,
                MapTest::class.java,
                LateMapTest::class.java,
                DeviceTest::class.java,
                CameraTest::class.java,
                RecordingTest::class.java,
                ObserveTest::class.java,
                QueryTest::class.java,
                HomeTest::class.java,
                AlertTest::class.java,
            )

        private var chosen: String? = null

        lateinit var running: UiTests
            private set
    }
}

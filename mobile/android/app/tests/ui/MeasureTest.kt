package com.serviceradar.mobile.uitests

import android.os.SystemClock
import org.junit.Test

/** Temporary: how long a large map takes and how much memory. */
class MeasureTest {
    private val screen = Screen(UiTests.running.uiAutomation)

    @Test
    fun small() = measure("Site map", "Sites: 8 rows.")

    @Test
    fun largeWithClusters() = measure("large map", "Points: 20000 rows.")

    @Test
    fun largeWithoutClusters() = measure("large plain map", "Points: 20000 rows.")

    private fun measure(name: String, rows: String) {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Dashboards")
        phone.scrollTo(name)
        phone.see(name)
        memory("$name before")
        val start = SystemClock.uptimeMillis()
        phone.tap(name)
        until(start) { phone.findMap()?.label?.contains(rows) == true }
        println("MEASURE $name rows here after ${SystemClock.uptimeMillis() - start} ms")
        until(start) { phone.findMap()?.let { phone.shows(MapColor.CRITICAL, it) } == true }
        println("MEASURE $name drawn after ${SystemClock.uptimeMillis() - start} ms")
        memory("$name drawn")
        phone.screenshot("measure-${name.replace(' ', '-')}")
        repeat(3) { phone.findMap()?.let(phone::enlargeMap) }
        memory("$name moved")
        SystemClock.sleep(5000)
        memory("$name later")
        phone.screenshot("measure-${name.replace(' ', '-')}-closer")
        phone.goBack()
        phone.see("Favorites")
        SystemClock.sleep(3000)
        memory("$name closed")
    }

    private fun until(start: Long, isTrue: () -> Boolean) {
        while (!isTrue()) {
            check(SystemClock.uptimeMillis() < start + 90_000) { "too slow" }
            SystemClock.sleep(20)
        }
    }

    private fun memory(moment: String) {
        val wanted = listOf("Native Heap:", "Java Heap:", "Graphics:", "TOTAL PSS:")
        screen.run("dumpsys meminfo com.serviceradar.mobile").lines()
            .filter { line -> wanted.any { it in line } }
            .forEach { println("MEASURE $moment ${it.trim()}") }
    }
}

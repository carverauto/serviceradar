package com.serviceradar.mobile.uitests

import android.accessibilityservice.AccessibilityServiceInfo
import android.app.UiAutomation
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Point
import android.graphics.Rect
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import android.view.MotionEvent.PointerCoords
import android.view.MotionEvent.PointerProperties
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import kotlin.math.abs

/** Something on the screen that has a text or a description. */
class Item(val label: String, val bounds: Rect, val node: AccessibilityNodeInfo)

/** What a screen reader finds on the phone, in the app and in the browser. */
class Screen(private val automation: UiAutomation) {
    init {
        val info = automation.serviceInfo
        info.flags = info.flags or AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
        automation.serviceInfo = info
    }

    /** From the front to the back. */
    fun items(): List<Item> {
        automation.clearCache()
        return automation.windows
            .filter { it.type == AccessibilityWindowInfo.TYPE_APPLICATION }
            .mapNotNull { it.root }
            .flatMap(::below)
            .filter { it.isVisibleToUser }
            .flatMap { node ->
                val bounds = Rect().also(node::getBoundsInScreen)
                val labels = listOfNotNull(node.text, node.contentDescription).map { it.toString() }
                labels.ifEmpty { if (node.isEditable) listOf("") else emptyList() }.map { Item(it, bounds, node) }
            }
    }

    private fun below(node: AccessibilityNodeInfo): List<AccessibilityNodeInfo> =
        listOf(node) + (0 until node.childCount).mapNotNull(node::getChild).flatMap(::below)

    fun describe(): String = items().joinToString("\n") { "${it.bounds.toShortString()} ${it.label}" }

    /** The runner on the computer collects the pictures from there. */
    fun save(name: String) {
        run("screencap -p /data/local/tmp/ui_tests/$name.png")
    }

    /** Whether some pixel in the middle of [bounds] has the colour. */
    fun shows(color: Int, bounds: Rect): Boolean {
        val picture = automation.takeScreenshot().copy(Bitmap.Config.ARGB_8888, false)
        val side = bounds.width() / 10
        val (left, top) = bounds.centerX() - side / 2 to bounds.centerY() - side / 2
        return (0 until side * side).any { place ->
            val pixel = picture.getPixel(left + place % side, top + place / side)
            listOf(Color::red, Color::green, Color::blue).all { part ->
                abs(part(pixel) - part(color)) < COLOR_TOLERANCE
            }
        }
    }

    /** Moves two fingers at the same time, each from its first to its second point. */
    fun drag(first: Pair<Point, Point>, second: Pair<Point, Point>) {
        val start = SystemClock.uptimeMillis()
        val fingers = listOf(first, second)
        val names = Array(2) { index -> PointerProperties().apply { id = index } }

        fun send(action: Int, count: Int, part: Float) {
            val places = Array(2) { index ->
                val (from, to) = fingers[index]
                PointerCoords().apply {
                    x = from.x + (to.x - from.x) * part
                    y = from.y + (to.y - from.y) * part
                    pressure = 1f
                    size = 1f
                }
            }
            val now = SystemClock.uptimeMillis()
            val touch = InputDevice.SOURCE_TOUCHSCREEN
            val event = MotionEvent.obtain(start, now, action, count, names, places, 0, 0, 1f, 1f, 0, 0, touch, 0)
            check(automation.injectInputEvent(event, true)) { "the phone did not take a touch" }
            event.recycle()
        }

        val secondFinger = 1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT
        send(MotionEvent.ACTION_DOWN, 1, 0f)
        send(MotionEvent.ACTION_POINTER_DOWN or secondFinger, 2, 0f)
        for (step in 1..DRAG_STEPS) {
            send(MotionEvent.ACTION_MOVE, 2, step.toFloat() / DRAG_STEPS)
            SystemClock.sleep(FRAME_MS)
        }
        send(MotionEvent.ACTION_POINTER_UP or secondFinger, 2, 1f)
        send(MotionEvent.ACTION_UP, 1, 1f)
    }

    /** Runs a command as `adb shell` does, but without a shell: quotes have no meaning. */
    fun run(command: String): String =
        ParcelFileDescriptor.AutoCloseInputStream(automation.executeShellCommand(command)).bufferedReader().readText()

    private companion object {
        const val COLOR_TOLERANCE = 12

        /** Few, because MapLibre ignores fingers that move apart slowly. */
        const val DRAG_STEPS = 12
        const val FRAME_MS = 16L
    }
}

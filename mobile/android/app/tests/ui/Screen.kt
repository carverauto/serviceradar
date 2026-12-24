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

    /** From the front to the back, without the pages of Android itself. */
    fun items(): List<Item> = items { it.type == AccessibilityWindowInfo.TYPE_APPLICATION }

    private fun items(isWanted: (AccessibilityWindowInfo) -> Boolean): List<Item> =
        nodes(isWanted).filter { it.isVisibleToUser }.flatMap { node ->
            val bounds = Rect().also(node::getBoundsInScreen)
            val labels = listOfNotNull(node.text, node.contentDescription).map { it.toString() }
            labels.ifEmpty { if (node.isEditable) listOf("") else emptyList() }.map { Item(it, bounds, node) }
        }

    private fun nodes(isWanted: (AccessibilityWindowInfo) -> Boolean = { true }): List<AccessibilityNodeInfo> {
        automation.clearCache()
        return automation.windows.filter(isWanted).mapNotNull { it.root }.flatMap(::below)
    }

    /** Everything that a screen reader could get from the app, also what cannot be seen. */
    fun textsOfTheApp(): Set<String> {
        val app = UiTests.running.targetContext.packageName
        return nodes().filter { it.packageName?.toString() == app }
            .flatMap { listOfNotNull(it.text, it.contentDescription, it.hintText) }
            .map { it.toString() }.toSet()
    }

    /** Whether the app or the browser takes keys in the window that lies in front. */
    fun hasFocusInFront(): Boolean =
        automation.windows.firstOrNull { it.type == AccessibilityWindowInfo.TYPE_APPLICATION }?.isFocused == true

    /** Whether a page of Android itself waits for text, such as the one that asks for the PIN. */
    fun hasSystemField(): Boolean =
        nodes { it.type == AccessibilityWindowInfo.TYPE_SYSTEM }.any { it.isEditable && it.isFocused }

    /** Whether the keyboard is there and hides nothing of this. */
    fun isAboveKeyboard(item: Item): Boolean {
        val keyboard = automation.windows.find { it.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD } ?: return false
        return item.bounds.bottom <= Rect().also(keyboard::getBoundsInScreen).top
    }

    private fun below(node: AccessibilityNodeInfo): List<AccessibilityNodeInfo> =
        listOf(node) + (0 until node.childCount).mapNotNull(node::getChild).flatMap(::below)

    /** Without the keys of the keyboard. */
    fun describe(): String = items { it.type != AccessibilityWindowInfo.TYPE_INPUT_METHOD }
        .joinToString("\n") { "${it.bounds.toShortString()} ${it.label}" }

    /** The runner on the computer collects the pictures from there. */
    fun save(name: String) {
        run("screencap -p /data/local/tmp/ui_tests/$name.png")
    }

    /** Whether some pixel in the middle of [bounds] has the colour. False while there is no screenshot. */
    fun shows(color: Int, bounds: Rect): Boolean {
        val screenshot = automation.takeScreenshot() ?: return false
        val picture = screenshot.copy(Bitmap.Config.ARGB_8888, false)
        screenshot.recycle()
        try {
            val side = bounds.width() / 10
            val middle = Rect(bounds.centerX() - side / 2, bounds.centerY() - side / 2, 0, 0)
            middle.right = middle.left + side
            middle.bottom = middle.top + side
            if (!middle.intersect(0, 0, picture.width, picture.height)) return false
            return (middle.top until middle.bottom).any { y ->
                (middle.left until middle.right).any { x ->
                    val pixel = picture.getPixel(x, y)
                    listOf(Color::red, Color::green, Color::blue).all { part ->
                        abs(part(pixel) - part(color)) < COLOR_TOLERANCE
                    }
                }
            }
        } finally {
            picture.recycle()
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

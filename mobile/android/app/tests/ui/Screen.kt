package com.serviceradar.mobile.uitests

import android.accessibilityservice.AccessibilityServiceInfo
import android.app.UiAutomation
import android.graphics.Rect
import android.os.ParcelFileDescriptor
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo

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

    /** Runs a command as `adb shell` does, but without a shell: quotes have no meaning. */
    fun run(command: String): String =
        ParcelFileDescriptor.AutoCloseInputStream(automation.executeShellCommand(command)).bufferedReader().readText()
}

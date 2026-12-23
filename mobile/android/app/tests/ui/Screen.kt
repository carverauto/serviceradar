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

    /** Whether a page of Android itself waits for text, such as the one that asks for the PIN. */
    fun hasSystemField(): Boolean =
        nodes { it.type == AccessibilityWindowInfo.TYPE_SYSTEM }.any { it.isEditable && it.isFocused }

    private fun below(node: AccessibilityNodeInfo): List<AccessibilityNodeInfo> =
        listOf(node) + (0 until node.childCount).mapNotNull(node::getChild).flatMap(::below)

    /** Without the keys of the keyboard. */
    fun describe(): String = items { it.type != AccessibilityWindowInfo.TYPE_INPUT_METHOD }
        .joinToString("\n") { "${it.bounds.toShortString()} ${it.label}" }

    /** The runner on the computer collects the pictures from there. */
    fun save(name: String) {
        run("screencap -p /data/local/tmp/ui_tests/$name.png")
    }

    /** Runs a command as `adb shell` does, but without a shell: quotes have no meaning. */
    fun run(command: String): String =
        ParcelFileDescriptor.AutoCloseInputStream(automation.executeShellCommand(command)).bufferedReader().readText()
}

package com.serviceradar.mobile.uitests

import android.content.res.Configuration
import android.graphics.Point
import android.graphics.Rect
import android.os.Bundle
import android.os.SystemClock
import android.view.accessibility.AccessibilityNodeInfo

private const val PATIENCE_MS = 20_000L
private const val PAUSE_MS = 150L

/** Below the field for the name of a query. */
const val NAME_HINT = "Enter a name of 1 to 80 characters."

/** The [tablet] is the size of its screen, two pixels for each dp. */
enum class Look(val nightMode: String = "no", val fontScale: String = "1.0", val tablet: String? = null) {
    LIGHT,
    DARK(nightMode = "yes"),
    LARGEST_TEXT(fontScale = "2.0"),
    TABLET(tablet = "1600x2560"),

    /** The tabs are at the side, and an alert is next to its list. */
    WIDE_TABLET(tablet = "2560x1600"),
}

/** What a point on a map is drawn in, as in `design/tokens.json`. */
enum class MapColor(val light: Int, val dark: Int) {
    OK(0x08683f, 0x5ad69b),
    CRITICAL(0xb4232f, 0xff8f8c),
}

/** The emulator, used the way a person does: by what is on the screen. */
class Phone(private val look: Look = Look.LIGHT) {
    val screen = Screen(UiTests.running.uiAutomation)

    /** Starts the app without any installation, and the server without any session. */
    fun reset(): Phone {
        // Android gives the network only to an app on the screen, and the tests run in the app.
        startAnew()
        StubServer.reset()
        startInLook()
        leaveInstallations()
        return this
    }

    /** The app starts on the first screen, but is still signed in or locked. */
    fun startInLook() {
        screen.run("cmd uimode night ${look.nightMode}")
        screen.run("settings put system font_scale ${look.fontScale}")
        screen.run("wm size ${look.tablet ?: "reset"}")
        screen.run("wm density ${if (look.tablet != null) "320" else "reset"}")
        // Android can keep an app hidden that starts while the look changes.
        waitFor("the look") { items -> items.firstOrNull()?.takeIf { isInLook() } }
        startAnew()
    }

    private fun isInLook(): Boolean {
        val now = UiTests.running.targetContext.resources.configuration
        val isDark = now.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
        return isDark == (look == Look.DARK) &&
            now.fontScale == look.fontScale.toFloat() &&
            (now.smallestScreenWidthDp >= TABLET_DP) == (look.tablet != null)
    }

    /**
     * Closes a browser that a test left open over the app.
     *
     * The home screen of Android builds itself anew after a change of the look, and then hides an app that has just
     * started, although the app runs. It shows the app again when someone goes home and opens it.
     */
    private fun startAnew() {
        repeat(MAX_STARTS) {
            screen.run("am start -W -f 0x10008000 -n com.serviceradar.mobile/.MainActivity")
            if (comes(START_MS) { screen.textsOfTheApp().isNotEmpty() }) return
            screen.run("input keyevent KEYCODE_HOME")
        }
        throw AssertionError("the app did not come to the screen")
    }

    private fun comes(patience: Long, isTrue: () -> Boolean): Boolean {
        val end = SystemClock.uptimeMillis() + patience
        while (SystemClock.uptimeMillis() < end) {
            if (isTrue()) return true
            SystemClock.sleep(PAUSE_MS)
        }
        return false
    }

    /** The sessions of the test before are over, so the app shows the sign-in of an installation or has none. */
    private fun leaveInstallations() {
        val first = waitFor("a first screen") { items -> items.find { it.label in setOf("Connect", "Installations") } }
        if (first.label == "Connect") {
            if (find("Cancel") == null) return
            tap("Cancel")
        }
        tap("Installations")
        while (true) {
            val next = waitFor("the installations or none") { items ->
                items.find { it.label.startsWith("Remove ") || it.label == "Connect" }
            }
            if (next.label == "Connect") return
            removeInstallation(next.label.removePrefix("Remove "))
        }
    }

    // Steps that many tests share

    fun connect(address: String) {
        write(address)
        tap("Connect")
    }

    /** Goes through the browser. [inBrowser] runs while its page is open. */
    fun signIn(inBrowser: () -> Unit = {}) {
        tap("Sign in")
        // The page as a whole. Its link is as large.
        see("Sign in to the example")
        inBrowser()
        tap("Sign in to the example")
    }

    fun signInFromStart() {
        connect(StubServer.ADDRESS)
        signIn()
        seeTabs()
    }

    /** The user is signed in. Every user has this tab, and no other screen has the account. */
    fun seeTabs() {
        see("Home")
        see("Account")
    }

    fun openHomeDashboard() {
        openTab("Explore")
        // The one that the user chose as home comes before the favorites.
        tap("SITE01 overview")
    }

    /** The root of the folders. */
    fun openDashboards() {
        openTab("Explore")
        scrollAndTap("All dashboards")
        see("Network map")
    }

    /** A list or tool on the tab Explore. */
    fun openData(name: String) {
        openTab("Explore")
        scrollAndTap(name)
    }

    /** The tabs are at the bottom, on a tablet at the left. Other things can have the same name. */
    fun openTab(name: String) = tap(
        waitFor(name) { items ->
            val named = items.filter { it.label == name }
            if (look.tablet != null) named.minByOrNull { it.bounds.left } else named.maxByOrNull { it.bounds.bottom }
        },
    )

    /** Only the first page of a tab has it. */
    fun openAccountMenu(item: String) {
        tap("Account")
        tap(item)
    }

    /** In the editor. */
    fun saveQueryAs(name: String) {
        tap("Save")
        see(NAME_HINT)
        write(name)
        tap("Save")
    }

    /** In the list of installations. */
    fun removeInstallation(name: String) {
        tap("Remove $name")
        see("Remove this installation?")
        tap("Remove")
        seeNoLonger("Remove $name")
    }

    /** A sheet or dialog takes keys only a moment after it is on the screen, and a key before that is lost. */
    fun goBack() {
        waitUntil("keys for the front window") { screen.hasFocusInFront() }
        screen.run("input keyevent KEYCODE_BACK")
    }

    /** Closes the sheet that has the [label]. Android can lose a key that comes just as a sheet opens. */
    fun closeSheet(label: String) {
        repeat(MAX_KEYS) {
            goBack()
            val end = SystemClock.uptimeMillis() + KEY_MS
            while (SystemClock.uptimeMillis() < end) {
                if (find(label) == null) return
                SystemClock.sleep(PAUSE_MS)
            }
        }
        seeNoLonger(label)
    }

    fun leaveApp() {
        screen.run("input keyevent KEYCODE_HOME")
    }

    fun returnToApp() {
        screen.run("am start -W -n com.serviceradar.mobile/.MainActivity")
    }

    // Looking and touching

    fun find(label: String): Item? = screen.items().find { it.label == label }

    /** Waits until the label is on the screen and stays at its place. */
    fun see(label: String): Item = waitFor(label) { items -> items.find { it.label == label } }

    /** Waits until something that closes is gone. Until then it takes what is meant for the thing below it. */
    fun seeNoLonger(label: String) = waitUntil("anything but $label") { find(label) == null }

    fun seePart(part: String): Item = waitFor(part) { items -> items.find { part in it.label } }

    fun tap(label: String) = tap(see(label))

    /** Takes a [choice] from the menu of a button. [first] is only in the menu, and says that it is open. */
    fun choose(button: String, choice: String, first: String = "Any") {
        tap(button)
        see(first)
        tap(choice)
    }

    private fun tap(item: Item) {
        screen.run("input tap ${item.bounds.centerX()} ${item.bounds.centerY()}")
    }

    /** Replaces what the text field on the screen holds. */
    fun write(text: String) {
        val field = waitFor("a text field") { items -> items.find { it.node.isEditable && it.node.isEnabled } }
        val arguments = Bundle()
        arguments.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
        check(field.node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, arguments)) { "$text was not written" }
    }

    /** Moves what has a range, as a screen reader does. The [part] is from 0 to 1. */
    fun setProgress(label: String, part: Float) {
        val action = AccessibilityNodeInfo.AccessibilityAction.ACTION_SET_PROGRESS.id
        val arguments = Bundle()
        arguments.putFloat(AccessibilityNodeInfo.ACTION_ARGUMENT_PROGRESS_VALUE, part)
        check(see(label).node.performAction(action, arguments)) { "$label did not move" }
    }

    /** Opens a dashboard of the folder on the screen. Its map has a point of this colour in the middle. */
    fun openMap(dashboard: String, point: MapColor): Item {
        scrollTo(dashboard)
        tap(dashboard)
        return seeMap(point)
    }

    /** A map is one picture for a screen reader, so the tests look at its colours. */
    fun seeMap(point: MapColor): Item = waitFor("the map with its points") { items ->
        findMap(items)?.takeIf { shows(point, it) }
    }

    fun findMap(items: List<Item> = screen.items()): Item? = items.find { it.label.startsWith("Map. ") }

    /** Whether there is something of this colour in the middle of the item. */
    fun shows(color: MapColor, item: Item): Boolean =
        screen.shows(if (look == Look.DARK) color.dark else color.light, item.bounds)

    fun tapMiddle(item: Item) = tap(item)

    /** Both fingers go to the right. */
    fun moveMap(map: Item) {
        val bounds = map.bounds
        val (left, step) = bounds.left to bounds.width() / 6
        val (above, below) = bounds.centerY() - step to bounds.centerY() + step
        screen.drag(
            Point(left + step, above) to Point(left + 4 * step, above),
            Point(left + step, below) to Point(left + 4 * step, below),
        )
    }

    /** The fingers move apart. */
    fun enlargeMap(map: Item) {
        val (middle, y) = map.bounds.centerX() to map.bounds.centerY()
        val (near, far) = map.bounds.width() / 14 to map.bounds.width() * 6 / 14
        screen.drag(
            Point(middle - near, y) to Point(middle - far, y),
            Point(middle + near, y) to Point(middle + far, y),
        )
    }

    /** Moves down until something with this text is on the screen. */
    fun scrollTo(part: String): Item = scrollUntil(part) { part in it.label }

    fun scrollAndTap(label: String) {
        scrollUntil(label) { it.label == label }
        tap(label)
    }

    private fun scrollUntil(what: String, isIt: (Item) -> Boolean): Item {
        repeat(MAX_SWIPES) {
            // Rows that arrive after a swipe would be above the screen.
            waitUntil("the end of loading") { find("Loading") == null }
            screen.items().find(isIt)?.let { return it }
            swipe(from = 0.7, to = 0.4)
        }
        throw AssertionError("not found by scrolling: $what")
    }

    /** Slow, so that the list stops where the finger does. Both are parts of the height. */
    fun swipe(from: Double, to: Double) {
        val (width, height) = SCREEN_SIZE.findAll(screen.run("wm size")).last().destructured
        val middle = width.toInt() / 2
        screen.run(
            "input swipe $middle ${(height.toInt() * from).toInt()} $middle ${(height.toInt() * to).toInt()} 900",
        )
        SystemClock.sleep(PAUSE_MS)
    }

    /** Pulls Home or Alerts down until it shows [what]. That goes to its top first, and then asks the server again. */
    fun pullUntil(what: String, isIt: (Item) -> Boolean = { it.label == what }) {
        repeat(MAX_PULLS) {
            swipe(from = 0.3, to = 0.75)
            if (screen.items().any(isIt)) return
        }
        waitFor(what) { items -> items.find(isIt) }
    }

    fun waitUntil(what: String, isTrue: () -> Boolean) {
        waitFor(what) { isTrue().takeIf { it } }
    }

    private fun <T : Any> waitFor(what: String, search: (List<Item>) -> T?): T {
        val end = SystemClock.uptimeMillis() + PATIENCE_MS
        var before: Rect? = null
        while (SystemClock.uptimeMillis() < end) {
            val found = search(screen.items())
            val place = (found as? Item)?.bounds
            if (found != null && place == before) return found
            before = place
            SystemClock.sleep(PAUSE_MS)
        }
        throw AssertionError("not in time: $what")
    }

    /** Saves what is on the screen. The names are the same on iOS. */
    fun screenshot(name: String) = screen.save("${look.name.lowercase().replace('_', '-')}-$name")

    private companion object {
        const val MAX_SWIPES = 40
        const val MAX_STARTS = 3
        const val START_MS = 6_000L

        /** The width of the tablet above. */
        const val TABLET_DP = 800

        const val MAX_KEYS = 3

        const val MAX_PULLS = 20

        /** Longer than a sheet takes to close. */
        const val KEY_MS = 3_000L

        /** The last line is the size in use. */
        val SCREEN_SIZE = Regex("""(\d+)x(\d+)""")
    }
}

package com.serviceradar.mobile.uitests

private const val PIN = "1234"

/** Without one Android has nothing to unlock the app with. Whoever sets it must take it away again. */
fun Phone.setPin() {
    val answer = screen.run("locksettings set-pin $PIN")
    check("Pin set to" in answer) { "no PIN was set: $answer" }
}

/** Does nothing on a phone without a PIN. */
fun Phone.clearPin() {
    screen.run("locksettings clear --old $PIN")
}

/** The page is one of Android, and covers the app. */
fun Phone.seePinPage() = waitUntil("the page that asks for the PIN", screen::hasSystemField)

fun Phone.typePin() {
    seePinPage()
    screen.run("input text $PIN")
    screen.run("input keyevent KEYCODE_ENTER")
    waitUntil("the page for the PIN has closed") { !screen.hasSystemField() }
}

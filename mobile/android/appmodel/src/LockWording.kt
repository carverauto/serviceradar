package com.serviceradar.mobile.appmodel

// The iOS app says the same.

val LockDelay?.title: String
    get() = when (this) {
        null -> "Off"
        LockDelay.AT_ONCE -> "Immediately"
        LockDelay.ONE_MINUTE -> "After 1 minute"
        LockDelay.FIVE_MINUTES -> "After 5 minutes"
        LockDelay.FIFTEEN_MINUTES -> "After 15 minutes"
    }

val LockQuestion.text: String
    get() = when (this) {
        LockQuestion.UNLOCK -> "Unlock ServiceRadar"
        LockQuestion.CHANGE -> "Change the app lock"
    }

val LockProblem.title: String
    get() = when (this) {
        LockProblem.NO_PASSCODE -> "No device passcode"
        LockProblem.NOT_SAVED -> "App lock not changed"
    }

val LockProblem.message: String
    get() = when (this) {
        LockProblem.NO_PASSCODE ->
            "This device has no passcode. Set one up in the settings of the device, then try again."

        LockProblem.NOT_SAVED -> "The setting could not be saved on this device. Try again."
    }

package com.serviceradar.mobile.appmodel.parity

import com.serviceradar.mobile.appmodel.Feature
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.putJsonArray

/** Prints the features this app was compiled with, for the feature list test. */
fun main() {
    val features =
        buildJsonObject {
            putJsonArray("features") { Feature.entries.forEach { add(it.id) } }
            putJsonArray("unreleased") { Feature.unreleased.forEach { add(it.id) } }
        }
    println(features)
}

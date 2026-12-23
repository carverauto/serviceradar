package com.serviceradar.mobile.cameras

import kotlin.random.Random

/** Always gives [next]. With the middle, every pause has its usual length. */
class FakeRandom(var next: Double = 0.5) : Random() {
    override fun nextBits(bitCount: Int): Int = error("only nextDouble is known")

    override fun nextDouble(): Double = next
}

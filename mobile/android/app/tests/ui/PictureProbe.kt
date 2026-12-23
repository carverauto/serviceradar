package com.serviceradar.mobile.uitests

import android.graphics.Bitmap
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import android.view.PixelCopy
import android.view.SurfaceView
import android.view.TextureView
import com.serviceradar.mobile.media.PictureTrial
import com.serviceradar.mobile.media.PictureTrial.SurfaceTime
import java.io.ByteArrayOutputStream
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import org.junit.Test

private const val WIDTH = 320
private const val HEIGHT = 180

/** Throwaway: which part of the way from the decoder to the screen loses the picture. */
class PictureProbe {
    private enum class Variant(val isSoftware: Boolean, val isTexture: Boolean, val time: SurfaceTime) {
        HARD_SURFACE(false, false, SurfaceTime.NATURAL),
        HARD_SURFACE_LATE(false, false, SurfaceTime.LATE),
        HARD_SURFACE_NEVER(false, false, SurfaceTime.NEVER_CHANGED),
        HARD_TEXTURE(false, true, SurfaceTime.NATURAL),
        HARD_TEXTURE_LATE(false, true, SurfaceTime.LATE),
        SOFT_SURFACE(true, false, SurfaceTime.NATURAL),
        SOFT_SURFACE_LATE(true, false, SurfaceTime.LATE),
    }

    private val phone = Phone()

    @Test
    fun all() = probe(Variant.entries)

    @Test
    fun natural() = probe(listOf(Variant.HARD_SURFACE, Variant.HARD_SURFACE_LATE))

    private fun probe(variants: List<Variant>) {
        phone.reset()
        phone.signInFromStart()
        phone.openTab("Cameras")
        phone.tap("SITE01 entrance")
        phone.tap("Recordings")
        phone.tap("Previous day")
        phone.scrollTo("Timeline")
        var isBack = true
        for (turn in 1..TURNS) for (variant in variants) {
            PictureTrial.isSoftware = variant.isSoftware
            PictureTrial.isTexture = variant.isTexture
            PictureTrial.surfaceTime = variant.time
            // Another day has another player and view.
            val day = phone.seePart("Day: ").label
            phone.tap(if (isBack) "Previous day" else "Next day")
            isBack = !isBack
            phone.waitUntil("another day") { phone.items().any { "Day: " in it && it != day } }
            phone.setProgress("Timeline", (31 * 60) / (24 * 60 * 60f))
            Log.i("Probe", "MARK $variant turn=$turn")
            waitForPlayer()
            SystemClock.sleep(PictureTrial.LATE_MS + 1000)
            report("$variant turn=$turn first", screenshot = true)
            phone.tap("Play")
            val pattern = (1..PLAYING_SAMPLES).joinToString(" ") {
                SystemClock.sleep(100)
                "${if (isOnScreen()) 'S' else '-'}${if (isGreen(copy().first)) 'C' else '-'}"
            }
            Log.i("Probe", "RESULT $variant turn=$turn playing $pattern")
            phone.tap("Pause")
            for (jump in 1..JUMPS) {
                phone.tap("Next recording")
                SystemClock.sleep(400)
                waitForPlayer()
                SystemClock.sleep(1000)
                report("$variant turn=$turn jump=$jump", screenshot = jump == 1)
            }
        }
    }

    private fun Phone.items() = screen.items().map { it.label }

    private fun waitForPlayer() = phone.waitUntil("the end of loading") { phone.find("Loading") == null }

    private fun report(what: String, screenshot: Boolean) {
        val isOnScreen = isOnScreen()
        val (picture, result) = copy()
        Log.i("Probe", "RESULT $what screen=${sign(isOnScreen)} copy=${sign(isGreen(picture))} status=$result")
        if (!screenshot && isOnScreen) return
        val name = what.lowercase().replace(Regex("[ =]"), "-")
        phone.screenshot(name)
        val png = ByteArrayOutputStream()
        Bitmap.createScaledBitmap(picture, WIDTH / 4, HEIGHT / 4, false).compress(Bitmap.CompressFormat.PNG, 0, png)
        Log.i("Probe", "COPY $name ${Base64.encodeToString(png.toByteArray(), Base64.NO_WRAP)}")
    }

    private fun sign(isGreen: Boolean) = if (isGreen) "good" else "BLACK"

    private fun isGreen(color: Int) = Color.green(color) > 140 && Color.red(color) < 60 && Color.blue(color) < 60

    private fun isWhite(color: Int) = Color.red(color) > 200 && Color.green(color) > 200 && Color.blue(color) > 200

    /** The box can cover the bar. */
    private fun isOnScreen(): Boolean = phone.find("Recording of SITE01 entrance")?.let { picture ->
        phone.screen.shows(picture.bounds) { isGreen(it) || isWhite(it) }
    } == true

    private fun isGreen(picture: Bitmap): Boolean =
        picture.getPixel(WIDTH / 2, HEIGHT / 2).let { isGreen(it) || isWhite(it) }

    /** What the surface itself holds, without the rest of the screen. */
    private fun copy(): Pair<Bitmap, Int> {
        val picture = Bitmap.createBitmap(WIDTH, HEIGHT, Bitmap.Config.ARGB_8888)
        val main = Handler(Looper.getMainLooper())
        val done = CompletableFuture<Int>()
        main.post {
            try {
                when (val view = PictureTrial.shown) {
                    is SurfaceView -> PixelCopy.request(view, picture, done::complete, main)
                    is TextureView -> done.complete(if (view.isAvailable) 0.also { view.getBitmap(picture) } else -1)
                    else -> done.complete(-2)
                }
            } catch (_: IllegalArgumentException) {
                // The surface is not there.
                done.complete(-3)
            }
        }
        return picture to done.get(10, TimeUnit.SECONDS)
    }

    private companion object {
        const val TURNS = 5
        const val JUMPS = 4
        const val PLAYING_SAMPLES = 12
    }
}

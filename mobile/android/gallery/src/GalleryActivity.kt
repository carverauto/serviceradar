package com.serviceradar.mobile.gallery

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.PrimaryScrollableTabRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Tab
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.unit.LayoutDirection
import com.serviceradar.mobile.ui.ServiceRadarTheme

/** Every shared part in every state, with invented data. The text extra "page" opens one page. */
class GalleryActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val first = GalleryPage.entries.firstOrNull { it.name.lowercase() == intent.getStringExtra("page") }
        setContent { ServiceRadarTheme { Gallery(first ?: GalleryPage.HOME) } }
    }
}

private enum class GalleryPage(val content: @Composable () -> Unit) {
    HOME({ HomePart() }),
    SITES({ SitesPart() }),
    CALM({ CalmPart() }),
    TYPES({ TypesPart() }),
    SMALL({ SmallPart(isOld = false) }),
    OLD({ SmallPart(isOld = true) }),
    ALERT({ AlertPart() }),
    LIMIT({ LimitPart() }),
    ALERTS({ AlertsPart() }),
    BARS({ BarsPart() }),
    BUTTONS({ ButtonsPart() }),
    RIGHT({ RightToLeft { HomePart() } }),
}

@Composable
private fun Gallery(first: GalleryPage) {
    var page by rememberSaveable { mutableStateOf(first) }
    Surface(Modifier.fillMaxSize()) {
        Column(Modifier.navigationBarsPadding()) {
            key(page) { Column(Modifier.weight(1f).verticalScroll(rememberScrollState())) { page.content() } }
            PrimaryScrollableTabRow(page.ordinal) {
                for (each in GalleryPage.entries) {
                    Tab(each == page, { page = each }, text = { Text(each.name.lowercase()) })
                }
            }
        }
    }
}

@Composable
private fun RightToLeft(content: @Composable () -> Unit) =
    CompositionLocalProvider(LocalLayoutDirection provides LayoutDirection.Rtl, content = content)

package ai.opencode.feature.system.widgets.home

import android.app.Activity
import android.appwidget.AppWidgetHostView
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.graphics.Color
import android.os.Bundle
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.compose
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

/**
 * Debug only: draws a home widget at exact sizes, without a launcher, so every size can be
 * screenshotted. `widget` names the class without its `Widget` suffix, `sizes` are dp, and
 * `fixture` (see [HomeWidgetFixtures]) replaces the saved widget data first. `-S` stops the app, so its own
 * session list doesn't replace the fixture:
 *
 *     adb shell am start -S -n ai.opencode.mobilecode.debug/ai.opencode.feature.system.widgets.home.HomeWidgetLabActivity \
 *         --es widget Sessions --es sizes 180x110,250x180,250x280 --es fixture busy
 *
 * With `--ez pin true` it asks the launcher to place the real widget instead.
 */
class HomeWidgetLabActivity : Activity() {
    private val scope = MainScope()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val name = intent.getStringExtra("widget") ?: return finish()
        HomeWidgetFixtures.named(intent.getStringExtra("fixture"))?.let { fixture -> HomeWidgetStore.update(this) { fixture } }
        val home = HomeWidgets::class.java.packageName
        if (intent.getBooleanExtra("pin", false)) {
            AppWidgetManager.getInstance(this).requestPinAppWidget(ComponentName(this, "$home.${name}WidgetReceiver"), null, null)
            return finish()
        }
        val widget = Class.forName("$home.${name}Widget").getDeclaredConstructor().newInstance() as GlanceAppWidget
        val sizes = intent.getStringExtra("sizes").orEmpty().split(",").mapNotNull { size ->
            val (width, height) = size.split("x").mapNotNull { it.trim().toIntOrNull() }.takeIf { it.size == 2 } ?: return@mapNotNull null
            width to height
        }
        val density = resources.displayMetrics.density
        val gap = (16 * density).toInt()
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(gap, gap * 3, gap, gap)
        }
        val night = resources.configuration.isNightModeActive
        setContentView(ScrollView(this).apply {
            setBackgroundColor(if (night) Color.rgb(38, 44, 56) else Color.rgb(196, 205, 220))
            addView(column)
        })
        scope.launch {
            for ((width, height) in sizes) {
                val views = widget.compose(this@HomeWidgetLabActivity, size = DpSize(width.dp, height.dp))
                column.addView(TextView(this@HomeWidgetLabActivity).apply {
                    text = "$width × $height"
                    setTextColor(if (night) Color.WHITE else Color.BLACK)
                })
                // Lists only fill inside a widget host view.
                val host = AppWidgetHostView(this@HomeWidgetLabActivity)
                val params = LinearLayout.LayoutParams((width * density).toInt(), (height * density).toInt())
                params.bottomMargin = gap
                column.addView(host, params)
                host.updateAppWidget(views)
            }
        }
    }

    override fun onDestroy() {
        scope.cancel()
        super.onDestroy()
    }
}

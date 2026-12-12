package ai.opencode.feature.system.widgets

import ai.opencode.core.ui.SFSymbol
import ai.opencode.feature.system.ControlDirectoryStore
import ai.opencode.feature.system.R
import ai.opencode.feature.system.intents.OpenCodeControlKind
import ai.opencode.feature.system.intents.SessionControlValue
import ai.opencode.feature.system.SessionDirectory
import ai.opencode.feature.system.intents.SystemActionActivity
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.drawable.Icon
import android.net.Uri
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import androidx.core.service.quicksettings.PendingIntentActivityWrapper
import androidx.core.service.quicksettings.TileServiceCompat

/**
 * IOS's Control Center, Lock Screen and Action button controls become Quick Settings tiles. Each
 * opens the app through [SystemActionActivity], which runs the control's intent (`ControlIntents`).
 * Start Call and Open Session are for Last Viewed Session, since tiles take no configuration. The
 * Live Activities half of the bundle is `liveactivity/LiveUpdateNotifications.kt`.
 */
object OpenCodeControls {
    fun reloadSessionControls(context: Context) {
        for (tile in listOf(StartCallTileService::class.java, OpenSessionTileService::class.java)) {
            runCatching { TileService.requestListeningState(context, ComponentName(context, tile)) }
        }
    }

    /** The controls' copy of the directory. */
    fun directory(context: Context): SessionDirectory =
        ControlDirectoryStore.file(context.filesDir).load() ?: SessionDirectory.loadOrEmpty(SessionDirectory.file(context.filesDir)).forControls

    /** A control's tap: its kind and choice only, so the tap never reads the directory. */
    fun intent(context: Context, kind: String, target: String?): Intent =
        Intent(context, SystemActionActivity::class.java)
            .setAction(SystemActionActivity.ACTION_SYSTEM)
            .putExtra(SystemActionActivity.EXTRA_CONTROL_KIND, kind)
            .putExtra(SystemActionActivity.EXTRA_CONTROL_TARGET, target)
            .setData(Uri.parse("opencode-control://$kind/${target ?: ""}"))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
}

// MARK: Quick Settings tiles

/** Shared tile behaviour: label from the controls' copy, tap through [SystemActionActivity]. */
abstract class OpenCodeTileService : TileService() {
    protected abstract val kind: String
    protected abstract val symbol: SFSymbol
    protected abstract fun label(value: SessionControlValue): String
    protected abstract fun subtitle(value: SessionControlValue): String?

    override fun onStartListening() {
        super.onStartListening()
        val tile = qsTile ?: return
        val value = SessionControlValue.of(null, OpenCodeControls.directory(this))
        tile.label = label(value)
        tile.subtitle = subtitle(value)
        tile.icon = Icon.createWithResource(this, symbol.drawable)
        tile.state = Tile.STATE_INACTIVE
        tile.updateTile()
    }

    override fun onClick() {
        super.onClick()
        val intent = OpenCodeControls.intent(this, kind, null)
        // A PendingIntent on Android 14+, the Intent itself on 13 (its only form there).
        val pending = PendingIntentActivityWrapper(this, kind.hashCode(), intent, PendingIntent.FLAG_UPDATE_CURRENT, false)
        TileServiceCompat.startActivityAndCollapse(this, pending)
    }
}

/** “Starts a voice call in a session you choose, or the one you viewed last.” */
class StartCallTileService : OpenCodeTileService() {
    override val kind = OpenCodeControlKind.START_CALL
    override val symbol = SFSymbol.Waveform
    override fun label(value: SessionControlValue) = getString(R.string.system_start_call)
    override fun subtitle(value: SessionControlValue): String? =
        OpenCodeControls.directory(this).current?.lastViewed?.title ?: value.title
}

/** “Opens a session you choose.” A tile names Last Viewed Session. */
class OpenSessionTileService : OpenCodeTileService() {
    override val kind = OpenCodeControlKind.OPEN_SESSION
    override val symbol = SFSymbol.BubbleLeft
    override fun label(value: SessionControlValue) = value.title
    override fun subtitle(value: SessionControlValue): String? = OpenCodeControls.directory(this).current?.lastViewed?.title
}

/** “Opens a new OpenCode session.” */
class NewSessionTileService : OpenCodeTileService() {
    override val kind = OpenCodeControlKind.NEW_SESSION
    override val symbol = SFSymbol.SquareAndPencil
    override fun label(value: SessionControlValue) = getString(R.string.system_new_session)
    override fun subtitle(value: SessionControlValue): String? = null
}

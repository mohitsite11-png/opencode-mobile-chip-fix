package ai.opencode.feature.settings

import ai.opencode.core.R as CoreR
import ai.opencode.core.store.StoreOf
import ai.opencode.core.store.collectState
import ai.opencode.core.store.scope
import ai.opencode.core.ui.OpenCodeContentUnavailable
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeRadius
import ai.opencode.core.ui.OpenCodeSearchField
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.ProviderIcon
import ai.opencode.core.ui.SFSymbol
import ai.opencode.feature.settings.serverdetails.methodTitle
import ai.opencode.server.friendlyName
import ai.opencode.server.model.OpenCodeAccount
import ai.opencode.server.model.OpenCodeIntegration
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.pullToRefresh
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp

private typealias ConnectionsStore = StoreOf<ConnectionsFeature.State?, ConnectionsFeature.Action>

@Composable
private fun rememberConnectionsStore(store: SettingsStore): ConnectionsStore = remember(store) {
    store.scope(
        state = { it.connections },
        action = { action: ConnectionsFeature.Action -> SettingsFeature.Action.Connections(action) },
    )
}

/** Settings › Connections: the providers this server has connected, and Add Provider. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ConnectionsSettingsView(store: SettingsStore) {
    val connections = rememberConnectionsStore(store)
    val stateOrNull by connections.collectState()
    LaunchedEffect(connections) { connections.send(ConnectionsFeature.Action.Task) }
    val send = connections::send

    val refresh = rememberPullToRefreshState()
    var pulled by remember { mutableStateOf(false) }
    val isLoading = stateOrNull?.isLoading == true
    LaunchedEffect(isLoading) { if (!isLoading) pulled = false }
    val isRefreshing = pulled && isLoading

    val connectedHeader = stringResource(R.string.settings_connections_connected_header)
    val savedFooter = stringResource(R.string.settings_connections_saved_footer, stateOrNull?.server?.friendlyName.orEmpty())

    Box(
        Modifier.pullToRefresh(
            isRefreshing = isRefreshing,
            state = refresh,
            enabled = stateOrNull != null,
            onRefresh = {
                pulled = true
                send(ConnectionsFeature.Action.RefreshPulled)
            },
        ),
    ) {
        SettingsPageScaffold(title = stringResource(R.string.settings_connections_title), store = store) {
            val state = stateOrNull ?: return@SettingsPageScaffold
            when {
                state.integrations != null -> {
                    settingsSection(key = "connected", header = connectedHeader) {
                        val connected = state.connectedIntegrations
                        if (connected.isEmpty()) {
                            SettingsRowFrame {
                                androidx.compose.material3.Text(
                                    stringResource(R.string.settings_connections_none),
                                    style = SettingsText.title,
                                    color = OpenCodeTheme.colors.secondaryText,
                                )
                            }
                        }
                        connected.forEachIndexed { index, integration ->
                            if (index > 0) SettingsDivider(inset = true)
                            ConnectedProviderRow(integration) { send(ConnectionsFeature.Action.ProviderTapped(integration.id)) }
                        }
                    }
                    settingsSection(key = "add", footer = footerText(savedFooter)) {
                        SettingsButtonRow(
                            stringResource(R.string.settings_connections_add_provider),
                            onClick = { store.send(SettingsFeature.Action.PagePushed(SettingsPage.AddProvider)) },
                            symbol = SFSymbol.Plus,
                        )
                    }
                }
                state.error != null -> item(key = "error") {
                    OpenCodeContentUnavailable(
                        symbol = SFSymbol.ExclamationmarkTriangle,
                        title = stringResource(R.string.settings_connections_load_failed_title),
                        modifier = Modifier.fillMaxWidth().padding(top = 48.dp),
                        description = state.error,
                        action = stringResource(CoreR.string.common_try_again),
                        onAction = { send(ConnectionsFeature.Action.RefreshPulled) },
                    )
                }
                else -> item(key = "loading") { LoadingRow() }
            }
        }
        PullToRefreshDefaults.Indicator(
            state = refresh,
            isRefreshing = isRefreshing,
            modifier = Modifier.align(Alignment.TopCenter).windowInsetsPadding(WindowInsets.statusBars).padding(top = 64.dp),
        )
    }
    stateOrNull?.let { ConnectProviderSheet(it, send) }
}

/** Settings › Connections › Add Provider: every provider the server can connect, with search. */
@Composable
fun AddProviderSettingsView(store: SettingsStore) {
    val connections = rememberConnectionsStore(store)
    val stateOrNull by connections.collectState()
    LaunchedEffect(connections) { connections.send(ConnectionsFeature.Action.Task) }
    val send = connections::send
    var query by rememberSaveable { mutableStateOf("") }

    val connectedHeader = stringResource(R.string.settings_connections_connected_header)
    val popularHeader = stringResource(R.string.settings_connections_popular_header)
    val allHeader = stringResource(R.string.settings_connections_all_header)

    SettingsPageScaffold(title = stringResource(R.string.settings_connections_add_provider), store = store) {
        val state = stateOrNull ?: return@SettingsPageScaffold
        val integrations = state.integrations
        if (integrations == null) {
            item(key = "loading") { LoadingRow() }
            return@SettingsPageScaffold
        }
        if (integrations.isEmpty()) {
            item(key = "empty") {
                OpenCodeContentUnavailable(SFSymbol.KeyFill, stringResource(R.string.settings_connections_no_providers), Modifier.fillMaxWidth().padding(top = 48.dp))
            }
            return@SettingsPageScaffold
        }
        item(key = "search") {
            OpenCodeSearchField(
                value = query,
                onValueChange = { query = it },
                placeholder = stringResource(R.string.settings_connections_search_placeholder),
                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
            )
        }
        val pick: (OpenCodeIntegration) -> Unit = { send(ConnectionsFeature.Action.ProviderTapped(it.id)) }
        if (query.isBlank()) {
            val connected = state.connectedIntegrations
            if (connected.isNotEmpty()) {
                providerSection("connected", connectedHeader, connected, pick)
            }
            val popular = state.popularIntegrations
            if (popular.isNotEmpty()) {
                providerSection("popular", popularHeader, popular, pick)
            }
            val others = state.otherIntegrations
            if (others.isNotEmpty()) {
                providerSection("all", allHeader, others, pick)
            }
            return@SettingsPageScaffold
        }
        val results = state.searchResults(query)
        if (results.isEmpty()) {
            item(key = "no-results") {
                OpenCodeContentUnavailable(SFSymbol.Magnifyingglass, stringResource(R.string.settings_connections_no_results), Modifier.fillMaxWidth().padding(top = 48.dp))
            }
        } else {
            providerSection("results", null, results, pick)
        }
    }
    stateOrNull?.let { ConnectProviderSheet(it, send) }
}

@Composable
private fun LoadingRow() {
    Box(Modifier.fillMaxWidth().heightIn(min = 240.dp), contentAlignment = Alignment.Center) {
        CircularProgressIndicator()
    }
}

/** A provider's mark, drawn bare and tinted like text, as the desktop app does. */
@Composable
internal fun ProviderMark(integration: OpenCodeIntegration) {
    ProviderIcon(integration.id, Modifier.size(24.dp), tint = OpenCodeTheme.colors.text)
}

/** The name an account goes by: its label, else "Default". */
@Composable
internal fun accountName(account: OpenCodeAccount): String = account.label.ifEmpty { stringResource(R.string.settings_connections_account_default) }

@Composable
private fun ConnectedProviderRow(integration: OpenCodeIntegration, onClick: () -> Unit) {
    val accounts = integration.accounts
    val active = accounts.firstOrNull() ?: return
    val details = mutableListOf<String>()
    if (active.label.isNotEmpty() && !active.label.equals(integration.name, ignoreCase = true)) details += active.label
    if (accounts.size > 1) details += pluralStringResource(R.plurals.settings_connections_count, accounts.size, accounts.size)
    SettingsRowFrame(onClick = onClick) {
        ProviderMark(integration)
        SettingsRowText(integration.name, details.joinToString(" · ").ifEmpty { null }, Modifier.weight(1f), summaryLines = 1)
        SettingsBadge(active.methodTitle)
        OpenCodeIcon(SFSymbol.ChevronRight, contentDescription = null, size = 16.dp, tint = OpenCodeTheme.colors.secondaryText)
    }
}

/**
 * A section whose rows are list items of their own, so a long list only builds the rows on screen.
 * Each row draws its own slice of the section card.
 */
private fun LazyListScope.providerSection(
    key: String,
    header: String?,
    integrations: List<OpenCodeIntegration>,
    pick: (OpenCodeIntegration) -> Unit,
) {
    if (header != null) {
        item(key = "$key-header", contentType = "provider-header") {
            Text(
                header,
                style = SettingsText.header,
                color = MaterialTheme.colorScheme.primary,
                modifier = Modifier.padding(start = 32.dp, end = 32.dp, top = 16.dp, bottom = 8.dp).semantics { heading() },
            )
        }
    }
    itemsIndexed(integrations, key = { _, integration -> "$key-${integration.id}" }, contentType = { _, _ -> "provider-row" }) { index, integration ->
        val isFirst = index == 0
        val isLast = index == integrations.lastIndex
        Column(
            Modifier
                .padding(start = 16.dp, end = 16.dp, top = if (isFirst && header == null) 8.dp else 0.dp, bottom = if (isLast) 8.dp else 0.dp)
                .cardSlice(isFirst, isLast),
        ) {
            if (!isFirst) SettingsDivider(inset = true)
            ProviderRow(integration, pick)
        }
    }
}

/** One row's slice of a section card: the card's fill and border, with the card's corners only on its first and last rows. */
@Composable
private fun Modifier.cardSlice(isFirst: Boolean, isLast: Boolean): Modifier {
    val fill = OpenCodeTheme.colors.groupedCard
    val border = OpenCodeTheme.colors.border
    val top = if (isFirst) OpenCodeRadius.card else 0.dp
    val bottom = if (isLast) OpenCodeRadius.card else 0.dp
    return clip(RoundedCornerShape(topStart = top, topEnd = top, bottomStart = bottom, bottomEnd = bottom))
        .background(fill)
        .drawWithContent {
            drawContent()
            // The whole card's outline, drawn past the edges this row shares with its neighbours, where the clip cuts it off.
            val stroke = 1.dp.toPx()
            val radius = OpenCodeRadius.card.toPx()
            val above = if (isFirst) 0f else radius * 2
            val below = if (isLast) 0f else radius * 2
            drawRoundRect(
                color = border,
                topLeft = Offset(stroke / 2, stroke / 2 - above),
                size = Size(size.width - stroke, size.height - stroke + above + below),
                cornerRadius = CornerRadius(radius),
                style = Stroke(stroke),
            )
        }
}

@Composable
private fun ProviderRow(integration: OpenCodeIntegration, pick: (OpenCodeIntegration) -> Unit) {
    SettingsRowFrame(onClick = { pick(integration) }) {
        ProviderMark(integration)
        SettingsRowText(integration.name, null, Modifier.weight(1f))
        val active = integration.accounts.firstOrNull()
        when {
            active != null -> {
                if (active.label.isNotEmpty() && !active.label.equals(integration.name, ignoreCase = true)) {
                    SettingsBadge(active.label, Modifier.widthIn(max = 120.dp))
                }
                OpenCodeIcon(
                    SFSymbol.CheckmarkCircleFill,
                    contentDescription = stringResource(R.string.settings_connections_status_connected),
                    size = 20.dp,
                    tint = SettingsTint.Green.color(),
                )
            }
            else -> {
                if (integration.id == "opencode") SettingsBadge(stringResource(R.string.settings_connections_recommended))
                OpenCodeIcon(SFSymbol.ChevronRight, contentDescription = null, size = 16.dp, tint = OpenCodeTheme.colors.secondaryText)
            }
        }
    }
}
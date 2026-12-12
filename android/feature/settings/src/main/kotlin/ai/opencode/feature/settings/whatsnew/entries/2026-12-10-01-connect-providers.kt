package ai.opencode.feature.settings.whatsnew.entries

import ai.opencode.core.strings.localized
import ai.opencode.core.ui.ThisDevice
import ai.opencode.feature.settings.R
import ai.opencode.feature.settings.whatsnew.WhatsNewEntry
import ai.opencode.feature.settings.whatsnew.WhatsNewEntry.Companion.feature
import ai.opencode.feature.settings.whatsnew.WhatsNewEntry.Destination
import ai.opencode.feature.settings.whatsnew.WhatsNewEntry.SettingsDestination
import ai.opencode.feature.settings.whatsnew.WhatsNewEntry.Tint
import ai.opencode.feature.settings.whatsnew.WhatsNewShipped

internal val WhatsNewShipped.connectProviders: WhatsNewEntry
    get() = feature(
        id = "connect-providers",
        day = "2026-12-10",
        title = localized(R.string.settings_whatsnew_entry_connect_providers_title),
        symbol = "key.fill",
        tint = Tint.orange,
        summary = localized(R.string.settings_whatsnew_entry_connect_providers_summary, ThisDevice.casualName),
        details = listOf(
            localized(R.string.settings_whatsnew_entry_connect_providers_detail_1),
            localized(R.string.settings_whatsnew_entry_connect_providers_detail_2),
            localized(R.string.settings_whatsnew_entry_connect_providers_detail_3),
        ),
        example = localized(R.string.settings_whatsnew_entry_connect_providers_example),
        tryIt = Destination.Open(SettingsDestination.Connections),
    )
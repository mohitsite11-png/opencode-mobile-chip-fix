package ai.opencode.feature.settings.whatsnew.entries

import ai.opencode.core.strings.localized
import ai.opencode.feature.settings.R
import ai.opencode.feature.settings.whatsnew.WhatsNewEntry
import ai.opencode.feature.settings.whatsnew.WhatsNewEntry.Companion.smaller
import ai.opencode.feature.settings.whatsnew.WhatsNewShipped

internal val WhatsNewShipped.resonanceOnboarding: WhatsNewEntry
    get() = smaller(
        id = "resonance-onboarding",
        day = "2026-12-01",
        title = localized(R.string.settings_whatsnew_entry_resonance_onboarding_title),
        symbol = "qrcode.viewfinder",
        summary = localized(R.string.settings_whatsnew_entry_resonance_onboarding_summary),
    )

# Archive

Retired experiments kept for reference outside the app targets. Nothing in `Archive/` is compiled or bundled by `Project.swift`.

## `Clanks/`

Author: Ryan Vogel, Oct 8, 2026 (`8037a4e5`, `1936f508`, `53243737`, `ec7d822e`).

Hidden 3D SDF toy robots ("Clanks") for pinned sessions, unlocked by five taps on the server card in Settings:

- `Clanks.swift`: `Clank` model, 11×7 CRT face pixel generator (`ClankFace`), SwiftUI `.colorEffect` views (`ClankAvatar`, `ClankEditor`, `ClankReveal`, `ClankRowAvatar`, `ClankSettingsView`), `ClankPortrait` cutout/centroid renderer, `ClankStore`, and `ClankPlaygroundFixtures`.
- `ClankShaders.metal`: Metal `.colorEffect` shaders (`clank`, `clankStage`) rendering rounded 3D robot geometry, enamel/chrome reflections, recessed CRT phosphor glow, and the spotlight reveal stage.
- `ClankNotification.swift`: `ClankShelf` and `ClankNotification`, which stored rendered Clank portraits in the App Group (`group.ai.opencode.mobilecode`) and decorated finished-session push notifications with the session's Clank as an `INSendMessageIntent` sender avatar.

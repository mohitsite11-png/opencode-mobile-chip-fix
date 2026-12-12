# ScrawlKit (vendored)

Scrawl's in-app recorder, copied from `~/code/open-source/scrawl` (github.com/kitlangton/scrawl), so Xcode Cloud can build it. It stays inert until a device is paired with an `opencode-ios://scrawl?url=…&token=…` setup link from `scrawl link --scheme opencode-ios`.

Source commit: `7ff7ca5` (OC-492 startup performance and OC-491 team endpoint hooks). To refresh, from this repository's root:

```sh
rm -rf Vendor/ScrawlKit/Sources Vendor/ScrawlKit/Tests Vendor/ScrawlKit/Package.swift
(cd ~/code/open-source/scrawl && git archive <commit> Package.swift Sources/ScrawlKit Tests/ScrawlKitTests) | tar -x -C Vendor/ScrawlKit
```

Then restore the two local additions (App Store privacy manifest, checked by `PrivacyManifestTests`):

```sh
git checkout HEAD -- Vendor/ScrawlKit/Sources/ScrawlKit/PrivacyInfo.xcprivacy
```

and keep `resources: [.copy("PrivacyInfo.xcprivacy")]` on the `ScrawlKit` target in `Package.swift`. Then update the commit above.

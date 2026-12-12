import ComposableArchitecture
import Foundation
import Photos
import Testing
@testable import OpenCode

/// PhotoKit stays untouched until the photo sheet asks for access (OC-354).
@Suite struct PhotoLibraryAccessTests {
  /// With a limited library iOS asks again, once per launch, the first time
  /// the composer's recent photos read PhotoKit ("Select More Photos… / Keep
  /// Current Selection"), before anything can be typed (TestFlight 735). The
  /// photo sheet offers its own Select More, so the automatic alert stays off.
  @Test func limitedLibraryNeverRaisesTheAutomaticReselectAlert() {
    #expect(Bundle.main.object(forInfoDictionaryKey: "PHPhotoLibraryPreventAutomaticLimitedAccessAlert") as? Bool == true)
  }

  /// Kit: the photo picker "opens behind" or "doesn't even open". Watching
  /// PhotoKit for changes before access was ever asked raises the system's
  /// access alert as the session screen appears; it must wait for the sheet
  /// to ask (`load`).
  @MainActor @Test func photoLibraryNeverTouchesPhotoKitBeforeTheSheetAsks() async {
    let currentAccess = LockIsolated<PhotoLibraryAccess>(.notDetermined)
    let requests = LockIsolated(0)
    let watches = LockIsolated(0)
    let fetches = LockIsolated(0)
    let stops = LockIsolated(0)

    await withDependencies {
      $0.photoLibrary = PhotoLibraryClient(
        access: { currentAccess.value },
        requestAccess: {
          requests.withValue { $0 += 1 }
          currentAccess.setValue(.full)
          return .full
        },
        recent: { _ in
          fetches.withValue { $0 += 1 }
          return [LibraryPhoto(id: "p1", created: Date(timeIntervalSince1970: 1_000), modified: nil)]
        },
        thumbnail: { _, _, _, _ in nil },
        stopCaching: { stops.withValue { $0 += 1 } },
        imageData: { _ in nil },
        changes: {
          watches.withValue { $0 += 1 }
          return AsyncStream { $0.finish() }
        },
        manageLimitedSelection: {}
      )
    } operation: {
      let library = PlusPhotoLibrary()
      // The screen appears: nothing that would raise the access alert.
      await library.prime()
      #expect(requests.value == 0)
      #expect(watches.value == 0, "Registering a PhotoKit change observer before access is asked raises the alert")
      #expect(fetches.value == 0)
      #expect(library.photos.isEmpty)

      // A memory warning (what its observer runs) and the screen going away.
      library.purgeCache()
      library.stop()
      await library.prime()
      #expect(stops.value == 0, "Stopping PhotoKit's caching before access is asked touches PhotoKit")
      #expect(requests.value == 0)
      #expect(watches.value == 0)

      // The sheet opens: it asks, then reads and watches.
      await library.load()
      #expect(requests.value == 1)
      #expect(watches.value == 1)
      #expect(library.photos.map(\.id) == ["p1"])

      // Once there's access, a memory warning stops the caching as before.
      library.purgeCache()
      #expect(stops.value == 1)
    }
  }

  /// A session screen reads nothing from PhotoKit until + is touched or its
  /// menu opens; then it reads the newest photos once, and the change
  /// observer (not every later touch) keeps them current. Leaving the screen
  /// starts over.
  @MainActor @Test func intentPrimesTheLibraryOncePerScreen() async {
    let reads = LockIsolated(0)
    let fetches = LockIsolated(0)
    let watches = LockIsolated(0)
    let client = PhotoLibraryClient(
      access: {
        reads.withValue { $0 += 1 }
        return .full
      },
      requestAccess: { .full },
      recent: { _ in
        fetches.withValue { $0 += 1 }
        return [LibraryPhoto(id: "p1", created: nil, modified: nil)]
      },
      thumbnail: { _, _, _, _ in nil },
      imageData: { _ in nil },
      changes: {
        watches.withValue { $0 += 1 }
        return AsyncStream { $0.finish() }
      },
      manageLimitedSelection: {}
    )
    let library = PlusPhotoLibrary()
    library.useClient(client)
    #expect(reads.value == 0 && fetches.value == 0 && watches.value == 0)

    // A touch on +, then the menu opening from it.
    library.primeOnIntent()
    library.primeOnIntent()
    for _ in 0..<1_000 where watches.value == 0 { await Task.yield() }
    #expect(fetches.value == 1)
    #expect(watches.value == 1)
    #expect(library.photos.map(\.id) == ["p1"])

    // Later touches: the observer already keeps the photos current.
    library.primeOnIntent()
    for _ in 0..<50 { await Task.yield() }
    #expect(reads.value == 1)
    #expect(fetches.value == 1)

    // The screen goes away; a new one primes again on its first touch.
    library.stop()
    library.primeOnIntent()
    for _ in 0..<1_000 where watches.value < 2 { await Task.yield() }
    #expect(fetches.value == 2)
    #expect(watches.value == 2)
    library.stop()
  }

  /// The live client makes no PhotoKit manager to be built, to read the
  /// status, or to stop (teardown, memory warnings): only a fetch or a
  /// thumbnail, once access is granted, makes one.
  @Test func livePhotoLibraryMakesNoManagerBeforeAFetch() {
    let made = LockIsolated(0)
    let client = PhotoLibraryClient.live(makeManager: {
      made.withValue { $0 += 1 }
      return PHCachingImageManager()
    })
    _ = client.access()
    client.stopCaching()
    client.stopCaching()
    #expect(made.value == 0)
  }

  @Test func lazyPhotoManagerIsMadeOnceOnFirstUse() {
    let made = LockIsolated(0)
    let lazy = LazyPhotoManager<NSObject> {
      made.withValue { $0 += 1 }
      return NSObject()
    }
    #expect(lazy.existing == nil)
    #expect(made.value == 0)
    let first = lazy.ensure()
    #expect(lazy.ensure() === first)
    #expect(lazy.existing === first)
    #expect(made.value == 1)
  }
}

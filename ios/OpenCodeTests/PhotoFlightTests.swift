import ComposableArchitecture
import CoreGraphics
import Foundation
import Photos
import Testing
import UIKit
@testable import OpenCode

/// A photo's flight from its tile into its thumbnail as the audit reads it,
/// stepped with the real spring at 60 Hz.
nonisolated private func flight(
  from start: CGRect = CGRect(x: 140, y: 600, width: 130, height: 130),
  to slot: CGRect = CGRect(x: 24, y: 420, width: 76, height: 76),
  bounce: Double = 0,
  lead: CGFloat = 1.45,
  retargets moves: [(at: Int, to: CGRect)] = [],
  lands: Bool = true
) -> [PhotoFlightSample] {
  let (omega, zeta) = SpringSolver.parameters(duration: 0.52, bounce: bounce)
  var x = SpringSolver(value: start.midX, duration: 1), y = SpringSolver(value: start.midY, duration: 1), side = SpringSolver(value: start.width, duration: 1)
  var target = slot
  var retargets = 0
  var samples = [PhotoFlightSample(flight: "p", phase: .start, time: 0, x: start.midX, y: start.midY, side: start.width, alpha: 1)]
  for frame in 1...90 {
    if let move = moves.first(where: { $0.at == frame }) {
      target = move.to
      retargets += 1
    }
    x.step(toward: target.midX, omega: omega, zeta: zeta, dt: 1.0 / 60)
    y.step(toward: target.midY, omega: omega * lead, zeta: zeta, dt: 1.0 / 60)
    side.step(toward: target.width, omega: omega, zeta: zeta, dt: 1.0 / 60)
    samples.append(PhotoFlightSample(
      flight: "p", phase: .fly, time: Double(frame) * 16.7, x: x.value, y: y.value, side: side.value, alpha: 1, retargets: retargets
    ))
  }
  if lands {
    samples.append(PhotoFlightSample(
      flight: "p", phase: .land, time: 91 * 16.7, x: target.midX, y: target.midY, side: target.width, alpha: 1,
      retargets: retargets, slot: [target.midX, target.midY, target.width, target.height]
    ))
  }
  return samples
}

nonisolated private func kinds(_ samples: [PhotoFlightSample]) -> [MotionFinding.Kind] {
  PhotoFlightAudit.findings(samples).map(\.kind)
}

@Suite struct PhotoFlightTests {
  @MainActor private func batch() -> (PhotoFlights, UUID) {
    let flights = PhotoFlights()
    let id = UUID()
    flights.source("photo", .init(frame: CGRect(x: 20, y: 500, width: 100, height: 100), radius: 0))
    flights.prepare([(photo: "photo", attachment: id)], in: CGRect(x: 0, y: 0, width: 400, height: 900))
    return (flights, id)
  }

  @MainActor @Test func membershipArrivesBeforeLayoutAndRemovalRetiresFlight() {
    let (flights, id) = batch()
    defer { flights.reset() }
    flights.attachmentsChanged([id])
    #expect(flights.flights.first?.arrived == true)
    // No slot report or display tick occurs before removal/send.
    flights.attachmentsChanged([])
    #expect(flights.flights.first?.state == .leaving)
    #expect(!flights.hidesAttachment(id))
  }

  @MainActor @Test func sendAfterImportCompletionRetiresFlightBeforeLayout() {
    let (flights, id) = batch()
    defer { flights.reset() }
    flights.attachmentsChanged([id])
    flights.importFinished()
    flights.attachmentsChanged([])
    #expect(flights.flights.first?.state == .leaving)
    #expect(!flights.hidesAttachment(id))
  }

  @MainActor @Test func failedImportRetiresUnresolvedFlight() {
    let (flights, id) = batch()
    defer { flights.reset() }
    flights.importFinished()
    #expect(flights.flights.first?.state == .leaving)
    #expect(!flights.hidesAttachment(id))
  }

  @MainActor @Test func supersedingBatchRetiresOnlyUnimportedFlights() {
    let (flights, first) = batch()
    defer { flights.reset() }
    let second = UUID(), third = UUID()
    let bounds = CGRect(x: 0, y: 0, width: 400, height: 900)
    flights.prepare([(photo: "photo", attachment: second)], in: bounds)
    #expect(flights.flights.first?.state == .leaving)
    #expect(!flights.hidesAttachment(first))
    flights.attachmentsChanged([second])
    flights.prepare([(photo: "photo", attachment: third)], in: bounds)
    #expect(flights.flights.first(where: { $0.id == second })?.state == .flying)
    #expect(flights.hidesAttachment(second))
    #expect(flights.hidesAttachment(third))
  }

  @MainActor @Test func resetClearsPresentationAndAllowsAnotherBatch() {
    let (flights, id) = batch()
    flights.attachmentsChanged([id]) // Also wakes the display link.
    flights.reset()
    #expect(flights.flights.isEmpty)
    #expect(flights.hiddenAttachments.isEmpty)
    #expect(flights.hiddenPhotos.isEmpty)
    #expect(!flights.isFlying)
    #expect(flights.restingComposer == nil)
    flights.reset() // Idempotent on scene-inactive followed by disappear.
    let next = UUID()
    flights.prepare([(photo: "photo", attachment: next)], in: CGRect(x: 0, y: 0, width: 400, height: 900))
    defer { flights.reset() }
    #expect(flights.flights.count == 1)
    #expect(flights.hidesAttachment(next))
  }

  @MainActor @Test func clearingRestingTargetPreservesFlightAndReopeningCancelsIt() {
    let (flights, _) = batch()
    defer { flights.reset() }
    let id = UUID(), rest = CGRect(x: 0, y: 300, width: 400, height: 150)
    flights.prepare([(photo: "photo", attachment: id)], in: CGRect(x: 0, y: 0, width: 400, height: 900), restingComposer: rest)
    #expect(flights.restingComposer == rest)
    flights.clearRestingComposer()
    #expect(flights.restingComposer == nil)
    #expect(flights.flights.last?.state == .flying)
    flights.cancelAll()
    #expect(flights.flights.allSatisfy { $0.state == .leaving })
    #expect(flights.hiddenAttachments.isEmpty)
  }

  @MainActor @Test func invisibleSourcesAreNotAdmitted() {
    let flights = PhotoFlights()
    defer { flights.reset() }
    let bounds = CGRect(x: 0, y: 0, width: 400, height: 900)
    flights.sheetViewport = CGRect(x: 0, y: 500, width: 400, height: 400)
    flights.source("above", .init(frame: CGRect(x: 0, y: 390, width: 100, height: 100), radius: 0, isSheet: true))
    flights.source("partial", .init(frame: CGRect(x: 0, y: 450, width: 100, height: 100), radius: 0, isSheet: true))
    flights.source("outside", .init(frame: CGRect(x: 410, y: 500, width: 100, height: 100), radius: 0))
    flights.source("gone", .init(frame: CGRect(x: 0, y: 500, width: 100, height: 100), radius: 0))
    flights.source("gone", nil)
    flights.prepare(["above", "partial", "outside", "gone"].map { (photo: $0, attachment: UUID()) }, in: bounds)
    #expect(flights.flights.isEmpty)
    #expect(flights.hiddenAttachments.isEmpty)
    #expect(!flights.isFlying)
    flights.source("visible", .init(frame: CGRect(x: 20, y: 520, width: 100, height: 100), radius: 0, isSheet: true))
    flights.prepare([(photo: "visible", attachment: UUID())], in: bounds)
    #expect(flights.flights.count == 1)
  }

  @MainActor @Test func clippedDestinationRetiresFlightInsteadOfHoldingOverlay() throws {
    let (flights, id) = batch()
    defer { flights.reset() }
    flights.composer(CGRect(x: 10, y: 350, width: 380, height: 200))
    flights.attachmentsChanged([id])
    let flight = try #require(flights.flights.first)
    let visible = CGRect(x: 20, y: 370, width: 76, height: 76)
    flights.slot(id, visible)
    #expect(flights.resolvedSlot(for: flight) == visible)
    flights.slot(id, CGRect(x: 360, y: 370, width: 76, height: 76))
    #expect(flights.resolvedSlot(for: flight) == nil)
    #expect(flight.state == .leaving)
    #expect(!flights.hidesAttachment(id))
  }

  @MainActor @Test func cameraEphemeralSourceRetiresOnCancelAndReset() {
    let flights = PhotoFlights()
    let id = UUID()
    let photoID = "camera-\(id.uuidString)"
    flights.source(photoID, .init(frame: CGRect(x: 20, y: 600, width: 100, height: 100), radius: 18, isEphemeral: true))
    flights.source("tile-1", .init(frame: CGRect(x: 130, y: 600, width: 100, height: 100), radius: 0))
    #expect(flights.source(photoID) != nil)
    flights.cancelAll()
    #expect(flights.source(photoID) == nil)
    #expect(flights.source("tile-1") != nil)

    let secondPhotoID = "camera-2"
    flights.source(secondPhotoID, .init(frame: CGRect(x: 20, y: 600, width: 100, height: 100), radius: 18, isEphemeral: true))
    flights.reset()
    #expect(flights.source(secondPhotoID) == nil)
    #expect(flights.source("tile-1") != nil)
  }

  @MainActor @Test func photoLibraryUpgradesOpportunisticThumbnailsRespectsScaleAndInvalidatesModifiedAssets() async {
    let modifiedDate1 = Date(timeIntervalSince1970: 1_000)
    let modifiedDate2 = Date(timeIntervalSince1970: 2_000)
    let currentModified = LockIsolated(modifiedDate1)
    let currentAccess = LockIsolated<PhotoLibraryAccess>(.full)
    let stopCachingCount = LockIsolated(0)
    let requestedScales = LockIsolated<[CGFloat]>([])

    let degradedImage = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).image { ctx in
      UIColor.gray.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
    }
    let highQuality2x = UIGraphicsImageRenderer(size: CGSize(width: 280, height: 280)).image { ctx in
      UIColor.blue.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 280, height: 280))
    }
    let highQuality3x = UIGraphicsImageRenderer(size: CGSize(width: 420, height: 420)).image { ctx in
      UIColor.green.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 420, height: 420))
    }

    await withDependencies {
      $0.photoLibrary = PhotoLibraryClient(
        access: { currentAccess.value },
        requestAccess: { currentAccess.value },
        recent: { _ in
          [LibraryPhoto(id: "p1", created: modifiedDate1, modified: currentModified.value)]
        },
        thumbnail: { _, _, scale, onDegraded in
          requestedScales.withValue { $0.append(scale) }
          onDegraded?(degradedImage)
          return scale >= 3 ? highQuality3x : highQuality2x
        },
        stopCaching: {
          stopCachingCount.withValue { $0 += 1 }
        },
        imageData: { _ in nil },
        changes: { AsyncStream { $0.finish() } },
        manageLimitedSelection: {}
      )
    } operation: {
      let library = PlusPhotoLibrary()
      await library.load()
      var sawDegraded = false
      let loaded2x = await library.thumbnail("p1", side: 140, scale: 2) { preview in
        if preview === degradedImage { sawDegraded = true }
      }
      #expect(sawDegraded)
      #expect(loaded2x === highQuality2x)
      #expect(library.cachedThumbnail("p1", side: 140, scale: 2) === highQuality2x)
      #expect(library.cachedThumbnail("p1", side: 140, scale: 3) == nil)

      let loaded3x = await library.thumbnail("p1", side: 140, scale: 3)
      #expect(loaded3x === highQuality3x)
      #expect(library.cachedThumbnail("p1", side: 140, scale: 3) === highQuality3x)

      // Modifying the asset invalidates cached thumbnails on reload.
      currentModified.setValue(modifiedDate2)
      await library.load()
      #expect(library.cachedThumbnail("p1", side: 140, scale: 2) == nil)
      #expect(library.cachedThumbnail("p1", side: 140, scale: 3) == nil)

      // Losing access or stopping tears down cached thumbnails and calls stopCaching.
      _ = await library.thumbnail("p1", side: 140, scale: 3)
      #expect(library.cachedThumbnail("p1", side: 140, scale: 3) === highQuality3x)
      currentAccess.setValue(.denied)
      await library.load()
      #expect(library.cachedThumbnail("p1", side: 140, scale: 3) == nil)
      #expect(stopCachingCount.value >= 1)

      library.stop()
      #expect(stopCachingCount.value >= 2)
    }
  }

  @Test func supersedingImportAndSynchronousMembershipKeepLastFlightAliveAndRetireOldBatchOnly() async {
    let flights = PhotoFlights()
    let importer = ComposerImageImporter()
    let bounds = CGRect(x: 0, y: 0, width: 430, height: 932)
    let id1 = UUID()
    let id2 = UUID()
    let id3 = UUID()
    let batch1 = UUID()
    let batch2 = UUID()
    flights.source("p1", .init(frame: CGRect(x: 20, y: 500, width: 120, height: 120), radius: 0))
    flights.source("p2", .init(frame: CGRect(x: 150, y: 500, width: 120, height: 120), radius: 0))
    flights.source("p3", .init(frame: CGRect(x: 280, y: 500, width: 120, height: 120), radius: 0))

    let gate1 = LockIsolated<CheckedContinuation<Data?, Never>?>(nil)
    var presentIDs: [UUID] = []

    flights.reserve([id1], batch: batch1)
    flights.prepare([(photo: "p1", attachment: id1)], batch: batch1, in: bounds)
    importer.start(
      [.loader({ await withCheckedContinuation { gate1.setValue($0) } }, attachmentID: id1)],
      onAttachment: { attachment in
        presentIDs.append(attachment.id)
        flights.attachmentsChanged(presentIDs)
      },
      onFailure: { failedID in
        if let failedID { flights.dropReservation(failedID) }
      },
      onCancel: {
        flights.importFinished(batch: batch1)
      },
      onCompletion: { _ in
        flights.attachmentsChanged(presentIDs)
        flights.importFinished(batch: batch1)
      }
    )

    for _ in 0..<20 where gate1.value == nil {
      await Task.yield()
    }

    // Supersede batch 1 with batch 2 (even if reserve/prepare happen before start() cancels batch 1).
    let sampleData = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { ctx in
      UIColor.systemBlue.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    }
    flights.reserve([id2, id3], batch: batch2)
    flights.prepare([(photo: "p2", attachment: id2), (photo: "p3", attachment: id3)], batch: batch2, in: bounds)

    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      importer.start(
        [
          .loader({ sampleData }, attachmentID: id2),
          .loader({ sampleData }, attachmentID: id3),
        ],
        process: { data, id in
          OpenCodeOutgoingAttachment(id: id, data: data, mime: "image/jpeg")
        },
        onAttachment: { attachment in
          presentIDs.append(attachment.id)
          flights.attachmentsChanged(presentIDs)
        },
        onFailure: { failedID in
          if let failedID { flights.dropReservation(failedID) }
        },
        onCancel: {
          flights.importFinished(batch: batch2)
        },
        onCompletion: { _ in
          flights.attachmentsChanged(presentIDs)
          flights.importFinished(batch: batch2)
          done.resume()
        }
      )
    }
    gate1.value?.resume(returning: sampleData)

    #expect(presentIDs == [id2, id3])
    #expect(flights.reservedAttachments.isEmpty)
    #expect(flights.flights.first(where: { $0.id == id1 })?.state == .leaving)
    // Both batch 2 flights (including the last one) remain flying and arrived, not retired as failed.
    let flight2 = flights.flights.first(where: { $0.id == id2 })
    let flight3 = flights.flights.first(where: { $0.id == id3 })
    #expect(flight2?.state == .flying)
    #expect(flight2?.arrived == true)
    #expect(flight3?.state == .flying)
    #expect(flight3?.arrived == true)
  }

  @Test func requestGateResumesExactlyOnceAcrossCancelAndLateCompletion() async {
    let cancelledIDs = LockIsolated<[Int32]>([])
    let gate = OneShotRequestGate<Int>()
    let result = await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
      #expect(gate.arm(continuation))
      gate.started { cancelledIDs.withValue { $0.append(42) } }
      gate.cancel()
      // Late completion after cancel must neither crash nor override nil.
      gate.finish(99)
    }
    #expect(result == nil)
    #expect(cancelledIDs.value == [42])

    // Cancelling before the request exists cancels it as soon as it does.
    let earlyCancelledIDs = LockIsolated<[Int32]>([])
    let earlyGate = OneShotRequestGate<Int>()
    let earlyResult = await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
      #expect(earlyGate.arm(continuation))
      earlyGate.cancel()
      earlyGate.started { earlyCancelledIDs.withValue { $0.append(77) } }
      earlyGate.finish(123)
    }
    #expect(earlyResult == nil)
    #expect(earlyCancelledIDs.value == [77])

    // A failed request returns nil.
    let errorGate = OneShotRequestGate<Int>()
    let errorResult = await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
      #expect(errorGate.arm(continuation))
      errorGate.started {}
      errorGate.finish(55, failed: true)
    }
    #expect(errorResult == nil)
  }

  @Test func degradedPreviewFollowedByNilIsNotCachedAndGenerationGuardsStopStaleWrites() async {
    let degradedImage = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { ctx in
      UIColor.systemOrange.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    }
    let finalImage = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { ctx in
      UIColor.systemTeal.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
    }
    let terminalResult = LockIsolated<UIImage?>(nil)
    let thumbContinuation = LockIsolated<CheckedContinuation<UIImage?, Never>?>(nil)

    await withDependencies {
      $0.photoLibrary = PhotoLibraryClient(
        access: { .full },
        requestAccess: { .full },
        recent: { _ in [LibraryPhoto(id: "p1", created: Date(timeIntervalSince1970: 1_000), modified: Date(timeIntervalSince1970: 2_000))] },
        thumbnail: { _, _, _, onDegraded in
          onDegraded?(degradedImage)
          if let gate = thumbContinuation.value {
            return await withCheckedContinuation { thumbContinuation.setValue($0); gate.resume(returning: nil) }
          }
          return terminalResult.value
        },
        stopCaching: {},
        imageData: { _ in nil },
        changes: { AsyncStream { $0.finish() } },
        manageLimitedSelection: {}
      )
    } operation: {
      let library = PlusPhotoLibrary()
      await library.load()

      // Degraded preview followed by terminal nil must not be cached as final.
      var sawDegraded = false
      let failedFinal = await library.thumbnail("p1", side: 140, scale: 2) { preview in
        if preview === degradedImage { sawDegraded = true }
      }
      #expect(sawDegraded)
      #expect(failedFinal == nil)
      #expect(library.cachedThumbnail("p1", side: 140, scale: 2) == nil)

      // Generation bump during in-flight thumbnail load prevents stale cache writes.
      var readyContinuation: CheckedContinuation<UIImage?, Never>?
      let waitForThumbStart = Task { @MainActor in
        await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
          thumbContinuation.setValue(cont)
        }
      }
      let inflightThumb = Task { @MainActor in
        await library.thumbnail("p1", side: 140, scale: 2)
      }
      _ = await waitForThumbStart.value
      readyContinuation = thumbContinuation.value
      thumbContinuation.setValue(nil)

      // Purge bumps generation before the in-flight thumbnail finishes.
      library.purgeCache()
      readyContinuation?.resume(returning: finalImage)
      let staleLoaded = await inflightThumb.value
      #expect(staleLoaded == nil)
      #expect(library.cachedThumbnail("p1", side: 140, scale: 2) == nil)
    }
  }

  @Test func photoCacheGateSerializesCommitAndStopUnderOneLock() {
    let events = LockIsolated<[String]>([])
    let gate = PhotoCacheGate<String>(
      stopAll: {
        events.withValue { $0.append("stop") }
      },
      startWarmup: { assets, scale in
        events.withValue { $0.append("start:\(assets.joined(separator: ","))@\(Int(scale))x") }
      }
    )

    // Token captured before MainActor suspension; stopCaching before commit rejects the stale fetch.
    let staleToken = gate.currentGeneration()
    gate.stopCaching()
    #expect(!gate.isCurrent(staleToken))
    #expect(!gate.commit(expectedGeneration: staleToken, assetsByID: ["p1": "asset-1"], warmupAssets: ["asset-1"], scale: 3))
    #expect(gate.cachedAsset("p1") == nil)
    #expect(events.value == ["stop"])

    // Current token commits atomically under the lock.
    let validToken = gate.currentGeneration()
    #expect(gate.commit(expectedGeneration: validToken, assetsByID: ["p1": "asset-1"], warmupAssets: ["asset-1"], scale: 3))
    #expect(gate.cachedAsset("p1") == "asset-1")
    #expect(events.value == ["stop", "stop", "start:asset-1@3x"])

    gate.stopCaching()
    #expect(gate.cachedAsset("p1") == nil)
    #expect(events.value == ["stop", "stop", "start:asset-1@3x", "stop"])
  }

  @Test func deniedAccessStartsWatchingAndReloadsWhenLaterAuthorizedAndCacheKeyIsObservable() async {
    let currentAccess = LockIsolated<PhotoLibraryAccess>(.denied)
    let modifiedDate1 = Date(timeIntervalSince1970: 1_000)
    let modifiedDate2 = Date(timeIntervalSince1970: 2_000)
    let currentModified = LockIsolated<Date>(modifiedDate1)
    let changeContinuation = LockIsolated<AsyncStream<Void>.Continuation?>(nil)

    await withDependencies {
      $0.photoLibrary = PhotoLibraryClient(
        access: { currentAccess.value },
        requestAccess: { currentAccess.value },
        recent: { _ in
          [LibraryPhoto(id: "p1", created: modifiedDate1, modified: currentModified.value)]
        },
        thumbnail: { _, _, _, _ in nil },
        stopCaching: {},
        imageData: { _ in nil },
        changes: {
          AsyncStream { continuation in
            changeContinuation.setValue(continuation)
          }
        },
        manageLimitedSelection: {}
      )
    } operation: {
      let library = PlusPhotoLibrary()
      await library.load()
      #expect(library.access == .denied)
      #expect(library.photos.isEmpty)
      #expect(changeContinuation.value != nil)

      // Later authorization change delivered over changes() reloads photos.
      currentAccess.setValue(.full)
      changeContinuation.value?.yield()
      for _ in 0..<40 where library.photos.isEmpty {
        await Task.yield()
      }
      #expect(library.access == .full)
      #expect(library.photos.map(\.id) == ["p1"])
      #expect(library.cacheKey(for: "p1", side: 64, scale: 2).modified == modifiedDate1)

      // Reading cacheKey(for:side:scale:) is tracked by @Observable so RecentPhotoPeekTile restarts on modification.
      let observedChange = LockIsolated(false)
      withObservationTracking {
        _ = library.cacheKey(for: "p1", side: 64, scale: 2)
      } onChange: {
        observedChange.setValue(true)
      }

      currentModified.setValue(modifiedDate2)
      await library.load()
      #expect(observedChange.value)
      #expect(library.cacheKey(for: "p1", side: 64, scale: 2).modified == modifiedDate2)
      library.stop()
    }
  }

  @Test func staleAuthorizedReloadDoesNotRepublishAfterAccessLossWhileWatcherSurvives() async {
    let currentAccess = LockIsolated<PhotoLibraryAccess>(.full)
    let recentGate = LockIsolated<CheckedContinuation<[LibraryPhoto], Never>?>(nil)
    let changeContinuation = LockIsolated<AsyncStream<Void>.Continuation?>(nil)
    let freshPhoto = LibraryPhoto(id: "fresh", created: Date(timeIntervalSince1970: 1_000), modified: Date(timeIntervalSince1970: 2_000))
    let stalePhoto = LibraryPhoto(id: "stale", created: Date(timeIntervalSince1970: 500), modified: Date(timeIntervalSince1970: 600))

    await withDependencies {
      $0.photoLibrary = PhotoLibraryClient(
        access: { currentAccess.value },
        requestAccess: { currentAccess.value },
        recent: { _ in
          if recentGate.value == nil, currentAccess.value == .full, changeContinuation.value == nil {
            return await withCheckedContinuation { recentGate.setValue($0) }
          }
          return [freshPhoto]
        },
        thumbnail: { _, _, _, _ in nil },
        stopCaching: {},
        imageData: { _ in nil },
        changes: {
          AsyncStream { continuation in
            changeContinuation.setValue(continuation)
          }
        },
        manageLimitedSelection: {}
      )
    } operation: {
      let library = PlusPhotoLibrary()
      let staleLoadTask = Task { @MainActor in
        await library.load()
      }
      for _ in 0..<40 where recentGate.value == nil {
        await Task.yield()
      }
      #expect(recentGate.value != nil)

      // Access is revoked while the first reload is still awaiting client.recent.
      currentAccess.setValue(.denied)
      await library.prime()
      #expect(library.access == .denied)
      #expect(library.photos.isEmpty)
      #expect(changeContinuation.value != nil)

      // Even if the older reload resumes (including if access had flipped back or stayed denied),
      // its invalidated contentGeneration/reloadGeneration prevents republishing stale photos.
      recentGate.value?.resume(returning: [stalePhoto])
      await staleLoadTask.value
      #expect(library.photos.isEmpty)

      // The watcher started during the denied prime() remains active and reloads when later authorized.
      currentAccess.setValue(.full)
      changeContinuation.value?.yield()
      for _ in 0..<40 where library.photos.isEmpty {
        await Task.yield()
      }
      #expect(library.access == .full)
      #expect(library.photos == [freshPhoto])
      library.stop()
    }
  }

  @Test func morphGeometryKeepingBottomGrowsHeightAsTopRises() {
    let geometry = ComposerMorphGeometry(
      source: CGRect(x: 14, y: 480, width: 402, height: 96),
      sourceRadius: 28,
      target: CGRect(x: 8, y: 480, width: 414, height: 468),
      topRadius: 30,
      bottomRadius: 46
    )
    let expanded = geometry.resting(at: 116, keepingBottom: true)
    #expect(expanded.target.minY == 116)
    #expect(expanded.target.maxY == 948)
    #expect(expanded.target.height == 832)
  }

  @Test func criticallyDampedSpringNeverOvershootsAndLandsOnItsTarget() {
    let (omega, zeta) = SpringSolver.parameters(duration: 0.52, bounce: 0)
    #expect(zeta == 1)
    var spring = SpringSolver(value: 0, duration: 1)
    var last: CGFloat = 0
    for _ in 0..<120 {
      spring.step(toward: 300, omega: omega, zeta: zeta, dt: 1.0 / 60)
      #expect(spring.value >= last)
      #expect(spring.value <= 300)
      last = spring.value
    }
    #expect(abs(spring.value - 300) < 0.01)
  }

  @Test func retargetingKeepsPositionAndVelocity() {
    let (omega, zeta) = SpringSolver.parameters(duration: 0.52, bounce: 0)
    var spring = SpringSolver(value: 0, duration: 1)
    for _ in 0..<10 { spring.step(toward: 300, omega: omega, zeta: zeta, dt: 1.0 / 60) }
    let before = spring
    var moved = spring
    moved.step(toward: 200, omega: omega, zeta: zeta, dt: 1e-6)
    #expect(abs(moved.value - before.value) < 0.01)
    #expect(abs(moved.velocity - before.velocity) < 0.5)
  }

  @Test func bouncySpringOvershoots() {
    let (omega, zeta) = SpringSolver.parameters(duration: 0.5, bounce: 0.4)
    var spring = SpringSolver(value: 0, duration: 1)
    var peak: CGFloat = 0
    for _ in 0..<120 {
      spring.step(toward: 100, omega: omega, zeta: zeta, dt: 1.0 / 60)
      peak = max(peak, spring.value)
    }
    #expect(peak > 105)
    #expect(abs(spring.value - 100) < 0.5)
  }

  @Test func aCleanFlightHasNoFindings() {
    let findings = PhotoFlightAudit.findings(flight())
    #expect(findings.isEmpty, "\(findings.map(\.description))")
  }

  @Test func aFlightThatStartsAwayFromItsTileIsAPopIn() {
    var samples = flight()
    samples[1].x += 40
    #expect(kinds(samples).contains(.popIn))
  }

  @Test func aFrameThatLeapsIsASnap() {
    var samples = flight()
    for index in 20..<samples.count where samples[index].phase == .fly { samples[index].y -= 40 }
    #expect(kinds(samples).contains(.snap))
  }

  @Test func aCappedSolverHitchReportsLostFramesWithoutInventingAcceleration() {
    var samples = flight()
    samples[8].frames = 14
    for index in 8..<samples.count { samples[index].time += 13 * 16.7 }
    #expect(kinds(samples).contains(.hitch))
    #expect(!kinds(samples).contains(.snap))
    // A real position discontinuity is still a snap, even across a hitch.
    for index in 8..<samples.count { samples[index].y -= 40 }
    #expect(kinds(samples).contains(.snap))
  }

  @Test func anOvershootIsAReversal() {
    #expect(kinds(flight(bounce: 0.35)).contains(.reversal))
  }

  @Test func turningBackForANewSlotIsARetargetNotAReversal() {
    let samples = flight(
      from: CGRect(x: 40, y: 600, width: 130, height: 130), to: CGRect(x: 300, y: 420, width: 76, height: 76),
      retargets: [(at: 12, to: CGRect(x: 24, y: 420, width: 76, height: 76))]
    )
    #expect(!kinds(samples).contains(.reversal))
  }

  /// Following the composer down under the sheet and back up with the
  /// keyboard is a dip a person sees, whatever moved the slot.
  @Test func dippingWithTheComposerIsAReversalEvenWhenTheSlotMoved() {
    let samples = flight(
      from: CGRect(x: 140, y: 500, width: 130, height: 130),
      retargets: [(at: 2, to: CGRect(x: 24, y: 700, width: 76, height: 76)), (at: 14, to: CGRect(x: 24, y: 420, width: 76, height: 76))]
    )
    #expect(kinds(samples).contains(.reversal))
  }

  @Test func vanishingWithoutLandingIsAPopOut() {
    #expect(kinds(flight(lands: false)).contains(.popOut))
  }

  @Test func softeningAwayIsNoPopOut() {
    var samples = flight(lands: false)
    for fade in 1...12 {
      var leaving = samples.last!
      leaving.phase = .leave
      leaving.time += 16.7
      leaving.alpha = max(0, 1 - Double(fade) / 12)
      samples.append(leaving)
    }
    #expect(!kinds(samples).contains(.popOut))
  }

  @Test func landingOffItsThumbnailIsAMiss() {
    var samples = flight()
    samples[samples.count - 1].slot = [70, 460, 76, 76]
    #expect(kinds(samples).contains(.landingMiss))
  }

  @Test func libraryPhotoDurationFormattingAndVideoMetadata() {
    #expect(LibraryPhoto.formatDuration(-4) == "0:00")
    #expect(LibraryPhoto.formatDuration(0) == "0:00")
    #expect(LibraryPhoto.formatDuration(0.4) == "0:00")
    #expect(LibraryPhoto.formatDuration(0.6) == "0:01")
    #expect(LibraryPhoto.formatDuration(8) == "0:08")
    #expect(LibraryPhoto.formatDuration(14.2) == "0:14")
    #expect(LibraryPhoto.formatDuration(31) == "0:31")
    #expect(LibraryPhoto.formatDuration(65) == "1:05")
    #expect(LibraryPhoto.formatDuration(599.4) == "9:59")
    #expect(LibraryPhoto.formatDuration(599.6) == "10:00")
    #expect(LibraryPhoto.formatDuration(3_600) == "1:00:00")
    #expect(LibraryPhoto.formatDuration(3_665) == "1:01:05")
    #expect(LibraryPhoto.formatDuration(.infinity) == "0:00")
    #expect(LibraryPhoto.formatDuration(.nan) == "0:00")

    let still = LibraryPhoto(id: "photo-1", created: Date(timeIntervalSince1970: 1_000))
    #expect(!still.isVideo)
    #expect(still.videoDuration == nil)
    #expect(still.formattedDuration == nil)

    let video = LibraryPhoto(id: "video-1", created: Date(timeIntervalSince1970: 2_000), videoDuration: 14)
    #expect(video.isVideo)
    #expect(video.videoDuration == 14)
    #expect(video.formattedDuration == "0:14")
  }

  @Test func plusPhotoLibraryExposesVideoAssetsAndLabFixtureIncludesVideosAndCameraCapture() async {
    let fixture = PhotoLibraryClient.labFixture(limited: false)
    let recent = await fixture.recent(10)
    #expect(recent.count == 10)
    #expect(!recent[0].isVideo)
    #expect(recent[1].isVideo)
    #expect(recent[1].formattedDuration == "0:14")
    #expect(!recent[2].isVideo)
    #expect(recent[4].isVideo)
    #expect(recent[4].formattedDuration == "0:08")
    #expect(recent[7].isVideo)
    #expect(recent[7].formattedDuration == "0:31")

    let videoData = await fixture.imageData("lab-photo-1")
    #expect(videoData != nil)
    #expect(UIImage(data: videoData!) != nil)

    let cameraCapture = PhotoLibraryClient.renderLabCameraCapture()
    #expect(cameraCapture != nil)
    #expect(UIImage(data: cameraCapture!) != nil)

    await withDependencies {
      $0.photoLibrary = fixture
    } operation: {
      let library = PlusPhotoLibrary()
      await library.load()
      #expect(library.photo("lab-photo-0")?.isVideo == false)
      #expect(library.photo("lab-photo-1")?.isVideo == true)
      #expect(library.photo("lab-photo-1")?.formattedDuration == "0:14")
      #expect(library.photo("lab-photo-4")?.formattedDuration == "0:08")
      library.stop()
    }
  }

  @Test func cameraPresentationCaptureSourceFrameUsesExpandedViewportOrTileFallback() {
    let camera = PlusCameraPresentation()
    let fallback = CGRect(x: 20, y: 800, width: 400, height: 56)
    #expect(camera.captureSourceFrame(fallback: fallback, inset: 20) == fallback)

    let tile = CGRect(x: 10, y: 520, width: 138, height: 138)
    camera.tile = tile
    camera.viewport = CGRect(x: 8, y: 500, width: 424, height: 448)
    #expect(camera.captureSourceFrame(fallback: fallback, inset: 20) == tile)

    camera.expanded = true
    let expandedSource = camera.captureSourceFrame(fallback: fallback, inset: 20)
    #expect(expandedSource == CGRect(x: 28, y: 532, width: 384, height: 384))
  }

  @Test func flightCloseBadgeScalesAndFadesDuringFlightAndReversesOnLeave() {
    let sourceRect = CGRect(x: 140, y: 520, width: 138, height: 138)
    let slotRect = CGRect(x: 26, y: 417, width: PhotoFlights.slotSide, height: PhotoFlights.slotSide)
    let flight = PhotoFlights.Flight(
      id: UUID(),
      photo: "lab-photo-0",
      source: .init(frame: sourceRect, radius: 0, isSheet: true),
      start: 0
    )

    let initial = flight.closeBadgeAppearance(start: 0.2, span: 0.55, initialScale: 0.45)
    #expect(initial.opacity == 0)
    #expect(abs(initial.scale - 0.45) < 0.001)

    flight.departed = true
    flight.target = slotRect
    let (omega, zeta) = SpringSolver.parameters(duration: 0.34, bounce: 0)
    var previousOpacity: CGFloat = 0
    var previousScale: CGFloat = 0.45
    var sawMidFlightAppearance = false

    for _ in 0..<45 {
      flight.x.step(toward: slotRect.midX, omega: omega, zeta: zeta, dt: 1.0 / 60)
      flight.y.step(toward: slotRect.midY, omega: omega * 1.45, zeta: zeta, dt: 1.0 / 60)
      flight.side.step(toward: slotRect.width, omega: omega, zeta: zeta, dt: 1.0 / 60)
      let current = flight.closeBadgeAppearance(start: 0.2, span: 0.55, initialScale: 0.45)
      #expect(current.opacity >= previousOpacity - 1e-5)
      #expect(current.scale >= previousScale - 1e-5)
      if current.opacity > 0.1, current.opacity < 0.9 {
        sawMidFlightAppearance = true
      }
      previousOpacity = current.opacity
      previousScale = current.scale
    }
    #expect(sawMidFlightAppearance)
    #expect(abs(previousOpacity - 1) < 0.001)
    #expect(abs(previousScale - 1) < 0.001)

    flight.x.value = slotRect.midX
    flight.y.value = slotRect.midY
    flight.side.value = slotRect.width
    flight.state = .landed
    let landed = flight.closeBadgeAppearance(start: 0.2, span: 0.55, initialScale: 0.45)
    #expect(landed.opacity == 1)
    #expect(landed.scale == 1)
    #expect(
      flight.closeBadgeCenter == CGPoint(
        x: slotRect.maxX - PhotoFlightLayout.closeBadgeInset,
        y: slotRect.minY + PhotoFlightLayout.closeBadgeInset
      )
    )

    flight.state = .leaving
    flight.fade.value = 0.5
    let leavingHalf = flight.closeBadgeAppearance(start: 0.2, span: 0.55, initialScale: 0.45)
    #expect(abs(leavingHalf.opacity - 0.5) < 0.001)
    #expect(abs(leavingHalf.scale - 0.725) < 0.001)

    flight.fade.value = 0
    let leavingGone = flight.closeBadgeAppearance(start: 0.2, span: 0.55, initialScale: 0.45)
    #expect(leavingGone.opacity == 0)
    #expect(abs(leavingGone.scale - 0.45) < 0.001)
  }

  @Test func takePicksHoldsClosingPickCountUntilResetOrNewPick() {
    let library = PlusPhotoLibrary()
    #expect(library.shownPickCount == 0)

    library.toggle("lab-photo-0")
    library.toggle("lab-photo-1")
    #expect(library.picks == ["lab-photo-0", "lab-photo-1"])
    // The foot shows the live picks while the sheet is open.
    #expect(library.shownPickCount == 2)

    let taken = library.takePicks()
    #expect(taken == ["lab-photo-0", "lab-photo-1"])
    #expect(library.picks.isEmpty)
    #expect(library.shownPickCount == 2)

    // closePhotoSheet clears picks immediately; shownPickCount stays latched
    // while the foot dissolves with the folding sheet.
    library.clearPicks()
    #expect(library.shownPickCount == 2)

    library.resetClosingPicks()
    #expect(library.shownPickCount == 0)

    library.toggle("lab-photo-2")
    _ = library.takePicks()
    #expect(library.shownPickCount == 1)
    library.toggle("lab-photo-0")
    // A new pick drops the latch: the foot shows the live picks again.
    #expect(library.shownPickCount == 1)
  }

  @Test func photoSheetDetentExpandAndCollapseStateTransitions() {
    var detent = PlusPhotoSheetDetent()
    detent.open(compactTop: 500, ceiling: 120)
    #expect(!detent.isExpanded)
    #expect(detent.top == 500)
    #expect(detent.drag == 0)

    // Small upward drag below threshold stays compact.
    _ = detent.dragChanged(-30)
    #expect(detent.drag == -30)
    let stayCompact = detent.settle(predicted: -36, velocity: -80, expandDrag: 56, expandVelocity: 260, collapseDrag: 64)
    #expect(stayCompact == .stay(expanded: false, top: 500, initialVelocity: 0))
    #expect(!detent.isExpanded)
    #expect(detent.top == 500)
    #expect(detent.drag == 0)

    // Upward drag past threshold expands to ceiling with velocity handoff.
    _ = detent.dragChanged(-120)
    #expect(detent.drag == -120)
    let expanded = detent.settle(predicted: -240, velocity: -520, expandDrag: 56, expandVelocity: 260, collapseDrag: 64)
    if case let .stay(isExpanded, top, initialVelocity) = expanded {
      #expect(isExpanded)
      #expect(top == 120)
      #expect(initialVelocity > 0)
    } else {
      Issue.record("Expected expanded stay settlement, got \(expanded)")
    }
    #expect(detent.isExpanded)
    #expect(detent.top == 120)
    #expect(detent.drag == 0)

    // Downward drag from expanded mode (including a long drag past compactTop)
    // collapses back to compact mode instead of closing the sheet.
    let pulledLong = detent.dragChanged(420)
    #expect(pulledLong > 380)
    #expect(pulledLong < 428)
    let collapsed = detent.settle(predicted: 520, velocity: 900, expandDrag: 56, expandVelocity: 260, collapseDrag: 64)
    if case let .stay(isExpanded, top, _) = collapsed {
      #expect(!isExpanded)
      #expect(top == 500)
    } else {
      Issue.record("Expected compact stay settlement from expanded drag-down, got \(collapsed)")
    }
    #expect(!detent.isExpanded)
    #expect(detent.top == 500)
    #expect(detent.drag == 0)

    // Downward drag from compact mode past close threshold dismisses the sheet.
    _ = detent.dragChanged(160)
    let closed = detent.settle(predicted: 220, velocity: 600, expandDrag: 56, expandVelocity: 260, collapseDrag: 64)
    #expect(closed == .close)
  }

  @Test func photoSheetExpandAndCollapsePerFrameTraceFollowsFingerWithoutJump() {
    let baseGeometry = ComposerMorphGeometry(
      source: CGRect(x: 14, y: 480, width: 402, height: 96),
      sourceRadius: 28,
      target: CGRect(x: 8, y: 500, width: 414, height: 448),
      topRadius: 30,
      bottomRadius: 46
    )
    let compactTop: CGFloat = 500
    let ceiling: CGFloat = 120
    let dt: CGFloat = 1.0 / 120.0
    let (omega, zeta) = SpringSolver.parameters(duration: 0.38, bounce: 0.08)

    func renderedHeight(restY: CGFloat, drag: CGFloat) -> CGFloat {
      let placed = baseGeometry.resting(at: restY, keepingBottom: true)
      let (rect, _, _) = placed.frame(progress: 1, bottom: 1, drag: 0)
      let (stretched, _) = ComposerMorphGeometry.stretched(rect: rect, pull: drag, stretchesUpward: true)
      return stretched.height
    }

    var detent = PlusPhotoSheetDetent()
    detent.open(compactTop: compactTop, ceiling: ceiling)
    let initialHeight = renderedHeight(restY: detent.top, drag: detent.drag)
    #expect(abs(initialHeight - 448) < 0.001)

    // 1. Expand drag at -1.25 pt per 120Hz frame across the full 380 pt travel
    // (plus rubber-band past ceiling), verifying 1:1 finger tracking and <= 1.5 pt step on every frame.
    var previousHeight = initialHeight
    let expandPerFrame: CGFloat = -1.25
    let expandVelocity = expandPerFrame / dt
    for frame in 1...312 {
      let translation = CGFloat(frame) * expandPerFrame
      let drag = detent.dragChanged(translation)
      let height = renderedHeight(restY: detent.top, drag: drag)
      if -translation <= (compactTop - ceiling) {
        let expectedHeight = initialHeight - translation
        #expect(abs(height - expectedHeight) < 0.001, "1:1 finger tracking on expand frame \(frame)")
      }
      #expect(abs(height - previousHeight) <= 1.5, "Expand drag step <= 1.5 pt on frame \(frame)")
      previousHeight = height
    }

    // Release and settle to expanded detent on the velocity-handoff spring:
    // verify zero jump at release and <= 1.5 pt per frame throughout settle.
    let preReleaseTop = detent.top
    let preReleaseDrag = detent.drag
    let expandSettlement = detent.settle(
      predicted: preReleaseDrag + expandVelocity * 0.15,
      velocity: expandVelocity,
      expandDrag: 56,
      expandVelocity: 260,
      collapseDrag: 64
    )
    guard case let .stay(expandedAfterUp, targetTopUp, v0Up) = expandSettlement, expandedAfterUp else {
      Issue.record("Expected expand settlement")
      return
    }
    var restSpringUp = SpringSolver(value: preReleaseTop, velocity: (targetTopUp - preReleaseTop) * v0Up, duration: 1)
    var dragSpringUp = SpringSolver(value: preReleaseDrag, velocity: (0 - preReleaseDrag) * v0Up, duration: 1)
    // Frame 0 of spring matches pre-release height with 0.0 pt jump.
    #expect(abs(renderedHeight(restY: restSpringUp.value, drag: dragSpringUp.value) - previousHeight) < 0.001)
    for frame in 1...180 {
      restSpringUp.step(toward: targetTopUp, omega: omega, zeta: zeta, dt: dt)
      dragSpringUp.step(toward: 0, omega: omega, zeta: zeta, dt: dt)
      let height = renderedHeight(restY: restSpringUp.value, drag: dragSpringUp.value)
      #expect(abs(height - previousHeight) <= 1.5, "Expand spring step <= 1.5 pt on frame \(frame): \(abs(height - previousHeight))")
      previousHeight = height
    }
    #expect(abs(previousHeight - 828) < 0.5)

    // 2. Collapse drag from expanded detent downward at +1.25 pt per 120Hz frame
    // across the full 380 pt travel (plus rubber-band), verifying 1:1 finger tracking
    // and <= 1.5 pt step across drag, release, and settle.
    previousHeight = renderedHeight(restY: detent.top, drag: detent.drag)
    let expandedHeight = previousHeight
    let collapsePerFrame: CGFloat = 1.25
    let collapseVelocity = collapsePerFrame / dt
    for frame in 1...312 {
      let translation = CGFloat(frame) * collapsePerFrame
      let drag = detent.dragChanged(translation)
      let height = renderedHeight(restY: detent.top, drag: drag)
      if translation <= (compactTop - ceiling) {
        let expectedHeight = expandedHeight - translation
        #expect(abs(height - expectedHeight) < 0.001, "1:1 finger tracking on collapse frame \(frame)")
      }
      #expect(abs(height - previousHeight) <= 1.5, "Collapse drag step <= 1.5 pt on frame \(frame)")
      previousHeight = height
    }

    let preCollapseTop = detent.top
    let preCollapseDrag = detent.drag
    let collapseSettlement = detent.settle(
      predicted: preCollapseDrag + collapseVelocity * 0.15,
      velocity: collapseVelocity,
      expandDrag: 56,
      expandVelocity: 260,
      collapseDrag: 64
    )
    guard case let .stay(expandedAfterDown, targetTopDown, v0Down) = collapseSettlement, !expandedAfterDown else {
      Issue.record("Expected collapse to compact settlement")
      return
    }
    var restSpringDown = SpringSolver(value: preCollapseTop, velocity: (targetTopDown - preCollapseTop) * v0Down, duration: 1)
    var dragSpringDown = SpringSolver(value: preCollapseDrag, velocity: (0 - preCollapseDrag) * v0Down, duration: 1)
    #expect(abs(renderedHeight(restY: restSpringDown.value, drag: dragSpringDown.value) - previousHeight) < 0.001)
    for frame in 1...180 {
      restSpringDown.step(toward: targetTopDown, omega: omega, zeta: zeta, dt: dt)
      dragSpringDown.step(toward: 0, omega: omega, zeta: zeta, dt: dt)
      let height = renderedHeight(restY: restSpringDown.value, drag: dragSpringDown.value)
      #expect(abs(height - previousHeight) <= 1.5, "Collapse spring step <= 1.5 pt on frame \(frame): \(abs(height - previousHeight))")
      previousHeight = height
    }
    #expect(abs(previousHeight - 448) < 0.5)
  }

  @MainActor @Test func zeroLengthSingleFrameDragResetsTapSuppressionAndSecondDragCancelsPendingReset() async {
    let suppression = PlusPhotoSheetTapSuppression()
    #expect(!suppression.isSuppressed)

    // 1. A drag that begins and ends within one frame (never firing onChange(of: isDraggingSheet))
    // schedules its reset from onEnded so tiles and the camera do not stay dead.
    suppression.beginDrag()
    #expect(suppression.isSuppressed)
    suppression.scheduleReset(after: .milliseconds(25))
    #expect(suppression.isSuppressed)
    try? await Task.sleep(for: .milliseconds(55))
    #expect(!suppression.isSuppressed)

    // 2. A second drag starting within the reset window cancels the first drag's pending task
    // so tap suppression never clears mid-drag.
    suppression.beginDrag()
    suppression.scheduleReset(after: .milliseconds(60))
    try? await Task.sleep(for: .milliseconds(25))
    #expect(suppression.isSuppressed)

    // Second drag starts at 25 ms (before the 60 ms reset fires).
    suppression.beginDrag()
    try? await Task.sleep(for: .milliseconds(55))
    // Past the first drag's 60 ms deadline, still mid-second-drag: must still be suppressed.
    #expect(suppression.isSuppressed)

    // Second drag ends and resets cleanly after its window.
    suppression.scheduleReset(after: .milliseconds(25))
    try? await Task.sleep(for: .milliseconds(55))
    #expect(!suppression.isSuppressed)
  }

  @Test func photoSheetOpenFromMenuPerFrameTraceKeepsPhotosRowContinuousWithoutVanishOrJump() {
    let menuRect = CGRect(x: 12, y: 467, width: 220, height: 148)
    let sheetRect = CGRect(x: 8, y: 500, width: 386, height: 366)
    let geometry = ComposerMorphGeometry(
      source: menuRect,
      sourceRadius: 28,
      target: sheetRect,
      topRadius: 30,
      bottomRadius: 46
    )

    // 1. Frame 0 (`.armed` right on the Photos tap): the glass and the outgoing
    // menu rows (including the Photos row) stay at full opacity on the menu's exact frame.
    let armedFade = ComposerMorphGeometry.glassFade(
      progress: 0,
      armed: true,
      continuousGlass: true,
      dismissesDown: false,
      reduceMotion: false
    )
    let armedOutgoingOpacity = ComposerMorphGeometry.outgoingOpacity(
      reveal: 0,
      shown: true,
      fade: armedFade
    )
    let (armedRect, _, _) = geometry.frame(progress: 0, bottom: 0, drag: 0)
    #expect(armedFade == 1)
    #expect(armedOutgoingOpacity == 1)
    #expect(armedRect == menuRect)

    // 2. Per-frame trace of the morph from the menu bubble into the photo sheet:
    // no step over 1.5 pt, continuous glass opacity = 1, and outgoing rows + grid
    // cross-dissolve continuously without ever vanishing to 0.
    let (omega, zeta) = SpringSolver.parameters(duration: 0.3, bounce: 0.08)
    let dt: CGFloat = 1.0 / 1_600.0
    var progressSpring = SpringSolver(value: 0, duration: 1)
    var previousRect = armedRect
    let steps = 1_100
    for step in 1...steps {
      progressSpring.step(toward: 1, omega: omega, zeta: zeta, dt: dt)
      let progress = progressSpring.value
      let reveal = min(1, CGFloat(step) / CGFloat(480))
      let (rect, _, _) = geometry.frame(progress: progress, bottom: progress, drag: 0)
      let fade = ComposerMorphGeometry.glassFade(
        progress: progress,
        armed: false,
        continuousGlass: true,
        dismissesDown: false,
        reduceMotion: false
      )
      let outgoingOpacity = ComposerMorphGeometry.outgoingOpacity(
        reveal: reveal,
        shown: true,
        fade: fade
      )
      let contentOpacity = Double(reveal)
      #expect(fade == 1)
      #expect(outgoingOpacity + contentOpacity >= 0.99, "Menu rows and grid never both vanish on step \(step)")
      #expect(abs(rect.minX - previousRect.minX) <= 1.5)
      #expect(abs(rect.minY - previousRect.minY) <= 1.5)
      #expect(abs(rect.maxY - previousRect.maxY) <= 1.5)
      previousRect = rect
    }
    #expect(abs(previousRect.minX - sheetRect.minX) < 0.01)
    #expect(abs(previousRect.minY - sheetRect.minY) < 0.01)
    #expect(abs(previousRect.width - sheetRect.width) < 0.01)
    #expect(abs(previousRect.height - sheetRect.height) < 0.01)
  }

  @Test func photoSheetDismissKeepsDragFrameThenShrinksIntoPlus() {
    let compactTarget = CGRect(x: 8, y: 500, width: 386, height: 366)
    let startDrag: CGFloat = 42
    // Keep drag on the same morph clock as progress. Resetting it or baking
    // only its top into the target loses the translated bottom at release.
    let (preFoldStretched, downward) = ComposerMorphGeometry.stretched(
      rect: compactTarget,
      pull: startDrag,
      stretchesUpward: true,
      translatesDownward: true
    )
    var detent = PlusPhotoSheetDetent()
    detent.open(compactTop: compactTarget.minY, ceiling: 120)
    _ = detent.dragChanged(startDrag)
    let dismissStartTarget = preFoldStretched.offsetBy(dx: 0, dy: downward)
    #expect(dismissStartTarget == compactTarget.offsetBy(dx: 0, dy: startDrag))

    let seed = CGRect(x: 24, y: 810, width: 34, height: 34)
    let dismissGeometry = ComposerMorphGeometry(
      source: seed,
      sourceRadius: 17,
      target: compactTarget,
      topRadius: 30,
      bottomRadius: 46
    )

    let (omega, zeta) = SpringSolver.parameters(duration: 0.28, bounce: 0)
    let dt: CGFloat = 1.0 / 1_200.0
    var progressSpring = SpringSolver(value: 1, duration: 1)
    var previousRect = dismissStartTarget
    var previousFade: Double = 1

    for frame in 1...600 {
      progressSpring.step(toward: 0, omega: omega, zeta: zeta, dt: dt)
      let p = progressSpring.value
      let (rect, _, _) = dismissGeometry.frame(progress: p, bottom: p, drag: startDrag * p)
      let fade = ComposerMorphGeometry.glassFade(
        progress: p,
        armed: false,
        continuousGlass: false,
        dismissesDown: true,
        reduceMotion: false
      )
      // Each edge goes directly toward the seed while the surface fades.
      #expect(rect.minY >= previousRect.minY - 1e-6, "Sheet moved up on frame \(frame): \(rect.minY) < \(previousRect.minY)")
      #expect(rect.maxY <= previousRect.maxY + 1e-6)
      #expect(rect.width <= previousRect.width + 1e-6)
      #expect(rect.height <= previousRect.height + 1e-6)
      #expect(fade <= previousFade + 1e-6)
      previousRect = rect
      previousFade = fade
    }
    #expect(abs(previousRect.minY - seed.minY) < 0.5)
    #expect(abs(previousRect.width - seed.width) < 0.5)
    #expect(previousFade < 0.01)
  }

  @Test func composerReturnFromBehindSheetPerFrameTraceRisesWithSpringWithoutPopOrJump() {
    let restY: CGFloat = 535

    // Per-frame trace of the composer rising from its lowered position behind
    // the sheet (`restY + composerSink`) back into place (`restY`) on the return spring.
    let (omega, zeta) = SpringSolver.parameters(duration: 0.28, bounce: 0)
    let dt: CGFloat = 1.0 / 240.0
    var ySpring = SpringSolver(value: restY + ComposerMorphGeometry.composerSink, duration: 1)
    var previousY = ySpring.value
    var previousOpacity: Double = 0

    for frame in 1...160 {
      ySpring.step(toward: restY, omega: omega, zeta: zeta, dt: dt)
      let currentY = ySpring.value
      let elapsed = Double(frame) * Double(dt)
      let opacity = min(1.0, elapsed / 0.18)
      // Rises monotonically upward (y decreases) with <= 1.5 pt step and immediate fade-in.
      #expect(currentY <= previousY + 1e-6, "Composer moved down during return on frame \(frame)")
      #expect(previousY - currentY <= 1.5, "Composer return step > 1.5 pt on frame \(frame): \(previousY - currentY)")
      #expect(opacity >= previousOpacity)
      if frame == 1 {
        #expect(opacity > 0, "Composer begins fading in on Frame 1 of its rise, never waiting for a delayed pop-in")
      }
      previousY = currentY
      previousOpacity = opacity
    }
    #expect(abs(previousY - restY) < 0.05)
    #expect(previousOpacity == 1)
  }

  @Test func unifiedSurfaceSeedToMenuToSheetPerFrameTraceHasZeroHandoffJumpAndPreservesScrollPosition() {
    let seedRect = CGRect(x: 24, y: 742, width: 36, height: 36)
    let menuRect = CGRect(x: 12, y: 534, width: 232, height: 244)
    let sheetRect = CGRect(x: 8, y: 500, width: 386, height: 366)

    // 1. Seed -> Menu on the single surface (`shown == false`, `menuProgress: 0 -> 1`):
    let (omegaMenu, zetaMenu) = SpringSolver.parameters(duration: 0.34, bounce: 0.12)
    let dt: CGFloat = 1.0 / 1_200.0
    var menuSpring = SpringSolver(value: 0, duration: 1)
    var prevMenuRect = seedRect
    for frame in 1...800 {
      menuSpring.step(toward: 1, omega: omegaMenu, zeta: zetaMenu, dt: dt)
      let (rect, _) = ComposerMorphGeometry.menuSource(
        progress: menuSpring.value,
        seed: seedRect,
        seedRadius: 18,
        menu: menuRect,
        menuRadius: 26,
        reduceMotion: false
      )
      #expect(abs(rect.minX - prevMenuRect.minX) <= 1.5, "Seed->menu minX step > 1.5 pt on frame \(frame)")
      #expect(abs(rect.minY - prevMenuRect.minY) <= 1.5, "Seed->menu minY step > 1.5 pt on frame \(frame)")
      prevMenuRect = rect
    }
    #expect(abs(prevMenuRect.minX - menuRect.minX) < 0.05)
    #expect(abs(prevMenuRect.minY - menuRect.minY) < 0.05)

    // 2. Handoff to Photos (`shown` becomes true, `progress == 0`): exact same rect and radius (0.0 pt jump).
    let (atMenuRest, atMenuRadius) = ComposerMorphGeometry.menuSource(
      progress: 1,
      seed: seedRect,
      seedRadius: 18,
      menu: menuRect,
      menuRadius: 26,
      reduceMotion: false
    )
    let sheetGeometry = ComposerMorphGeometry(
      source: atMenuRest,
      sourceRadius: atMenuRadius,
      target: sheetRect,
      topRadius: 30,
      bottomRadius: 46
    )
    let (sheetStartRect, sheetStartTopRadius, _) = sheetGeometry.frame(progress: 0, bottom: 0, drag: 0)
    #expect(sheetStartRect == menuRect)
    #expect(sheetStartTopRadius == 26)

    // 3. Saved scroll position survives close (`clearPicks` + `resetClosingPicks`) and resets on session reset.
    let library = PlusPhotoLibrary()
    library.savedScrollPhotoID = "lab-photo-9"
    library.clearPicks()
    library.resetClosingPicks()
    #expect(library.savedScrollPhotoID == "lab-photo-9")
    library.resetSavedScrollPosition()
    #expect(library.savedScrollPhotoID == nil)
  }

  @MainActor @Test func backThenTapRowWithinClosingHoldReopensOrActsImmediatelyWithoutWaitingForSettle() {
    let morph = ComposerMorph()
    morph.open()
    #expect(morph.isOpen)
    #expect(morph.isOpening)
    #expect(morph.isShown)

    // Tap Back (`backFromPhotoSheet`): morph enters `.closing` for 551 ms while
    // `menuShown` (`attachmentMenu == .menu`) remains true and `dismissesDown` is false.
    morph.fold(Motion.panelClose.animation(reduceMotion: false), reduceMotion: false)
    #expect(morph.phase == .closing)
    #expect(morph.isShown)
    #expect(!morph.isOpening)
    #expect(!morph.foldPending)

    let state = ComposerMorphGeometry.unifiedMenuState(
      menuShown: true,
      morph: morph,
      dismissesDown: false
    )
    #expect(state.closingToMenu)
    #expect(!state.usesDownwardDismiss)
    #expect(state.menuInteractive, "Menu rows must be interactive immediately after Back without waiting 551 ms")
    #expect(state.menuProgress == 1)
    #expect(state.entranceProgress == 1)

    // Tapping a row (such as Photos) within the 551 ms `.closing` window passes
    // `!morph.isOpening` and immediately reverses `.closing` into `.open`.
    var prepared = false
    var launched = false
    var opened = false
    morph.armThenOpen(
      Motion.panelOpen.animation(reduceMotion: false),
      prepare: { prepared = true },
      launch: { launched = true },
      opened: { opened = true }
    )
    #expect(prepared)
    #expect(launched)
    #expect(opened)
    #expect(morph.isOpen)
    #expect(morph.isOpening)
  }

  @MainActor @Test func backThenDismissWithinClosingHoldResetsSheetAndShrinksMenuWithoutPop() {
    let seedRect = CGRect(x: 24, y: 742, width: 34, height: 34)
    let menuRect = CGRect(x: 12, y: 534, width: 232, height: 244)
    let morph = ComposerMorph()
    morph.open()

    // 1. Back puts the morph into back-to-menu `.closing` (`morph.isShown == true`,
    // `dismissesDown == false`, `menuShown == true`).
    morph.fold(Motion.panelClose.animation(reduceMotion: false), reduceMotion: false)
    #expect(morph.phase == .closing)
    let duringBack = ComposerMorphGeometry.unifiedMenuState(
      menuShown: true,
      morph: morph,
      dismissesDown: false
    )
    #expect(duringBack.closingToMenu)
    #expect(duringBack.menuProgress == 1)

    // 2. Dismissing the menu during back-to-menu `.closing` (`closeAttachmentMenu`)
    // resets the sheet without animation first, then sets `menuShown = false`.
    morph.reset()
    #expect(!morph.isShown)
    let afterDismiss = ComposerMorphGeometry.unifiedMenuState(
      menuShown: false,
      morph: morph,
      dismissesDown: false
    )
    #expect(!afterDismiss.closingToMenu)
    #expect(!afterDismiss.menuInteractive)
    #expect(afterDismiss.menuProgress == 0, "menuProgress must transition 1 -> 0 so the menu shrinks into the + seed")
    #expect(afterDismiss.entranceProgress == 0)

    // Frame 0 of the menu shrink (`menuProgress == 1`, `shown == false`) starts at `menuRect`
    // and shrinks smoothly into `seedRect` with no pop.
    let (startRect, _) = ComposerMorphGeometry.menuSource(
      progress: 1,
      seed: seedRect,
      seedRadius: 17,
      menu: menuRect,
      menuRadius: 28,
      reduceMotion: false
    )
    let (endRect, _) = ComposerMorphGeometry.menuSource(
      progress: 0,
      seed: seedRect,
      seedRadius: 17,
      menu: menuRect,
      menuRadius: 28,
      reduceMotion: false
    )
    #expect(startRect == menuRect)
    #expect(endRect == seedRect)
  }

  @MainActor @Test func reopeningPlusDuringDownwardSheetDismissAnimatesMenuProgressFromZero() {
    let morph = ComposerMorph()
    morph.open()

    // 1. Dismissing the sheet (`closePhotoSheet`) sets `menuShown = false` and
    // `dismissesDown = true` while `morph` enters `.closing` (`morph.isShown == true`).
    morph.fold(Motion.panelClose.animation(reduceMotion: false), reduceMotion: false)
    #expect(morph.phase == .closing)
    #expect(morph.isShown)
    #expect(!morph.isOpening)

    let duringDismiss = ComposerMorphGeometry.unifiedMenuState(
      menuShown: false,
      morph: morph,
      dismissesDown: true
    )
    #expect(duringDismiss.usesDownwardDismiss)
    #expect(!duringDismiss.closingToMenu)
    #expect(!duringDismiss.menuInteractive)
    #expect(duringDismiss.menuProgress == 0, "Downward sheet dismiss must not hold menuProgress at 1")
    #expect(duringDismiss.entranceProgress == 0, "Downward sheet dismiss must not hold entranceProgress at 1")

    // 2. Reopening `+` (`toggleAttachmentMenu`) during the downward dismiss resets
    // the sheet and sets `menuShown = true`, driving `menuProgress` and `entranceProgress`
    // from 0 -> 1 so the open animation and row stagger run in full.
    morph.reset()
    let reopened = ComposerMorphGeometry.unifiedMenuState(
      menuShown: true,
      morph: morph,
      dismissesDown: false
    )
    #expect(duringDismiss.menuProgress == 0 && reopened.menuProgress == 1)
    #expect(duringDismiss.entranceProgress == 0 && reopened.entranceProgress == 1)
    #expect(reopened.menuInteractive)
  }

  @MainActor @Test func reduceMotionContinuousGlassStaysOpaqueOnOpenAndBackAndCameraGatesOnSheetIsOpen() {
    // Under Reduce Motion, continuous glass (opening Photos from the + menu or
    // returning to the + menu with Back) keeps glassFade at 1 across .armed,
    // .open, and .closing so the glass never pops to 0; downward dismiss still fades.
    for progress in [CGFloat(0), 0.25, 0.5, 1.0] {
      #expect(
        ComposerMorphGeometry.glassFade(
          progress: progress,
          menuProgress: 1,
          shown: true,
          armed: progress == 0,
          continuousGlass: true,
          dismissesDown: false,
          reduceMotion: true
        ) == 1
      )
      #expect(
        ComposerMorphGeometry.glassFade(
          progress: progress,
          menuProgress: 0,
          shown: true,
          armed: false,
          continuousGlass: true,
          dismissesDown: true,
          reduceMotion: true
        ) == Double(progress)
      )
    }

    // PlusCameraPresentation only activates while `sheet.isOpen` is true, never
    // during the 551 ms `.closing` window when `sheet.isShown` is still true.
    let camera = PlusCameraPresentation()
    let sheet = ComposerMorph()
    sheet.open()
    camera.expanded = true
    #expect(camera.shouldActivateCamera(sheetIsOpen: sheet.isOpen))

    sheet.fold(Motion.panelClose.animation(reduceMotion: false), reduceMotion: false)
    #expect(sheet.isShown)
    #expect(!sheet.isOpen)
    #expect(!camera.shouldActivateCamera(sheetIsOpen: sheet.isOpen))
  }
}

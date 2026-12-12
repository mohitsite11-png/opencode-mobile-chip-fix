import Foundation
import Testing
import UIKit
@testable import OpenCode

/// Reserved attachment slots: held until their import arrives, fails or is
/// cancelled, and a new row held for the frame it mounts.
extension PhotoFlightTests {
  @MainActor @Test func reservedAttachmentsKeepMeasuredSlotsUntilImportArrives() throws {
    let flights = PhotoFlights()
    defer { flights.reset() }
    let first = UUID(), second = UUID()
    flights.reserve([first, second])
    #expect(flights.reservedAttachments == [first, second])
    flights.composer(CGRect(x: 10, y: 350, width: 380, height: 200))
    let firstSlot = CGRect(x: 20, y: 370, width: 76, height: 76)
    let secondSlot = CGRect(x: 104, y: 370, width: 76, height: 76)
    flights.slot(first, firstSlot)
    flights.slot(second, secondSlot)
    flights.source("p1", .init(frame: CGRect(x: 20, y: 600, width: 100, height: 100), radius: 0))
    flights.source("p2", .init(frame: CGRect(x: 130, y: 600, width: 100, height: 100), radius: 0))
    flights.prepare([(photo: "p1", attachment: first), (photo: "p2", attachment: second)], in: CGRect(x: 0, y: 0, width: 400, height: 900))
    let f1 = try #require(flights.flights.first)
    #expect(flights.resolvedSlot(for: f1) == firstSlot)
    flights.attachmentsChanged([first])
    #expect(flights.reservedAttachments == [second])
    #expect(f1.arrived)
    flights.attachmentsChanged([first, second])
    #expect(flights.reservedAttachments.isEmpty)
  }

  @MainActor @Test func aReservedRowThatJustMountedOpensOnTheNextFrame() async throws {
    let flights = PhotoFlights()
    defer { flights.reset() }
    let id = UUID()
    flights.reserve([id], holdingRow: true)
    #expect(flights.holdsReservedRow)
    flights.revealHeldRow(.linear(duration: 0))
    #expect(flights.holdsReservedRow)
    for _ in 0..<50 where flights.holdsReservedRow {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!flights.holdsReservedRow)
    #expect(flights.reservedAttachments == [id])
    // A row already showing isn't held, and a reset lets a held one go.
    flights.reserve([UUID()])
    #expect(!flights.holdsReservedRow)
    flights.reserve([UUID()], holdingRow: true)
    flights.reset()
    #expect(!flights.holdsReservedRow)
  }

  @MainActor @Test func fastMissingAssetFailureReleasesReservationViaExplicitCallbacks() async throws {
    let flights = PhotoFlights()
    defer { flights.reset() }
    let importer = ComposerImageImporter()
    let missing = UUID()
    flights.reserve([missing])
    flights.source("p1", .init(frame: CGRect(x: 20, y: 600, width: 100, height: 100), radius: 0))
    flights.prepare([(photo: "p1", attachment: missing)], in: CGRect(x: 0, y: 0, width: 400, height: 900))
    let flight = try #require(flights.flights.first)

    var failedIDs: [UUID] = []
    var completed = false
    importer.start(
      [.loader({ nil }, attachmentID: missing)],
      onAttachment: { _ in Issue.record("Missing asset must not attach") },
      onFailure: { failedID in
        if let failedID {
          failedIDs.append(failedID)
          flights.dropReservation(failedID)
        }
      },
      onCancel: { flights.importFinished() },
      onCompletion: { _ in
        completed = true
        flights.importFinished()
      }
    )
    while importer.isLoading { await Task.yield() }

    #expect(failedIDs == [missing])
    #expect(completed)
    #expect(flights.reservedAttachments.isEmpty)
    #expect(flight.state == .leaving)
  }

  @MainActor @Test func cancelledImportReleasesReservedSlotsViaCancelCallback() async {
    let flights = PhotoFlights()
    defer { flights.reset() }
    let importer = ComposerImageImporter()
    let id = UUID()
    flights.reserve([id])
    let gate = AsyncStream<Void>.makeStream()

    importer.start(
      [.loader({
        for await _ in gate.stream { break }
        return Data([1])
      }, attachmentID: id)],
      onAttachment: { _ in },
      onCancel: { flights.importFinished() }
    )
    await Task.yield()
    #expect(flights.reservedAttachments == [id])
    importer.cancel()
    gate.continuation.finish()
    #expect(flights.reservedAttachments.isEmpty)
  }
}

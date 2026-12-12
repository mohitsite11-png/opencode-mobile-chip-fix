import Foundation
import SwiftUI
import Testing
import UIKit
@testable import OpenCode

/// The composer's file chip keeps 76 pt as its least height and grows with
/// Dynamic Type, so its name, upload progress and errors never clip at AX5.
@MainActor
struct ComposerFileChipTests {
  nonisolated static let statuses: [ComposerFileAttachment.Status] = [
    .uploading(sent: 60_000),
    .uploaded(path: "/srv/quarterly-report.pdf"),
    .failed("The upload stopped. Tap to try again."),
  ]

  @Test(arguments: statuses)
  func growsWithDynamicTypeInsteadOfClipping(status: ComposerFileAttachment.Status) {
    let regular = height(status, .large)
    let largest = height(status, .accessibility5)
    #expect(regular >= ComposerFileChip.height - 0.5, "At the default size the chip keeps its 76 pt (\(regular) pt)")
    #expect(largest > ComposerFileChip.height + 20, "At AX5 the chip grows to fit its text (\(largest) pt)")
  }

  private func height(_ status: ComposerFileAttachment.Status, _ size: DynamicTypeSize) -> CGFloat {
    let staged = ComposerStagedFile(
      id: UUID(),
      name: "quarterly-report.pdf",
      mime: "application/pdf",
      size: 120_000,
      url: URL(fileURLWithPath: "/tmp/quarterly-report.pdf")
    )
    let chip = ComposerFileChip(file: ComposerFileAttachment(staged, status: status), canRetry: true) {}
      .environment(\.dynamicTypeSize, size)
    let host = UIHostingController(rootView: chip)
    return host.sizeThatFits(in: CGSize(width: ComposerFileChip.width, height: .greatestFiniteMagnitude)).height
  }
}

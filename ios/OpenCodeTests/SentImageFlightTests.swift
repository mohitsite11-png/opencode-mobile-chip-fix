import Testing
import UIKit
@testable import OpenCode

/// Geometry/ownership guards: the list may scroll independently, reuse cells,
/// or cancel a send, but each image has one owner and meets its live slot.
@MainActor
struct SentImageFlightTests {
  @Test(arguments: [1, 2, 4])
  func imageOnlySendKeepsItsPathWhenTheCellScrolls(_ count: Int) throws {
    let rig = try Rig(count: count)
    defer { rig.close() }
    rig.transition.prepare(reduceMotion: false, attachments: rig.attachments)
    #expect(rig.transition.isPrepared, "An image-only send must prepare a flight")
    #expect(rig.transition.images.isSending)
    let sources = rig.snapshots
    #expect(sources.count == count)
    let origins = sources.map(\.frame)
    #expect(rig.transition.beginLanding(in: rig.cell, itemID: "message"))
    var previousY = origins.map(\.minY)
    // The follower has its own curve. Copies must travel upward continuously
    // and meet their actual slots even when the follower has not finished yet.
    for frame in 0...240 {
      let p = min(1, CGFloat(frame) / 120)
      rig.cell.frame.origin.y = 240 - 100 * (1 - pow(1 - p, 3))
      rig.transition.images.step("message", in: rig.cell, progress: p)
      #expect(rig.cell.contentView.alpha == 0)
      for index in 0..<count {
        #expect(sources[index].frame.minY <= previousY[index] + 0.01)
        previousY[index] = sources[index].frame.minY
        if frame == 240 {
          let marker = rig.cell.sendLandingMarker(itemID: SendLandingProbe.imageID("message", index: index))!
          #expect(sources[index].frame == marker.convert(marker.bounds, to: rig.window))
        }
      }
    }
    rig.transition.finishLanding(itemID: "message")
    #expect(rig.cell.contentView.alpha == 1)
    #expect(sources.allSatisfy { $0.superview == nil })
    #expect(!rig.transition.isPrepared)
    #expect(!rig.transition.images.isSending)
  }

  @Test func cancellationAndReducedMotionLeaveNoSnapshots() throws {
    let rig = try Rig(count: 2)
    defer { rig.close() }
    rig.transition.prepare(reduceMotion: true, attachments: rig.attachments)
    #expect(rig.transition.isPrepared)
    let reducedCopies = rig.snapshots
    #expect(rig.transition.beginLanding(in: rig.cell, itemID: "message"))
    rig.transition.stepLanding(itemID: "message", in: rig.cell, progress: 0.5)
    for (index, copy) in reducedCopies.enumerated() {
      let marker = try #require(rig.cell.sendLandingMarker(itemID: SendLandingProbe.imageID("message", index: index)))
      #expect(copy.frame == marker.convert(marker.bounds, to: rig.window))
      #expect(copy.alpha == 0.5)
    }
    rig.transition.cancel()
    rig.transition.prepare(reduceMotion: false, attachments: rig.attachments)
    rig.transition.dissolvePrepared(nil)
    #expect(rig.transition.isPrepared, "An absent stale token cannot dissolve an image-only send")
    let token = rig.transition.preparedSnapshot
    rig.transition.prepare(reduceMotion: false, attachments: rig.attachments)
    rig.transition.dissolvePrepared(token)
    #expect(rig.transition.isPrepared, "A stale scheduled send cannot dissolve its replacement")
    #expect(rig.transition.beginLanding(in: rig.cell, itemID: "message"))
    rig.transition.cancel()
    #expect(rig.cell.contentView.alpha == 1)
    #expect(rig.snapshots.isEmpty)
    #expect(!rig.transition.images.isSending)
  }

  @Test func liftedPhotosKeepTheirClipWithThem() throws {
    let rig = try Rig(count: 1)
    defer { rig.close() }
    rig.transition.prepare(reduceMotion: false, attachments: rig.attachments)
    let copy = try #require(rig.snapshots.first)
    #expect(rig.transition.beginLanding(in: rig.cell, itemID: "message"))
    func clip(lift: CGFloat) throws -> CGRect {
      rig.transition.images.step("message", in: rig.cell, progress: 1, lift: lift)
      return try #require((copy.layer.mask as? CAShapeLayer)?.path?.boundingBoxOfPath)
    }
    let level = try clip(lift: 0)
    let levelY = copy.frame.minY
    let lifted = try clip(lift: 30)
    // The photo aims 30 pt higher, and its mask goes with it: nothing cut off.
    #expect(abs((levelY - copy.frame.minY) - 30) < 0.01)
    #expect(abs(lifted.minY - level.minY) < 0.01)
    #expect(abs(lifted.height - level.height) < 0.01)
    rig.transition.finishLanding(itemID: "message")
  }

  @Test func endpointFollowsLateSlotResize() throws {
    let rig = try Rig(count: 1)
    defer { rig.close() }
    rig.transition.prepare(reduceMotion: false, attachments: rig.attachments)
    let copy = try #require(rig.snapshots.first)
    #expect(rig.transition.beginLanding(in: rig.cell, itemID: "message"))
    rig.transition.stepLanding(itemID: "message", in: rig.cell, progress: 0.5)
    let marker = try #require(rig.cell.sendLandingMarker(itemID: SendLandingProbe.imageID("message", index: 0)))
    marker.frame = CGRect(x: 80, y: 20, width: 200, height: 200)
    rig.cell.frame.origin.y = 180
    rig.transition.images.step("message", in: rig.cell, progress: 1)
    #expect(rig.transition.images.isLanded("message"))
    #expect(copy.frame == marker.convert(marker.bounds, to: rig.window))
    rig.transition.finishLanding(itemID: "message")
    #expect(rig.cell.contentView.alpha == 1)
    #expect(copy.superview == nil)
  }

  @Test func missingDestinationDropsPreparedCopies() throws {
    let rig = try Rig(count: 2)
    defer { rig.close() }
    rig.transition.prepare(reduceMotion: false, attachments: rig.attachments)
    #expect(!rig.transition.beginLanding(in: rig.cell, itemID: "not-this-message"))
    #expect(!rig.transition.isPrepared)
    #expect(rig.cell.contentView.alpha == 1)
    #expect(rig.snapshots.isEmpty)
  }

  @Test func photosShareBubbleProgressDuringKeyboardMovement() throws {
    let rig = try Rig(count: 2)
    defer { rig.close() }
    rig.transition.prepare(reduceMotion: false, attachments: rig.attachments)
    let copies = rig.snapshots
    let origins = copies.map(\.frame)
    #expect(rig.transition.beginLanding(in: rig.cell, itemID: "message"))
    for p in [CGFloat(0), 0.25, 0.5, 0.75, 1] {
      rig.cell.frame.origin.y = 240 + 100 * p
      rig.transition.stepLanding(itemID: "message", in: rig.cell, progress: p)
      for (index, copy) in copies.enumerated() {
        let marker = try #require(rig.cell.sendLandingMarker(itemID: SendLandingProbe.imageID("message", index: index)))
        let target = marker.convert(marker.bounds, to: rig.window)
        let normalized = (copy.frame.minY - origins[index].minY) / (target.minY - origins[index].minY)
        #expect(abs(normalized - p) < 0.0001, "No per-photo delay or second spring may separate a photo from the send clock")
      }
    }
    #expect(rig.transition.images.isLanded("message"))
  }

  private final class Rig {
    let window: UIWindow
    let oldKey: UIWindow?
    let controller = UIViewController()
    let transition = ComposerSendTransition()
    let cell = UICollectionViewCell(frame: CGRect(x: 10, y: 240, width: 370, height: 90))
    var attachments: [OpenCodeOutgoingAttachment] = []
    var originalSubviews: Set<ObjectIdentifier> = []
    var snapshots: [UIView] { window.subviews.filter { !originalSubviews.contains(ObjectIdentifier($0)) } }

    init(count: Int) throws {
      let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      oldKey = scene.windows.first(where: \.isKeyWindow)
      window = UIWindow(windowScene: scene)
      window.rootViewController = controller
      window.makeKeyAndVisible()
      controller.view.addSubview(cell)
      let surfaces = SendLandingMarker(frame: cell.bounds)
      surfaces.itemID = "message" + SendLandingProbe.surfacesSuffix
      cell.contentView.addSubview(surfaces)
      for index in 0..<count {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
          UIColor(hue: CGFloat(index) / 4, saturation: 0.8, brightness: 0.8, alpha: 1).setFill()
          context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        let attachment = OpenCodeOutgoingAttachment(data: try #require(image.pngData()), mime: "image/png")
        attachments.append(attachment)
        let source = UIView(frame: CGRect(x: 10 + index * 80, y: 500, width: 76, height: 76))
        controller.view.addSubview(source)
        transition.images.register(source, id: attachment.id)
        let marker = SendLandingMarker(frame: CGRect(x: 30 + index * 80, y: 0, width: 68, height: 68))
        marker.itemID = SendLandingProbe.imageID("message", index: index)
        marker.backgroundColor = .blue
        cell.contentView.addSubview(marker)
      }
      window.layoutIfNeeded()
      controller.view.layoutIfNeeded()
      originalSubviews = Set(window.subviews.map(ObjectIdentifier.init))
    }

    func close() {
      transition.cancel()
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
  }
}

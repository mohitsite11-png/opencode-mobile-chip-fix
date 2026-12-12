import AVFoundation
import SwiftUI
import UIKit

/// Where a zoomable image sits and how far it zooms, in a page's points.
/// The image lays out fitted at zoom scale 1, so 1 is fit.
nonisolated enum MediaZoomGeometry {
  /// However small the image, it zooms at least this far.
  static let smallestMaximumScale: CGFloat = 4
  /// A double tap on an image that nearly fills the page zooms this far.
  static let doubleTapScale: CGFloat = 2.5

  /// The image fitted inside the page, whole.
  static func fittedSize(_ image: CGSize, in bounds: CGSize) -> CGSize {
    guard image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
    let scale = min(bounds.width / image.width, bounds.height / image.height)
    return CGSize(width: image.width * scale, height: image.height * scale)
  }

  /// Insets that centre content smaller than the page along that axis.
  static func centeringInsets(content: CGSize, bounds: CGSize) -> UIEdgeInsets {
    let horizontal = max((bounds.width - content.width) / 2, 0)
    let vertical = max((bounds.height - content.height) / 2, 0)
    return UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
  }

  /// Far enough to see the image's pixels at twice their size on screen.
  static func maximumScale(pixelSize: CGSize, fitted: CGSize, displayScale: CGFloat) -> CGFloat {
    guard fitted.width > 0, displayScale > 0 else { return smallestMaximumScale }
    let native = pixelSize.width / (fitted.width * displayScale)
    return max(smallestMaximumScale, native * 2)
  }

  /// Like Photos: an image with bars around it zooms to fill the page;
  /// one that already nearly fills it zooms in further.
  static func doubleTapScale(fitted: CGSize, bounds: CGSize, maximum: CGFloat) -> CGFloat {
    guard fitted.width > 0, fitted.height > 0 else { return 1 }
    let fill = max(bounds.width / fitted.width, bounds.height / fitted.height)
    return min(max(fill, doubleTapScale), maximum)
  }

  /// The part of the fitted image to zoom into: the page's shape at
  /// `scale`, centred on `point` but kept inside the image, and centred on
  /// the image along any axis where the image is the smaller.
  static func zoomRect(centeredAt point: CGPoint, scale: CGFloat, bounds: CGSize, content: CGSize) -> CGRect {
    let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
    func origin(_ point: CGFloat, _ length: CGFloat, _ content: CGFloat) -> CGFloat {
      length >= content ? (content - length) / 2 : min(max(point - length / 2, 0), content - length)
    }
    return CGRect(
      origin: CGPoint(x: origin(point.x, size.width, content.width), y: origin(point.y, size.height, content.height)),
      size: size
    )
  }

  /// The content offset that puts `point` (in zoomed content) in the middle
  /// of the page, kept within the content's edges.
  static func contentOffset(centering point: CGPoint, bounds: CGSize, content: CGSize, insets: UIEdgeInsets) -> CGPoint {
    func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { min(max(value, low), max(low, high)) }
    return CGPoint(
      x: clamp(point.x - bounds.width / 2, -insets.left, content.width - bounds.width + insets.right),
      y: clamp(point.y - bounds.height / 2, -insets.top, content.height - bounds.height + insets.bottom)
    )
  }

  /// A zoomed image at its left or right edge lets a drag further that way
  /// turn the page instead of pulling at the edge, as Photos does.
  static func handsOffToPager(offset: CGPoint, content: CGSize, bounds: CGSize, insets: UIEdgeInsets, translation: CGPoint) -> Bool {
    guard abs(translation.x) > abs(translation.y) else { return false }
    if translation.x > 0 { return offset.x <= -insets.left + 0.5 }
    return offset.x >= content.width - bounds.width + insets.right - 0.5
  }
}

/// One image fitted to its page, reporting where so the viewer's flight
/// lands on it. It zooms in a `UIScrollView`, so pinching (about the
/// fingers, past either limit with resistance), panning (with momentum,
/// bouncing back flush with the edges), and double tapping all behave like
/// Photos. At fit, drags belong to the pager and the dismissal.
struct ZoomableImagePage: View {
  let image: UIImage
  let label: String
  let isSelected: Bool
  /// The flight above draws it for now.
  var isHidden = false
  var onSingleTap: () -> Void = {}
  var onZoomChange: (Bool) -> Void = { _ in }
  /// Where the image sits in the viewer's coordinates: fitted, or where a
  /// zoom has it, so a flight home starts from what's on screen.
  var onFrame: (CGRect) -> Void = { _ in }
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  var body: some View {
    MediaZoomView(
      image: image,
      label: label,
      isSelected: isSelected,
      isHidden: isHidden,
      reducesMotion: reducedMotion,
      onSingleTap: onSingleTap,
      onZoomChange: onZoomChange,
      onFrame: onFrame
    )
    .ignoresSafeArea()
  }
}

private struct MediaZoomView: UIViewRepresentable {
  let image: UIImage
  let label: String
  let isSelected: Bool
  let isHidden: Bool
  let reducesMotion: Bool
  let onSingleTap: () -> Void
  let onZoomChange: (Bool) -> Void
  let onFrame: (CGRect) -> Void

  func makeUIView(context: Context) -> MediaZoomScrollView {
    MediaZoomScrollView()
  }

  func updateUIView(_ view: MediaZoomScrollView, context: Context) {
    view.isSelected = isSelected
    view.onSingleTap = onSingleTap
    view.onZoomChange = onZoomChange
    view.onFrame = onFrame
    view.reducesMotion = reducesMotion
    view.image = image
    view.imageView.accessibilityLabel = label
    view.imageView.alpha = isHidden ? 0 : 1
    if !isSelected { view.resetZoom() }
    view.reportFrame()
  }
}

final class MediaZoomScrollView: UIScrollView, UIScrollViewDelegate {
  let imageView = UIImageView()
  var isSelected = false
  var onSingleTap: () -> Void = {}
  var onZoomChange: (Bool) -> Void = { _ in }
  var onFrame: (CGRect) -> Void = { _ in }
  var reducesMotion = false
  var image: UIImage? {
    didSet {
      guard image !== oldValue else { return }
      imageView.image = image
      laidOutSize = .zero
      reportedFrame = .null
      setNeedsLayout()
    }
  }

  /// The page size the image was last fitted to.
  private var laidOutSize = CGSize.zero
  private var reportedFrame = CGRect.null
  private var isZoomedIn = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    delegate = self
    showsHorizontalScrollIndicator = false
    showsVerticalScrollIndicator = false
    contentInsetAdjustmentBehavior = .never
    scrollsToTop = false
    decelerationRate = .normal
    imageView.contentMode = .scaleAspectFit
    // Smooth when a large image is shown small.
    imageView.layer.minificationFilter = .trilinear
    imageView.isAccessibilityElement = true
    imageView.accessibilityTraits = .image
    addSubview(imageView)
    let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
    doubleTap.numberOfTapsRequired = 2
    addGestureRecognizer(doubleTap)
    let singleTap = UITapGestureRecognizer(target: self, action: #selector(singleTapped))
    singleTap.numberOfTapsRequired = 1
    singleTap.require(toFail: doubleTap)
    addGestureRecognizer(singleTap)
    accessibilityIdentifier = "media-zoom-page"
    updateAccessibility()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private var isZoomed: Bool { zoomScale > minimumZoomScale + 0.01 }

  override func layoutSubviews() {
    super.layoutSubviews()
    if bounds.size != laidOutSize { fit() }
  }

  /// Fits the image to the page, keeping a zoom's scale and the point in the
  /// middle of the screen across a size change, like a rotation.
  private func fit() {
    let size = bounds.size
    guard let image, size.width > 0, size.height > 0 else { return }
    let keep: (scale: CGFloat, center: CGPoint)? = isZoomed && contentSize.width > 0 && contentSize.height > 0
      ? (zoomScale, CGPoint(
        x: (contentOffset.x + laidOutSize.width / 2) / contentSize.width,
        y: (contentOffset.y + laidOutSize.height / 2) / contentSize.height
      ))
      : nil
    laidOutSize = size
    zoomScale = 1
    let fitted = MediaZoomGeometry.fittedSize(image.size, in: size)
    imageView.frame = CGRect(origin: .zero, size: fitted)
    contentSize = fitted
    minimumZoomScale = 1
    maximumZoomScale = MediaZoomGeometry.maximumScale(
      pixelSize: CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale),
      fitted: fitted,
      displayScale: traitCollection.displayScale
    )
    if let keep { zoomScale = min(keep.scale, maximumZoomScale) }
    centerContent()
    if let keep {
      contentOffset = MediaZoomGeometry.contentOffset(
        centering: CGPoint(x: keep.center.x * contentSize.width, y: keep.center.y * contentSize.height),
        bounds: size,
        content: contentSize,
        insets: contentInset
      )
    } else {
      contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
    }
    reportZoom()
  }

  private func centerContent() {
    let insets = MediaZoomGeometry.centeringInsets(content: contentSize, bounds: bounds.size)
    if contentInset != insets { contentInset = insets }
  }

  private func reportZoom() {
    let zoomed = isZoomed
    if zoomed != isZoomedIn {
      isZoomedIn = zoomed
      updateAccessibility()
      onZoomChange(zoomed)
    }
    reportFrame()
  }

  /// Reports the image view's frame within the full-screen page bounds,
  /// whether fitted or zoomed, so flights start and land without safe-area offset.
  func reportFrame() {
    guard laidOutSize.width > 0, laidOutSize.height > 0 else { return }
    let frame = CGRect(
      x: imageView.frame.minX - contentOffset.x,
      y: imageView.frame.minY - contentOffset.y,
      width: imageView.frame.width,
      height: imageView.frame.height
    )
    guard frame != reportedFrame else { return }
    reportedFrame = frame
    onFrame(frame)
  }

  func resetZoom() {
    guard zoomScale != minimumZoomScale else { return }
    setZoomScale(minimumZoomScale, animated: false)
  }

  // MARK: Zooming

  @objc private func singleTapped() {
    onSingleTap()
  }

  @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
    if isZoomed { zoomOut() } else { zoomIn(at: tap.location(in: imageView)) }
  }

  /// Zooms in about `point`, in the fitted image's coordinates.
  private func zoomIn(at point: CGPoint) {
    let fitted = imageView.bounds.size
    let scale = MediaZoomGeometry.doubleTapScale(fitted: fitted, bounds: bounds.size, maximum: maximumZoomScale)
    let rect = MediaZoomGeometry.zoomRect(centeredAt: point, scale: scale, bounds: bounds.size, content: fitted)
    animate { self.zoom(to: rect, animated: $0) }
  }

  private func zoomOut() {
    animate { self.setZoomScale(self.minimumZoomScale, animated: $0) }
  }

  /// The scroll view's own zoom animation, which a touch interrupts; under
  /// Reduce Motion a cross-fade instead.
  private func animate(_ change: @escaping (_ animated: Bool) -> Void) {
    guard reducesMotion else { return change(true) }
    UIView.transition(
      with: self,
      duration: Motion.reduced.curve().duration,
      options: [.transitionCrossDissolve, .curveEaseInOut, .allowUserInteraction]
    ) { change(false) }
  }

  private func updateAccessibility() {
    imageView.accessibilityValue = isZoomedIn ? "Zoomed in" : nil
    imageView.accessibilityCustomActions = isZoomedIn
      ? [UIAccessibilityCustomAction(name: "Zoom Out") { [weak self] _ in
        self?.zoomOut()
        return true
      }]
      : [UIAccessibilityCustomAction(name: "Zoom In") { [weak self] _ in
        guard let self else { return false }
        let bounds = imageView.bounds
        zoomIn(at: CGPoint(x: bounds.midX, y: bounds.midY))
        return true
      }]
  }

  // MARK: Gestures

  override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
    if gesture === panGestureRecognizer {
      // At fit, a drag turns the page or dismisses.
      guard isZoomed else { return false }
      if MediaZoomGeometry.handsOffToPager(
        offset: contentOffset,
        content: contentSize,
        bounds: bounds.size,
        insets: contentInset,
        translation: panGestureRecognizer.translation(in: self)
      ) { return false }
    }
    return super.gestureRecognizerShouldBegin(gesture)
  }

  // MARK: UIScrollViewDelegate

  func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

  func scrollViewDidZoom(_ scrollView: UIScrollView) {
    centerContent()
    reportZoom()
  }

  func scrollViewDidScroll(_ scrollView: UIScrollView) {
    reportFrame()
  }
}

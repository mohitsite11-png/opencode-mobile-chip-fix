import SwiftUI
import UIKit

// MARK: - Immutable Snapshot Value Types (No Store in Cells)

nonisolated struct OnePickerRowItem: Equatable, Sendable {
  var sectionID: String
  var idPrefix: String
  var model: OpenCodeModel
  var shortName: String
  var providerTitle: String
  var providerSubtitle: String?
  var isCurrent: Bool
  var isFavorite: Bool
  var inFavoritesSection: Bool
  var isAdjustable: Bool
  var shownLevel: String?
  var levelLabel: String
  var hasParsedSearchLevel: Bool
  var showsArc: Bool = false
  var rowHeight: CGFloat
  var levelAlpha: CGFloat

  var diffID: String { "\(sectionID)::\(model.id)" }

  var accessibilityValue: String {
    var parts = [providerTitle]
    if isAdjustable { parts.append(levelLabel) }
    if isFavorite { parts.append("Favorite") }
    return parts.joined(separator: ", ")
  }
}

nonisolated struct OnePickerSectionSnapshot: Equatable, Sendable {
  var id: String
  var title: String
  var rows: [OnePickerRowItem]
}

nonisolated struct OnePickerScrollEdges: Equatable, Sendable {
  var topOverflow = false
  var bottomOverflow = false
}

// MARK: - UIKit Compositional Collection View

/// High-framerate UIKit collection view backing One Picker's model list:
/// - Compositional plain list with zero separators and clear background
/// - Native trailing & leading Swipe-to-Favorite (`allowsFullSwipe = true`)
/// - Direct long-press on any row to toggle Favorite (with `.selection` haptic)
/// - Sticky section headers aligned on the 22 pt spine
/// - Synchronous `UIScrollViewDelegate` pull-down-from-top sheet dismissal
struct OnePickerListView: UIViewRepresentable, Equatable {
  var sections: [OnePickerSectionSnapshot]
  var openGeneration: Int
  var isSearching: Bool = false
  var scrollDisabled: Bool
  var bottomFooterRow: OnePickerFooterSnapshot?
  /// Stable across redraws and refreshed by the panel's body, so the list calls
  /// the latest callbacks even when `.equatable()` skips `updateUIView`.
  let actions: OnePickerListActions

  nonisolated struct OnePickerFooterSnapshot: Hashable, Sendable {
    var hiddenCount: Int
    var showsAll: Bool
  }

  /// Compares the data only, so `.equatable()` skips `updateUIView` on the
  /// morph's frames; callbacks go through `actions`, which is always current.
  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.actions === rhs.actions
      && lhs.openGeneration == rhs.openGeneration
      && lhs.isSearching == rhs.isSearching
      && lhs.scrollDisabled == rhs.scrollDisabled
      && lhs.bottomFooterRow == rhs.bottomFooterRow
      && lhs.sections == rhs.sections
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(parent: self)
  }

  func makeUIView(context: Context) -> OnePickerCollectionView {
    let coordinator = context.coordinator
    var config = UICollectionLayoutListConfiguration(appearance: .plain)
    config.showsSeparators = false
    config.backgroundColor = .clear
    config.headerMode = .supplementary
    config.headerTopPadding = 0
    config.trailingSwipeActionsConfigurationProvider = { [weak coordinator] indexPath in
      coordinator?.swipeConfiguration(at: indexPath)
    }
    config.leadingSwipeActionsConfigurationProvider = { [weak coordinator] indexPath in
      coordinator?.swipeConfiguration(at: indexPath)
    }

    let layout = UICollectionViewCompositionalLayout { [weak coordinator] sectionIndex, layoutEnv in
      var sectionConfig = config
      let hasHeader = coordinator?.sectionHasHeader(at: sectionIndex) ?? false
      sectionConfig.headerMode = hasHeader ? .supplementary : .none
      let listSection = NSCollectionLayoutSection.list(using: sectionConfig, layoutEnvironment: layoutEnv)
      listSection.contentInsets = NSDirectionalEdgeInsets(top: hasHeader ? 2 : 6, leading: 0, bottom: 8, trailing: 0)
      if hasHeader {
        let headerSize = NSCollectionLayoutSize(
          widthDimension: .fractionalWidth(1.0),
          heightDimension: .estimated(28)
        )
        let header = NSCollectionLayoutBoundarySupplementaryItem(
          layoutSize: headerSize,
          elementKind: UICollectionView.elementKindSectionHeader,
          alignment: .top
        )
        header.pinToVisibleBounds = false
        listSection.boundarySupplementaryItems = [header]
      }
      return listSection
    }

    let cv = OnePickerCollectionView(frame: .zero, collectionViewLayout: layout)
    cv.backgroundColor = .clear
    cv.showsVerticalScrollIndicator = false
    cv.showsHorizontalScrollIndicator = false
    cv.alwaysBounceVertical = true
    cv.delaysContentTouches = false
    cv.canCancelContentTouches = true
    cv.keyboardDismissMode = .none
    cv.delegate = coordinator
    cv.onLayoutBoundsChanged = { [weak coordinator, weak cv] in
      guard let coordinator, let cv else { return }
      coordinator.checkEdgesAfterLayout(for: cv)
    }
    coordinator.configureDataSource(for: cv)
    coordinator.apply(sections: sections, footer: bottomFooterRow, openGeneration: openGeneration, animated: false)
    return cv
  }

  func updateUIView(_ cv: OnePickerCollectionView, context: Context) {
    #if DEBUG
    OnePickerPerfProbe.count(&OnePickerPerfProbe.listUpdates)
    #endif
    let coordinator = context.coordinator
    coordinator.parent = self
    cv.isScrollEnabled = !scrollDisabled
    coordinator.apply(sections: sections, footer: bottomFooterRow, openGeneration: openGeneration, animated: true)
  }

  // MARK: - Coordinator

  @MainActor
  final class Coordinator: NSObject, UICollectionViewDelegate {
    nonisolated enum SectionID: Hashable, Sendable {
      case models(String)
      case footer
    }

    nonisolated enum ItemID: Hashable, Sendable {
      case model(String)
      case showAll(OnePickerFooterSnapshot)
    }

    var parent: OnePickerListView
    private weak var collectionView: OnePickerCollectionView?
    private var dataSource: UICollectionViewDiffableDataSource<SectionID, ItemID>?
    private var currentSections: [OnePickerSectionSnapshot] = []
    private var itemsByDiffID: [String: OnePickerRowItem] = [:]
    private var currentFooter: OnePickerFooterSnapshot?
    private var lastOpenGeneration: Int = -1
    private var lastIsSearching = false
    private var lastEdges = OnePickerScrollEdges()

    private var pullStartedAtTop = false
    private var pullActive = false
    private var pullStartScreenY: CGFloat = 0
    private var pullAnchorScreenY: CGFloat = 0

    init(parent: OnePickerListView) {
      self.parent = parent
    }

    func sectionHasHeader(at index: Int) -> Bool {
      guard currentSections.indices.contains(index) else { return false }
      return !currentSections[index].title.isEmpty
    }

    func configureDataSource(for cv: OnePickerCollectionView) {
      self.collectionView = cv
      cv.panGestureRecognizer.addTarget(self, action: #selector(scrollPanChanged(_:)))

      let rowReg = UICollectionView.CellRegistration<OnePickerRowCell, String> { [weak self] cell, _, diffID in
        guard let self, let item = self.itemsByDiffID[diffID] else { return }
        cell.configure(
          with: item,
          onPickRow: { [weak self] in
            guard let self, let latest = self.itemsByDiffID[diffID] else { return }
            self.parent.actions.onPickModel(latest)
          },
          onPickLevel: { [weak self] nextLevel in
            guard let self, let latest = self.itemsByDiffID[diffID] else { return }
            self.parent.actions.onPickLevel(latest.model, nextLevel)
          },
          onStepAccessible: { [weak self] delta in
            guard let self, let latest = self.itemsByDiffID[diffID] else { return }
            let scale = ModelLevelScale(variants: latest.model.variants)
            guard scale.isAdjustable else { return }
            self.parent.actions.onPickLevel(latest.model, scale.stepped(from: latest.shownLevel, by: delta))
          },
          onFavoriteAccessible: { [weak self] in
            guard let self, let latest = self.itemsByDiffID[diffID] else { return }
            self.parent.actions.onToggleFavorite(latest.model)
          }
        )
      }

      let footerReg = UICollectionView.CellRegistration<OnePickerShowAllCell, OnePickerFooterSnapshot> { [weak self] cell, _, footer in
        cell.configure(footer: footer) { [weak self] in
          self?.parent.actions.onToggleShowAllModels()
        }
      }

      let headerReg = UICollectionView.SupplementaryRegistration<OnePickerSectionHeaderView>(
        elementKind: UICollectionView.elementKindSectionHeader
      ) { [weak self] view, _, indexPath in
        let title = self?.currentSections[safe: indexPath.section]?.title ?? ""
        view.configure(title: title, isFirst: indexPath.section == 0)
      }

      let ds = UICollectionViewDiffableDataSource<SectionID, ItemID>(collectionView: cv) { collectionView, indexPath, itemID in
        switch itemID {
        case let .model(diffID):
          return collectionView.dequeueConfiguredReusableCell(using: rowReg, for: indexPath, item: diffID)
        case let .showAll(footer):
          return collectionView.dequeueConfiguredReusableCell(using: footerReg, for: indexPath, item: footer)
        }
      }
      ds.supplementaryViewProvider = { collectionView, _, indexPath in
        collectionView.dequeueConfiguredReusableSupplementary(using: headerReg, for: indexPath)
      }
      self.dataSource = ds
    }

    func apply(
      sections: [OnePickerSectionSnapshot],
      footer: OnePickerFooterSnapshot?,
      openGeneration: Int,
      animated: Bool
    ) {
      let genChanged = openGeneration != lastOpenGeneration
      if genChanged {
        lastOpenGeneration = openGeneration
        pullActive = false
        pullStartedAtTop = false
      }
      guard genChanged || sections != currentSections || footer != currentFooter else {
        return
      }
      var nextItemsByDiffID: [String: OnePickerRowItem] = [:]
      var reconfiguredIDs: [ItemID] = []
      for section in sections {
        for row in section.rows {
          nextItemsByDiffID[row.diffID] = row
          if let previous = itemsByDiffID[row.diffID], previous != row {
            reconfiguredIDs.append(.model(row.diffID))
          }
        }
      }
      let previousStructure = currentSections.map { "\($0.id)::\($0.rows.map(\.diffID).joined(separator: ","))" }
      let nextStructure = sections.map { "\($0.id)::\($0.rows.map(\.diffID).joined(separator: ","))" }
      let structureChanged = previousStructure != nextStructure || footer != currentFooter

      itemsByDiffID = nextItemsByDiffID
      let searchingChanged = parent.isSearching != lastIsSearching
      lastIsSearching = parent.isSearching
      currentSections = sections
      currentFooter = footer

      var snapshot = NSDiffableDataSourceSnapshot<SectionID, ItemID>()
      for section in sections {
        let secID = SectionID.models(section.id)
        snapshot.appendSections([secID])
        snapshot.appendItems(section.rows.map { .model($0.diffID) }, toSection: secID)
      }
      if let footer, footer.hiddenCount > 0 {
        snapshot.appendSections([.footer])
        snapshot.appendItems([.showAll(footer)], toSection: .footer)
      }
      if !reconfiguredIDs.isEmpty {
        snapshot.reconfigureItems(reconfiguredIDs)
      }

      // Only animate structural insertions/removals (such as Favoriting); in-place
      // level updates reconfigure cells without snapshot cross-dissolves ("Mightium").
      let shouldAnimate = animated && structureChanged && !genChanged && !searchingChanged && !parent.isSearching && collectionView?.window != nil
      dataSource?.apply(snapshot, animatingDifferences: shouldAnimate) { [weak self] in
        guard let self, let cv = self.collectionView else { return }
        self.reportEdges(for: cv)
      }
      if genChanged, let cv = collectionView {
        cv.setContentOffset(.zero, animated: false)
        cv.layoutIfNeeded()
        reportEdges(for: cv)
      }
    }

    func swipeConfiguration(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
      guard let itemID = dataSource?.itemIdentifier(for: indexPath),
            case let .model(diffID) = itemID,
            let item = itemsByDiffID[diffID] else { return nil }
      let title = item.isFavorite ? "Unfavorite" : "Favorite"
      let symbol = item.isFavorite ? "star.slash.fill" : "star.fill"
      let action = UIContextualAction(style: .normal, title: title) { [weak self] _, _, completion in
        self?.parent.actions.onToggleFavorite(item.model)
        completion(true)
      }
      action.image = UIImage(systemName: symbol)
      action.backgroundColor = UIColor(red: 0.92, green: 0.68, blue: 0.10, alpha: 1)
      let config = UISwipeActionsConfiguration(actions: [action])
      config.performsFirstActionWithFullSwipe = true
      return config
    }

    // MARK: - UIScrollViewDelegate (Edge Fades & 1:1 Pull-Down Sheet Dismiss)

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      pullStartedAtTop = scrollView.contentOffset.y <= 1.5
      pullActive = false
      pullStartScreenY = scrollView.panGestureRecognizer.location(in: nil).y
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      if scrollView.isTracking {
        let panY = scrollView.panGestureRecognizer.location(in: nil).y
        let dy = panY - pullStartScreenY
        if !pullActive, pullStartedAtTop, scrollView.contentOffset.y < 0, dy > 2 {
          pullActive = true
          pullAnchorScreenY = panY
          parent.actions.onBeginSheetDrag()
        }
        if pullActive {
          if scrollView.contentOffset.y != 0 {
            scrollView.contentOffset.y = 0
          }
          let sheetDy = max(0, panY - pullAnchorScreenY)
          parent.actions.onUpdateSheetDrag(sheetDy)
          if panY < pullAnchorScreenY - 2 {
            pullActive = false
            parent.actions.onEndSheetDrag(0, 0)
          }
        } else if scrollView.contentOffset.y > 4 {
          pullStartedAtTop = false
        }
      }
      reportEdges(for: scrollView)
    }

    func scrollViewWillEndDragging(
      _ scrollView: UIScrollView,
      withVelocity velocity: CGPoint,
      targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
      guard pullActive else { return }
      pullActive = false
      targetContentOffset.pointee = .zero
      let panY = scrollView.panGestureRecognizer.location(in: nil).y
      let dy = max(0, panY - pullAnchorScreenY)
      let vy = scrollView.panGestureRecognizer.velocity(in: nil).y
      parent.actions.onEndSheetDrag(dy, vy)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
      if pullActive {
        pullActive = false
        parent.actions.onEndSheetDrag(0, 0)
      }
    }

    /// A cancelled or failed pan can skip `scrollViewDidEndDragging`: settle a
    /// pull-down still in flight so the sheet isn't left mid-drag.
    @objc func scrollPanChanged(_ pan: UIPanGestureRecognizer) {
      guard pan.state == .cancelled || pan.state == .failed, pullActive else { return }
      pullActive = false
      parent.actions.onEndSheetDrag(0, 0)
    }

    func checkEdgesAfterLayout(for scrollView: UIScrollView) {
      reportEdges(for: scrollView)
    }

    private func reportEdges(for scrollView: UIScrollView) {
      let y = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
      let maxOffset = max(0, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
      let next = OnePickerScrollEdges(
        topOverflow: y > 1.5,
        bottomOverflow: maxOffset > 2 && y < maxOffset - 2
      )
      guard next != lastEdges else { return }
      lastEdges = next
      let onEdgesChanged = parent.actions.onEdgesChanged
      DispatchQueue.main.async {
        onEdgesChanged(next)
      }
    }
  }
}

// MARK: - Collection View Subclass (Cancels Button Highlight on Scroll)

final class OnePickerCollectionView: UICollectionView {
  var onLayoutBoundsChanged: (() -> Void)?

  override func layoutSubviews() {
    super.layoutSubviews()
    onLayoutBoundsChanged?()
  }

  override func touchesShouldCancel(in view: UIView) -> Bool {
    if view is UIControl { return true }
    return super.touchesShouldCancel(in: view)
  }
}

// MARK: - Section Header Supplementary View (22 pt Spine)

private final class OnePickerSectionHeaderView: UICollectionReusableView {
  private let label = UILabel()
  private var topConstraint: NSLayoutConstraint?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    label.translatesAutoresizingMaskIntoConstraints = false
    label.font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traitCollection).withWeight(.semibold)
    label.adjustsFontForContentSizeCategory = true
    label.textColor = .secondaryLabel
    addSubview(label)
    let top = label.topAnchor.constraint(equalTo: topAnchor, constant: 10)
    topConstraint = top
    NSLayoutConstraint.activate([
      top,
      label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
      label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -22),
      label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
    ])
    isAccessibilityElement = true
    accessibilityTraits = .header
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  func configure(title: String, isFirst: Bool) {
    label.text = title
    label.font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traitCollection).withWeight(.semibold)
    topConstraint?.constant = isFirst ? 2 : 12
    accessibilityLabel = title
    accessibilityIdentifier = "model-section-\(title.lowercased().replacingOccurrences(of: " ", with: "-"))"
  }
}

// MARK: - Native Model Row Cell (22 pt Icon Spine, 54 pt Text Spine, Bled Highlight, Inline Arc + Level)

private final class OnePickerRowCell: UICollectionViewCell, UIGestureRecognizerDelegate {
  private let highlightView = UIView()
  private let rowTapButton = UIButton(type: .custom)
  private let iconView = UIImageView()
  private let textStack = UIStackView()
  private let nameLabel = UILabel()
  private let providerLabel = UILabel()
  private let favoriteBadge = UIImageView()
  private let levelButton = UIButton(type: .system)

  private var minHeightConstraint: NSLayoutConstraint?
  private var rowTapTrailingToEdge: NSLayoutConstraint?
  private var rowTapTrailingToLevel: NSLayoutConstraint?
  private var textTrailingToEdge: NSLayoutConstraint?
  private var textTrailingToStar: NSLayoutConstraint?
  private var textTrailingToLevel: NSLayoutConstraint?
  private var starTrailingToEdge: NSLayoutConstraint?
  private var starTrailingToLevel: NSLayoutConstraint?

  private var onPickRow: (() -> Void)?
  private var onPickLevel: ((String?) -> Void)?
  private var onStepAccessible: ((Int) -> Void)?
  private var onFavoriteAccessible: (() -> Void)?

  private var isCurrentRow = false
  private var rowHoldFired = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentView.backgroundColor = .clear
    isAccessibilityElement = false

    highlightView.translatesAutoresizingMaskIntoConstraints = false
    highlightView.layer.cornerRadius = 16
    highlightView.layer.cornerCurve = .continuous
    highlightView.isUserInteractionEnabled = false
    contentView.addSubview(highlightView)

    rowTapButton.translatesAutoresizingMaskIntoConstraints = false
    rowTapButton.backgroundColor = .clear
    rowTapButton.addTarget(self, action: #selector(handleRowTapped), for: .touchUpInside)
    rowTapButton.addTarget(self, action: #selector(handleRowTouchDown), for: [.touchDown, .touchDragEnter])
    rowTapButton.addTarget(self, action: #selector(handleRowTouchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])

    let rowHold = UILongPressGestureRecognizer(target: self, action: #selector(handleRowHold(_:)))
    rowHold.minimumPressDuration = 0.35
    rowHold.allowableMovement = 12
    rowHold.cancelsTouchesInView = true
    rowHold.delegate = self
    rowTapButton.addGestureRecognizer(rowHold)

    contentView.addSubview(rowTapButton)

    iconView.translatesAutoresizingMaskIntoConstraints = false
    iconView.contentMode = .scaleAspectFit
    iconView.isUserInteractionEnabled = false
    contentView.addSubview(iconView)

    textStack.translatesAutoresizingMaskIntoConstraints = false
    textStack.axis = .vertical
    textStack.alignment = .leading
    textStack.spacing = 1
    textStack.isUserInteractionEnabled = false

    nameLabel.adjustsFontForContentSizeCategory = true
    nameLabel.numberOfLines = 1
    nameLabel.lineBreakMode = .byTruncatingTail

    providerLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
    providerLabel.adjustsFontForContentSizeCategory = true
    providerLabel.textColor = .secondaryLabel
    providerLabel.numberOfLines = 1
    providerLabel.lineBreakMode = .byTruncatingTail

    textStack.addArrangedSubview(nameLabel)
    textStack.addArrangedSubview(providerLabel)
    contentView.addSubview(textStack)

    favoriteBadge.translatesAutoresizingMaskIntoConstraints = false
    favoriteBadge.image = UIImage(
      systemName: "star.fill",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
    )
    favoriteBadge.tintColor = .tertiaryLabel
    favoriteBadge.contentMode = .scaleAspectFit
    favoriteBadge.isUserInteractionEnabled = false
    contentView.addSubview(favoriteBadge)

    levelButton.translatesAutoresizingMaskIntoConstraints = false
    levelButton.showsMenuAsPrimaryAction = true
    levelButton.changesSelectionAsPrimaryAction = false
    levelButton.preferredMenuElementOrder = .fixed
    levelButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    levelButton.setContentHuggingPriority(.required, for: .horizontal)
    contentView.addSubview(levelButton)

    let minH = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 50)
    minH.priority = .defaultHigh
    minHeightConstraint = minH

    let tapToEdge = rowTapButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
    let tapToLevel = rowTapButton.trailingAnchor.constraint(equalTo: levelButton.leadingAnchor)
    rowTapTrailingToEdge = tapToEdge
    rowTapTrailingToLevel = tapToLevel

    let txtToEdge = textStack.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -22)
    let txtToStar = textStack.trailingAnchor.constraint(lessThanOrEqualTo: favoriteBadge.leadingAnchor, constant: -8)
    let txtToLevel = textStack.trailingAnchor.constraint(lessThanOrEqualTo: levelButton.leadingAnchor, constant: -4)
    textTrailingToEdge = txtToEdge
    textTrailingToStar = txtToStar
    textTrailingToLevel = txtToLevel

    let starToEdge = favoriteBadge.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -22)
    let starToLevel = favoriteBadge.trailingAnchor.constraint(equalTo: levelButton.leadingAnchor, constant: -2)
    starTrailingToEdge = starToEdge
    starTrailingToLevel = starToLevel

    NSLayoutConstraint.activate([
      minH,
      highlightView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
      highlightView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
      highlightView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 1),
      highlightView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -1),

      rowTapButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      rowTapButton.topAnchor.constraint(equalTo: contentView.topAnchor),
      rowTapButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

      iconView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 22),
      iconView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
      iconView.widthAnchor.constraint(equalToConstant: 20),
      iconView.heightAnchor.constraint(equalToConstant: 20),

      textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),
      textStack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
      textStack.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 6),
      textStack.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -6),

      favoriteBadge.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
      favoriteBadge.widthAnchor.constraint(equalToConstant: 14),
      favoriteBadge.heightAnchor.constraint(equalToConstant: 14),

      levelButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -10),
      levelButton.topAnchor.constraint(equalTo: contentView.topAnchor),
      levelButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      levelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
      levelButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  func configure(
    with item: OnePickerRowItem,
    onPickRow: @escaping () -> Void,
    onPickLevel: @escaping (String?) -> Void,
    onStepAccessible: @escaping (Int) -> Void,
    onFavoriteAccessible: @escaping () -> Void
  ) {
    self.onPickRow = onPickRow
    self.onPickLevel = onPickLevel
    self.onStepAccessible = onStepAccessible
    self.onFavoriteAccessible = onFavoriteAccessible
    self.isCurrentRow = item.isCurrent

    minHeightConstraint?.constant = max(44, item.rowHeight)

    let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
    let highContrast = traitCollection.accessibilityContrast == .high

    iconView.image = OnePickerProviderMark.templateImage(
      providerID: item.model.providerID,
      canonical: item.model.canonicalProviderID,
      size: 20,
      displayScale: scale
    )
    iconView.tintColor = item.isCurrent ? .label : .secondaryLabel

    nameLabel.text = item.shortName
    nameLabel.font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
      .withWeight(item.isCurrent ? .semibold : .regular)
    nameLabel.textColor = .label

    if let sub = item.providerSubtitle, !sub.isEmpty {
      providerLabel.text = sub
      providerLabel.isHidden = false
    } else {
      providerLabel.text = nil
      providerLabel.isHidden = true
    }

    let showsStar = item.isFavorite && !item.inFavoritesSection
    favoriteBadge.isHidden = !showsStar

    if item.isAdjustable {
      levelButton.isHidden = false
      let tint = item.hasParsedSearchLevel
        ? UIColor.label
        : UIColor.label.withAlphaComponent(item.levelAlpha)
      let levelScale = ModelLevelScale(variants: item.model.variants)
      let currentIdx = levelScale.index(of: item.shownLevel)
      let font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        .withWeight(item.hasParsedSearchLevel ? .medium : .regular)

      UIView.performWithoutAnimation {
        var cfg = UIButton.Configuration.plain()
        cfg.contentInsets = NSDirectionalEdgeInsets(
          top: 0,
          leading: item.showsArc ? 10 : 12,
          bottom: 0,
          trailing: 12
        )
        cfg.imagePadding = 5
        cfg.baseForegroundColor = tint
        cfg.background.backgroundColor = .clear
        var attr = AttributedString(item.levelLabel)
        attr.font = font
        attr.foregroundColor = tint
        cfg.attributedTitle = attr
        if item.showsArc {
          cfg.image = AnimatedLevelArc.templateImage(
            scale: levelScale,
            level: item.shownLevel,
            size: 14,
            displayScale: scale,
            increasedContrast: highContrast
          )
        }
        levelButton.configuration = cfg
        levelButton.layoutIfNeeded()
      }

      let actions = (0..<levelScale.count).reversed().map { idx -> UIAction in
        let option = levelScale.level(at: idx)
        let label = ModelLevelScale.label(option)
        let arcImage = AnimatedLevelArc.templateImage(
          scale: levelScale,
          level: option,
          size: 15,
          displayScale: scale,
          increasedContrast: highContrast
        )
        let action = UIAction(
          title: label,
          image: arcImage,
          identifier: UIAction.Identifier("model-stack-level-\(option ?? "default")"),
          state: idx == currentIdx ? .on : .off
        ) { [weak self] _ in
          self?.onPickLevel?(option)
        }
        action.accessibilityIdentifier = "model-stack-level-\(option ?? "default")"
        return action
      }
      levelButton.menu = UIMenu(title: "", options: [.singleSelection], children: actions)
      levelButton.showsMenuAsPrimaryAction = true

      levelButton.accessibilityIdentifier = "\(item.idPrefix)-level-\(item.model.id)"
      levelButton.accessibilityLabel = "\(item.shortName) thinking level"
      levelButton.accessibilityValue = item.levelLabel
      levelButton.accessibilityCustomActions = [
        UIAccessibilityCustomAction(name: "Higher Thinking Level") { [weak self] _ in
          self?.onStepAccessible?(1)
          return true
        },
        UIAccessibilityCustomAction(name: "Lower Thinking Level") { [weak self] _ in
          self?.onStepAccessible?(-1)
          return true
        },
      ]
    } else {
      levelButton.isHidden = true
      levelButton.menu = nil
      levelButton.accessibilityCustomActions = nil
    }

    rowTapTrailingToEdge?.isActive = !item.isAdjustable
    rowTapTrailingToLevel?.isActive = item.isAdjustable

    textTrailingToEdge?.isActive = !showsStar && !item.isAdjustable
    textTrailingToStar?.isActive = showsStar
    textTrailingToLevel?.isActive = !showsStar && item.isAdjustable

    starTrailingToEdge?.isActive = showsStar && !item.isAdjustable
    starTrailingToLevel?.isActive = showsStar && item.isAdjustable

    let favActionName = item.isFavorite ? "Remove from Favorites" : "Add to Favorites"
    rowTapButton.accessibilityIdentifier = "\(item.idPrefix)-\(item.model.id)"
    rowTapButton.accessibilityLabel = item.model.name
    rowTapButton.accessibilityValue = item.accessibilityValue
    rowTapButton.accessibilityTraits = item.isCurrent ? [.button, .selected] : .button
    rowTapButton.accessibilityCustomActions = [
      UIAccessibilityCustomAction(name: favActionName) { [weak self] _ in
        self?.onFavoriteAccessible?()
        return true
      },
    ]

    updateHighlightAppearance(pressed: false)
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    levelButton.menu = nil
    contentView.transform = .identity
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    super.traitCollectionDidChange(previousTraitCollection)
    updateHighlightAppearance(pressed: rowTapButton.isHighlighted)
  }

  private func updateHighlightAppearance(pressed: Bool) {
    let isDark = traitCollection.userInterfaceStyle == .dark
    let highContrast = traitCollection.accessibilityContrast == .high
    if pressed {
      highlightView.backgroundColor = UIColor.label.withAlphaComponent(isDark ? 0.14 : 0.10)
      highlightView.layer.borderWidth = 0
    } else if isCurrentRow {
      let baseAlpha: CGFloat = highContrast ? 0.16 : (isDark ? 0.10 : 0.07)
      highlightView.backgroundColor = UIColor.label.withAlphaComponent(baseAlpha)
      highlightView.layer.borderWidth = highContrast ? 1 : 0
      highlightView.layer.borderColor = UIColor.secondaryLabel.cgColor
    } else {
      highlightView.backgroundColor = .clear
      highlightView.layer.borderWidth = 0
    }
  }

  @objc private func handleRowTouchDown() {
    rowHoldFired = false
    updateHighlightAppearance(pressed: true)
  }

  @objc private func handleRowTouchUp() {
    updateHighlightAppearance(pressed: false)
  }

  @objc private func handleRowTapped() {
    updateHighlightAppearance(pressed: false)
    guard !rowHoldFired else {
      rowHoldFired = false
      return
    }
    onPickRow?()
  }

  @objc private func handleRowHold(_ recognizer: UILongPressGestureRecognizer) {
    guard recognizer.state == .began else { return }
    rowHoldFired = true
    rowTapButton.cancelTracking(with: nil)
    updateHighlightAppearance(pressed: false)
    // The shared press: down at once, let go on its release.
    let reduceMotion = MotionReduce.isEnabled
    if !reduceMotion {
      let scale = Motion.pressScale.value
      contentView.transform = CGAffineTransform(scaleX: scale, y: scale)
      MotionPress.apply(isPressed: false, to: contentView, reduceMotion: false)
    }
    onFavoriteAccessible?()
  }

  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
  ) -> Bool {
    false
  }
}

// MARK: - Neutral Show All Models Footer Cell (No Blue Text)

private final class OnePickerShowAllCell: UICollectionViewCell {
  private let button = UIButton(type: .custom)
  private let titleLabel = UILabel()
  private let countLabel = UILabel()
  private var onTap: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentView.backgroundColor = .clear

    button.translatesAutoresizingMaskIntoConstraints = false
    button.addTarget(self, action: #selector(tapped), for: .touchUpInside)
    contentView.addSubview(button)

    titleLabel.translatesAutoresizingMaskIntoConstraints = false
    titleLabel.font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(.medium)
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.textColor = .secondaryLabel
    titleLabel.isUserInteractionEnabled = false

    countLabel.translatesAutoresizingMaskIntoConstraints = false
    countLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
    countLabel.adjustsFontForContentSizeCategory = true
    countLabel.textColor = .tertiaryLabel
    countLabel.isUserInteractionEnabled = false

    contentView.addSubview(titleLabel)
    contentView.addSubview(countLabel)

    NSLayoutConstraint.activate([
      contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      button.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      button.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
      button.topAnchor.constraint(equalTo: contentView.topAnchor),
      button.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

      titleLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 22),
      titleLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
      countLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -22),
      countLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  func configure(footer: OnePickerListView.OnePickerFooterSnapshot, onTap: @escaping () -> Void) {
    self.onTap = onTap
    let title = footer.showsAll ? "Show Fewer Models" : "Show All Models"
    titleLabel.text = title
    countLabel.text = "\(footer.hiddenCount) hidden"
    button.accessibilityIdentifier = "model-show-all"
    button.accessibilityLabel = title
    button.accessibilityValue = "\(footer.hiddenCount) hidden"
  }

  @objc private func tapped() {
    onTap?()
  }
}

private extension UIFont {
  func withWeight(_ weight: UIFont.Weight) -> UIFont {
    let traits: [UIFontDescriptor.TraitKey: Any] = [.weight: weight]
    let descriptor = fontDescriptor.addingAttributes([.traits: traits])
    return UIFont(descriptor: descriptor, size: pointSize)
  }
}

/// The list's callbacks in one reference the panel keeps in `@State` and
/// refreshes on every body pass (`with`), so a skipped `updateUIView` never
/// leaves the list calling an older `SessionView`'s closures.
@MainActor
final class OnePickerListActions {
  var onPickModel: (OnePickerRowItem) -> Void = { _ in }
  var onPickLevel: (_ model: OpenCodeModel, _ nextLevel: String?) -> Void = { _, _ in }
  var onToggleFavorite: (OpenCodeModel) -> Void = { _ in }
  var onToggleShowAllModels: () -> Void = {}
  var onBeginSheetDrag: () -> Void = {}
  var onUpdateSheetDrag: (CGFloat) -> Void = { _ in }
  var onEndSheetDrag: (_ dy: CGFloat, _ vy: CGFloat) -> Void = { _, _ in }
  var onEdgesChanged: (OnePickerScrollEdges) -> Void = { _ in }

  func with(
    onPickModel: @escaping (OnePickerRowItem) -> Void,
    onPickLevel: @escaping (_ model: OpenCodeModel, _ nextLevel: String?) -> Void,
    onToggleFavorite: @escaping (OpenCodeModel) -> Void,
    onToggleShowAllModels: @escaping () -> Void,
    onBeginSheetDrag: @escaping () -> Void,
    onUpdateSheetDrag: @escaping (CGFloat) -> Void,
    onEndSheetDrag: @escaping (_ dy: CGFloat, _ vy: CGFloat) -> Void,
    onEdgesChanged: @escaping (OnePickerScrollEdges) -> Void
  ) -> Self {
    self.onPickModel = onPickModel
    self.onPickLevel = onPickLevel
    self.onToggleFavorite = onToggleFavorite
    self.onToggleShowAllModels = onToggleShowAllModels
    self.onBeginSheetDrag = onBeginSheetDrag
    self.onUpdateSheetDrag = onUpdateSheetDrag
    self.onEndSheetDrag = onEndSheetDrag
    self.onEdgesChanged = onEdgesChanged
    return self
  }
}

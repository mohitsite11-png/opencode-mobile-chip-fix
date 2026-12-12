import ComposableArchitecture
import SwiftUI

nonisolated enum ProjectPickerTunables {
  static let rowInset = Tunable<CGFloat>("projectPicker.rows.inset", "Row inset", default: 16, in: 12...24, step: 1)
  static let rowPadding = Tunable<CGFloat>("projectPicker.rows.padding", "Row vertical padding", default: 10, in: 6...16, step: 1)
  static let pathGap = Tunable<CGFloat>("projectPicker.rows.pathGap", "Name to path", default: 4, in: 2...8, step: 1)
  static let accessoryWidth = Tunable<CGFloat>("projectPicker.rows.accessoryWidth", "Accessory column", default: 20, in: 16...28, step: 1)
  static let sectionGap = Tunable<CGFloat>("projectPicker.rows.sectionGap", "Section gap", default: 12, in: 8...24, step: 1)
  static let searchGap = Tunable<CGFloat>("projectPicker.rows.searchGap", "Search to rows", default: 8, in: 0...20, step: 1)
}

/// Screen-local slots, not recency: a refresh or another pick must not move
/// a folder out from under the finger. An unlisted choice uses the last slot.
/// A new draft visit or server starts again from its current recency order.
struct DraftProjectOrder {
  private(set) var projects: [OpenCodeProject] = []
  private var identity: SessionFeature.State.TaskIdentity?

  mutating func update(_ candidates: [OpenCodeProject], chosen: OpenCodeProject?, identity: SessionFeature.State.TaskIdentity) {
    if self.identity != identity {
      self.identity = identity
      projects = []
    }
    if projects.isEmpty {
      var directories: Set<String> = []
      projects = Array(candidates.filter { directories.insert($0.directory).inserted }.prefix(SessionFeature.State.recentProjectLimit))
    } else {
      // Refresh names/IDs without changing the folders' screen positions.
      projects = projects.map { project in candidates.first { $0.directory == project.directory } ?? project }
      for project in candidates where projects.count < SessionFeature.State.recentProjectLimit {
        if !projects.contains(where: { $0.directory == project.directory }) { projects.append(project) }
      }
    }
    guard let chosen, !projects.contains(where: { $0.directory == chosen.directory }) else { return }
    if projects.count == SessionFeature.State.recentProjectLimit { projects.removeLast() }
    projects.append(chosen)
  }
}

/// The stable stack owns the transaction; the replaced text cannot own it
/// because its identity is removed on the very frame that needs animating.
struct ProjectHeaderSubtitle: View {
  var project: String
  @Environment(\.accessibilityReduceMotion) private var reducedMotion

  var body: some View {
    ZStack {
      Text(project)
        .id(project)
        .transition(.titleRoll(reduceMotion: reducedMotion))
    }
    .animation(Motion.swap.animation(reduceMotion: reducedMotion), value: project)
  }
}

/// A draft's recent projects, listed above the composer (D-34): the chosen
/// one carries a filled folder, its name in semibold primary, and a quiet
/// highlight that slides between rows. All Projects opens the Project sheet,
/// which also browses the server's folders. Composing, the list folds down
/// to the chosen row, which then opens the sheet: the other rows fade and
/// blur out where they are, riding up with the composer, while the chosen
/// one glides down to sit on it (`DraftProjectStack`). Reduce Motion
/// cross-fades.
struct DraftProjectList: View {
  var identity: SessionFeature.State.TaskIdentity
  var projects: [OpenCodeProject]
  /// The draft's project; a listed one at its folder counts as it.
  var chosen: OpenCodeProject?
  var isComposing: Bool
  var onPick: (OpenCodeProject) -> Void
  var onAll: () -> Void
  @Namespace private var highlight
  @State private var order = DraftProjectOrder()
  @Environment(\.accessibilityReduceMotion) private var reducedMotion
  /// The folders' column, so names line up at every text size.
  @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 22

  var body: some View {
    let projects = visibleProjects
    let chosenIndex = projects.firstIndex(where: isChosen)
    // Folded, the chosen row stays; without one, All Projects (the last) does.
    let kept = chosenIndex ?? projects.count
    DraftProjectStack(folded: isComposing ? kept : nil) {
      // Keep the layout slots alive while an old folder fades out: putting
      // the transition directly under Layout temporarily adds a sixth row.
      ForEach(Array(projects.enumerated()), id: \.offset) { index, project in
        let isChosen = index == chosenIndex
        // Under Reduce Motion the folded list is its own view: just the row.
        if !(reducedMotion && isComposing) || index == kept {
          ZStack {
            Button { isComposing ? onAll() : onPick(project) } label: {
              row(title: project.name, systemImage: isChosen ? "folder.fill" : "folder", chosen: isChosen)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(project.name)
            .accessibilityAddTraits(isChosen ? .isSelected : [])
            .accessibilityHint(isComposing ? "Chooses where the session starts" : "")
            .accessibilityIdentifier("draft-project-row")
            .id(project.directory)
            .transition(.opacity)
          }
          .modifier(DraftProjectFade(isHidden: isComposing && index != kept, reducedMotion: reducedMotion))
        }
      }
      if !(reducedMotion && isComposing) || kept == projects.count {
        Button(action: onAll) {
          row(
            title: projects.isEmpty ? "Choose Folder…" : "All Projects",
            systemImage: projects.isEmpty ? "folder.badge.plus" : "magnifyingglass",
            chosen: false
          )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("draft-projects-all")
        .modifier(DraftProjectFade(isHidden: isComposing && kept != projects.count, reducedMotion: reducedMotion))
      }
    }
    // Under Reduce Motion the folded and full lists are separate views that
    // cross-fade; otherwise the rows move.
    .id(reducedMotion && isComposing)
    .transition(.opacity)
    // Folded, a pick from the sheet swaps in place: nothing flies over the
    // transcript to or from the chosen row's slot.
    .animation(isComposing ? nil : Motion.layout.animation(reduceMotion: reducedMotion), value: self.chosen)
    .onChange(of: identity, initial: true) { _, identity in order.update(self.projects, chosen: chosen, identity: identity) }
    .onChange(of: self.projects) { _, projects in order.update(projects, chosen: chosen, identity: identity) }
    .onChange(of: chosen) { _, chosen in order.update(self.projects, chosen: chosen, identity: identity) }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("draft-projects")
  }

  private var visibleProjects: [OpenCodeProject] {
    var next = order
    next.update(projects, chosen: chosen, identity: identity)
    return next.projects
  }

  private func isChosen(_ project: OpenCodeProject) -> Bool {
    guard let chosen else { return false }
    return project.id == chosen.id || project.directory == chosen.directory
  }

  private func row(title: String, systemImage: String, chosen: Bool) -> some View {
    HStack(spacing: 12) {
      Image(systemName: systemImage)
        .font(.body)
        .foregroundStyle(chosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        .frame(width: iconWidth)
        .accessibilityHidden(true)
      Text(title)
        .font(chosen ? .body.weight(.semibold) : .body)
        .foregroundStyle(chosen ? .primary : .secondary)
        .lineLimit(1)
      Spacer(minLength: 0)
    }
    // The folder lines up under the composer's +.
    .padding(.leading, 17)
    .padding(.trailing, 16)
    .frame(minHeight: 44)
    .background {
      if chosen {
        let fill = Capsule().fill(Color.primary.opacity(0.06))
        // Under Reduce Motion it cross-fades in place.
        if reducedMotion {
          fill
        } else {
          fill.matchedGeometryEffect(id: "chosen", in: highlight)
        }
      }
    }
    .openCodeTapTarget()
  }
}

/// A row folded away: it fades and blurs out where it is, quickly, so it's
/// gone before the chosen row glides past; unfolding, it comes back just
/// behind. Hidden rows take no touches and leave VoiceOver.
private struct DraftProjectFade: ViewModifier {
  var isHidden: Bool
  var reducedMotion: Bool

  func body(content: Content) -> some View {
    content
      .opacity(isHidden ? 0 : 1)
      .blur(radius: isHidden && !reducedMotion ? 6 : 0)
      .animation(
        isHidden
          ? Motion.swap.animation(.exit, reduceMotion: reducedMotion)
          : Motion.swap.animation(reduceMotion: reducedMotion, delay: Motion.contentDelay.value),
        value: isHidden
      )
      .allowsHitTesting(!isHidden)
      .accessibilityHidden(isHidden)
  }
}

/// The list's rows, stacked from the bottom (the composer's edge). Folded
/// to one row, it's that row's height and that row sits at the bottom; the
/// rest keep the places they had, measured from the bottom, so while they
/// fade they ride with the composer instead of being left behind or
/// dropping. Placement changes animate with the transaction that folds it.
struct DraftProjectStack: Layout {
  /// The row that stays when folded; nil shows them all.
  var folded: Int?

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
    let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
    if let folded, heights.indices.contains(folded) { return CGSize(width: width, height: heights[folded]) }
    return CGSize(width: width, height: heights.reduce(0, +))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let size = ProposedViewSize(width: bounds.width, height: nil)
    let heights = subviews.map { $0.sizeThatFits(size).height }
    var below: CGFloat = 0
    for index in subviews.indices.reversed() {
      let height = heights[index]
      let fromBottom = index == folded ? 0 : below
      subviews[index].place(at: CGPoint(x: bounds.minX, y: bounds.maxY - fromBottom - height), anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: height))
      below += height
    }
  }
}

/// The Project sheet: search, Choose Folder… (the server's folders), then
/// every project, the chosen one checked. One navigation stack throughout,
/// so nothing swaps under it while it slides away.
struct ProjectPickerSheet: View {
  @Bindable var store: StoreOf<SessionFeature>

  var body: some View {
    NavigationStack(path: routes) {
      projectList
        .navigationDestination(for: FolderBrowserFeature.Route.self) { route in
          if let browser = store.scope(state: \.folderBrowser, action: \.folderBrowser.presented) {
            // A climb replaces the folder in place: a fresh view loads it
            // and clears the search.
            FolderBrowserView(store: browser, route: route)
              .id(route)
          }
        }
    }
    .presentationDetents([.medium, .large])
  }

  private var routes: Binding<[FolderBrowserFeature.Route]> {
    Binding(
      get: { store.folderBrowser?.routes ?? [] },
      set: { if store.folderBrowser != nil { store.send(.folderBrowser(.presented(.routesChanged($0)))) } }
    )
  }

  private var projectList: some View {
    List {
      if store.folderBrowser != nil {
        Section {
          NavigationLink(value: FolderBrowserFeature.Route(path: nil)) {
            HStack {
              Text("Choose Folder…")
              Spacer()
              Image(systemName: "folder.badge.plus")
                .frame(width: ProjectPickerTunables.accessoryWidth.value)
                .accessibilityHidden(true)
            }
            .foregroundStyle(.tint)
            .frame(minHeight: 24)
          }
          .listRowInsets(rowInsets)
          .accessibilityIdentifier("choose-folder")
        }
      }
      Section {
        ForEach(store.filteredProjects) { project in
          let chosen = store.draftProject.map { $0.id == project.id || $0.directory == project.directory } ?? false
          Button {
            store.send(.projectPicked(project))
          } label: {
            HStack(spacing: ProjectPickerTunables.rowInset.value) {
              VStack(alignment: .leading, spacing: ProjectPickerTunables.pathGap.value) {
                Text(project.name)
                  .font(.body)
                  .foregroundStyle(.primary)
                  .lineLimit(1)
                Text(project.directory)
                  .font(.footnote)
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
                  .truncationMode(.middle)
              }
              Spacer()
              Image(systemName: "checkmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.tint)
                .frame(width: ProjectPickerTunables.accessoryWidth.value)
                .opacity(chosen ? 1 : 0)
                .allowsHitTesting(false)
                // The row's selected trait says it.
                .accessibilityHidden(true)
            }
            .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .listRowInsets(rowInsets)
          .accessibilityLabel(project.name)
          .accessibilityValue(project.directory)
          .accessibilityAddTraits(chosen ? .isSelected : [])
        }
      }
    }
    .listStyle(.insetGrouped)
    .listSectionSpacing(ProjectPickerTunables.sectionGap.value)
    .contentMargins(.top, ProjectPickerTunables.searchGap.value, for: .scrollContent)
    .overlay {
      if !store.projectFilter.isEmpty, store.filteredProjects.isEmpty {
        ContentUnavailableView.search(text: store.projectFilter)
      }
    }
    .searchable(text: $store.projectFilter, placement: .alwaysVisibleDrawer())
    .navigationTitle("Project")
    .screenName("Project Picker")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") { store.activePicker = nil }
      }
    }
  }

  private var rowInsets: EdgeInsets {
    EdgeInsets(top: ProjectPickerTunables.rowPadding.value, leading: ProjectPickerTunables.rowInset.value,
               bottom: ProjectPickerTunables.rowPadding.value, trailing: ProjectPickerTunables.rowInset.value)
  }
}

/// One folder on the server: its path, the folders inside it, and Select.
/// The title menu climbs to any folder above it.
struct FolderBrowserView: View {
  let store: StoreOf<FolderBrowserFeature>
  let route: FolderBrowserFeature.Route
  @State private var filter = ""

  var body: some View {
    let directory = store.state.directory(route)
    List {
      Section {
        switch store.listings[route] {
        case let .loaded(listing)?:
          ForEach(visible(listing.folders), id: \.self) { folder in
            NavigationLink(value: FolderBrowserFeature.Route(path: folder)) {
              Label(FolderBrowserFeature.name(of: folder), systemImage: "folder")
            }
          }
        default:
          EmptyView()
        }
      } header: {
        if let directory {
          Text(directory)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.head)
            .textCase(nil)
            .accessibilityLabel("Path")
            .accessibilityValue(directory)
            .accessibilityIdentifier("folder-path")
        }
      }
    }
    .listStyle(.plain)
    .overlay { state }
    .navigationTitle(directory.map(FolderBrowserFeature.name(of:)) ?? "Folder")
    .screenName("Project Picker › Choose Folder")
    .navigationBarTitleDisplayMode(.inline)
    .toolbarTitleMenu {
      if let directory {
        ForEach(FolderBrowserFeature.ancestors(of: directory).reversed(), id: \.self) { ancestor in
          Button(FolderBrowserFeature.name(of: ancestor), systemImage: "folder") {
            store.send(.ancestorTapped(ancestor))
          }
        }
      }
    }
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Select") { store.send(.selectTapped(route)) }
          .disabled(!store.state.canSelect(route))
          .accessibilityLabel("Select Folder")
          .accessibilityValue(directory ?? "")
      }
    }
    .searchable(text: $filter, prompt: "Search")
    .task(id: route) { store.send(.folderAppeared(route)) }
  }

  private func visible(_ folders: [String]) -> [String] {
    guard !filter.isEmpty else { return folders }
    return folders.filter { FolderBrowserFeature.name(of: $0).localizedStandardContains(filter) }
  }

  @ViewBuilder private var state: some View {
    switch store.listings[route] {
    case nil, .loading?:
      ProgressView()
    case let .failed(message)?:
      ContentUnavailableView {
        Label("Couldn’t Open Folder", systemImage: "exclamationmark.triangle")
      } description: {
        Text(message)
      } actions: {
        Button("Try Again") { store.send(.retryTapped(route)) }
      }
    case let .loaded(listing)?:
      if visible(listing.folders).isEmpty {
        if filter.isEmpty {
          ContentUnavailableView("No Folders", systemImage: "folder")
        } else {
          ContentUnavailableView.search(text: filter)
        }
      }
    }
  }
}

extension SearchFieldPlacement {
  /// `_UISearchPresentationController` aborts with `_screenBasedFocusUnsupported`
  /// when `.navigationBarDrawer(displayMode: .always)` lays out on Mac ("Designed for iPad").
  static func alwaysVisibleDrawer(isiOSAppOnMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac) -> Self {
    isiOSAppOnMac ? .automatic : .navigationBarDrawer(displayMode: .always)
  }
}

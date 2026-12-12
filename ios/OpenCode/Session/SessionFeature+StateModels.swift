import ComposableArchitecture
import Foundation

extension SessionFeature.State {
    var filteredModels: [OpenCodeModel] {
      ModelSearch.rank(pickerModels, query: modelFilter, favorites: favoriteModelIDs)
    }

    /// This server's model visibility while Hide Unused Models is on; nil
    /// leaves every picker listing the whole catalog.
    var modelVisibility: ModelVisibility? {
      guard ExperimentalFeature.hideModels.isActive(hideModelsExperiment) else { return nil }
      return modelVisibilityByServer[server.persistenceID] ?? ModelVisibility()
    }

    /// The models the Today and Sheet pickers list: the visible ones and the
    /// current model, or all of them after Show All.
    var pickerModels: [OpenCodeModel] {
      guard let visibility = modelVisibility, !showsAllModels else { return models }
      return visibility.visible(models, keeping: currentModelInfo?.id)
    }

    /// How many models Show All adds; zero hides the button. While any are
    /// hidden the pickers keep Show All instead of an empty state, so hiding
    /// every model never strands the picker.
    var hiddenModelCount: Int {
      guard let visibility = modelVisibility else { return 0 }
      return models.count - visibility.visible(models, keeping: currentModelInfo?.id).count
    }

    var isFilteringModels: Bool {
      !modelFilter.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var favoriteModels: [OpenCodeModel] {
      filteredModels.filter { favoriteModelIDs.contains($0.id) }
    }

    var unfavoriteModels: [OpenCodeModel] {
      filteredModels.filter { !favoriteModelIDs.contains($0.id) }
    }

    var filteredProjects: [OpenCodeProject] {
      uniqueProjects.filtered(by: projectFilter) { [$0.name, $0.directory] }
    }

    /// Each folder once, most recent first: the server can list one folder
    /// under more than one project.
    private var uniqueProjects: [OpenCodeProject] {
      var directories: Set<String> = []
      return projects.filter { directories.insert($0.directory).inserted }
    }

    /// The projects a draft lists above its composer: the five most recent,
    /// with the chosen one first when it isn't among them (a folder picked
    /// on the server, say).
    var recentProjects: [OpenCodeProject] {
      let recent = Array(uniqueProjects.prefix(Self.recentProjectLimit))
      guard let chosen = draftProject,
            !recent.contains(where: { $0.id == chosen.id || $0.directory == chosen.directory }) else { return recent }
      return [chosen] + recent.prefix(Self.recentProjectLimit - 1)
    }

    /// A draft's project can change until its first send leaves: from then on
    /// that send (and any retry) goes to the session it creates in it.
    /// A call started here creates the session in it straight away.
    var canChooseProject: Bool { session == nil && outboxDraftID == nil && callSessionID == nil && items.isEmpty }

    static let recentProjectLimit = 5
}

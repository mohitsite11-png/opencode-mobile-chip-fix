import ComposableArchitecture
import Foundation

nonisolated struct ComposerCommandFailure: Error, Equatable, Sendable {
  var error: OpenCodeClientError
  var draft: SessionFeature.State.DraftState
}

/// Durable composer autocomplete state owned by `SessionFeature.State`.
nonisolated struct ComposerAutocompleteState: Equatable, Sendable {
  var skills: [OpenCodeAutocompleteSkill] = []
  var agents: [OpenCodeAutocompleteAgent] = []
  var commands: [OpenCodeAutocompleteCommand] = []
  var files: [OpenCodeAutocompleteFile] = []

  var loadedCatalogDirectoryKey: String?
  var loadedCommandsDirectoryKey: String?
  var loadingCatalogDirectoryKey: String?
  var loadingCommandsDirectoryKey: String?
  var isLoadingCatalog = false
  var isLoadingCommands = false
  var isSearchingFiles = false
  var fileSearchGeneration = 0
  var lastFileSearchQuery: String?
  /// Root sessions learned while mentioning, newest first, without this one.
  var sessions: [OpenCodeAutocompleteSession] = []
  /// The server search last asked for (the query's first word); nil once closed.
  var sessionSearch: String?
  /// The server search last answered, so rows know when a search is pending.
  var answeredSessionSearch: String?

  var activeTrigger: AutocompleteTrigger?
  var dismissedKey: String?
  var caretUTF16Offset: Int?
  var caretDraftUTF16Length: Int?
  var rows: [AutocompleteItem] = []
  var selectedRowID: String?
  var userMovedSelection = false

  var chips: [ComposerAutocompleteChip] = []
  /// Bumped when a row is chosen so the motion controller launches its chip flight.
  var chooseGeneration = 0
  var lastChosenChip: ComposerAutocompleteChip?
  var lastChosenRowID: String?

  var isOpen: Bool {
    activeTrigger != nil && !rows.isEmpty
  }

  mutating func recomputeRows() {
    guard let trigger = activeTrigger else {
      rows = []
      selectedRowID = nil
      userMovedSelection = false
      return
    }
    let nextRows = AutocompleteFuzzy.displayRows(
      mode: trigger.mode,
      query: trigger.query,
      skills: skills,
      agents: agents,
      files: files,
      commands: commands,
      sessions: matchingSessions(for: trigger)
    )
    rows = nextRows
    if userMovedSelection,
       let current = selectedRowID,
       nextRows.contains(where: { $0.id == current && $0.isSelectable }) {
      return
    }
    userMovedSelection = false
    selectedRowID = nextRows.first(where: \.isSelectable)?.id
  }

  /// Desktop's mention rows: 5 recent sessions, or 8 whose titles match.
  func matchingSessions(for trigger: AutocompleteTrigger) -> [OpenCodeAutocompleteSession] {
    guard trigger.mode == .mention else { return [] }
    let query = trigger.query
    guard !query.isEmpty else { return Array(sessions.prefix(5)) }
    return Array(sessions.lazy.filter { OpenCodeAutocompleteSession.matches(title: $0.title, query: query) }.prefix(8))
  }

  /// A mention whose query holds a space is prose once nothing matches and
  /// no session search is still on its way (desktop closes it then too).
  var isProseWithoutMatches: Bool {
    guard let trigger = activeTrigger, trigger.mode == .mention,
          trigger.query.contains(where: \.isWhitespace), rows.isEmpty
    else { return false }
    return answeredSessionSearch == OpenCodeAutocompleteSession.serverSearch(for: trigger.query)
  }

  /// Folds a search's sessions into what's known, newest first.
  mutating func learnSessions(_ found: [OpenCodeAutocompleteSession]) {
    var byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    for session in found {
      if let known = byID[session.id], known.updatedAt > session.updatedAt { continue }
      byID[session.id] = session
    }
    sessions = byID.values.sorted {
      $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.id > $1.id
    }
  }

  /// The chips still in `draft`, or nil when none has gone. Written back only
  /// when something went: an in-place mutation of `autocomplete` notifies its
  /// observers even if it changes nothing, and this runs on every keystroke.
  func chipsLeft(in draft: String) -> [ComposerAutocompleteChip]? {
    guard !chips.isEmpty else { return nil }
    let validIDs = Set(AutocompleteTrigger.resolvedChipRanges(in: draft, chips: chips).map(\.chip.id))
    guard validIDs.count != chips.count else { return nil }
    return chips.filter { validIDs.contains($0.id) }
  }

  /// Something `closePopover` would clear. Typing with no popover open closes
  /// it on every keystroke, and an in-place mutation of `autocomplete` notifies
  /// its observers even if it changes nothing.
  var hasPopoverToClose: Bool {
    activeTrigger != nil || !rows.isEmpty || selectedRowID != nil || userMovedSelection
      || isSearchingFiles || lastFileSearchQuery != nil || sessionSearch != nil
  }

  mutating func closePopover(dismissed: Bool = false) {
    if dismissed, let key = activeTrigger?.key {
      dismissedKey = key
    }
    activeTrigger = nil
    rows = []
    selectedRowID = nil
    userMovedSelection = false
    isSearchingFiles = false
    lastFileSearchQuery = nil
    // Closing calls the search off, so reopening asks again.
    sessionSearch = nil
  }

  mutating func setCaret(offset: Int?, draftLength: Int) {
    if let offset, offset < draftLength {
      caretUTF16Offset = max(0, offset)
      caretDraftUTF16Length = draftLength
    } else {
      caretUTF16Offset = nil
      caretDraftUTF16Length = nil
    }
  }

  mutating func finishCatalogLoading(for directoryKey: String) {
    if loadingCatalogDirectoryKey == nil || loadingCatalogDirectoryKey == directoryKey {
      isLoadingCatalog = false
      loadingCatalogDirectoryKey = nil
    }
  }

  mutating func finishCommandsLoading(for directoryKey: String) {
    if loadingCommandsDirectoryKey == nil || loadingCommandsDirectoryKey == directoryKey {
      isLoadingCommands = false
      loadingCommandsDirectoryKey = nil
    }
  }

  mutating func clearForSend() {
    closePopover(dismissed: false)
    dismissedKey = nil
    caretUTF16Offset = nil
    caretDraftUTF16Length = nil
    chips = []
    lastChosenChip = nil
    lastChosenRowID = nil
  }
}

@CasePathable
nonisolated enum ComposerAutocompleteAction: Equatable, Sendable {
  case catalogLoaded(
    directoryKey: String,
    skills: [OpenCodeAutocompleteSkill],
    agents: [OpenCodeAutocompleteAgent]
  )
  case catalogFailed(directoryKey: String)
  case commandsLoaded(
    directoryKey: String,
    commands: [OpenCodeAutocompleteCommand]
  )
  case commandsFailed(directoryKey: String)
  case filesLoaded(
    generation: Int,
    directory: String,
    query: String,
    files: [OpenCodeAutocompleteFile]
  )
  case filesFailed(generation: Int)
  case sessionsLoaded(search: String, sessions: [OpenCodeSession])
  case sessionsFailed(search: String)
  case caretChanged(Int?)
  /// A keystroke in the field: the new draft, and the caret when the edit
  /// left it somewhere the draft's change doesn't account for. One action,
  /// where a binding and `caretChanged` were two passes (handled with
  /// `.binding(\.draft)` in `SessionFeature+Bindings`).
  case textEdited(String, caret: CaretUpdate)
  case moveHighlight(Int)
  case confirmSelection
  case rowChosen(String)
  case dismissed
  case chipDeleted(UUID)
  case commandFinished(Result<String, ComposerCommandFailure>)
}

nonisolated extension ComposerAutocompleteAction {
  /// Where an edit left the caret, as `caretChanged` would have reported it.
  enum CaretUpdate: Equatable, Sendable {
    /// Where the draft's change moves it, or a composition is still open.
    case unchanged
    case moved(Int?)
  }
}

/// Pure reducer helpers for Composer Autocomplete, called from `SessionFeature`.
enum ComposerAutocompleteReducer {
  static let fileSearchDebounce: Duration = .milliseconds(120)
  static let fileSearchLimit = 20
  /// Desktop waits this long before a typed session search; an empty one goes at once.
  static let sessionSearchDebounce: Duration = .milliseconds(100)
  static let sessionSearchLimit = 50

  static func directoryKey(for directory: String?) -> String {
    directory ?? ""
  }

  static func draftChanged<
    CancelCatalog: Hashable & Sendable,
    CancelCommands: Hashable & Sendable,
    CancelFiles: Hashable & Sendable,
    CancelSessions: Hashable & Sendable,
    CancelAutoRun: Hashable & Sendable
  >(
    in state: inout SessionFeature.State,
    client: OpenCodeClient,
    clock: any Clock<Duration>,
    cancelCatalogID: CancelCatalog,
    cancelCommandsID: CancelCommands,
    cancelFilesID: CancelFiles,
    cancelSessionsID: CancelSessions,
    cancelAutoRunID: CancelAutoRun,
    isCaretUpdate: Bool = false
  ) -> Effect<SessionFeature.Action> {
    guard !state.isAnsweringRequest else {
      if state.autocomplete.activeTrigger != nil || !state.autocomplete.rows.isEmpty {
        state.autocomplete.closePopover()
      }
      return .cancel(id: cancelAutoRunID)
    }

    let draft = state.draft
    let newLength = (draft as NSString).length
    if !isCaretUpdate, let caret = state.autocomplete.caretUTF16Offset {
      let oldLength = state.autocomplete.caretDraftUTF16Length ?? newLength
      state.autocomplete.setCaret(offset: min(max(0, caret + newLength - oldLength), newLength), draftLength: newLength)
    }
    if let chips = state.autocomplete.chipsLeft(in: draft) { state.autocomplete.chips = chips }

    let openMention = state.autocomplete.activeTrigger.flatMap { $0.mode == .mention ? $0.key : nil }
    let detected = AutocompleteTrigger.detect(
      in: draft,
      chips: state.autocomplete.chips,
      caretUTF16Offset: state.autocomplete.caretUTF16Offset,
      openMentionKey: openMention
    )
    if let dismissedKey = state.autocomplete.dismissedKey,
       detected?.key != dismissedKey {
      state.autocomplete.dismissedKey = nil
    }

    guard let trigger = detected, trigger.key != state.autocomplete.dismissedKey else {
      return close(in: &state, cancelFilesID: cancelFilesID, cancelSessionsID: cancelSessionsID, cancelAutoRunID: cancelAutoRunID)
    }

    let previousTrigger = state.autocomplete.activeTrigger
    state.autocomplete.activeTrigger = trigger
    if previousTrigger?.mode != trigger.mode || previousTrigger?.key != trigger.key {
      state.autocomplete.userMovedSelection = false
    }
    state.autocomplete.recomputeRows()

    let server = state.server
    let directory = state.effectiveDirectory
    let dirKey = directoryKey(for: directory)
    var effects: [Effect<SessionFeature.Action>] = [.cancel(id: cancelAutoRunID)]

    switch trigger.mode {
    case .mention:
      if state.autocomplete.isProseWithoutMatches {
        return close(in: &state, cancelFilesID: cancelFilesID, cancelSessionsID: cancelSessionsID, cancelAutoRunID: cancelAutoRunID)
      }
      let search = OpenCodeAutocompleteSession.serverSearch(for: trigger.query)
      if state.autocomplete.sessionSearch != search {
        state.autocomplete.sessionSearch = search
        let limit = Self.sessionSearchLimit
        effects.append(
          .run { send in
            if !search.isEmpty {
              do { try await clock.sleep(for: Self.sessionSearchDebounce) } catch { return }
            }
            do throws(OpenCodeClientError) {
              let found = try await client.mentionSessions(server, search, limit)
              guard !Task.isCancelled else { return }
              await send(.autocomplete(.sessionsLoaded(search: search, sessions: found)))
            } catch {
              guard !Task.isCancelled else { return }
              await send(.autocomplete(.sessionsFailed(search: search)))
            }
          }
          .cancellable(id: cancelSessionsID, cancelInFlight: true)
        )
      }

      if state.autocomplete.loadedCatalogDirectoryKey != dirKey,
         !state.autocomplete.isLoadingCatalog || state.autocomplete.loadingCatalogDirectoryKey != dirKey {
        state.autocomplete.isLoadingCatalog = true
        state.autocomplete.loadingCatalogDirectoryKey = dirKey
        effects.append(
          .run { send in
            async let fetchedSkills = try? await client.skills(server, directory)
            async let fetchedAgents = try? await client.agents(server, directory)
            let (skills, agents) = await (fetchedSkills, fetchedAgents)
            guard !Task.isCancelled else {
              await send(.autocomplete(.catalogFailed(directoryKey: dirKey)))
              return
            }
            if skills != nil || agents != nil {
              await send(.autocomplete(.catalogLoaded(directoryKey: dirKey, skills: skills ?? [], agents: agents ?? [])))
            } else {
              await send(.autocomplete(.catalogFailed(directoryKey: dirKey)))
            }
          }
          .cancellable(id: cancelCatalogID, cancelInFlight: true)
        )
      }

      if let directory, !directory.isEmpty {
        let query = trigger.query
        if query.contains(where: \.isWhitespace) {
          // Only session titles hold spaces, so a spaced query skips files.
          if state.autocomplete.isSearchingFiles {
            state.autocomplete.isSearchingFiles = false
            state.autocomplete.lastFileSearchQuery = nil
            effects.append(.cancel(id: cancelFilesID))
          }
        } else if state.autocomplete.lastFileSearchQuery != query || !state.autocomplete.isSearchingFiles && previousTrigger == nil {
          state.autocomplete.fileSearchGeneration += 1
          let generation = state.autocomplete.fileSearchGeneration
          state.autocomplete.isSearchingFiles = true
          state.autocomplete.lastFileSearchQuery = query
          let limit = Self.fileSearchLimit
          effects.append(
            .run { send in
              do {
                try await clock.sleep(for: Self.fileSearchDebounce)
              } catch {
                return
              }
              guard !Task.isCancelled else { return }
              do throws(OpenCodeClientError) {
                let files = try await client.findFiles(server, directory, query, limit)
                guard !Task.isCancelled else { return }
                await send(.autocomplete(.filesLoaded(generation: generation, directory: directory, query: query, files: files)))
              } catch {
                guard !Task.isCancelled else { return }
                await send(.autocomplete(.filesFailed(generation: generation)))
              }
            }
            .cancellable(id: cancelFilesID, cancelInFlight: true)
          )
        }
      }

    case .command:
      if state.autocomplete.isSearchingFiles {
        state.autocomplete.isSearchingFiles = false
        state.autocomplete.lastFileSearchQuery = nil
        effects.append(.cancel(id: cancelFilesID))
      }
      if state.autocomplete.sessionSearch != nil {
        state.autocomplete.sessionSearch = nil
        effects.append(.cancel(id: cancelSessionsID))
      }
      if state.autocomplete.loadedCommandsDirectoryKey != dirKey,
         !state.autocomplete.isLoadingCommands || state.autocomplete.loadingCommandsDirectoryKey != dirKey {
        state.autocomplete.isLoadingCommands = true
        state.autocomplete.loadingCommandsDirectoryKey = dirKey
        effects.append(
          .run { send in
            do throws(OpenCodeClientError) {
              let commands = try await client.commands(server, directory)
              guard !Task.isCancelled else {
                await send(.autocomplete(.commandsFailed(directoryKey: dirKey)))
                return
              }
              await send(.autocomplete(.commandsLoaded(directoryKey: dirKey, commands: commands)))
            } catch {
              await send(.autocomplete(.commandsFailed(directoryKey: dirKey)))
            }
          }
          .cancellable(id: cancelCommandsID, cancelInFlight: true)
        )
      }
    }

    return effects.isEmpty ? .none : .merge(effects)
  }

  /// Closes the popover and calls off the lookups it started.
  private static func close<
    CancelFiles: Hashable & Sendable,
    CancelSessions: Hashable & Sendable,
    CancelAutoRun: Hashable & Sendable
  >(
    in state: inout SessionFeature.State,
    dismissed: Bool = false,
    cancelFilesID: CancelFiles,
    cancelSessionsID: CancelSessions,
    cancelAutoRunID: CancelAutoRun
  ) -> Effect<SessionFeature.Action> {
    let wasSearchingFiles = state.autocomplete.isSearchingFiles
    let wasSearchingSessions = state.autocomplete.sessionSearch != nil
    if state.autocomplete.hasPopoverToClose, !dismissed || state.autocomplete.activeTrigger != nil {
      state.autocomplete.closePopover(dismissed: dismissed)
    }
    return .merge(
      wasSearchingFiles ? .cancel(id: cancelFilesID) : .none,
      wasSearchingSessions ? .cancel(id: cancelSessionsID) : .none,
      .cancel(id: cancelAutoRunID)
    )
  }

  static func reduce<
    CancelCatalog: Hashable & Sendable,
    CancelCommands: Hashable & Sendable,
    CancelFiles: Hashable & Sendable,
    CancelSessions: Hashable & Sendable,
    CancelAutoRun: Hashable & Sendable,
    CancelCommandWait: Hashable & Sendable
  >(
    _ action: ComposerAutocompleteAction,
    in state: inout SessionFeature.State,
    client: OpenCodeClient,
    clock: any Clock<Duration>,
    uuid: () -> UUID,
    haptics: HapticsClient,
    cancelCatalogID: CancelCatalog,
    cancelCommandsID: CancelCommands,
    cancelFilesID: CancelFiles,
    cancelSessionsID: CancelSessions,
    cancelAutoRunID: CancelAutoRun,
    cancelCommandWaitID: CancelCommandWait
  ) -> Effect<SessionFeature.Action> {
    switch action {
    case let .catalogLoaded(dirKey, skills, agents):
      state.autocomplete.finishCatalogLoading(for: dirKey)
      guard directoryKey(for: state.effectiveDirectory) == dirKey else { return .none }
      state.autocomplete.loadedCatalogDirectoryKey = dirKey
      state.autocomplete.skills = skills
      state.autocomplete.agents = agents.filter { !$0.hidden && $0.mode != "primary" }
      state.autocomplete.recomputeRows()
      return .none

    case let .catalogFailed(dirKey):
      state.autocomplete.finishCatalogLoading(for: dirKey)
      return .none

    case let .commandsLoaded(dirKey, commands):
      state.autocomplete.finishCommandsLoading(for: dirKey)
      guard directoryKey(for: state.effectiveDirectory) == dirKey else { return .none }
      state.autocomplete.loadedCommandsDirectoryKey = dirKey
      state.autocomplete.commands = commands
      state.autocomplete.recomputeRows()
      return .none

    case let .commandsFailed(dirKey):
      state.autocomplete.finishCommandsLoading(for: dirKey)
      return .none

    case let .filesLoaded(generation, directory, query, files):
      guard generation == state.autocomplete.fileSearchGeneration,
            state.effectiveDirectory == directory,
            state.autocomplete.activeTrigger?.mode == .mention,
            state.autocomplete.activeTrigger?.query == query
      else { return .none }
      state.autocomplete.isSearchingFiles = false
      state.autocomplete.files = files
      state.autocomplete.recomputeRows()
      return .none

    case let .filesFailed(generation):
      guard generation == state.autocomplete.fileSearchGeneration else { return .none }
      state.autocomplete.isSearchingFiles = false
      return .none

    case let .sessionsLoaded(search, sessions):
      guard search == state.autocomplete.sessionSearch else { return .none }
      let currentID = state.session?.id
      let found = sessions
        .map { OpenCodeAutocompleteSession($0, projects: state.projects) }
        .filter { OpenCodeAutocompleteSession.isMentionable($0.id) && $0.id != currentID }
      state.autocomplete.learnSessions(found)
      state.autocomplete.answeredSessionSearch = search
      state.autocomplete.recomputeRows()
      if state.autocomplete.isProseWithoutMatches {
        return close(in: &state, cancelFilesID: cancelFilesID, cancelSessionsID: cancelSessionsID, cancelAutoRunID: cancelAutoRunID)
      }
      return .none

    case let .sessionsFailed(search):
      guard search == state.autocomplete.sessionSearch else { return .none }
      state.autocomplete.answeredSessionSearch = search
      if state.autocomplete.isProseWithoutMatches {
        return close(in: &state, cancelFilesID: cancelFilesID, cancelSessionsID: cancelSessionsID, cancelAutoRunID: cancelAutoRunID)
      }
      return .none

    case .textEdited:
      // `SessionFeature` takes the draft first (`draftEdited`), then the caret.
      return .none

    case let .caretChanged(offset):
      state.autocomplete.setCaret(offset: offset, draftLength: (state.draft as NSString).length)
      return draftChanged(
        in: &state,
        client: client,
        clock: clock,
        cancelCatalogID: cancelCatalogID,
        cancelCommandsID: cancelCommandsID,
        cancelFilesID: cancelFilesID,
        cancelSessionsID: cancelSessionsID,
        cancelAutoRunID: cancelAutoRunID,
        isCaretUpdate: true
      )

    case let .moveHighlight(delta):
      guard state.autocomplete.isOpen else { return .none }
      let selectable = state.autocomplete.rows.filter(\.isSelectable)
      guard !selectable.isEmpty else { return .none }
      let currentIndex = selectable.firstIndex(where: { $0.id == state.autocomplete.selectedRowID }) ?? 0
      // In bottom order (index 0 at the bottom nearest the composer), pressing ↑ (-1)
      // moves upward in visual space (to index + 1), and ↓ (+1) moves downward (to index - 1).
      let step = -delta
      let nextIndex = min(max(0, currentIndex + step), selectable.count - 1)
      let nextID = selectable[nextIndex].id
      state.autocomplete.userMovedSelection = true
      if state.autocomplete.selectedRowID != nextID {
        state.autocomplete.selectedRowID = nextID
        haptics.play(.selection)
      }
      return .none

    case .confirmSelection, .rowChosen:
      let targetID: String? = if case let .rowChosen(id) = action { id } else { state.autocomplete.selectedRowID }
      guard let targetID else { return .none }
      return chooseRow(
        id: targetID,
        in: &state,
        clock: clock,
        uuid: uuid,
        haptics: haptics,
        cancelFilesID: cancelFilesID,
        cancelSessionsID: cancelSessionsID,
        cancelAutoRunID: cancelAutoRunID
      )

    case .dismissed:
      return close(
        in: &state,
        dismissed: true,
        cancelFilesID: cancelFilesID,
        cancelSessionsID: cancelSessionsID,
        cancelAutoRunID: cancelAutoRunID
      )

    case let .chipDeleted(chipID):
      guard let index = state.autocomplete.chips.firstIndex(where: { $0.id == chipID }) else { return .none }
      let resolved = AutocompleteTrigger.resolvedChipRanges(in: state.draft, chips: state.autocomplete.chips)
      state.autocomplete.chips.remove(at: index)
      if let match = resolved.first(where: { $0.chip.id == chipID }) {
        let ns = state.draft as NSString
        var removeRange = match.range
        if NSMaxRange(removeRange) < ns.length,
           ns.character(at: NSMaxRange(removeRange)) == 0x20 {
          removeRange.length += 1
        }
        state.draft = ns.replacingCharacters(in: removeRange, with: "")
        state.autocomplete.setCaret(offset: removeRange.location, draftLength: (state.draft as NSString).length)
      }
      return draftChanged(
        in: &state,
        client: client,
        clock: clock,
        cancelCatalogID: cancelCatalogID,
        cancelCommandsID: cancelCommandsID,
        cancelFilesID: cancelFilesID,
        cancelSessionsID: cancelSessionsID,
        cancelAutoRunID: cancelAutoRunID,
        isCaretUpdate: true
      )

    case let .commandFinished(result):
      switch result {
      case let .success(sessionID):
        if state.session != nil { state.pendingModel = nil }
        let server = state.server
        return .merge(
          .send(.refreshRequested(.open)),
          .run { send in
            do { try await client.waitForIdle(server, sessionID) } catch { return }
            guard !Task.isCancelled else { return }
            await send(.replyCompleted(sessionID: sessionID))
          }
          .cancellable(id: cancelCommandWaitID, cancelInFlight: true)
        )
      case let .failure(failure):
        state.isAwaitingReply = false
        state.keepAsDraft(failure.draft)
        state.dictationError = failure.error.message
        haptics.play(.error)
        AppLog.send.error("command failed: \(failure.error.logSummary)")
        return .none
      }
    }
  }

  private static func chooseRow<
    CancelFiles: Hashable & Sendable,
    CancelSessions: Hashable & Sendable,
    CancelAutoRun: Hashable & Sendable
  >(
    id: String,
    in state: inout SessionFeature.State,
    clock: any Clock<Duration>,
    uuid: () -> UUID,
    haptics: HapticsClient,
    cancelFilesID: CancelFiles,
    cancelSessionsID: CancelSessions,
    cancelAutoRunID: CancelAutoRun
  ) -> Effect<SessionFeature.Action> {
    guard let trigger = state.autocomplete.activeTrigger,
          let item = state.autocomplete.rows.first(where: { $0.id == id && $0.isSelectable })
    else { return .none }

    let ns = state.draft as NSString
    let range = trigger.nsRange
    guard range.location != NSNotFound, NSMaxRange(range) <= ns.length else { return .none }

    let chip = ComposerAutocompleteChip(id: uuid(), item: item)
    let replacement = "\(chip.token) "
    state.draft = ns.replacingCharacters(in: range, with: replacement)
    let newCaret = range.location + (replacement as NSString).length
    state.autocomplete.setCaret(offset: newCaret, draftLength: (state.draft as NSString).length)
    state.autocomplete.chips.append(chip)
    state.autocomplete.chooseGeneration += 1
    state.autocomplete.lastChosenChip = chip
    state.autocomplete.lastChosenRowID = item.id

    let wasSearching = state.autocomplete.isSearchingFiles
    let wasSearchingSessions = state.autocomplete.sessionSearch != nil
    state.autocomplete.closePopover(dismissed: false)
    haptics.play(.tap)
    let cancelEffect: Effect<SessionFeature.Action> = .merge(
      wasSearching ? .cancel(id: cancelFilesID) : .none,
      wasSearchingSessions ? .cancel(id: cancelSessionsID) : .none
    )
    if item.kind == .command, ComposerAutocompleteTunables.commandAction.value == .run {
      let delay = Duration.seconds(max(0.01, ComposerAutocompleteTunables.runDelay.value))
      return .merge(
        cancelEffect,
        .run { send in
          do {
            try await clock.sleep(for: delay)
          } catch {
            return
          }
          guard !Task.isCancelled else { return }
          await send(.sendTapped)
        }
        .cancellable(id: cancelAutoRunID, cancelInFlight: true)
      )
    }
    return cancelEffect
  }
}

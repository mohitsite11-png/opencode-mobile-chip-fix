import ComposableArchitecture
import Foundation
import Observation
import Sharing
import Synchronization
import SwiftUI
import UIKit

/// Bridge between playground control bars and view-local state inside
/// `SessionView` and `TranscriptListViewController`. Nil in normal app runs.
@MainActor
@Observable
final class ComposerPlaygroundBridge {
  enum Command: Equatable {
    case setFocus(Bool)
    case setAttachmentMenu(AttachmentMenuPhase)
    case setModelList(Bool)
    case setLevelPanel(Bool)
    case setModelListDetent(ModelListDetent)
    /// Steps the thinking level by this many stops (the open picker follows).
    case stepLevel(Int)
    case setHoldGuides(Bool)
    case setBackgroundWorkPanel(Bool)
    case setDrawer(Bool)
    case sendSample(String)
    case toggleDisclosures
    case jumpToLatest
    case pickPhoto(Int)
    case commitPickedPhotos
    /// The model picker sheet: the current model's level steps this many
    /// stops (the sheet stays open).
    case sheetStepLevel(Int)
    /// The model picker sheet: the current model's row is tapped (it picks
    /// it and closes the sheet).
    case sheetPickCurrent
  }

  private(set) var commandGeneration = 0
  private(set) var drawerRequestGeneration = 0
  private(set) var requestedDrawerOpen = false
  @ObservationIgnored private var pendingCommands: [Command] = []

  func send(_ command: Command) {
    pendingCommands.append(command)
    commandGeneration += 1
  }

  func setDrawer(_ open: Bool) {
    #if DEBUG
    if requestedDrawerOpen != open {
      MotionXRay.shared.noteDrawerRequest(open: open)
    }
    #endif
    requestedDrawerOpen = open
    drawerRequestGeneration += 1
  }

  func drain() -> [Command] {
    guard !pendingCommands.isEmpty else { return [] }
    let drained = pendingCommands
    pendingCommands.removeAll(keepingCapacity: true)
    return drained
  }
}

extension EnvironmentValues {
  @Entry var composerPlaygroundBridge: ComposerPlaygroundBridge? = nil
  /// The playground's photo library (its fixture), for the photo sheet,
  /// whose state is made outside the playground's dependencies.
  @Entry var playgroundPhotoLibrary: PhotoLibraryClient? = nil
}

/// Which transcript preset scene the Transcript Playground displays.
nonisolated enum TranscriptPlaygroundPreset: String, CaseIterable, Identifiable, Sendable {
  case allRows
  case streaming
  case markdown
  case tools
  case errors
  case draft

  var id: String { rawValue }

  var title: String {
    switch self {
    case .allRows: "Everything"
    case .streaming: "Streaming"
    case .markdown: "Markdown"
    case .tools: "Tools & Bands"
    case .errors: "Errors & History"
    case .draft: "Draft"
    }
  }
}

/// Which session-list scenario the Session List Playground displays.
nonisolated enum SessionListPlaygroundPreset: String, CaseIterable, Identifiable, Sendable {
  case richMix
  case catchUp
  case busyFleet
  case dense
  case minimal
  case empty
  case offline

  var id: String { rawValue }

  var title: String {
    switch self {
    case .richMix: "Rich Mix"
    case .catchUp: "Catch Up"
    case .busyFleet: "Busy Fleet"
    case .dense: "Dense (50)"
    case .minimal: "Minimal (3)"
    case .empty: "Empty"
    case .offline: "Offline"
    }
  }
}

/// Shortcut row combinations in the Session List Playground, covering all
/// spacing branches in `DrawerListShortcutRow`.
nonisolated enum DrawerShortcutsMode: String, CaseIterable, Identifiable, Sendable {
  case both, catchUp, whatsNew, none

  var id: String { rawValue }
  var title: String {
    switch self {
    case .both: "Both Shortcuts"
    case .catchUp: "Catch Up Only"
    case .whatsNew: "What’s New Only"
    case .none: "No Shortcuts"
    }
  }
}

/// Section combinations in the Session List Playground.
nonisolated enum DrawerSectionsMode: String, CaseIterable, Identifiable, Sendable {
  case both, recentsOnly, pinnedOnly

  var id: String { rawValue }
  var title: String {
    switch self {
    case .both: "Pinned + Recents"
    case .recentsOnly: "Recents Only"
    case .pinnedOnly: "Pinned Only"
    }
  }
}

/// Every state chip in the Composer Playground, grouped by category so Kit can
/// jump to any composer, dictation, voice call, or panel state in one tap.
nonisolated enum ComposerPlaygroundState: String, CaseIterable, Identifiable, Sendable {
  // Composer states
  case empty
  case typingOneLine
  case multiLine
  case attachments
  case withPills
  case runningStop
  case keyboardUp

  // Dictation lifecycle
  case dictationHold
  case dictationLocked
  case dictationCancelArmed
  case dictationFinishing

  // Voice call lifecycle
  case callConnecting
  case callIdle
  case callYouSpeaking
  case callAgentSpeaking
  case callBothSpeaking
  case callMuted
  case callReconnecting
  case callCaptions
  case callNeedsInput
  case callEnded
  case callFailed

  // Docked & floating panels
  case permissionDock
  case questionDock
  case modelList
  case levelPickerBars
  case levelPickerPill
  case attachmentMenu
  case photoCard

  var id: String { rawValue }

  enum Category: String, CaseIterable, Identifiable, Sendable {
    case composer = "Composer"
    case dictation = "Dictation"
    case voice = "Voice Call"
    case panels = "Panels & Docks"

    var id: String { rawValue }
  }

  var category: Category {
    switch self {
    case .empty, .typingOneLine, .multiLine, .attachments, .withPills, .runningStop, .keyboardUp:
      .composer
    case .dictationHold, .dictationLocked, .dictationCancelArmed, .dictationFinishing:
      .dictation
    case .callConnecting, .callIdle, .callYouSpeaking, .callAgentSpeaking, .callBothSpeaking,
         .callMuted, .callReconnecting, .callCaptions, .callNeedsInput, .callEnded, .callFailed:
      .voice
    case .permissionDock, .questionDock, .modelList, .levelPickerBars, .levelPickerPill,
         .attachmentMenu, .photoCard:
      .panels
    }
  }

  var title: String {
    switch self {
    case .empty: "Empty"
    case .typingOneLine: "1 Line"
    case .multiLine: "Multi-Line"
    case .attachments: "Attachments"
    case .withPills: "With Pills"
    case .runningStop: "Running (Stop)"
    case .keyboardUp: "Keyboard Up"
    case .dictationHold: "Hold to Talk"
    case .dictationLocked: "Locked (Streaming)"
    case .dictationCancelArmed: "Cancel Armed"
    case .dictationFinishing: "Finishing"
    case .callConnecting: "Connecting"
    case .callIdle: "Connected Idle"
    case .callYouSpeaking: "You Speaking"
    case .callAgentSpeaking: "Agent Speaking"
    case .callBothSpeaking: "Both Speaking"
    case .callMuted: "Muted"
    case .callReconnecting: "Reconnecting"
    case .callCaptions: "Streaming Captions"
    case .callNeedsInput: "Call Needs Input"
    case .callEnded: "Call Ended"
    case .callFailed: "Call Failed"
    case .permissionDock: "Permission Dock"
    case .questionDock: "Question Dock"
    case .modelList: "Model List"
    case .levelPickerBars: "Level (Bars)"
    case .levelPickerPill: "Level (Pill)"
    case .attachmentMenu: "+ Menu"
    case .photoCard: "Photo Card"
    }
  }
}

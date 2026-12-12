import Foundation
import Testing
@testable import OpenCode

@MainActor
struct VoiceCallRowsTests {
  private let screen = ClientToolCall(
    connection: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
    id: .number(1), tool: .voiceRequestScreen, sessionID: "ses_voice", reason: "To check the layout."
  )

  @Test
  func aLeavingRowStaysDrawnUntilDropped() {
    var shown = VoiceCallRows(screen: screen)
    shown.take(VoiceCallRows())
    #expect(shown.screen == screen)
    shown.drop(missingFrom: VoiceCallRows())
    #expect(shown.isEmpty)
  }

  @Test
  func aScreenRequestTakesTheRowBeforeALink() {
    let link = ClientToolCall(connection: screen.connection, id: .number(2), tool: .voiceOpenURL, sessionID: "ses_voice")
    #expect(VoiceCallRows(screen: screen, link: link).request == screen)
    var shown = VoiceCallRows(link: link)
    shown.take(VoiceCallRows(screen: screen))
    #expect(shown == VoiceCallRows(screen: screen))
  }

  @Test
  func theTrackStaysWhileARequestComesAndGoes() {
    let track = CallAudioTrack(id: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!, title: "Song", duration: nil)
    var shown = VoiceCallRows(track: track)
    shown.take(VoiceCallRows(screen: screen, track: track))
    #expect(shown == VoiceCallRows(screen: screen, track: track))
    shown.drop(missingFrom: VoiceCallRows(track: track))
    #expect(shown == VoiceCallRows(track: track))
    let heights: [VoiceCallRowsPanel.Row: CGFloat] = [.request: 60, .track: 56]
    #expect(VoiceCallRowsPanel.room(for: VoiceCallRows(screen: screen, track: track), heights: heights) == 116)
    #expect(VoiceCallRowsPanel.room(for: VoiceCallRows(track: track), heights: heights) == 56)
  }

  @Test
  func roomIsTheShownRowsHeight() {
    #expect(VoiceCallRowsPanel.room(for: VoiceCallRows(), heights: [.request: 60]) == 0)
    #expect(VoiceCallRowsPanel.room(for: VoiceCallRows(screen: screen), heights: [.request: 60]) == 60)
    #expect(VoiceCallRowsPanel.room(for: VoiceCallRows(screen: screen), heights: [:]) == 0)
  }

  @Test
  func anUnmeasuredRowThatLeavesClearsRightAway() {
    let panel = VoiceCallRowsPanel()
    panel.update(VoiceCallRows(screen: screen), reduceMotion: true)
    #expect(panel.shown.screen == screen)
    panel.update(VoiceCallRows(), reduceMotion: true)
    #expect(panel.shown.isEmpty)
  }

  @Test
  func aLiveRequestSlidesWithTheTrackSlotUnderIt() {
    let track = CallAudioTrack(id: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!, title: "Song", duration: nil)
    let panel = VoiceCallRowsPanel()
    panel.update(VoiceCallRows(screen: screen), reduceMotion: true)
    panel.measured(.request, height: 60, reduceMotion: true)
    #expect(panel.room == 60)
    #expect(panel.trackRoom == 0)

    panel.update(VoiceCallRows(screen: screen, track: track), reduceMotion: true)
    panel.measured(.track, height: 56, reduceMotion: true)
    #expect(panel.room == 116)
    #expect(panel.trackRoom == 56)

    // The track stops while the request stays up: the request's slot drops to
    // the bar with the glass, while both leave together at their places.
    panel.update(VoiceCallRows(screen: screen), reduceMotion: true)
    #expect(panel.room == 60)
    #expect(panel.trackRoom == 0)
    #expect(panel.shown.track == track)

    panel.update(VoiceCallRows(screen: screen, track: track), reduceMotion: true)
    #expect(panel.trackRoom == 56)
    panel.update(VoiceCallRows(), reduceMotion: true)
    #expect(panel.room == 0)
    #expect(panel.trackRoom == 56)
  }
}

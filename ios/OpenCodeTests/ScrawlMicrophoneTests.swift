import AVFAudio
import ScrawlAudioException
import XCTest
@testable import ScrawlKit

nonisolated final class ScrawlMicrophoneTests: XCTestCase {
  func testRestartRemovesThePreviousTapBeforeInstallingAnother() throws {
    let audio = AudioFixture()
    let engine = audio.makeEngine()
    try engine.start { _, _ in }
    audio.events = []
    try engine.start { _, _ in }
    XCTAssertEqual(audio.events, ["remove", "stop", "format", "install", "prepare", "start"])
    XCTAssertEqual(audio.taps, 1)
    try engine.stop()
    try engine.stop()
    XCTAssertEqual(audio.taps, 0)
    XCTAssertEqual(audio.events.filter { $0 == "remove" }.count, 2)
  }

  func testNoInputFormatNeverInstallsOrStarts() {
    let audio = AudioFixture()
    audio.format = AVAudioFormat()
    let engine = audio.makeEngine()
    XCTAssertThrowsError(try engine.start { _, _ in }) {
      XCTAssertEqual(($0 as NSError).code, 2)
    }
    XCTAssertEqual(audio.events, ["stop", "format", "stop"])
    XCTAssertEqual(audio.taps, 0)
  }

  func testRouteRaceExceptionsBecomeFailuresAndRemovePartialTaps() throws {
    for stage in ["format", "install", "prepare", "start"] {
      let audio = AudioFixture()
      audio.exceptionAt = stage
      let engine = audio.makeEngine()
      var failure: NSError?
      // Outer boundary keeps the test process alive when exercising the old,
      // unguarded path. Swift do/catch alone cannot catch this NSException.
      let survived = ScrawlAudioTry {
        do { try engine.start { _, _ in } } catch { failure = error as NSError }
      }
      XCTAssertTrue(survived, "AVFAudio exception escaped at \(stage)")
      XCTAssertEqual(failure?.domain, "ScrawlMicrophone")
      XCTAssertEqual(failure?.code, 1)
      XCTAssertEqual(audio.taps, 0, "Partial tap survived \(stage)")
      XCTAssertEqual(audio.events.last, "stop")
      audio.exceptionAt = nil
      try engine.start { _, _ in }
      XCTAssertEqual(audio.taps, 1)
      try engine.stop()
    }
  }

  func testEngineIsStoppedEvenWhenRemovingItsTapThrows() throws {
    let audio = AudioFixture()
    let engine = audio.makeEngine()
    try engine.start { _, _ in }
    audio.exceptionAt = "remove"
    var failure: NSError?
    XCTAssertTrue(ScrawlAudioTry {
      do { try engine.stop() } catch { failure = error as NSError }
    })
    XCTAssertEqual(failure?.code, 1)
    XCTAssertEqual(audio.events.last, "stop")
  }

  func testStartNSErrorIsPreservedAndTapIsRemoved() {
    let audio = AudioFixture()
    audio.startError = NSError(domain: NSOSStatusErrorDomain, code: -50)
    let engine = audio.makeEngine()
    XCTAssertThrowsError(try engine.start { _, _ in }) {
      XCTAssertEqual(($0 as NSError).domain, NSOSStatusErrorDomain)
      XCTAssertEqual(($0 as NSError).code, -50)
    }
    XCTAssertEqual(audio.taps, 0)
    XCTAssertEqual(Array(audio.events.suffix(2)), ["remove", "stop"])
  }
}

nonisolated private final class AudioFixture {
  var events: [String] = []
  var format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
  var taps = 0
  var exceptionAt: String?
  var startError: NSError?

  func step(_ name: String) {
    events.append(name)
    if exceptionAt == name {
      NSException(name: .internalInconsistencyException, reason: "Simulated AVFAudio route change", userInfo: nil).raise()
    }
  }

  func makeEngine() -> MicrophoneEngine {
    MicrophoneEngine(operations: .init(
      format: { self.step("format"); return self.format },
      install: { _ in
        XCTAssertEqual(self.taps, 0, "Tap installed twice")
        self.taps += 1
        self.step("install")
      },
      remove: { self.taps -= 1; self.step("remove") },
      prepare: { self.step("prepare") },
      start: { self.step("start"); if let error = self.startError { throw error } },
      stop: { self.step("stop") }
    ))
  }
}
